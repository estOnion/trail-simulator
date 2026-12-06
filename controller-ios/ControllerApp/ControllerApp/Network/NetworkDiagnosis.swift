import Foundation
import Network

/// What kind of machine a backend URL's host is (IOS-39).
enum HostKind: Equatable, Sendable { case thisPhone, tailscale, local, other }

/// The phone's network as far as the app can tell without any entitlement.
struct PathSummary: Equatable, Sendable {
    var hasNetwork: Bool
    var isWiFi: Bool
    /// Inferred from a tunnel interface (utun, ipsec, ppp), not read from the system.
    var vpnActive: Bool
}

/// The most likely cause of an unanswered attempt (IOS-39).
struct Diagnosis: Equatable, Sendable {
    let code: String
    let title: String
    let action: NoticeAction?
    /// Added when a VPN is in use and the URL is a local address.
    let note: String?

    var text: String { note.map { title + ". " + $0 } ?? title }
}

enum NetworkDiagnosis {

    // MARK: - Host kinds

    static func hostKind(of host: String) -> HostKind {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h.isEmpty { return .other }
        if h == "localhost" { return .thisPhone }
        if let v4 = ipv4(h) { return kind(ofIPv4: v4) }
        if h.contains(":"), let v6 = ipv6(h) { return kind(ofIPv6: v6) }
        if h.hasSuffix(".ts.net") { return .tailscale }
        if h.hasSuffix(".local") || !h.contains(".") { return .local }
        return .other
    }

    private static func ipv4(_ s: String) -> [UInt8]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for p in parts {
            guard let n = UInt8(p), !p.isEmpty else { return nil }
            out.append(n)
        }
        return out
    }

    private static func ipv6(_ s: String) -> [UInt8]? {
        var addr = in6_addr()
        guard inet_pton(AF_INET6, s, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    private static func kind(ofIPv4 b: [UInt8]) -> HostKind {
        if b[0] == 127 || b == [0, 0, 0, 0] { return .thisPhone }
        if b[0] == 100 && (64...127).contains(b[1]) { return .tailscale }
        if b[0] == 10 { return .local }
        if b[0] == 172 && (16...31).contains(b[1]) { return .local }
        if b[0] == 192 && b[1] == 168 { return .local }
        if b[0] == 169 && b[1] == 254 { return .local }
        return .other
    }

    private static func kind(ofIPv6 b: [UInt8]) -> HostKind {
        if b == [UInt8](repeating: 0, count: 15) + [1] { return .thisPhone }
        if Array(b[0..<6]) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] { return .tailscale }
        if b[0] == 0xfe && (b[1] & 0xc0) == 0x80 { return .local }
        if (b[0] & 0xfe) == 0xfc { return .local }
        return .other
    }

    // MARK: - Diagnosis

    /// The first matching row of IOS-39's table decides.
    static func diagnose(errorCode: Int?, path: PathSummary, host: HostKind, isSimulator: Bool) -> Diagnosis {
        let code = errorCode.flatMap { URLError.Code(rawValue: $0) }
        let note = (path.vpnActive && host == .local)
            ? "A VPN is active and may be carrying local traffic elsewhere."
            : nil
        func d(_ code: String, _ title: String, _ action: NoticeAction?) -> Diagnosis {
            Diagnosis(code: code, title: title, action: action, note: note)
        }
        if code == .badURL || code == .unsupportedURL {
            return d("local.url_invalid", "The backend URL is not valid", .openSettingsTab)
        }
        if code == .appTransportSecurityRequiresSecureConnection {
            return d("local.ats_blocked", "iOS blocks plain http to this host name; use the host's IP address, or https", .openSettingsTab)
        }
        if host == .thisPhone && !isSimulator {
            return d("local.url_loopback", "The backend URL still points at this iPhone", .openSettingsTab)
        }
        if !path.hasNetwork {
            return d("local.no_network", "This iPhone is offline", .openIOSSettings)
        }
        if host == .tailscale && !path.vpnActive {
            return d("local.vpn_off", "The backend URL is a Tailscale address but no VPN is active", .retryNow)
        }
        if host == .local && !path.isWiFi {
            return d("local.cellular_only", "On cellular, the host's local address cannot be reached", .openIOSSettings)
        }
        if host == .local && path.isWiFi && code == .notConnectedToInternet {
            return d("local.network_denied", "iOS is blocking Local Network access for TrailController", .openIOSSettings)
        }
        if code == .cannotConnectToHost {
            return d("local.port_closed", "The host answered, but no backend is listening on that port", .retryNow)
        }
        return d("local.host_silent", "The host did not answer: it may be on another Wi-Fi network, asleep, or at a different address", .retryNow)
    }

    /// What Test connection shows for a failed request (IOS-21). The Settings
    /// view adds an "Open iOS Settings" button when the diagnosis asks for one.
    static func probeText(_ error: BackendError, diagnosis: Diagnosis?) -> String {
        switch error.kind {
        case .rejected(let code):
            var text = "Backend reachable but rejected the request (HTTP \(code)): \(error.message)"
            if let remedy = error.incident?.remedy, !remedy.isEmpty { text += "\n" + remedy }
            return text
        case .unanswered:
            var text = "Can't reach backend — \(error.message)"
            if let diagnosis { text += "\n" + diagnosis.text }
            return text
        case .undecodable:
            return "Backend answered, but the app cannot read it; the app and backend versions probably differ"
        case .notSent:
            return "Connection failed"
        }
    }
}

/// The phone's current network, read by the connection monitor.
protocol PathWatching: AnyObject {
    var summary: PathSummary { get }
}

/// `NWPathMonitor` behind `PathWatching`. It reads no Wi-Fi name and needs no
/// entitlement (ADR-0061).
final class NWPathWatcher: PathWatching, @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var latest = PathSummary(hasNetwork: true, isWiFi: true, vpnActive: false)

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let vpn = path.availableInterfaces.contains { iface in
                iface.type == .other && ["utun", "ipsec", "ppp"].contains { iface.name.hasPrefix($0) }
            }
            let summary = PathSummary(hasNetwork: path.status == .satisfied,
                                      isWiFi: path.usesInterfaceType(.wifi),
                                      vpnActive: vpn)
            self?.lock.lock(); self?.latest = summary; self?.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "path-watcher"))
    }

    deinit { monitor.cancel() }

    var summary: PathSummary {
        lock.lock(); defer { lock.unlock() }
        return latest
    }
}
