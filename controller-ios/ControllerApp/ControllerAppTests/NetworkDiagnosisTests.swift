import XCTest
@testable import ControllerApp

/// IOS-39: the first matching row decides.
final class NetworkDiagnosisTests: XCTestCase {

    private let wifi = PathSummary(hasNetwork: true, isWiFi: true, vpnActive: false)
    private let cellular = PathSummary(hasNetwork: true, isWiFi: false, vpnActive: false)
    private let offline = PathSummary(hasNetwork: false, isWiFi: false, vpnActive: false)
    private let vpn = PathSummary(hasNetwork: true, isWiFi: true, vpnActive: true)


    private func d(_ c: URLError.Code?, _ path: PathSummary, _ host: HostKind, sim: Bool = false) -> Diagnosis {
        NetworkDiagnosis.diagnose(errorCode: c?.rawValue, path: path, host: host, isSimulator: sim)
    }

    // MARK: host kinds

    func testHostKinds() {
        let kinds: [(String, HostKind)] = [
            ("localhost", .thisPhone), ("127.0.0.1", .thisPhone), ("127.3.4.5", .thisPhone), ("::1", .thisPhone), ("[::1]", .thisPhone),
            ("100.64.0.1", .tailscale), ("100.127.255.255", .tailscale), ("100.128.0.1", .other), ("100.63.0.1", .other),
            ("fd7a:115c:a1e0::1", .tailscale), ("fd7a:115c:a1e0:ab12::9", .tailscale), ("mac.tail1234.ts.net", .tailscale),
            ("192.168.1.50", .local), ("10.0.0.7", .local), ("172.16.0.1", .local), ("172.31.9.9", .local), ("172.32.0.1", .other),
            ("169.254.10.10", .local), ("fe80::1", .local), ("fd00::5", .local),
            ("macbook.local", .local), ("macbook", .local),
            ("example.com", .other), ("8.8.8.8", .other), ("2001:db8::1", .other),
        ]
        for (host, expected) in kinds {
            XCTAssertEqual(NetworkDiagnosis.hostKind(of: host), expected, host)
        }
    }

    // MARK: one test per row

    func testUrlInvalid() {
        XCTAssertEqual(d(.badURL, wifi, .local).code, "local.url_invalid")
        XCTAssertEqual(d(.unsupportedURL, wifi, .other).code, "local.url_invalid")
        XCTAssertEqual(d(.badURL, wifi, .local).action, .openSettingsTab)
    }

    func testAtsBlocked() {
        let r = d(.appTransportSecurityRequiresSecureConnection, wifi, .other)
        XCTAssertEqual(r.code, "local.ats_blocked")
        XCTAssertEqual(r.action, .openSettingsTab)
    }

    func testUrlLoopbackOnlyOnARealDevice() {
        XCTAssertEqual(d(.cannotConnectToHost, wifi, .thisPhone).code, "local.url_loopback")
        XCTAssertEqual(d(.cannotConnectToHost, wifi, .thisPhone).action, .openSettingsTab)
        XCTAssertNotEqual(d(.cannotConnectToHost, wifi, .thisPhone, sim: true).code, "local.url_loopback")
    }

    func testNoNetwork() {
        let r = d(.notConnectedToInternet, offline, .local)
        XCTAssertEqual(r.code, "local.no_network")
        XCTAssertEqual(r.action, .openIOSSettings)
    }

    func testVpnOff() {
        let r = d(.timedOut, wifi, .tailscale)
        XCTAssertEqual(r.code, "local.vpn_off")
        XCTAssertEqual(r.action, .retryNow)
        XCTAssertNotEqual(d(.timedOut, vpn, .tailscale).code, "local.vpn_off")
    }

    func testCellularOnly() {
        let r = d(.timedOut, cellular, .local)
        XCTAssertEqual(r.code, "local.cellular_only")
        XCTAssertEqual(r.action, .openIOSSettings)
    }

    func testNetworkDenied() {
        let r = d(.notConnectedToInternet, wifi, .local)
        XCTAssertEqual(r.code, "local.network_denied")
        XCTAssertEqual(r.title, "iOS is blocking Local Network access for TrailController")
        XCTAssertEqual(r.action, .openIOSSettings)
        XCTAssertNotEqual(d(.timedOut, wifi, .local).code, "local.network_denied")
    }

    func testPortClosed() {
        let r = d(.cannotConnectToHost, wifi, .local)
        XCTAssertEqual(r.code, "local.port_closed")
        XCTAssertEqual(r.action, .retryNow)
    }

    func testHostSilent() {
        let r = d(.timedOut, wifi, .local)
        XCTAssertEqual(r.code, "local.host_silent")
        XCTAssertEqual(r.action, .retryNow)
        XCTAssertEqual(d(nil, wifi, .other).code, "local.host_silent")
    }

    // MARK: order and the VPN note

    func testRowOrder() {
        // A bad URL beats everything, ATS beats loopback, loopback beats no network.
        XCTAssertEqual(d(.badURL, offline, .thisPhone).code, "local.url_invalid")
        XCTAssertEqual(d(.appTransportSecurityRequiresSecureConnection, offline, .thisPhone).code, "local.ats_blocked")
        XCTAssertEqual(d(.timedOut, offline, .thisPhone).code, "local.url_loopback")
        XCTAssertEqual(d(.timedOut, offline, .tailscale).code, "local.no_network")
        // No network beats the Tailscale and cellular rows; those beat port closed.
        XCTAssertEqual(d(.cannotConnectToHost, wifi, .tailscale).code, "local.vpn_off")
        XCTAssertEqual(d(.cannotConnectToHost, cellular, .local).code, "local.cellular_only")
    }

    func testTheVpnNoteIsAddedForALocalAddress() {
        let r = d(.timedOut, vpn, .local)
        XCTAssertEqual(r.code, "local.host_silent")
        XCTAssertNotNil(r.note)
        XCTAssertTrue(r.text.contains("VPN"))
        XCTAssertNil(d(.timedOut, wifi, .local).note)
        XCTAssertNil(d(.timedOut, vpn, .other).note)
    }

    // MARK: Test connection text (IOS-21)

    func testProbeTextForEachClassification() {
        let rejected = BackendError(kind: .rejected(403), message: "no device",
                                    incident: IncidentRef(id: 1, code: "addressing.no_devices", remedy: "Connect the phone."))
        XCTAssertEqual(NetworkDiagnosis.probeText(rejected, diagnosis: nil),
                       "Backend reachable but rejected the request (HTTP 403): no device\nConnect the phone.")
        let plain = BackendError(kind: .rejected(500), message: "boom")
        XCTAssertEqual(NetworkDiagnosis.probeText(plain, diagnosis: nil),
                       "Backend reachable but rejected the request (HTTP 500): boom")

        let unanswered = BackendError.unanswered(URLError(.timedOut))
        let diag = d(.timedOut, wifi, .local)
        XCTAssertEqual(NetworkDiagnosis.probeText(unanswered, diagnosis: diag),
                       "Can't reach backend — request timed out\n" + diag.text)

        XCTAssertEqual(NetworkDiagnosis.probeText(BackendError.undecodable("x"), diagnosis: nil),
                       "Backend answered, but the app cannot read it; the app and backend versions probably differ")
    }
}
