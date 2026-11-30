import Foundation

/// SDK-independent evidence from the same observations used by V1.
///
/// A missing quality or continuity value means the current pipeline did not
/// measure it. In particular, `nil` must never be reported as a good track.
public struct RecognitionEvidence: Equatable, Sendable {
    public let observations: [RecognitionObservation]
    public let observationEvidence: [RecognitionObservationEvidence]?
    public let continuityEvidence: FaceContinuityEvidence?
    public let faceQuality: Double?
    public let detectionConfidence: Double?
    public let trackContinuity: Bool?

    public init(
        observations: [RecognitionObservation],
        faceQuality: Double? = nil,
        detectionConfidence: Double? = nil,
        trackContinuity: Bool? = nil,
        observationEvidence: [RecognitionObservationEvidence]? = nil,
        continuityEvidence: FaceContinuityEvidence? = nil
    ) throws(RecognitionEvidenceError) {
        let measuredQuality = observationEvidence?
            .compactMap(\.faceQuality?.overallScore).min()
        let measuredDetection = observationEvidence?
            .compactMap(\.faceQuality?.detectionConfidence).min()
        let resolvedQuality = faceQuality ?? measuredQuality
        let resolvedDetection = detectionConfidence ?? measuredDetection
        guard Self.validUnitValue(faceQuality),
              Self.validUnitValue(detectionConfidence),
              Self.validUnitValue(resolvedQuality),
              Self.validUnitValue(resolvedDetection),
              observationEvidence.map({ evidence in
                  evidence.count == observations.count
                      && zip(evidence, observations).allSatisfy {
                          $0.0.observation == $0.1
                      }
              }) ?? true,
              observations.allSatisfy(Self.validObservation)
        else {
            throw .invalid
        }
        self.observations = observations
        self.observationEvidence = observationEvidence
        self.continuityEvidence = continuityEvidence
        self.faceQuality = resolvedQuality
        self.detectionConfidence = resolvedDetection
        self.trackContinuity = trackContinuity
            ?? continuityEvidence.flatMap { $0.overallScore == nil
                ? nil : !$0.continuityBreakDetected }
    }

    public var observationCount: Int { observations.count }

    /// The strongest frame's candidates are diagnostic summaries, not an
    /// event-level identity decision. The policy always reviews every frame.
    public var representativeTop1Score: Double? {
        representativeRanking?.best.similarity
    }

    public var representativeTop2Score: Double? {
        representativeRanking?.second?.similarity
    }

    public var representativeMargin: Double? {
        guard let representativeRanking,
              let second = representativeRanking.second else { return nil }
        return representativeRanking.best.similarity - second.similarity
    }

    public var representativeMemberID: MemberID? {
        representativeRanking?.best.memberID
    }

    /// Fraction of all requested observations whose top candidate was member.
    /// This is observable vote agreement, not proof of a continuous face track.
    public func temporalConsistency(for memberID: MemberID) -> Double? {
        guard !observations.isEmpty else { return nil }
        let votes = observations.reduce(into: 0) { count, observation in
            if case let .ranked(best, _) = observation,
               best.memberID == memberID {
                count += 1
            }
        }
        return Double(votes) / Double(observations.count)
    }

    private var representativeRanking: (
        best: RecognitionMatchCandidate,
        second: RecognitionMatchCandidate?
    )? {
        observations.compactMap { observation -> (
            best: RecognitionMatchCandidate,
            second: RecognitionMatchCandidate?
        )? in
            guard case let .ranked(best, second) = observation else { return nil }
            return (best, second)
        }.max { $0.best.similarity < $1.best.similarity }
    }

    private static func validUnitValue(_ value: Double?) -> Bool {
        guard let value else { return true }
        return value.isFinite && (0...1).contains(value)
    }

    private static func validObservation(_ observation: RecognitionObservation) -> Bool {
        guard case let .ranked(best, second) = observation,
              let second else { return true }
        return second.similarity <= best.similarity
    }
}

public enum RecognitionEvidenceError: Error, Equatable, Sendable {
    case invalid
}

