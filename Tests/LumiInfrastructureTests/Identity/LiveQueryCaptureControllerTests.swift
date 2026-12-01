#if DEBUG

import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("Live query capture")
struct LiveQueryCaptureControllerTests {
    @Test("one confirmed absence rearms one query and the target stops recording")
    func oneQueryPerEncounterAndAutomaticStop() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-live-query-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let truth = try MemberID(rawValue: "sensitive-truth-member")
        let other = try MemberID(rawValue: "sensitive-other-member")
        let trial = try RecognitionValidationTrial(
            trialID: "run-001", scenario: .frontNormal,
            groundTruth: .known(truth),
            identityTokens: [
                try RecognitionValidationIdentityToken(rawValue: "P01"): truth,
                try RecognitionValidationIdentityToken(rawValue: "P02"): other,
            ],
            session: try RecognitionValidationSession(
                sessionID: "session-001", deviceModel: "iPhone", osVersion: "26.3",
                appVersion: "1.0", buildNumber: "1", modelIdentifier: "sface-test",
                expectedGallerySamples: 6, notesCode: nil, startedAt: Date(),
                plannedEvents: 2
            )
        )
        let controller = try LiveQueryCaptureController(
            directoryURL: directory, trial: trial, targetValidQueries: 2
        )
        let evaluator = EvaluateRecognitionShadowUseCase(
            policy: LocalIdentityDecisionPolicy(configuration: .legacyPilotShadowBaseline),
            telemetry: controller, validationTrial: trial
        )
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            .ranked(
                best: try RecognitionMatchCandidate(memberID: other, similarity: 0.71),
                second: try RecognitionMatchCandidate(memberID: truth, similarity: 0.67)
            ), count: 3
        ))
        func evaluate(_ id: UUID) async {
            await evaluator.evaluate(
                evidence: evidence, production: .unknown,
                timing: RecognitionShadowTiming(
                    decisionLatencyMilliseconds: 100,
                    productionDecisionMilliseconds: 1,
                    faceDetectionToStableIdentityMilliseconds: nil,
                    traceID: id, gallerySampleCount: 6
                )
            )
        }
        let first = UUID()
        let firstGeneration = await controller.encounterGeneration
        await evaluate(first)
        await controller.capture(
            eventID: first, encounterGeneration: firstGeneration,
            observationIndex: 0, trackedSimilarity: 0.67,
            sampleSimilarities: [
                FaceMatchSampleSimilarity(memberID: truth, sampleIndex: 1, similarity: 0.61),
                FaceMatchSampleSimilarity(memberID: truth, sampleIndex: 2, similarity: 0.67),
                FaceMatchSampleSimilarity(memberID: truth, sampleIndex: 3, similarity: 0.64),
                FaceMatchSampleSimilarity(memberID: other, sampleIndex: 1, similarity: 0.70),
                FaceMatchSampleSimilarity(memberID: other, sampleIndex: 2, similarity: 0.71),
                FaceMatchSampleSimilarity(memberID: other, sampleIndex: 3, similarity: 0.69),
            ],
            qualityInput: try FaceQualityInput(
                bounds: NormalizedFaceBounds(x: 0.2, y: 0.3, width: 0.4, height: 0.5),
                frameWidth: 1_000, frameHeight: 800,
                detectionConfidence: 0.9
            ),
            alignmentGeometry: SFaceAlignmentGeometry(
                sourceEnvelope: SFacePixelEnvelope(
                    minX: 180, minY: 140, maxX: 620, maxY: 580
                ),
                clippedEnvelope: SFacePixelEnvelope(
                    minX: 180, minY: 140, maxX: 620, maxY: 580
                )
            )
        )
        #expect(await controller.acceptedCount == 1)
        #expect(await controller.isComplete == false)

        let duplicate = UUID()
        await evaluate(duplicate)
        await controller.capture(
            eventID: duplicate, encounterGeneration: firstGeneration,
            observationIndex: 0, trackedSimilarity: 0.67
        )
        #expect(await controller.acceptedCount == 1)

        await controller.confirmDeparture()
        let secondGeneration = await controller.encounterGeneration
        let second = UUID()
        await evaluate(second)
        await controller.capture(
            eventID: second, encounterGeneration: secondGeneration,
            observationIndex: 0, trackedSimilarity: 0.65
        )
        #expect(await controller.acceptedCount == 2)
        #expect(await controller.isComplete)

        await controller.confirmDeparture()
        let thirdGeneration = await controller.encounterGeneration
        let third = UUID()
        await evaluate(third)
        await controller.capture(
            eventID: third, encounterGeneration: thirdGeneration,
            observationIndex: 0, trackedSimilarity: 0.64
        )
        let text = try String(
            contentsOf: directory.appendingPathComponent("live_queries.jsonl"),
            encoding: .utf8
        )
        #expect(text.split(separator: "\n").count == 2)
        #expect(text.contains("\"groundTruthToken\":\"P01\""))
        #expect(text.contains("\"genuineSimilarity\":0.67"))
        #expect(text.contains("\"shadowDecisionType\":\"ambiguous\""))
        let firstRow = try #require(text.split(separator: "\n").first)
        let payload = try #require(JSONSerialization.jsonObject(
            with: Data(firstRow.utf8)
        ) as? [String: Any])
        let scores = try #require(payload["gallerySampleSimilarities"] as? [[String: Any]])
        #expect(scores.count == 6)
        #expect(scores.contains { ($0["token"] as? String) == "P01"
            && ($0["sampleIndex"] as? Int) == 1 })
        #expect(scores.contains { ($0["token"] as? String) == "P02"
            && ($0["sampleIndex"] as? Int) == 3 })
        #expect(payload["gallerySampleMatrixComplete"] as? Bool == true)
        let geometry = try #require(payload["cropGeometry"] as? [String: Any])
        #expect(geometry["visionPixelX"] as? Double == 200)
        #expect(abs((geometry["visionPixelY"] as? Double ?? 0) - 160) < 0.000_001)
        #expect(geometry["alignedCropWidth"] as? Int == 112)
        let envelope = try #require(geometry["affineSourceEnvelope"] as? [String: Any])
        #expect(envelope["minX"] as? Double == 180)
        #expect((payload["preprocessingFingerprint"] as? String)?
            .contains("unmirrored|Vision-up") == true)
        #expect(!text.contains(truth.rawValue))
        #expect(!text.contains(other.rawValue))
        #expect(!text.contains("\"embedding\":"))
        #expect(!text.contains("\"image\":"))
    }
}

#endif
