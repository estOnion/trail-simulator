import SwiftUI
import UIKit

struct RootView: View {
    @StateObject private var store = SessionStore()
    @EnvironmentObject var health: HealthStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var config: BackendConfig
    @State private var client: BackendClient
    @State private var subscriber = LiveStatusSubscriber()

    @StateObject private var actions: SessionActions
    @StateObject private var notices: NoticeCenter
    @StateObject private var appLog: AppLog
    @StateObject private var catalogue: IncidentCatalogue
    @StateObject private var monitor: ConnectionMonitor

    @State private var webPage: WebPage? = nil
    @State private var showLog = false

    init() {
        let cfg = BackendConfig.loadFromUserDefaults(defaultClientId: UIDevice.current.name)
        let client = BackendClient(baseURL: cfg.baseURL, deviceName: cfg.deviceName, clientId: cfg.clientId)
        _config = State(initialValue: cfg)
        _client = State(initialValue: client)

        let directory = ReportQueue.defaultDirectory()
        let log = AppLog(directory: directory)
        let catalogue = IncidentCatalogue()
        let notices = NoticeCenter()
        notices.attach(log: log)
        let actions = SessionActions(client: client)
        actions.attach(notices: notices, log: log, catalogue: catalogue)
        _appLog = StateObject(wrappedValue: log)
        _catalogue = StateObject(wrappedValue: catalogue)
        _notices = StateObject(wrappedValue: notices)
        _actions = StateObject(wrappedValue: actions)
        _monitor = StateObject(wrappedValue: ConnectionMonitor(
            backend: client, queue: ReportQueue(directory: directory), catalogue: catalogue,
            log: log, notices: notices, path: NWPathWatcher()))
    }

    private struct ConnectionKey: Equatable {
        let url: URL
        let clientId: String
        let watching: String?
        let connected: Bool
        let retry: Int
    }

    private enum Tab: Hashable { case map, health, settings }
    @State private var selectedTab: Tab = .map

    private var isFollowing: Bool {
        store.watchingLeaderId != nil || store.state == .following
    }

