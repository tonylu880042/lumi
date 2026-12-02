#if DEBUG

import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("44B pilot identity recognition adapter")
struct PilotIdentityRecognitionAdapterTests {
    @Test("recognition reports a camera stall without treating it as an unknown visitor")
    func reportsRecognitionCameraStall() async {
        let source = RecordingPilotRecognitionSource(results: [.failure(IdentityCalibrationError.stalled)])
        let adapter = PilotIdentityRecognitionAdapter(source: source)
        await #expect(throws: IdentityRecognitionError.cameraStalled) {
            _ = try await adapter.recognizeCurrentVisitor()
        }
        #expect(await source.stopCount == 1)
    }
    @Test("shadow receives quality and three-frame continuity while V1 result stays authoritative")
    func shadowReceivesSpatialEvidence() async throws {
        let amy = try MemberID(rawValue: "amy")
        let lisa = try MemberID(rawValue: "lisa")
        let input = try FaceQualityInput(
            bounds: NormalizedFaceBounds(x: 0.30, y: 0.25, width: 0.40, height: 0.40),
            frameWidth: 640, frameHeight: 480, detectionConfidence: 0.98
        )
        let source = RecordingPilotRecognitionSource(
            results: Array(repeating: .success(try evidence(
                best: amy, score: 0.95, second: lisa, secondScore: 0.40
            )), count: 3),
            faceInputs: [input, input, input]
        )
        let shadow = SuspendedShadowEvaluator()
        let adapter = PilotIdentityRecognitionAdapter(
            source: source, diagnosticSink: { _ in }, shadowEvaluator: shadow
        )

        #expect(try await adapter.recognizeCurrentVisitor() == .known(
            memberID: amy, confidence: try RecognitionConfidence(value: 0.95)
        ))
        await shadow.waitForEvaluation()
        let received = await shadow.evidence
        #expect(received?.observationEvidence?.count == 2)
        #expect((received?.faceQuality ?? 0) >= 0.65)
        #expect((received?.continuityEvidence?.overallScore ?? 0) >= 0.50)
        #expect(received.map { LocalIdentityDecisionPolicy(configuration: .phase3Shadow)
            .decide(evidence: $0) } == .known(
                memberID: amy,
                confidence: try RecognitionConfidence(value: 0.95),
                reason: .strongMatch
            ))
        await shadow.resume()
    }

    @Test("decision diagnostics distinguish each unknown reason without identity payloads")
    func classifiesPrivateDecisionDiagnostics() throws {
        let member = try MemberID(rawValue: "private-member-label")
        let decisions: [(RecognitionDecision, IdentityDiagnosticEvent)] = [
            (.known(memberID: member, confidence: try RecognitionConfidence(value: 0.81)), .identityDecisionKnown),
            (.unknown(reason: .noUsableFace), .identityDecisionNoUsableFace),
            (.unknown(reason: .noCandidates), .identityDecisionNoCandidates),
            (.unknown(reason: .scoreBelowThreshold), .identityDecisionLowScore),
            (.unknown(reason: .ambiguousCandidates), .identityDecisionAmbiguous),
            (.unknown(reason: .inconsistentObservations), .identityDecisionInconsistent),
            (.unknown(reason: .insufficientObservations), .identityDecisionInsufficient),
            (.unknown(reason: .invalidEvidence), .identityDecisionInvalidEvidence),
        ]
        for (decision, expected) in decisions {
            let event = IdentityDiagnosticEvent.recognitionDecision(decision)
            #expect(event == expected)
            #expect(Mirror(reflecting: event).children.isEmpty)
            #expect(!event.rawValue.contains(member.rawValue))
            #expect(!event.rawValue.contains("0.81"))
        }
    }

    @Test("recognition emits the actual policy decision and keeps public unknown unchanged")
    func emitsActualDecision() async throws {
        let member = try MemberID(rawValue: "member-a")
        let other = try MemberID(rawValue: "member-b")
        let measurement = try evidence(best: member, score: 0.59, second: other, secondScore: 0.20)
        let source = RecordingPilotRecognitionSource(results: Array(repeating: .success(measurement), count: 3))
        let diagnostics = PilotDecisionDiagnosticRecorder()
        let adapter = PilotIdentityRecognitionAdapter(source: source, diagnosticSink: diagnostics.record)
        #expect(try await adapter.recognizeCurrentVisitor() == .unknown)
        #expect(diagnostics.events == [.identityDecisionLowScore])
        #expect(await source.stopCount == 1)
    }

    @Test("two matching measurements resolve known early without capturing a third frame")
    func recognizesClearMember() async throws {
        let tony = try MemberID(rawValue: "tony")
        let ruby = try MemberID(rawValue: "ruby")
        let source = RecordingPilotRecognitionSource(results: [
            .success(try evidence(best: tony, score: 0.85, second: ruby, secondScore: 0.30)),
            .success(try evidence(best: tony, score: 0.76, second: ruby, secondScore: 0.40)),
            .success(try evidence(best: ruby, score: 0.74, second: tony, secondScore: 0.50)),
        ])
        let adapter = PilotIdentityRecognitionAdapter(source: source)

        let result = try await adapter.recognizeCurrentVisitor()

        let confidence = try RecognitionConfidence(value: 0.76)
        #expect(result == .known(memberID: tony, confidence: confidence))
        #expect(await source.startCount == 1)
        #expect(await source.captureCount == 2)
        #expect(await source.stopCount == 1)
    }

    @Test("mixed first two measurements capture the third tie-breaker frame")
    func capturesThirdFrameWhenTieBreakerNeeded() async throws {
        let tony = try MemberID(rawValue: "tony")
        let ruby = try MemberID(rawValue: "ruby")
        let source = RecordingPilotRecognitionSource(results: [
            .success(try evidence(best: tony, score: 0.85, second: ruby, secondScore: 0.30)),
            .success(.noUsableFace),
            .success(try evidence(best: tony, score: 0.76, second: ruby, secondScore: 0.40)),
        ])
        let adapter = PilotIdentityRecognitionAdapter(source: source)

        let result = try await adapter.recognizeCurrentVisitor()

        let confidence = try RecognitionConfidence(value: 0.76)
        #expect(result == .known(memberID: tony, confidence: confidence))
        #expect(await source.captureCount == 3)
        #expect(await source.stopCount == 1)
    }

    @Test("two consecutive no-usable-face frames resolve unknown early")
    func mapsNoFaceToUnknown() async throws {
        let source = RecordingPilotRecognitionSource(results: [
            .success(.noUsableFace),
            .success(.noUsableFace),
            .success(.noUsableFace),
        ])
        let adapter = PilotIdentityRecognitionAdapter(source: source)

        #expect(try await adapter.recognizeCurrentVisitor() == .unknown)
        #expect(await source.captureCount == 2)
        #expect(await source.stopCount == 1)
    }

    @Test("an empty gallery remains public unknown")
    func mapsEmptyGalleryToUnknown() async throws {
        let empty = IdentityCalibrationEvidence(
            gallerySampleCount: 0,
            top1: nil,
            top2: nil
        )
        let source = RecordingPilotRecognitionSource(results: [
            .success(.measured(empty)),
            .success(.measured(empty)),
            .success(.measured(empty)),
        ])
        let adapter = PilotIdentityRecognitionAdapter(source: source)

        #expect(try await adapter.recognizeCurrentVisitor() == .unknown)
        #expect(await source.stopCount == 1)
    }

    @Test("malformed score fails closed and stops the camera")
    func rejectsMalformedEvidence() async throws {
        let tony = try MemberID(rawValue: "tony")
        let ruby = try MemberID(rawValue: "ruby")
        let malformed = IdentityCalibrationEvidence(
            gallerySampleCount: 2,
            top1: IdentityCalibrationCandidate(
                memberID: tony,
                cosineSimilarity: .nan
            ),
            top2: IdentityCalibrationCandidate(
                memberID: ruby,
                cosineSimilarity: 0.2
            )
        )
        let source = RecordingPilotRecognitionSource(results: [
            .success(.measured(malformed)),
        ])
        let adapter = PilotIdentityRecognitionAdapter(source: source)

        await #expect(throws: PilotIdentityRecognitionError.failed) {
            _ = try await adapter.recognizeCurrentVisitor()
        }
        #expect(await source.stopCount == 1)
    }

    @Test("source failure is redacted and stops the camera")
    func redactsSourceFailure() async {
        let source = RecordingPilotRecognitionSource(results: [
            .failure(PrivatePilotSourceError.secret),
        ])
        let adapter = PilotIdentityRecognitionAdapter(source: source)

        await #expect(throws: PilotIdentityRecognitionError.failed) {
            _ = try await adapter.recognizeCurrentVisitor()
        }
        #expect(await source.stopCount == 1)
        #expect(PilotIdentityRecognitionError.failed.description ==
            "Pilot identity recognition failed.")
        #expect(PilotIdentityRecognitionError.failed.debugDescription ==
            "Pilot identity recognition failed.")
        #expect(PilotIdentityRecognitionError.failed.customMirror.children.isEmpty)
    }

    @Test("cancellation while measuring is preserved and stops the camera")
    func preservesCancellation() async throws {
        let source = SuspendedPilotRecognitionSource()
        let adapter = PilotIdentityRecognitionAdapter(source: source)
        let task = Task { try await adapter.recognizeCurrentVisitor() }
        await source.waitForCapture()

        task.cancel()
        await source.resumeCapture()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(await source.stopCount == 1)
    }

    @Test("a second recognition cannot start while the first is suspended")
    func rejectsConcurrentRecognition() async throws {
        let source = SuspendedPilotRecognitionSource()
        let adapter = PilotIdentityRecognitionAdapter(source: source)
        let first = Task { try await adapter.recognizeCurrentVisitor() }
        await source.waitForCapture()

        await #expect(throws: PilotIdentityRecognitionError.operationInProgress) {
            _ = try await adapter.recognizeCurrentVisitor()
        }
        #expect(await source.startCount == 1)

        first.cancel()
        await source.resumeCapture()
        _ = await first.result
    }

    @Test("shadow evaluation uses the same three observations and cannot delay V1")
    func shadowDoesNotControlProductionResult() async throws {
        let amy = try MemberID(rawValue: "amy")
        let lisa = try MemberID(rawValue: "lisa")
        let source = RecordingPilotRecognitionSource(results: Array(repeating:
            .success(try evidence(best: amy, score: 0.90, second: lisa, secondScore: 0.40)),
            count: 3
        ))
        let shadow = SuspendedShadowEvaluator()
        let adapter = PilotIdentityRecognitionAdapter(
            source: source,
            diagnosticSink: { _ in },
            shadowEvaluator: shadow
        )

        let result = try await adapter.recognizeCurrentVisitor()
        #expect(result == .known(
            memberID: amy,
            confidence: try RecognitionConfidence(value: 0.90)
        ))
        await shadow.waitForEvaluation()
        let received = await shadow.evidence
        #expect(received?.observationCount == 2)
        #expect(received?.faceQuality == nil)
        #expect(received?.trackContinuity == nil)
        #expect(await source.captureCount == 2)
        #expect(await source.stopCount == 1)
        await shadow.resume()
    }
}

