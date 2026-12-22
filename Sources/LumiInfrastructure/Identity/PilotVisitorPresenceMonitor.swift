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

/// Infrastructure-only result of comparing the current single face against the
/// active session's ephemeral in-memory visitor embedding.
public enum VisitorIdentityProbeResult: Equatable, Sendable {
    case samePerson
    case differentPerson
    case noUsableFace
}

/// Narrow face-presence seam. Unlike identity evidence, this operation never
/// loads or ranks the enrollment gallery.
public protocol PilotVisitorPresenceEvidenceSource: Sendable {
    func startCamera() async throws
    func stopCamera() async
    func captureUsableFace() async throws -> Bool
    func capturePresenceFaceStatus() async throws -> PresenceFaceProbeOutcome
    func probeActiveVisitorIdentity(
        differentPersonThreshold: Double
    ) async throws -> VisitorIdentityProbeResult
    func clearActiveVisitorReference() async
}

public extension PilotVisitorPresenceEvidenceSource {
    func capturePresenceFaceStatus() async throws -> PresenceFaceProbeOutcome {
        try await captureUsableFace() ? .usableFace : .absent
    }

    func probeActiveVisitorIdentity(
        differentPersonThreshold: Double
    ) async throws -> VisitorIdentityProbeResult {
        _ = differentPersonThreshold
        return try await captureUsableFace() ? .samePerson : .noUsableFace
    }

    func clearActiveVisitorReference() async {}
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

    public static let defaultDepartureAbsenceDuration: Duration = .milliseconds(1500)

