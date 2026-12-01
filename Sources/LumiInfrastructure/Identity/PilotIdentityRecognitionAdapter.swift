import LumiApplication
import LumiDomain

/// Minimal evidence source used by the 44B pilot adapter.
///
/// Implementations keep camera frames, embeddings, and SDK values inside
/// Infrastructure. Each capture must measure one newly armed camera frame.
public protocol PilotRecognitionEvidenceSource: Sendable {
    func startCamera() async throws
    func stopCamera() async
    func captureReturnVisit() async throws -> IdentityCalibrationReturnResult
}

public enum PilotIdentityRecognitionError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case operationInProgress
    case failed

    public var description: String {
        "Pilot identity recognition failed."
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .enum)
    }
}

/// DEBUG-only bridge from the validated calibration graph to the existing
/// `IdentityRecognitionPort`.
///
/// The adapter captures exactly the policy's three fresh observations, stops
/// the camera, and exposes only known/unknown. Pilot policy reasons and raw
/// scores never cross the Application port.
public actor PilotIdentityRecognitionAdapter: IdentityRecognitionPort {
    private let source: any PilotRecognitionEvidenceSource
    private let policy = RecognitionConfidencePolicy(configuration: .pilot44B)
    private let diagnosticSink: IdentityDiagnosticSink
    private let shadowEvaluator: (any RecognitionShadowEvaluationPort)?
#if DEBUG
    private let liveQueryCapture: LiveQueryCaptureController?
#endif
    private var recognitionInProgress = false

#if DEBUG
    public init(
        source: any PilotRecognitionEvidenceSource,
        shadowEvaluator: (any RecognitionShadowEvaluationPort)? = nil,
        liveQueryCapture: LiveQueryCaptureController? = nil
    ) {
        self.source = source
        self.diagnosticSink = IdentityDiagnostics.record
        self.shadowEvaluator = shadowEvaluator
        self.liveQueryCapture = liveQueryCapture
    }

    init(
        source: any PilotRecognitionEvidenceSource,
        diagnosticSink: @escaping IdentityDiagnosticSink,
        shadowEvaluator: (any RecognitionShadowEvaluationPort)? = nil,
        liveQueryCapture: LiveQueryCaptureController? = nil
    ) {
        self.source = source
        self.diagnosticSink = diagnosticSink
        self.shadowEvaluator = shadowEvaluator
        self.liveQueryCapture = liveQueryCapture
    }
#else
    public init(
        source: any PilotRecognitionEvidenceSource,
        shadowEvaluator: (any RecognitionShadowEvaluationPort)? = nil
    ) {
        self.source = source
        self.diagnosticSink = IdentityDiagnostics.record
        self.shadowEvaluator = shadowEvaluator
    }
#endif

    public func recognizeCurrentVisitor() async throws -> RecognitionResult {
        guard !recognitionInProgress else {
            throw PilotIdentityRecognitionError.operationInProgress
        }
        recognitionInProgress = true
        defer { recognitionInProgress = false }
        let recognitionStarted = ContinuousClock.now
        let timingContext = RecognitionTimingContext()
#if DEBUG
        let captureGeneration: Int?
        if let liveQueryCapture {
            captureGeneration = await liveQueryCapture.encounterGeneration
        } else {
            captureGeneration = nil
        }
#endif

        do {
            try Task.checkCancellation()
            try await source.startCamera()
            try Task.checkCancellation()

            var observations: [RecognitionObservation] = []
            var capturedFaces: [CapturedRecognitionFace?] = []
            observations.reserveCapacity(
                RecognitionConfidencePolicyConfiguration.pilot44B.observationCount
            )
            capturedFaces.reserveCapacity(
                RecognitionConfidencePolicyConfiguration.pilot44B.observationCount
            )
            let collectionStarted = ContinuousClock.now
            let gallerySequence = RecognitionGallerySequenceContext()
            var earlyDecided: RecognitionDecision?
            for _ in 0..<RecognitionConfidencePolicyConfiguration.pilot44B.observationCount {
#if DEBUG
                let groundTruthMemberID = liveQueryCapture?.groundTruthMemberID
#else
                let groundTruthMemberID: MemberID? = nil
#endif
                let captureContext = RecognitionObservationCaptureContext(
                    startedAt: recognitionStarted,
                    groundTruthMemberID: groundTruthMemberID
                )
                let result = try await RecognitionGallerySequenceTrace.$context.withValue(
                    gallerySequence
                ) {
                    try await RecognitionTimingTrace.$context.withValue(
                        timingContext
                    ) {
                        try await RecognitionObservationTrace.$context.withValue(
                            captureContext
                        ) {
                            try await source.captureReturnVisit()
                        }
                    }
                }
                try Task.checkCancellation()
                observations.append(try Self.map(result))
                capturedFaces.append(captureContext.snapshot())
                if let decided = policy.earlyDecision(partialObservations: observations) {
                    earlyDecided = decided
                    break
                }
            }
            RecognitionTimingTrace.$context.withValue(timingContext) {
                RecognitionTimingDiagnostics.record(
                    .observationCollection,
                    collectionStarted.duration(to: .now)
                )
            }

            await source.stopCamera()
            try Task.checkCancellation()
            let productionDecisionStarted = ContinuousClock.now
            let decision = earlyDecided ?? policy.decide(observations: observations)
            let decisionAt = ContinuousClock.now
            RecognitionTimingTrace.$context.withValue(timingContext) {
                RecognitionTimingDiagnostics.record(
                    .productionDecision,
                    productionDecisionStarted.duration(to: decisionAt)
                )
            }
            diagnosticSink(.recognitionDecision(decision))
            let production = Self.map(decision)
            let decisionWasKnown: Bool
            switch decision {
            case .known: decisionWasKnown = true
            case .unknown: decisionWasKnown = false
            }

            if let shadowEvaluator {
                let timing = timingContext.timing(
                    decisionLatency: recognitionStarted.duration(to: decisionAt),
                    decisionWasKnown: decisionWasKnown,
                    at: decisionAt
                )
                // Quality and continuity are computed after the V1 result.
                // This task cannot block, replace or throw into production.
                Task.detached(priority: .utility) {
                    let qualityStarted = ContinuousClock.now
                    let qualityPolicy = FaceQualityPolicy(
                        configuration: .unvalidatedInitial
                    )
                    let observationEvidence = zip(observations, capturedFaces).map {
                        observation, face in
                        RecognitionObservationEvidence(
                            observation: observation,
                            bounds: face?.bounds,
                            faceQuality: face.map {
                                qualityPolicy.evaluate($0.qualityInput)
                            },
                            captureOffsetMilliseconds:
                                face?.captureOffsetMilliseconds
                        )
                    }
                    let qualityMilliseconds = RecognitionTimingContext.milliseconds(
                        qualityStarted.duration(to: .now)
                    )
                    let continuityStarted = ContinuousClock.now
                    let continuity = FaceContinuityPolicy(
                        configuration: .unvalidatedInitial
                    ).evaluate(observationEvidence)
                    let continuityMilliseconds = RecognitionTimingContext.milliseconds(
                        continuityStarted.duration(to: .now)
                    )
                    guard let evidence = try? RecognitionEvidence(
                        observations: observations,
                        observationEvidence: observationEvidence,
                        continuityEvidence: continuity
                    ) else { return }
                    await shadowEvaluator.evaluate(
                        evidence: evidence,
                        production: production,
                        timing: timing.addingShadowMeasurements(
                            qualityMilliseconds: qualityMilliseconds,
                            continuityMilliseconds: continuityMilliseconds
                        )
                    )
#if DEBUG
                    if let liveQueryCapture = self.liveQueryCapture, let captureGeneration,
                       let eventID = timing.traceID,
                       let first = observations.indices.first(where: { index in
                           if case .ranked = observations[index] {
                               return capturedFaces[index]?.trackedSimilarity != nil
                           }
                           return false
                       }),
                       let similarity = capturedFaces[first]?.trackedSimilarity {
                        await liveQueryCapture.capture(
                            eventID: eventID,
                            encounterGeneration: captureGeneration,
                            observationIndex: first,
                            trackedSimilarity: similarity,
                            sampleSimilarities:
                                capturedFaces[first]?.sampleSimilarities ?? [],
                            qualityInput: capturedFaces[first]?.qualityInput,
                            alignmentGeometry:
                                capturedFaces[first]?.alignmentGeometry
                        )
                    }
#endif
                }
            }
            return production
        } catch IdentityCalibrationError.stalled {
            await source.stopCamera()
            guard !Task.isCancelled else { throw CancellationError() }
            throw IdentityRecognitionError.cameraStalled
        } catch let cancellation as CancellationError {
            await source.stopCamera()
            throw cancellation
        } catch {
            await source.stopCamera()
            if Task.isCancelled {
                throw CancellationError()
            }
            throw PilotIdentityRecognitionError.failed
        }
    }

    private static func map(
        _ result: IdentityCalibrationReturnResult
    ) throws -> RecognitionObservation {
        switch result {
        case .noUsableFace:
            return .noUsableFace
        case let .measured(evidence):
            guard let top1 = evidence.top1 else {
                return .noCandidates
            }
            let best = try RecognitionMatchCandidate(
                memberID: top1.memberID,
                similarity: top1.cosineSimilarity
            )
            let second: RecognitionMatchCandidate?
            if let top2 = evidence.top2 {
                second = try RecognitionMatchCandidate(
                    memberID: top2.memberID,
                    similarity: top2.cosineSimilarity
                )
            } else {
                second = nil
            }
            return .ranked(best: best, second: second)
        }
    }

    private static func map(_ decision: RecognitionDecision) -> RecognitionResult {
        switch decision {
        case let .known(memberID, confidence):
            .known(memberID: memberID, confidence: confidence)
        case .unknown:
            .unknown
        }
    }
}

extension CoreMLIdentityCalibrationService: PilotRecognitionEvidenceSource {}
