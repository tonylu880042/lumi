#if DEBUG

import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("Core ML conversational enrollment")
struct CoreMLConversationalEnrollmentTests {
    @Test("three samples stay in memory until naming completes")
    func samplesStayPendingUntilComplete() async throws {
        let embeddings = try [0, 1, 2].map(makeEmbedding)
        let frameSource = EnrollmentFrameSource(frames: try makeFrames(count: 3))
        let pipeline = EnrollmentEmbeddingPipeline(embeddings: embeddings)
        let store = RecordingConversationalEnrollmentStore()
        let service = CoreMLIdentityCalibrationService(
            frameSource: frameSource,
            embeddingPipeline: pipeline,
            store: store,
            visitorEnrollmentStore: store
        )
        let consentedAt = Date(timeIntervalSince1970: 100)
        let completedAt = Date(timeIntervalSince1970: 200)
        let memberID = try MemberID(rawValue: "local-uuid")
        let address = try VoiceMemberAddress(spokenLabel: "Tony")

        let begin = try await service.begin(consentedAt: consentedAt)

        #expect(begin == .samplesCaptured(3))
        #expect(await pipeline.requestCount == 3)
        #expect(await store.commits.isEmpty)
        #expect(await frameSource.startCount == 1)
        #expect(await frameSource.stopCount == 1)

        try await service.complete(
            memberID: memberID,
            address: address,
            completedAt: completedAt
        )

        #expect(await store.commits == [EnrollmentCommit(
            memberID: memberID,
            address: address,
            consentedAt: consentedAt,
            completedAt: completedAt,
            embeddings: embeddings
        )])
    }

    @Test("intermittent blurred frames are skipped and enrollment completes with 3 valid samples")
    func intermittentBlursAllowEnrollmentToComplete() async throws {
        let embeddings = try [0, 1, 2].map(makeEmbedding)
        let frameSource = EnrollmentFrameSource(frames: try makeFrames(count: 5))
        let pipeline = EnrollmentEmbeddingPipeline(embeddings: [
            embeddings[0],
            nil, // simulated shake / motion blur
            nil, // simulated shake / motion blur
            embeddings[1],
            embeddings[2],
        ])
        let store = RecordingConversationalEnrollmentStore()
        let service = CoreMLIdentityCalibrationService(
            frameSource: frameSource,
            embeddingPipeline: pipeline,
            store: store,
            visitorEnrollmentStore: store,
            enrollmentEvaluationFrameLimit: 10
        )
        let consentedAt = Date(timeIntervalSince1970: 100)

        let result = try await service.begin(consentedAt: consentedAt)

        #expect(result == .samplesCaptured(3))
        #expect(await pipeline.requestCount == 5)
        #expect(await store.commits.isEmpty)
        #expect(await frameSource.stopCount == 1)

        try await service.complete(
            memberID: MemberID(rawValue: "local-uuid"),
            address: VoiceMemberAddress(spokenLabel: "Tony"),
            completedAt: Date(timeIntervalSince1970: 200)
        )
        #expect(await store.commits.count == 1)
        #expect(await store.commits.first?.embeddings == embeddings)
    }

    @Test("insufficient usable frames within evaluation limit discards pending samples")
    func unusableFrameDiscardsPendingSamples() async throws {
        let frameSource = EnrollmentFrameSource(frames: try makeFrames(count: 3))
        let pipeline = EnrollmentEmbeddingPipeline(embeddings: [
            try makeEmbedding(axis: 0), nil, try makeEmbedding(axis: 2)
        ])
        let store = RecordingConversationalEnrollmentStore()
        let service = CoreMLIdentityCalibrationService(
            frameSource: frameSource,
            embeddingPipeline: pipeline,
            store: store,
            visitorEnrollmentStore: store,
            enrollmentEvaluationFrameLimit: 3
        )

        #expect(
            try await service.begin(consentedAt: Date(timeIntervalSince1970: 100))
                == .noUsableFace
        )
        #expect(await pipeline.requestCount == 3)
        #expect(await store.commits.isEmpty)
        #expect(await frameSource.stopCount == 1)

        await #expect(throws: IdentityCalibrationError.failed) {
            try await service.complete(
                memberID: MemberID(rawValue: "local-none"),
                address: VoiceMemberAddress(spokenLabel: "Tony"),
                completedAt: Date(timeIntervalSince1970: 200)
            )
        }
    }

    @Test("cancel after capture clears memory without a store write")
    func cancelClearsPendingSamples() async throws {
        let frameSource = EnrollmentFrameSource(frames: try makeFrames(count: 3))
        let pipeline = EnrollmentEmbeddingPipeline(
            embeddings: try [0, 1, 2].map(makeEmbedding)
        )
        let store = RecordingConversationalEnrollmentStore()
        let service = CoreMLIdentityCalibrationService(
            frameSource: frameSource,
            embeddingPipeline: pipeline,
            store: store,
            visitorEnrollmentStore: store
        )

        _ = try await service.begin(consentedAt: Date(timeIntervalSince1970: 100))
        await service.cancel()

        #expect(await store.commits.isEmpty)
        await #expect(throws: IdentityCalibrationError.failed) {
            try await service.complete(
                memberID: MemberID(rawValue: "local-cancelled"),
                address: VoiceMemberAddress(spokenLabel: "Tony"),
                completedAt: Date(timeIntervalSince1970: 200)
            )
        }
    }

    @Test("stored address lookup returns only the validated spoken label")
    func storedAddressLookupUsesRepository() async throws {
        let memberID = try MemberID(rawValue: "local-address")
        let address = try VoiceMemberAddress(spokenLabel: "Ruby")
        let store = RecordingConversationalEnrollmentStore(addresses: [memberID: address])
        let service = CoreMLIdentityCalibrationService(
            frameSource: EnrollmentFrameSource(frames: []),
            embeddingPipeline: EnrollmentEmbeddingPipeline(embeddings: []),
            store: store,
            visitorEnrollmentStore: store
        )
        let repository: any VoiceMemberAddressRepository = service

        #expect(try await repository.address(for: memberID) == address)
        acceptsSendable(repository)
    }

    @Test("departure monitoring does not interrupt consented enrollment")
    func departureMonitoringAllowsEnrollmentToComplete() async throws {
        let frameSource = SharedCameraEnrollmentFrameSource()
        let pipeline = QualityGatedEnrollmentEmbeddingPipeline(
            enrollmentEmbeddings: [
                try makeEmbedding(axis: 0),
                try makeEmbedding(axis: 1),
                try makeEmbedding(axis: 2),
            ]
        )
        let store = RecordingConversationalEnrollmentStore()
        let service = CoreMLIdentityCalibrationService(
            frameSource: frameSource,
            embeddingPipeline: pipeline,
            store: store,
            visitorEnrollmentStore: store,
            enrollmentSampleSpacing: .zero
        )
        let monitor = PilotVisitorPresenceMonitor(
            source: service,
            departureAbsenceDuration: .seconds(10),
            clock: FixedPresenceClock()
        )

        let departure = Task {
            try await monitor.waitForDeparture()
        }
        await frameSource.waitForStart()
        await frameSource.waitForFrameRequest(count: 1)

        let begin = Task {
            try await service.begin(
                consentedAt: Date(timeIntervalSince1970: 100)
            )
        }

        // Feed frames on demand until enrollment captures all 3 samples so
        // concurrent departure probes under parallel load cannot starve enrollment.
        let feeder = Task {
            var nextRequest = 1
            var marker: UInt8 = 0
            while !Task.isCancelled {
                await frameSource.waitForFrameRequest(count: nextRequest)
                if Task.isCancelled { break }
                if let frame = try? makeFrame(byte: marker) {
                    await frameSource.send(frame)
                }
                nextRequest += 1
                marker &+= 1
            }
        }

        #expect(try await begin.value == .samplesCaptured(3))
        feeder.cancel()
        try await service.complete(
            memberID: MemberID(rawValue: "local-uuid"),
            address: VoiceMemberAddress(spokenLabel: "Tony"),
            completedAt: Date(timeIntervalSince1970: 200)
        )
        #expect(await store.commits.count == 1)

        await monitor.stop()
        await feeder.value
        await #expect(throws: CancellationError.self) {
            try await departure.value
        }
    }

    @Test("begin uses enrollment quality pipeline and spaces accepted samples without sleeping after rejections or final sample")
    func beginUsesEnrollmentPipelineAndSpacesAcceptedSamples() async throws {
        let embeddings = try [0, 1, 2].map(makeEmbedding)
        let frameSource = EnrollmentFrameSource(frames: try makeFrames(count: 4))
        let pipeline = QualityGatedEnrollmentEmbeddingPipeline(
            enrollmentEmbeddings: [embeddings[0], nil, embeddings[1], embeddings[2]]
        )
        let store = RecordingConversationalEnrollmentStore()
        let sleepRecorder = SleepDurationRecorder()
        let service = CoreMLIdentityCalibrationService(
            frameSource: frameSource,
            embeddingPipeline: pipeline,
            store: store,
            visitorEnrollmentStore: store,
            enrollmentSampleSpacing: .milliseconds(350),
            enrollmentSampleSleeper: { duration in
                await sleepRecorder.record(duration)
            }
        )

        let result = try await service.begin(consentedAt: Date(timeIntervalSince1970: 100))

        #expect(result == .samplesCaptured(3))
        #expect(await pipeline.enrollmentRequestCount == 4)
        #expect(await pipeline.standardRequestCount == 0)
        #expect(await sleepRecorder.durations == [.milliseconds(350), .milliseconds(350)])
    }

    @Test("complete merges into existing member when pending centroid matches with high similarity and clear margin")
    func completeMergesDuplicateIntoExistingMember() async throws {
        let existingMember = try MemberID(rawValue: "existing-meiling")
        let newAttemptMember = try MemberID(rawValue: "new-clone-uuid")
        let existingEmbedding = try makeBlendedEmbedding(axisA: 0, weightA: 1.0, axisB: 1, weightB: 0.0)
        // New samples under slightly different lighting/glasses (~0.92 cosine similarity to existing)
        let pendingEmbeddings = [
            try makeBlendedEmbedding(axisA: 0, weightA: 0.92, axisB: 1, weightB: 0.39),
            try makeBlendedEmbedding(axisA: 0, weightA: 0.94, axisB: 2, weightB: 0.34),
            try makeBlendedEmbedding(axisA: 0, weightA: 0.90, axisB: 3, weightB: 0.43),
        ]
        let frameSource = EnrollmentFrameSource(frames: try makeFrames(count: 3))
        let pipeline = EnrollmentEmbeddingPipeline(embeddings: pendingEmbeddings)
        let store = RecordingConversationalEnrollmentStore(
            existingSamples: [
                StoredFaceEmbeddingSample(memberID: existingMember, embedding: existingEmbedding)
            ]
        )
        let service = CoreMLIdentityCalibrationService(
            frameSource: frameSource,
            embeddingPipeline: pipeline,
            store: store,
            visitorEnrollmentStore: store
        )

        #expect(try await service.begin(consentedAt: Date(timeIntervalSince1970: 100)) == .samplesCaptured(3))
        try await service.complete(
            memberID: newAttemptMember,
            address: try VoiceMemberAddress(spokenLabel: "美玲"),
            completedAt: Date(timeIntervalSince1970: 200)
        )

        #expect(await store.commits.isEmpty)
        #expect(await store.merges.count == 1)
        #expect(await store.merges.first?.existingMemberID == existingMember)
        #expect(await store.merges.first?.embeddings == pendingEmbeddings)
        #expect(await store.merges.first?.maxSamplesPerMember == 6)
    }

    @Test("complete creates a new member when existing candidates are ambiguous below merge margin")
    func completeDoesNotMergeWhenCandidatesAreAmbiguous() async throws {
        let memberA = try MemberID(rawValue: "member-a")
        let memberB = try MemberID(rawValue: "member-b")
        let newMember = try MemberID(rawValue: "new-member")
        let pendingEmbeddings = [
            try makeBlendedEmbedding(axisA: 0, weightA: 1.0, axisB: 1, weightB: 0.0),
            try makeBlendedEmbedding(axisA: 0, weightA: 1.0, axisB: 2, weightB: 0.0),
            try makeBlendedEmbedding(axisA: 0, weightA: 1.0, axisB: 3, weightB: 0.0),
        ]
        let store = RecordingConversationalEnrollmentStore(
            existingSamples: [
                // Member A: ~0.75 similarity; Member B: ~0.70 similarity (margin 0.05 < 0.12)
                StoredFaceEmbeddingSample(
                    memberID: memberA,
                    embedding: try makeBlendedEmbedding(axisA: 0, weightA: 0.75, axisB: 4, weightB: 0.66)
                ),
                StoredFaceEmbeddingSample(
                    memberID: memberB,
                    embedding: try makeBlendedEmbedding(axisA: 0, weightA: 0.70, axisB: 5, weightB: 0.71)
                ),
            ]
        )
        let service = CoreMLIdentityCalibrationService(
            frameSource: EnrollmentFrameSource(frames: try makeFrames(count: 3)),
            embeddingPipeline: EnrollmentEmbeddingPipeline(embeddings: pendingEmbeddings),
            store: store,
            visitorEnrollmentStore: store
        )

        #expect(try await service.begin(consentedAt: Date(timeIntervalSince1970: 100)) == .samplesCaptured(3))
        try await service.complete(
            memberID: newMember,
            address: try VoiceMemberAddress(spokenLabel: "小芸"),
            completedAt: Date(timeIntervalSince1970: 200)
        )

        #expect(await store.merges.isEmpty)
        #expect(await store.commits.count == 1)
        #expect(await store.commits.first?.memberID == newMember)
    }
}

