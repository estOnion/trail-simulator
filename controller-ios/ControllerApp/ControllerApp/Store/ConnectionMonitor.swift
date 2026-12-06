import Foundation
import Combine

/// What the connection monitor needs from the backend.
protocol ConnectionBackend: ReportUploading, IncidentCodeFetching {
    /// A status request that speaks as the given client ID (IOS-13).
    func fetchStatus(asClientId id: String) async throws -> StatusSnapshot
}

extension BackendClient: ConnectionBackend {}

/// Watches whether the live stream is delivering, tracks outages, uploads their
/// reports and raises the connection notice (IOS-13, IOS-34, IOS-35, ADR-0055).
@MainActor
final class ConnectionMonitor: ObservableObject {

    /// The live stream's condition, shown by the state pill (IOS-13).
    enum Condition: Equatable { case live, connecting, offline, refused, disconnected }

    @Published private(set) var condition: Condition = .connecting
    /// Bumped by "Retry now" and "Check again"; RootView keys the stream on it (IOS-18).
    @Published private(set) var retryToken = 0
    /// The reason the backend gave for refusing the handshake, once learned.
    @Published private(set) var refusal: Notice?

    private let backend: ConnectionBackend
    private let queue: ReportQueue
    private let catalogue: IncidentCatalogue
    private let log: AppLog
    private let notices: NoticeCenter
    private let path: PathWatching
    private let now: () -> Date
    private let outageBannerDelay: TimeInterval
    private let isSimulator: Bool

    private var tracker = OutageTracker()
    private var url = URL(string: "http://localhost")!
    private var clientId = ""
    private var streamClientId = ""
    private var gotSnapshot = false
    private var refused = false
    private var refusalProbeSent = false
    private var tasks: [Task<Void, Never>] = []

    init(backend: ConnectionBackend, queue: ReportQueue, catalogue: IncidentCatalogue, log: AppLog,
         notices: NoticeCenter, path: PathWatching,
         now: @escaping () -> Date = Date.init,
         outageBannerDelay: TimeInterval = 5,
         isSimulator: Bool = ConnectionMonitor.runningInSimulator) {
        self.backend = backend; self.queue = queue; self.catalogue = catalogue; self.log = log
        self.notices = notices; self.path = path; self.now = now
        self.outageBannerDelay = outageBannerDelay; self.isSimulator = isSimulator

        // An outage found on disk at launch ended when the app was closed (IOS-34).
        tracker = OutageTracker(restoring: queue.open)
        let ended = tracker.end(.appClosed, at: now())
        record(ended, uploadNow: false)
        queue.saveOpen(tracker.persisted)
    }

    nonisolated static var runningInSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    // MARK: - Inputs

    /// The connection's settings changed (or were first read). An outage still
    /// open ends there as unresolved when Connect is turned off or the URL or
    /// client ID changes; a watched leader or a retry does not end it.
    func configure(url: URL, clientId: String, streamClientId: String? = nil, connected: Bool) {
        var ended: [QueuedReport] = []
        if tracker.connectOn && !connected {
            ended = tracker.end(.connectOff, at: now())
        } else if tracker.url != "" && tracker.url != url.absoluteString {
            ended = tracker.end(.urlChanged, at: now())
        } else if tracker.clientId != "" && tracker.clientId != clientId {
            ended = tracker.end(.clientIdChanged, at: now())
        }
        record(ended, uploadNow: false)
        // A refusal run goes on across a retry or a changed leader; only a new
        // backend, client or Connect state starts a new one.
        let newTarget = tracker.url != url.absoluteString || tracker.clientId != clientId || tracker.connectOn != connected
        self.url = url; self.clientId = clientId; self.streamClientId = streamClientId ?? clientId
        tracker.url = url.absoluteString
        tracker.clientId = clientId
        tracker.connectOn = connected
        gotSnapshot = false
        if newTarget { refused = false; refusalProbeSent = false; refusal = nil }
        if !connected { log.append("Connect is off.") }
        persist()
        recompute()
    }

