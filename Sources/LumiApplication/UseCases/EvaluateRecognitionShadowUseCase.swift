import Foundation
import LumiDomain

public enum RecognitionDecisionType: String, Equatable, Sendable {
    case known
    case unknown
    case ambiguous
}

public enum RecognitionValidationCondition: String, Equatable, Sendable {
    case frontNormal = "FRONT_NORMAL"
    case slightLeft = "SLIGHT_LEFT"
    case slightRight = "SLIGHT_RIGHT"
    case near = "NEAR"
    case far = "FAR"
    case bright = "BRIGHT"
    case dim = "DIM"
    case entering = "ENTERING"
    case stationary = "STATIONARY"
    case leaving = "LEAVING"
    case unknownPerson = "UNKNOWN_PERSON"
    case personHandoff = "PERSON_HANDOFF"
}

/// Arbitrary experiment label; never derived from a member identifier.
public struct RecognitionValidationIdentityToken: Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) throws(RecognitionValidationTrialError) {
        let digits = rawValue.dropFirst()
        guard rawValue.first == "P", (2...3).contains(digits.count),
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              digits.contains(where: { $0 != "0" }) else {
            throw .invalidIdentityToken
        }
        self.rawValue = rawValue
    }
}

/// Repeated with each opt-in decision so a JSONL export is self-contained.
public struct RecognitionValidationSession: Equatable, Sendable {
    public let sessionID: String
    public let deviceModel: String
    public let osVersion: String
    public let appVersion: String
    public let buildNumber: String
    public let modelIdentifier: String
    public let expectedGallerySamples: Int
    public let plannedEvents: Int
    public let notesCode: String?
    public let startedAt: Date
    public let decisionConfiguration: RecognitionDecisionConfiguration
    public let qualityConfiguration: FaceQualityConfiguration
    public let continuityConfiguration: FaceContinuityConfiguration

    public init(
        sessionID: String, deviceModel: String, osVersion: String,
        appVersion: String, buildNumber: String, modelIdentifier: String,
        expectedGallerySamples: Int, notesCode: String?, startedAt: Date,
        plannedEvents: Int = 1,
        decisionConfiguration: RecognitionDecisionConfiguration = .phase3Shadow,
        qualityConfiguration: FaceQualityConfiguration = .unvalidatedInitial,
        continuityConfiguration: FaceContinuityConfiguration = .unvalidatedInitial
    ) throws(RecognitionValidationTrialError) {
        guard Self.safeCode(sessionID, prefix: "session-"),
              Self.safeMetadata(deviceModel), Self.safeMetadata(osVersion),
              Self.safeMetadata(appVersion), Self.safeMetadata(buildNumber),
              Self.safeMetadata(modelIdentifier), expectedGallerySamples >= 0,
              (1...100).contains(plannedEvents),
              notesCode.map({ Self.allowedNotes.contains($0) }) ?? true else {
            throw .invalidSession
        }
        self.sessionID = sessionID
        self.deviceModel = deviceModel
        self.osVersion = osVersion
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.modelIdentifier = modelIdentifier
        self.expectedGallerySamples = expectedGallerySamples
        self.plannedEvents = plannedEvents
        self.notesCode = notesCode
        self.startedAt = startedAt
        self.decisionConfiguration = decisionConfiguration
        self.qualityConfiguration = qualityConfiguration
        self.continuityConfiguration = continuityConfiguration
    }

    private static func safeCode(_ value: String, prefix: String) -> Bool {
        value.hasPrefix(prefix) && value.count <= 64 && value.count > prefix.count
            && value.utf8.dropFirst(prefix.utf8.count).allSatisfy {
                (48...57).contains($0) || $0 == 45
            }
    }

    private static let allowedNotes: Set<String> = [
        "baseline", "thermal-warm", "after-enrollment", "camera-restart",
        "gallery-change", "lighting-controlled",
    ]

    private static func safeMetadata(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 80 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || $0 == 32 || $0 == 45
                || $0 == 46 || $0 == 95 || $0 == 40 || $0 == 41
        }
    }
}

public enum RecognitionValidationGroundTruth: Equatable, Sendable {
    case known(MemberID)
    case unknown
}

public enum RecognitionValidationTrialError: Error, Equatable, Sendable {
    case invalidTrialID
    case invalidIdentityToken
    case invalidSession
    case invalidIdentityMap
}

/// Opt-in developer ground truth remains transient in the use case. The
/// exported summary contains arbitrary experiment tokens, never a member ID.
public struct RecognitionValidationTrial: Equatable, Sendable {
    public let trialID: String
    public let scenario: RecognitionValidationCondition
    public let groundTruth: RecognitionValidationGroundTruth
    public let groundTruthToken: String
    public let identityTokens: [RecognitionValidationIdentityToken: MemberID]
    public let session: RecognitionValidationSession