/// Reasons are machine-readable and remain internal to shadow diagnostics.
public enum IdentityDecisionReason: String, Equatable, Sendable {
    case strongMatch
    case noCandidate
    case insufficientScore
    case insufficientMargin
    case insufficientObservations
    case temporalInconsistency
    case identityConflict
    case lowFaceQuality
    case marginalFaceQuality
    case qualityUnavailable
    case trackMismatch
    case weakContinuity
    case continuityUnavailable
}

/// V2's three-way decision never crosses the production identity port.
public enum IdentityDecision: Equatable, Sendable {
    case known(
        memberID: MemberID,
        confidence: RecognitionConfidence,
        reason: IdentityDecisionReason
    )
    case unknown(reason: IdentityDecisionReason)
    case ambiguous(reason: IdentityDecisionReason)
}

public struct RecognitionDecisionConfiguration: Equatable, Sendable {
    public let minimumKnownScore: Double
    public let minimumCandidateMargin: Double
    public let requiredObservationCount: Int
    public let requiredConfirmations: Int
    public let minimumTemporalConsistency: Double
    public let minimumFaceQuality: Double?
    public let minimumKnownFaceQuality: Double?
    public let minimumKnownContinuity: Double?

    public init(
        minimumKnownScore: Double,
        minimumCandidateMargin: Double,
        requiredObservationCount: Int,
        requiredConfirmations: Int,
        minimumTemporalConsistency: Double,
        minimumFaceQuality: Double?,
        minimumKnownFaceQuality: Double? = nil,
        minimumKnownContinuity: Double? = nil
    ) throws(RecognitionDecisionConfigurationError) {
        guard minimumKnownScore.isFinite,
              (0...1).contains(minimumKnownScore),
              minimumCandidateMargin.isFinite,
              (0...2).contains(minimumCandidateMargin),
              requiredObservationCount > 0,
              requiredConfirmations > 0,
              requiredConfirmations <= requiredObservationCount,
              minimumTemporalConsistency.isFinite,
              (0...1).contains(minimumTemporalConsistency),
              Self.validQuality(minimumFaceQuality),
              Self.validQuality(minimumKnownFaceQuality),
              Self.validQuality(minimumKnownContinuity),
              minimumFaceQuality == nil || minimumKnownFaceQuality == nil
                || minimumKnownFaceQuality! >= minimumFaceQuality!
        else {
            throw .invalid
        }
        self.minimumKnownScore = minimumKnownScore
        self.minimumCandidateMargin = minimumCandidateMargin
        self.requiredObservationCount = requiredObservationCount
        self.requiredConfirmations = requiredConfirmations
        self.minimumTemporalConsistency = minimumTemporalConsistency
        self.minimumFaceQuality = minimumFaceQuality
        self.minimumKnownFaceQuality = minimumKnownFaceQuality
        self.minimumKnownContinuity = minimumKnownContinuity
    }

    /// Comparison baseline only. These 44B pilot gates have not been validated
    /// on representative store data and are not V2 production thresholds.
    public static let legacyPilotShadowBaseline = RecognitionDecisionConfiguration(
        pilotBaseline: .pilot44B
    )

    /// UNVALIDATED INITIAL QUALITY AND CONTINUITY HEURISTICS for shadow-only
    /// comparison. Existing V1 score and margin gates are unchanged.
    public static let phase3Shadow = try! RecognitionDecisionConfiguration(
        minimumKnownScore: RecognitionConfidencePolicyConfiguration.pilot44B.acceptThreshold,
        minimumCandidateMargin: RecognitionConfidencePolicyConfiguration.pilot44B.minimumMargin,
        requiredObservationCount: RecognitionConfidencePolicyConfiguration.pilot44B.requiredConfirmations,
        requiredConfirmations: RecognitionConfidencePolicyConfiguration.pilot44B.requiredConfirmations,
        minimumTemporalConsistency: 2.0 / 3.0,
        minimumFaceQuality: 0.25,
        minimumKnownFaceQuality: 0.65,
        minimumKnownContinuity: 0.50
    )

