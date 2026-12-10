import XCTest
@testable import ControllerApp

/// IOS-38 and IOS-43.
@MainActor
final class ActionTableTests: XCTestCase {

    private func row(_ code: String) -> ActionTable.Row? { ActionTable.entries[code] }

    func testEachRow() {
        let expected: [(String, String?, NoticeAction?)] = [
            ("route.no_route", "No walkable route between the pins", .resetPins),
            ("route.rejected", "The router rejected the pins", .resetPins),
            ("route.service_down", "Routing service unavailable", .tryAgain),
            ("device.tunnel_down", "The host's tunnel to the iPhone is down", .checkAgain),
            ("device.not_reachable", "The host cannot see this iPhone", .checkAgain),
            ("device.connection_lost", "The host lost its connection to the iPhone", .checkAgain),
            ("device.multiple", "Several iPhones are on the host's tunnel", nil),
            ("device.adb", "Android problem on the host", nil),
            ("session.auto_resume_failed", "Auto-resume could not restart the walk", .resetGPS),
            ("session.already_active", "A walk is already active", .stopWalk),
            ("session.reset_while_active", "Stop the walk before resetting", .stopWalk),
            ("session.not_active", "No walk to change", nil),
            ("safety.cooldown", nil, nil), ("safety.speed_cap", nil, nil), ("safety.jump_cap", nil, nil),
            ("addressing.no_devices", "The host has no phone connected", .checkAgain),
            ("addressing.client_unmatched", "This client ID matches no device", .openSettingsTab),
            ("addressing.unknown_device", "The saved device is gone", .openSettingsTab),
            ("addressing.ambiguous", "Several phones are connected", .openSettingsTab),
            ("addressing.device_held", "Another client holds this iPhone", .openAdminPanel),
            ("binding.conflict", "That client ID or phone is already paired", .openAdminPanel),
            ("binding.unknown_device", "That phone is no longer connected", nil),
            ("binding.refresh_wrong_code", "That code is wrong", nil),
            ("binding.refresh_voided", "Too many wrong codes", nil),
            ("binding.refresh_expired", "The code expired", nil),
            ("binding.refresh_not_pending", "No binding refresh is waiting", nil),
            ("follow.unknown_client", "That leader is no longer bound", nil),
            ("follow.self", "A phone cannot follow itself", nil),
            ("geocode.service_down", "Address search is unavailable", nil),
            ("request.invalid", "The backend refused a value the app sent", nil),
            ("request.not_found", "The backend is older than this app", nil),
            ("client.unreachable", nil, nil), ("client.timeout", nil, nil),
            ("client.live_dropped", "Connection restored", nil),
            ("client.undecodable", "The app cannot read the backend's answers", nil),
            ("client.user_report", nil, nil),
            ("unexpected", "Unexpected backend error", nil),
        ]
        for (code, title, action) in expected {
            XCTAssertEqual(row(code), ActionTable.Row(title: title, action: action), code)
        }
        XCTAssertEqual(ActionTable.entries.count, expected.count)
    }

    func testUnknownAndMissingCodesGetAGenericTitleAndNoAction() {
        XCTAssertEqual(ActionTable.title(for: "future.code", context: .session), "Session error")
        XCTAssertEqual(ActionTable.title(for: nil, context: .session), "Session error")
        XCTAssertEqual(ActionTable.title(for: "future.code", context: .request), "Request failed")
        XCTAssertEqual(ActionTable.title(for: nil, context: .request), "Request failed")
        XCTAssertNil(ActionTable.action(for: "future.code"))
        XCTAssertNil(ActionTable.action(for: nil))
    }

    private func situation(state: SessionState = .error, pinStage: SessionStore.PinStage = .ready, hasPin: Bool = true,
                           hasPosition: Bool = true, inFlight: Bool = false, following: Bool = false,
                           url: String? = "http://host:8080") -> ActionTable.Situation {
        ActionTable.Situation(state: state, pinStage: pinStage, hasPin: hasPin, hasPosition: hasPosition,
                              inFlight: inFlight, following: following, backendURL: url.flatMap(URL.init(string:)))
    }

    func testTryAgainOnlyWhenWalkWouldBeEnabledInErrorAndNotFollowing() {
        XCTAssertTrue(ActionTable.isPossible(.tryAgain, in: situation()))
        XCTAssertFalse(ActionTable.isPossible(.tryAgain, in: situation(state: .idle)))
        XCTAssertFalse(ActionTable.isPossible(.tryAgain, in: situation(pinStage: .destination)))
        XCTAssertFalse(ActionTable.isPossible(.tryAgain, in: situation(inFlight: true)))
        XCTAssertFalse(ActionTable.isPossible(.tryAgain, in: situation(following: true)))
    }

    func testStopWalkAndResetGPSFollowTheControls() {
        XCTAssertTrue(ActionTable.isPossible(.stopWalk, in: situation(state: .running)))
        XCTAssertFalse(ActionTable.isPossible(.stopWalk, in: situation(state: .idle)))
        XCTAssertFalse(ActionTable.isPossible(.stopWalk, in: situation(state: .running, following: true)))
        XCTAssertTrue(ActionTable.isPossible(.resetGPS, in: situation(state: .error)))
        XCTAssertTrue(ActionTable.isPossible(.resetGPS, in: situation(state: .idle, hasPosition: true)))
        XCTAssertFalse(ActionTable.isPossible(.resetGPS, in: situation(state: .idle, hasPosition: false)))
        XCTAssertFalse(ActionTable.isPossible(.resetGPS, in: situation(state: .error, following: true)))
    }

    func testResetPinsNeedsAPin() {
        XCTAssertTrue(ActionTable.isPossible(.resetPins, in: situation(hasPin: true)))
        XCTAssertFalse(ActionTable.isPossible(.resetPins, in: situation(hasPin: false)))
    }

    func testTheOthersAreAlwaysPossibleExceptTheAdminPanelWithoutAWebURL() {
        for a in [NoticeAction.checkAgain, .openSettingsTab, .openIOSSettings, .retryNow, .reconnectSteps] {
            XCTAssertTrue(ActionTable.isPossible(a, in: situation(state: .idle, hasPin: false, url: "ws://x")), "\(a)")
        }
        XCTAssertTrue(ActionTable.isPossible(.openAdminPanel, in: situation()))
        XCTAssertFalse(ActionTable.isPossible(.openAdminPanel, in: situation(url: "ftp://host")))
    }

    func testObservatoryAndAdminURLs() {
        XCTAssertEqual(ObservatoryLinks.observatoryURL(base: URL(string: "http://host:8080"), incident: 12)?.absoluteString,
                       "http://host:8080/observatory?incident=12")
        XCTAssertEqual(ObservatoryLinks.observatoryURL(base: URL(string: "https://host.example/"), incident: 3)?.absoluteString,
                       "https://host.example/observatory?incident=3")
        XCTAssertEqual(ObservatoryLinks.adminURL(base: URL(string: "http://host:8080"))?.absoluteString, "http://host:8080/")
        XCTAssertEqual(ObservatoryLinks.adminURL(base: URL(string: "http://host:8080/"))?.absoluteString, "http://host:8080/")
        XCTAssertNil(ObservatoryLinks.observatoryURL(base: URL(string: "ws://host:8080"), incident: 1))
        XCTAssertNil(ObservatoryLinks.adminURL(base: URL(string: "file:///tmp")))
        XCTAssertNil(ObservatoryLinks.adminURL(base: nil))
    }
}
