import XCTest
@testable import ControllerApp

/// IOS-37: one test per rule and scenario.
@MainActor
final class NoticeCenterTests: XCTestCase {

    private func notice(_ identity: String, title: String = "T", source: Notice.Source = .snapshot,
                        action: NoticeAction? = nil) -> Notice {
        Notice(identity: identity, source: source, code: nil, title: title, message: "m", remedy: nil,
               incidentId: nil, action: action)
    }

    // Rule 1
    func testANoticeAlreadyWaitingIsUpdatedInPlace() {
        let c = NoticeCenter()
        c.post(notice("incident:1", title: "first"), userInitiated: false)
        c.post(notice("incident:2"), userInitiated: false)
        c.post(notice("incident:1", title: "second"), userInitiated: false)
        XCTAssertEqual(c.pending.map(\.identity), ["incident:1", "incident:2"])
        XCTAssertEqual(c.pending[0].title, "second")
    }

    // Rule 2
    func testAPassiveSourceNeverRaisesAnAcknowledgedIdentity() {
        let c = NoticeCenter()
        c.post(notice("incident:1"), userInitiated: false)
        c.acknowledge("incident:1")
        c.post(notice("incident:1"), userInitiated: false)
        XCTAssertTrue(c.pending.isEmpty)
    }

    // Rule 3
    func testARequestTheUserMadeAlwaysRaisesItsNotice() {
        let c = NoticeCenter()
        c.post(notice("incident:1"), userInitiated: false)
        c.acknowledge("incident:1")
        c.post(notice("incident:1", source: .request), userInitiated: true)
        XCTAssertEqual(c.pending.map(\.identity), ["incident:1"])
    }

    // Rule 4
    func testSendingAStartForgetsIncidentAcknowledgementsOnly() {
        let c = NoticeCenter()
        for id in ["incident:1", "connection", "some message"] {
            c.post(notice(id), userInitiated: false)
            c.acknowledge(id)
        }
        c.forgetIncidentAcknowledgements()
        c.post(notice("incident:1"), userInitiated: false)
        c.post(notice("connection"), userInitiated: false)
        c.post(notice("some message"), userInitiated: false)
        XCTAssertEqual(c.pending.map(\.identity), ["incident:1"])
    }

    // Rule 5
    func testANewOutageForgetsTheConnectionAcknowledgementAndOneConnectionNoticeWaits() {
        let c = NoticeCenter()
        c.post(notice("connection", source: .connection), userInitiated: false)
        c.acknowledge("connection")
        c.post(notice("connection", source: .connection), userInitiated: false)
        XCTAssertTrue(c.pending.isEmpty)
        c.forgetAcknowledgement("connection")
        c.post(notice("connection", title: "one", source: .connection), userInitiated: false)
        c.post(notice("connection", title: "two", source: .connection), userInitiated: false)
        XCTAssertEqual(c.pending.count, 1)
        XCTAssertEqual(c.pending[0].title, "two")
    }

    // Rule 6
    func testWhenTheProblemEndsTheNoticeIsResolvedAndStillWaits() {
        let c = NoticeCenter()
        c.post(notice("incident:1", action: .tryAgain), userInitiated: false)
        c.applySnapshot(nil)
        XCTAssertEqual(c.pending.count, 1)
        XCTAssertTrue(c.pending[0].resolved)
        XCTAssertNil(c.pending[0].action)
        c.acknowledge("incident:1")
        XCTAssertTrue(c.pending.isEmpty)
    }

    func testASnapshotCarryingAnotherIncidentResolvesTheOldOne() {
        let c = NoticeCenter()
        c.applySnapshot(notice("incident:1"))
        c.applySnapshot(notice("incident:2"))
        XCTAssertTrue(c.pending.first { $0.identity == "incident:1" }!.resolved)
        XCTAssertFalse(c.pending.first { $0.identity == "incident:2" }!.resolved)
    }

    func testARequestNoticeIsNotResolvedByASnapshotWithNoError() {
        let c = NoticeCenter()
        c.post(notice("Server 500", source: .request), userInitiated: true)
        c.applySnapshot(nil)
        XCTAssertFalse(c.pending[0].resolved)
    }

    // Rule 7
    func testAnActionThatSucceedsAcknowledgesTheNotice() {
        let c = NoticeCenter()
        c.post(notice("incident:1", action: .checkAgain), userInitiated: false)
        c.actionFinished(for: "incident:1", failure: nil)
        XCTAssertTrue(c.pending.isEmpty)
        c.post(notice("incident:1"), userInitiated: false)
        XCTAssertTrue(c.pending.isEmpty, "acknowledged")
    }

    func testAnActionThatFailsLetsTheFailureTakeItsPlace() {
        let c = NoticeCenter()
        c.post(notice("incident:1", action: .checkAgain), userInitiated: false)
        c.actionFinished(for: "incident:1", failure: notice("incident:9", source: .request))
        XCTAssertEqual(c.pending.map(\.identity), ["incident:9"])
    }

    // Rule 8
    func testAcknowledgementsLastOnlyUntilTheAppIsClosed() {
        let c = NoticeCenter()
        c.post(notice("incident:1"), userInitiated: false)
        c.acknowledge("incident:1")
        let relaunched = NoticeCenter()
        relaunched.post(notice("incident:1"), userInitiated: false)
        XCTAssertEqual(relaunched.pending.count, 1)
    }

