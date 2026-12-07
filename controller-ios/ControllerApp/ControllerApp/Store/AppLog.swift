import Foundation
import Combine

/// The app's own record of what it showed or saw fail: the last 500 entries on
/// disk in `app-log.jsonl` (IOS-41, ADR-0060).
@MainActor
final class AppLog: ObservableObject {
    struct Entry: Codable, Equatable, Identifiable {
        var id = UUID()
        var time: Date
        var code: String?
        var incidentId: Int?
        var text: String
    }

    static let maxEntries = 500
    /// A backend log line holds at most 500 characters (OBS-17); long entries continue on following lines.
    static let lineLength = 480

    /// Oldest first.
    @Published private(set) var entries: [Entry] = []

    private let fileURL: URL
    private let now: () -> Date

    init(directory: URL, now: @escaping () -> Date = Date.init) {
        self.fileURL = directory.appendingPathComponent("app-log.jsonl")
        self.now = now
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: fileURL), let text = String(data: data, encoding: .utf8) {
            let decoder = ClientReport.makeDecoder()
            entries = text.split(separator: "\n").compactMap {
                try? decoder.decode(Entry.self, from: Data($0.utf8))
            }
        }
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
            rewrite()
        }
    }

    var newestFirst: [Entry] { entries.reversed() }

    func append(_ text: String, code: String? = nil, incidentId: Int? = nil) {
        let entry = Entry(time: now(), code: code, incidentId: incidentId, text: text)
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
            rewrite()
        } else if let line = Self.line(entry) {
            appendToFile(line)
        }
    }

    // MARK: - Text

    /// One entry as text: time, code, then the full text.
    static func text(of e: Entry) -> String {
        let time = ISO8601DateFormatter().string(from: e.time)
        return [time, e.code, e.incidentId.map { "incident #\($0)" }, e.text]
            .compactMap { $0 }.joined(separator: "  ")
    }

    /// The whole log as text, oldest first, for Copy all and Share.
    func asText() -> String {
        entries.map(Self.text(of:)).joined(separator: "\n")
    }

    /// The log as report lines, oldest first (IOS-42). An entry longer than a
    /// line is continued on following lines; only the newest 500 lines are kept.
    func reportLines() -> [String] {
        var lines: [String] = []
        for e in entries {
            for (n, raw) in Self.text(of: e).split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                var rest = Substring(raw)
                var first = n == 0
                repeat {
                    let chunk = rest.prefix(Self.lineLength)
                    rest = rest.dropFirst(Self.lineLength)
                    lines.append((first ? "" : "    ") + chunk)
                    first = false
                } while !rest.isEmpty
            }
        }
        return Array(lines.suffix(Self.maxEntries))
    }

    /// Logs a failed request once, with the system's raw text (IOS-41), and
    /// returns it classified. Every failure site calls this one function.
    @discardableResult
    func logFailure(_ error: Error) -> BackendError {
        let e = (error as? BackendError) ?? BackendError.notSent(error.localizedDescription)
        // A request cancelled because its screen went away is not a failure.
        if Self.isCancellation(error) { return e }
        append("Request failed: \(e.technical.isEmpty ? e.message : e.technical)",
               code: e.incident?.code, incidentId: e.incident?.id)
        return e
    }

    /// Whether an error is a cancelled request or task, however it was wrapped.
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? BackendError {
            if e.kind == .notSent && e.message == "cancelled" { return true }
            return e.urlErrorCode == URLError.cancelled.rawValue
        }
        return (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled
    }

    // MARK: - Sending (IOS-42)

    /// The whole log as one user report: a message with the number of entries
    /// and their time span, and the newest 500 lines.
    func userReport(now: Date? = nil) -> ClientReport {
        let first = entries.first?.time ?? (now ?? self.now())
        let last = entries.last?.time ?? first
        let stamp = ISO8601DateFormatter()
        return ClientReport(
            reportId: UUID().uuidString, code: "client.user_report",
            message: "App log sent by the user: \(entries.count) entries from \(stamp.string(from: first)) to \(stamp.string(from: last)).",
            startedAt: first, endedAt: last, attempts: 0,
            appBuild: AppInfo.build, osVersion: AppInfo.osVersion, log: reportLines())
    }

    /// What the log screen says when sending failed: a 422 means the backend
    /// is too old to take app logs; anything else gives its reason in words.
    static func sendFailureText(_ e: BackendError) -> String {
        if e.status == 422 { return "The backend is too old to accept app logs." }
        return e.controlLine
    }

    // MARK: - Disk

    private static func line(_ e: Entry) -> Data? {
        guard var data = try? ClientReport.makeEncoder().encode(e) else { return nil }
        data.append(0x0A)
        return data
    }

    private func appendToFile(_ data: Data) {
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func rewrite() {
        var data = Data()
        for e in entries { if let l = Self.line(e) { data.append(l) } }
        try? data.write(to: fileURL, options: .atomic)
    }
}
