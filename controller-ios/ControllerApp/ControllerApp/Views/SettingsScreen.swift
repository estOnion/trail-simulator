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
            }
        )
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
            config.clientId = newId
            config.save()
            await client.updateClientId(newId)
            probeMessage = .ok("UUID saved ✓")
        } catch let e as BackendError where e.status == 409 {
            // 409 covers both "that UUID is taken" and "that device is already
            // controlled by another phone" — surface the backend's reason.
            identityError = e.message
            raise(e)
        } catch {
            identityError = "Couldn't validate UUID — check the backend connection."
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
