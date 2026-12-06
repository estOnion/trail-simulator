import XCTest
@testable import ControllerApp

@MainActor
final class ConnectionMonitorTests: XCTestCase {

    // MARK: fakes

    final class FakePath: PathWatching {
        var summary = PathSummary(hasNetwork: true, isWiFi: true, vpnActive: false)
    }

    final class FakeBackend: ConnectionBackend, @unchecked Sendable {
        var uploads: [(clientId: String, count: Int)] = []
        var statusAs: [String] = []
        var codeFetches = 0
        var statusError: Error? = BackendError(
            kind: .rejected(403), message: "client 'Jack' matches no device",
            incident: IncidentRef(id: 21, code: "addressing.client_unmatched", remedy: "Pick this phone."))
        func uploadReports(_ reports: [ClientReport], clientId: String, sentAt: Date) async throws -> UploadResult {
            uploads.append((clientId, reports.count))
            return UploadResult(accepted: reports.enumerated().map { .init(reportId: $1.reportId, id: $0 + 1) }, duplicates: [])
        }
        func fetchIncidentCodes() async throws -> [CatalogueEntry] {
            codeFetches += 1
            return [CatalogueEntry(code: "client.unreachable", kinds: ["client_failure"], remedy: "Cached remedy.")]
        }
        func fetchStatus(asClientId id: String) async throws -> StatusSnapshot {
            statusAs.append(id)
            if let statusError { throw statusError }
            return ConnectionMonitorTests.snapshot()
        }
    }

    // MARK: rig

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var clock = Date(timeIntervalSince1970: 1_700_000_000)
    private var dir: URL!
    private let url = URL(string: "http://192.168.1.50:8080")!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cm-\(UUID().uuidString)")
        clock = t0
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    struct Rig {
        let monitor: ConnectionMonitor
        let backend: FakeBackend
        let queue: ReportQueue
        let notices: NoticeCenter
        let log: AppLog
        let catalogue: IncidentCatalogue
        let path: FakePath
        let dir: URL
    }

    private func rig(delay: TimeInterval = 0, backend: FakeBackend = FakeBackend()) -> Rig {
        let dir = self.dir.appendingPathComponent(UUID().uuidString)
        let q = ReportQueue(directory: dir, now: { self.clock })
        let log = AppLog(directory: dir, now: { self.clock })
        let notices = NoticeCenter()
        let d = UserDefaults(suiteName: "cm-\(UUID().uuidString)")!
        let catalogue = IncidentCatalogue(defaults: d)
        let path = FakePath()
        let m = ConnectionMonitor(backend: backend, queue: q, catalogue: catalogue, log: log, notices: notices,
                                  path: path, now: { self.clock }, outageBannerDelay: delay, isSimulator: false)
        m.configure(url: url, clientId: "Jack", connected: true)
        return Rig(monitor: m, backend: backend, queue: q, notices: notices, log: log, catalogue: catalogue, path: path, dir: dir)
    }

    nonisolated static func snapshot() -> StatusSnapshot {
        StatusSnapshot(state: .running, sessionId: 1, currentLat: nil, currentLon: nil, targetLat: nil, targetLon: nil,
                       speedKmh: 4, progressM: 0, totalM: 0, lastError: nil, lastIncident: nil,
                       cooldownRemainingS: 0, stepsSent: 0, stepCompanions: [])
    }

    private func advance(_ s: TimeInterval) { clock = clock.addingTimeInterval(s) }
    private let noAnswer = URLError.timedOut.rawValue
    private let drop = LiveDrop(wasConnected: true, httpStatus: nil, urlErrorCode: URLError.networkConnectionLost.rawValue)
    private let dialFailed = LiveDrop(wasConnected: false, httpStatus: nil, urlErrorCode: URLError.cannotConnectToHost.rawValue)
    private let refusedDrop = LiveDrop(wasConnected: false, httpStatus: 403, urlErrorCode: nil)

    // MARK: IOS-13 conditions

