/// One model-independent member candidate produced by Infrastructure.
public struct RecognitionMatchCandidate: Equatable, Sendable {
    public let memberID: MemberID
    public let similarity: Double

    public init(
        memberID: MemberID,
        similarity: Double
    ) throws(RecognitionMatchCandidateError) {
        guard similarity.isFinite else {
            throw .nonFinite
        }
        guard (-1.0...1.0).contains(similarity) else {
            throw .outOfRange
        }
        self.memberID = memberID
        self.similarity = similarity
    }
}

public enum RecognitionMatchCandidateError: Error, Equatable, Sendable {
    case nonFinite
    case outOfRange
}

/// One fresh-frame recognition observation with no Vision or Core ML types.
public enum RecognitionObservation: Equatable, Sendable {
    case noUsableFace
    case noCandidates
    case ranked(
        best: RecognitionMatchCandidate,
        second: RecognitionMatchCandidate?
    )
}

/// Internal policy diagnostics. Application must map these to public unknown.
public enum UnknownReason: Equatable, Sendable {
    case noUsableFace
    case noCandidates
    case scoreBelowThreshold
    case ambiguousCandidates
    case inconsistentObservations
    case insufficientObservations
    case invalidEvidence
}

/// The Domain decision before Application removes internal unknown reasons.
public enum RecognitionDecision: Equatable, Sendable {
    case known(memberID: MemberID, confidence: RecognitionConfidence)
    case unknown(reason: UnknownReason)
}

public struct RecognitionConfidencePolicyConfiguration: Equatable, Sendable {
    public let acceptThreshold: Double
    public let minimumMargin: Double
    public let observationCount: Int
    public let requiredConfirmations: Int

    public init(
        acceptThreshold: Double,
        minimumMargin: Double,
        observationCount: Int,
        requiredConfirmations: Int
    ) throws(RecognitionConfidencePolicyConfigurationError) {
        guard acceptThreshold.isFinite,
              (0.0...1.0).contains(acceptThreshold),
              minimumMargin.isFinite,
              (0.0...2.0).contains(minimumMargin),
              observationCount > 0,
              requiredConfirmations > 0,
              requiredConfirmations <= observationCount
        else {
            throw .invalid
        }

        self.acceptThreshold = acceptThreshold
        self.minimumMargin = minimumMargin
        self.observationCount = observationCount
        self.requiredConfirmations = requiredConfirmations
    }

    /// Owner-approved physical-device pilot values (updated 2026-12-02 for
    /// AdaFace IR-18 from 0.70 to 0.60 after real-device low-score diagnostics).
    ///
    /// These values are not a production validation claim. Release composition
    /// must not enable them until ADR-0004's dataset exit criteria are met.
    public static let pilot44B = RecognitionConfidencePolicyConfiguration(
        validatedAcceptThreshold: 0.60,
        minimumMargin: 0.20,
        observationCount: 3,
        requiredConfirmations: 2
    )

    /// High-capacity configuration designed for 256-d / 512-d embeddings supporting 1,000-member gallery scale.
    public static let largeScale1000 = RecognitionConfidencePolicyConfiguration(
        validatedAcceptThreshold: 0.65,
        minimumMargin: 0.10,
        observationCount: 3,
        requiredConfirmations: 2
    )

    private init(
        validatedAcceptThreshold: Double,
        minimumMargin: Double,
        observationCount: Int,
        requiredConfirmations: Int
    ) {
        acceptThreshold = validatedAcceptThreshold
        self.minimumMargin = minimumMargin
        self.observationCount = observationCount
        self.requiredConfirmations = requiredConfirmations
    }
}

public enum RecognitionConfidencePolicyConfigurationError:
    Error,
    Equatable,
    Sendable
{
    case invalid
}

/// Deterministic, SDK-independent confidence policy.
public struct RecognitionConfidencePolicy: Sendable {
    private let configuration: RecognitionConfidencePolicyConfiguration

    public init(configuration: RecognitionConfidencePolicyConfiguration) {
        self.configuration = configuration
    }

