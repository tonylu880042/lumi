import Foundation
import Testing
@testable import LumiApplication
@testable import LumiPresentation

@MainActor
@Suite("Diagnostic log export model")
struct DiagnosticLogExportModelTests {
    @Test("transitions from idle to ready with written file URL and resets after sharing")
    func exportsAndResetsAfterSharing() async {
        let expectedURL = URL(fileURLWithPath: "/tmp/lumi-diagnostics-test.txt")
        let port = PresentationStubDiagnosticLogExportPort(entries: [
            DiagnosticLogEntry(
                timestamp: Date(timeIntervalSince1970: 1_764_580_800),
                category: "identity-recognition",
                level: .notice,
                message: "camera-ready"
            )
        ])
        let useCase = ExportDiagnosticLogUseCase(
            port: port,
            metadata: DiagnosticLogExportMetadata(
                appVersion: "1.0",
                buildNumber: "2",
                environment: "preview"
            )
        )
        let writer = RecordingDocumentWriter(resultURL: expectedURL)
        let model = DiagnosticLogExportModel(
            useCase: useCase,
            writeDocument: { document in
                try writer.write(document)
            }
        )

        #expect(model.state == .idle)

        await model.exportLogs()

        #expect(model.state == .ready(fileURL: expectedURL, entryCount: 1))
        #expect(writer.writtenDocuments.count == 1)

        model.finishSharing()
        #expect(model.state == .idle)
    }

    @Test("maps export failures to static user-safe error copy")
    func mapsFailureToStaticCopy() async {
        struct SecretInternalError: Error, LocalizedError {
            var errorDescription: String? { "sensitive-internal-path" }
        }

        let port = PresentationStubDiagnosticLogExportPort(error: SecretInternalError())
        let useCase = ExportDiagnosticLogUseCase(
            port: port,
            metadata: DiagnosticLogExportMetadata(
                appVersion: "1.0",
                buildNumber: "2",
                environment: "preview"
            )
        )
        let model = DiagnosticLogExportModel(useCase: useCase)

        await model.exportLogs()

        #expect(model.state == .failed(message: DiagnosticLogExportModel.exportFailedMessage))
        if case let .failed(message) = model.state {
            #expect(!message.contains("sensitive-internal-path"))
        }
    }

    @Test("ignores overlapping export requests while already exporting")
    func ignoresConcurrentExportCalls() async {
        let port = GatedDiagnosticLogExportPort()
        let useCase = ExportDiagnosticLogUseCase(
            port: port,
            metadata: DiagnosticLogExportMetadata(
                appVersion: "1.0",
                buildNumber: "2",
                environment: "preview"
            )
        )
        let model = DiagnosticLogExportModel(
            useCase: useCase,
            writeDocument: { _ in URL(fileURLWithPath: "/tmp/lumi-concurrent.txt") }
        )

        let first = Task { await model.exportLogs() }
        await port.waitUntilStarted()
        #expect(model.state == .exporting)

        await model.exportLogs()
        await port.resume()
        await first.value

        #expect(await port.fetchCount == 1)
        #expect(model.state == .ready(fileURL: URL(fileURLWithPath: "/tmp/lumi-concurrent.txt"), entryCount: 0))
    }
}

private final class RecordingDocumentWriter: @unchecked Sendable {
    let resultURL: URL
    private(set) var writtenDocuments: [DiagnosticLogExportDocument] = []

    init(resultURL: URL) {
        self.resultURL = resultURL
    }

    func write(_ document: DiagnosticLogExportDocument) throws -> URL {
        writtenDocuments.append(document)
        return resultURL
    }
}

private actor PresentationStubDiagnosticLogExportPort: DiagnosticLogExportPort {
    private let entries: [DiagnosticLogEntry]
    private let error: (any Error)?

    init(entries: [DiagnosticLogEntry] = [], error: (any Error)? = nil) {
        self.entries = entries
        self.error = error
    }

    func fetchRecentEntries(since: Date) async throws -> [DiagnosticLogEntry] {
        if let error { throw error }
        return entries
    }
}

private actor GatedDiagnosticLogExportPort: DiagnosticLogExportPort {
    private(set) var fetchCount = 0
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var resumeContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false

    func waitUntilStarted() async {
        if hasStarted { return }
        await withCheckedContinuation { continuation in
            startedContinuation = continuation
        }
    }

    func resume() {
        resumeContinuation?.resume()
        resumeContinuation = nil
    }

    func fetchRecentEntries(since: Date) async throws -> [DiagnosticLogEntry] {
        fetchCount += 1
        hasStarted = true
        startedContinuation?.resume()
        startedContinuation = nil
        await withCheckedContinuation { continuation in
            resumeContinuation = continuation
        }
        return []
    }
}
