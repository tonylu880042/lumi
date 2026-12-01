import Foundation
import Testing
@testable import LumiApplication

@Suite("Export diagnostic log use case")
struct ExportDiagnosticLogUseCaseTests {
    @Test("formats header, chronological entries, normalized single-line messages, and filename")
    func formatsHeaderAndChronologicalEntries() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_764_580_800) // 2025-12-01 17:20:00 +0800
        let earlier = fixedNow.addingTimeInterval(-120)
        let later = fixedNow.addingTimeInterval(-10)

        let stub = StubDiagnosticLogExportPort(entries: [
            DiagnosticLogEntry(
                timestamp: later,
                category: "gemini-live",
                level: .error,
                message: "gemini connection failed\nretry scheduled"
            ),
            DiagnosticLogEntry(
                timestamp: earlier,
                category: "cloudkit-auto-backup",
                level: .notice,
                message: "cloudkit_sync_skipped_zone_unavailable"
            )
        ])

        let useCase = ExportDiagnosticLogUseCase(
            port: stub,
            metadata: DiagnosticLogExportMetadata(
                appVersion: "1.0",
                buildNumber: "2",
                environment: "preview"
            ),
            lookbackInterval: 3600,
            maxEntries: 500,
            now: { fixedNow }
        )

        let document = try await useCase.execute()

        #expect(await stub.lastSince == fixedNow.addingTimeInterval(-3600))
        #expect(document.entryCount == 2)
        #expect(document.filename.hasPrefix("lumi-diagnostics-"))
        #expect(document.filename.hasSuffix(".txt"))
        #expect(document.content.contains("App: Curves Lumi 1.0 (2)"))
        #expect(document.content.contains("Environment: preview"))
        #expect(document.content.contains("Entries: 2"))

        let lines = document.content.components(separatedBy: "\n")
        let backupIndex = try #require(
            lines.firstIndex(where: { $0.contains("[NOTICE] [cloudkit-auto-backup] cloudkit_sync_skipped_zone_unavailable") })
        )
        let geminiIndex = try #require(
            lines.firstIndex(where: { $0.contains("[ERROR] [gemini-live] gemini connection failed retry scheduled") })
        )
        #expect(backupIndex < geminiIndex)
    }

    @Test("keeps only the most recent entries when exceeding maxEntries")
    func capsToMostRecentEntries() async throws {
        let base = Date(timeIntervalSince1970: 1_764_580_000)
        let entries = (1...5).map { index in
            DiagnosticLogEntry(
                timestamp: base.addingTimeInterval(Double(index) * 10),
                category: "continuous-experience",
                level: .info,
                message: "event-\(index)"
            )
        }
        let stub = StubDiagnosticLogExportPort(entries: entries)
        let useCase = ExportDiagnosticLogUseCase(
            port: stub,
            metadata: DiagnosticLogExportMetadata(
                appVersion: "1.0",
                buildNumber: "2",
                environment: "preview"
            ),
            maxEntries: 2,
            now: { base.addingTimeInterval(100) }
        )

        let document = try await useCase.execute()

        #expect(document.entryCount == 2)
        #expect(!document.content.contains("event-1"))
        #expect(!document.content.contains("event-3"))
        #expect(document.content.contains("event-4"))
        #expect(document.content.contains("event-5"))
    }

    @Test("returns a clean placeholder when no diagnostic entries exist")
    func emptyEntriesProducePlaceholder() async throws {
        let stub = StubDiagnosticLogExportPort(entries: [])
        let useCase = ExportDiagnosticLogUseCase(
            port: stub,
            metadata: DiagnosticLogExportMetadata(
                appVersion: "1.0",
                buildNumber: "2",
                environment: "preview"
            )
        )

        let document = try await useCase.execute()

        #expect(document.entryCount == 0)
        #expect(document.content.contains("Entries: 0"))
        #expect(document.content.contains("(目前無診斷紀錄)"))
    }

    @Test("propagates port errors to caller")
    func propagatesPortError() async {
        struct SampleError: Error {}
        let stub = StubDiagnosticLogExportPort(error: SampleError())
        let useCase = ExportDiagnosticLogUseCase(
            port: stub,
            metadata: DiagnosticLogExportMetadata(
                appVersion: "1.0",
                buildNumber: "2",
                environment: "preview"
            )
        )

        await #expect(throws: SampleError.self) {
            _ = try await useCase.execute()
        }
    }
}

private actor StubDiagnosticLogExportPort: DiagnosticLogExportPort {
    private let entries: [DiagnosticLogEntry]
    private let error: (any Error)?
    private(set) var lastSince: Date?

    init(entries: [DiagnosticLogEntry] = [], error: (any Error)? = nil) {
        self.entries = entries
        self.error = error
    }

    func fetchRecentEntries(since: Date) async throws -> [DiagnosticLogEntry] {
        lastSince = since
        if let error {
            throw error
        }
        return entries
    }
}
