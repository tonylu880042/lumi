import Foundation
import LumiApplication
import LumiDomain
import Testing

@Suite("Recognition V2 shadow comparison")
struct RecognitionShadowEvaluationTests {
    @Test("identity tokens reject member-derived or free-text labels")
    func rejectsUnsafeTokens() {
        for value in ["amy", "member-123", "P00", "P01-private", "U01"] {
            #expect(throws: RecognitionValidationTrialError.invalidIdentityToken) {
                try RecognitionValidationIdentityToken(rawValue: value)
            }
        }
    }

    @Test("validation notes accept only non-personal predefined codes")
    func rejectsFreeTextNotes() {
        #expect(throws: RecognitionValidationTrialError.invalidSession) {
            try RecognitionValidationSession(
                sessionID: "session-001", deviceModel: "iPad", osVersion: "26.3",
                appVersion: "1.0", buildNumber: "42", modelIdentifier: "sface-test",
                expectedGallerySamples: 3, notesCode: "Amy", startedAt: Date()
            )
        }
        #expect(throws: RecognitionValidationTrialError.invalidSession) {
            try RecognitionValidationSession(
                sessionID: "session-Amy", deviceModel: "iPad", osVersion: "26.3",
                appVersion: "1.0", buildNumber: "42", modelIdentifier: "sface-test",
                expectedGallerySamples: 3, notesCode: nil, startedAt: Date()
            )
        }
        #expect(throws: RecognitionValidationTrialError.invalidTrialID) {
            let member = try MemberID(rawValue: "private-member-one")
            try RecognitionValidationTrial(
                trialID: "run-Amy", scenario: .frontNormal,
                groundTruth: .known(member),
                identityTokens: [try RecognitionValidationIdentityToken(rawValue: "P01"): member],
                session: try RecognitionValidationSession(
                    sessionID: "session-001", deviceModel: "iPad", osVersion: "26.3",
                    appVersion: "1.0", buildNumber: "42", modelIdentifier: "sface-test",
                    expectedGallerySamples: 3, notesCode: nil, startedAt: Date()
                )
            )
        }
    }

    @Test("unknown volunteers can carry distinct experiment-only U tokens")
    func unknownParticipantToken() throws {
        let member = try MemberID(rawValue: "private-member-one")
        let trial = try RecognitionValidationTrial(
            trialID: "run-002", scenario: .unknownPerson,
            groundTruth: .unknown,
            identityTokens: [try RecognitionValidationIdentityToken(rawValue: "P01"): member],
            session: try RecognitionValidationSession(
                sessionID: "session-001", deviceModel: "iPad", osVersion: "26.3",
                appVersion: "1.0", buildNumber: "42", modelIdentifier: "sface-test",
                expectedGallerySamples: 3, notesCode: nil, startedAt: Date()
            ),
            groundTruthToken: "U01"
        )
        #expect(trial.groundTruthToken == "U01")
        #expect(!String(reflecting: trial.groundTruthToken).contains(member.rawValue))
    }

    @Test("validation exports experiment-local tokens for truth, predictions and observations")
    func validationTokens() async throws {
        let personOne = try MemberID(rawValue: "private-member-one")
        let personTwo = try MemberID(rawValue: "private-member-two")
        let session = try RecognitionValidationSession(
            sessionID: "session-001", deviceModel: "iPad", osVersion: "26.3",
            appVersion: "1.0", buildNumber: "42",
            modelIdentifier: "sface-test", expectedGallerySamples: 6,
            notesCode: nil, startedAt: Date(timeIntervalSince1970: 100)
        )
        let trial = try RecognitionValidationTrial(
            trialID: "run-001", scenario: .frontNormal,
            groundTruth: .known(personOne),
            identityTokens: [
                try RecognitionValidationIdentityToken(rawValue: "P01"): personOne,
                try RecognitionValidationIdentityToken(rawValue: "P02"): personTwo,
            ],
            session: session
        )
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            .ranked(
                best: try RecognitionMatchCandidate(memberID: personTwo, similarity: 0.91),
                second: try RecognitionMatchCandidate(memberID: personOne, similarity: 0.50)
            ), count: 3))
        let telemetry = RecordingShadowTelemetry()
        await EvaluateRecognitionShadowUseCase(
            policy: LocalIdentityDecisionPolicy(configuration: .legacyPilotShadowBaseline),
            telemetry: telemetry, validationTrial: trial
        ).evaluate(
            evidence: evidence,
            production: .known(memberID: personOne,
                confidence: try RecognitionConfidence(value: 0.82)),
            timing: RecognitionShadowTiming(
                decisionLatencyMilliseconds: 220,
                productionDecisionMilliseconds: 1,
                faceDetectionToStableIdentityMilliseconds: 180,
                gallerySampleCount: 6
            )
        )
        let validation = try #require(await telemetry.records.first?.validation)
        #expect(validation.session.sessionID == "session-001")
        #expect(validation.groundTruthToken == "P01")
        #expect(validation.productionPredictedToken == "P01")
        #expect(validation.shadowPredictedToken == "P02")
        #expect(validation.observations.map(\.top1Token) == ["P02", "P02", "P02"])
        #expect(validation.observations.allSatisfy { $0.top1MatchesGroundTruth == false })
        #expect(!String(reflecting: validation).contains(personOne.rawValue))
        #expect(!String(reflecting: validation).contains(personTwo.rawValue))
    }

    @Test("opt-in validation compares decisions to known ground truth without retaining its ID")
    func validationGroundTruth() async throws {
        let amy = try MemberID(rawValue: "sensitive-amy")
        let lisa = try MemberID(rawValue: "sensitive-lisa")
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            .ranked(
                best: try RecognitionMatchCandidate(memberID: lisa, similarity: 0.95),
                second: nil
            ), count: 3
        ))
        let telemetry = RecordingShadowTelemetry()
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
        await EvaluateRecognitionShadowUseCase(
            policy: LocalIdentityDecisionPolicy(configuration: .legacyPilotShadowBaseline),
            telemetry: telemetry,
            validationTrial: trial
        ).evaluate(
            evidence: evidence,
            production: .known(
                memberID: amy, confidence: try RecognitionConfidence(value: 0.90)
            ),
            timing: RecognitionShadowTiming(
                decisionLatencyMilliseconds: 1,
                productionDecisionMilliseconds: 0,
                faceDetectionToStableIdentityMilliseconds: nil
            )
        )
        let record = try #require(await telemetry.records.first)
        #expect(record.validation?.trialID == "run-001")
        #expect(record.validation?.groundTruthType == .known)
        #expect(record.validation?.productionKnownCorrect == true)
        #expect(record.validation?.shadowKnownCorrect == false)
        #expect(!String(reflecting: record).contains(amy.rawValue))
        #expect(!String(reflecting: record).contains(lisa.rawValue))
    }

    @Test("different known identities receive the critical disagreement code")
    func differentKnownIdentities() throws {
        let amy = try MemberID(rawValue: "amy-private-id")
        let lisa = try MemberID(rawValue: "lisa-private-id")
        let production = RecognitionResult.known(
            memberID: amy,
            confidence: try RecognitionConfidence(value: 0.85)
        )
        let shadow = IdentityDecision.known(
            memberID: lisa,
            confidence: try RecognitionConfidence(value: 0.88),
            reason: .strongMatch
        )
        #expect(RecognitionDisagreement.classify(
            production: production,
            shadow: shadow
        ) == .v1KnownV2KnownDifferent)
        #expect(RecognitionDisagreement.v1KnownV2KnownDifferent.rawValue
            == "V1_KNOWN__V2_KNOWN_DIFFERENT")
    }

    @Test("all known, unknown and ambiguous combinations classify explicitly")
    func classificationMatrix() throws {
        let amy = try MemberID(rawValue: "amy")
        let knownV1 = RecognitionResult.known(
            memberID: amy,
            confidence: try RecognitionConfidence(value: 0.90)
        )
        let knownV2 = IdentityDecision.known(
            memberID: amy,
            confidence: try RecognitionConfidence(value: 0.90),
            reason: .strongMatch
        )
        let examples: [(RecognitionResult, IdentityDecision, RecognitionDisagreement)] = [
            (knownV1, knownV2, .v1KnownV2KnownSame),
            (knownV1, .unknown(reason: .insufficientScore), .v1KnownV2Unknown),
            (knownV1, .ambiguous(reason: .insufficientMargin), .v1KnownV2Ambiguous),
            (.unknown, knownV2, .v1UnknownV2Known),
            (.unknown, .unknown(reason: .noCandidate), .v1UnknownV2Unknown),
            (.unknown, .ambiguous(reason: .identityConflict), .v1UnknownV2Ambiguous),
        ]
        for (production, shadow, expected) in examples {
            #expect(RecognitionDisagreement.classify(
                production: production,
                shadow: shadow
            ) == expected)
        }
    }

    @Test("use case records structured score and timing evidence without member IDs")
    func recordsSanitizedComparison() async throws {
        let amy = try MemberID(rawValue: "amy-private-id")
        let lisa = try MemberID(rawValue: "lisa-private-id")
        let evidence = try RecognitionEvidence(observations: Array(repeating:
            .ranked(
                best: try RecognitionMatchCandidate(memberID: amy, similarity: 0.71),
                second: try RecognitionMatchCandidate(memberID: lisa, similarity: 0.67)
            ), count: 3
        ))
        let telemetry = RecordingShadowTelemetry()
        let timestamp = Date(timeIntervalSince1970: 1_798_000_000)
        let useCase = EvaluateRecognitionShadowUseCase(
            policy: LocalIdentityDecisionPolicy(configuration: .legacyPilotShadowBaseline),
            telemetry: telemetry,
            now: { timestamp }
        )
        await useCase.evaluate(
            evidence: evidence,
            production: .unknown,
            timing: RecognitionShadowTiming(
                decisionLatencyMilliseconds: 350,
                productionDecisionMilliseconds: 1,
                faceDetectionToStableIdentityMilliseconds: nil
            )
        )

        let record = try #require(await telemetry.records.first)
        #expect(record.timestamp == timestamp)
        #expect(record.productionDecisionType == .unknown)
        #expect(record.shadowDecisionType == .ambiguous)
        #expect(record.disagreement == .v1UnknownV2Ambiguous)
        #expect(record.reason == .insufficientMargin)
        #expect(record.top1Score == 0.71)
        #expect(record.top2Score == 0.67)
        #expect(abs((record.candidateMargin ?? 0) - 0.04) < 0.000_001)
        #expect(record.observationCount == 3)
        #expect(record.observationScores.count == 3)
        #expect(record.observationScores[0].top1Score == 0.71)
        #expect(record.observationScores[0].top2Score == 0.67)
        #expect(record.temporalConsistency == 1)
        #expect(record.faceQuality == nil)
        #expect(record.trackContinuity == nil)
        #expect(record.decisionLatencyMilliseconds == 350)
        #expect(record.shadowDecisionMilliseconds >= 0)
        #expect(!String(reflecting: record).contains(amy.rawValue))
        #expect(!String(reflecting: record).contains(lisa.rawValue))
    }
}

private actor RecordingShadowTelemetry: RecognitionShadowTelemetryPort {
    private(set) var records: [RecognitionShadowTelemetryRecord] = []

    func record(_ record: RecognitionShadowTelemetryRecord) async {
        records.append(record)
    }
}
