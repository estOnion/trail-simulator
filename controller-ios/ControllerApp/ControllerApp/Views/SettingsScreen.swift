import SwiftUI

struct SettingsScreen: View {
    @Binding var config: BackendConfig
    let client: BackendClient
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var appLog: AppLog
    @EnvironmentObject var notices: NoticeCenter
    @EnvironmentObject var catalogue: IncidentCatalogue
    @State private var path = NWPathWatcher()
    @State private var probeDiagnosis: Diagnosis? = nil
    @State private var showLog = false
    @State private var urlText: String = ""
    @State private var saving: Bool = false
    @State private var connecting: Bool = false
    @State private var probeMessage: ProbeMessage? = nil
    @State private var devices: [BackendDevice] = []
    @State private var loadingDevices: Bool = false
    @State private var deviceError: String? = nil
    @FocusState private var focusedField: Field?

    private enum Field { case url, clientId }
    @State private var clientIdText: String = ""
    @State private var savingIdentity: Bool = false
    @State private var identityError: String? = nil
    // Binding refresh after a 409 on saving the client ID (IOS-45).
    private struct RefreshOffer {
        let clientId: String
        let udid: String
        let reason: String
    }
    @State private var refreshOffer: RefreshOffer? = nil
    @State private var showRefreshOffer = false
    @State private var showCodePrompt = false
    @State private var codeText = ""
    @State private var refreshMessage: String? = nil

    private enum ProbeMessage: Equatable {
        case ok(String)
        case info(String)
        case failure(String)

        var text: String {
            switch self {
            case .ok(let s), .info(let s), .failure(let s): return s
            }
        }
        var isError: Bool {
            if case .failure = self { return true }
            return false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Backend") {
                    TextField("http://host:port", text: $urlText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .url)
                        .submitLabel(.done)
                        .onSubmit { save() }

                    Button(saving ? "Testing…" : "Test connection") {
                        focusedField = nil
                        Task { await probe() }
                    }
                    .disabled(saving)

                    if let m = probeMessage {
                        Text(m.text)
                            .font(.caption)
                            .foregroundStyle(m.isError ? .red : .secondary)
                            .textSelection(.enabled)
                        if m.isError, probeDiagnosis?.action == .openIOSSettings {
                            Button("Open iOS Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                            }
                            .font(.caption)
                        }
                    }
                }

                Section("Identity (UUID)") {
                    TextField("This iPhone's UUID", text: $clientIdText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .clientId)
                    Button(savingIdentity ? "Validating…" : "Save UUID") {
                        focusedField = nil
                        Task { await saveIdentity() }
                    }
                    .disabled(savingIdentity || clientIdText.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let hint = matchHint {
                        Text(hint.text).font(.caption)
                            .foregroundStyle(hint.matches ? Color.green : Color.secondary)
                    }
                    if let identityError {
                        Text(identityError).font(.caption).foregroundStyle(.red)
                    } else {
                        Text("Default is your device name. Must be unique across devices.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section("Device") {
                    if loadingDevices {
                        HStack { ProgressView(); Text("Loading devices…").font(.subheadline) }
                    } else if devices.isEmpty {
                        Text(deviceError ?? "No devices found. Test the connection above, then refresh.")
                            .font(.caption)
                            .foregroundStyle(deviceError == nil ? Color.secondary : Color.red)
                    } else {
                        Picker("This iPhone", selection: deviceSelection) {
                            ForEach(devices, id: \.udid) { d in
                                Text(d.name).tag(Optional(d.name))
                            }
                        }
                    }
                    Button("Refresh devices") {
                        focusedField = nil
                        Task { await loadDevices() }
                    }
                    .disabled(loadingDevices)
                }

                Section("Connection") {
                    HStack {
                        Circle()
                            .fill(store.isConnected ? .green : .secondary)
                            .frame(width: 8, height: 8)
                        Text(store.isConnected ? "Connected" : "Disconnected")
                            .font(.subheadline)
                        Spacer()
                    }
                    Button(connectButtonTitle) {
                        focusedField = nil
                        if store.isConnected {
                            store.isConnected = false
                        } else {
                            Task { await connect() }
                        }
                    }
                    .tint(store.isConnected ? .red : .accentColor)
                    .disabled(connecting)
                }

                Section("Diagnostics") {
                    Button("Error log") { showLog = true }
                }

                Section("Build") {
                    Text("ControllerApp · iOS 17+").font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        urlText = config.baseURL.absoluteString
                        focusedField = nil
                        probeMessage = .info("Changes reverted")
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedField = nil }
                }
            }
            .onAppear {
                urlText = config.baseURL.absoluteString
                clientIdText = config.clientId
            }
            .task { await loadDevices() }
            .alert("Already bound", isPresented: $showRefreshOffer) {
                Button("Request refresh") { Task { await requestRefresh() } }
                Button("Cancel", role: .cancel) { refreshOffer = nil }
            } message: {
                Text("\(refreshOffer?.reason ?? "")\n\nRequest binding refresh? The backend will show a 4-digit code on the Mac.")
            }
            .alert("Enter binding code", isPresented: $showCodePrompt) {
                TextField("4-digit code", text: $codeText)
                    .keyboardType(.numberPad)
                Button("Confirm") { Task { await confirmRefresh() } }
                Button("Cancel", role: .cancel) {
                    refreshOffer = nil
                    refreshMessage = nil
                }
            } message: {
                Text(refreshMessage ?? "Read the 4-digit code from the backend's log or web page.")
            }
            .sheet(isPresented: $showLog) {
                LogScreen(log: appLog, client: client, backendURL: config.baseURL)
            }
        }
    }

