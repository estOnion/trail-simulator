import XCTest
import CoreLocation
@testable import ControllerApp

/// The line under the controls (IOS-12): words, never a dump.
@MainActor
final class SessionActionsTests: XCTestCase {

    /// Answers every request with a 200, so a start is "sent" without a network.
    final class OkURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for r: URLRequest) -> URLRequest { r }
        override func startLoading() {
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"ok":true,"reason":"ok"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func actions() -> SessionActions {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OkURLProtocol.self]
        return SessionActions(client: BackendClient(baseURL: URL(string: "http://stub.local")!,
                                                    session: URLSession(configuration: config)))
    }

    private func line(for error: BackendError) async -> String? {
        let a = actions()
        await a.perform { throw error }
        return a.errorMessage
    }

    func testRejectedLine() async {
        let e = BackendError(kind: .rejected(409), message: "session already active")
        let text = await line(for: e)
        XCTAssertEqual(text, "Server 409: session already active")
        let bare = await line(for: BackendError(kind: .rejected(500), message: "no detail from server"))
        XCTAssertEqual(bare, "Server 500: no detail from server")
    }

    func testUnansweredLineIsInWords() async {
        let e = BackendError.unanswered(URLError(.timedOut))
        let text = await line(for: e)
        XCTAssertEqual(text, "Network: request timed out")
        XCTAssertFalse(text?.contains("URLError") ?? true)
        XCTAssertFalse(text?.contains("NSUnderlyingError") ?? true)
    }

    func testUndecodableLine() async {
        let text = await line(for: BackendError.undecodable("keyNotFound"))
        XCTAssertEqual(text, "Unreadable answer from the backend")
    }

    func testCooldownShowsNoLine() async {
        let a = actions()
        let cd = CooldownDetail(cooldown: true, requiredWaitS: 60, jumpKm: 5, reason: "long jump")
        var raised = 0
        a.onFailure = { _ in raised += 1 }
        await a.perform { throw BackendError(kind: .rejected(429), message: "long jump", cooldown: cd) }
        XCTAssertNil(a.errorMessage)
        XCTAssertEqual(a.cooldown, cd)
        XCTAssertEqual(raised, 0)
    }

    func testAnUnknownErrorIsNotADump() async {
        struct Odd: Error {}
        let a = actions()
        await a.perform { throw Odd() }
        XCTAssertNotNil(a.errorMessage)
        XCTAssertFalse(a.errorMessage?.contains("Odd()") ?? true)
    }

    func testFailureRaisesAUserInitiatedNotice() async {
        let a = actions()
        let notices = NoticeCenter()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString)")
        let log = AppLog(directory: dir)
        let catalogue = IncidentCatalogue(defaults: UserDefaults(suiteName: "sa-\(UUID().uuidString)")!)
        a.attach(notices: notices, log: log, catalogue: catalogue)
        let incident = IncidentRef(id: 12, code: "session.already_active", remedy: "Stop the current walk.")
        let e = BackendError(kind: .rejected(409), message: "session already active", incident: incident)

        await a.perform { throw e }

        XCTAssertEqual(a.errorMessage, "Server 409: session already active")
        XCTAssertEqual(notices.pending.count, 1)
        XCTAssertEqual(notices.pending[0].title, "A walk is already active")
        XCTAssertEqual(notices.pending[0].action, .stopWalk)
        XCTAssertEqual(notices.pending[0].source, .request)

        // Acknowledged before or not, a request the user made raises its notice again.
        notices.acknowledge("incident:12")
        await a.perform { throw e }
        XCTAssertEqual(notices.pending.count, 1)
        XCTAssertTrue(log.entries.contains { $0.text.hasPrefix("Request failed") })
    }

    /// A 429 cooldown refusal is logged like any failed request (IOS-41) and
    /// still raises no notice (IOS-37); the cooldown alert carries it (IOS-11).
    func testACooldownRefusalIsLoggedButRaisesNoNotice() async {
        let a = actions()
        let notices = NoticeCenter()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString)")
        let log = AppLog(directory: dir)
        a.attach(notices: notices, log: log,
                 catalogue: IncidentCatalogue(defaults: UserDefaults(suiteName: "sa-\(UUID().uuidString)")!))
        let cd = CooldownDetail(cooldown: true, requiredWaitS: 60, jumpKm: 5, reason: "long jump")

        await a.perform { throw BackendError(kind: .rejected(429), message: "long jump", cooldown: cd, technical: "HTTP 429: cooldown") }

        XCTAssertEqual(a.cooldown, cd)
        XCTAssertTrue(notices.pending.isEmpty)
        XCTAssertEqual(log.entries.map(\.text), ["Request failed: HTTP 429: cooldown"])
    }

    func testAStartForgetsIncidentAcknowledgements() async {
        let a = actions()
        let notices = NoticeCenter()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString)")
        a.attach(notices: notices, log: AppLog(directory: dir),
                 catalogue: IncidentCatalogue(defaults: UserDefaults(suiteName: "sa-\(UUID().uuidString)")!))
        notices.post(Notice(identity: "incident:5", source: .snapshot, code: nil, title: "t", message: "m",
                            remedy: nil, incidentId: 5, action: nil), userInitiated: false)
        notices.acknowledge("incident:5")

        let store = SessionStore()
        store.origin = .init(latitude: 1, longitude: 1)
        store.destinations = [.init(latitude: 2, longitude: 2)]
        await a.startWalk(store: store, skipCooldown: false)

        notices.post(Notice(identity: "incident:5", source: .snapshot, code: nil, title: "t", message: "m",
                            remedy: nil, incidentId: 5, action: nil), userInitiated: false)
        XCTAssertTrue(notices.pending.contains { $0.identity == "incident:5" })
    }
}
