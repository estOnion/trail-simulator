import Foundation

/// What a notice's one action button does (IOS-38).
enum NoticeAction: Equatable, Sendable {
    case resetPins, tryAgain, checkAgain, openSettingsTab, openAdminPanel
    case openIOSSettings, stopWalk, resetGPS, retryNow, reconnectSteps

    var title: String {
        switch self {
        case .resetPins: return "Reset pins"
        case .tryAgain: return "Try again"
        case .checkAgain: return "Check again"
        case .openSettingsTab: return "Open Settings tab"
        case .openAdminPanel: return "Open admin panel"
        case .openIOSSettings: return "Open iOS Settings"
        case .stopWalk: return "Stop walk"
        case .resetGPS: return "Reset GPS"
        case .retryNow: return "Retry now"
        case .reconnectSteps: return "Reconnect steps"
        }
    }
}

/// What the app does for each incident code (IOS-38, ADR-0058). Decided from
/// the code alone, never from message text.
enum ActionTable {
    struct Row: Equatable {
        /// The banner's title; nil when the title comes from elsewhere (the
        /// network diagnosis) or the code raises no banner.
        let title: String?
        let action: NoticeAction?
    }

    /// Every code in the backend's catalogue has a row; `tests/test_app_action_table.py`
    /// reads this file and fails when a new backend code has none.
    static let entries: [String: Row] = [
        "route.no_route": Row(title: "No walkable route between the pins", action: .resetPins),
        "route.rejected": Row(title: "The router rejected the pins", action: .resetPins),
        "route.service_down": Row(title: "Routing service unavailable", action: .tryAgain),
        "device.tunnel_down": Row(title: "The host's tunnel to the iPhone is down", action: .checkAgain),
        "device.not_reachable": Row(title: "The host cannot see this iPhone", action: .checkAgain),
        "device.connection_lost": Row(title: "The host lost its connection to the iPhone", action: .checkAgain),
        "device.multiple": Row(title: "Several iPhones are on the host's tunnel", action: nil),
        "device.adb": Row(title: "Android problem on the host", action: nil),
        "session.auto_resume_failed": Row(title: "Auto-resume could not restart the walk", action: .resetGPS),
        "session.already_active": Row(title: "A walk is already active", action: .stopWalk),
        "session.reset_while_active": Row(title: "Stop the walk before resetting", action: .stopWalk),
        "session.not_active": Row(title: "No walk to change", action: nil),
        // No banner: the cooldown alert (IOS-11) and the pill's alert (IOS-14) cover these.
        "safety.cooldown": Row(title: nil, action: nil),
        "safety.speed_cap": Row(title: nil, action: nil),
        "safety.jump_cap": Row(title: nil, action: nil),
        "addressing.no_devices": Row(title: "The host has no phone connected", action: .checkAgain),
        "addressing.client_unmatched": Row(title: "This client ID matches no device", action: .openSettingsTab),
        "addressing.unknown_device": Row(title: "The saved device is gone", action: .openSettingsTab),
        "addressing.ambiguous": Row(title: "Several phones are connected", action: .openSettingsTab),
        "addressing.device_held": Row(title: "Another client holds this iPhone", action: .openAdminPanel),
        "binding.conflict": Row(title: "That client ID or phone is already paired", action: .openAdminPanel),
        "binding.unknown_device": Row(title: "That phone is no longer connected", action: nil),
        // The screens that show these (Settings, IOS-45) already hold Save UUID.
        "binding.refresh_wrong_code": Row(title: "That code is wrong", action: nil),
        "binding.refresh_voided": Row(title: "Too many wrong codes", action: nil),
        "binding.refresh_expired": Row(title: "The code expired", action: nil),
        "binding.refresh_not_pending": Row(title: "No binding refresh is waiting", action: nil),
        "follow.unknown_client": Row(title: "That leader is no longer bound", action: nil),
        "follow.self": Row(title: "A phone cannot follow itself", action: nil),
        "geocode.service_down": Row(title: "Address search is unavailable", action: nil),
        "request.invalid": Row(title: "The backend refused a value the app sent", action: nil),
        "request.not_found": Row(title: "The backend is older than this app", action: nil),
        // The title and action of these two come from the network diagnosis (IOS-39).
        "client.unreachable": Row(title: nil, action: nil),
        "client.timeout": Row(title: nil, action: nil),
        "client.live_dropped": Row(title: "Connection restored", action: nil),
        "client.undecodable": Row(title: "The app cannot read the backend's answers", action: nil),
        // What the user sends from the log screen; never raised as a notice.
        "client.user_report": Row(title: nil, action: nil),
        "unexpected": Row(title: "Unexpected backend error", action: nil),
    ]

    /// Codes whose notice is never raised from a status snapshot (IOS-37).
    static let silentInSnapshots: Set<String> = ["safety.cooldown", "safety.speed_cap", "safety.jump_cap"]

    enum Context { case session, request }

    /// An unknown code (a newer backend) or none (an older one) gets a generic
    /// title and no action.
    static func title(for code: String?, context: Context) -> String {
        if let code, let title = entries[code]?.title { return title }
        return context == .session ? "Session error" : "Request failed"
    }

    static func action(for code: String?) -> NoticeAction? {
        guard let code else { return nil }
        return entries[code]?.action
    }

    /// What the app knows when deciding whether an action can work right now.
    struct Situation {
        var state: SessionState
        var pinStage: SessionStore.PinStage
        var hasPin: Bool
        var hasPosition: Bool
        var inFlight: Bool
        var following: Bool
        var backendURL: URL?
    }

    /// An action is offered only when it can work (IOS-38).
    @MainActor
    static func isPossible(_ action: NoticeAction, in s: Situation) -> Bool {
        switch action {
        case .tryAgain:
            return s.state.canTryAgain(pinStage: s.pinStage, inFlight: s.inFlight, following: s.following)
        case .stopWalk:
            return s.state.showsStop && !s.following
        case .resetGPS:
            return s.state.showsResetGPS(hasPosition: s.hasPosition) && !s.following
        case .resetPins:
            return s.hasPin
        case .openAdminPanel:
            return ObservatoryLinks.adminURL(base: s.backendURL) != nil
        case .checkAgain, .openSettingsTab, .openIOSSettings, .retryNow, .reconnectSteps:
            return true
        }
    }
}

/// Where "Open in Observatory" and "Open admin panel" go (IOS-43).
enum ObservatoryLinks {
    private static func web(_ base: URL?) -> String? {
        guard let base, let scheme = base.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        var s = base.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    static func observatoryURL(base: URL?, incident: Int) -> URL? {
        web(base).flatMap { URL(string: $0 + "/observatory?incident=\(incident)") }
    }

    static func adminURL(base: URL?) -> URL? {
        web(base).flatMap { URL(string: $0 + "/") }
    }
}
