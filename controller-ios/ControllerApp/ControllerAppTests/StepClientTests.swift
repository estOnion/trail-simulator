import XCTest
@testable import ControllerApp

/// STP-30: a stream the app closed itself raises nothing.
@MainActor
final class StepClientTests: XCTestCase {

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    func testOwnDisconnectSetsNoError() async throws {
        let server = try TinyWebSocketServer()
        defer { server.stop() }
        let client = StepClient()
        client.connect(baseURL: URL(string: "http://127.0.0.1:\(server.port)")!, clientId: "Jack") { _ in }
        await waitUntil { client.connected }
        client.disconnect()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(client.lastError)
        XCTAssertNil(client.streamDropped)
        XCTAssertFalse(client.connected)
    }

    func testAStreamThatDropsOnItsOwnIsReported() async throws {
        let server = try TinyWebSocketServer()
        defer { server.stop() }
        server.onConnect = { peer in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { peer.close() }
        }
        let client = StepClient()
        client.connect(baseURL: URL(string: "http://127.0.0.1:\(server.port)")!, clientId: "Jack") { _ in }
        await waitUntil { client.streamDropped != nil }
        XCTAssertNotNil(client.streamDropped)
        XCTAssertNotNil(client.lastError)
    }
}
