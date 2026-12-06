import Foundation
import Combine

/// The notices waiting for "Got it" and the rules for raising them (IOS-37).
@MainActor
final class NoticeCenter: ObservableObject {
    /// Oldest first; the banner shows the last one.
    @Published private(set) var pending: [Notice] = []
    /// Remembered only until the app is closed (rule 8).
    private var acknowledged: Set<String> = []

    private weak var log: AppLog?

    /// Every notice raised and what the user did with it goes to the app log (IOS-41).
    func attach(log: AppLog) { self.log = log }

    var banner: Notice? { pending.last }
    var moreCount: Int { max(0, pending.count - 1) }

    /// Raises a notice. A passive source never raises one the user has
    /// acknowledged (rule 2); a request the user made always does (rule 3). A
    /// notice already waiting is updated in place (rule 1).
    func post(_ notice: Notice, userInitiated: Bool) {
        if !userInitiated && acknowledged.contains(notice.identity) { return }
        log?.append("Notice raised: \(notice.title). \(notice.message)", code: notice.code, incidentId: notice.incidentId)
        if let i = pending.firstIndex(where: { $0.identity == notice.identity }) {
            var n = notice
            n.resolved = false
            pending[i] = n
        } else {
            pending.append(notice)
        }
    }

    /// "Got it": the notice goes and its identity is remembered.
    func acknowledge(_ identity: String) {
        if let n = pending.first(where: { $0.identity == identity }) {
            log?.append("Notice acknowledged: \(n.title)", code: n.code, incidentId: n.incidentId)
        }
        pending.removeAll { $0.identity == identity }
        acknowledged.insert(identity)
    }

    /// The problem ended without the user (rule 6): the notice says so, loses
    /// its action and still waits for "Got it".
    func resolve(_ identity: String, title: String? = nil) {
        guard let i = pending.firstIndex(where: { $0.identity == identity }), !pending[i].resolved else { return }
        log?.append("Notice resolved: \(pending[i].title)", code: pending[i].code, incidentId: pending[i].incidentId)
        pending[i].resolved = true
        pending[i].action = nil
        if let title { pending[i].title = title }
    }

    /// Sending a start forgets the acknowledgements of backend incidents, so
    /// the new walk's failure shows even when the backend collapsed it into an
    /// earlier incident (rule 4).
    func forgetIncidentAcknowledgements() {
        acknowledged = acknowledged.filter { !$0.hasPrefix("incident:") }
    }

    /// A new outage reaching 5 seconds forgets the `connection` acknowledgement (rule 5).
    func forgetAcknowledgement(_ identity: String) {
        acknowledged.remove(identity)
    }

    /// The current snapshot's notice: raised, or when there is none the
    /// snapshot-sourced notices still waiting are resolved (rule 6).
    func applySnapshot(_ notice: Notice?) {
        if let notice { post(notice, userInitiated: false) }
        for n in pending where n.source == .snapshot && n.identity != notice?.identity {
            resolve(n.identity)
        }
    }

    /// A notice's own action finished (rule 7): on success the notice is
    /// acknowledged; on failure the failure's notice takes its place.
    func actionFinished(for identity: String, failure: Notice?) {
        guard let failure else { acknowledge(identity); return }
        // Acknowledged, so the next snapshot does not raise it again behind the failure.
        acknowledged.insert(identity)
        pending.removeAll { $0.identity == identity }
        post(failure, userInitiated: true)
    }
}
