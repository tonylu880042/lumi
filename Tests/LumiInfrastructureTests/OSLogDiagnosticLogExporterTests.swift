import Foundation
import OSLog
import Testing
@testable import LumiApplication
@testable import LumiInfrastructure

@Suite("OSLog diagnostic log exporter")
struct OSLogDiagnosticLogExporterTests {
    @Test("maps OSLogEntryLog levels to DiagnosticLogLevel")
    func mapsOSLogLevels() {
        #expect(OSLogDiagnosticLogExporter.mapLevel(.debug) == .debug)
        #expect(OSLogDiagnosticLogExporter.mapLevel(.info) == .info)
        #expect(OSLogDiagnosticLogExporter.mapLevel(.notice) == .notice)
        #expect(OSLogDiagnosticLogExporter.mapLevel(.error) == .error)
        #expect(OSLogDiagnosticLogExporter.mapLevel(.fault) == .fault)
        #expect(OSLogDiagnosticLogExporter.mapLevel(.undefined) == .info)
    }

    @Test("reads recent entries from current process without throwing")
    func readsCurrentProcessEntries() async throws {
        let exporter = OSLogDiagnosticLogExporter(subsystem: "com.curves.lumi")
        let entries = try await exporter.fetchRecentEntries(
            since: Date().addingTimeInterval(-60)
        )
        #expect(entries.allSatisfy { !$0.category.isEmpty })
    }
}
