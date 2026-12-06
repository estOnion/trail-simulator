import Foundation
import Combine
import UIKit

@MainActor
final class StepClient: ObservableObject {
    @Published var connected = false
    @Published var lastError: String?
    /// Set when the stream drops on its own, never when the app closed it (STP-30).
    @Published var streamDropped: String?

    private var task: URLSessionWebSocketTask?
    private var onEvent: ((StepEvent) -> Void)?
    private let session = URLSession(configuration: .default)

    nonisolated static func stepsURL(from base: URL) -> URL? {
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
        guard let scheme = comps?.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http":  comps?.scheme = "ws"
        case "https": comps?.scheme = "wss"
        case "ws", "wss": break
        default: return nil
        }
        comps?.path = "/ws/steps"
        return comps?.url
    }

    func connect(baseURL: URL, clientId: String, onEvent: @escaping (StepEvent) -> Void) {
        guard let url = Self.stepsURL(from: baseURL) else {
            lastError = "invalid base URL"
            return
        }
        self.onEvent = onEvent
        streamDropped = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = session.webSocketTask(with: url)
        task?.resume()

        Task { @MainActor in
            // client_id is the routing identity (same UUID as X-Client-Id); the
            // backend resolves it to the bound device so steps reach only this
            // phone's session. device_label is the human label shown in the UI.
            let hello: [String: String] = ["type": "hello", "client_id": clientId, "device_label": clientId]
            if let data = try? JSONSerialization.data(withJSONObject: hello),
               let text = String(data: data, encoding: .utf8) {
                try? await task?.send(.string(text))
            }
            connected = true
            receive()
            scheduleHeartbeat()
        }
    }

    func disconnect() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        connected = false
    }

    private func receive() {
        let current = task
        task?.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .failure(let error):
                    // A socket the app closed itself fails its pending receive: not an error.
                    guard self.task === current else { return }
                    self.lastError = error.localizedDescription
                    self.streamDropped = error.localizedDescription
                    self.connected = false
                case .success(let msg):
                    if case .string(let text) = msg, let data = text.data(using: .utf8),
                       let event = try? JSONDecoder().decode(StepEvent.self, from: data) {
                        self.onEvent?(event)
                    }
                    self.receive()
                }
            }
        }
    }

    private func scheduleHeartbeat() {
        Task { @MainActor in
            while connected {
                try? await Task.sleep(for: .seconds(10))
                guard connected else { break }
                let payload = "{\"type\":\"heartbeat\"}"
                try? await task?.send(.string(payload))
            }
        }
    }
}
