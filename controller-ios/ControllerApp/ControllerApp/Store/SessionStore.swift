import Foundation
import CoreLocation
import Combine

@MainActor
final class SessionStore: ObservableObject {

    enum PinStage: Equatable { case origin, destination, ready }

    @Published private(set) var latest: StatusSnapshot? = nil
    /// When the latest snapshot arrived (IOS-14): the cooldown counts down from it.
    @Published private(set) var latestAt: Date? = nil
    @Published private(set) var breadcrumb: [CLLocationCoordinate2D] = []
    @Published private(set) var currentPosition: CLLocationCoordinate2D? = nil
    @Published var origin: CLLocationCoordinate2D? = nil
    @Published var destinations: [CLLocationCoordinate2D] = []
    @Published var speedKmh: Double = 4.0   // default walking pace
    @Published var lastError: BackendError? = nil

    // Bumped whenever the user picks a search result or taps "current location"
    // so MapScreen can recenter without us owning the camera.
    @Published var cameraFocus: CameraFocus? = nil

    // User-controlled connection toggle. Drives the WS lifecycle in RootView.
    @Published var isConnected: Bool = true

    // Set when the live connection drops while the user is on another tab, so the
    // Settings tab shows an unread badge. Cleared when the user opens Settings.
    @Published private(set) var settingsUnread: Bool = false

    // When set, the Map view watches a leader's live stream instead of this
    // device's own session (view-only follow). RootView repoints the subscriber.
    @Published var watchingLeaderId: String? = nil

    struct CameraFocus: Equatable {
        let coordinate: CLLocationCoordinate2D
        let id: UUID

        static func == (lhs: CameraFocus, rhs: CameraFocus) -> Bool { lhs.id == rhs.id }
    }

    var destination: CLLocationCoordinate2D? { destinations.last }

    var pinSelectionStage: PinStage {
        if origin == nil { return .origin }
        if destinations.isEmpty { return .destination }
        return .ready
    }

    var state: SessionState { latest?.state ?? .idle }

    // Active states gate breadcrumb accumulation — replicates the May 13
    // web-UI fix where idle/stopping/error/reconnecting carried stale
    // coordinates from the previous route and would otherwise splice into
    // the new trail.
    static let activeStates: Set<SessionState> = [.starting, .running, .paused, .following]

    /// The live connection dropped. Badge Settings only if the user is looking
    /// elsewhere — on Settings they can already see the connection state.
    func noteConnectionDropped(viewingSettings: Bool) {
        if !viewingSettings { settingsUnread = true }
    }

    /// The user opened Settings, so the drop is no longer unread.
    func markSettingsSeen() {
        settingsUnread = false
    }

    /// The cooldown time left, counted down from the latest snapshot's value by
    /// the time since it arrived (IOS-14).
    func cooldownTimeLeft(now: Date = Date()) -> TimeInterval {
        guard let latest, let latestAt else { return 0 }
        return max(0, latest.cooldownRemainingS - now.timeIntervalSince(latestAt))
    }

    func apply(snapshot: StatusSnapshot, at time: Date = Date()) {
        latest = snapshot
        latestAt = time

        if let lat = snapshot.currentLat, let lon = snapshot.currentLon {
            let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            currentPosition = coord
            if Self.activeStates.contains(snapshot.state) {
                breadcrumb.append(coord)
            }
        } else {
            currentPosition = nil
        }
    }

    func clearBreadcrumb() {
        breadcrumb.removeAll()
    }

    func setPin(at coord: CLLocationCoordinate2D) {
        if origin == nil {
            origin = coord
        } else {
            destinations.append(coord)
        }
    }

    func removeDestination(at index: Int) {
        guard destinations.indices.contains(index) else { return }
        destinations.remove(at: index)
    }

    func resetPins() {
        origin = nil
        destinations.removeAll()
    }

    func focusCamera(on coord: CLLocationCoordinate2D) {
        cameraFocus = CameraFocus(coordinate: coord, id: UUID())
    }
}
