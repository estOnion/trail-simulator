import Foundation

/// A failed backend request, classified once (IOS-33). The raw system text
/// stays in `technical` for the app log; screens only ever show `message`.
struct BackendError: Error, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case unanswered(Int)   // URLError code; no HTTP answer (ADR-0050)
        case undecodable       // an answer the app cannot decode
        case rejected(Int)     // HTTP status >= 400
        case notSent           // never left the app
    }

    let kind: Kind
    /// The backend's `detail` as text, or the reason in words.
    let message: String
    /// Body `incident` of a rejection (API-03); nil from an older backend.
    var incident: IncidentRef? = nil
    /// A 429 whose detail is a cooldown object (IOS-11).
    var cooldown: CooldownDetail? = nil
    /// A refused binding refresh confirmation (IOS-45).
    var refresh: BindingRefreshDetail? = nil
    /// Raw error text, for the app log only (IOS-41).
    var technical: String = ""

    /// The HTTP status of a rejection.
    var status: Int? {
        if case .rejected(let s) = kind { return s }
        return nil
    }

    /// The URLError code of an unanswered request.
    var urlErrorCode: Int? {
        if case .unanswered(let c) = kind { return c }
        return nil
    }

    /// An unanswered request, in words.
    static func unanswered(_ error: URLError) -> BackendError {
        BackendError(kind: .unanswered(error.errorCode),
                     message: reason(forURLErrorCode: error.errorCode, fallback: error.localizedDescription),
                     technical: String(describing: error))
    }

    static func undecodable(_ technical: String) -> BackendError {
        BackendError(kind: .undecodable,
                     message: "Unreadable answer from the backend",
                     technical: technical)
    }

    static func notSent(_ message: String) -> BackendError {
        BackendError(kind: .notSent, message: message, technical: message)
    }

    /// Reasons in words for the URL errors people meet (IOS-33).
    static func reason(forURLErrorCode code: Int, fallback: String) -> String {
        switch URLError.Code(rawValue: code) {
        case .timedOut: return "request timed out"
        case .cannotConnectToHost: return "host refused connection"
        case .cannotFindHost, .dnsLookupFailed: return "host not found"
        case .notConnectedToInternet: return "no network"
        case .networkConnectionLost: return "connection lost"
        case .appTransportSecurityRequiresSecureConnection: return "blocked by App Transport Security"
        default: return fallback
        }
    }

    /// The line under the controls for a failed request (IOS-12).
    var controlLine: String {
        switch kind {
        case .rejected(let status): return "Server \(status): \(message)"
        case .unanswered: return "Network: \(message)"
        case .undecodable: return "Unreadable answer from the backend"
        case .notSent: return message
        }
    }
}
