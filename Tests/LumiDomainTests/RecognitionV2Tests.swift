import LumiDomain
import Testing

@Suite("Recognition V2 local shadow policy")
struct RecognitionV2Tests {
    private let policy = LocalIdentityDecisionPolicy(
        configuration: .legacyPilotShadowBaseline
    )

    @Test("clear, repeated match is known")
    func clearKnown() throws {
        let amy = try MemberID(rawValue: "amy")
        let lisa = try MemberID(rawValue: "lisa")
        let evidence = try RecognitionEvidence(observations: [
            ranked(amy, 0.95, lisa, 0.40),
            ranked(amy, 0.93, lisa, 0.42),
            ranked(amy, 0.94, lisa, 0.41),
        ])

        #expect(policy.decide(evidence: evidence) == .known(
            memberID: amy,
            confidence: try RecognitionConfidence(value: 0.93),
            reason: .strongMatch
        ))
        #expect(evidence.observationCount == 3)
        #expect(evidence.faceQuality == nil)
        #expect(evidence.trackContinuity == nil)
    }

    @Test("close top candidates are ambiguous rather than known")
    func closeCandidates() throws {
        let amy = try MemberID(rawValue: "amy")
        let lisa = try MemberID(rawValue: "lisa")
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            ranked(amy, 0.71, lisa, 0.67), count: 3
        ))

        #expect(policy.decide(evidence: evidence) == .ambiguous(reason: .insufficientMargin))
        #expect(evidence.representativeTop1Score == 0.71)
        #expect(evidence.representativeTop2Score == 0.67)
    }

    @Test("low score is unknown")
    func lowScore() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            ranked(amy, 0.45), count: 3
        ))
        #expect(policy.decide(evidence: evidence) == .unknown(reason: .insufficientScore))
    }

    @Test("empty gallery is unknown")
    func noCandidates() throws {
        let evidence = try RecognitionEvidence(observations: [
            .noCandidates, .noCandidates, .noCandidates,
        ])
        #expect(policy.decide(evidence: evidence) == .unknown(reason: .noCandidate))
    }

    @Test("one strong frame lacks temporal support and is ambiguous")
    func insufficientObservations() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try RecognitionEvidence(observations: [ranked(amy, 0.95)])
        #expect(policy.decide(evidence: evidence) == .ambiguous(
            reason: .insufficientObservations
        ))
    }

    @Test("two Amy frames and one strong Lisa frame are an identity conflict")
    func conflictingIdentities() throws {
        let amy = try MemberID(rawValue: "amy")
        let lisa = try MemberID(rawValue: "lisa")
        let evidence = try RecognitionEvidence(observations: [
            ranked(amy, 0.95, lisa, 0.40),
            ranked(amy, 0.93, lisa, 0.42),
            ranked(lisa, 0.91, amy, 0.41),
        ])
        #expect(policy.decide(evidence: evidence) == .ambiguous(reason: .identityConflict))
        #expect(evidence.temporalConsistency(for: amy) == 2.0 / 3.0)
    }

    @Test("available low quality rejects an otherwise strong identity")
    func lowFaceQuality() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try RecognitionEvidence(
            observations: Array(repeating: ranked(amy, 0.95), count: 3),
            faceQuality: 0.20
        )
        let qualityPolicy = LocalIdentityDecisionPolicy(configuration: try .init(
            minimumKnownScore: 0.70,
            minimumCandidateMargin: 0.20,
            requiredObservationCount: 3,
            requiredConfirmations: 2,
            minimumTemporalConsistency: 2.0 / 3.0,
            minimumFaceQuality: 0.50
        ))
        #expect(qualityPolicy.decide(evidence: evidence) == .unknown(reason: .lowFaceQuality))
    }

    @Test("unavailable quality follows explicit legacy pilot shadow fallback")
    func unavailableQuality() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            ranked(amy, 0.95), count: 3
        ))
        #expect(policy.decide(evidence: evidence) == .known(
            memberID: amy,
            confidence: try RecognitionConfidence(value: 0.95),
            reason: .strongMatch
        ))
    }

    @Test("a configured quality gate treats missing quality as ambiguous")
    func requiredQualityUnavailable() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            ranked(amy, 0.95), count: 3
        ))
        let qualityPolicy = LocalIdentityDecisionPolicy(configuration: try .init(
            minimumKnownScore: 0.70,
            minimumCandidateMargin: 0.20,
            requiredObservationCount: 3,
            requiredConfirmations: 2,
            minimumTemporalConsistency: 2.0 / 3.0,
            minimumFaceQuality: 0.50
        ))
        #expect(qualityPolicy.decide(evidence: evidence) == .ambiguous(
            reason: .qualityUnavailable
        ))
    }

    @Test("stricter temporal consistency can hold a 2-of-3 match ambiguous")
    func temporalConsistencyGate() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try RecognitionEvidence(observations: [
            ranked(amy, 0.95), ranked(amy, 0.94), .noUsableFace,
        ])
        let strictPolicy = LocalIdentityDecisionPolicy(configuration: try .init(
            minimumKnownScore: 0.70,
            minimumCandidateMargin: 0.20,
            requiredObservationCount: 3,
            requiredConfirmations: 2,
            minimumTemporalConsistency: 1.0,
            minimumFaceQuality: nil
        ))
        #expect(strictPolicy.decide(evidence: evidence) == .ambiguous(
            reason: .temporalInconsistency
        ))
    }

    @Test("observed track mismatch prevents a known decision")
    func trackMismatch() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try RecognitionEvidence(
            observations: Array(repeating: ranked(amy, 0.95), count: 3),
            trackContinuity: false
        )
        #expect(policy.decide(evidence: evidence) == .ambiguous(reason: .trackMismatch))
    }

    @Test("configuration and optional quality reject invalid values")
    func validation() throws {
        let amy = try MemberID(rawValue: "amy")
        #expect(throws: RecognitionEvidenceError.self) {
            _ = try RecognitionEvidence(observations: [ranked(amy, 0.90)], faceQuality: .nan)
        }
        #expect(throws: RecognitionDecisionConfigurationError.self) {
            _ = try RecognitionDecisionConfiguration(
                minimumKnownScore: 0.70,
                minimumCandidateMargin: -0.01,
                requiredObservationCount: 3,
                requiredConfirmations: 2,
                minimumTemporalConsistency: 2.0 / 3.0,
                minimumFaceQuality: nil
            )
        }
    }

    private func ranked(
        _ best: MemberID,
        _ score: Double,
        _ second: MemberID? = nil,
        _ secondScore: Double = 0
    ) throws -> RecognitionObservation {
        .ranked(
            best: try RecognitionMatchCandidate(memberID: best, similarity: score),
            second: try second.map {
                try RecognitionMatchCandidate(memberID: $0, similarity: secondScore)
            }
        )
    }
}