    public init(
        trialID: String,
        scenario: RecognitionValidationCondition,
        groundTruth: RecognitionValidationGroundTruth,
        identityTokens: [RecognitionValidationIdentityToken: MemberID],
        session: RecognitionValidationSession,
        groundTruthToken: String? = nil
    ) throws(RecognitionValidationTrialError) {
        guard trialID.hasPrefix("run-"), trialID.count <= 64,
              trialID.count > "run-".count,
              trialID.utf8.dropFirst("run-".utf8.count).allSatisfy({ byte in
                  (48...57).contains(byte) || byte == 45
              }) else {
            throw .invalidTrialID
        }
        guard !identityTokens.isEmpty,
              Set(identityTokens.values).count == identityTokens.count else {
            throw .invalidIdentityMap
        }
        if case let .known(memberID) = groundTruth,
           !identityTokens.values.contains(memberID) {
            throw .invalidIdentityMap
        }
        let resolvedToken: String
        switch groundTruth {
        case let .known(memberID):
            guard let expected = identityTokens.first(where: { $0.value == memberID })?
                .key.rawValue else { throw .invalidIdentityMap }
            resolvedToken = groundTruthToken ?? expected
            guard resolvedToken == expected else { throw .invalidIdentityToken }
        case .unknown:
            resolvedToken = groundTruthToken ?? "UNKNOWN"
            let digits = resolvedToken.dropFirst()
            guard resolvedToken == "UNKNOWN"
                || (resolvedToken.first == "U" && (2...3).contains(digits.count)
                    && digits.allSatisfy({ $0.isASCII && $0.isNumber })
                    && digits.contains(where: { $0 != "0" })) else {
                throw .invalidIdentityToken
            }
        }
        self.trialID = trialID
        self.scenario = scenario
        self.groundTruth = groundTruth
        self.groundTruthToken = resolvedToken
        self.identityTokens = identityTokens
        self.session = session
    }

    public func token(for memberID: MemberID) -> String {
        identityTokens.first(where: { $0.value == memberID })?.key.rawValue
            ?? "OTHER_GALLERY"
    }

}

public struct RecognitionValidationObservationSummary: Equatable, Sendable {
    public let top1Token: String?
    public let top2Token: String?
    public let top1MatchesGroundTruth: Bool?
}

public struct RecognitionValidationSummary: Equatable, Sendable {
    public let eventID: String
    public let session: RecognitionValidationSession
    public let trialID: String
    public let scenario: RecognitionValidationCondition
    public let groundTruthType: RecognitionDecisionType
    public let groundTruthToken: String
    public let productionPredictedToken: String?
    public let shadowPredictedToken: String?
    public let observations: [RecognitionValidationObservationSummary]
    public let productionKnownCorrect: Bool?
    public let shadowKnownCorrect: Bool?
}

/// Per-frame numeric evidence for opt-in calibration; candidate IDs are never
/// copied to telemetry. Routine OSLog still emits only coarse event summaries.
public struct RecognitionObservationTelemetry: Equatable, Sendable {
    public let top1Score: Double?
    public let top2Score: Double?
    public let candidateMargin: Double?
    public let faceQuality: Double?
    public let detectionConfidence: Double?
    public let relativeFaceSize: Double?
    public let edgeSafety: Double?
    public let poseScore: Double?
    public let captureOffsetMilliseconds: Int?
}

/// Identity equality is computed in memory; the code carries no member ID.
public enum RecognitionDisagreement: String, Equatable, Sendable {
    case v1KnownV2KnownSame = "V1_KNOWN__V2_KNOWN_SAME"
    case v1KnownV2KnownDifferent = "V1_KNOWN__V2_KNOWN_DIFFERENT"
    case v1KnownV2Ambiguous = "V1_KNOWN__V2_AMBIGUOUS"
    case v1KnownV2Unknown = "V1_KNOWN__V2_UNKNOWN"
    case v1UnknownV2Known = "V1_UNKNOWN__V2_KNOWN"
    case v1UnknownV2Ambiguous = "V1_UNKNOWN__V2_AMBIGUOUS"
    case v1UnknownV2Unknown = "V1_UNKNOWN__V2_UNKNOWN"

