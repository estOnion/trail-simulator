import XCTest
@testable import ControllerApp

@MainActor
final class ReportQueueTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("rq-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func item(_ n: Int, client: String = "Jack", url: String = "http://host:8080", endedAgo: TimeInterval = 60) -> QueuedReport {
        QueuedReport(clientId: client, url: url, report: ClientReport(
            reportId: UUID().uuidString, code: "client.unreachable", message: "m\(n)",
            startedAt: t0.addingTimeInterval(-endedAgo - 5), endedAt: t0.addingTimeInterval(-endedAgo),
            attempts: 1, appBuild: "1", osVersion: "iOS 26"))
    }

    private func queue() -> ReportQueue { ReportQueue(directory: dir, now: { self.t0 }) }

    /// A fake backend whose answer the test chooses.
    final class Uploader: ReportUploading, @unchecked Sendable {
        var answer: (([ClientReport], String) throws -> UploadResult)
        var calls: [(clientId: String, ids: [String], messages: [String])] = []
        init(_ answer: @escaping ([ClientReport], String) throws -> UploadResult) { self.answer = answer }
        func uploadReports(_ reports: [ClientReport], clientId: String, sentAt: Date) async throws -> UploadResult {
            calls.append((clientId, reports.map(\.reportId), reports.map(\.message)))
            return try answer(reports, clientId)
        }
    }

    private func acceptAll() -> Uploader {
        Uploader { reps, _ in
            UploadResult(accepted: reps.enumerated().map { .init(reportId: $1.reportId, id: $0 + 1) }, duplicates: [])
        }
    }

    func testRoundTripOnDisk() {
        let q = queue()
        let a = item(1), b = item(2)
        q.enqueue([a, b])
        let again = queue()
        XCTAssertEqual(again.reports.map(\.report.reportId), [a, b].map(\.report.reportId))
        XCTAssertEqual(again.reports[0].clientId, "Jack")
    }

    func testOpenOutageSurvivesRelaunchAsAppClosed() {
        var tracker = OutageTracker()
        tracker.url = "http://host:8080"; tracker.clientId = "Jack"
        tracker.unanswered(code: URLError.cannotConnectToHost.rawValue, reason: "host refused connection", diagnosis: "", at: t0)
        let q = queue()
        q.saveOpen(tracker.persisted)

        let relaunched = queue()
        var restored = OutageTracker(restoring: relaunched.open)
        let done = restored.end(.appClosed, at: t0.addingTimeInterval(3600))
        XCTAssertEqual(done.count, 1)
        XCTAssertTrue(done[0].report.message.contains("The app was closed"))
        XCTAssertEqual(done[0].report.endedAt, t0)
    }

    func testAtMost200ReportsTheOldestGoFirst() {
        let q = queue()
        q.enqueue((0..<205).map { item($0, endedAgo: TimeInterval(1000 - $0)) })
        XCTAssertEqual(q.reports.count, 200)
        XCTAssertEqual(q.reports.first?.report.message, "m5")
        XCTAssertEqual(q.reports.last?.report.message, "m204")
    }

    func testReportsOlderThan30DaysAreDropped() {
        let q = queue()
        q.enqueue([item(1, endedAgo: 31 * 24 * 3600), item(2, endedAgo: 29 * 24 * 3600)])
        XCTAssertEqual(q.reports.map(\.report.message), ["m2"])
    }

    func testAcceptedAndDuplicateReportsAreRemoved() async {
        let q = queue()
        let a = item(1), b = item(2), c = item(3)
        q.enqueue([a, b, c])
        let up = Uploader { _, _ in
            UploadResult(accepted: [.init(reportId: a.report.reportId, id: 5)],
                         duplicates: [b.report.reportId.lowercased()])
        }
        _ = await q.upload(using: up, receivingURL: URL(string: "http://host:8080")!)
        XCTAssertEqual(q.reports.map(\.report.message), ["m3"])
    }

    func testA422DropsThatBatch() async {
        let q = queue()
        q.enqueue([item(1), item(2)])
        let up = Uploader { _, _ in throw BackendError(kind: .rejected(422), message: "bad") }
        _ = await q.upload(using: up, receivingURL: URL(string: "http://host:8080")!)
        XCTAssertTrue(q.reports.isEmpty)
    }

    func testReportsAreKeptOn404And500AndWhenThereIsNoAnswer() async {
        for failure in [BackendError(kind: .rejected(404), message: "Not Found"),
                        BackendError(kind: .rejected(500), message: "boom"),
                        BackendError.unanswered(URLError(.timedOut))] {
            let q = ReportQueue(directory: dir.appendingPathComponent(UUID().uuidString), now: { self.t0 })
            q.enqueue([item(1), item(2)])
            let up = Uploader { _, _ in throw failure }
            let lines = await q.upload(using: up, receivingURL: URL(string: "http://host:8080")!)
            XCTAssertEqual(q.reports.count, 2, "\(failure)")
            XCTAssertFalse(lines.isEmpty)
        }
    }

    func testOneBatchPerClientIDEachWithItsOwnID() async {
        let q = queue()
        q.enqueue([item(1, client: "Jack"), item(2, client: "Anna"), item(3, client: "Jack")])
        let up = acceptAll()
        _ = await q.upload(using: up, receivingURL: URL(string: "http://host:8080")!)
        XCTAssertEqual(up.calls.map(\.clientId), ["Jack", "Anna"])
        XCTAssertEqual(up.calls[0].ids.count, 2)
        XCTAssertEqual(up.calls[1].ids.count, 1)
        XCTAssertTrue(q.reports.isEmpty)
    }

    func testADifferentReceivingURLIsNotedInTheMessage() async {
        let q = queue()
        q.enqueue([item(1, url: "http://old-host:8080")])
        let up = acceptAll()
        _ = await q.upload(using: up, receivingURL: URL(string: "http://new-host:8080")!)
        XCTAssertTrue(up.calls[0].messages[0].contains("may describe a different host"))

        let q2 = ReportQueue(directory: dir.appendingPathComponent("b"), now: { self.t0 })
        q2.enqueue([item(1, url: "http://same:8080")])
        let up2 = acceptAll()
        _ = await q2.upload(using: up2, receivingURL: URL(string: "http://same:8080")!)
        XCTAssertFalse(up2.calls[0].messages[0].contains("different host"))
    }

    func testAReportKeepsItsReportIDAcrossTries() async {
        let q = queue()
        q.enqueue([item(1)])
        let first = Uploader { _, _ in throw BackendError.unanswered(URLError(.timedOut)) }
        _ = await q.upload(using: first, receivingURL: URL(string: "http://host:8080")!)
        let second = acceptAll()
        _ = await q.upload(using: second, receivingURL: URL(string: "http://host:8080")!)
        XCTAssertEqual(first.calls[0].ids, second.calls[0].ids)
    }
}