    public func decide(
        observations: [RecognitionObservation]
    ) -> RecognitionDecision {
        guard observations.count == configuration.observationCount else {
            return .unknown(reason: .insufficientObservations)
        }

        let summary = tally(observations)
        let confirmed = summary.acceptedScores
            .filter { $0.value.count >= configuration.requiredConfirmations }
            .sorted { $0.key.rawValue < $1.key.rawValue }

        if confirmed.count == 1,
           let member = confirmed.first,
           let lowestScore = member.value.min(),
           let confidence = try? RecognitionConfidence(value: lowestScore)
        {
            return .known(memberID: member.key, confidence: confidence)
        }

        return unknownDecision(from: summary)
    }

    /// Evaluates a partial prefix of observations and returns a final decision
    /// as soon as remaining observations can no longer alter the 2-of-3 outcome
    /// (e.g. a member already has enough confirmations and no competitor can catch
    /// up, or no member can still reach `requiredConfirmations`).
    public func earlyDecision(
        partialObservations: [RecognitionObservation]
    ) -> RecognitionDecision? {
        if partialObservations.count == configuration.observationCount {
            return decide(observations: partialObservations)
        }
        guard !partialObservations.isEmpty else {
            return nil
        }
        guard partialObservations.count < configuration.observationCount else {
            return .unknown(reason: .insufficientObservations)
        }

        let remaining = configuration.observationCount - partialObservations.count
        let summary = tally(partialObservations)

        let confirmed = summary.acceptedScores
            .filter { $0.value.count >= configuration.requiredConfirmations }
            .sorted { $0.key.rawValue < $1.key.rawValue }

        if confirmed.count == 1, let member = confirmed.first {
            let competitorCanConfirm = remaining >= configuration.requiredConfirmations
                || summary.acceptedScores.contains {
                    $0.key != member.key
                        && $0.value.count + remaining >= configuration.requiredConfirmations
                }
            if !competitorCanConfirm,
               let lowestScore = member.value.min(),
               let confidence = try? RecognitionConfidence(value: lowestScore)
            {
                return .known(memberID: member.key, confidence: confidence)
            }
        }

        let maxExistingVotes = summary.acceptedScores.values.map(\.count).max() ?? 0
        if maxExistingVotes + remaining < configuration.requiredConfirmations {
            return unknownDecision(from: summary)
        }

        return nil
    }

    private struct ObservationTally {
        var acceptedScores: [MemberID: [Double]] = [:]
        var sawRankedFace = false
        var sawNoCandidates = false
        var sawLowScore = false
        var sawAmbiguousCandidate = false
    }

    private func tally(_ observations: [RecognitionObservation]) -> ObservationTally {
        var summary = ObservationTally()
        for observation in observations {
            if case .noCandidates = observation {
                summary.sawNoCandidates = true
                continue
            }
            guard case let .ranked(best, second) = observation else {
                continue
            }
            summary.sawRankedFace = true

            guard best.similarity >= configuration.acceptThreshold else {
                summary.sawLowScore = true
                continue
            }
            // The ambiguity gate protects against a competing member, not
            // multiple gallery samples belonging to the same member. The
            // matcher normally aggregates by MemberID, but the Domain policy
            // remains safe when a lower layer supplies duplicate-member
            // evidence or no second candidate at all.
            if let second, second.memberID != best.memberID {
                let margin = best.similarity - second.similarity
                let scale = max(
                    1.0,
                    abs(best.similarity),
                    abs(second.similarity),
                    abs(configuration.minimumMargin)
                )
                let roundingTolerance = 4 * Double.ulpOfOne * scale
                guard margin + roundingTolerance >= configuration.minimumMargin else {
                    summary.sawAmbiguousCandidate = true
                    continue
                }
            }

            summary.acceptedScores[best.memberID, default: []].append(best.similarity)
        }
        return summary
    }

    private func unknownDecision(from summary: ObservationTally) -> RecognitionDecision {
        if !summary.acceptedScores.isEmpty {
            return .unknown(reason: .inconsistentObservations)
        }
        if summary.sawAmbiguousCandidate {
            return .unknown(reason: .ambiguousCandidates)
        }
        if summary.sawLowScore {
            return .unknown(reason: .scoreBelowThreshold)
        }
        if summary.sawRankedFace {
            return .unknown(reason: .invalidEvidence)
        }
        if summary.sawNoCandidates {
            return .unknown(reason: .noCandidates)
        }
        return .unknown(reason: .noUsableFace)
    }
}