    private var deviceSelection: Binding<String?> {
        Binding(
            get: { config.deviceName },
            set: { newValue in
                config.deviceName = newValue
                config.save()
                // A pick the user made puts the device's exact name in the
                // client ID field, unsaved (IOS-23, ADR-0065). loadDevices()
                // sets config directly, so an automatic selection never lands here.
                if let newValue { clientIdText = newValue }
            }
        )
    }

    /// Under the client ID field (IOS-44): whether the text matches a listed
    /// device name by the backend's rule.
    private var matchHint: (text: String, matches: Bool)? {
        guard !devices.isEmpty,
              !clientIdText.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        if let name = NameMatch.match(clientIdText, in: devices.map(\.name)) {
            return ("✓ matches \(name)", true)
        }
        return ("No device name matches. Save UUID binds this ID to the device picked below.", false)
    }

    private func loadDevices() async {
        loadingDevices = true
        deviceError = nil
        defer { loadingDevices = false }
        do {
            let found = try await client.fetchDevices()
            devices = found
            // Auto-select the only device, or drop a stale selection that the
            // backend no longer knows about (would otherwise route nowhere).
            if found.count == 1 {
                if config.deviceName != found[0].name {
                    config.deviceName = found[0].name
                    config.save()
                }
            } else if let current = config.deviceName,
                      !found.contains(where: { $0.name == current }) {
                config.deviceName = nil
                config.save()
            }
        } catch {
            appLog.logFailure(error)
            devices = []
            deviceError = "Can't load devices — check the backend URL and connection."
        }
    }

    private func saveIdentity() async {
        let newId = clientIdText.trimmingCharacters(in: .whitespaces)
        guard !newId.isEmpty else { return }
        savingIdentity = true
        identityError = nil
        defer { savingIdentity = false }

        // Determine which connected device this UUID should bind to.
        var found: [BackendDevice] = []
        do { found = try await client.fetchDevices() } catch { appLog.logFailure(error) }
        let targetUdid: String?
        if found.count == 1 {
            targetUdid = found[0].udid
        } else {
            targetUdid = found.first(where: { $0.name == config.deviceName })?.udid
        }
        guard let udid = targetUdid else {
            identityError = "Pick this iPhone in the Device list below first."
            return
        }

        do {
            try await client.bind(clientId: newId, udid: udid)
            await applyIdentity(newId)
        } catch let e as BackendError where e.status == 409 {
            // 409 covers both "that UUID is taken" and "that device is already
            // controlled by another phone" — answered in place with the
            // backend's reason and an offer of a binding refresh (IOS-22,
            // IOS-37, IOS-45); no notice.
            identityError = e.message
            appLog.logFailure(e)
            refreshOffer = RefreshOffer(clientId: newId, udid: udid, reason: e.message)
            showRefreshOffer = true
        } catch {
            identityError = "Couldn't validate UUID — check the backend connection."
            raise(error)
        }
    }

    /// The client ID is accepted: keep it and use it from now on.
    private func applyIdentity(_ id: String) async {
        config.clientId = id
        config.save()
        await client.updateClientId(id)
        identityError = nil
        probeMessage = .ok("UUID saved ✓")
    }

