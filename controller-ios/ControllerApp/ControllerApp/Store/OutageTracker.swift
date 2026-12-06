import Foundation

/// Tracks outages and runs of unreadable answers and turns each into one client
/// failure report (IOS-34, ADR-0050). A value type: every method takes the time
/// as an argument, so tests need no clock.
struct OutageTracker: Equatable {

    /// An outage that has not ended yet.
    struct Outage: Codable, Equatable, Sendable {
        var id: UUID
        var startedAt: Date
        var lastFailedAt: Date
        var attempts: Int
        var lastReason: String
        /// The URLError code of the last failed attempt.
        var lastCode: Int
        var diagnosis: String
        var url: String
        var clientId: String
        var allTimedOut: Bool
        var beganWithLiveDrop: Bool
    }

    /// A run of answers or frames the app cannot decode.
    struct Run: Codable, Equatable, Sendable {
        var id: UUID
        var startedAt: Date
        var lastAt: Date
        var count: Int
        var url: String
        var clientId: String
    }

    /// What is written to disk at every change.
    struct Persisted: Codable, Equatable, Sendable {
        var outage: Outage? = nil
        var run: Run? = nil
    }

    enum Ending: Equatable {
        case answered, background, connectOff, urlChanged, clientIdChanged, appClosed

        var note: String? {
            switch self {
            case .answered: return nil
            case .background: return "The app went to the background while the outage was open, so its end is unknown."
            case .connectOff: return "Connect was turned off while the outage was open, so its end is unknown."
            case .urlChanged: return "The backend URL was changed while the outage was open, so its end is unknown."
            case .clientIdChanged: return "The client ID was changed while the outage was open, so its end is unknown."
            case .appClosed: return "The app was closed while the outage was open, so its end is unknown."
            }
        }
    }

    /// Outages open only in the foreground with Connect on.
    var foreground = true
    var connectOn = true
    var url = ""
    var clientId = ""
    var appBuild = AppInfo.build
    var osVersion = AppInfo.osVersion

    private(set) var outage: Outage?
    private(set) var run: Run?

    var persisted: Persisted { Persisted(outage: outage, run: run) }

    private var active: Bool { foreground && connectOn }

    init() {}

    init(restoring persisted: Persisted) {
        outage = persisted.outage
        run = persisted.run
    }

    // MARK: - Events

    /// An attempt got no HTTP answer. Opens an outage, or counts one more
    /// failed attempt. Returns whether it opened a new outage.
    @discardableResult
    mutating func unanswered(code: Int, reason: String, diagnosis: String,
                             at: Date, liveDrop: Bool = false) -> Bool {
        guard active else { return false }
        let timedOut = code == URLError.timedOut.rawValue
        if var o = outage {
            o.attempts += 1
            o.lastFailedAt = at
            o.lastReason = reason
            o.lastCode = code
            o.diagnosis = diagnosis
            o.allTimedOut = o.allTimedOut && timedOut
            outage = o
            return false
        }
        outage = Outage(id: UUID(), startedAt: at, lastFailedAt: at, attempts: 1,
                        lastReason: reason, lastCode: code, diagnosis: diagnosis, url: url, clientId: clientId,
                        allTimedOut: timedOut, beganWithLiveDrop: liveDrop)
        return true
    }

    /// The backend answered (any HTTP status, a refused handshake included) or
    /// a live frame arrived. Closes the outage; a readable one also closes a
    /// run of unreadable ones, an unreadable one opens or extends it.
    mutating func answered(readable: Bool, at: Date) -> [QueuedReport] {
        var done: [QueuedReport] = []
        if let o = outage { done.append(report(for: o, ending: .answered, at: at)); outage = nil }
        if readable {
            if let r = run { done.append(report(for: r, ending: .answered, at: at)); run = nil }
        } else if active {
            if var r = run {
                r.count += 1; r.lastAt = at; run = r
            } else {
                run = Run(id: UUID(), startedAt: at, lastAt: at, count: 1, url: url, clientId: clientId)
            }
        }
        return done
    }

    /// The live stream delivered a frame: the backend is reached, so the
    /// outage ends. A run of unreadable frames is left for the frame itself.
    mutating func reached(at: Date) -> [QueuedReport] {
        guard let o = outage else { return [] }
        outage = nil
        return [report(for: o, ending: .answered, at: at)]
    }

    /// Ends everything still open as unresolved. At launch (`.appClosed`) an
    /// outage ends at its last failed attempt.
    mutating func end(_ ending: Ending, at: Date) -> [QueuedReport] {
        var done: [QueuedReport] = []
        if let o = outage {
            done.append(report(for: o, ending: ending, at: ending == .appClosed ? o.lastFailedAt : at))
            outage = nil
        }
        if let r = run {
            done.append(report(for: r, ending: ending, at: ending == .appClosed ? r.lastAt : at))
            run = nil
        }
        return done
    }

    // MARK: - Reports

    func code(for o: Outage, ending: Ending) -> String {
        if ending == .answered && o.beganWithLiveDrop && o.attempts == 1 { return "client.live_dropped" }
        return o.allTimedOut ? "client.timeout" : "client.unreachable"
    }

    private func report(for o: Outage, ending: Ending, at: Date) -> QueuedReport {
        let code = code(for: o, ending: ending)
        var parts: [String] = []
        if code == "client.live_dropped" {
            parts.append("The live connection to \(o.url) dropped (\(o.lastReason)) and the next attempt was answered.")
        } else {
            parts.append("Could not reach \(o.url): \(o.lastReason).")
        }
        parts.append("\(o.attempts) failed attempt\(o.attempts == 1 ? "" : "s").")
        if !o.diagnosis.isEmpty { parts.append(o.diagnosis) }
        if let note = ending.note { parts.append(note) }
        return QueuedReport(clientId: o.clientId, url: o.url, report: ClientReport(
            reportId: o.id.uuidString, code: code, message: parts.joined(separator: " "),
            startedAt: o.startedAt, endedAt: at, attempts: o.attempts,
            appBuild: appBuild, osVersion: osVersion))
    }

    private func report(for r: Run, ending: Ending, at: Date) -> QueuedReport {
        var text = "The backend at \(r.url) sent \(r.count) answer\(r.count == 1 ? "" : "s") or frame\(r.count == 1 ? "" : "s") the app could not read; the app and backend versions probably differ."
        if let note = ending.note { text += " " + note.replacingOccurrences(of: "outage", with: "run") }
        return QueuedReport(clientId: r.clientId, url: r.url, report: ClientReport(
            reportId: r.id.uuidString, code: "client.undecodable", message: text,
            startedAt: r.startedAt, endedAt: at, attempts: r.count,
            appBuild: appBuild, osVersion: osVersion))
    }
}