private struct EnrollmentCommit: Equatable, Sendable {
    let memberID: MemberID
    let address: VoiceMemberAddress
    let consentedAt: Date
    let completedAt: Date
    let embeddings: [FaceEmbedding]
}

private struct EnrollmentMerge: Equatable, Sendable {
    let existingMemberID: MemberID
    let fallbackAddress: VoiceMemberAddress
    let consentedAt: Date
    let completedAt: Date
    let embeddings: [FaceEmbedding]
    let maxSamplesPerMember: Int
}

private actor RecordingConversationalEnrollmentStore:
    IdentityCalibrationStore,
    VisitorEnrollmentStore
{
    private let addresses: [MemberID: VoiceMemberAddress]
    private let existingSamples: [StoredFaceEmbeddingSample]
    private(set) var commits: [EnrollmentCommit] = []
    private(set) var merges: [EnrollmentMerge] = []

    init(
        addresses: [MemberID: VoiceMemberAddress] = [:],
        existingSamples: [StoredFaceEmbeddingSample] = []
    ) {
        self.addresses = addresses
        self.existingSamples = existingSamples
    }

    func save(
        memberID: MemberID,
        embedding: FaceEmbedding,
        createdAt: Date
    ) async throws {}

    func sFaceSamples() async throws -> [StoredFaceEmbeddingSample] { existingSamples }

    func sFaceSamples(
        for memberID: MemberID
    ) async throws -> [StoredFaceEmbeddingSample] {
        existingSamples.filter { $0.memberID == memberID }
    }

    func deleteRecords(for memberID: MemberID) async throws {}

    func commitVisitorEnrollment(
        memberID: MemberID,
        address: VoiceMemberAddress,
        consentedAt: Date,
        completedAt: Date,
        embeddings: [FaceEmbedding]
    ) async throws {
        commits.append(EnrollmentCommit(
            memberID: memberID,
            address: address,
            consentedAt: consentedAt,
            completedAt: completedAt,
            embeddings: embeddings
        ))
    }

    func mergeVisitorEnrollmentSamples(
        into existingMemberID: MemberID,
        fallbackAddress: VoiceMemberAddress,
        consentedAt: Date,
        completedAt: Date,
        embeddings: [FaceEmbedding],
        maxSamplesPerMember: Int
    ) async throws {
        merges.append(EnrollmentMerge(
            existingMemberID: existingMemberID,
            fallbackAddress: fallbackAddress,
            consentedAt: consentedAt,
            completedAt: completedAt,
            embeddings: embeddings,
            maxSamplesPerMember: maxSamplesPerMember
        ))
    }

    func address(for memberID: MemberID) async throws -> VoiceMemberAddress? {
        addresses[memberID]
    }
}