    func testEachConditionTransition() {
        let r = rig()
        XCTAssertEqual(r.monitor.condition, .connecting)
        r.monitor.handle(.connected)
        XCTAssertEqual(r.monitor.condition, .connecting, "connected with no readable snapshot yet")
        r.monitor.handle(.snapshot(Self.snapshot()))
        XCTAssertEqual(r.monitor.condition, .live)
        r.monitor.handle(.disconnected(drop))
        XCTAssertEqual(r.monitor.condition, .offline)
        r.monitor.handle(.snapshot(Self.snapshot()))
        XCTAssertEqual(r.monitor.condition, .live)
        r.monitor.handle(.disconnected(refusedDrop))
        XCTAssertEqual(r.monitor.condition, .refused)
        r.monitor.configure(url: url, clientId: "Jack", connected: false)
        XCTAssertEqual(r.monitor.condition, .disconnected)
        r.monitor.configure(url: url, clientId: "Jack", connected: true)
        XCTAssertEqual(r.monitor.condition, .connecting)
    }

    func testAnUnreadableFrameDoesNotMakeTheStreamLive() {
        let r = rig()
        r.monitor.handle(.connected)
        r.monitor.handle(.undecodable)
        XCTAssertEqual(r.monitor.condition, .connecting)
    }

    func testOneStatusRequestPerRefusalRun() async {
        let r = rig()
        r.monitor.handle(.disconnected(refusedDrop))
        r.monitor.handle(.disconnected(refusedDrop))
        r.monitor.handle(.disconnected(refusedDrop))
        await r.monitor.settle()
        XCTAssertEqual(r.backend.statusAs, ["Jack"])
        XCTAssertEqual(r.notices.pending.first?.code, "addressing.client_unmatched")
        XCTAssertEqual(r.monitor.refusal?.incidentId, 21)

        // A live snapshot ends the run; the next refusal starts another.
        r.monitor.handle(.snapshot(Self.snapshot()))
        r.monitor.handle(.disconnected(refusedDrop))
        await r.monitor.settle()
        XCTAssertEqual(r.backend.statusAs.count, 2)
    }

    func testTheRefusalStatusRequestSpeaksAsTheStreamsOwnIdentity() async {
        let r = rig()
        r.monitor.configure(url: url, clientId: "Jack", streamClientId: "Leader", connected: true)
        r.monitor.handle(.disconnected(refusedDrop))
        await r.monitor.settle()
        XCTAssertEqual(r.backend.statusAs, ["Leader"])
    }

    func testARetryDoesNotStartANewRefusalRun() async {
        let r = rig()
        r.monitor.handle(.disconnected(refusedDrop))
        await r.monitor.settle()
        r.monitor.retryNow()
        r.monitor.configure(url: url, clientId: "Jack", connected: true)
        r.monitor.handle(.disconnected(refusedDrop))
        await r.monitor.settle()
        XCTAssertEqual(r.backend.statusAs.count, 1)
    }

    // MARK: IOS-34 through the monitor

    func testARefusedHandshakeOpensNoOutageAndClosesAnOpenOne() {
        let r = rig()
        r.monitor.handle(.disconnected(refusedDrop))
        XCTAssertTrue(r.queue.open.outage == nil)
        r.monitor.handle(.disconnected(dialFailed))
        XCTAssertNotNil(r.queue.open.outage)
        r.monitor.handle(.disconnected(refusedDrop))
        XCTAssertNil(r.queue.open.outage)
        XCTAssertEqual(r.queue.reports.count, 1)
    }

    func testTheOpenOutageIsWrittenToDiskAndAnAnswerClosesItIntoOneReport() async {
        let r = rig()
        r.monitor.attempt(.unanswered(noAnswer))
        XCTAssertNotNil(r.queue.open.outage)
        XCTAssertEqual(r.monitor.condition, .offline)
        advance(30)
        r.monitor.attempt(.unanswered(noAnswer))
        advance(30)
        r.monitor.attempt(.answered(readable: true))
        await r.monitor.settle()
        XCTAssertNil(r.queue.open.outage)
        XCTAssertEqual(r.backend.uploads.count, 1, "uploaded when the outage closed")
        XCTAssertTrue(r.queue.reports.isEmpty, "accepted reports leave the queue")
        XCTAssertTrue(r.log.entries.contains { $0.code == "client.timeout" })
    }

