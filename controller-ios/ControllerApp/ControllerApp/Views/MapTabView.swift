import SwiftUI

struct MapTabView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var monitor: ConnectionMonitor
    @EnvironmentObject var catalogue: IncidentCatalogue
    @EnvironmentObject var notices: NoticeCenter
    @EnvironmentObject var appLog: AppLog
    let client: BackendClient
    let backendURL: URL
    @ObservedObject var actions: SessionActions
    /// Runs a notice's action (the pill's alert offers the same one a notice does).
    let onAction: (NoticeAction, Notice) -> Void
    /// Opens an incident in the observatory sheet (IOS-43).
    let onOpenIncident: (Int) -> Void
    @State private var showFollow = false

    private var isFollowing: Bool {
        store.watchingLeaderId != nil || store.state == .following
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                SearchBar(client: client) { coord in
                    store.setPin(at: coord)
                    store.focusCamera(on: coord)
                }
                .padding(.horizontal)
                .padding(.top, 8)

                if isFollowing {
                    HStack {
                        Image(systemName: "dot.radiowaves.left.and.right")
                        Text(store.watchingLeaderId != nil ? "Watching a leader" : "Mirroring a leader")
                            .font(.caption)
                        Spacer()
                        Button("Stop") { Task { await stopFollowing() } }
                            .font(.caption).tint(.red)
                    }
                    .padding(.horizontal).padding(.vertical, 6)
                    .background(.thinMaterial)
                }

                MapScreen()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                VStack(spacing: 10) {
                    SessionControls(actions: actions)
                        .disabled(isFollowing)
                    StepCompanionsPanel()
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
            }
            .navigationTitle("Trail Controller")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    MapStatePill(
                        state: store.state,
                        condition: monitor.condition,
                        explanation: explanation,
                        isPossible: { ActionTable.isPossible($0, in: situation) },
                        canOpenIncident: { ObservatoryLinks.observatoryURL(base: backendURL, incident: $0) != nil },
                        cooldownTimeLeft: { store.cooldownTimeLeft() },
                        onAction: onAction,
                        onOpenIncident: onOpenIncident)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showFollow = true } label: {
                        Label("Follow", systemImage: "person.2.wave.2")
                    }
                }
            }
            .sheet(isPresented: $showFollow) {
                FollowSheet(client: client).environmentObject(store)
            }
        }
    }

    private var situation: ActionTable.Situation {
        ActionTable.Situation(
            state: store.state, pinStage: store.pinSelectionStage,
            hasPin: store.origin != nil || !store.destinations.isEmpty,
            hasPosition: store.currentPosition != nil, inFlight: actions.inFlight,
            following: isFollowing, backendURL: backendURL)
    }

    /// What tapping the pill explains (IOS-14): the connection when the stream
    /// is not delivering, else the session's backend error, else nothing.
    private var explanation: Notice? {
        if monitor.condition != .live {
            return monitor.conditionNotice(lastState: store.latest?.state, lastStateAt: store.latestAt)
        }
        guard let snap = store.latest, let message = snap.lastError, !message.isEmpty else { return nil }
        let code = snap.lastIncident?.code
        return Notice(identity: snap.lastIncident.map { Notice.incidentIdentity($0.id) } ?? message,
                      source: .snapshot, code: code, title: "Session \(snap.state.rawValue)",
                      message: message, remedy: snap.lastIncident?.remedy ?? catalogue.remedy(for: code),
                      incidentId: snap.lastIncident?.id, action: ActionTable.action(for: code))
    }

    private func stopFollowing() async {
        if store.watchingLeaderId != nil {
            store.watchingLeaderId = nil
        } else {
            do { try await client.unfollow() } catch {
                let e = appLog.logFailure(error)
                notices.post(Notice.failure(e, remedyFor: catalogue.remedy(for:)), userInitiated: true)
            }
        }
    }
}

/// The state pill (IOS-13, IOS-14). It shows the session state while the live
/// stream is delivering, otherwise the connection's condition, and explains
/// either on tap when there is something to explain.
private struct MapStatePill: View {
    let state: SessionState
    let condition: ConnectionMonitor.Condition
    let explanation: Notice?
    let isPossible: (NoticeAction) -> Bool
    let canOpenIncident: (Int) -> Bool
    let cooldownTimeLeft: () -> TimeInterval
    let onAction: (NoticeAction, Notice) -> Void
    let onOpenIncident: (Int) -> Void
    @State private var showDetail = false

    var body: some View {
        if let explanation {
            Button { showDetail = true } label: {
                HStack(spacing: 3) {
                    label
                    Image(systemName: "info.circle").font(.caption2)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(color)
            .alert(explanation.title, isPresented: $showDetail) {
                if let action = explanation.action, isPossible(action) {
                    Button(action.title) { onAction(action, explanation) }
                }
                if let id = explanation.incidentId, canOpenIncident(id) {
                    Button("Open in Observatory") { onOpenIncident(id) }
                }
                Button("Copy") { UIPasteboard.general.string = explanation.message }
                Button("OK", role: .cancel) {}
            } message: {
                Text(alertText(explanation))
            }
        } else {
            label
        }
    }

    /// The message, the cooldown time left for a cooldown refusal, then the
    /// remedy as a separate paragraph when there is one.
    private func alertText(_ n: Notice) -> String {
        var text = n.message
        if n.code == "safety.cooldown" {
            text += "\nCooldown time left: \(Int(cooldownTimeLeft().rounded(.up))) s"
        }
        guard let remedy = n.remedy, !remedy.isEmpty else { return text }
        return text + "\n\n" + remedy
    }

    private var shownText: String {
        switch condition {
        case .live: return state.rawValue
        case .connecting: return "connecting"
        case .offline: return "offline"
        case .refused: return "refused"
        case .disconnected: return "disconnected"
        }
    }

    private var label: some View {
        Text(shownText)
            .font(.caption).bold()
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.2), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color {
        switch condition {
        case .offline, .refused: return .red
        case .connecting: return .blue
        case .disconnected: return .secondary
        case .live: break
        }
        switch state {
        case .running:      return .green
        case .paused:       return .orange
        case .stopping, .reconnecting: return .yellow
        case .error:        return .red
        case .starting:     return .blue
        case .following:    return .teal
        case .idle:         return .secondary
        case .unknown:      return .secondary
        }
    }
}
