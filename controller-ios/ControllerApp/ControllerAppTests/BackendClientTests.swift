import XCTest
@testable import ControllerApp

final class BackendClientTests: XCTestCase {

    // URLProtocol stub so tests run without a real backend.
    final class StubURLProtocol: URLProtocol {
        static var handler: ((URLRequest) -> (HTTPURLResponse, Data))?
        /// When set, the request fails with this error and gets no answer.
        static var failure: URLError?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for r: URLRequest) -> URLRequest { r }
        override func startLoading() {
            if let failure = Self.failure {
                client?.urlProtocol(self, didFailWithError: failure)
                return
            }
            guard let h = Self.handler else { return }
            let (resp, data) = h(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func makeClient(_ handler: @escaping (URLRequest) -> (HTTPURLResponse, Data)) -> BackendClient {
        StubURLProtocol.handler = handler
        StubURLProtocol.failure = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        return BackendClient(baseURL: URL(string: "http://stub.local")!, session: session)
    }

    func testFetchStatusDecodesSnapshot() async throws {
        let json = #"{"state":"idle","session_id":null,"current_lat":null,"current_lon":null,"target_lat":null,"target_lon":null,"speed_kmh":0,"progress_m":0,"total_m":0,"last_error":null,"cooldown_remaining_s":0,"steps_sent":0,"step_companions":[]}"#.data(using: .utf8)!
        let client = makeClient { req in
            XCTAssertEqual(req.url?.path, "/api/status")
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
        }
        let snap = try await client.fetchStatus()
        XCTAssertEqual(snap.state, .idle)
    }

    func testStartSession409IsARejectionWithItsDetail() async {
        let body = #"{"detail":"session already active"}"#.data(using: .utf8)!
        let client = makeClient { req in
            (HTTPURLResponse(url: req.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!, body)
        }
        let req = SessionStartRequest(startLat: 0, startLon: 0, destinations: [.init(lat: 1, lon: 1)], speedKmh: 4, loop: false, skipCooldown: false)
        do {
            _ = try await client.startSession(req)
            XCTFail("expected throw")
        } catch let error as BackendError {
            XCTAssertEqual(error.kind, .rejected(409))
            XCTAssertEqual(error.message, "session already active")
        } catch { XCTFail("wrong error type: \(error)") }
    }

    func testStartSession429CarriesTheCooldown() async {
        let body = #"{"detail":{"cooldown":true,"required_wait_s":3600,"jump_km":50,"reason":"long jump"}}"#.data(using: .utf8)!
        let client = makeClient { req in
            (HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!, body)
        }
        let req = SessionStartRequest(startLat: 0, startLon: 0, destinations: [.init(lat: 1, lon: 1)], speedKmh: 4, loop: false, skipCooldown: false)
        do {
            _ = try await client.startSession(req)
            XCTFail("expected throw")
        } catch let error as BackendError {
            XCTAssertEqual(error.kind, .rejected(429))
            XCTAssertEqual(error.cooldown?.requiredWaitS, 3600)
            XCTAssertEqual(error.cooldown?.reason, "long jump")
        } catch { XCTFail("wrong error: \(error)") }
    }

    func testRetarget409IsARejectionWithItsDetail() async {
        let body = #"{"detail":"no active session"}"#.data(using: .utf8)!
        let client = makeClient { req in
            (HTTPURLResponse(url: req.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!, body)
        }
        let req = RetargetRequest(destinations: [.init(lat: 1, lon: 1)], loop: nil)
        do {
            _ = try await client.retarget(req)
            XCTFail("expected throw")
        } catch let error as BackendError {
            XCTAssertEqual(error.kind, .rejected(409))
            XCTAssertEqual(error.message, "no active session")
        } catch { XCTFail("wrong error: \(error)") }
    }

    func testRetarget502IsARejectionWithItsDetail() async {
        let body = #"{"detail":"OSRM unreachable"}"#.data(using: .utf8)!
        let client = makeClient { req in
            (HTTPURLResponse(url: req.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!, body)
        }
        let req = RetargetRequest(destinations: [.init(lat: 1, lon: 1)], loop: nil)
        do {
            _ = try await client.retarget(req)
            XCTFail("expected throw")
        } catch let error as BackendError {
            XCTAssertEqual(error.kind, .rejected(502))
            XCTAssertEqual(error.message, "OSRM unreachable")
        } catch { XCTFail("wrong error: \(error)") }
    }

    func testResetPostsToResetEndpoint() async throws {
        let body = #"{"ok":true}"#.data(using: .utf8)!
        let client = makeClient { req in
            XCTAssertEqual(req.url?.path, "/api/reset")
            XCTAssertEqual(req.httpMethod, "POST")
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        try await client.reset()
    }

    func testSearchEncodesQuery() async throws {
        let body = #"{"results":[{"display_name":"Tokyo, Japan","lat":35.68,"lon":139.69,"type":"city"}]}"#.data(using: .utf8)!
        let client = makeClient { req in
            XCTAssertEqual(req.url?.path, "/api/search")
            XCTAssertTrue(req.url?.query?.contains("q=Tokyo") ?? false)
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let res = try await client.search(query: "Tokyo")
        XCTAssertEqual(res.first?.displayName, "Tokyo, Japan")
    }

    // MARK: - Classification (IOS-33)

    private func failure(of block: () async throws -> Void) async -> BackendError? {
        do { try await block(); return nil } catch let e as BackendError { return e } catch { return nil }
    }

    func testConnectionFailureIsUnansweredWithItsCode() async {
        let client = makeClient { req in (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data()) }
        StubURLProtocol.failure = URLError(.cannotConnectToHost)
        let e = await failure { _ = try await client.fetchStatus() }
        XCTAssertEqual(e?.kind, .unanswered(URLError.cannotConnectToHost.rawValue))
        XCTAssertEqual(e?.message, "host refused connection")
        XCTAssertFalse(e?.technical.isEmpty ?? true)
    }

    func testGarbageBodyIsUndecodable() async {
        let client = makeClient { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("not json".utf8))
        }
        let e = await failure { _ = try await client.fetchStatus() }
        XCTAssertEqual(e?.kind, .undecodable)
        XCTAssertEqual(e?.message, "Unreadable answer from the backend")
    }

    func testRejectionCarriesStatusDetailAndIncident() async {
        let body = Data(#"{"detail":"session already active","incident":{"id":12,"code":"session.already_active","remedy":"Stop the current walk."}}"#.utf8)
        let client = makeClient { req in
            (HTTPURLResponse(url: req.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!, body)
        }
        let e = await failure { try await client.stop() }
        XCTAssertEqual(e?.kind, .rejected(409))
        XCTAssertEqual(e?.message, "session already active")
        XCTAssertEqual(e?.incident, IncidentRef(id: 12, code: "session.already_active", remedy: "Stop the current walk."))
    }

    func testRejectionWithoutIncidentFromAnOlderBackend() async {
        let body = Data(#"{"detail":"nope"}"#.utf8)
        let client = makeClient { req in
            (HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, body)
        }
        let e = await failure { try await client.stop() }
        XCTAssertEqual(e?.kind, .rejected(400))
        XCTAssertNil(e?.incident)
        let none = makeClient { req in
            (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let bare = await failure { try await none.stop() }
        XCTAssertEqual(bare?.message, "no detail from server")
    }

    func testReasonInWords() {
        func words(_ c: URLError.Code) -> String {
            BackendError.reason(forURLErrorCode: c.rawValue, fallback: "system text")
        }
        XCTAssertEqual(words(.timedOut), "request timed out")
        XCTAssertEqual(words(.cannotConnectToHost), "host refused connection")
        XCTAssertEqual(words(.cannotFindHost), "host not found")
        XCTAssertEqual(words(.notConnectedToInternet), "no network")
        XCTAssertEqual(words(.networkConnectionLost), "connection lost")
        XCTAssertEqual(words(.appTransportSecurityRequiresSecureConnection), "blocked by App Transport Security")
        XCTAssertEqual(words(.badServerResponse), "system text")
    }

    func testRequestsGiveUpAfterFifteenSeconds() async throws {
        var seen: TimeInterval = 0
        let client = makeClient { req in
            seen = req.timeoutInterval
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"ok":true}"#.utf8))
        }
        try await client.pause()
        XCTAssertEqual(seen, 15)
    }

    func testObserverSeesAnsweredUnansweredAndUnreadable() async {
        final class Box: @unchecked Sendable { var seen: [AttemptOutcome] = [] }
        let box = Box()
        let client = makeClient { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("junk".utf8))
        }
        await client.setAttemptObserver { box.seen.append($0) }
        _ = await failure { _ = try await client.fetchStatus() }          // 200, unreadable
        StubURLProtocol.failure = URLError(.timedOut)
        _ = await failure { _ = try await client.fetchStatus() }          // no answer
        StubURLProtocol.failure = nil
        StubURLProtocol.handler = { req in
            (HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!, Data())
        }
        _ = await failure { _ = try await client.fetchStatus() }          // refused, still an answer
        XCTAssertEqual(box.seen, [.answered(readable: false), .unanswered(URLError.timedOut.rawValue), .answered(readable: true)])
    }
}
