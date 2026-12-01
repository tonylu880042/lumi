import Foundation

/// Severity level for a privacy-safe diagnostic log entry.
public enum DiagnosticLogLevel: String, Equatable, Sendable {
    case debug = "DEBUG"
    case info = "INFO"
    case notice = "NOTICE"
    case error = "ERROR"
    case fault = "FAULT"
}

/// Framework-neutral diagnostic log line returned by Infrastructure.
public struct DiagnosticLogEntry: Equatable, Sendable {
    public let timestamp: Date
    public let category: String
    public let level: DiagnosticLogLevel
    public let message: String

    public init(
        timestamp: Date,
        category: String,
        level: DiagnosticLogLevel,
        message: String
    ) {
        self.timestamp = timestamp
        self.category = category
        self.level = level
        self.message = message
    }
}

/// Reads recent privacy-safe diagnostic entries for the app's subsystem.
public protocol DiagnosticLogExportPort: Sendable {
    func fetchRecentEntries(since: Date) async throws -> [DiagnosticLogEntry]
}
