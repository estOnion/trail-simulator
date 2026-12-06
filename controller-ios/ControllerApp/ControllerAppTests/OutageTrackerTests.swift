import XCTest
@testable import ControllerApp

/// IOS-34: when an outage opens, counts, closes and ends unresolved.
final class OutageTrackerTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
    private let timedOut = URLError.timedOut.rawValue
    private let refused = URLError.cannotConnectToHost.rawValue

    private func tracker() -> OutageTracker {
        var t = OutageTracker()
        t.url = "http://host:8080"
        t.clientId = "Jack"
        t.appBuild = "7"; t.osVersion = "iOS 26"
        return t
    }

    func testOpensOnlyInTheForegroundWithConnectOn() {
        var t = tracker()
        t.foreground = false
        XCTAssertFalse(t.unanswered(code: refused, reason: "host refused connection", diagnosis: "", at: at(0)))
        XCTAssertNil(t.outage)
        t.foreground = true; t.connectOn = false
        XCTAssertFalse(t.unanswered(code: refused, reason: "x", diagnosis: "", at: at(1)))
        XCTAssertNil(t.outage)
        t.connectOn = true
        XCTAssertTrue(t.unanswered(code: refused, reason: "x", diagnosis: "", at: at(2)))
        XCTAssertNotNil(t.outage)
    }

    func testEachFurtherUnansweredAttemptIsCounted() {
        var t = tracker()
        t.unanswered(code: refused, reason: "a", diagnosis: "", at: at(0))
        XCTAssertFalse(t.unanswered(code: refused, reason: "b", diagnosis: "", at: at(5)))
        t.unanswered(code: refused, reason: "c", diagnosis: "", at: at(9))
        XCTAssertEqual(t.outage?.attempts, 3)
        XCTAssertEqual(t.outage?.lastReason, "c")
        XCTAssertEqual(t.outage?.startedAt, at(0))
        XCTAssertEqual(t.outage?.lastFailedAt, at(9))
    }

    func testAnAnsweredAttemptNeverOpensOrLengthensAnOutage() {
        var t = tracker()
        XCTAssertTrue(t.answered(readable: true, at: at(0)).isEmpty)
        XCTAssertNil(t.outage)
        t.unanswered(code: refused, reason: "a", diagnosis: "", at: at(1))
        _ = t.answered(readable: true, at: at(2))
        XCTAssertNil(t.outage)
    }

    func testAnyAnswerClosesTheOutageAReportIsBuilt() {
        var t = tracker()
        t.unanswered(code: refused, reason: "host refused connection", diagnosis: "Check the URL.", at: at(0))
        t.unanswered(code: refused, reason: "host refused connection", diagnosis: "Check the URL.", at: at(30))
        let done = t.answered(readable: true, at: at(60))
        XCTAssertEqual(done.count, 1)
        let q = done[0]
        XCTAssertEqual(q.clientId, "Jack")
        XCTAssertEqual(q.url, "http://host:8080")
        XCTAssertEqual(q.report.code, "client.unreachable")
        XCTAssertEqual(q.report.attempts, 2)
        XCTAssertEqual(q.report.startedAt, at(0))
        XCTAssertEqual(q.report.endedAt, at(60))
        XCTAssertEqual(q.report.appBuild, "7")
        XCTAssertNil(t.outage)
    }

    func testTheMessageNamesUrlReasonAttemptsAndDiagnosis() {
        var t = tracker()
        t.unanswered(code: refused, reason: "host refused connection", diagnosis: "Check the URL.", at: at(0))
        let m = t.answered(readable: true, at: at(1))[0].report.message
        XCTAssertTrue(m.contains("http://host:8080"))
        XCTAssertTrue(m.contains("host refused connection"))
        XCTAssertTrue(m.contains("1 failed attempt"))
        XCTAssertTrue(m.contains("Check the URL."))
    }

    func testLiveDroppedWhenAnEstablishedStreamDroppedAndTheNextAttemptWasAnswered() {
        var t = tracker()
        t.unanswered(code: URLError.networkConnectionLost.rawValue, reason: "connection lost", diagnosis: "", at: at(0), liveDrop: true)
        XCTAssertEqual(t.answered(readable: true, at: at(2))[0].report.code, "client.live_dropped")
    }

    func testALiveDropFollowedByAnotherFailureIsUnreachable() {
        var t = tracker()
        t.unanswered(code: URLError.networkConnectionLost.rawValue, reason: "connection lost", diagnosis: "", at: at(0), liveDrop: true)
        t.unanswered(code: refused, reason: "host refused connection", diagnosis: "", at: at(1))
        XCTAssertEqual(t.answered(readable: true, at: at(2))[0].report.code, "client.unreachable")
    }

    func testTimeoutWhenEveryFailedAttemptTimedOut() {
        var t = tracker()
        t.unanswered(code: timedOut, reason: "request timed out", diagnosis: "", at: at(0))
        t.unanswered(code: timedOut, reason: "request timed out", diagnosis: "", at: at(15))
        XCTAssertEqual(t.answered(readable: true, at: at(20))[0].report.code, "client.timeout")
    }

    func testOneNonTimeoutAttemptMakesItUnreachable() {
        var t = tracker()
        t.unanswered(code: timedOut, reason: "request timed out", diagnosis: "", at: at(0))
        t.unanswered(code: refused, reason: "host refused connection", diagnosis: "", at: at(15))
        XCTAssertEqual(t.answered(readable: true, at: at(20))[0].report.code, "client.unreachable")
    }

    func testTheLiveFrameClosesTheOutage() {
        var t = tracker()
        t.unanswered(code: refused, reason: "x", diagnosis: "", at: at(0))
        XCTAssertEqual(t.reached(at: at(3)).count, 1)
        XCTAssertNil(t.outage)
    }

    func testTheFourUnresolvedEndingsAndTheirWording() {
        let cases: [(OutageTracker.Ending, String)] = [
            (.background, "background"), (.connectOff, "Connect was turned off"),
            (.urlChanged, "URL was changed"), (.clientIdChanged, "client ID was changed"),
        ]
        for (ending, word) in cases {
            var t = tracker()
            t.unanswered(code: refused, reason: "x", diagnosis: "", at: at(0))
            let done = t.end(ending, at: at(10))
            XCTAssertEqual(done.count, 1, "\(ending)")
            XCTAssertTrue(done[0].report.message.contains(word), done[0].report.message)
            XCTAssertEqual(done[0].report.endedAt, at(10))
            XCTAssertNil(t.outage)
        }
    }

    func testAnOutageFoundAtLaunchEndsAtItsLastFailedAttemptAsAppClosed() {
        var first = tracker()
        first.unanswered(code: refused, reason: "x", diagnosis: "", at: at(0))
        first.unanswered(code: refused, reason: "x", diagnosis: "", at: at(40))
        var relaunched = OutageTracker(restoring: first.persisted)
        relaunched.appBuild = "7"
        let done = relaunched.end(.appClosed, at: at(100_000))
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(done[0].report.endedAt, at(40))
        XCTAssertTrue(done[0].report.message.contains("The app was closed"))
        XCTAssertEqual(done[0].report.reportId, first.outage?.id.uuidString)
    }

    func testARunOfUnreadableAnswersIsOneReportFromTheFirstToTheNextReadableOne() {
        var t = tracker()
        XCTAssertTrue(t.answered(readable: false, at: at(0)).isEmpty)
        XCTAssertTrue(t.answered(readable: false, at: at(5)).isEmpty)
        XCTAssertTrue(t.answered(readable: false, at: at(9)).isEmpty)
        let done = t.answered(readable: true, at: at(12))
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(done[0].report.code, "client.undecodable")
        XCTAssertEqual(done[0].report.attempts, 3)
        XCTAssertEqual(done[0].report.startedAt, at(0))
        XCTAssertEqual(done[0].report.endedAt, at(12))
        XCTAssertNil(t.run)
    }

    func testAnUnreadableAnswerClosesAnOutageAndOpensARun() {
        var t = tracker()
        t.unanswered(code: refused, reason: "x", diagnosis: "", at: at(0))
        let done = t.answered(readable: false, at: at(3))
        XCTAssertEqual(done.map(\.report.code), ["client.unreachable"])
        XCTAssertNotNil(t.run)
    }

    func testAReachedFrameLeavesARunForTheFrameItself() {
        var t = tracker()
        t.answered(readable: false, at: at(0))
        XCTAssertTrue(t.reached(at: at(1)).isEmpty)
        XCTAssertNotNil(t.run)
    }

    func testARunEndsUnresolvedToo() {
        var t = tracker()
        t.answered(readable: false, at: at(0))
        let done = t.end(.background, at: at(10))
        XCTAssertEqual(done.map(\.report.code), ["client.undecodable"])
        XCTAssertNil(t.run)
    }
}
