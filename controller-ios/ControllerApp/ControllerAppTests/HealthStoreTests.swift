import XCTest
import CoreLocation
@testable import ControllerApp

@MainActor
final class HealthStoreTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "HealthStoreTests.\(UUID().uuidString)")!
    }

    func testDefaultsEnabledTrueAndZeroCounters() {
        let store = HealthStore(defaults: defaults)
        XCTAssertTrue(store.enabled)
        XCTAssertEqual(store.sessionSteps, 0)
        XCTAssertEqual(store.sessionDistanceM, 0)
        XCTAssertEqual(store.cumulativeSteps, 0)
        XCTAssertEqual(store.cumulativeDistanceM, 0)
    }

    func testApplyStepsEventIncrementsSessionAndCumulative() {
        let store = HealthStore(defaults: defaults)
        let event = StepEvent.makeForTest(type: "steps", steps: 10, distance_m: 7.5)
        store.apply(event: event)
        XCTAssertEqual(store.sessionSteps, 10)
        XCTAssertEqual(store.sessionDistanceM, 7.5, accuracy: 0.001)
        XCTAssertEqual(store.cumulativeSteps, 10)
        XCTAssertEqual(store.cumulativeDistanceM, 7.5, accuracy: 0.001)
    }

    func testNonStepsEventIgnored() {
        let store = HealthStore(defaults: defaults)
        store.apply(event: StepEvent.makeForTest(type: "hello"))
        XCTAssertEqual(store.sessionSteps, 0)
        XCTAssertEqual(store.cumulativeSteps, 0)
    }

    func testCumulativePersistsAcrossInits() {
        let s1 = HealthStore(defaults: defaults)
        s1.apply(event: StepEvent.makeForTest(type: "steps", steps: 5, distance_m: 4.0))
        let s2 = HealthStore(defaults: defaults)
        XCTAssertEqual(s2.cumulativeSteps, 5)
        XCTAssertEqual(s2.cumulativeDistanceM, 4.0, accuracy: 0.001)
        XCTAssertEqual(s2.sessionSteps, 0, "session counters do not persist")
    }

    func testTogglingEnabledResetsSession() {
        let store = HealthStore(defaults: defaults)
        store.apply(event: StepEvent.makeForTest(type: "steps", steps: 5, distance_m: 4.0))
        store.enabled = false
        store.enabled = true
        XCTAssertEqual(store.sessionSteps, 0)
        XCTAssertEqual(store.sessionDistanceM, 0)
    }

    func testWriterProblemCodes() {
        let writer = HealthWriter()
        writer.fail(.healthUnavailable, text: "HealthKit not available on this device")
        XCTAssertEqual(writer.problem?.rawValue, "local.healthkit_unavailable")
        XCTAssertNil(writer.problem?.action)

        writer.fail(.healthDenied, text: "denied")
        XCTAssertEqual(writer.problem?.rawValue, "local.healthkit_denied")
        let denied = LocalProblem.healthDenied.notice()
        XCTAssertEqual(denied.title, "Health write access is off")
        XCTAssertEqual(denied.action, .openIOSSettings)
        XCTAssertTrue(denied.message.contains("Settings > Health"))

        writer.fail(.healthWriteFailed, text: "write failed: boom")
        XCTAssertEqual(writer.problem?.rawValue, "local.healthkit_write_failed")
        XCTAssertEqual(writer.lastError, "write failed: boom")
        XCTAssertNil(LocalProblem.healthWriteFailed.notice().action)
        XCTAssertEqual(LocalProblem.healthWriteFailed.notice(detail: "boom").identity, "local.healthkit_write_failed")
    }

    func testTheStepsStreamAndLocationNotices() {
        let steps = LocalProblem.stepsStream.notice(detail: "socket closed")
        XCTAssertEqual(steps.title, "The steps stream dropped")
        XCTAssertEqual(steps.action, .reconnectSteps)
        XCTAssertEqual(steps.source, .appLocal)
        let loc = LocalProblem.locationDenied.notice()
        XCTAssertEqual(loc.title, "Location access is off")
        XCTAssertEqual(loc.action, .openIOSSettings)
        XCTAssertTrue(loc.message.contains("centre the map"))
        XCTAssertTrue(LocationAuth.isDenied(.denied))
        XCTAssertTrue(LocationAuth.isDenied(.restricted))
        XCTAssertFalse(LocationAuth.isDenied(.notDetermined))
        XCTAssertFalse(LocationAuth.isDenied(.authorizedWhenInUse))
    }

    func testFollowFailureTextCarriesTheDetailOrTheReasonAndTheRemedy() {
        let rejected = BackendError(kind: .rejected(404), message: "Unknown leader client id.")
        XCTAssertEqual(FollowSheet.followFailureText(rejected, remedy: "Refresh the follow list."),
                       "Couldn't start GPS follow: Unknown leader client id.\nRefresh the follow list.")
        let unanswered = BackendError.unanswered(URLError(.timedOut))
        XCTAssertEqual(FollowSheet.followFailureText(unanswered, remedy: nil),
                       "Couldn't start GPS follow: request timed out")
    }
}
