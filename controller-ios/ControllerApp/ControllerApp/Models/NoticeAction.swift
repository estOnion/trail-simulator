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