    private func requestRefresh() async {
        guard let offer = refreshOffer else { return }
        do {
            try await client.requestBindRefresh(clientId: offer.clientId, udid: offer.udid)
            codeText = ""
            refreshMessage = nil
            await promptForCodeAgain()  // let the "Already bound" alert finish dismissing
        } catch {
            refreshOffer = nil
            identityError = "Couldn't request a binding refresh — check the backend connection."
            raise(error)
        }
    }

    /// Shows the code prompt again once the alert that sent us here has gone.
    private func promptForCodeAgain() async {
        try? await Task.sleep(nanoseconds: 300_000_000)
        showCodePrompt = true
    }

    private func confirmRefresh() async {
        guard let offer = refreshOffer else { return }
        let code = codeText.trimmingCharacters(in: .whitespaces)
        if code.isEmpty {
            refreshMessage = "Enter the 4-digit code."
            await promptForCodeAgain()
            return
        }
        do {
            try await client.confirmBindRefresh(clientId: offer.clientId, udid: offer.udid, code: code)
            refreshOffer = nil
            refreshMessage = nil
            await applyIdentity(offer.clientId)
        } catch let e as BackendError where e.refresh?.refresh == "wrong_code" {
            // The reason says how many attempts are left; ask again in place.
            appLog.logFailure(e)
            refreshMessage = e.message
            codeText = ""
            await promptForCodeAgain()
        } catch let e as BackendError where e.refresh != nil {
            refreshOffer = nil
            refreshMessage = nil
            identityError = e.message + " Tap Save UUID to start again."
            raise(e)
        } catch {
            refreshOffer = nil
            refreshMessage = nil
            identityError = "Couldn't confirm the binding refresh — check the backend connection."
            raise(error)
        }
    }

    private func save() {
        guard let url = URL(string: urlText), url.scheme != nil, url.host != nil else {
            probeMessage = .failure("Invalid URL — must include scheme and host (e.g. http://192.168.1.50:8080)")
            return
        }
        config.baseURL = url
        config.save()
        focusedField = nil
        probeMessage = .ok("Saved ✓")
        Task {
            await client.updateBaseURL(url)
            await loadDevices()
        }
    }

    private var connectButtonTitle: String {
        if connecting { return "Connecting…" }
        return store.isConnected ? "Disconnect" : "Connect"
    }

    /// Verifies the backend is actually reachable before flipping the connection
    /// state on, so the indicator reflects reality instead of just intent.
    private func connect() async {
        connecting = true; defer { connecting = false }
        do {
            _ = try await client.fetchStatus()
            store.isConnected = true
            probeMessage = .ok("Connected ✓")
        } catch {
            store.isConnected = false
            probeMessage = .failure("Can't reach backend — still disconnected")
            raise(error)
        }
    }

    /// A failed request the user made raises a notice (IOS-37).
    private func raise(_ error: Error) {
        guard let e = error as? BackendError else { return }
        appLog.logFailure(e)
        notices.post(Notice.failure(e, remedyFor: catalogue.remedy(for:)), userInitiated: true)
    }

    private func probe() async {
        guard let url = URL(string: urlText), url.scheme != nil, url.host != nil else {
            probeMessage = .failure("Invalid URL")
            return
        }
        saving = true; probeDiagnosis = nil; defer { saving = false }
        // Probe with the same identity the live connection will use, so a
        // binding problem shows up here instead of only after "Connect".
        let tester = BackendClient(baseURL: url, deviceName: config.deviceName, clientId: config.clientId)
        do {
            let snap = try await tester.fetchStatus()
            probeMessage = .ok("OK — state: \(snap.state.rawValue)")
            await loadDevices()
        } catch let e as BackendError {
            // Test connection answers in place; it raises no notice (IOS-21),
            // but a failed request is still logged once (IOS-41).
            appLog.logFailure(e)
            probeDiagnosis = nil
            if let code = e.urlErrorCode {
                probeDiagnosis = NetworkDiagnosis.diagnose(
                    errorCode: code, path: path.summary,
                    host: NetworkDiagnosis.hostKind(of: url.host ?? ""), isSimulator: ConnectionMonitor.runningInSimulator)
            }
            probeMessage = .failure(NetworkDiagnosis.probeText(e, diagnosis: probeDiagnosis))
        } catch {
            appLog.logFailure(error)
            probeMessage = .failure("Connection failed")
        }
    }
}
