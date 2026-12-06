import Foundation
import Combine

/// Something that can send reports to a backend (IOS-35); `BackendClient` is
/// the real one, tests use a fake.
protocol ReportUploading: Sendable {
    func uploadReports(_ reports: [ClientReport], clientId: String, sentAt: Date) async throws -> UploadResult
}

/// The client failure queue and the open outage, kept on disk in
/// `client-reports.json` (IOS-35, ADR-0050, ADR-0051).
@MainActor
final class ReportQueue: ObservableObject {
    static let maxReports = 200
    static let maxAge: TimeInterval = 30 * 24 * 3600

    @Published private(set) var reports: [QueuedReport] = []
    private(set) var open = OutageTracker.Persisted()

    private let fileURL: URL
    private let now: () -> Date
    private var uploading = false

    private struct FileContents: Codable {
        var open: OutageTracker.Persisted
        var queue: [QueuedReport]
    }

    init(directory: URL, now: @escaping () -> Date = Date.init) {
        self.fileURL = directory.appendingPathComponent("client-reports.json")
        self.now = now
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: fileURL),
           let c = try? ClientReport.makeDecoder().decode(FileContents.self, from: data) {
            open = c.open
            reports = c.queue
        }
        trim()
    }

    /// Application Support, the default home of the file.
    static func defaultDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    // MARK: - Changes

    func enqueue(_ items: [QueuedReport]) {
        guard !items.isEmpty else { return }
        reports.append(contentsOf: items)
        trim()
        save()
    }

    /// The tracker's open outage and run, written at every change.
    func saveOpen(_ persisted: OutageTracker.Persisted) {
        guard persisted != open else { return }
        open = persisted
        save()
    }

    /// At most 200 reports, none older than 30 days: the old go first, then
    /// the oldest.
    private func trim() {
        let cutoff = now().addingTimeInterval(-Self.maxAge)
        var kept = reports.filter { $0.report.endedAt >= cutoff }
        if kept.count > Self.maxReports { kept.removeFirst(kept.count - Self.maxReports) }
        if kept != reports { reports = kept; save() }
    }

    private func save() {
        let c = FileContents(open: open, queue: reports)
        if let data = try? ClientReport.makeEncoder().encode(c) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: - Upload

    /// Sends the queue, one batch per client ID (each with that ID as
    /// `X-Client-Id`), to the backend now reached. Returns app-log lines.
    func upload(using uploader: ReportUploading, receivingURL: URL) async -> [String] {
        guard !uploading, !reports.isEmpty else { return [] }
        uploading = true
        defer { uploading = false }
        var lines: [String] = []
        var order: [String] = []
        for r in reports where !order.contains(r.clientId) { order.append(r.clientId) }
        for clientId in order {
            let batch = reports.filter { $0.clientId == clientId }
            let wire = batch.map { Self.wireReport($0, receiving: receivingURL) }
            do {
                let result = try await uploader.uploadReports(wire, clientId: clientId, sentAt: now())
                let done = Set(result.accepted.map { $0.reportId.lowercased() } + result.duplicates.map { $0.lowercased() })
                reports.removeAll { $0.clientId == clientId && done.contains($0.report.reportId.lowercased()) }
                lines.append("Uploaded \(batch.count) report(s) for client \(clientId): \(result.accepted.count) accepted, \(result.duplicates.count) already stored.")
            } catch let e as BackendError where e.status == 422 {
                reports.removeAll { $0.clientId == clientId && batch.contains($0) }
                lines.append("The backend refused \(batch.count) report(s) for client \(clientId) as malformed (HTTP 422); they were dropped.")
            } catch let e as BackendError {
                lines.append("Report upload for client \(clientId) failed: \(e.message); \(batch.count) report(s) kept for the next try.")
            } catch {
                lines.append("Report upload for client \(clientId) failed: \(error.localizedDescription); \(batch.count) report(s) kept for the next try.")
            }
        }
        save()
        return lines
    }

    /// The report as sent: with a note when the receiving backend is not the
    /// one the outage failed to reach (ADR-0051).
    static func wireReport(_ q: QueuedReport, receiving: URL) -> ClientReport {
        var r = q.report
        if q.url != receiving.absoluteString {
            r.message += " This report is being sent to \(receiving.absoluteString), not the \(q.url) the app failed to reach, so the host-availability explanation may describe a different host."
        }
        return r
    }
}
