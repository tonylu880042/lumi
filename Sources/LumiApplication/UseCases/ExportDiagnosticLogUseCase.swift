import Foundation

/// Non-secret app metadata written to the diagnostic log header.
public struct DiagnosticLogExportMetadata: Equatable, Sendable {
    public let appVersion: String
    public let buildNumber: String
    public let environment: String

    public init(
        appVersion: String,
        buildNumber: String,
        environment: String
    ) {
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.environment = environment
    }
}

/// Formatted plain-text diagnostic export ready to save and share.
public struct DiagnosticLogExportDocument: Equatable, Sendable {
    public let filename: String
    public let content: String
    public let entryCount: Int

    public init(
        filename: String,
        content: String,
        entryCount: Int
    ) {
        self.filename = filename
        self.content = content
        self.entryCount = entryCount
    }
}

/// Collects and formats recent privacy-safe subsystem diagnostics into a single
/// plain-text document suitable for local sharing.
public struct ExportDiagnosticLogUseCase: Sendable {
    public static let defaultLookbackInterval: TimeInterval = 24 * 60 * 60
    public static let defaultMaxEntries = 2_000

    private let port: any DiagnosticLogExportPort
    private let metadata: DiagnosticLogExportMetadata
    private let lookbackInterval: TimeInterval
    private let maxEntries: Int
    private let now: @Sendable () -> Date

    public init(
        port: any DiagnosticLogExportPort,
        metadata: DiagnosticLogExportMetadata,
        lookbackInterval: TimeInterval = ExportDiagnosticLogUseCase.defaultLookbackInterval,
        maxEntries: Int = ExportDiagnosticLogUseCase.defaultMaxEntries,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.port = port
        self.metadata = metadata
        self.lookbackInterval = max(0, lookbackInterval)
        self.maxEntries = max(1, maxEntries)
        self.now = now
    }

    public func execute() async throws -> DiagnosticLogExportDocument {
        let exportedAt = now()
        let since = exportedAt.addingTimeInterval(-lookbackInterval)
        let fetched = try await port.fetchRecentEntries(since: since)

        let sorted = fetched.sorted { lhs, rhs in
            lhs.timestamp < rhs.timestamp
        }
        let bounded: [DiagnosticLogEntry]
        if sorted.count > maxEntries {
            bounded = Array(sorted.suffix(maxEntries))
        } else {
            bounded = sorted
        }

        let taipeiTimeZone = TimeZone(identifier: "Asia/Taipei") ?? TimeZone(secondsFromGMT: 8 * 3600)!
        let filenameFormatter = DateFormatter()
        filenameFormatter.locale = Locale(identifier: "en_US_POSIX")
        filenameFormatter.timeZone = taipeiTimeZone
        filenameFormatter.dateFormat = "yyyyMMdd-HHmmss"

        let lineFormatter = DateFormatter()
        lineFormatter.locale = Locale(identifier: "en_US_POSIX")
        lineFormatter.timeZone = taipeiTimeZone
        lineFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"

        var lines: [String] = [
            "App: Curves Lumi \(metadata.appVersion) (\(metadata.buildNumber))",
            "Environment: \(metadata.environment)",
            "ExportedAt (Asia/Taipei): \(lineFormatter.string(from: exportedAt))",
            "Entries: \(bounded.count)",
            "---"
        ]

        if bounded.isEmpty {
            lines.append("(目前無診斷紀錄)")
        } else {
            for entry in bounded {
                let normalizedMessage = entry.message
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                let stamp = lineFormatter.string(from: entry.timestamp)
                lines.append("[\(stamp)] [\(entry.level.rawValue)] [\(entry.category)] \(normalizedMessage)")
            }
        }

        let filename = "lumi-diagnostics-\(filenameFormatter.string(from: exportedAt)).txt"
        return DiagnosticLogExportDocument(
            filename: filename,
            content: lines.joined(separator: "\n"),
            entryCount: bounded.count
        )
    }
}
