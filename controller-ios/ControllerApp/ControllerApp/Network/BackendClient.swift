import Foundation

struct BackendDevice: Codable, Sendable {
    let udid: String
    let name: String
    let boundClientId: String?

    enum CodingKeys: String, CodingKey {
        case udid, name
        case boundClientId = "bound_client_id"
    }
}

struct BackendLeader: Codable, Sendable, Identifiable {
    let clientId: String
    let name: String
    let state: String
    var id: String { clientId }

    enum CodingKeys: String, CodingKey {
        case clientId = "client_id"
        case name, state
    }
}

/// What one request told the app about reaching the backend (IOS-34).
enum AttemptOutcome: Equatable, Sendable {
    case answered(readable: Bool)   // an HTTP answer; readable is false when a 2xx body would not decode
    case unanswered(Int)            // no HTTP answer; the URLError code
}

/// One row of the backend's incident code catalogue (API-38).
struct CatalogueEntry: Codable, Equatable, Sendable {
    let code: String
    let kinds: [String]
    let remedy: String?
}

actor BackendClient: ReportUploading, IncidentCodeFetching {
    /// A request with no answer after this many seconds is given up (IOS-33).
    static let requestTimeout: TimeInterval = 15
    /// The device check gets longer: the backend rebuilds a connection (IOS-40).
    static let deviceCheckTimeout: TimeInterval = 30
    private var baseURL: URL
    private var deviceName: String?
    private var clientId: String?
    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private var attemptObserver: (@Sendable (AttemptOutcome) -> Void)?

    init(baseURL: URL, deviceName: String? = nil, clientId: String? = nil, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.deviceName = deviceName
        self.clientId = clientId
        self.session = session
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
        // All models declare explicit CodingKeys — no global key strategy
        // so models with snake_case keys (e.g. CooldownDetail) decode uniformly
        // across the happy path and the error path.
    }

    func updateClientId(_ id: String?) {
        clientId = id
    }

    func updateBaseURL(_ url: URL) {
        baseURL = url
    }

    func updateDeviceName(_ name: String?) {
        deviceName = name
    }

    /// Every request reports its outcome here. Only the app's main client gets
    /// an observer, never the Test connection client (IOS-34).
    func setAttemptObserver(_ observer: (@Sendable (AttemptOutcome) -> Void)?) {
        attemptObserver = observer
    }

    func fetchStatus() async throws -> StatusSnapshot {
        try await getJSON("/api/status", as: StatusSnapshot.self)
    }

    /// A status request that speaks as `clientId`, used to learn why the live
    /// stream's handshake was refused (IOS-13, ADR-0055).
    func fetchStatus(asClientId id: String) async throws -> StatusSnapshot {
        var req = URLRequest(url: url("/api/status"))
        applyDeviceHeader(&req)
        req.setValue(Self.headerValue(id), forHTTPHeaderField: "X-Client-Id")
        return try await perform(req) { try self.decoder.decode(StatusSnapshot.self, from: $0) }
    }

    @discardableResult
    func startSession(_ req: SessionStartRequest) async throws -> String {
        try await postJSON("/api/session", body: req, decode: OkReason.self).reason
    }

    @discardableResult
    func retarget(_ req: RetargetRequest) async throws -> Bool {
        try await postJSON("/api/retarget", body: req, decode: Ok.self).ok
    }

    @discardableResult
    func setSpeed(_ kmh: Double) async throws -> Bool {
        try await postJSON("/api/speed", body: SpeedRequest(speedKmh: kmh), decode: Ok.self).ok
    }

    func pause() async throws { _ = try await postEmpty("/api/pause") }
    func resume() async throws { _ = try await postEmpty("/api/resume") }
    func stop() async throws { _ = try await postEmpty("/api/stop") }
    func reset() async throws { _ = try await postEmpty("/api/reset") }

    func fetchDevices() async throws -> [BackendDevice] {
        try await getJSON("/api/devices", as: DevicesResponse.self).devices
    }

    func fetchLeaders() async throws -> [BackendLeader] {
        try await getJSON("/api/clients", as: LeadersResponse.self).clients
    }

    /// Binds this UUID to a device. A 409 is a rejection carrying the backend's reason.
    func bind(clientId: String, udid: String) async throws {
        _ = try await postJSON("/api/bind", body: BindBody(clientId: clientId, udid: udid), decode: Ok.self)
    }

    /// Asks for a binding refresh of `udid` for `clientId` (API-40, IOS-45).
    /// The code is shown at the host, never returned here.
    func requestBindRefresh(clientId: String, udid: String) async throws {
        _ = try await postJSON("/api/bind/refresh", body: BindBody(clientId: clientId, udid: udid), decode: Ok.self)
    }

    /// Sends the code read at the host; a correct one takes the device over
    /// (API-41). A refusal is a rejection whose `refresh` says why.
    func confirmBindRefresh(clientId: String, udid: String, code: String) async throws {
        _ = try await postJSON("/api/bind/refresh/confirm",
                               body: ConfirmBody(clientId: clientId, udid: udid, code: code),
                               decode: Ok.self)
    }

    func follow(leaderClientId: String) async throws {
        guard let mine = clientId else { throw BackendError.notSent("no client id set") }
        _ = try await postJSON("/api/follow",
                               body: FollowBody(followerClientId: mine, leaderClientId: leaderClientId),
                               decode: Ok.self)
    }

    func unfollow() async throws {
        guard let mine = clientId else { return }
        _ = try await postJSON("/api/unfollow", body: UnfollowBody(clientId: mine), decode: Ok.self)
    }

    /// The incident code catalogue (API-38).
    func fetchIncidentCodes() async throws -> [CatalogueEntry] {
        try await getJSON("/api/incident-codes", as: CodesResponse.self).codes
    }

    /// Uploads client failure reports (API-34) as `clientId`, one batch.
    func uploadReports(_ reports: [ClientReport], clientId: String, sentAt: Date) async throws -> UploadResult {
        try await postReports(reports, clientId: clientId, sentAt: sentAt)
    }

    /// Sends one user report alone in its own request, as this client (IOS-42).
    /// Returns the incident number the backend stored it under.
    func sendUserReport(_ report: ClientReport) async throws -> Int {
        let result = try await postReports([report], clientId: clientId, sentAt: Date())
        guard let id = result.accepted.first?.id else {
            throw BackendError.undecodable("report was not accepted: \(result)")
        }
        return id
    }

    /// Asks the backend to look for this phone again and rebuild its
    /// connection to it (IOS-40, API-39). A backend without the endpoint
    /// answers 404; then the device list (which refreshes its registry) and
    /// the status stand in. Returns the outcome text.
    func reconnectDevice() async throws -> String {
        var req = URLRequest(url: url("/api/device/reconnect"))
        req.httpMethod = "POST"
        applyDeviceHeader(&req)
        do {
            return try await perform(req, timeout: Self.deviceCheckTimeout) {
                try self.decoder.decode(ReconnectResponse.self, from: $0).outcome
            }
        } catch let e as BackendError where e.status == 404
            && (e.incident == nil || e.incident?.code == "request.not_found") {
            // The endpoint is missing (an older backend), not a device lookup that failed.
            _ = try await fetchDevices()
            _ = try await fetchStatus()
            return "checked the device list and status (older backend)"
        }
    }

    func search(query: String, limit: Int = 8) async throws -> [SearchResult] {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/search"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        var req = URLRequest(url: comps.url!)
        applyDeviceHeader(&req)
        return try await perform(req) { try self.decoder.decode(SearchResponse.self, from: $0).results }
    }

    // MARK: - private

    private struct Ok: Codable, Sendable { let ok: Bool }
    private struct OkReason: Codable, Sendable { let ok: Bool; let reason: String }
    private struct DevicesResponse: Decodable { let devices: [BackendDevice] }
    private struct BindBody: Encodable { let clientId: String; let udid: String
        enum CodingKeys: String, CodingKey { case clientId = "client_id"; case udid } }
    private struct ConfirmBody: Encodable { let clientId: String; let udid: String; let code: String
        enum CodingKeys: String, CodingKey { case clientId = "client_id"; case udid; case code } }
    private struct FollowBody: Encodable { let followerClientId: String; let leaderClientId: String
        enum CodingKeys: String, CodingKey { case followerClientId = "follower_client_id"; case leaderClientId = "leader_client_id" } }
    private struct UnfollowBody: Encodable { let clientId: String
        enum CodingKeys: String, CodingKey { case clientId = "client_id" } }
    private struct LeadersResponse: Decodable { let clients: [BackendLeader] }
    private struct CodesResponse: Decodable { let codes: [CatalogueEntry] }
    private struct ReconnectResponse: Decodable { let ok: Bool; let outcome: String }
    private struct ReportBatch: Encodable {
        let sentAt: Date; let reports: [ClientReport]
        enum CodingKeys: String, CodingKey { case sentAt = "sent_at"; case reports }
    }

    private func postReports(_ reports: [ClientReport], clientId id: String?, sentAt: Date) async throws -> UploadResult {
        var req = URLRequest(url: url("/api/incidents"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try ClientReport.makeEncoder().encode(ReportBatch(sentAt: sentAt, reports: reports))
        if let id { req.setValue(Self.headerValue(id), forHTTPHeaderField: "X-Client-Id") }
        return try await perform(req) { try self.decoder.decode(UploadResult.self, from: $0) }
    }

    /// Percent-encodes a header value so characters outside Latin-1 (the curly
    /// apostrophe in "Anna’s iPhone") arrive intact: iOS cuts a header value at
    /// the first such character. Letters, digits, spaces and common punctuation
    /// stay as they are; the backend decodes (IOS-04, API-05).
    static func headerValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: " ")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func applyDeviceHeader(_ req: inout URLRequest) {
        if let clientId {
            req.setValue(Self.headerValue(clientId), forHTTPHeaderField: "X-Client-Id")
        }
        if let name = deviceName {
            req.setValue(Self.headerValue(name), forHTTPHeaderField: "X-Device-Name")
        }
    }

    private func url(_ path: String) -> URL {
        baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    private func getJSON<T: Decodable>(_ path: String, as: T.Type) async throws -> T {
        var req = URLRequest(url: url(path))
        applyDeviceHeader(&req)
        return try await perform(req) { try self.decoder.decode(T.self, from: $0) }
    }

    private func postJSON<Body: Encodable, T: Decodable>(_ path: String, body: Body, decode: T.Type) async throws -> T {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(body)
        applyDeviceHeader(&req)
        return try await perform(req) { try self.decoder.decode(T.self, from: $0) }
    }

    private func postEmpty(_ path: String) async throws -> Bool {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        applyDeviceHeader(&req)
        return try await perform(req) { (try? self.decoder.decode(Ok.self, from: $0).ok) ?? true }
    }

    /// The one send path (IOS-33): classifies a failure as unanswered,
    /// rejected or undecodable, and reports the outcome to the observer.
    private func perform<T>(
        _ request: URLRequest,
        timeout: TimeInterval = BackendClient.requestTimeout,
        decode: (Data) throws -> T
    ) async throws -> T {
        var req = request
        req.timeoutInterval = timeout
        let data: Data
        let http: HTTPURLResponse
        do {
            let (d, resp) = try await session.data(for: req)
            guard let h = resp as? HTTPURLResponse else {
                attemptObserver?(.answered(readable: false))
                throw BackendError.undecodable("non-HTTP response")
            }
            data = d; http = h
        } catch let e as URLError {
            if e.code == .cancelled { throw BackendError.notSent("cancelled") }
            attemptObserver?(.unanswered(e.errorCode))
            throw BackendError.unanswered(e)
        }
        if !(200..<300).contains(http.statusCode) {
            attemptObserver?(.answered(readable: true))
            throw rejection(http.statusCode, data: data)
        }
        do {
            let value = try decode(data)
            attemptObserver?(.answered(readable: true))
            return value
        } catch {
            attemptObserver?(.answered(readable: false))
            throw BackendError.undecodable(String(describing: error))
        }
    }

    /// A rejected request keeps its status, the body's `detail` as text and
    /// the body's incident reference when there is one (IOS-33).
    private func rejection(_ status: Int, data: Data) -> BackendError {
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let detail = body?["detail"]
        var message: String
        if let s = detail as? String {
            message = s
        } else if let d = detail, !(d is NSNull), JSONSerialization.isValidJSONObject(d),
                  let json = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]),
                  let text = String(data: json, encoding: .utf8) {
            message = text
        } else {
            message = "no detail from server"
        }
        var incident: IncidentRef? = nil
        if let obj = body?["incident"] as? [String: Any],
           let raw = try? JSONSerialization.data(withJSONObject: obj) {
            incident = try? decoder.decode(IncidentRef.self, from: raw)
        }
        var cooldown: CooldownDetail? = nil
        if status == 429, let obj = detail as? [String: Any],
           let raw = try? JSONSerialization.data(withJSONObject: obj) {
            cooldown = try? decoder.decode(CooldownDetail.self, from: raw)
            if let c = cooldown { message = c.reason }
        }
        var refresh: BindingRefreshDetail? = nil
        if let obj = detail as? [String: Any], obj["refresh"] != nil,
           let raw = try? JSONSerialization.data(withJSONObject: obj) {
            refresh = try? decoder.decode(BindingRefreshDetail.self, from: raw)
            if let r = refresh { message = r.reason }
        }
        return BackendError(kind: .rejected(status), message: message,
                            incident: incident, cooldown: cooldown, refresh: refresh,
                            technical: "HTTP \(status): \(String(data: data, encoding: .utf8) ?? "")")
    }
}
