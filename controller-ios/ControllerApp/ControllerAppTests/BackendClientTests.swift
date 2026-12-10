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

    // MARK: - Device check, reports and catalogue (IOS-40, IOS-35, IOS-42, IOS-36)

    private func response(_ req: URLRequest, _ status: Int, _ body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }

    func testReconnectDevicePostsToTheEndpoint() async throws {
        var seen: URLRequest?
        let client = makeClient { req in
            seen = req
            return self.response(req, 200, #"{"ok":true,"outcome":"holding"}"#)
        }
        await client.updateClientId("Jack")
        let outcome = try await client.reconnectDevice()
        XCTAssertEqual(outcome, "holding")
        XCTAssertEqual(seen?.url?.path, "/api/device/reconnect")
        XCTAssertEqual(seen?.httpMethod, "POST")
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "X-Client-Id"), "Jack")
        XCTAssertEqual(seen?.timeoutInterval, 30)
    }

    func testReconnectDeviceFallsBackOnAnOlderBackend() async throws {
        var paths: [String] = []
        let client = makeClient { req in
            paths.append(req.url!.path)
            switch req.url!.path {
            case "/api/device/reconnect": return self.response(req, 404, #"{"detail":"Not Found"}"#)
            case "/api/devices": return self.response(req, 200, #"{"devices":[]}"#)
            default: return self.response(req, 200, #"{"state":"idle","session_id":null,"current_lat":null,"current_lon":null,"target_lat":null,"target_lon":null,"speed_kmh":0,"progress_m":0,"total_m":0,"last_error":null,"cooldown_remaining_s":0,"steps_sent":0,"step_companions":[]}"#)
            }
        }
        _ = try await client.reconnectDevice()
        XCTAssertEqual(paths, ["/api/device/reconnect", "/api/devices", "/api/status"])
    }

    func testReconnectDeviceFallsBackWhenTheBackendRecordedANotFound() async throws {
        var paths: [String] = []
        let client = makeClient { req in
            paths.append(req.url!.path)
            if req.url!.path == "/api/device/reconnect" {
                return self.response(req, 404, #"{"detail":"Not Found","incident":{"id":3,"code":"request.not_found","remedy":null}}"#)
            }
            if req.url!.path == "/api/devices" { return self.response(req, 200, #"{"devices":[]}"#) }
            return self.response(req, 200, #"{"state":"idle","session_id":null,"current_lat":null,"current_lon":null,"target_lat":null,"target_lon":null,"speed_kmh":0,"progress_m":0,"total_m":0,"last_error":null,"cooldown_remaining_s":0,"steps_sent":0,"step_companions":[]}"#)
        }
        _ = try await client.reconnectDevice()
        XCTAssertEqual(paths.count, 3)
    }

    func testAnAddressingNotFoundIsNotTheMissingEndpoint() async {
        let client = makeClient { req in
            self.response(req, 404, #"{"detail":"No backend device registered","incident":{"id":4,"code":"addressing.unknown_device","remedy":null}}"#)
        }
        let e = await failure { _ = try await client.reconnectDevice() }
        XCTAssertEqual(e?.incident?.code, "addressing.unknown_device")
    }

    func testReconnectDeviceRejectionCarriesTheDeviceCode() async {
        let client = makeClient { req in
            self.response(req, 503, #"{"detail":"device: tunneld is not running","incident":{"id":9,"code":"device.tunnel_down","remedy":"Start the tunnel."}}"#)
        }
        let e = await failure { _ = try await client.reconnectDevice() }
        XCTAssertEqual(e?.kind, .rejected(503))
        XCTAssertEqual(e?.incident?.code, "device.tunnel_down")
        XCTAssertEqual(e?.message, "device: tunneld is not running")
    }

    private func sampleReport(log: [String]? = nil, code: String = "client.unreachable") -> ClientReport {
        ClientReport(reportId: "11111111-1111-4111-8111-111111111111", code: code, message: "m",
                     startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                     endedAt: Date(timeIntervalSince1970: 1_700_000_060),
                     attempts: 2, appBuild: "7", osVersion: "iOS 26", log: log)
    }

    func testUploadReportsBodyAndHeader() async throws {
        var seen: URLRequest?
        var body: [String: Any] = [:]
        let client = makeClient { req in
            seen = req
            body = (try? JSONSerialization.jsonObject(with: req.bodyData)) as? [String: Any] ?? [:]
            return self.response(req, 200, #"{"accepted":[{"report_id":"11111111-1111-4111-8111-111111111111","id":4}],"duplicates":[]}"#)
        }
        await client.updateClientId("Current")
        await client.updateDeviceName("Some iPhone")
        let result = try await client.uploadReports([sampleReport()], clientId: "Old", sentAt: Date(timeIntervalSince1970: 1_700_000_100))
        XCTAssertEqual(result.accepted.first?.id, 4)
        XCTAssertEqual(seen?.url?.path, "/api/incidents")
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "X-Client-Id"), "Old")
        XCTAssertEqual(body["sent_at"] as? String, "2023-11-14T22:15:00Z")
        let reports = body["reports"] as? [[String: Any]]
        XCTAssertEqual(reports?.count, 1)
        XCTAssertEqual(reports?[0]["report_id"] as? String, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(reports?[0]["started_at"] as? String, "2023-11-14T22:13:20Z")
        XCTAssertEqual(reports?[0]["attempts"] as? Int, 2)
        XCTAssertEqual(reports?[0]["app_build"] as? String, "7")
        XCTAssertNil(reports?[0]["log"])
    }

    func testUserReportIsSentAloneWithItsLog() async throws {
        var body: [String: Any] = [:]
        var calls = 0
        let client = makeClient { req in
            calls += 1
            body = (try? JSONSerialization.jsonObject(with: req.bodyData)) as? [String: Any] ?? [:]
            return self.response(req, 200, #"{"accepted":[{"report_id":"11111111-1111-4111-8111-111111111111","id":41}],"duplicates":[]}"#)
        }
        let id = try await client.sendUserReport(sampleReport(log: ["a", "b"], code: "client.user_report"))
        XCTAssertEqual(id, 41)
        XCTAssertEqual(calls, 1)
        let reports = body["reports"] as? [[String: Any]]
        XCTAssertEqual(reports?.count, 1)
        XCTAssertEqual(reports?[0]["code"] as? String, "client.user_report")
        XCTAssertEqual(reports?[0]["log"] as? [String], ["a", "b"])
    }

    func testUserReport422MeansAnOlderBackend() async {
        let client = makeClient { req in
            self.response(req, 422, #"{"detail":[{"loc":["body","reports",0,"log"],"msg":"extra"}]}"#)
        }
        let e = await failure { _ = try await client.sendUserReport(self.sampleReport(log: ["a"], code: "client.user_report")) }
        XCTAssertEqual(e?.status, 422)
    }

    func testFetchIncidentCodesDecodesTheCatalogue() async throws {
        let client = makeClient { req in
            XCTAssertEqual(req.url?.path, "/api/incident-codes")
            return self.response(req, 200, #"{"codes":[{"code":"route.no_route","kinds":["fault","rejection"],"remedy":"Move the pins."},{"code":"unexpected","kinds":["fault"],"remedy":null}]}"#)
        }
        let codes = try await client.fetchIncidentCodes()
        XCTAssertEqual(codes.map(\.code), ["route.no_route", "unexpected"])
        XCTAssertNil(codes[1].remedy)
    }

    func testStatusAsAnotherClientIdSpeaksAsIt() async throws {
        var seen: URLRequest?
        let client = makeClient { req in
            seen = req
            return self.response(req, 403, #"{"detail":"no device"}"#)
        }
        await client.updateClientId("Mine")
        _ = await failure { _ = try await client.fetchStatus(asClientId: "Leader") }
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "X-Client-Id"), "Leader")
    }

    // MARK: - binding refresh (IOS-45, API-40, API-41)

    func testRequestBindRefreshPostsClientAndDevice() async throws {
        var seen: URLRequest?
        var body: [String: Any] = [:]
        let client = makeClient { req in
            seen = req
            body = (try? JSONSerialization.jsonObject(with: req.bodyData)) as? [String: Any] ?? [:]
            return self.response(req, 200, #"{"ok":true,"expires_in_s":300,"attempts":3}"#)
        }
        try await client.requestBindRefresh(clientId: "Anna", udid: "UDID-A")
        XCTAssertEqual(seen?.url?.path, "/api/bind/refresh")
        XCTAssertEqual(seen?.httpMethod, "POST")
        XCTAssertEqual(body["client_id"] as? String, "Anna")
        XCTAssertEqual(body["udid"] as? String, "UDID-A")
    }

    func testConfirmBindRefreshPostsTheCode() async throws {
        var seen: URLRequest?
        var body: [String: Any] = [:]
        let client = makeClient { req in
            seen = req
            body = (try? JSONSerialization.jsonObject(with: req.bodyData)) as? [String: Any] ?? [:]
            return self.response(req, 200, #"{"ok":true}"#)
        }
        try await client.confirmBindRefresh(clientId: "Anna", udid: "UDID-A", code: "4821")
        XCTAssertEqual(seen?.url?.path, "/api/bind/refresh/confirm")
        XCTAssertEqual(seen?.httpMethod, "POST")
        XCTAssertEqual(body["client_id"] as? String, "Anna")
        XCTAssertEqual(body["udid"] as? String, "UDID-A")
        XCTAssertEqual(body["code"] as? String, "4821")
    }

    func testWrongCodeIs403WithTheRefreshDetail() async {
        let client = makeClient { req in
            self.response(req, 403, #"{"detail":{"refresh":"wrong_code","reason":"Wrong code; 2 attempts left.","attempts_left":2},"incident":{"id":9,"code":"binding.refresh_wrong_code","remedy":"r"}}"#)
        }
        let e = await failure { try await client.confirmBindRefresh(clientId: "A", udid: "U", code: "0000") }
        XCTAssertEqual(e?.status, 403)
        XCTAssertEqual(e?.refresh, BindingRefreshDetail(refresh: "wrong_code", reason: "Wrong code; 2 attempts left.", attemptsLeft: 2))
        XCTAssertEqual(e?.message, "Wrong code; 2 attempts left.")
        XCTAssertEqual(e?.incident?.code, "binding.refresh_wrong_code")
    }

    func testExpiredCodeIs410WithTheRefreshDetail() async {
        let client = makeClient { req in
            self.response(req, 410, #"{"detail":{"refresh":"expired","reason":"The code expired after 5 minutes. Request a new binding refresh.","attempts_left":0}}"#)
        }
        let e = await failure { try await client.confirmBindRefresh(clientId: "A", udid: "U", code: "0000") }
        XCTAssertEqual(e?.status, 410)
        XCTAssertEqual(e?.refresh?.refresh, "expired")
        XCTAssertEqual(e?.message, "The code expired after 5 minutes. Request a new binding refresh.")
    }

    func testAStringDetailHasNoRefreshDetail() async {
        let client = makeClient { req in self.response(req, 404, #"{"detail":"No connected device with udid 'U'."}"#) }
        let e = await failure { try await client.requestBindRefresh(clientId: "A", udid: "U") }
        XCTAssertEqual(e?.status, 404)
        XCTAssertNil(e?.refresh)
        XCTAssertEqual(e?.message, "No connected device with udid 'U'.")
    }
}

private extension URLRequest {
    /// The body, whether it was set directly or streamed by URLSession.
    var bodyData: Data {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data()
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buf.deallocate() }
        while stream.hasBytesAvailable {
            let n = stream.read(buf, maxLength: 4096)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }
}