    func testBackgroundConnectOffAndAChangedURLEndTheOutageUnresolved() {
        func openOutage() -> Rig {
            let r = rig(); r.monitor.attempt(.unanswered(noAnswer)); return r
        }
        let a = openOutage()
        a.monitor.scenePhaseChanged(active: false)
        XCTAssertEqual(a.queue.reports.count, 1)
        XCTAssertTrue(a.queue.reports[0].report.message.contains("background"))
        a.monitor.attempt(.unanswered(noAnswer))
        XCTAssertNil(a.queue.open.outage, "nothing opens in the background")

        let b = openOutage()
        b.monitor.configure(url: url, clientId: "Jack", connected: false)
        XCTAssertTrue(b.queue.reports[0].report.message.contains("Connect was turned off"))

        let c = openOutage()
        c.monitor.configure(url: URL(string: "http://other:8080")!, clientId: "Jack", connected: true)
        XCTAssertTrue(c.queue.reports[0].report.message.contains("URL was changed"))
        XCTAssertEqual(c.queue.reports[0].url, "http://192.168.1.50:8080", "the report names the URL it failed to reach")

        let d = openOutage()
        d.monitor.configure(url: url, clientId: "Anna", connected: true)
        XCTAssertEqual(d.queue.reports[0].clientId, "Jack", "the report keeps the client ID in effect")
    }

    func testARetryAndAChangedLeaderDoNotEndAnOutage() {
        let r = rig()
        r.monitor.attempt(.unanswered(noAnswer))
        r.monitor.retryNow()
        r.monitor.configure(url: url, clientId: "Jack", streamClientId: "Leader", connected: true)
        XCTAssertNotNil(r.queue.open.outage)
        XCTAssertEqual(r.monitor.retryToken, 1)
        XCTAssertTrue(r.queue.reports.isEmpty)
    }

    func testAnOutageOnDiskAtLaunchEndsAsAppClosed() {
        let first = rig()
        first.monitor.attempt(.unanswered(noAnswer))
        let queue = ReportQueue(directory: first.dir, now: { self.clock })     // a relaunch reads the same file
        let m = ConnectionMonitor(backend: FakeBackend(), queue: queue, catalogue: first.catalogue, log: first.log,
                                  notices: NoticeCenter(), path: FakePath(), now: { self.clock }, outageBannerDelay: 0,
                                  isSimulator: false)
        XCTAssertNotNil(m)
        XCTAssertEqual(queue.reports.count, 1)
        XCTAssertTrue(queue.reports[0].report.message.contains("The app was closed"))
        XCTAssertNil(queue.open.outage)
    }

    func testAnUnreadableRunBecomesOneReportAndAConnectionNotice() {
        let r = rig()
        r.monitor.handle(.undecodable)
        r.monitor.handle(.undecodable)
        XCTAssertEqual(r.notices.pending.map(\.identity), ["connection"])
        XCTAssertEqual(r.notices.pending[0].code, "client.undecodable")
        r.monitor.handle(.snapshot(Self.snapshot()))
        XCTAssertEqual(r.queue.reports.map(\.report.code), ["client.undecodable"])
        XCTAssertEqual(r.queue.reports[0].report.attempts, 2)
        XCTAssertTrue(r.notices.pending[0].resolved)
    }

    // MARK: the connection notice

    func testTheNoticeIsRaisedAfterTheDelayAndResolvedWhenTheOutageCloses() async {
        let r = rig(delay: 0)
        r.monitor.attempt(.unanswered(noAnswer))
        XCTAssertEqual(r.notices.pending.map(\.identity), ["connection"])
        XCTAssertEqual(r.notices.pending[0].title, "The host did not answer: it may be on another Wi-Fi network, asleep, or at a different address")
        XCTAssertEqual(r.notices.pending[0].action, .retryNow)
        r.monitor.attempt(.answered(readable: true))
        XCTAssertTrue(r.notices.pending[0].resolved)
        XCTAssertNil(r.notices.pending[0].action)
    }

    func testNoNoticeWhileTheOutageIsYoungerThanTheDelay() async {
        let r = rig(delay: 3600)
        r.monitor.attempt(.unanswered(noAnswer))
        XCTAssertTrue(r.notices.pending.isEmpty)
        XCTAssertEqual(r.monitor.condition, .offline, "the pill says offline at once")
    }

    func testAnAcknowledgedConnectionNoticeIsRaisedAgainByTheNextOutage() {
        let r = rig()
        r.monitor.attempt(.unanswered(noAnswer))
        r.notices.acknowledge("connection")
        r.monitor.attempt(.answered(readable: true))
        r.monitor.attempt(.unanswered(noAnswer))
        XCTAssertEqual(r.notices.pending.map(\.identity), ["connection"])
    }

