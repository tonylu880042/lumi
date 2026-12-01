import Foundation
import LumiApplication
import Observation

/// Presentation-owned export lifecycle for one-tap diagnostic log sharing.
public enum DiagnosticLogExportState: Equatable, Sendable {
    case idle
    case exporting
    case ready(fileURL: URL, entryCount: Int)
    case failed(message: String)
}

@MainActor
@Observable
public final class DiagnosticLogExportModel {
    public static let exportFailedMessage = "無法匯出診斷紀錄，請稍後再試。"

    public private(set) var state: DiagnosticLogExportState = .idle

    private let useCase: ExportDiagnosticLogUseCase
    private let writeDocument: @Sendable (DiagnosticLogExportDocument) throws -> URL
    private var previousExportedFileURL: URL?

    public init(
        useCase: ExportDiagnosticLogUseCase,
        writeDocument: (@Sendable (DiagnosticLogExportDocument) throws -> URL)? = nil
    ) {
        self.useCase = useCase
        self.writeDocument = writeDocument ?? Self.writeTemporaryDocument
    }

    public func exportLogs() async {
        guard state != .exporting else { return }
        state = .exporting

        do {
            let document = try await useCase.execute()
            let fileURL = try writeDocument(document)
            if let previous = previousExportedFileURL, previous != fileURL {
                try? FileManager.default.removeItem(at: previous)
            }
            previousExportedFileURL = fileURL
            state = .ready(fileURL: fileURL, entryCount: document.entryCount)
        } catch {
            state = .failed(message: Self.exportFailedMessage)
        }
    }

    public func finishSharing() {
        if case .ready = state {
            state = .idle
        }
    }

    nonisolated private static func writeTemporaryDocument(
        _ document: DiagnosticLogExportDocument
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumiDiagnosticExports", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let fileURL = directory.appendingPathComponent(document.filename)
        try Data(document.content.utf8).write(to: fileURL, options: .atomic)
        return fileURL
    }
}
