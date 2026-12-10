import Foundation

/// Whether a client ID matches a device name, by the backend's rule (DEV-17,
/// ADR-0063): equal, or equal when the apostrophe forms `'` `’` `‘` `` ` `` `´`
/// count as one character, case is ignored and whitespace is trimmed and
/// collapsed. The app uses it only for the hint (IOS-44); the backend decides.
enum NameMatch {
    private static let apostrophes: Set<Character> = ["’", "‘", "`", "´"]

    static func normalize(_ name: String) -> String {
        let mapped = String(name.map { apostrophes.contains($0) ? "'" : $0 })
        return mapped.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The name `text` matches: an exact one wins, else the only name that is
    /// equal loosely; two or more loose matches match nothing.
    static func match(_ text: String, in names: [String]) -> String? {
        if let exact = names.first(where: { $0 == text }) { return exact }
        let wanted = normalize(text)
        let loose = names.filter { normalize($0) == wanted }
        return loose.count == 1 ? loose[0] : nil
    }
}
