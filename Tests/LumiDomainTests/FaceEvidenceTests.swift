import LumiDomain
import Testing

@Suite("Recognition V2 face evidence")
struct FaceEvidenceTests {
    private let quality = FaceQualityPolicy(configuration: .unvalidatedInitial)
    private let continuity = FaceContinuityPolicy(configuration: .unvalidatedInitial)

    @Test("large centered face has strong quality without optional pose")
    func largeCentered() throws {
        let result = quality.evaluate(try input(0.25, 0.25, 0.50, 0.50, confidence: 0.98))
        #expect(result.overallScore >= 0.9)
        #expect(result.poseScore == nil)
        #expect(result.reasons.isEmpty)
    }

    @Test("small face has low recognition suitability")
    func smallFace() throws {
        let result = quality.evaluate(try input(0.48, 0.48, 0.04, 0.04, confidence: 0.98))
        #expect(result.overallScore < 0.25)
        #expect(result.reasons.contains(.faceTooSmall))
    }

    @Test("face near the image edge loses edge safety")
    func edgeFace() throws {
        let result = quality.evaluate(try input(0.005, 0.20, 0.40, 0.40, confidence: 0.98))
        #expect(result.edgeSafety < 0.25)
        #expect(result.reasons.contains(.nearImageEdge))
    }

    @Test("bounding box touching the boundary is treated as possibly clipped")
    func boundaryFace() throws {
        let result = quality.evaluate(try input(0, 0.20, 0.40, 0.40, confidence: 0.98))
        #expect(result.overallScore == 0)
        #expect(result.reasons.contains(.nearImageEdge))
    }

    @Test("low Vision confidence is not hidden by good geometry")
    func lowConfidence() throws {
        let result = quality.evaluate(try input(0.25, 0.25, 0.50, 0.50, confidence: 0.30))
        #expect(result.overallScore == 0)
        #expect(result.reasons.contains(.lowDetectionConfidence))
    }

    @Test("optional pose can be missing and invalid geometry is rejected")
    func optionalAndValidation() throws {
        let result = quality.evaluate(try input(0.25, 0.25, 0.50, 0.50, confidence: 0.98))
        #expect(result.poseScore == nil)
        #expect(throws: FaceEvidenceError.self) {
            _ = try NormalizedFaceBounds(x: 0.9, y: 0.2, width: 0.5, height: 0.3)
        }
    }

    @Test("three stable boxes yield strong spatial and time continuity")
    func stableSequence() throws {
        let result = continuity.evaluate([
            try observation(0.35, 0.30, 0),
            try observation(0.36, 0.30, 200),
            try observation(0.37, 0.30, 400),
        ])
        #expect((result.overallScore ?? 0) >= 0.8)
        #expect(!result.continuityBreakDetected)
    }

    @Test("a face replacing a left-side face on the right breaks continuity")
    func spatialHandoff() throws {
        let result = continuity.evaluate([
            try observation(0.10, 0.30, 0),
            try observation(0.11, 0.30, 200),
            try observation(0.72, 0.30, 400),
        ])
        #expect(result.continuityBreakDetected)
    }

    @Test("moderate movement preserves continuity")
    func moderateMovement() throws {
        let result = continuity.evaluate([
            try observation(0.35, 0.30, 0),
            try observation(0.41, 0.30, 200),
            try observation(0.47, 0.30, 400),
        ])
        #expect(!result.continuityBreakDetected)
        #expect((result.overallScore ?? 0) >= 0.5)
    }

    @Test("large time gap breaks continuity")
    func timeGap() throws {
        let result = continuity.evaluate([
            try observation(0.35, 0.30, 0),
            try observation(0.35, 0.30, 200),
            try observation(0.35, 0.30, 4_000),
        ])
        #expect(result.continuityBreakDetected)
    }

    @Test("one observation cannot establish continuity")
    func oneObservation() throws {
        let result = continuity.evaluate([try observation(0.35, 0.30, 0)])
        #expect(result.overallScore == nil)
        #expect(!result.continuityBreakDetected)
    }

    @Test("degenerate but finite tiny boxes never produce a non-finite score")
    func tinyFiniteBoxes() throws {
        let tiny = try NormalizedFaceBounds(
            x: 0.5, y: 0.5, width: 1e-200, height: 1e-200
        )
        let observations = [0, 100, 200].map {
            RecognitionObservationEvidence(
                observation: .noCandidates,
                bounds: tiny,
                captureOffsetMilliseconds: $0
            )
        }
        let result = continuity.evaluate(observations)
        #expect(result.overallScore?.isFinite == true)
    }

    private func input(
        _ x: Double, _ y: Double, _ width: Double, _ height: Double,
        confidence: Double
    ) throws -> FaceQualityInput {
        try FaceQualityInput(
            bounds: NormalizedFaceBounds(x: x, y: y, width: width, height: height),
            frameWidth: 640,
            frameHeight: 480,
            detectionConfidence: confidence
        )
    }

    private func observation(
        _ x: Double, _ y: Double, _ offset: Int
    ) throws -> RecognitionObservationEvidence {
        RecognitionObservationEvidence(
            observation: .noCandidates,
            bounds: try NormalizedFaceBounds(x: x, y: y, width: 0.20, height: 0.30),
            faceQuality: nil,
            captureOffsetMilliseconds: offset
        )
    }
}
