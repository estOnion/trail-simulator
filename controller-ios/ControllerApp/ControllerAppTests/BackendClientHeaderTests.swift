import XCTest
@testable import ControllerApp

final class BackendClientHeaderTests: XCTestCase {

    final class HeaderRecordingURLProtocol: URLProtocol {
        nonisolated(unsafe) static var lastRequest: URLRequest?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for r: URLRequest) -> URLRequest { r }

        override func startLoading() {
            Self.lastRequest = request
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let data = "{}".data(using: .utf8)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeClient(deviceName: String?) -> BackendClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeaderRecordingURLProtocol.self]
        let session = URLSession(configuration: config)
        let url = URL(string: "http://localhost:8080")!
        return BackendClient(baseURL: url, deviceName: deviceName, session: session)
    }

    func testGetRequestStampsDeviceNameHeader() async throws {
        let client = makeClient(deviceName: "Jack iPhone")
        // fetchStatus hits GET /api/status via getJSON
        _ = try? await client.fetchStatus()
        XCTAssertEqual(HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Device-Name"), "Jack iPhone")
    }

    func testPostJSONStampsDeviceNameHeader() async throws {
        let client = makeClient(deviceName: "Jack iPhone")
        // setSpeed hits POST /api/speed via postJSON
        _ = try? await client.setSpeed(5.0)
        XCTAssertEqual(HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Device-Name"), "Jack iPhone")
    }

    func testPostEmptyStampsDeviceNameHeader() async throws {
        let client = makeClient(deviceName: "Jack iPhone")
        _ = try? await client.pause()
        XCTAssertEqual(HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Device-Name"), "Jack iPhone")
    }

    func testSearchStampsDeviceNameHeader() async throws {
        let client = makeClient(deviceName: "Jack iPhone")
        _ = try? await client.search(query: "trail")
        XCTAssertEqual(HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Device-Name"), "Jack iPhone")
    }

    func testNoHeaderWhenDeviceNameIsNil() async throws {
        let client = makeClient(deviceName: nil)
        _ = try? await client.fetchStatus()
        XCTAssertNil(HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Device-Name"))
    }

    func testUpdateDeviceNameAppliesOnNextRequest() async throws {
        let client = makeClient(deviceName: nil)
        _ = try? await client.fetchStatus()
        XCTAssertNil(HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Device-Name"))

        await client.updateDeviceName("Jack iPhone")
        _ = try? await client.fetchStatus()
        XCTAssertEqual(HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Device-Name"), "Jack iPhone")
    }

    func testClientIdHeaderStamped() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeaderRecordingURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = BackendClient(
            baseURL: URL(string: "http://localhost:8080")!,
            deviceName: nil,
            clientId: "uuid-9",
            session: session
        )
        _ = try? await client.fetchStatus()
        XCTAssertEqual(
            HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Client-Id"),
            "uuid-9"
        )
    }

    // IOS-04: characters outside Latin-1 are percent-encoded; plain ASCII is unchanged.
    func testCurlyApostropheInClientIdAndDeviceNameIsPercentEncoded() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeaderRecordingURLProtocol.self]
        let client = BackendClient(
            baseURL: URL(string: "http://localhost:8080")!,
            deviceName: "Anna’s iPhone",
            clientId: "Anna’s iPhone",
            session: URLSession(configuration: config)
        )
        _ = try? await client.fetchStatus()
        let req = HeaderRecordingURLProtocol.lastRequest
        XCTAssertEqual(req?.value(forHTTPHeaderField: "X-Client-Id"), "Anna%E2%80%99s iPhone")
        XCTAssertEqual(req?.value(forHTTPHeaderField: "X-Device-Name"), "Anna%E2%80%99s iPhone")
    }

    func testStatusAsAnotherClientIdEncodesIt() async throws {
        let client = makeClient(deviceName: nil)
        _ = try? await client.fetchStatus(asClientId: "Anna’s iPhone")
        XCTAssertEqual(HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Client-Id"),
                       "Anna%E2%80%99s iPhone")
    }

    func testReportUploadEncodesTheClientId() async throws {
        let client = makeClient(deviceName: nil)
        let report = ClientReport(reportId: "11111111-1111-4111-8111-111111111111", code: "client.unreachable",
                                  message: "m", startedAt: Date(timeIntervalSince1970: 0),
                                  endedAt: Date(timeIntervalSince1970: 1), attempts: 1,
                                  appBuild: "1", osVersion: "iOS 26", log: nil)
        _ = try? await client.uploadReports([report], clientId: "Anna’s iPhone", sentAt: Date())
        XCTAssertEqual(HeaderRecordingURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Client-Id"),
                       "Anna%E2%80%99s iPhone")
    }

    func testPlainAsciiHeaderValuesAreSentUnchanged() {
        for plain in ["uuid-9", "Jack iPhone", "A.B_c-1 (x)", "Jack's iPhone"] {
            XCTAssertEqual(BackendClient.headerValue(plain), plain)
        }
    }
}