private actor SuspendedShadowEvaluator: RecognitionShadowEvaluationPort {
    private(set) var evidence: RecognitionEvidence?
    private var evaluationWaiters: [CheckedContinuation<Void, Never>] = []
    private var pending: CheckedContinuation<Void, Never>?

    func evaluate(
        evidence: RecognitionEvidence,
        production: RecognitionResult,
        timing: RecognitionShadowTiming
    ) async {
        self.evidence = evidence
        for waiter in evaluationWaiters { waiter.resume() }
        evaluationWaiters.removeAll()
        await withCheckedContinuation { continuation in
            pending = continuation
        }
    }

    func waitForEvaluation() async {
        if evidence != nil { return }
        await withCheckedContinuation { continuation in
            evaluationWaiters.append(continuation)
        }
    }

    func resume() {
        pending?.resume()
        pending = nil
    }
}

private final class PilotDecisionDiagnosticRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [IdentityDiagnosticEvent] = []

    var events: [IdentityDiagnosticEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func record(_ event: IdentityDiagnosticEvent) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(event)
    }
}

private actor RecordingPilotRecognitionSource: PilotRecognitionEvidenceSource {
    private var results: [Result<IdentityCalibrationReturnResult, Error>]
    private let faceInputs: [FaceQualityInput]
    private(set) var startCount = 0
    private(set) var captureCount = 0
    private(set) var stopCount = 0

    init(
        results: [Result<IdentityCalibrationReturnResult, Error>],
        faceInputs: [FaceQualityInput] = []
    ) {
        self.results = results
        self.faceInputs = faceInputs
    }

    func startCamera() async throws {
        startCount += 1
    }

    func stopCamera() async {
        stopCount += 1
    }

    func captureReturnVisit() async throws -> IdentityCalibrationReturnResult {
        captureCount += 1
        if faceInputs.indices.contains(captureCount - 1) {
            RecognitionObservationTrace.context?.record(faceInputs[captureCount - 1])
        }
        guard !results.isEmpty else { throw PrivatePilotSourceError.secret }
        return try results.removeFirst().get()
    }
}