    private let source: any PilotVisitorPresenceEvidenceSource
    private let departureAbsenceDuration: Duration
    private let arrivalPollInterval: Duration
    private let departurePollInterval: Duration
    private let personChangeProbeInterval: Duration
    private let personChangeConfirmationCount: Int
    private let differentPersonSimilarityThreshold: Double
    private let clock: any PilotVisitorPresenceClock
    private let diagnosticSink: IdentityDiagnosticSink
    private let arrivalCostSink: @Sendable (PresenceCostRecord) -> Void
    private let onConfirmedDeparture: (@Sendable () async -> Void)?
    private var operationInProgress = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        source: any PilotVisitorPresenceEvidenceSource,
        departureAbsenceDuration: Duration = PilotVisitorPresenceMonitor.defaultDepartureAbsenceDuration,
        arrivalPollInterval: Duration = .milliseconds(125),
        departurePollInterval: Duration = .milliseconds(300),
        personChangeProbeInterval: Duration = .milliseconds(1250),
        personChangeConfirmationCount: Int = 2,
        differentPersonSimilarityThreshold: Double = 0.42,
        onConfirmedDeparture: (@Sendable () async -> Void)? = nil
    ) {
        self.source = source
        self.departureAbsenceDuration = departureAbsenceDuration
        self.arrivalPollInterval = arrivalPollInterval
        self.departurePollInterval = departurePollInterval
        self.personChangeProbeInterval = personChangeProbeInterval
        self.personChangeConfirmationCount = max(1, personChangeConfirmationCount)
        self.differentPersonSimilarityThreshold = differentPersonSimilarityThreshold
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
        self.personChangeProbeInterval = .milliseconds(1250)
        self.personChangeConfirmationCount = 2
        self.differentPersonSimilarityThreshold = 0.42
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
        self.personChangeProbeInterval = .milliseconds(1250)
        self.personChangeConfirmationCount = 2
        self.differentPersonSimilarityThreshold = 0.42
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
        personChangeProbeInterval: Duration = .milliseconds(1250),
        personChangeConfirmationCount: Int = 2,
        differentPersonSimilarityThreshold: Double = 0.42,
        onConfirmedDeparture: (@Sendable () async -> Void)? = nil
    ) {
        self.source = source
        self.departureAbsenceDuration = departureAbsenceDuration
        self.arrivalPollInterval = arrivalPollInterval
        self.departurePollInterval = departurePollInterval
        self.personChangeProbeInterval = personChangeProbeInterval
        self.personChangeConfirmationCount = max(1, personChangeConfirmationCount)
        self.differentPersonSimilarityThreshold = differentPersonSimilarityThreshold
        self.clock = clock
        self.diagnosticSink = diagnosticSink
        self.arrivalCostSink = PresenceCostDiagnostics.record
        self.onConfirmedDeparture = onConfirmedDeparture
    }

    public func waitForVisitor() async throws {
        try await waitForVisitor(onGuidanceChange: { _ in })
    }

    public func waitForVisitor(
        onGuidanceChange: @escaping @Sendable (VisitorPresenceGuidance) async -> Void
    ) async throws {
        try await waitForVisitor(onGuidanceChange: onGuidanceChange, onFramesFlowing: {})
    }

    public func waitForVisitor(
        onGuidanceChange: @escaping @Sendable (VisitorPresenceGuidance) async -> Void,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws {
        let context = RecognitionTimingContext(emitStageLogs: false)
        let pollInterval = arrivalPollInterval
        let maskedConfirmationRequired = 2
        try await runCameraOperation(.arrival) { [source] in
            var consecutiveMaskedCount = 0
            var activeGuidance: VisitorPresenceGuidance = .none
            var framesReported = false
            do {
                while true {
                    try Task.checkCancellation()
                    let started = ContinuousClock.now
                    let outcome = try await RecognitionTimingTrace.$context.withValue(
                        context
                    ) {
                        let result = try await source.capturePresenceFaceStatus()
                        RecognitionTimingDiagnostics.record(
                            .presenceProbe, started.duration(to: .now)
                        )
                        return result
                    }
                    if !framesReported {
                        framesReported = true
                        await onFramesFlowing()
                    }
                    switch outcome {
                    case .usableFace:
                        if activeGuidance != .none {
                            activeGuidance = .none
                            await onGuidanceChange(.none)
                        }
                        return
                    case .maskedFace:
                        consecutiveMaskedCount += 1
                        if consecutiveMaskedCount >= maskedConfirmationRequired,
                           activeGuidance != .unmaskToRecognize {
                            activeGuidance = .unmaskToRecognize
                            await onGuidanceChange(.unmaskToRecognize)
                        }
                    case .absent:
                        consecutiveMaskedCount = 0
                        if activeGuidance != .none {
                            activeGuidance = .none
                            await onGuidanceChange(.none)
                        }
                    }
                    if pollInterval > .zero {
                        try await Task.sleep(for: pollInterval)
                    }
                }
            } catch {
                if activeGuidance != .none {
                    await onGuidanceChange(.none)
                }
                throw error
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
        try await waitForDeparture(allowsPersonChangeDetection: { false })
    }

    public func waitForDeparture(
        allowsPersonChangeDetection: @escaping @Sendable () async -> Bool
    ) async throws {
        try await waitForDeparture(
            allowsPersonChangeDetection: allowsPersonChangeDetection,
            onFramesFlowing: {}
        )
    }

    public func waitForDeparture(
        allowsPersonChangeDetection: @escaping @Sendable () async -> Bool,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws {
        let clock = self.clock
        let absenceDuration = departureAbsenceDuration
        let pollInterval = departurePollInterval
        let probeInterval = personChangeProbeInterval
        let confirmationCount = personChangeConfirmationCount
        let similarityThreshold = differentPersonSimilarityThreshold
        do {
            try await runCameraOperation(.departure) { [source] in
                var absenceStartedAt: Duration?
                var lastIdentityProbeAt: Duration?
                var consecutiveDifferentPersonCount = 0
                var framesReported = false
                func reportFrames() async {
                    guard !framesReported else { return }
                    framesReported = true
                    await onFramesFlowing()
                }
                while true {
                    try Task.checkCancellation()
                    let canCheckPersonChange = await allowsPersonChangeDetection()
                    let now = await clock.now()

                    if !canCheckPersonChange {
                        consecutiveDifferentPersonCount = 0
                        lastIdentityProbeAt = nil
                    }

                    let isIdentityProbeDue: Bool
                    if canCheckPersonChange, absenceStartedAt == nil {
                        if let lastIdentityProbeAt {
                            isIdentityProbeDue = now >= lastIdentityProbeAt + probeInterval
                        } else {
                            isIdentityProbeDue = true
                        }
                    } else {
                        isIdentityProbeDue = false
                    }

                    if isIdentityProbeDue {
                        let probe = try await source.probeActiveVisitorIdentity(
                            differentPersonThreshold: similarityThreshold
                        )
                        await reportFrames()
                        switch probe {
                        case .samePerson:
                            absenceStartedAt = nil
                            consecutiveDifferentPersonCount = 0
                            lastIdentityProbeAt = now
                        case .differentPerson:
                            absenceStartedAt = nil
                            consecutiveDifferentPersonCount += 1
                            lastIdentityProbeAt = now
                            if consecutiveDifferentPersonCount >= confirmationCount {
                                return
                            }
                        case .noUsableFace:
                            consecutiveDifferentPersonCount = 0
                            lastIdentityProbeAt = nil
                            if let started = absenceStartedAt {
                                if now >= started + absenceDuration {
                                    return
                                }
                            } else {
                                absenceStartedAt = now
                            }
                        }
                    } else {
                        let hasUsableFace = try await source.captureUsableFace()
                        await reportFrames()
                        if hasUsableFace {
                            if absenceStartedAt != nil {
                                // A face returned after a brief (< 3 s) gap; probe
                                // identity promptly on the next quiet tick.
                                lastIdentityProbeAt = nil
                            }
                            absenceStartedAt = nil
                        } else {
                            consecutiveDifferentPersonCount = 0
                            lastIdentityProbeAt = nil
                            if let started = absenceStartedAt {
                                if now >= started + absenceDuration {
                                    return
                                }
                            } else {
                                absenceStartedAt = now
                            }
                        }
                    }

                    if pollInterval > .zero {
                        try await Task.sleep(for: pollInterval)
                    }
                }
            }
        } catch {
            await source.clearActiveVisitorReference()
            throw error
        }
        await source.clearActiveVisitorReference()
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
            if error as? IdentityCalibrationError == .cameraPermissionDenied {
                throw VisitorPresenceMonitoringError.cameraPermissionDenied
            }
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
