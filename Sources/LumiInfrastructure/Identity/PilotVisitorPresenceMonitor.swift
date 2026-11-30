#if DEBUG

import LumiApplication
import OSLog

struct PresenceCostRecord: Equatable, Sendable {
    let probeCount: Int
    let totalProbeMilliseconds: Int
    let faceDetectionCount: Int
    let faceDetectionMilliseconds: Int?
    let embeddingCount: Int
    let embeddingMilliseconds: Int?
}

private enum PresenceCostDiagnostics {
    private static let logger = Logger(
        subsystem: "com.curves.lumi", category: "recognition-v2-presence-cost"
    )

    static func record(_ result: PresenceCostRecord) {
        logger.info(
            "arrival_probe_count=\(result.probeCount, privacy: .public) arrival_probe_total_ms=\(result.totalProbeMilliseconds, privacy: .public) face_detection_count=\(result.faceDetectionCount, privacy: .public) face_detection_ms=\(result.faceDetectionMilliseconds ?? -1, privacy: .public) embedding_count=\(result.embeddingCount, privacy: .public) embedding_ms=\(result.embeddingMilliseconds ?? -1, privacy: .public)"
        )
    }
}

/// Narrow face-presence seam. Unlike identity evidence, this operation never
/// loads or ranks the enrollment gallery.
public protocol PilotVisitorPresenceEvidenceSource: Sendable {
    func startCamera() async throws
    func stopCamera() async
    func captureUsableFace() async throws -> Bool
}

/// Monotonic time seam for deterministic continuous-absence tests.
protocol PilotVisitorPresenceClock: Sendable {
    func now() async -> Duration
}

private struct ContinuousPilotVisitorPresenceClock: PilotVisitorPresenceClock {
    private let origin = ContinuousClock.now

    func now() -> Duration {
        origin.duration(to: .now)
    }
}