    func testALiveDropThatRecoversReadsAsConnectionRestored() {
        let r = rig()
        r.monitor.handle(.disconnected(drop))
        XCTAssertEqual(r.notices.pending.count, 1)
        r.monitor.handle(.connected)
        XCTAssertEqual(r.notices.pending[0].title, "Connection restored")
        XCTAssertTrue(r.notices.pending[0].resolved)
        XCTAssertEqual(r.queue.reports.map(\.report.code), ["client.live_dropped"])
    }

    // MARK: uploads and the catalogue

    func testQueueIsUploadedOnTheFirstSnapshotOfAConnection() async {
        let r = rig()
        r.queue.enqueue([QueuedReport(clientId: "Jack", url: url.absoluteString, report: ClientReport(
            reportId: UUID().uuidString, code: "client.unreachable", message: "m", startedAt: t0, endedAt: t0,
            attempts: 1, appBuild: "1", osVersion: "iOS"))])
        r.monitor.handle(.connected)
        await r.monitor.settle()
        r.monitor.handle(.snapshot(Self.snapshot()))
        await r.monitor.settle()
        XCTAssertEqual(r.backend.uploads.count, 1)
        r.monitor.handle(.snapshot(Self.snapshot()))
        await r.monitor.settle()
        XCTAssertEqual(r.backend.uploads.count, 1, "an empty queue is not uploaded again")
    }

    func testTheCatalogueIsFetchedOncePerLaunchWhenTheBackendIsFirstReached() async {
        let r = rig()
        r.monitor.attempt(.unanswered(noAnswer))
        await r.monitor.settle()
        XCTAssertEqual(r.backend.codeFetches, 0)
        r.monitor.attempt(.answered(readable: true))
        r.monitor.handle(.snapshot(Self.snapshot()))
        await r.monitor.settle()
        XCTAssertEqual(r.backend.codeFetches, 1)
        XCTAssertEqual(r.catalogue.remedy(for: "client.unreachable"), "Cached remedy.")
    }

    // MARK: IOS-14 alert contents

    func testOfflineNoticeContents() {
        let r = rig()
        r.monitor.attempt(.unanswered(noAnswer))
        advance(30)
        r.monitor.attempt(.unanswered(noAnswer))
        advance(30)
        let n = r.monitor.conditionNotice(lastState: .running, lastStateAt: t0)
        XCTAssertEqual(n?.title, "Offline")
        let text = n?.message ?? ""
        XCTAssertTrue(text.contains("2 failed attempts"), text)
        XCTAssertTrue(text.contains("request timed out"), text)
        XCTAssertTrue(text.contains("http://192.168.1.50:8080"), text)
        XCTAssertTrue(text.contains("The host did not answer"), text)
        XCTAssertTrue(text.contains("running"), text)
        XCTAssertEqual(n?.action, .retryNow)
        XCTAssertEqual(n?.remedy, r.catalogue.remedy(for: "client.timeout"))
    }

    func testTheDiagnosisPicksTheActionForTheOfflineAlert() {
        let r = rig()
        r.path.summary = PathSummary(hasNetwork: false, isWiFi: false, vpnActive: false)
        r.monitor.attempt(.unanswered(URLError.notConnectedToInternet.rawValue))
        let n = r.monitor.conditionNotice(lastState: nil, lastStateAt: nil)
        XCTAssertEqual(n?.action, .openIOSSettings)
        XCTAssertTrue(n?.message.contains("This iPhone is offline") ?? false)
    }

    func testDisconnectedAndLiveAlerts() {
        let r = rig()
        XCTAssertEqual(r.monitor.conditionNotice(lastState: nil, lastStateAt: nil)?.title, "Connecting")
        r.monitor.handle(.snapshot(Self.snapshot()))
        XCTAssertNil(r.monitor.conditionNotice(lastState: nil, lastStateAt: nil))
        r.monitor.configure(url: url, clientId: "Jack", connected: false)
        let n = r.monitor.conditionNotice(lastState: nil, lastStateAt: nil)
        XCTAssertEqual(n?.title, "Disconnected")
        XCTAssertEqual(n?.action, .openSettingsTab)
    }
}
