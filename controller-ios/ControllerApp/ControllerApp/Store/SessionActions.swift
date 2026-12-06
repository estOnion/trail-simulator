import Foundation
import Combine
import CoreLocation

/// The session requests the Map tab sends (start, pause, resume, stop, reset)
/// and the state around them: the in-flight flag, the cooldown prompt and the
/// failure text. One instance is shared by the controls row and the state
/// pill's "Try again" (IOS-14), so both go through the same start request,
/// gating and error handling.
@MainActor
final class SessionActions: ObservableObject {
    let client: BackendClient

    @Published private(set) var inFlight: Bool = false
    @Published var cooldown: CooldownDetail? = nil
    @Published var errorMessage: String? = nil

    init(client: BackendClient) {
        self.client = client
    }

    /// Sends the same start that the Walk button sends. A no-op without an
    /// origin and a destination.
    @discardableResult
    func startWalk(store: SessionStore, skipCooldown: Bool) async -> Bool {
        guard let o = store.origin, !store.destinations.isEmpty else { return false }
        let dests = store.destinations.map { Destination(lat: $0.latitude, lon: $0.longitude) }
        let speed = store.speedKmh
        store.clearBreadcrumb()
        return await perform {
            let req = SessionStartRequest(
                startLat: o.latitude, startLon: o.longitude,
                destinations: dests,
                speedKmh: speed,
                loop: false,
                skipCooldown: skipCooldown
            )
            _ = try await self.client.startSession(req)
        }
    }

    /// Called for every failed request the user made, except a cooldown
    /// refusal (IOS-11), so the notice center can raise its notice (IOS-37).
    var onFailure: ((BackendError) -> Void)? = nil

    /// Runs one request. Returns whether it succeeded.
    @discardableResult
    func perform(_ block: @escaping () async throws -> Void) async -> Bool {
        inFlight = true; errorMessage = nil; defer { inFlight = false }
        do {
            try await block()
            return true
        } catch {
            let failure = (error as? BackendError) ?? BackendError.notSent(error.localizedDescription)
            if let d = failure.cooldown {
                cooldown = d
            } else {
                errorMessage = failure.controlLine
                onFailure?(failure)
            }
            return false
        }
    }
}