private actor EnrollmentFrameSource: IdentityCalibrationFrameSource {
    private var frames: [CameraFrame]
    private(set) var startCount = 0
    private(set) var stopCount = 0

    init(frames: [CameraFrame]) {
        self.frames = frames
    }

    func start() async throws { startCount += 1 }
    func stop() async { stopCount += 1 }

    func nextFrame() async throws -> CameraFrame {
        guard !frames.isEmpty else { throw IdentityCalibrationError.failed }
        return frames.removeFirst()
    }
}

private actor SharedCameraEnrollmentFrameSource: IdentityCalibrationFrameSource {
    private var running = false
    private var pendingFrames: [CheckedContinuation<CameraFrame, Error>] = []
    private var frameRequestCount = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var frameRequestWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func start() async throws {
        guard !running else { throw IdentityCalibrationError.failed }
        running = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func stop() async {
        running = false
        let continuations = pendingFrames
        pendingFrames.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: CancellationError())
        }
        let waiters = frameRequestWaiters
        frameRequestWaiters.removeAll()
        for (_, waiter) in waiters {
            waiter.resume()
        }
    }

    func nextFrame() async throws -> CameraFrame {
        try Task.checkCancellation()
        guard running else { throw IdentityCalibrationError.failed }
        return try await withCheckedThrowingContinuation { continuation in
            pendingFrames.append(continuation)
            frameRequestCount += 1
            let ready = frameRequestWaiters.filter {
                frameRequestCount >= $0.0
            }
            frameRequestWaiters.removeAll { frameRequestCount >= $0.0 }
            for (_, waiter) in ready { waiter.resume() }
        }
    }

    func waitForStart() async {
        if running { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func waitForFrameRequest(count: Int) async {
        if frameRequestCount >= count { return }
        await withCheckedContinuation {
            frameRequestWaiters.append((count, $0))
        }
    }

    func send(_ frame: CameraFrame) {
        guard !pendingFrames.isEmpty else { return }
        pendingFrames.removeFirst().resume(returning: frame)
    }
}

private struct FixedPresenceClock: PilotVisitorPresenceClock {
    func now() -> Duration { .zero }
}

private actor EnrollmentEmbeddingPipeline: IdentityCalibrationEmbeddingProducing {
    private var embeddings: [FaceEmbedding?]
    private(set) var requestCount = 0

    init(embeddings: [FaceEmbedding?]) {
        self.embeddings = embeddings
    }

    func embedding(for frame: CameraFrame) async throws -> FaceEmbedding? {
        requestCount += 1
        guard !embeddings.isEmpty else { throw IdentityCalibrationError.failed }
        return embeddings.removeFirst()
    }
}

private actor QualityGatedEnrollmentEmbeddingPipeline: IdentityCalibrationEmbeddingProducing {
    private var enrollmentEmbeddings: [FaceEmbedding?]
    private(set) var standardRequestCount = 0
    private(set) var enrollmentRequestCount = 0

    init(enrollmentEmbeddings: [FaceEmbedding?]) {
        self.enrollmentEmbeddings = enrollmentEmbeddings
    }

    func embedding(for frame: CameraFrame) async throws -> FaceEmbedding? {
        standardRequestCount += 1
        return nil
    }

    func enrollmentEmbedding(for frame: CameraFrame) async throws -> FaceEmbedding? {
        enrollmentRequestCount += 1
        guard !enrollmentEmbeddings.isEmpty else { throw IdentityCalibrationError.failed }
        return enrollmentEmbeddings.removeFirst()
    }
}

private actor SleepDurationRecorder {
    private(set) var durations: [Duration] = []

    func record(_ duration: Duration) {
        durations.append(duration)
    }
}

private func makeFrames(count: Int) throws -> [CameraFrame] {
    try (0..<count).map { marker in
        try CameraFrame(
            bytes: Data([UInt8(marker), 0, 0, 255]),
            width: 1,
            height: 1,
            bytesPerRow: 4,
            orientation: .upright
        )
    }
}

private func makeFrame(byte: UInt8) throws -> CameraFrame {
    try CameraFrame(
        bytes: Data([byte, 0, 0, 255]),
        width: 1,
        height: 1,
        bytesPerRow: 4,
        orientation: .upright
    )
}

private func makeEmbedding(axis: Int) throws -> FaceEmbedding {
    var components = Array(repeating: Float.zero, count: SFaceEmbeddingRecordCodec.componentCount)
    components[axis] = 1
    return try FaceEmbedding(
        modelVersion: SFaceEmbeddingRecordCodec.modelVersion,
        components: components
    )
}

private func makeBlendedEmbedding(
    axisA: Int,
    weightA: Float,
    axisB: Int,
    weightB: Float
) throws -> FaceEmbedding {
    var components = Array(repeating: Float.zero, count: SFaceEmbeddingRecordCodec.componentCount)
    components[axisA] = weightA
    components[axisB] = weightB
    return try FaceEmbedding(
        modelVersion: SFaceEmbeddingRecordCodec.modelVersion,
        components: components
    )
}

private func acceptsSendable<T: Sendable>(_ value: T) {
    _ = value
}

#endif