    // Scenarios
    func testRepeatedFailureAfterAcknowledging() {
        let c = NoticeCenter()
        c.applySnapshot(notice("incident:7"))
        c.acknowledge("incident:7")
        c.forgetIncidentAcknowledgements()          // the user taps Walk again
        c.applySnapshot(notice("incident:7"))       // the same collapsed incident
        XCTAssertEqual(c.pending.map(\.identity), ["incident:7"])
    }

    func testAutoResumeLoopRaisesNoFurtherBanner() {
        let c = NoticeCenter()
        c.applySnapshot(notice("incident:4"))
        c.acknowledge("incident:4")
        for _ in 0..<5 {                            // reconnecting, error, reconnecting, ...
            c.applySnapshot(nil)
            c.applySnapshot(notice("incident:4"))
        }
        XCTAssertTrue(c.pending.isEmpty)
    }

    func testSeveralAtOnce() {
        let c = NoticeCenter()
        c.post(notice("a", title: "A"), userInitiated: false)
        c.post(notice("b", title: "B"), userInitiated: false)
        XCTAssertEqual(c.banner?.title, "B")
        XCTAssertEqual(c.moreCount, 1)
        c.acknowledge("b")
        XCTAssertEqual(c.banner?.title, "A")
        XCTAssertEqual(c.moreCount, 0)
    }

    // The notices themselves
    func testASnapshotNoticeUsesTheCodeForTitleAndAction() {
        let snap = snapshot(error: "route: down", incident: IncidentRef(id: 5, code: "route.service_down", remedy: "Wait."))
        let n = Notice.session(snap, remedyFor: { _ in "cached" })
        XCTAssertEqual(n?.identity, "incident:5")
        XCTAssertEqual(n?.title, "Routing service unavailable")
        XCTAssertEqual(n?.action, .tryAgain)
        XCTAssertEqual(n?.remedy, "Wait.")
        XCTAssertEqual(n?.incidentId, 5)
    }

    func testCooldownAndCapSnapshotsRaiseNoNotice() {
        for code in ["safety.cooldown", "safety.speed_cap", "safety.jump_cap"] {
            let snap = snapshot(error: "x", incident: IncidentRef(id: 1, code: code, remedy: nil))
            XCTAssertNil(Notice.session(snap, remedyFor: { _ in nil }), code)
        }
        XCTAssertNil(Notice.session(snapshot(error: nil, incident: nil), remedyFor: { _ in nil }))
    }

    /// The backend broadcasts a cooldown refusal's reason once with no incident
    /// reference before the `safety.cooldown` one; neither raises a banner.
    func testTheFirstSnapshotOfACooldownRefusalRaisesNoNotice() {
        let first = snapshot(error: "Cooldown: wait 120 s", incident: nil, cooldown: 120)
        XCTAssertNil(Notice.session(first, remedyFor: { _ in nil }))
        // An error with no incident and no cooldown running is still raised.
        XCTAssertNotNil(Notice.session(snapshot(error: "device: gone", incident: nil), remedyFor: { _ in nil }))
    }

    // Rule 7: the next snapshot must not bring the replaced notice back.
    func testTheNextSnapshotDoesNotReRaiseTheNoticeAFailedActionReplaced() {
        let c = NoticeCenter()
        let original = Notice(identity: "incident:1", source: .snapshot, code: "device.not_reachable", title: "T",
                              message: "m", remedy: nil, incidentId: 1, action: .checkAgain)
        c.applySnapshot(original)
        let failure = Notice(identity: "incident:9", source: .request, code: "device.tunnel_down", title: "F",
                             message: "m", remedy: nil, incidentId: 9, action: .checkAgain)
        c.actionFinished(for: "incident:1", failure: failure)
        c.applySnapshot(original)
        XCTAssertEqual(c.pending.map(\.identity), ["incident:9"])
    }

    func testAnErrorWithNoIncidentIsIdentifiedByItsMessage() {
        let n = Notice.session(snapshot(error: "device: gone", incident: nil), remedyFor: { _ in nil })
        XCTAssertEqual(n?.identity, "device: gone")
        XCTAssertEqual(n?.title, "Session error")
        XCTAssertNil(n?.action)
    }

    func testAFailureNoticeFallsBackToTheCachedRemedy() {
        let e = BackendError(kind: .rejected(409), message: "session already active",
                             incident: IncidentRef(id: 8, code: "session.already_active", remedy: nil))
        let n = Notice.failure(e, remedyFor: { $0 == "session.already_active" ? "Stop first." : nil })
        XCTAssertEqual(n.title, "A walk is already active")
        XCTAssertEqual(n.action, .stopWalk)
        XCTAssertEqual(n.remedy, "Stop first.")
        let old = Notice.failure(BackendError(kind: .rejected(400), message: "nope"), remedyFor: { _ in nil })
        XCTAssertEqual(old.title, "Request failed")
        XCTAssertEqual(old.identity, "nope")
        XCTAssertNil(old.action)
    }

    private func snapshot(error: String?, incident: IncidentRef?, cooldown: Double = 0) -> StatusSnapshot {
        StatusSnapshot(state: .error, sessionId: nil, currentLat: nil, currentLon: nil, targetLat: nil,
                       targetLon: nil, speedKmh: 0, progressM: 0, totalM: 0, lastError: error,
                       lastIncident: incident, cooldownRemainingS: cooldown, stepsSent: 0, stepCompanions: [])
    }
}