    var body: some View {
        VStack(spacing: 0) {
            NoticeBanner(
                notices: notices,
                isPossible: { ActionTable.isPossible($0, in: situation) },
                onAction: { action, notice in runAction(action, for: notice) },
                onDetails: { showLog = true })

            TabView(selection: $selectedTab) {
                MapTabView(client: client, backendURL: config.baseURL, actions: actions,
                           onAction: { action, notice in runAction(action, for: notice) },
                           onOpenIncident: openIncident)
                    .environmentObject(store)
                    .environmentObject(monitor)
                    .environmentObject(catalogue)
                    .tabItem { Label("Map", systemImage: "map") }
                    .tag(Tab.map)

                HealthTabView(health: health)
                    .tabItem { Label("Health", systemImage: "heart.text.square") }
                    .tag(Tab.health)

                SettingsTabView(config: $config, client: client)
                    .environmentObject(store)
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .badge(store.settingsUnread ? 1 : 0)
                    .tag(Tab.settings)
            }
        }
        .environmentObject(appLog)
        .environmentObject(notices)
        .environmentObject(catalogue)
        .onReceive(health.client.$streamDropped) { detail in
            if let detail {
                notices.post(LocalProblem.stepsStream.notice(detail: detail), userInitiated: false)
            }
        }
        .onReceive(health.writer.$problem) { problem in
            if let problem {
                notices.post(problem.notice(detail: health.writer.lastError), userInitiated: false)
            }
        }
        .task {
            // Every request of the main client tells the monitor whether the
            // backend answered (IOS-34). Test connection uses its own client.
            let monitor = monitor
            await client.setAttemptObserver { outcome in
                Task { @MainActor in monitor.attempt(outcome) }
            }
        }
        .task(id: ConnectionKey(url: config.baseURL, clientId: config.clientId,
                                watching: store.watchingLeaderId, connected: store.isConnected,
                                retry: monitor.retryToken)) {
            await subscriber.cancel()
            health.disconnect()
            await client.updateBaseURL(config.baseURL)
            await client.updateClientId(config.clientId)
            await client.updateDeviceName(config.deviceName)
            let effective = store.watchingLeaderId ?? config.clientId
            monitor.configure(url: config.baseURL, clientId: config.clientId,
                              streamClientId: effective, connected: store.isConnected)
            guard store.isConnected else { return }
            health.connect(baseURL: config.baseURL, clientId: config.clientId)
            let stream = await subscriber.start(baseURL: config.baseURL, clientId: effective)
            for await event in stream {
                switch event {
                case .snapshot(let snap):
                    store.apply(snapshot: snap)
                    // Only this phone's own session raises notices (IOS-37).
                    if store.watchingLeaderId == nil {
                        notices.applySnapshot(Notice.session(snap, remedyFor: catalogue.remedy(for:)))
                    }
                case .connected, .undecodable:
                    break
                case .disconnected:
                    store.noteConnectionDropped(viewingSettings: selectedTab == .settings)
                }
                monitor.handle(event)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Only .background leaves the foreground; .inactive is the system
            // overlays (Control Center, notifications) passing over the app.
            if phase != .inactive { monitor.scenePhaseChanged(active: phase == .active) }
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .settings { store.markSettingsSeen() }
        }
        .onChange(of: health.enabled) { _, isEnabled in
            // The connection lifecycle .task keys on isConnected, not on the
            // HealthKit toggle, so drive the steps socket directly here so the
            // toggle actually connects/disconnects.
            guard store.isConnected else { return }
            if isEnabled {
                health.connect(baseURL: config.baseURL, clientId: config.clientId)
            } else {
                health.disconnect()
            }
        }
        .sheet(item: $webPage) { page in
            SafariView(url: page.url).ignoresSafeArea()
        }
        .sheet(isPresented: $showLog) {
            LogScreen(log: appLog, client: client, backendURL: config.baseURL)
        }
    }

    // MARK: - Actions

    /// What the app knows when deciding whether an action can work now (IOS-38).
    private var situation: ActionTable.Situation {
        ActionTable.Situation(
            state: store.state, pinStage: store.pinSelectionStage,
            hasPin: store.origin != nil || !store.destinations.isEmpty,
            hasPosition: store.currentPosition != nil, inFlight: actions.inFlight,
            following: isFollowing, backendURL: config.baseURL)
    }

    private func openIncident(_ id: Int) {
        if let url = ObservatoryLinks.observatoryURL(base: config.baseURL, incident: id) {
            webPage = WebPage(url: url)
        }
    }

    /// Runs a notice's action. When it succeeds the notice is acknowledged; when
    /// it fails the failure's notice takes its place (IOS-37, rule 7).
    private func runAction(_ action: NoticeAction, for notice: Notice) {
        Task {
            var succeeded = true
            var failure: BackendError? = nil
            switch action {
            case .resetPins:
                store.resetPins(); store.clearBreadcrumb()
            case .tryAgain:
                succeeded = await actions.startWalk(store: store, skipCooldown: false, raise: false)
                failure = actions.lastFailure
            case .stopWalk:
                succeeded = await actions.perform(raise: false) { try await client.stop() }
                failure = actions.lastFailure
            case .resetGPS:
                succeeded = await actions.perform(raise: false) { try await client.reset() }
                failure = actions.lastFailure
                store.clearBreadcrumb()
            case .checkAgain:
                do {
                    let outcome = try await client.reconnectDevice()
                    appLog.append("Device check: \(outcome)")
                } catch {
                    succeeded = false
                    failure = (error as? BackendError) ?? BackendError.notSent(error.localizedDescription)
                }
                monitor.retryNow()
            case .retryNow:
                monitor.retryNow()
            case .openSettingsTab:
                selectedTab = .settings
            case .openAdminPanel:
                if let url = ObservatoryLinks.adminURL(base: config.baseURL) { webPage = WebPage(url: url) }
            case .openIOSSettings:
                if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
            case .reconnectSteps:
                health.reconnect(baseURL: config.baseURL, clientId: config.clientId)
            }
            appLog.append("Notice action \"\(action.title)\" \(succeeded ? "done" : "failed").", code: notice.code,
                          incidentId: notice.incidentId)
            if succeeded {
                notices.actionFinished(for: notice.identity, failure: nil)
            } else if let failure {
                appLog.logFailure(failure)
                // A cooldown refusal shows the cooldown alert (IOS-11), not a notice,
                // and the notice that offered the action stays.
                if failure.cooldown == nil {
                    notices.actionFinished(for: notice.identity,
                                           failure: Notice.failure(failure, remedyFor: catalogue.remedy(for:)))
                }
            }
        }
    }
}
