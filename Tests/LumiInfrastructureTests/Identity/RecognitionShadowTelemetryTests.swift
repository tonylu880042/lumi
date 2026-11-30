import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("Recognition V2 shadow telemetry privacy")
struct RecognitionShadowTelemetryTests {
    @Test("Phase 3 line includes measured quality, continuity and gallery work counts")
    func phase3Measurements() async throws {
        let amy = try MemberID(rawValue: "private-amy")
        let observation = RecognitionObservation.ranked(
            best: try RecognitionMatchCandidate(memberID: amy, similarity: 0.95),
            second: nil
        )
        let bounds = try NormalizedFaceBounds(
            x: 0.30, y: 0.25, width: 0.40, height: 0.40
        )
        let quality = FaceQualityPolicy(configuration: .unvalidatedInitial).evaluate(
            try FaceQualityInput(
                bounds: bounds, frameWidth: 640, frameHeight: 480,
                detectionConfidence: 0.98
            )
        )
        let observations = [0, 200, 400].map {
            RecognitionObservationEvidence(
                observation: observation, bounds: bounds,
                faceQuality: quality, captureOffsetMilliseconds: $0
            )
        }
        let continuity = FaceContinuityPolicy(configuration: .unvalidatedInitial)
            .evaluate(observations)
        let evidence = try RecognitionEvidence(
            observations: observations.map(\.observation),
            observationEvidence: observations,
            continuityEvidence: continuity
        )
        let recorder = ShadowRecordCapture()
        await EvaluateRecognitionShadowUseCase(
            policy: LocalIdentityDecisionPolicy(configuration: .phase3Shadow),
            telemetry: recorder
        ).evaluate(
            evidence: evidence,
            production: .known(
                memberID: amy, confidence: try RecognitionConfidence(value: 0.95)
            ),
            timing: RecognitionShadowTiming(
                decisionLatencyMilliseconds: 230,
                productionDecisionMilliseconds: 1,
                faceDetectionToStableIdentityMilliseconds: 200,
                faceQualityMilliseconds: 1,
                continuityMilliseconds: 1,
                galleryLoadCount: 3,
                galleryDecodeCount: 3,
                gallerySampleCount: 6
            )
        )
        let line = RecognitionShadowLogFormatter.line(for: try #require(await recorder.last))
        #expect(line.contains("continuity_bucket="))
        #expect(line.contains("continuity_break=false"))
        #expect(line.contains("quality_ms=1"))
        #expect(line.contains("continuity_ms=1"))
        #expect(line.contains("gallery_load_count=3"))
        #expect(line.contains("gallery_decode_count=3"))
        #expect(line.contains("gallery_samples=6"))
        #expect(!line.contains(amy.rawValue))
    }

    @Test("structured OSLog line has comparison fields and no identities or raw scores")
    func privacySafeLine() async throws {
        let amy = try MemberID(rawValue: "sensitive-amy-member-id")
        let lisa = try MemberID(rawValue: "sensitive-lisa-member-id")
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            .ranked(
                best: try RecognitionMatchCandidate(memberID: amy, similarity: 0.713_457),
                second: try RecognitionMatchCandidate(memberID: lisa, similarity: 0.673_457)
            ), count: 3
        ))
        let recorder = ShadowRecordCapture()
        let useCase = EvaluateRecognitionShadowUseCase(
            policy: LocalIdentityDecisionPolicy(configuration: .legacyPilotShadowBaseline),
            telemetry: recorder,
            now: { Date(timeIntervalSince1970: 1_798_000_000) }
        )
        await useCase.evaluate(
            evidence: evidence,
            production: .known(
                memberID: amy,
                confidence: try RecognitionConfidence(value: 0.71)
            ),
            timing: RecognitionShadowTiming(
                decisionLatencyMilliseconds: 231,
                productionDecisionMilliseconds: 1,
                faceDetectionToStableIdentityMilliseconds: nil
            )
        )

        let record = try #require(await recorder.last)
        let line = RecognitionShadowLogFormatter.line(for: record)
        #expect(line.contains("production=known"))
        #expect(line.contains("shadow=ambiguous"))
        #expect(line.contains("disagreement=V1_KNOWN__V2_AMBIGUOUS"))
        #expect(line.contains("reason=insufficientMargin"))
        #expect(line.contains("observations=3"))
        #expect(line.contains("quality=na"))
        #expect(line.contains("track=unavailable"))
        #expect(line.contains("decision_ms=231"))
        #expect(!line.contains(amy.rawValue))
        #expect(!line.contains(lisa.rawValue))
        #expect(!line.contains("0.713457"))
        #expect(!line.contains("0.673457"))
    }
}

private actor ShadowRecordCapture: RecognitionShadowTelemetryPort {
    private(set) var last: RecognitionShadowTelemetryRecord?

    func record(_ record: RecognitionShadowTelemetryRecord) async {
        last = record
    }
}
