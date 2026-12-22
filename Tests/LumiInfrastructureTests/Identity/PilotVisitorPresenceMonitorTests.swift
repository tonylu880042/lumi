#if DEBUG

import Foundation
import LumiApplication
@testable import LumiInfrastructure
import Testing

@Suite("Pilot visitor presence monitor")
struct PilotVisitorPresenceMonitorTests {
    @Test("camera frame stall ends arrival monitoring and releases the camera")
    func reportsCameraStall() async {
        let source = StalledPresenceEvidenceSource()
        let monitor = PilotVisitorPresenceMonitor(source: source)
        await #expect(throws: VisitorPresenceMonitoringError.stalled) {
            try await monitor.waitForVisitor()
        }
        #expect(await source.stopCount == 1)
    }
    @Test("frames flowing is reported once per wait, after the first successful probe")
    func reportsFramesFlowing() async throws {
        let arrival = PresenceEvidenceSource(results: [false, false, true])
        let departure = PresenceEvidenceSource(results: [true, false, false])
        let arrivalSignals = DepartureCounter()
        let departureSignals = DepartureCounter()

        try await PilotVisitorPresenceMonitor(source: arrival, arrivalPollInterval: .zero)
            .waitForVisitor(
                onGuidanceChange: { _ in },
                onFramesFlowing: { await arrivalSignals.increment() }
            )
        try await PilotVisitorPresenceMonitor(
            source: departure,
            departureAbsenceDuration: .seconds(3),
            clock: SequencePresenceClock(values: [.seconds(0), .seconds(1), .seconds(4)])
        ).waitForDeparture(
            allowsPersonChangeDetection: { false },
            onFramesFlowing: { await departureSignals.increment() }
        )

        #expect(await arrivalSignals.count == 1)
        #expect(await departureSignals.count == 1)
    }

    @Test("a stalled camera never reports frames flowing")
    func stallReportsNoFrames() async {
        let signals = DepartureCounter()
        let monitor = PilotVisitorPresenceMonitor(source: StalledPresenceEvidenceSource())
        await #expect(throws: VisitorPresenceMonitoringError.stalled) {
            try await monitor.waitForVisitor(
                onGuidanceChange: { _ in },
                onFramesFlowing: { await signals.increment() }
            )
        }
        #expect(await signals.count == 0)
    }

    @Test("denied camera access is reported as a distinct failure")
    func reportsDeniedCameraAccess() async {
        let monitor = PilotVisitorPresenceMonitor(source: DeniedPresenceEvidenceSource())
        await #expect(throws: VisitorPresenceMonitoringError.cameraPermissionDenied) {
            try await monitor.waitForVisitor()
        }
        await #expect(throws: VisitorPresenceMonitoringError.cameraPermissionDenied) {
            try await monitor.waitForDeparture()
        }
    }

    @Test("arrival reports probe count and embedding work without changing presence result")
    func measuresArrivalCost() async throws {
        let source = PresenceEvidenceSource(results: [false, false, true])
        let recorder = PresenceCostRecorder()
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(10),
            arrivalCostSink: recorder.record
        )

        try await monitor.waitForVisitor()

        #expect(recorder.recorded?.probeCount == 3)
        #expect(recorder.recorded?.totalProbeMilliseconds != nil)
        #expect(await source.captureCount == 3)
    }

    @Test("arrival ignores empty camera frames until one usable face is present")
    func waitsForUsableFace() async throws {
        let source = PresenceEvidenceSource(results: [
            false,
            false,
            true,
        ])
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(10)
        )

        try await monitor.waitForVisitor()

        #expect(await source.startCount == 1)
        #expect(await source.captureCount == 3)
        #expect(await source.stopCount == 1)
    }

    @Test("arrival skips masked faces, emits unmask guidance after 2 consecutive masked probes, and clears when unmasked")
    func skipsMaskedVisitorAndEmitsGuidance() async throws {
        let source = MaskAwarePresenceEvidenceSource(outcomes: [
            .maskedFace, // 1st masked probe: no flicker yet
            .absent,     // resets counter
            .maskedFace, // 1st
            .maskedFace, // 2nd -> emit .unmaskToRecognize
            .maskedFace, // stays .unmaskToRecognize (no duplicate emission)
            .absent,     // clears -> emit .none
            .maskedFace, // 1st
            .maskedFace, // 2nd -> emit .unmaskToRecognize
            .usableFace, // unmasked! clears -> emit .none and returns
        ])
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(10)
        )
        let guidanceRecorder = GuidanceRecorder()

        try await monitor.waitForVisitor { guidance in
            await guidanceRecorder.record(guidance)
        }

        #expect(await guidanceRecorder.events == [
            .unmaskToRecognize,
            .none,
            .unmaskToRecognize,
            .none,
        ])
        #expect(await source.captureCount == 9)
    }

    @Test("departure requires three continuous seconds without a usable face")
    func waitsForContinuousAbsence() async throws {
        let source = PresenceEvidenceSource(results: [
            false,
            true,
            false,
            false,
        ])
        let clock = SequencePresenceClock(values: [
            .seconds(0),
            .seconds(1),
            .seconds(2),
            .seconds(5),
        ])
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(3),
            clock: clock
        )

        try await monitor.waitForDeparture()

        #expect(await source.captureCount == 4)
        #expect(await source.stopCount == 1)
    }

    @Test("developer capture rearms only after confirmed continuous absence")
    func notifiesConfirmedDeparture() async throws {
        let counter = DepartureCounter()
        let source = PresenceEvidenceSource(results: [false, true, false, false])
        let clock = SequencePresenceClock(values: [
            .seconds(0), .seconds(1), .seconds(2), .seconds(5),
        ])
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(3),
            clock: clock,
            onConfirmedDeparture: { await counter.increment() }
        )
        #expect(await counter.count == 0)
        try await monitor.waitForDeparture()
        #expect(await counter.count == 1)
    }

    @Test("cancellation is preserved and always stops the camera")
    func cancellationStopsCamera() async throws {
        let source = SuspendedPresenceEvidenceSource()
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(10)
        )
        let task = Task { try await monitor.waitForVisitor() }
        await source.waitForCapture()

        task.cancel()
        await source.resumeCapture()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(await source.stopCount == 1)
    }

    @Test("monitor failures are payload-free and redact source diagnostics")
    func redactsFailure() async {
        let diagnostics = PresenceDiagnosticRecorder()
        let source = FailingPresenceEvidenceSource()
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(10),
            diagnosticSink: diagnostics.record
        )

        await #expect(throws: VisitorPresenceMonitoringError.failed) {
            try await monitor.waitForVisitor()
        }
        #expect(VisitorPresenceMonitoringError.failed.description ==
            "Visitor presence monitoring failed.")
        #expect(VisitorPresenceMonitoringError.failed.customMirror.children.isEmpty)
        #expect(diagnostics.events == [
            .presenceArrivalStarted,
            .presenceArrivalFailedFaceCapture,
        ])
    }

    @Test("distinguishes camera startup failure from face capture failure")
    func recordsCameraStartupFailure() async {
        let diagnostics = PresenceDiagnosticRecorder()
        let monitor = PilotVisitorPresenceMonitor(
            source: StartFailingPresenceEvidenceSource(),
            departureAbsenceDuration: .seconds(10),
            diagnosticSink: diagnostics.record
        )

        await #expect(throws: VisitorPresenceMonitoringError.failed) {
            try await monitor.waitForVisitor()
        }
        #expect(diagnostics.events == [
            .presenceArrivalStarted,
            .presenceArrivalFailedCameraStart,
        ])
    }

    @Test("presence polling respects configured arrival and departure throttle intervals")
    func throttlesPollingIntervals() async throws {
        let arrivalSource = PresenceEvidenceSource(results: [false, false, true])
        let arrivalMonitor = PilotVisitorPresenceMonitor(
            source: arrivalSource,
            departureAbsenceDuration: .seconds(3),
            arrivalPollInterval: .milliseconds(30),
            departurePollInterval: .milliseconds(40)
        )
        let arrivalStart = ContinuousClock.now
        try await arrivalMonitor.waitForVisitor()
        let arrivalElapsed = arrivalStart.duration(to: .now)
        #expect(arrivalElapsed >= .milliseconds(50))
        #expect(await arrivalSource.captureCount == 3)

        let departureSource = PresenceEvidenceSource(results: [true, false, false])
        let departureClock = SequencePresenceClock(values: [
            .seconds(0),
            .seconds(1),
            .seconds(4),
        ])
        let departureMonitor = PilotVisitorPresenceMonitor(
            source: departureSource,
            departureAbsenceDuration: .seconds(3),
            clock: departureClock,
            arrivalPollInterval: .zero,
            departurePollInterval: .milliseconds(30)
        )
        let departureStart = ContinuousClock.now
        try await departureMonitor.waitForDeparture()
        let departureElapsed = departureStart.duration(to: .now)
        #expect(departureElapsed >= .milliseconds(50))
        #expect(await departureSource.captureCount == 3)
    }

    @Test("departure returns after two consecutive different-person probes when quiet")
    func confirmsPersonChangeWhenQuiet() async throws {
        let departureCounter = DepartureCounter()
        let source = IdentityProbingPresenceEvidenceSource(
            faceResults: [true, true, true],
            identityResults: [.differentPerson, .differentPerson]
        )
        let clock = SequencePresenceClock(values: [
            .milliseconds(0),
            .milliseconds(250),
            .milliseconds(1250),
        ])
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(3),
            clock: clock,
            personChangeProbeInterval: .milliseconds(1250),
            personChangeConfirmationCount: 2,
            differentPersonSimilarityThreshold: 0.42,
            onConfirmedDeparture: { await departureCounter.increment() }
        )

        try await monitor.waitForDeparture(allowsPersonChangeDetection: { true })

        #expect(await source.identityProbeCount == 2)
        #expect(await source.receivedThresholds == [0.42, 0.42])
        #expect(await source.captureCount == 1)
        #expect(await source.clearReferenceCount == 1)
        #expect(await source.stopCount == 1)
        #expect(await departureCounter.count == 1)
    }

    @Test("single different-person probe resets when followed by same person")
    func resetsPersonChangeCountOnSamePerson() async throws {
        let source = IdentityProbingPresenceEvidenceSource(
            faceResults: [],
            identityResults: [
                .differentPerson,
                .samePerson,
                .differentPerson,
                .differentPerson,
            ]
        )
        let clock = SequencePresenceClock(values: [
            .milliseconds(0),
            .milliseconds(1250),
            .milliseconds(2500),
            .milliseconds(3750),
        ])
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(3),
            clock: clock,
            personChangeProbeInterval: .milliseconds(1250),
            personChangeConfirmationCount: 2
        )

        try await monitor.waitForDeparture(allowsPersonChangeDetection: { true })

        #expect(await source.identityProbeCount == 4)
        #expect(await source.captureCount == 0)
        #expect(await source.clearReferenceCount == 1)
    }

    @Test("person-change probes pause while assistant is speaking or thinking")
    func pausesPersonChangeWhileAssistantIsBusy() async throws {
        let allowGate = SequenceBoolGate(values: [false, false, true, true])
        let source = IdentityProbingPresenceEvidenceSource(
            faceResults: [true, true],
            identityResults: [.differentPerson, .differentPerson]
        )
        let clock = SequencePresenceClock(values: [
            .milliseconds(0),
            .milliseconds(1500),
            .milliseconds(3000),
            .milliseconds(4250),
        ])
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(3),
            clock: clock,
            personChangeProbeInterval: .milliseconds(1250),
            personChangeConfirmationCount: 2
        )

        try await monitor.waitForDeparture(allowsPersonChangeDetection: {
            await allowGate.next()
        })

        #expect(await source.captureCount == 2)
        #expect(await source.identityProbeCount == 2)
        #expect(await source.clearReferenceCount == 1)
    }

    @Test("continuous absence still confirms departure when person-change detection is enabled")
    func confirmsAbsenceWithPersonChangeEnabled() async throws {
        let source = IdentityProbingPresenceEvidenceSource(
            faceResults: [false, false],
            identityResults: [.noUsableFace]
        )
        let clock = SequencePresenceClock(values: [
            .seconds(0),
            .seconds(1),
            .seconds(3),
        ])
        let monitor = PilotVisitorPresenceMonitor(
            source: source,
            departureAbsenceDuration: .seconds(3),
            clock: clock,
            personChangeProbeInterval: .milliseconds(1250),
            personChangeConfirmationCount: 2
        )

        try await monitor.waitForDeparture(allowsPersonChangeDetection: { true })

        #expect(await source.identityProbeCount == 1)
        #expect(await source.captureCount == 2)
        #expect(await source.clearReferenceCount == 1)
    }

    @Test("default departure absence threshold is 1.5 seconds")
    func defaultDepartureAbsenceDurationIsOnePointFiveSeconds() {
        #expect(PilotVisitorPresenceMonitor.defaultDepartureAbsenceDuration == .milliseconds(1500))
    }
}

