import XCTest
@testable import ControllerApp

@MainActor
final class AppLogTests: XCTestCase {

    private var dir: URL!
    private var clock = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("log-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func log() -> AppLog {
        AppLog(directory: dir, now: { self.clock })
    }

    func testKeepsOnlyTheLast500Entries() {
        let l = log()
        for i in 0..<510 { l.append("entry \(i)") }
        XCTAssertEqual(l.entries.count, 500)
        XCTAssertEqual(l.entries.first?.text, "entry 10")
        XCTAssertEqual(l.entries.last?.text, "entry 509")
    }

    func testSurvivesARelaunchAndTrimsAtLaunch() throws {
        let l = log()
        l.append("one", code: "route.service_down", incidentId: 4)
        l.append("two")
        let again = log()
        XCTAssertEqual(again.entries.map(\.text), ["one", "two"])
        XCTAssertEqual(again.entries[0].code, "route.service_down")
        XCTAssertEqual(again.entries[0].incidentId, 4)

        // A file that grew past 500 (an older build) is trimmed when the app launches.
        var lines = ""
        let enc = ClientReport.makeEncoder()
        for i in 0..<520 {
            let e = AppLog.Entry(time: clock, code: nil, incidentId: nil, text: "e\(i)")
            lines += String(data: try enc.encode(e), encoding: .utf8)! + "\n"
        }
        try lines.write(to: dir.appendingPathComponent("app-log.jsonl"), atomically: true, encoding: .utf8)
        let trimmed = log()
        XCTAssertEqual(trimmed.entries.count, 500)
        XCTAssertEqual(trimmed.entries.first?.text, "e20")
    }

    func testNewestFirst() {
        let l = log()
        l.append("a"); l.append("b"); l.append("c")
        XCTAssertEqual(l.newestFirst.map(\.text), ["c", "b", "a"])
    }

    func testTheWholeLogAsTextOldestFirstWithTimeCodeAndFullText() {
        let l = log()
        l.append("first", code: "device.tunnel_down", incidentId: 9)
        clock = clock.addingTimeInterval(60)
        l.append("second")
        let lines = l.asText().split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix("2023-11-14T22:13:20Z"))
        XCTAssertTrue(lines[0].contains("device.tunnel_down"))
        XCTAssertTrue(lines[0].contains("incident #9"))
        XCTAssertTrue(lines[0].hasSuffix("first"))
        XCTAssertTrue(lines[1].hasSuffix("second"))
    }

    func testReportLinesWrapLongEntriesAndKeepTheNewest500() {
        let l = log()
        l.append(String(repeating: "x", count: 1200))
        let wrapped = l.reportLines()
        XCTAssertEqual(wrapped.count, 3)
        XCTAssertTrue(wrapped.allSatisfy { $0.count <= 500 })
        XCTAssertTrue(wrapped[1].hasPrefix("    "))

        let many = AppLog(directory: dir.appendingPathComponent("b"), now: { self.clock })
        for i in 0..<300 { many.append(String(repeating: "y", count: 600) + "\(i)") }   // two lines each
        let lines = many.reportLines()
        XCTAssertEqual(lines.count, 500)
        XCTAssertTrue(lines.last!.contains("299") || lines.last!.hasSuffix("299"))
    }

    func testMultiLineTextKeepsItsLineBreaks() {
        let l = log()
        l.append("line one\nline two")
        XCTAssertEqual(l.reportLines().count, 2)
    }

    func testTheUserReportCarriesTheLogAndASummary() {
        let l = log()
        l.append("first"); clock = clock.addingTimeInterval(120); l.append("second")
        let r = l.userReport()
        XCTAssertEqual(r.code, "client.user_report")
        XCTAssertEqual(r.log, l.reportLines())
        XCTAssertTrue(r.message.contains("2 entries"))
        XCTAssertEqual(r.endedAt.timeIntervalSince(r.startedAt), 120)
        XCTAssertEqual(r.attempts, 0)
    }

    func testSendFailureWording() {
        XCTAssertEqual(AppLog.sendFailureText(BackendError(kind: .rejected(422), message: "x")),
                       "The backend is too old to accept app logs.")
        XCTAssertEqual(AppLog.sendFailureText(BackendError.unanswered(URLError(.timedOut))), "Network: request timed out")
        XCTAssertEqual(AppLog.sendFailureText(BackendError(kind: .rejected(500), message: "boom")), "Server 500: boom")
    }

    func testCancellationsAreNotLoggedAsFailedRequests() {
        let l = log()
        l.logFailure(CancellationError())
        l.logFailure(URLError(.cancelled))
        l.logFailure(BackendError.unanswered(URLError(.cancelled)))
        l.logFailure(BackendError.notSent("cancelled"))
        XCTAssertTrue(l.entries.isEmpty)
        XCTAssertTrue(AppLog.isCancellation(CancellationError()))
        XCTAssertFalse(AppLog.isCancellation(BackendError.unanswered(URLError(.timedOut))))
        // A real failure after them is still logged.
        l.logFailure(BackendError.unanswered(URLError(.timedOut)))
        XCTAssertEqual(l.entries.count, 1)
    }

    func testLogFailureLogsTheRawTextOnceAndClassifiesTheError() {
        let l = log()
        let unanswered = BackendError.unanswered(URLError(.timedOut))
        XCTAssertEqual(l.logFailure(unanswered), unanswered)
        XCTAssertEqual(l.entries.count, 1)
        XCTAssertEqual(l.entries[0].text, "Request failed: \(unanswered.technical)")
        XCTAssertFalse(unanswered.technical.isEmpty)
        // An error that is not a BackendError is logged as not sent, with its own text.
        let other = l.logFailure(NSError(domain: "x", code: 3, userInfo: [NSLocalizedDescriptionKey: "odd"]))
        XCTAssertEqual(other.kind, .notSent)
        XCTAssertEqual(l.entries[1].text, "Request failed: odd")
        let rejected = BackendError(kind: .rejected(404), message: "nope", incident: IncidentRef(id: 4, code: "request.not_found", remedy: nil),
                                    technical: "HTTP 404: {\"detail\":\"nope\"}")
        l.logFailure(rejected)
        XCTAssertEqual(l.entries[2].text, "Request failed: HTTP 404: {\"detail\":\"nope\"}")
        XCTAssertEqual(l.entries[2].incidentId, 4)
    }
}