    private init(pilotBaseline: RecognitionConfidencePolicyConfiguration) {
        minimumKnownScore = pilotBaseline.acceptThreshold
        minimumCandidateMargin = pilotBaseline.minimumMargin
        requiredObservationCount = pilotBaseline.observationCount
        requiredConfirmations = pilotBaseline.requiredConfirmations
        minimumTemporalConsistency = Double(pilotBaseline.requiredConfirmations)
            / Double(pilotBaseline.observationCount)
        minimumFaceQuality = nil
        minimumKnownFaceQuality = nil
        minimumKnownContinuity = nil
    }

    private static func validQuality(_ value: Double?) -> Bool {
        guard let value else { return true }
        return value.isFinite && (0...1).contains(value)
    }
}

public enum RecognitionDecisionConfigurationError: Error, Equatable, Sendable {
    case invalid
}

public protocol IdentityDecisionPolicy: Sendable {
    func decide(evidence: RecognitionEvidence) -> IdentityDecision
}

/// Pure local shadow policy. Missing quality/track data follows the legacy
/// pilot score/margin/temporal baseline, but this result cannot personalize.
public struct LocalIdentityDecisionPolicy: IdentityDecisionPolicy {
    public let configuration: RecognitionDecisionConfiguration

    public init(configuration: RecognitionDecisionConfiguration) {
        self.configuration = configuration
    }

    public func decide(evidence: RecognitionEvidence) -> IdentityDecision {
        let ranked = evidence.observations.compactMap { observation -> (
            best: RecognitionMatchCandidate,
            second: RecognitionMatchCandidate?
        )? in
            guard case let .ranked(best, second) = observation else { return nil }
            return (best, second)
        }
        guard !ranked.isEmpty else { return .unknown(reason: .noCandidate) }

        let strong = ranked.filter {
            $0.best.similarity >= configuration.minimumKnownScore
        }
        guard !strong.isEmpty else { return .unknown(reason: .insufficientScore) }

        if let minimum = configuration.minimumFaceQuality {
            guard let quality = evidence.faceQuality else {
                return .ambiguous(reason: .qualityUnavailable)
            }
            if quality < minimum {
                return .unknown(reason: .lowFaceQuality)
            }
        }
        if let minimum = configuration.minimumKnownFaceQuality {
            guard let quality = evidence.faceQuality else {
                return .ambiguous(reason: .qualityUnavailable)
            }
            if quality < minimum {
                return .ambiguous(reason: .marginalFaceQuality)
            }
        }

        guard evidence.observationCount >= configuration.requiredObservationCount else {
            return .ambiguous(reason: .insufficientObservations)
        }
        if evidence.trackContinuity == false {
            return .ambiguous(reason: .trackMismatch)
        }
        if let minimum = configuration.minimumKnownContinuity {
            guard let continuity = evidence.continuityEvidence?.overallScore else {
                return .ambiguous(reason: .continuityUnavailable)
            }
            if continuity < minimum {
                return .ambiguous(reason: .weakContinuity)
            }
        }

        let hasCloseCompetitor = strong.contains { observation in
            guard let second = observation.second,
                  second.memberID != observation.best.memberID else { return false }
            return observation.best.similarity - second.similarity
                < configuration.minimumCandidateMargin
        }
        if hasCloseCompetitor {
            return .ambiguous(reason: .insufficientMargin)
        }

        let strongMembers = Set(strong.map { $0.best.memberID })
        guard strongMembers.count == 1,
              let memberID = strongMembers.first else {
            return .ambiguous(reason: .identityConflict)
        }
        guard strong.count >= configuration.requiredConfirmations else {
            return .ambiguous(reason: .insufficientObservations)
        }
        guard let consistency = evidence.temporalConsistency(for: memberID),
              consistency >= configuration.minimumTemporalConsistency else {
            return .ambiguous(reason: .temporalInconsistency)
        }
        guard let lowestScore = strong.map(\.best.similarity).min(),
              let confidence = try? RecognitionConfidence(value: lowestScore) else {
            return .unknown(reason: .insufficientScore)
        }
        return .known(memberID: memberID, confidence: confidence, reason: .strongMatch)
    }
}
