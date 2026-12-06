import Foundation
import Combine

/// Something that can fetch the backend's incident code catalogue.
protocol IncidentCodeFetching: Sendable {
    func fetchIncidentCodes() async throws -> [CatalogueEntry]
}

/// The backend's incident code catalogue, kept across launches so remedies
/// show while the backend is unreachable (IOS-36).
@MainActor
final class IncidentCatalogue: ObservableObject {
    @Published private(set) var entries: [String: CatalogueEntry] = [:]

    private let defaults: UserDefaults
    private var fetchedThisLaunch = false
    private static let key = "incident.catalogue"

    /// Remedies for the `client.*` codes when nothing is cached: these are the
    /// failures the phone can have before it ever reaches a backend.
    static let builtInClientRemedies: [String: String] = [
        "client.unreachable": "If the host was down or asleep, keep it awake or restart the backend; if it was up, check the phone and host share a network and the backend URL in Settings.",
        "client.live_dropped": "The live connection dropped and came back; if this repeats, check Wi-Fi signal and whether the host sleeps.",
        "client.timeout": "The backend answered too slowly; check the host's load and the network.",
        "client.undecodable": "The app and backend versions probably differ; update both.",
        "client.user_report": "The user sent this from the Controller app's log screen; read the app log below for what the app saw.",
    ]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let list = try? JSONDecoder().decode([CatalogueEntry].self, from: data) {
            entries = Dictionary(list.map { ($0.code, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// The cached remedy for a code, else the built-in one for a `client.*`
    /// code, else none.
    func remedy(for code: String?) -> String? {
        guard let code else { return nil }
        if let cached = entries[code]?.remedy, !cached.isEmpty { return cached }
        return Self.builtInClientRemedies[code]
    }

    /// Whether a fetch is still wanted this launch.
    var needsRefresh: Bool { !fetchedThisLaunch }

    /// Fetches the catalogue once per launch, the first time it can. A failed
    /// fetch changes nothing; it may be tried again only when it got no answer,
    /// so a backend without the endpoint is asked once.
    func refreshOnce(using fetcher: IncidentCodeFetching) async {
        guard !fetchedThisLaunch else { return }
        fetchedThisLaunch = true
        do {
            let list = try await fetcher.fetchIncidentCodes()
            entries = Dictionary(list.map { ($0.code, $0) }, uniquingKeysWith: { a, _ in a })
            if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: Self.key) }
        } catch let e as BackendError {
            if e.urlErrorCode != nil || e.kind == .notSent { fetchedThisLaunch = false }
        } catch {
            fetchedThisLaunch = false
        }
    }
}
