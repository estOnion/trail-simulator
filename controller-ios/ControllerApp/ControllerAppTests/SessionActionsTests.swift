import XCTest
@testable import ControllerApp

/// The line under the controls (IOS-12): words, never a dump.
@MainActor
final class SessionActionsTests: XCTestCase {

    private func actions() -> SessionActions {
        SessionActions(client: BackendClient(baseURL: URL(string: "http://stub.local")!))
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
}
