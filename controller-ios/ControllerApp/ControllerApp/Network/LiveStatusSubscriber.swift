import Foundation

/// Events emitted by the live subscriber: status updates plus connection
/// transitions so the UI can reflect real reachability (e.g. a tab badge).
enum LiveEvent: Equatable {
    case snapshot(StatusSnapshot)
    case connected
    /// A frame the app could not decode; the connection stays up (IOS-16).
    case undecodable
    case disconnected(LiveDrop)
}

/// Why a live connection ended (IOS-16): a handshake the backend refused with
/// an HTTP status, a connection that got no answer, or an established stream
/// that dropped.
struct LiveDrop: Equatable, Sendable {
    /// The stream had delivered at least one frame.
    let wasConnected: Bool
    /// The HTTP status of a handshake the backend refused (never 101).
    let httpStatus: Int?
    /// The URLError code when there was no HTTP answer.
    let urlErrorCode: Int?
}

/// Subscribes to `/ws/live` and yields `LiveEvent`s as an AsyncStream.
/// Reconnects on transport errors with capped exponential backoff until cancelled.
actor LiveStatusSubscriber {
    private var task: URLSessionWebSocketTask?
    private var continuation: AsyncStream<LiveEvent>.Continuation?
    private var consumerTask: Task<Void, Never>?

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Starts the subscription. Calling again replaces the existing one.
    func start(baseURL: URL, clientId: String?) -> AsyncStream<LiveEvent> {
        cancel()

        let wsURL = Self.webSocketURL(from: baseURL, clientId: clientId)
        let (stream, cont) = AsyncStream<LiveEvent>.makeStream()
        continuation = cont

        consumerTask = Task { [session, weak self] in
            var backoff: UInt64 = 1_000_000_000 // 1s in ns
            let cap: UInt64    = 10_000_000_000 // 10s

            while !Task.isCancelled {
                let task = session.webSocketTask(with: wsURL)
                await self?.setTask(task)
                task.resume()

                // The first successful receive proves the socket is up; a thrown
                // receive means the connection dropped. Announce each transition
                // once per cycle so the UI sees connected/disconnected edges.
                var announcedConnected = false
                var drop = LiveDrop(wasConnected: false, httpStatus: nil, urlErrorCode: nil)
                do {
                    while !Task.isCancelled {
                        let msg = try await task.receive()
                        if !announcedConnected {
                            announcedConnected = true
                            cont.yield(.connected)
                        }
                        switch msg {
                        case .string(let text):
                            cont.yield(Self.event(forFrame: text))
                        case .data(let data):
                            cont.yield(Self.event(forFrame: String(data: data, encoding: .utf8) ?? ""))
                        @unknown default:
                            break
                        }
                    }
                } catch {
                    drop = Self.drop(error: error, response: task.response, wasConnected: announcedConnected)
                }

                task.cancel(with: .normalClosure, reason: nil)
                if Task.isCancelled { break }

                cont.yield(.disconnected(drop))
                try? await Task.sleep(nanoseconds: backoff)
                backoff = min(backoff * 2, cap)
            }
            cont.finish()
        }

        return stream
    }

    func cancel() {
        consumerTask?.cancel()
        consumerTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        continuation?.finish()
        continuation = nil
    }

    private func setTask(_ t: URLSessionWebSocketTask) {
        task = t
    }

    /// A frame becomes a snapshot, or `.undecodable` when it cannot be read.
    static func event(forFrame text: String) -> LiveEvent {
        if let snap = try? decodeFrame(text) { return .snapshot(snap) }
        return .undecodable
    }

    /// Reads why a receive failed. A response other than 101 before the first
    /// frame is the backend refusing the handshake; no response is no answer.
    static func drop(error: Error, response: URLResponse?, wasConnected: Bool) -> LiveDrop {
        let status = (response as? HTTPURLResponse)?.statusCode
        if !wasConnected, let status, status != 101 {
            return LiveDrop(wasConnected: false, httpStatus: status, urlErrorCode: nil)
        }
        return LiveDrop(wasConnected: wasConnected, httpStatus: nil,
                        urlErrorCode: (error as? URLError)?.errorCode)
    }

    /// Static helpers — kept static so they're testable without spinning up a real task.
    static func decodeFrame(_ text: String) throws -> StatusSnapshot {
        guard let data = text.data(using: .utf8) else {
            throw BackendError.undecodable("non-utf8 frame")
        }
        return try JSONDecoder().decode(StatusSnapshot.self, from: data)
    }

    static func webSocketURL(from baseURL: URL, clientId: String?) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.scheme = (baseURL.scheme == "https") ? "wss" : "ws"
        components.path = "/ws/live"
        if let clientId {
            components.queryItems = [URLQueryItem(name: "client", value: clientId)]
        } else {
            components.query = nil
        }
        return components.url!
    }
}
