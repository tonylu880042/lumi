import Foundation
import LumiApplication
#if canImport(OSLog)
import OSLog
#endif

/// Reads privacy-safe unified logs emitted by the current process for the
/// specified subsystem (`com.curves.lumi`).
public struct OSLogDiagnosticLogExporter: DiagnosticLogExportPort, Sendable {
    public static let defaultSubsystem = "com.curves.lumi"

    private let subsystem: String

    public init(subsystem: String = OSLogDiagnosticLogExporter.defaultSubsystem) {
        self.subsystem = subsystem
    }

    public func fetchRecentEntries(since: Date) async throws -> [DiagnosticLogEntry] {
        let targetSubsystem = subsystem
        return try await Task.detached(priority: .userInitiated) {
            try Self.readEntriesSynchronously(subsystem: targetSubsystem, since: since)
        }.value
    }

#if canImport(OSLog)
    static func mapLevel(_ level: OSLogEntryLog.Level) -> DiagnosticLogLevel {
        switch level {
        case .debug:
            return .debug
        case .info:
            return .info
        case .notice:
            return .notice
        case .error:
            return .error
        case .fault:
            return .fault
        case .undefined:
            return .info
        @unknown default:
            return .info
        }
    }
#endif

    private static func readEntriesSynchronously(
        subsystem: String,
        since: Date
    ) throws -> [DiagnosticLogEntry] {
#if canImport(OSLog)
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let position = store.position(date: since)
        let predicate = NSPredicate(format: "subsystem == %@", subsystem)
        let rawEntries = try store.getEntries(at: position, matching: predicate)

        var entries: [DiagnosticLogEntry] = []
        for entry in rawEntries {
            guard let logEntry = entry as? OSLogEntryLog else { continue }
            entries.append(
                DiagnosticLogEntry(
                    timestamp: logEntry.date,
                    category: logEntry.category,
                    level: mapLevel(logEntry.level),
                    message: logEntry.composedMessage
                )
            )
        }
        return entries
#else
        return []
#endif
    }
}