    public static func classify(
        production: RecognitionResult,
        shadow: IdentityDecision
    ) -> Self {
        switch (production, shadow) {
        case let (.known(productionID, _), .known(shadowID, _, _)):
            productionID == shadowID
                ? .v1KnownV2KnownSame : .v1KnownV2KnownDifferent
        case (.known, .ambiguous): .v1KnownV2Ambiguous
        case (.known, .unknown): .v1KnownV2Unknown
        case (.unknown, .known): .v1UnknownV2Known
        case (.unknown, .ambiguous): .v1UnknownV2Ambiguous
        case (.unknown, .unknown): .v1UnknownV2Unknown
        }
    }
}

/// Millisecond measurements. A nil stage was not instrumented, not zero-cost.
public struct RecognitionShadowTiming: Equatable, Sendable {
    public let traceID: UUID?
    public let decisionLatencyMilliseconds: Int
    public let productionDecisionMilliseconds: Int
    public let faceDetectionToStableIdentityMilliseconds: Int?
    public let faceDetectionMilliseconds: Int?
    public let embeddingGenerationMilliseconds: Int?
    public let galleryLoadMilliseconds: Int?
    public let candidateMatchingMilliseconds: Int?
    public let frameAvailabilityMilliseconds: Int?
    public let faceQualityMilliseconds: Int?
    public let cropPreprocessingMilliseconds: Int?
    public let galleryQueryMilliseconds: Int?
    public let galleryDecodeMilliseconds: Int?
    public let observationCollectionMilliseconds: Int?
    public let continuityMilliseconds: Int?
    public let galleryLoadCount: Int?
    public let galleryDecodeCount: Int?
    public let gallerySampleCount: Int?

    public init(
        decisionLatencyMilliseconds: Int,
        productionDecisionMilliseconds: Int,
        faceDetectionToStableIdentityMilliseconds: Int?,
        traceID: UUID? = nil,
        faceDetectionMilliseconds: Int? = nil,
        embeddingGenerationMilliseconds: Int? = nil,
        galleryLoadMilliseconds: Int? = nil,
        candidateMatchingMilliseconds: Int? = nil,
        frameAvailabilityMilliseconds: Int? = nil,
        faceQualityMilliseconds: Int? = nil,
        cropPreprocessingMilliseconds: Int? = nil,
        galleryQueryMilliseconds: Int? = nil,
        galleryDecodeMilliseconds: Int? = nil,
        observationCollectionMilliseconds: Int? = nil,
        continuityMilliseconds: Int? = nil,
        galleryLoadCount: Int? = nil,
        galleryDecodeCount: Int? = nil,
        gallerySampleCount: Int? = nil
    ) {
        self.traceID = traceID
        self.decisionLatencyMilliseconds = max(0, decisionLatencyMilliseconds)
        self.productionDecisionMilliseconds = max(0, productionDecisionMilliseconds)
        self.faceDetectionToStableIdentityMilliseconds =
            faceDetectionToStableIdentityMilliseconds.map { max(0, $0) }
        self.faceDetectionMilliseconds = faceDetectionMilliseconds.map { max(0, $0) }
        self.embeddingGenerationMilliseconds = embeddingGenerationMilliseconds.map { max(0, $0) }
        self.galleryLoadMilliseconds = galleryLoadMilliseconds.map { max(0, $0) }
        self.candidateMatchingMilliseconds = candidateMatchingMilliseconds.map { max(0, $0) }
        self.frameAvailabilityMilliseconds = frameAvailabilityMilliseconds.map { max(0, $0) }
        self.faceQualityMilliseconds = faceQualityMilliseconds.map { max(0, $0) }
        self.cropPreprocessingMilliseconds = cropPreprocessingMilliseconds.map { max(0, $0) }
        self.galleryQueryMilliseconds = galleryQueryMilliseconds.map { max(0, $0) }
        self.galleryDecodeMilliseconds = galleryDecodeMilliseconds.map { max(0, $0) }
        self.observationCollectionMilliseconds = observationCollectionMilliseconds.map { max(0, $0) }
        self.continuityMilliseconds = continuityMilliseconds.map { max(0, $0) }
        self.galleryLoadCount = galleryLoadCount.map { max(0, $0) }
        self.galleryDecodeCount = galleryDecodeCount.map { max(0, $0) }
        self.gallerySampleCount = gallerySampleCount.map { max(0, $0) }
    }

