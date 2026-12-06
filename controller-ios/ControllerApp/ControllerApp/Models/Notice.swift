import Foundation

/// One error the app shows in the banner until the user taps "Got it" (IOS-37).
struct Notice: Identifiable, Equatable {
    /// Where a notice came from. A snapshot, the connection and an app-local
    /// problem are passive; a request the user made is not.
    enum Source: Equatable { case snapshot, connection, appLocal, request }

    /// `incident:<id>`, `connection`, an app-local code, or the message text.
    var identity: String
    var id: String { identity }
    var source: Source
    var code: String?
    var title: String
    var message: String
    var remedy: String?
    var incidentId: Int?
    var action: NoticeAction?
    /// The problem ended without the user: the notice says so and loses its action.
    var resolved = false

    static func incidentIdentity(_ id: Int) -> String { "incident:\(id)" }

    /// The notice for a failed request the user made. The remedy comes from the
    /// body's incident reference, else from the cached catalogue.
    static func failure(_ e: BackendError, source: Source = .request, remedyFor: (String?) -> String?) -> Notice {
        let code = e.incident?.code
        let identity = e.incident.map { incidentIdentity($0.id) } ?? e.message
        return Notice(identity: identity, source: source, code: code,
                      title: ActionTable.title(for: code, context: .request),
                      message: e.message,
                      remedy: e.incident?.remedy ?? remedyFor(code),
                      incidentId: e.incident?.id,
                      action: ActionTable.action(for: code))
    }

    /// The notice for a status snapshot of this phone's own session, or nil
    /// when it carries no error or its code is one that raises no banner.
    static func session(_ snap: StatusSnapshot, remedyFor: (String?) -> String?) -> Notice? {
        guard let message = snap.lastError, !message.isEmpty else { return nil }
        let code = snap.lastIncident?.code
        if let code, ActionTable.silentInSnapshots.contains(code) { return nil }
        // A cooldown refusal is first broadcast with its reason and no incident
        // reference; the cooldown alert (IOS-11) already covers it.
        if snap.lastIncident == nil && snap.cooldownRemainingS > 0 { return nil }
        let identity = snap.lastIncident.map { incidentIdentity($0.id) } ?? message
        return Notice(identity: identity, source: .snapshot, code: code,
                      title: ActionTable.title(for: code, context: .session),
                      message: message,
                      remedy: snap.lastIncident?.remedy ?? remedyFor(code),
                      incidentId: snap.lastIncident?.id,
                      action: ActionTable.action(for: code))
    }
}

// MARK: - App-local problems (IOS-29, STP-30)

/// A problem only the phone can see: location, the steps stream, HealthKit.
enum LocalProblem: String, Equatable {
    case locationDenied = "local.location_denied"
    case stepsStream = "local.steps_stream"
    case healthUnavailable = "local.healthkit_unavailable"
    case healthDenied = "local.healthkit_denied"
    case healthWriteFailed = "local.healthkit_write_failed"

    var title: String {
        switch self {
        case .locationDenied: return "Location access is off"
        case .stepsStream: return "The steps stream dropped"
        case .healthUnavailable: return "Health data is unavailable"
        case .healthDenied: return "Health write access is off"
        case .healthWriteFailed: return "Writing steps to Health failed"
        }
    }

    var action: NoticeAction? {
        switch self {
        case .locationDenied, .healthDenied: return .openIOSSettings
        case .stepsStream: return .reconnectSteps
        case .healthUnavailable, .healthWriteFailed: return nil
        }
    }

    /// The default message; `detail` is the system's text when there is one.
    func message(detail: String? = nil) -> String {
        switch self {
        case .locationDenied:
            return "Location is used only to centre the map on you. Allow it in the iOS Settings if you want that."
        case .stepsStream:
            return "The connection that carries steps to this phone ended on its own." + (detail.map { " (\($0))" } ?? "")
        case .healthUnavailable:
            return "Health data is not available on this device."
        case .healthDenied:
            return "TrailCompanion may not write steps to Health. Turn it on in Settings > Health > Data Access & Devices > TrailCompanion."
        case .healthWriteFailed:
            return "Saving steps to Health failed" + (detail.map { ": \($0)" } ?? ".")
        }
    }

    /// The notice for it; its identity is the local code.
    func notice(detail: String? = nil) -> Notice {
        Notice(identity: rawValue, source: .appLocal, code: rawValue, title: title,
               message: message(detail: detail), remedy: nil, incidentId: nil, action: action)
    }
}