    /// An event from the live stream.
    func handle(_ event: LiveEvent) {
        switch event {
        case .connected:
            log.append("Live stream connected to \(url.absoluteString).")
            refused = false; refusalProbeSent = false; refusal = nil
            record(tracker.reached(at: now()), uploadNow: true)
            noteReached()
        case .snapshot:
            let first = !gotSnapshot
            gotSnapshot = true
            refused = false; refusalProbeSent = false; refusal = nil
            record(tracker.answered(readable: true, at: now()), uploadNow: true)
            noteReached()
            if first { startUpload() }
        case .undecodable:
            log.append("The live stream sent a frame the app could not read.", code: "client.undecodable")
            let opened = tracker.run == nil
            record(tracker.answered(readable: false, at: now()), uploadNow: true)
            if opened { raiseUndecodableNotice() }
        case .disconnected(let drop):
            gotSnapshot = false
            if let status = drop.httpStatus {
                log.append("The backend refused the live stream (HTTP \(status)).")
                record(tracker.answered(readable: true, at: now()), uploadNow: true)
                refused = true
                if !refusalProbeSent { probeRefusal() }
            } else {
                let code = drop.urlErrorCode ?? URLError.networkConnectionLost.rawValue
                let reason = BackendError.reason(forURLErrorCode: code, fallback: "connection lost")
                log.append(drop.wasConnected
                           ? "The live stream dropped (\(reason))."
                           : "Could not open the live stream (\(reason)).")
                refused = false
                unanswered(code: code, reason: reason, liveDrop: drop.wasConnected)
            }
        }
        persist()
        recompute()
    }

    /// What one request told the app about reaching the backend.
    func attempt(_ outcome: AttemptOutcome) {
        switch outcome {
        case .answered(let readable):
            let opened = !readable && tracker.run == nil
            record(tracker.answered(readable: readable, at: now()), uploadNow: true)
            if readable { noteReached() } else if opened { raiseUndecodableNotice() }
        case .unanswered(let code):
            unanswered(code: code, reason: BackendError.reason(forURLErrorCode: code, fallback: "no answer"), liveDrop: false)
        }
        persist()
        recompute()
    }

    func scenePhaseChanged(active: Bool) {
        tracker.foreground = active
        if !active {
            record(tracker.end(.background, at: now()), uploadNow: false)
            persist()
            recompute()
        }
    }

    /// Redials at once (IOS-18, "Retry now"). An open outage stays open.
    func retryNow() {
        log.append("Retry now.")
        retryToken += 1
    }

    /// Waits for the uploads and requests the monitor started (for tests).
    func settle() async {
        while let t = tasks.first {
            tasks.removeFirst()
            await t.value
        }
    }

    // MARK: - Alert content

    /// What the pill's alert shows for the current condition (IOS-14), or nil
    /// when the stream is live.
    func conditionNotice(lastState: SessionState?, lastStateAt: Date?) -> Notice? {
        switch condition {
        case .live:
            return nil
        case .connecting:
            return Notice(identity: "condition", source: .connection, code: nil, title: "Connecting",
                          message: "Waiting for the first status from \(url.absoluteString).",
                          remedy: nil, incidentId: nil, action: nil)
        case .disconnected:
            return Notice(identity: "condition", source: .connection, code: nil, title: "Disconnected",
                          message: "Connect is off, so the app is not following the backend.",
                          remedy: nil, incidentId: nil, action: .openSettingsTab)
        case .refused:
            return refusal ?? Notice(identity: "condition", source: .connection, code: nil, title: "Refused",
                                     message: "The backend refused the live connection. Looking up why.",
                                     remedy: nil, incidentId: nil, action: .retryNow)
        case .offline:
            guard let o = tracker.outage else { return nil }
            let diagnosis = diagnose(code: o.lastCode)
            var lines = [
                "Offline since \(time(o.startedAt)); \(o.attempts) failed attempt\(o.attempts == 1 ? "" : "s").",
                "Last reason: \(o.lastReason).",
                "Backend: \(o.url).",
                diagnosis.text + ".",
            ]
            if let lastState, let lastStateAt {
                lines.append("Last known session state: \(lastState.rawValue) at \(time(lastStateAt)).")
            }
            return Notice(identity: "condition", source: .connection, code: outageCode(o), title: "Offline",
                          message: lines.joined(separator: "\n"),
                          remedy: catalogue.remedy(for: outageCode(o)), incidentId: nil,
                          action: diagnosis.action ?? .retryNow)
        }
    }

    // MARK: - Internals

    private func unanswered(code: Int, reason: String, liveDrop: Bool) {
        let diagnosis = diagnose(code: code)
        let opened = tracker.unanswered(code: code, reason: reason, diagnosis: diagnosis.text,
                                        at: now(), liveDrop: liveDrop)
        if opened, let id = tracker.outage?.id {
            log.append("Outage opened: \(reason). \(diagnosis.text)", code: "client.unreachable")
            scheduleOutageNotice(id)
        }
    }

