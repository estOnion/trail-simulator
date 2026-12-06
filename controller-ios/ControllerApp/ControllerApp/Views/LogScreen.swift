import SwiftUI

/// Everything the app showed or saw fail, newest first, with the full text
/// selectable, Copy all, Share and "Send to backend" (IOS-41, IOS-42).
struct LogScreen: View {
    @ObservedObject var log: AppLog
    let client: BackendClient
    let backendURL: URL
    @Environment(\.dismiss) private var dismiss
    /// The log screen opens the observatory itself: a sheet cannot be
    /// presented from the screen underneath while this one is up.
    @State private var webPage: WebPage? = nil

    private enum SendState: Equatable {
        case idle, sending
        case sent(Int)
        case failed(String)
    }
    @State private var sendState: SendState = .idle
    @State private var copied = false

    private func openIncident(_ id: Int) {
        if let url = ObservatoryLinks.observatoryURL(base: backendURL, incident: id) { webPage = WebPage(url: url) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Button(copied ? "Copied" : "Copy all") {
                            UIPasteboard.general.string = log.asText()
                            copied = true
                        }
                        ShareLink(item: log.asText()) { Text("Share") }
                        Spacer()
                        Button(sendState == .sending ? "Sending…" : "Send to backend") {
                            Task { await send() }
                        }
                        .disabled(sendState == .sending || log.entries.isEmpty)
                    }
                    .buttonStyle(.bordered)
                    switch sendState {
                    case .sent(let id):
                        HStack {
                            Text("Sent as incident #\(id).").font(.caption)
                            Spacer()
                            if ObservatoryLinks.observatoryURL(base: backendURL, incident: id) != nil {
                                Button("Open in Observatory") { openIncident(id) }.font(.caption)
                            }
                        }
                    case .failed(let text):
                        Text(text).font(.caption).foregroundStyle(.red)
                    default:
                        EmptyView()
                    }
                }

                if log.entries.isEmpty {
                    Text("Nothing logged yet.").foregroundStyle(.secondary)
                }
                ForEach(log.newestFirst) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AppLog.text(of: entry))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        if let id = entry.incidentId,
                           ObservatoryLinks.observatoryURL(base: backendURL, incident: id) != nil {
                            Button("Open in Observatory") { openIncident(id) }.font(.caption)
                        }
                    }
                }
            }
            .sheet(item: $webPage) { SafariView(url: $0.url).ignoresSafeArea() }
            .navigationTitle("Error log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func send() async {
        sendState = .sending
        let report = log.userReport()
        do {
            let id = try await client.sendUserReport(report)
            sendState = .sent(id)
            log.append("Sent the app log to the backend as incident #\(id).", incidentId: id)
        } catch let e as BackendError {
            sendState = .failed(AppLog.sendFailureText(e))
            log.append("Sending the app log failed: \(e.technical.isEmpty ? e.message : e.technical)")
        } catch {
            sendState = .failed(error.localizedDescription)
        }
    }
}
