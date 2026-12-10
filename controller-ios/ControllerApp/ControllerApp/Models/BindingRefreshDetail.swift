import Foundation

/// The detail of a refused binding refresh confirmation (API-41, IOS-45).
struct BindingRefreshDetail: Codable, Equatable, Sendable {
    /// wrong_code, voided, expired or not_pending.
    let refresh: String
    let reason: String
    let attemptsLeft: Int

    enum CodingKeys: String, CodingKey {
        case refresh
        case reason
        case attemptsLeft = "attempts_left"
    }
}