    public func addingShadowMeasurements(
        qualityMilliseconds: Int,
        continuityMilliseconds: Int
    ) -> Self {
        Self(
            decisionLatencyMilliseconds: decisionLatencyMilliseconds,
            productionDecisionMilliseconds: productionDecisionMilliseconds,
            faceDetectionToStableIdentityMilliseconds: faceDetectionToStableIdentityMilliseconds,
            traceID: traceID,
            faceDetectionMilliseconds: faceDetectionMilliseconds,
            embeddingGenerationMilliseconds: embeddingGenerationMilliseconds,
            galleryLoadMilliseconds: galleryLoadMilliseconds,
            candidateMatchingMilliseconds: candidateMatchingMilliseconds,
            frameAvailabilityMilliseconds: frameAvailabilityMilliseconds,
            faceQualityMilliseconds: qualityMilliseconds,
            cropPreprocessingMilliseconds: cropPreprocessingMilliseconds,
            galleryQueryMilliseconds: galleryQueryMilliseconds,
            galleryDecodeMilliseconds: galleryDecodeMilliseconds,
            observationCollectionMilliseconds: observationCollectionMilliseconds,
            continuityMilliseconds: continuityMilliseconds,
            galleryLoadCount: galleryLoadCount,
            galleryDecodeCount: galleryDecodeCount,
            gallerySampleCount: gallerySampleCount
        )
    }
}

/// Structured, member-ID-free telemetry. Exact scores and experiment tokens
/// live only in this transient value; routine OSLog buckets numeric evidence.
public struct RecognitionShadowTelemetryRecord: Equatable, Sendable {
    public let timestamp: Date
    public let productionDecisionType: RecognitionDecisionType
    public let shadowDecisionType: RecognitionDecisionType
    public let disagreement: RecognitionDisagreement
    public let reason: IdentityDecisionReason
    public let top1Score: Double?
    public let top2Score: Double?
    public let candidateMargin: Double?
    public let observationCount: Int
    public let observationScores: [RecognitionObservationTelemetry]
    public let temporalConsistency: Double?
    public let faceQuality: Double?
    public let detectionConfidence: Double?
    public let trackContinuity: Bool?
    public let qualityReasons: [FaceQualityReason]
    public let continuityScore: Double?
    public let spatialConsistency: Double?
    public let timeConsistency: Double?
    public let continuityBreakDetected: Bool?
    public let timing: RecognitionShadowTiming
    public let shadowDecisionMilliseconds: Int
    public let validation: RecognitionValidationSummary?

    public var decisionLatencyMilliseconds: Int {
        timing.decisionLatencyMilliseconds
    }
}

public protocol RecognitionShadowTelemetryPort: Sendable {
    func record(_ record: RecognitionShadowTelemetryRecord) async
}

/// The production adapter sends an immutable V1 result and shared evidence
/// here; only this Application use case runs V2 and publishes diagnostics.
public protocol RecognitionShadowEvaluationPort: Sendable {
    func evaluate(
        evidence: RecognitionEvidence,
        production: RecognitionResult,
        timing: RecognitionShadowTiming
    ) async
}

public struct EvaluateRecognitionShadowUseCase: RecognitionShadowEvaluationPort {
    private let policy: any IdentityDecisionPolicy
    private let telemetry: any RecognitionShadowTelemetryPort
    private let now: @Sendable () -> Date
    private let validationTrial: RecognitionValidationTrial?

    public init(
        policy: any IdentityDecisionPolicy,
        telemetry: any RecognitionShadowTelemetryPort,
        validationTrial: RecognitionValidationTrial? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.policy = policy
        self.telemetry = telemetry
        self.now = now
        self.validationTrial = validationTrial
    }

