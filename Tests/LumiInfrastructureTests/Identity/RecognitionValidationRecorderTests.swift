#if DEBUG

import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("Recognition V2 opt-in validation recorder")
struct RecognitionValidationRecorderTests {
    @Test("JSONL keeps exact calibration metrics and correctness, never member IDs")
    func recordsPrivateTrial() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-validation-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = try RecognitionValidationJSONLRecorder(directoryURL: directory)
        let amy = try MemberID(rawValue: "sensitive-amy-id")
        let lisa = try MemberID(rawValue: "sensitive-lisa-id")
        let trial = try RecognitionValidationTrial(
            trialID: "run-001", scenario: .frontNormal,
            groundTruth: .known(amy),
            identityTokens: [
                try RecognitionValidationIdentityToken(rawValue: "P01"): amy,
                try RecognitionValidationIdentityToken(rawValue: "P02"): lisa,
            ],
            session: try RecognitionValidationSession(
                sessionID: "session-001", deviceModel: "iPad", osVersion: "26.3",
                appVersion: "1.0", buildNumber: "42", modelIdentifier: "sface-test",
                expectedGallerySamples: 6, notesCode: nil, startedAt: Date()
            )
        )
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            .ranked(
                best: try RecognitionMatchCandidate(
                    memberID: lisa, similarity: 0.713_457
                ),
                second: try RecognitionMatchCandidate(
                    memberID: amy, similarity: 0.40
                )
            ), count: 3
        ))
        let evaluator = EvaluateRecognitionShadowUseCase(
            policy: LocalIdentityDecisionPolicy(configuration: .legacyPilotShadowBaseline),
            telemetry: recorder,
            validationTrial: trial
        )
        await evaluator.evaluate(
            evidence: evidence,
            production: .known(
                memberID: amy,
                confidence: try RecognitionConfidence(value: 0.85)
            ),
            timing: RecognitionShadowTiming(
                decisionLatencyMilliseconds: 200,
                productionDecisionMilliseconds: 1,
                faceDetectionToStableIdentityMilliseconds: 150
            )
        )
        await evaluator.evaluate(
            evidence: evidence,
            production: .known(
                memberID: amy,
                confidence: try RecognitionConfidence(value: 0.85)
            ),
            timing: RecognitionShadowTiming(
                decisionLatencyMilliseconds: 200,
                productionDecisionMilliseconds: 1,
                faceDetectionToStableIdentityMilliseconds: 150
            )
        )

        let text = try String(
            contentsOf: directory.appendingPathComponent("trials.jsonl"),
            encoding: .utf8
        )
        #expect(text.contains("run-001"))
        #expect(text.contains("0.713457"))
        #expect(text.contains("productionKnownCorrect"))
        #expect(text.contains("observationScores"))
        #expect(!text.contains(amy.rawValue))
        #expect(!text.contains(lisa.rawValue))
        #expect(!text.contains("embedding"))
        #expect(text.split(separator: "\n").count == 1)
        let row = try #require(JSONSerialization.jsonObject(
            with: Data(text.utf8)
        ) as? [String: Any])
        #expect(row["timestamp"] is String)
        #expect(row["schemaVersion"] as? Int == 2)
        #expect(row["groundTruthToken"] as? String == "P01")
        #expect(row["productionPredictedToken"] as? String == "P01")
        #expect(row["shadowPredictedToken"] as? String == "P02")
        let observations = try #require(row["observationScores"] as? [[String: Any]])
        #expect(observations[0]["top1Token"] as? String == "P02")
        #expect(observations[0]["top1MatchesGroundTruth"] as? Bool == false)
        #expect(row["session"] is [String: Any])
        #expect((row["session"] as? [String: Any])?["plannedEvents"] as? Int == 1)
        let session = try #require(row["session"] as? [String: Any])
        let configuration = try #require(session["configuration"] as? [String: Any])
        #expect(configuration["v1AcceptThreshold"] as? Double == 0.70)
        #expect(configuration["continuityRequiredObservationCount"] as? Int == 2)
    }
}

#endif