/// DEBUG-Live presence monitor reusing the already validated camera and face
/// pipeline. A true observation means one usable face was found without
/// loading or matching the enrollment gallery.
public actor PilotVisitorPresenceMonitor: VisitorPresenceMonitoringPort {
    private enum Operation {
        case arrival
        case departure

        var started: IdentityDiagnosticEvent {
            self == .arrival ? .presenceArrivalStarted : .presenceDepartureStarted
        }

        var succeeded: IdentityDiagnosticEvent {
            self == .arrival ? .presenceArrivalSucceeded : .presenceDepartureSucceeded
        }

        var cancelled: IdentityDiagnosticEvent {
            self == .arrival ? .presenceArrivalCancelled : .presenceDepartureCancelled
        }

        var cameraStartFailed: IdentityDiagnosticEvent {
            self == .arrival
                ? .presenceArrivalFailedCameraStart
                : .presenceDepartureFailedCameraStart
        }

        var faceCaptureFailed: IdentityDiagnosticEvent {
            self == .arrival
                ? .presenceArrivalFailedFaceCapture
                : .presenceDepartureFailedFaceCapture
        }
    }

    private let source: any PilotVisitorPresenceEvidenceSource
    private let departureAbsenceDuration: Duration
    private let arrivalPollInterval: Duration
    private let departurePollInterval: Duration
    private let clock: any PilotVisitorPresenceClock
    private let diagnosticSink: IdentityDiagnosticSink
    private let arrivalCostSink: @Sendable (PresenceCostRecord) -> Void
    private let onConfirmedDeparture: (@Sendable () async -> Void)?
    private var operationInProgress = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        source: any PilotVisitorPresenceEvidenceSource,
        departureAbsenceDuration: Duration = .seconds(3),
        arrivalPollInterval: Duration = .milliseconds(125),
        departurePollInterval: Duration = .milliseconds(250),
        onConfirmedDeparture: (@Sendable () async -> Void)? = nil
    ) {
        self.source = source
        self.departureAbsenceDuration = departureAbsenceDuration
        self.arrivalPollInterval = arrivalPollInterval
        self.departurePollInterval = departurePollInterval
        self.clock = ContinuousPilotVisitorPresenceClock()
        self.diagnosticSink = IdentityDiagnostics.record
        self.arrivalCostSink = PresenceCostDiagnostics.record
        self.onConfirmedDeparture = onConfirmedDeparture
    }

    init(
        source: any PilotVisitorPresenceEvidenceSource,
        departureAbsenceDuration: Duration,
        diagnosticSink: @escaping IdentityDiagnosticSink
    ) {
        self.source = source
        self.departureAbsenceDuration = departureAbsenceDuration
        self.arrivalPollInterval = .zero
        self.departurePollInterval = .zero
        self.clock = ContinuousPilotVisitorPresenceClock()
        self.diagnosticSink = diagnosticSink
        self.arrivalCostSink = PresenceCostDiagnostics.record
        self.onConfirmedDeparture = nil
    }

    init(
        source: any PilotVisitorPresenceEvidenceSource,
        departureAbsenceDuration: Duration,
        arrivalCostSink: @escaping @Sendable (PresenceCostRecord) -> Void
    ) {
        self.source = source
        self.departureAbsenceDuration = departureAbsenceDuration
        self.arrivalPollInterval = .zero
        self.departurePollInterval = .zero
        self.clock = ContinuousPilotVisitorPresenceClock()
        self.diagnosticSink = IdentityDiagnostics.record
        self.arrivalCostSink = arrivalCostSink
        self.onConfirmedDeparture = nil
    }

    init(
        source: any PilotVisitorPresenceEvidenceSource,
        departureAbsenceDuration: Duration,
        clock: any PilotVisitorPresenceClock,
        diagnosticSink: @escaping IdentityDiagnosticSink =
            IdentityDiagnostics.record,
        arrivalPollInterval: Duration = .zero,
        departurePollInterval: Duration = .zero,
        onConfirmedDeparture: (@Sendable () async -> Void)? = nil
    ) {
        self.source = source
        self.departureAbsenceDuration = departureAbsenceDuration
        self.arrivalPollInterval = arrivalPollInterval
        self.departurePollInterval = departurePollInterval
        self.clock = clock
        self.diagnosticSink = diagnosticSink
        self.arrivalCostSink = PresenceCostDiagnostics.record
        self.onConfirmedDeparture = onConfirmedDeparture
    }

    public func waitForVisitor() async throws {
        let context = RecognitionTimingContext(emitStageLogs: false)
        let pollInterval = arrivalPollInterval
        try await runCameraOperation(.arrival) { [source] in
            while true {
                try Task.checkCancellation()
                let started = ContinuousClock.now
                let hasFace = try await RecognitionTimingTrace.$context.withValue(
                    context
                ) {
                    let result = try await source.captureUsableFace()
                    RecognitionTimingDiagnostics.record(
                        .presenceProbe, started.duration(to: .now)
                    )
                    return result
                }
                if hasFace {
                    return
                }
                if pollInterval > .zero {
                    try await Task.sleep(for: pollInterval)
                }
            }
        }
        arrivalCostSink(PresenceCostRecord(
            probeCount: context.stageCount(.presenceProbe),
            totalProbeMilliseconds: context.stageMilliseconds(.presenceProbe) ?? 0,
            faceDetectionCount: context.stageCount(.faceDetection),
            faceDetectionMilliseconds: context.stageMilliseconds(.faceDetection),
            embeddingCount: context.stageCount(.embeddingGeneration),
            embeddingMilliseconds: context.stageMilliseconds(.embeddingGeneration)
        ))
    }

    public func waitForDeparture() async throws {
        let clock = self.clock
        let absenceDuration = departureAbsenceDuration
        let pollInterval = departurePollInterval
        try await runCameraOperation(.departure) { [source] in
            var absenceStartedAt: Duration?
            while true {
                try Task.checkCancellation()
                let hasUsableFace = try await source.captureUsableFace()
                let now = await clock.now()
                if hasUsableFace {
                    absenceStartedAt = nil
                } else {
                    if let absenceStartedAt {
                        if now >= absenceStartedAt + absenceDuration {
                            return
                        }
                    } else {
                        absenceStartedAt = now
                    }
                }
                if pollInterval > .zero {
                    try await Task.sleep(for: pollInterval)
                }
            }
        }
        await onConfirmedDeparture?()
    }

    public func stop() async {
        await source.stopCamera()
    }

    private func runCameraOperation(
        _ kind: Operation,
        _ operation: @Sendable () async throws -> Void
    ) async throws {
        try await acquireOperationSlot()
        defer { releaseOperationSlot() }
        diagnosticSink(kind.started)

        do {
            try Task.checkCancellation()
            try await source.startCamera()
            try Task.checkCancellation()
        } catch let cancellation as CancellationError {
            await source.stopCamera()
            diagnosticSink(kind.cancelled)
            throw cancellation
        } catch {
            await source.stopCamera()
            if Task.isCancelled {
                diagnosticSink(kind.cancelled)
                throw CancellationError()
            }
            diagnosticSink(kind.cameraStartFailed)
            throw VisitorPresenceMonitoringError.failed
        }

        do {
            try await operation()
            await source.stopCamera()
            try Task.checkCancellation()
            diagnosticSink(kind.succeeded)
        } catch IdentityCalibrationError.stalled {
            await source.stopCamera()
            guard !Task.isCancelled else { throw CancellationError() }
            diagnosticSink(kind.faceCaptureFailed)
            throw VisitorPresenceMonitoringError.stalled
        } catch let cancellation as CancellationError {
            await source.stopCamera()
            diagnosticSink(kind.cancelled)
            throw cancellation
        } catch {
            await source.stopCamera()
            if Task.isCancelled {
                diagnosticSink(kind.cancelled)
                throw CancellationError()
            }
            diagnosticSink(kind.faceCaptureFailed)
            throw VisitorPresenceMonitoringError.failed
        }
    }

    private func acquireOperationSlot() async throws {
        while operationInProgress {
            try Task.checkCancellation()
            await withCheckedContinuation { continuation in
                operationWaiters.append(continuation)
            }
        }
        try Task.checkCancellation()
        operationInProgress = true
    }

    private func releaseOperationSlot() {
        operationInProgress = false
        let waiters = operationWaiters
        operationWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

extension CoreMLIdentityCalibrationService: PilotVisitorPresenceEvidenceSource {}

#endif
