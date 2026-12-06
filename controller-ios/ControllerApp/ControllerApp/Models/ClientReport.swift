import Foundation
import UIKit

/// One client failure as the backend's `POST /api/incidents` takes it (API-34).
struct ClientReport: Codable, Equatable, Sendable {
    var reportId: String
    var code: String
    var message: String
    var startedAt: Date
    var endedAt: Date
    var attempts: Int
    var appBuild: String
    var osVersion: String
    /// App log lines of a user report (IOS-42); absent for an outage.
    var log: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case reportId = "report_id"
        case code, message
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case attempts
        case appBuild = "app_build"
        case osVersion = "os_version"
        case log
    }

    /// Report bodies carry ISO 8601 times with an offset.
    static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

/// A finished report waiting in the queue, with the client ID in effect when it
/// happened and the backend URL it failed to reach (IOS-35, ADR-0051).
struct QueuedReport: Codable, Equatable, Sendable {
    var clientId: String
    var url: String
    var report: ClientReport
}

/// What the backend answered to a report upload.
struct UploadResult: Decodable, Equatable, Sendable {
    struct Accepted: Decodable, Equatable, Sendable {
        let reportId: String
        let id: Int
        enum CodingKeys: String, CodingKey { case reportId = "report_id"; case id }
    }
    let accepted: [Accepted]
    let duplicates: [String]
}

/// Build and OS strings every report carries.
enum AppInfo {
    static var build: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "unknown"
    }
    static var osVersion: String { "iOS \(UIDevice.current.systemVersion)" }
}
