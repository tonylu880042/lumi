import LumiDomain
import Testing

@Suite("Recognition V2 Phase 3 shadow gates")
struct RecognitionV2Phase3Tests {
    private let policy = LocalIdentityDecisionPolicy(configuration: .phase3Shadow)

    @Test("clear repeated candidate with good quality and spatial continuity is known")
    func clearKnown() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try makeEvidence(member: amy, score: 0.95, faceWidth: 0.40)
        #expect(evidence.faceQuality != nil)
        #expect(evidence.continuityEvidence?.overallScore != nil)
        #expect(policy.decide(evidence: evidence) == .known(
            memberID: amy,
            confidence: try RecognitionConfidence(value: 0.95),
            reason: .strongMatch
        ))
    }

    @Test("very poor quality yields unknown despite strong candidate")
    func poorQuality() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try makeEvidence(member: amy, score: 0.95, faceWidth: 0.04)
        #expect(policy.decide(evidence: evidence) == .unknown(reason: .lowFaceQuality))
    }

    @Test("marginal quality yields ambiguous rather than known")
    func marginalQuality() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try makeEvidence(member: amy, score: 0.95, faceWidth: 0.14)
        #expect(policy.decide(evidence: evidence) == .ambiguous(reason: .marginalFaceQuality))
    }

    @Test("right-side handoff stays ambiguous with three high identity scores")
    func handoff() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try makeEvidence(
            member: amy, score: 0.95, faceWidth: 0.20,
            positions: [0.10, 0.11, 0.72]
        )
        #expect(evidence.continuityEvidence?.continuityBreakDetected == true)
        #expect(policy.decide(evidence: evidence) == .ambiguous(reason: .trackMismatch))
    }

    @Test("excellent image cannot rescue close candidates")
    func closeCandidates() throws {
        let amy = try MemberID(rawValue: "amy")
        let lisa = try MemberID(rawValue: "lisa")
        let evidence = try makeEvidence(
            member: amy, score: 0.95, second: lisa, secondScore: 0.94,
            faceWidth: 0.40
        )
        #expect(policy.decide(evidence: evidence) == .ambiguous(reason: .insufficientMargin))
    }

    @Test("excellent image cannot rescue weak candidate similarity")
    func weakCandidate() throws {
        let amy = try MemberID(rawValue: "amy")
        let evidence = try makeEvidence(member: amy, score: 0.45, faceWidth: 0.40)
        #expect(policy.decide(evidence: evidence) == .unknown(reason: .insufficientScore))
    }

    private func makeEvidence(
        member: MemberID,
        score: Double,
        second: MemberID? = nil,
        secondScore: Double = 0,
        faceWidth: Double,
        positions: [Double] = [0.30, 0.31, 0.32]
    ) throws -> RecognitionEvidence {
        let observations = try positions.enumerated().map { index, position in
            let bounds = try NormalizedFaceBounds(
                x: position, y: 0.25, width: faceWidth, height: 0.40
            )
            let quality = FaceQualityPolicy(configuration: .unvalidatedInitial)
                .evaluate(try FaceQualityInput(
                    bounds: bounds, frameWidth: 640, frameHeight: 480,
                    detectionConfidence: 0.98
                ))
            return RecognitionObservationEvidence(
                observation: .ranked(
                    best: try RecognitionMatchCandidate(memberID: member, similarity: score),
                    second: try second.map {
                        try RecognitionMatchCandidate(memberID: $0, similarity: secondScore)
                    }
                ),
                bounds: bounds,
                faceQuality: quality,
                captureOffsetMilliseconds: index * 200
            )
        }
        let continuity = FaceContinuityPolicy(configuration: .unvalidatedInitial)
            .evaluate(observations)
        return try RecognitionEvidence(
            observations: observations.map(\.observation),
            observationEvidence: observations,
            continuityEvidence: continuity
        )
    }
}