private actor SuspendedPilotRecognitionSource: PilotRecognitionEvidenceSource {
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var captureContinuation: CheckedContinuation<Void, Never>?
    private var captureWaiters: [CheckedContinuation<Void, Never>] = []

    func startCamera() async throws {
        startCount += 1
    }

    func stopCamera() async {
        stopCount += 1
    }

    func captureReturnVisit() async throws -> IdentityCalibrationReturnResult {
        for waiter in captureWaiters { waiter.resume() }
        captureWaiters.removeAll()
        await withCheckedContinuation { continuation in
            captureContinuation = continuation
        }
        try Task.checkCancellation()
        return .noUsableFace
    }

    func waitForCapture() async {
        if captureContinuation != nil { return }
        await withCheckedContinuation { continuation in
            captureWaiters.append(continuation)
        }
    }

    func resumeCapture() {
        captureContinuation?.resume()
        captureContinuation = nil
    }
}

private enum PrivatePilotSourceError: Error {
    case secret
}

private func evidence(
    best: MemberID,
    score: Double,
    second: MemberID,
    secondScore: Double
) throws -> IdentityCalibrationReturnResult {
    .measured(IdentityCalibrationEvidence(
        gallerySampleCount: 2,
        top1: IdentityCalibrationCandidate(
            memberID: best,
            cosineSimilarity: score
        ),
        top2: IdentityCalibrationCandidate(
            memberID: second,
            cosineSimilarity: secondScore
        )
    ))
}

#endif