private actor StalledPresenceEvidenceSource: PilotVisitorPresenceEvidenceSource {
    private(set) var stopCount = 0
    func startCamera() async throws {}
    func stopCamera() async { stopCount += 1 }
    func captureUsableFace() async throws -> Bool { throw IdentityCalibrationError.stalled }
}

private actor DeniedPresenceEvidenceSource: PilotVisitorPresenceEvidenceSource {
    func startCamera() async throws { throw IdentityCalibrationError.cameraPermissionDenied }
    func stopCamera() async {}
    func captureUsableFace() async throws -> Bool { false }
}

private final class PresenceDiagnosticRecorder: @unchecked Sendable {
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

private final class PresenceCostRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PresenceCostRecord?

    var recorded: PresenceCostRecord? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func record(_ record: PresenceCostRecord) {
        lock.lock()
        value = record
        lock.unlock()
    }
}

private actor PresenceEvidenceSource: PilotVisitorPresenceEvidenceSource {
    private var results: [Bool]
    private(set) var startCount = 0
    private(set) var captureCount = 0
    private(set) var stopCount = 0

    init(results: [Bool]) {
        self.results = results
    }

    func startCamera() async throws { startCount += 1 }
    func stopCamera() async { stopCount += 1 }

    func captureUsableFace() async throws -> Bool {
        captureCount += 1
        guard !results.isEmpty else { throw PresenceTestError.injected }
        return results.removeFirst()
    }
}

