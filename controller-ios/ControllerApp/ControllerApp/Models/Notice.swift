import Foundation

/// One error the app shows in the banner until the user taps "Got it" (IOS-37).
struct Notice: Identifiable, Equatable {
    /// Where a notice came from. A snapshot, the connection and an app-local
    /// problem are passive; a request the user made is not.
    enum Source: Equatable { case snapshot, connection, appLocal, request }

    /// `incident:<id>`, `connection`, an app-local code, or the message text.
    var identity: String
    var id: String { identity }
    var source: Source
    var code: String?
    var title: String
    var message: String
    var remedy: String?
    var incidentId: Int?
    var action: NoticeAction?
    /// The problem ended without the user: the notice says so and loses its action.
    var resolved = false

    static func incidentIdentity(_ id: Int) -> String { "incident:\(id)" }

    /// The notice for a failed request the user made. The remedy comes from the
    /// body's incident reference, else from the cached catalogue.
    static func failure(_ e: BackendError, source: Source = .request, remedyFor: (String?) -> String?) -> Notice {
        let code = e.incident?.code
        let identity = e.incident.map { incidentIdentity($0.id) } ?? e.message
        return Notice(identity: identity, source: source, code: code,
                      title: ActionTable.title(for: code, context: .request),
                      message: e.message,
                      remedy: e.incident?.remedy ?? remedyFor(code),
                      incidentId: e.incident?.id,
                      action: ActionTable.action(for: code))
    }

    /// The notice for a status snapshot of this phone's own session, or nil
    /// when it carries no error or its code is one that raises no banner.
    static func session(_ snap: StatusSnapshot, remedyFor: (String?) -> String?) -> Notice? {
        guard let message = snap.lastError, !message.isEmpty else { return nil }
        let code = snap.lastIncident?.code
        if let code, ActionTable.silentInSnapshots.contains(code) { return nil }
        let identity = snap.lastIncident.map { incidentIdentity($0.id) } ?? message
        return Notice(identity: identity, source: .snapshot, code: code,
                      title: ActionTable.title(for: code, context: .session),
                      message: message,
                      remedy: snap.lastIncident?.remedy ?? remedyFor(code),
                      incidentId: snap.lastIncident?.id,
                      action: ActionTable.action(for: code))
    }
}
