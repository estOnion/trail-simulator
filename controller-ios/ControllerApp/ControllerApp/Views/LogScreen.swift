import SwiftUI

/// Everything the app showed or saw fail, newest first, with the full text
/// selectable (IOS-41). Copy, Share and Send arrive with change step T13.
struct LogScreen: View {
    @ObservedObject var log: AppLog
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if log.entries.isEmpty {
                    Text("Nothing logged yet.").foregroundStyle(.secondary)
                }
                ForEach(log.newestFirst) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AppLog.text(of: entry))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Error log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