private actor SequencePresenceClock: PilotVisitorPresenceClock {
    private var values: [Duration]

    init(values: [Duration]) {
        self.values = values
    }

    func now() -> Duration {
        guard !values.isEmpty else { return .seconds(15) }
        return values.removeFirst()
    }
}

private actor SuspendedPresenceEvidenceSource: PilotVisitorPresenceEvidenceSource {
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var stopCount = 0

    func startCamera() async throws {}
    func stopCamera() async { stopCount += 1 }

    func captureUsableFace() async throws -> Bool {
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
        await withCheckedContinuation { continuation = $0 }
        try Task.checkCancellation()
        return false
    }

    func waitForCapture() async {
        if continuation != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func resumeCapture() {
        continuation?.resume()
        continuation = nil
    }
}

private actor FailingPresenceEvidenceSource: PilotVisitorPresenceEvidenceSource {
    func startCamera() async throws {}
    func stopCamera() async {}
    func captureUsableFace() async throws -> Bool {
        throw PresenceTestError.injected
    }
}

private actor StartFailingPresenceEvidenceSource:
    PilotVisitorPresenceEvidenceSource
{
    func startCamera() async throws { throw PresenceTestError.injected }
    func stopCamera() async {}
    func captureUsableFace() async throws -> Bool { false }
}

private enum PresenceTestError: Error {
    case injected
}

private actor DepartureCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor SequenceBoolGate {
    private var values: [Bool]

    init(values: [Bool]) {
        self.values = values
    }

    func next() -> Bool {
        guard !values.isEmpty else { return true }
        return values.removeFirst()
    }
}

private actor IdentityProbingPresenceEvidenceSource:
    PilotVisitorPresenceEvidenceSource
{
    private var faceResults: [Bool]
    private var identityResults: [VisitorIdentityProbeResult]
    private(set) var captureCount = 0
    private(set) var identityProbeCount = 0
    private(set) var clearReferenceCount = 0
    private(set) var stopCount = 0
    private(set) var receivedThresholds: [Double] = []

    init(
        faceResults: [Bool],
        identityResults: [VisitorIdentityProbeResult]
    ) {
        self.faceResults = faceResults
        self.identityResults = identityResults
    }

    func startCamera() async throws {}
    func stopCamera() async { stopCount += 1 }

    func captureUsableFace() async throws -> Bool {
        captureCount += 1
        guard !faceResults.isEmpty else { throw PresenceTestError.injected }
        return faceResults.removeFirst()
    }

    func probeActiveVisitorIdentity(
        differentPersonThreshold: Double
    ) async throws -> VisitorIdentityProbeResult {
        identityProbeCount += 1
        receivedThresholds.append(differentPersonThreshold)
        guard !identityResults.isEmpty else { throw PresenceTestError.injected }
        return identityResults.removeFirst()
    }

    func clearActiveVisitorReference() async {
        clearReferenceCount += 1
    }
}

private actor GuidanceRecorder {
    private(set) var events: [VisitorPresenceGuidance] = []

    func record(_ guidance: VisitorPresenceGuidance) {
        events.append(guidance)
    }
}

private actor MaskAwarePresenceEvidenceSource: PilotVisitorPresenceEvidenceSource {
    private var outcomes: [PresenceFaceProbeOutcome]
    private(set) var captureCount = 0

    init(outcomes: [PresenceFaceProbeOutcome]) {
        self.outcomes = outcomes
    }

    func startCamera() async throws {}
    func stopCamera() async {}

    func captureUsableFace() async throws -> Bool {
        try await capturePresenceFaceStatus() == .usableFace
    }

    func capturePresenceFaceStatus() async throws -> PresenceFaceProbeOutcome {
        captureCount += 1
        guard !outcomes.isEmpty else { throw PresenceTestError.injected }
        return outcomes.removeFirst()
    }
}

#endif
