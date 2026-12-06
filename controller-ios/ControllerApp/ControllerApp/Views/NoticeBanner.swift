import SwiftUI

/// The newest unacknowledged notice, above the tabs on every tab, until the
/// user taps "Got it" (IOS-37). It never dismisses itself.
struct NoticeBanner: View {
    @ObservedObject var notices: NoticeCenter
    /// Whether an action can work right now (IOS-38).
    let isPossible: (NoticeAction) -> Bool
    let onAction: (NoticeAction, Notice) -> Void
    let onDetails: () -> Void

    var body: some View {
        if let n = notices.banner {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    Image(systemName: n.resolved ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(n.resolved ? .green : .red)
                    Text(n.resolved ? "Resolved: \(n.title)" : n.title)
                        .font(.subheadline.bold())
                        .lineLimit(3)
                    Spacer()
                    if notices.moreCount > 0 {
                        Text("+\(notices.moreCount) more").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(n.message).font(.caption).lineLimit(3)
                if let remedy = n.remedy, !remedy.isEmpty {
                    Text(remedy).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                HStack(spacing: 12) {
                    if let action = n.action, isPossible(action) {
                        Button(action.title) { onAction(action, n) }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                    Button("Details", action: onDetails)
                        .buttonStyle(.bordered).controlSize(.small)
                    Spacer()
                    Button("Got it") { notices.acknowledge(n.identity) }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((n.resolved ? Color.green : Color.red).opacity(0.15))
        }
    }
}