    private func diagnose(code: Int) -> Diagnosis {
        NetworkDiagnosis.diagnose(errorCode: code, path: path.summary,
                                  host: NetworkDiagnosis.hostKind(of: url.host ?? ""), isSimulator: isSimulator)
    }

    private func outageCode(_ o: OutageTracker.Outage) -> String {
        o.allTimedOut ? "client.timeout" : "client.unreachable"
    }

    private func time(_ d: Date) -> String { d.formatted(date: .omitted, time: .standard) }

    /// The backend was reached: fetch the catalogue once per launch.
    private func noteReached() {
        guard catalogue.needsRefresh else { return }
        let t = Task { await catalogue.refreshOnce(using: backend) }
        tasks.append(t)
    }

    /// Reports are queued, logged, and an outage that ended with an answer
    /// resolves its notice and triggers an upload.
    private func record(_ ended: [QueuedReport], uploadNow: Bool) {
        guard !ended.isEmpty else { return }
        queue.enqueue(ended)
        for q in ended {
            log.append("Outage ended: \(q.report.message)", code: q.report.code)
            if q.report.code != "client.undecodable" {
                notices.resolve("connection", title: q.report.code == "client.live_dropped" ? "Connection restored" : nil)
            } else {
                notices.resolve("connection")
            }
        }
        if uploadNow { startUpload() }
    }

    private func persist() { queue.saveOpen(tracker.persisted) }

    private func startUpload() {
        guard !queue.reports.isEmpty else { return }
        let target = url
        let t = Task {
            let lines = await queue.upload(using: backend, receivingURL: target)
            for l in lines { log.append(l) }
        }
        tasks.append(t)
    }

    private func scheduleOutageNotice(_ id: UUID) {
        if outageBannerDelay <= 0 {
            raiseOutageNotice(id)
        } else {
            let delay = outageBannerDelay
            let t = Task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                self.raiseOutageNotice(id)
            }
            tasks.append(t)
        }
    }

    private func raiseOutageNotice(_ id: UUID) {
        guard let o = tracker.outage, o.id == id else { return }
        let diagnosis = diagnose(code: o.lastCode)
        let code = outageCode(o)
        notices.forgetAcknowledgement("connection")
        notices.post(Notice(identity: "connection", source: .connection, code: code,
                            title: diagnosis.title,
                            message: "Cannot reach \(o.url): \(o.lastReason) (\(o.attempts) failed attempt\(o.attempts == 1 ? "" : "s")).",
                            remedy: catalogue.remedy(for: code), incidentId: nil,
                            action: diagnosis.action), userInitiated: false)
        log.append("Notice raised: \(diagnosis.title)", code: code)
    }

    private func raiseUndecodableNotice() {
        notices.post(Notice(identity: "connection", source: .connection, code: "client.undecodable",
                            title: ActionTable.title(for: "client.undecodable", context: .request),
                            message: "The backend at \(url.absoluteString) sent something the app could not read.",
                            remedy: catalogue.remedy(for: "client.undecodable"), incidentId: nil,
                            action: nil), userInitiated: false)
    }

    /// One status request per refusal run, to learn the reason the handshake
    /// cannot carry (IOS-13, ADR-0055).
    private func probeRefusal() {
        refusalProbeSent = true
        let id = streamClientId
        let t = Task {
            do {
                _ = try await backend.fetchStatus(asClientId: id)
                log.append("Status request after the refusal was answered normally.")
            } catch let e as BackendError {
                guard refused else { return }
                log.append("Status request after the refusal failed: \(e.controlLine)", code: e.incident?.code,
                           incidentId: e.incident?.id)
                if case .rejected = e.kind {
                    let n = Notice.failure(e, source: .connection, remedyFor: catalogue.remedy(for:))
                    refusal = n
                    notices.post(n, userInitiated: false)
                }
            } catch {}
        }
        tasks.append(t)
    }

    private func recompute() {
        let next: Condition
        if !tracker.connectOn { next = .disconnected }
        else if tracker.outage != nil { next = .offline }
        else if refused { next = .refused }
        else if gotSnapshot { next = .live }
        else { next = .connecting }
        if next != condition { condition = next }
    }
}