    public func evaluate(
        evidence: RecognitionEvidence,
        production: RecognitionResult,
        timing: RecognitionShadowTiming
    ) async {
        let started = ContinuousClock.now
        let shadow = policy.decide(evidence: evidence)
        let shadowMilliseconds = Self.milliseconds(started.duration(to: .now))
        let shadowType: RecognitionDecisionType
        let reason: IdentityDecisionReason
        let consistencyMember: MemberID?
        switch shadow {
        case let .known(memberID, _, decisionReason):
            shadowType = .known
            reason = decisionReason
            consistencyMember = memberID
        case let .unknown(decisionReason):
            shadowType = .unknown
            reason = decisionReason
            consistencyMember = evidence.representativeMemberID
        case let .ambiguous(decisionReason):
            shadowType = .ambiguous
            reason = decisionReason
            consistencyMember = evidence.representativeMemberID
        }
        let productionType: RecognitionDecisionType
        switch production {
        case .known: productionType = .known
        case .unknown: productionType = .unknown
        }
        let record = RecognitionShadowTelemetryRecord(
            timestamp: now(),
            productionDecisionType: productionType,
            shadowDecisionType: shadowType,
            disagreement: .classify(production: production, shadow: shadow),
            reason: reason,
            top1Score: evidence.representativeTop1Score,
            top2Score: evidence.representativeTop2Score,
            candidateMargin: evidence.representativeMargin,
            observationCount: evidence.observationCount,
            observationScores: evidence.observations.enumerated().map { index, observation in
                let quality = evidence.observationEvidence?[index].faceQuality
                let offset = evidence.observationEvidence?[index].captureOffsetMilliseconds
                let top1: Double?
                let top2: Double?
                switch observation {
                case let .ranked(best, second):
                    top1 = best.similarity
                    top2 = second?.similarity
                case .noCandidates, .noUsableFace:
                    top1 = nil
                    top2 = nil
                }
                return RecognitionObservationTelemetry(
                    top1Score: top1,
                    top2Score: top2,
                    candidateMargin: top1.flatMap { best in top2.map { best - $0 } },
                    faceQuality: quality?.overallScore,
                    detectionConfidence: quality?.detectionConfidence,
                    relativeFaceSize: quality?.relativeFaceSize,
                    edgeSafety: quality?.edgeSafety,
                    poseScore: quality?.poseScore,
                    captureOffsetMilliseconds: offset
                )
            },
            temporalConsistency: consistencyMember.flatMap {
                evidence.temporalConsistency(for: $0)
            },
            faceQuality: evidence.faceQuality,
            detectionConfidence: evidence.detectionConfidence,
            trackContinuity: evidence.trackContinuity,
            qualityReasons: evidence.observationEvidence?
                .flatMap { $0.faceQuality?.reasons ?? [] }
                .reduce(into: [FaceQualityReason]()) { reasons, reason in
                    if !reasons.contains(reason) { reasons.append(reason) }
                } ?? [],
            continuityScore: evidence.continuityEvidence?.overallScore,
            spatialConsistency: evidence.continuityEvidence?.spatialConsistency,
            timeConsistency: evidence.continuityEvidence?.timeConsistency,
            continuityBreakDetected: evidence.continuityEvidence?.overallScore == nil
                ? nil : evidence.continuityEvidence?.continuityBreakDetected,
            timing: timing,
            shadowDecisionMilliseconds: shadowMilliseconds,
            validation: validationTrial.map { trial in
                RecognitionValidationSummary(
                    eventID: timing.traceID?.uuidString ?? UUID().uuidString,
                    session: trial.session,
                    trialID: trial.trialID,
                    scenario: trial.scenario,
                    groundTruthType: {
                        if case .known = trial.groundTruth { return .known }
                        return .unknown
                    }(),
                    groundTruthToken: trial.groundTruthToken,
                    productionPredictedToken: {
                        guard case let .known(memberID, _) = production else { return nil }
                        return trial.token(for: memberID)
                    }(),
                    shadowPredictedToken: {
                        guard case let .known(memberID, _, _) = shadow else { return nil }
                        return trial.token(for: memberID)
                    }(),
                    observations: evidence.observations.map { observation in
                        guard case let .ranked(best, second) = observation else {
                            return RecognitionValidationObservationSummary(
                                top1Token: nil, top2Token: nil,
                                top1MatchesGroundTruth: nil
                            )
                        }
                        let matches: Bool
                        switch trial.groundTruth {
                        case let .known(expected): matches = best.memberID == expected
                        case .unknown: matches = false
                        }
                        return RecognitionValidationObservationSummary(
                            top1Token: trial.token(for: best.memberID),
                            top2Token: second.map { trial.token(for: $0.memberID) },
                            top1MatchesGroundTruth: matches
                        )
                    },
                    productionKnownCorrect: Self.knownCorrect(
                        production, for: trial.groundTruth
                    ),
                    shadowKnownCorrect: Self.knownCorrect(
                        shadow, for: trial.groundTruth
                    )
                )
            }
        )
        await telemetry.record(record)
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        let total = Double(parts.seconds) * 1_000
            + Double(parts.attoseconds) / 1_000_000_000_000_000
        return total.isFinite ? max(0, Int(total.rounded())) : 0
    }

    private static func knownCorrect(
        _ decision: RecognitionResult,
        for groundTruth: RecognitionValidationGroundTruth
    ) -> Bool? {
        guard case let .known(memberID, _) = decision else { return nil }
        switch groundTruth {
        case let .known(expected): return memberID == expected
        case .unknown: return false
        }
    }

    private static func knownCorrect(
        _ decision: IdentityDecision,
        for groundTruth: RecognitionValidationGroundTruth
    ) -> Bool? {
        guard case let .known(memberID, _, _) = decision else { return nil }
        switch groundTruth {
        case let .known(expected): return memberID == expected
        case .unknown: return false
        }
    }
}
