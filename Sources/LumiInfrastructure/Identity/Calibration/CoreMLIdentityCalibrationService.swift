// Xcode 26 still imports Core ML without complete concurrency annotations.
// The shim is local: MLModel remains inside its existing actor-isolated
// inference adapters and never crosses the Application port.

@preconcurrency import CoreML
import Foundation
import LumiApplication
import LumiDomain

/// Internal camera boundary for the calibration service. The concrete source
/// owns the CameraCaptureAdapter stream and returns one owned frame per gate.
protocol IdentityCalibrationFrameSource: Sendable {
    func start() async throws
    func stop() async
    func nextFrame() async throws -> CameraFrame
    func nextLatestFrame() async throws -> CameraFrame
    func previewFrames() async -> AsyncStream<CameraFrame>
}

extension IdentityCalibrationFrameSource {
    func nextLatestFrame() async throws -> CameraFrame {
        try await nextFrame()
    }

    /// Compatibility default for existing DEBUG-only frame-source fakes. The
    /// stream is finished immediately and never starts a camera or worker.
    func previewFrames() async -> AsyncStream<CameraFrame> {
        AsyncStream { continuation in
            continuation.finish()
        }
    }
}

/// Narrow adapter seam so the concrete one-shot frame gate can be tested
/// without a native camera. The production adapter's stream is
/// `.bufferingNewest(1)`.
protocol IdentityCalibrationCameraAdapter: Sendable {
    func start() async throws -> AsyncStream<CameraFrame>
    func stop() async
}

/// Internal frame-to-embedding boundary. Core ML and Vision remain behind it.
protocol IdentityCalibrationEmbeddingProducing: Sendable {
    func embedding(for frame: CameraFrame) async throws -> FaceEmbedding?
    func enrollmentEmbedding(for frame: CameraFrame) async throws -> FaceEmbedding?
    func hasSingleFace(in frame: CameraFrame) async throws -> Bool
    func probePresenceFace(in frame: CameraFrame) async throws -> PresenceFaceProbeOutcome
}

extension IdentityCalibrationEmbeddingProducing {
    func enrollmentEmbedding(for frame: CameraFrame) async throws -> FaceEmbedding? {
        try await embedding(for: frame)
    }

    func hasSingleFace(in frame: CameraFrame) async throws -> Bool {
        try await embedding(for: frame) != nil
    }

    func probePresenceFace(in frame: CameraFrame) async throws -> PresenceFaceProbeOutcome {
        try await hasSingleFace(in: frame) ? .usableFace : .absent
    }
}

/// Internal typed store boundary used by the calibration service and fakes.
protocol IdentityCalibrationStore: Sendable {
    func save(
        memberID: MemberID,
        embedding: FaceEmbedding,
        createdAt: Date
    ) async throws

    func sFaceSamples() async throws -> [StoredFaceEmbeddingSample]

    func sFaceGallerySnapshot(
        reusing previous: RecognitionGallerySnapshot?
    ) async throws -> RecognitionGalleryRead

    func enrolledSFaceMemberCount() async throws -> Int

    func sFaceSamples(for memberID: MemberID) async throws -> [StoredFaceEmbeddingSample]

    func deleteRecords(for memberID: MemberID) async throws

    func deleteMemberIdentity(for memberID: MemberID) async throws

    func updateSpokenLabel(
        for memberID: MemberID,
        address: VoiceMemberAddress
    ) async throws

    func updateMemberProfile(
        for memberID: MemberID,
        address: VoiceMemberAddress,
        details: MemberProfileDetails
    ) async throws

    func localMemberProfiles() async throws -> [MemberMemoryProfile]
}

extension IdentityCalibrationStore {
    func deleteMemberIdentity(for memberID: MemberID) async throws {
        try await deleteRecords(for: memberID)
    }

    func updateSpokenLabel(
        for _: MemberID,
        address _: VoiceMemberAddress
    ) async throws {}

    func updateMemberProfile(
        for memberID: MemberID,
        address: VoiceMemberAddress,
        details _: MemberProfileDetails
    ) async throws {
        try await updateSpokenLabel(for: memberID, address: address)
    }
    func sFaceGallerySnapshot(
        reusing previous: RecognitionGallerySnapshot?
    ) async throws -> RecognitionGalleryRead {
        _ = previous
        return RecognitionGalleryRead(
            snapshot: RecognitionGallerySnapshot(
                samples: try await sFaceSamples(), revision: nil
            ),
            wasLoaded: true
        )
    }

    func enrolledSFaceMemberCount() async throws -> Int {
        Set(try await sFaceSamples().map(\.memberID)).count
    }

    /// Existing calibration test stores may omit the management projection;
    /// production SQLiteFaceEmbeddingStore overrides this with the real
    /// `local_member_profiles` query.
    func localMemberProfiles() async throws -> [MemberMemoryProfile] { [] }
}

/// Atomic persistence boundary for a completed conversational enrollment.
/// Pending embeddings remain owned by the service and never reach this store
/// until a valid spoken address is available.
protocol VisitorEnrollmentStore: Sendable {
    func commitVisitorEnrollment(
        memberID: MemberID,
        address: VoiceMemberAddress,
        consentedAt: Date,
        completedAt: Date,
        embeddings: [FaceEmbedding]
    ) async throws

    func mergeVisitorEnrollmentSamples(
        into existingMemberID: MemberID,
        fallbackAddress: VoiceMemberAddress,
        consentedAt: Date,
        completedAt: Date,
        embeddings: [FaceEmbedding],
        maxSamplesPerMember: Int
    ) async throws

    func address(for memberID: MemberID) async throws -> VoiceMemberAddress?
}

/// Composes one manually gated camera frame with the existing Vision/YuNet/
/// SFace pipeline and the evidence-only matcher.
///
/// This actor is an Application-port implementation. It never returns a
/// CameraFrame, FaceEmbedding, SDK object, `UnknownReason`, or production
/// recognition decision to its caller.
public actor CoreMLIdentityCalibrationService:
    IdentityCalibrationPort,
    IdentityEnrollmentSummaryPort,
    VisitorEnrollmentPort,
    VoiceMemberAddressRepository,
    MemberMemoryProfileDirectory,
    LocalMemberIdentityManagementPort
{
    /// Public diagnostic label tied to the actual embedding implementation.
    public static let validationModelIdentifier = SFaceCoreMLInference.modelVersion
    static let duplicateMergeSimilarityThreshold = 0.62
    static let duplicateMergeMinimumMargin = 0.12
    static let maxSamplesPerEnrolledMember = 6

    private let frameSource: any IdentityCalibrationFrameSource
    private let photoFrameSource: any IdentityCalibrationPhotoFrameSource
    private let embeddingPipeline: any IdentityCalibrationEmbeddingProducing
    private let store: any IdentityCalibrationStore
    private let visitorEnrollmentStore: (any VisitorEnrollmentStore)?
    private let enrollmentEvaluationFrameLimit: Int
    private let enrollmentSampleSpacing: Duration
    private let enrollmentSampleSleeper: @Sendable (Duration) async throws -> Void
    private let matcher = BruteForceCosineFaceMatcher()
    private let captureGate = IdentityCalibrationCaptureGate()
    private let cameraLeaseCoordinator: IdentityCalibrationCameraLeaseCoordinator
    private var manuallyHeldCameraLeases: [IdentityCalibrationCameraLeaseCoordinator.Lease] = []
    private var enrollmentGeneration: UInt64 = 0
    private var enrollmentInProgress = false
    private var pendingEnrollment: PendingVisitorEnrollment?
    private var activeVisitorReferenceEmbedding: FaceEmbedding?
    private var identityMutationObserver: (@Sendable (MemberID, BackupMutationKind) async -> Void)?

    /// Internal dependency injection keeps framework-free tests deterministic.
    init(
        frameSource: any IdentityCalibrationFrameSource,
        embeddingPipeline: any IdentityCalibrationEmbeddingProducing,
        store: any IdentityCalibrationStore,
        visitorEnrollmentStore: (any VisitorEnrollmentStore)? = nil,
        photoFrameSource: any IdentityCalibrationPhotoFrameSource =
            ImageIOIdentityCalibrationPhotoFrameDecoder(),
        enrollmentEvaluationFrameLimit: Int = 30,
        cameraStopGracePeriod: Duration = .zero,
        enrollmentSampleSpacing: Duration = .zero,
        enrollmentSampleSleeper: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.frameSource = frameSource
        self.photoFrameSource = photoFrameSource
        self.embeddingPipeline = embeddingPipeline
        self.store = store
        self.visitorEnrollmentStore = visitorEnrollmentStore
        self.enrollmentEvaluationFrameLimit = max(
            VisitorEnrollmentToolCallRouter.requiredSampleCount,
            enrollmentEvaluationFrameLimit
        )
        self.enrollmentSampleSpacing = enrollmentSampleSpacing
        self.enrollmentSampleSleeper = enrollmentSampleSleeper
        self.cameraLeaseCoordinator = IdentityCalibrationCameraLeaseCoordinator(
            frameSource: frameSource,
            stopGracePeriod: cameraStopGracePeriod
        )
    }

    public func setIdentityMutationObserver(
        _ observer: (@Sendable (MemberID, BackupMutationKind) async -> Void)?
    ) {
        self.identityMutationObserver = observer
    }

    public func begin(
        consentedAt: Date
    ) async throws -> VisitorEnrollmentBeginResult {
        guard
            pendingEnrollment == nil,
            !enrollmentInProgress,
            consentedAt.timeIntervalSinceReferenceDate.isFinite,
            visitorEnrollmentStore != nil
        else {
            throw IdentityCalibrationError.failed
        }

        enrollmentInProgress = true
        defer { enrollmentInProgress = false }
        enrollmentGeneration &+= 1
        let generation = enrollmentGeneration

        do {
            let result = try await withCameraLease {
                try await self.withEnrollmentCaptureSlot {
                    try Task.checkCancellation()

                    var embeddings: [FaceEmbedding] = []
                    embeddings.reserveCapacity(
                        VisitorEnrollmentToolCallRouter.requiredSampleCount
                    )
                    var evaluatedFrames = 0
                    while embeddings.count < VisitorEnrollmentToolCallRouter.requiredSampleCount,
                          evaluatedFrames < self.enrollmentEvaluationFrameLimit {
                        try self.ensureEnrollmentGeneration(generation)
                        evaluatedFrames += 1
                        if let embedding = try await self.captureEnrollmentEmbeddingWithoutGate() {
                            embeddings.append(embedding)
                            if embeddings.count < VisitorEnrollmentToolCallRouter.requiredSampleCount,
                               self.enrollmentSampleSpacing > .zero {
                                try self.ensureEnrollmentGeneration(generation)
                                try await self.enrollmentSampleSleeper(self.enrollmentSampleSpacing)
                            }
                        }
                        try self.ensureEnrollmentGeneration(generation)
                    }

                    guard embeddings.count == VisitorEnrollmentToolCallRouter.requiredSampleCount else {
                        return VisitorEnrollmentBeginResult.noUsableFace
                    }

                    self.pendingEnrollment = PendingVisitorEnrollment(
                        consentedAt: consentedAt,
                        embeddings: embeddings
                    )
                    return VisitorEnrollmentBeginResult.samplesCaptured(embeddings.count)
                }
            }
            try ensureEnrollmentGeneration(generation)
            return result
        } catch let cancellation as CancellationError {
            pendingEnrollment = nil
            throw cancellation
        } catch {
            pendingEnrollment = nil
            if Task.isCancelled || generation != enrollmentGeneration {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func complete(
        memberID: MemberID,
        address: VoiceMemberAddress,
        completedAt: Date
    ) async throws {
        guard
            let pendingEnrollment,
            let visitorEnrollmentStore,
            completedAt.timeIntervalSinceReferenceDate.isFinite,
            pendingEnrollment.embeddings.count
                == VisitorEnrollmentToolCallRouter.requiredSampleCount
        else {
            throw IdentityCalibrationError.failed
        }

        do {
            try Task.checkCancellation()
            let pendingCentroid = FaceEmbedding.normalizedCentroid(of: pendingEnrollment.embeddings)
            let persistedMemberID: MemberID
            if let existingMemberID = try await findDuplicateMemberID(for: pendingCentroid) {
                try Task.checkCancellation()
                try await visitorEnrollmentStore.mergeVisitorEnrollmentSamples(
                    into: existingMemberID,
                    fallbackAddress: address,
                    consentedAt: pendingEnrollment.consentedAt,
                    completedAt: completedAt,
                    embeddings: pendingEnrollment.embeddings,
                    maxSamplesPerMember: Self.maxSamplesPerEnrolledMember
                )
                persistedMemberID = existingMemberID
            } else {
                try Task.checkCancellation()
                try await visitorEnrollmentStore.commitVisitorEnrollment(
                    memberID: memberID,
                    address: address,
                    consentedAt: pendingEnrollment.consentedAt,
                    completedAt: completedAt,
                    embeddings: pendingEnrollment.embeddings
                )
                persistedMemberID = memberID
            }
            if let pendingCentroid {
                activeVisitorReferenceEmbedding = pendingCentroid
            }
            // A committed transaction wins a cancellation race. Clearing the
            // in-memory value prevents a caller from duplicating the write.
            self.pendingEnrollment = nil
            notifyIdentityMutation(for: persistedMemberID, kind: .upsert)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    private func findDuplicateMemberID(
        for pendingCentroid: FaceEmbedding?
    ) async throws -> MemberID? {
        guard let pendingCentroid else { return nil }
        let existingSamples = try await store.sFaceSamples()
        guard !existingSamples.isEmpty else { return nil }
        let evidence = try matcher.evidence(for: pendingCentroid, against: existingSamples)
        guard let best = evidence.bestCandidate,
              best.cosineSimilarity >= Self.duplicateMergeSimilarityThreshold else {
            return nil
        }
        if evidence.secondCandidate != nil,
           (evidence.margin ?? 0) < Self.duplicateMergeMinimumMargin {
            return nil
        }
        return best.memberID
    }

    public func cancel() async {
        enrollmentGeneration &+= 1
        pendingEnrollment = nil
    }

    public func address(for memberID: MemberID) async throws -> VoiceMemberAddress? {
        guard let visitorEnrollmentStore else {
            throw IdentityCalibrationError.failed
        }
        do {
            try Task.checkCancellation()
            let address = try await visitorEnrollmentStore.address(for: memberID)
            try Task.checkCancellation()
            return address
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    /// Returns only locally enrolled identity labels for the Debug-Live
    /// operator memory surface. No embeddings, consent timestamps, or raw
    /// SQLite rows cross this projection boundary.
    public func memberMemoryProfiles() async throws -> [MemberMemoryProfile] {
        do {
            try Task.checkCancellation()
            let profiles = try await store.localMemberProfiles()
            try Task.checkCancellation()
            return profiles
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func updateSpokenLabel(
        for memberID: MemberID,
        address: VoiceMemberAddress
    ) async throws {
        do {
            try Task.checkCancellation()
            try await store.updateSpokenLabel(for: memberID, address: address)
            notifyIdentityMutation(for: memberID, kind: .upsert)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func updateMemberProfile(
        for memberID: MemberID,
        address: VoiceMemberAddress,
        details: MemberProfileDetails
    ) async throws {
        do {
            try Task.checkCancellation()
            try await store.updateMemberProfile(
                for: memberID,
                address: address,
                details: details
            )
            notifyIdentityMutation(for: memberID, kind: .upsert)
        } catch SQLiteFaceEmbeddingStoreError.duplicateMemberNumber {
            throw LocalMemberIdentityManagementError.duplicateMemberNumber
        } catch let error as LocalMemberIdentityManagementError {
            throw error
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func deleteEnrolledMember(for memberID: MemberID) async throws {
        do {
            try Task.checkCancellation()
            try await store.deleteMemberIdentity(for: memberID)
            notifyIdentityMutation(for: memberID, kind: .delete)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func enrolledMemberCount() async throws -> Int {
        do {
            try Task.checkCancellation()
            let count = try await store.enrolledSFaceMemberCount()
            try Task.checkCancellation()
            return count
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func startCamera() async throws {
        var lease: IdentityCalibrationCameraLeaseCoordinator.Lease?
        do {
            try Task.checkCancellation()
            let acquiredLease = try await cameraLeaseCoordinator.acquire()
            lease = acquiredLease
            try Task.checkCancellation()
            manuallyHeldCameraLeases.append(acquiredLease)
        } catch let cancellation as CancellationError {
            if let lease {
                await cameraLeaseCoordinator.release(lease)
            }
            throw cancellation
        } catch {
            if Task.isCancelled {
                if let lease {
                    await cameraLeaseCoordinator.release(lease)
                }
                throw CancellationError()
            }
            if let lease {
                await cameraLeaseCoordinator.release(lease)
            }
            switch error as? CameraCaptureAdapterError {
            case .permissionDenied, .permissionRestricted:
                throw IdentityCalibrationError.cameraPermissionDenied
            default:
                throw IdentityCalibrationError.failed
            }
        }
    }

    public func stopCamera() async {
        guard let lease = manuallyHeldCameraLeases.popLast() else { return }
        await cameraLeaseCoordinator.release(lease)
    }

    /// Maps the current camera generation's transient BGRA frames into the
    /// Application value. The bridge is bounded and has no Vision/Core ML
    /// work; canceling the returned stream cancels the bridge task.
    public func previewFrames() async -> AsyncStream<IdentityCalibrationPreviewFrame> {
        let sourceStream = await frameSource.previewFrames()
        let pair = AsyncStream<IdentityCalibrationPreviewFrame>.makeStream(
            of: IdentityCalibrationPreviewFrame.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let bridge = Task {
            for await frame in sourceStream {
                if Task.isCancelled { break }
                _ = pair.continuation.yield(Self.makePreview(from: frame))
            }
            pair.continuation.finish()
        }
        pair.continuation.onTermination = { @Sendable _ in
            bridge.cancel()
        }
        return pair.stream
    }

    public func captureEnrollmentSample(
        for temporaryMemberID: MemberID,
        at createdAt: Date
    ) async throws -> IdentityCalibrationCaptureResult {
        do {
            try Task.checkCancellation()
            guard createdAt.timeIntervalSinceReferenceDate.isFinite else {
                throw IdentityCalibrationError.failed
            }

            guard let embedding = try await captureEmbedding() else {
                try Task.checkCancellation()
                return .noUsableFace
            }
            try Task.checkCancellation()

            try await store.save(
                memberID: temporaryMemberID,
                embedding: embedding,
                createdAt: createdAt
            )
            notifyIdentityMutation(for: temporaryMemberID, kind: .upsert)
            // Deliberately no post-save cancellation check. A non-cooperative
            // store may have committed; report the side-effect success rather
            // than making a retry look safe.
            return .stored
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func captureEnrollmentPhoto(
        for temporaryMemberID: MemberID,
        from imageURL: URL,
        at createdAt: Date
    ) async throws -> IdentityCalibrationCaptureResult {
        do {
            try Task.checkCancellation()
            guard createdAt.timeIntervalSinceReferenceDate.isFinite else {
                throw IdentityCalibrationError.failed
            }

            guard let embedding = try await captureEmbedding(from: imageURL) else {
                try Task.checkCancellation()
                return .noUsableFace
            }
            try Task.checkCancellation()

            try await store.save(
                memberID: temporaryMemberID,
                embedding: embedding,
                createdAt: createdAt
            )
            // A committed write wins a cancellation race, matching camera
            // enrollment semantics and avoiding a misleading retry signal.
            return .stored
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func captureEnrollmentPhoto(
        for temporaryMemberID: MemberID,
        from photo: IdentityCalibrationPhoto,
        at createdAt: Date
    ) async throws -> IdentityCalibrationCaptureResult {
        do {
            try Task.checkCancellation()
            guard createdAt.timeIntervalSinceReferenceDate.isFinite else {
                throw IdentityCalibrationError.failed
            }

            guard let embedding = try await captureEmbedding(from: photo) else {
                try Task.checkCancellation()
                return .noUsableFace
            }
            try Task.checkCancellation()

            try await store.save(
                memberID: temporaryMemberID,
                embedding: embedding,
                createdAt: createdAt
            )
            return .stored
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func captureReturnVisit() async throws -> IdentityCalibrationReturnResult {
        do {
            try Task.checkCancellation()
            let preferLatestFrame = RecognitionGallerySequenceTrace.context != nil
            guard let embedding = try await captureEmbedding(
                preferLatestFrame: preferLatestFrame
            ) else {
                try Task.checkCancellation()
                return .noUsableFace
            }
            activeVisitorReferenceEmbedding = embedding
            try Task.checkCancellation()

            let galleryStarted = ContinuousClock.now
            let samples: [StoredFaceEmbeddingSample]
            if let sequence = RecognitionGallerySequenceTrace.context {
                let read = try await store.sFaceGallerySnapshot(
                    reusing: sequence.snapshot()
                )
                sequence.update(read.snapshot)
                samples = read.snapshot.samples
                if read.wasLoaded {
                    RecognitionTimingDiagnostics.record(
                        .galleryLoading,
                        galleryStarted.duration(to: .now)
                    )
                }
            } else {
                samples = try await store.sFaceSamples()
                RecognitionTimingDiagnostics.record(
                    .galleryLoading,
                    galleryStarted.duration(to: .now)
                )
            }
            RecognitionTimingTrace.context?.recordGallerySamples(samples.count)
            try Task.checkCancellation()
            let matchingStarted = ContinuousClock.now
            let evidence = try matcher.evidence(
                for: embedding,
                against: samples,
                trackingMemberID:
                    RecognitionObservationTrace.context?.groundTruthMemberID,
                includeSampleSimilarities:
                    RecognitionObservationTrace.context?.groundTruthMemberID != nil
            )
            RecognitionObservationTrace.context?.recordTrackedSimilarity(
                evidence.trackedSimilarity
            )
            if !evidence.sampleSimilarities.isEmpty {
                RecognitionObservationTrace.context?.recordSampleSimilarities(
                    evidence.sampleSimilarities
                )
            }
            RecognitionTimingDiagnostics.record(
                .candidateMatching,
                matchingStarted.duration(to: .now)
            )
            try Task.checkCancellation()

            return .measured(IdentityCalibrationEvidence(
                gallerySampleCount: samples.count,
                top1: Self.makeCandidate(from: evidence.bestCandidate),
                top2: Self.makeCandidate(from: evidence.secondCandidate)
            ))
        } catch IdentityCalibrationError.stalled {
            throw IdentityCalibrationError.stalled
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    /// Presence needs only a fresh single face via lightweight Vision detection
    /// (and optional on-device mask check). It avoids YuNet, alignment, SFace
    /// embedding, SQLite gallery reads, and cosine ranking.
    public func captureUsableFace() async throws -> Bool {
        try await capturePresenceFaceStatus() == .usableFace
    }

    public func capturePresenceFaceStatus() async throws -> PresenceFaceProbeOutcome {
        do {
            try Task.checkCancellation()
            let outcome = try await capturePresenceFaceOutcome()
            try Task.checkCancellation()
            return outcome
        } catch IdentityCalibrationError.stalled {
            throw IdentityCalibrationError.stalled
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch IdentityCalibrationCaptureError.busy {
            // Presence owns no semantic side effect. A regular diagnostic
            // capture that is already in flight is simply an absent sample;
            // the monitor will retry without tearing down its camera lease.
            return .absent
        } catch SFaceFrameEmbeddingPipelineError.failed {
            // Presence is a continuous fresh-frame probe. One frame that
            // Vision/YuNet/alignment/SFace cannot process is equivalent to no
            // usable face for this probe; the monitor keeps the camera lease
            // and waits for the next frame. Calibration and identity capture
            // keep their existing fail-closed behavior.
            try Task.checkCancellation()
            return .absent
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            return .absent
        }
    }

    /// Compares one fresh single-face embedding against the active visit's
    /// ephemeral in-memory reference embedding without reading the enrollment
    /// gallery or persisting any biometric data.
    public func probeActiveVisitorIdentity(
        differentPersonThreshold: Double
    ) async throws -> VisitorIdentityProbeResult {
        try Task.checkCancellation()
        guard let referenceEmbedding = activeVisitorReferenceEmbedding else {
            return try await captureUsableFace() ? .samePerson : .noUsableFace
        }
        do {
            guard let embedding = try await capturePresenceEmbedding() else {
                try Task.checkCancellation()
                return .noUsableFace
            }
            try Task.checkCancellation()
            guard let similarity = embedding.cosineSimilarity(with: referenceEmbedding) else {
                return .samePerson
            }
            return similarity < differentPersonThreshold ? .differentPerson : .samePerson
        } catch IdentityCalibrationError.stalled {
            throw IdentityCalibrationError.stalled
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch IdentityCalibrationCaptureError.busy {
            return .noUsableFace
        } catch SFaceFrameEmbeddingPipelineError.failed {
            try Task.checkCancellation()
            return .noUsableFace
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            return .noUsableFace
        }
    }

    /// Discards the active visit's in-memory reference embedding.
    public func clearActiveVisitorReference() async {
        activeVisitorReferenceEmbedding = nil
    }

    public func captureReturnVisitPhoto(
        from imageURL: URL
    ) async throws -> IdentityCalibrationReturnResult {
        do {
            try Task.checkCancellation()
            guard let embedding = try await captureEmbedding(from: imageURL) else {
                try Task.checkCancellation()
                return .noUsableFace
            }
            try Task.checkCancellation()

            let samples = try await store.sFaceSamples()
            try Task.checkCancellation()
            let evidence = try matcher.evidence(
                for: embedding,
                against: samples
            )
            try Task.checkCancellation()

            return .measured(IdentityCalibrationEvidence(
                gallerySampleCount: samples.count,
                top1: Self.makeCandidate(from: evidence.bestCandidate),
                top2: Self.makeCandidate(from: evidence.secondCandidate)
            ))
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func captureReturnVisitPhoto(
        from photo: IdentityCalibrationPhoto
    ) async throws -> IdentityCalibrationReturnResult {
        do {
            try Task.checkCancellation()
            guard let embedding = try await captureEmbedding(from: photo) else {
                try Task.checkCancellation()
                return .noUsableFace
            }
            try Task.checkCancellation()

            let samples = try await store.sFaceSamples()
            try Task.checkCancellation()
            let evidence = try matcher.evidence(
                for: embedding,
                against: samples
            )
            try Task.checkCancellation()

            return .measured(IdentityCalibrationEvidence(
                gallerySampleCount: samples.count,
                top1: Self.makeCandidate(from: evidence.bestCandidate),
                top2: Self.makeCandidate(from: evidence.secondCandidate)
            ))
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func sampleCount(for temporaryMemberID: MemberID) async throws -> Int {
        do {
            try Task.checkCancellation()
            let samples = try await store.sFaceSamples(for: temporaryMemberID)
            try Task.checkCancellation()
            return samples.count
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    public func reset(for temporaryMemberID: MemberID) async throws {
        do {
            try Task.checkCancellation()
            try await store.deleteRecords(for: temporaryMemberID)
            notifyIdentityMutation(for: temporaryMemberID, kind: .delete)
            // Deletion is an explicit side effect; do not turn a committed
            // reset into a retry signal with a post-delete cancellation check.
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    private func captureEmbedding(
        preferLatestFrame: Bool = false
    ) async throws -> FaceEmbedding? {
        try await withCaptureSlot {
            try await self.captureEmbeddingWithoutGate(
                preferLatestFrame: preferLatestFrame
            )
        }
    }

    private func capturePresenceFaceOutcome() async throws -> PresenceFaceProbeOutcome {
        try await withPresenceCaptureSlot {
            let frameStarted = ContinuousClock.now
            let frame = try await self.frameSource.nextLatestFrame()
            RecognitionTimingDiagnostics.record(
                .frameAvailability,
                frameStarted.duration(to: .now)
            )
            try Task.checkCancellation()
            return try await self.embeddingPipeline.probePresenceFace(in: frame)
        }
    }

    private func capturePresenceEmbedding() async throws -> FaceEmbedding? {
        try await withPresenceCaptureSlot {
            let frameStarted = ContinuousClock.now
            let frame = try await self.frameSource.nextLatestFrame()
            RecognitionTimingDiagnostics.record(
                .frameAvailability,
                frameStarted.duration(to: .now)
            )
            try Task.checkCancellation()
            return try await self.embeddingPipeline.embedding(for: frame)
        }
    }

    private func captureEmbeddingWithoutGate(
        preferLatestFrame: Bool = false
    ) async throws -> FaceEmbedding? {
        let frameStarted = ContinuousClock.now
        let frame = preferLatestFrame
            ? try await self.frameSource.nextLatestFrame()
            : try await self.frameSource.nextFrame()
        RecognitionTimingDiagnostics.record(
            .frameAvailability,
            frameStarted.duration(to: .now)
        )
        try Task.checkCancellation()
        return try await self.embeddingPipeline.embedding(for: frame)
    }

    private func captureEnrollmentEmbeddingWithoutGate() async throws -> FaceEmbedding? {
        let frameStarted = ContinuousClock.now
        let frame = try await self.frameSource.nextLatestFrame()
        RecognitionTimingDiagnostics.record(
            .frameAvailability,
            frameStarted.duration(to: .now)
        )
        try Task.checkCancellation()
        return try await self.embeddingPipeline.enrollmentEmbedding(for: frame)
    }

    private func ensureEnrollmentGeneration(_ generation: UInt64) throws {
        guard generation == enrollmentGeneration, !Task.isCancelled else {
            throw CancellationError()
        }
    }

    private func notifyIdentityMutation(for memberID: MemberID, kind: BackupMutationKind) {
        guard let observer = identityMutationObserver else { return }
        Task {
            await observer(memberID, kind)
        }
    }

    private func captureEmbedding(from imageURL: URL) async throws -> FaceEmbedding? {
        try await withCaptureSlot {
            let frame = try await self.photoFrameSource.frame(from: imageURL)
            try Task.checkCancellation()
            return try await self.embeddingPipeline.embedding(for: frame)
        }
    }

    private func captureEmbedding(
        from photo: IdentityCalibrationPhoto
    ) async throws -> FaceEmbedding? {
        try await withCaptureSlot {
            let frame = try await self.photoFrameSource.frame(from: photo)
            try Task.checkCancellation()
            return try await self.embeddingPipeline.embedding(for: frame)
        }
    }

    private func withCaptureSlot<T: Sendable>(
        _ operation: @escaping () async throws -> T
    ) async throws -> T {
        guard let permit = await captureGate.tryAcquire() else {
            throw IdentityCalibrationCaptureError.busy
        }
        do {
            let result = try await operation()
            await captureGate.release(permit)
            return result
        } catch {
            await captureGate.release(permit)
            throw error
        }
    }

    private func withPresenceCaptureSlot<T: Sendable>(
        _ operation: @escaping () async throws -> T
    ) async throws -> T {
        let permit = try await captureGate.acquirePresence()
        do {
            let result = try await operation()
            await captureGate.release(permit)
            return result
        } catch {
            await captureGate.release(permit)
            throw error
        }
    }

    private func withEnrollmentCaptureSlot<T: Sendable>(
        _ operation: @escaping () async throws -> T
    ) async throws -> T {
        let permit = try await captureGate.acquireEnrollment()
        do {
            let result = try await operation()
            await captureGate.release(permit)
            return result
        } catch {
            await captureGate.release(permit)
            throw error
        }
    }

    private func withCameraLease<T: Sendable>(
        _ operation: @escaping () async throws -> T
    ) async throws -> T {
        let lease = try await cameraLeaseCoordinator.acquire()
        do {
            let result = try await operation()
            await cameraLeaseCoordinator.release(lease)
            return result
        } catch {
            await cameraLeaseCoordinator.release(lease)
            throw error
        }
    }

    private static func makeCandidate(
        from candidate: FaceMatchCandidate?
    ) -> IdentityCalibrationCandidate? {
        guard let candidate else { return nil }
        return IdentityCalibrationCandidate(
            memberID: candidate.memberID,
            cosineSimilarity: candidate.cosineSimilarity
        )
    }

    private static func makePreview(
        from frame: CameraFrame
    ) -> IdentityCalibrationPreviewFrame {
        IdentityCalibrationPreviewFrame(
            bgraBytes: frame.bytes,
            width: frame.width,
            height: frame.height,
            bytesPerRow: frame.bytesPerRow
        )
    }
}

private enum IdentityCalibrationCaptureError: Error {
    case busy
}

/// Coordinates ownership of the shared camera stream. The start task is a
/// single-flight operation: concurrent leases await the same underlying
/// `frameSource.start()` and only the final lease releases the stream.
private actor IdentityCalibrationCameraLeaseCoordinator {
    struct Lease: Hashable, Sendable {
        fileprivate let id: UInt64
    }

    private struct StopOperation: Sendable {
        let generation: UInt64
        let task: Task<Void, Never>
    }

    private let frameSource: any IdentityCalibrationFrameSource
    private let stopGracePeriod: Duration
    private var activeLeaseIDs: Set<UInt64> = []
    private var pendingAcquireCount = 0
    private var nextLeaseID: UInt64 = 0
    private var startTask: Task<Void, Error>?
    private var cameraRunning = false
    private var nextStopGeneration: UInt64 = 0
    private var stopOperation: StopOperation?
    private var graceStopGeneration: UInt64 = 0
    private var graceStopTask: Task<Void, Never>?

    init(
        frameSource: any IdentityCalibrationFrameSource,
        stopGracePeriod: Duration = .zero
    ) {
        self.frameSource = frameSource
        self.stopGracePeriod = stopGracePeriod
    }

    func acquire() async throws -> Lease {
        try Task.checkCancellation()

        if let graceStopTask {
            graceStopGeneration &+= 1
            graceStopTask.cancel()
            self.graceStopTask = nil
        }

        if let stopOperation {
            await stopOperation.task.value
            clearStopOperation(generation: stopOperation.generation)
        }
        try Task.checkCancellation()

        pendingAcquireCount += 1

        let taskToAwait: Task<Void, Error>?
        if !cameraRunning && activeLeaseIDs.isEmpty {
            if let startTask {
                taskToAwait = startTask
            } else {
                let frameSource = frameSource
                let task = Task<Void, Error> {
                    try await frameSource.start()
                }
                startTask = task
                taskToAwait = task
            }
        } else {
            taskToAwait = nil
        }

        do {
            if let taskToAwait {
                try await taskToAwait.value
                try Task.checkCancellation()
                startTask = nil
                cameraRunning = true
            }

            pendingAcquireCount -= 1
            nextLeaseID &+= 1
            let lease = Lease(id: nextLeaseID)
            activeLeaseIDs.insert(lease.id)
            return lease
        } catch {
            pendingAcquireCount -= 1
            if pendingAcquireCount == 0, activeLeaseIDs.isEmpty {
                let taskToCancel = startTask
                startTask = nil
                taskToCancel?.cancel()
                await stopCameraStream()
            }
            throw error
        }
    }

    func release(_ lease: Lease) async {
        guard activeLeaseIDs.remove(lease.id) != nil else { return }
        guard activeLeaseIDs.isEmpty, pendingAcquireCount == 0, startTask == nil else {
            return
        }
        if stopGracePeriod > .zero {
            scheduleGracePeriodStop()
            return
        }
        await stopCameraStream()
    }

    private func scheduleGracePeriodStop() {
        graceStopTask?.cancel()
        graceStopGeneration &+= 1
        let generation = graceStopGeneration
        let delay = stopGracePeriod
        graceStopTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.finishGracePeriodStop(generation: generation)
        }
    }

    private func finishGracePeriodStop(generation: UInt64) async {
        guard graceStopGeneration == generation else { return }
        graceStopTask = nil
        guard activeLeaseIDs.isEmpty, pendingAcquireCount == 0, startTask == nil, cameraRunning else {
            return
        }
        await stopCameraStream()
    }

    private func stopCameraStream() async {
        graceStopTask?.cancel()
        graceStopTask = nil
        if let stopOperation {
            await stopOperation.task.value
            clearStopOperation(generation: stopOperation.generation)
            return
        }

        cameraRunning = false
        let frameSource = frameSource
        nextStopGeneration &+= 1
        let generation = nextStopGeneration
        let task = Task<Void, Never> {
            await frameSource.stop()
        }
        stopOperation = StopOperation(generation: generation, task: task)
        await task.value
        clearStopOperation(generation: generation)
    }

    private func clearStopOperation(generation: UInt64) {
        guard stopOperation?.generation == generation else { return }
        stopOperation = nil
    }
}

/// Serializes fresh-frame and embedding work while allowing a long-running
/// presence monitor to share the same camera service with enrollment or
/// recognition. Regular diagnostic captures fail closed when occupied, while
/// presence waits and enrollment receives priority over queued presence work.
private actor IdentityCalibrationCaptureGate {
    struct Permit: Sendable {}

    private enum WaiterKind: Equatable {
        case enrollment
        case presence
    }

    private struct Waiter {
        let id: UInt64
        let kind: WaiterKind
        let continuation: CheckedContinuation<Permit, Error>
    }

    private var held = false
    private var nextWaiterID: UInt64 = 0
    private var waiters: [Waiter] = []
    private var enrollmentWaiterID: UInt64?

    func tryAcquire() -> Permit? {
        guard !held, waiters.isEmpty, enrollmentWaiterID == nil else {
            return nil
        }
        held = true
        return Permit()
    }

    func acquirePresence() async throws -> Permit {
        try await acquire(kind: .presence)
    }

    func acquireEnrollment() async throws -> Permit {
        guard enrollmentWaiterID == nil else {
            throw IdentityCalibrationError.failed
        }
        return try await acquire(kind: .enrollment)
    }

    func release(_: Permit) {
        if let index = waiters.firstIndex(where: { $0.kind == .enrollment }) {
            let waiter = waiters.remove(at: index)
            enrollmentWaiterID = nil
            waiter.continuation.resume(returning: Permit())
            return
        }

        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            waiter.continuation.resume(returning: Permit())
            return
        }

        held = false
    }

    private func acquire(kind: WaiterKind) async throws -> Permit {
        if !held, waiters.isEmpty, enrollmentWaiterID == nil {
            held = true
            return Permit()
        }

        nextWaiterID &+= 1
        let waiterID = nextWaiterID
        if kind == .enrollment {
            enrollmentWaiterID = waiterID
        }

        var receivedPermit = false
        do {
            let permit = try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Permit, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        waiters.append(Waiter(
                            id: waiterID,
                            kind: kind,
                            continuation: continuation
                        ))
                    }
                }
            }, onCancel: {
                Task { [weak self] in
                    await self?.cancel(waiterID: waiterID)
                }
            })
            receivedPermit = true
            try Task.checkCancellation()
            return permit
        } catch {
            if receivedPermit {
                release(Permit())
            } else {
                cancel(waiterID: waiterID)
            }
            throw error
        }
    }

    private func cancel(waiterID: UInt64) {
        if let index = waiters.firstIndex(where: { $0.id == waiterID }) {
            let waiter = waiters.remove(at: index)
            if waiter.kind == .enrollment {
                enrollmentWaiterID = nil
            }
            waiter.continuation.resume(throwing: CancellationError())
            return
        }

        // Cancellation can happen before the continuation is appended.
        if enrollmentWaiterID == waiterID {
            enrollmentWaiterID = nil
        }
    }
}

private struct PendingVisitorEnrollment: Sendable {
    let consentedAt: Date
    let embeddings: [FaceEmbedding]
}

/// Loads the two exact 40A compiled model resources and builds the concrete
/// calibration graph. The default Core ML configuration is intentional for
/// this DEBUG diagnostic; it is not a production compute-unit policy.
public enum CoreMLIdentityCalibrationFactory {
    public static func load(
        sFaceModelURL: URL,
        yuNetModelURL: URL,
        faceMaskModelURL: URL? = nil,
        databaseURL: URL,
        cameraStopGracePeriod: Duration = .zero
    ) async throws -> CoreMLIdentityCalibrationService {
        try await load(
            sFaceModelURL: sFaceModelURL,
            yuNetModelURL: yuNetModelURL,
            faceMaskModelURL: faceMaskModelURL,
            databaseURL: databaseURL,
            cameraStopGracePeriod: cameraStopGracePeriod,
            diagnosticSink: IdentityDiagnostics.record
        )
    }

    static func load(
        sFaceModelURL: URL,
        yuNetModelURL: URL,
        faceMaskModelURL: URL? = nil,
        databaseURL: URL,
        cameraStopGracePeriod: Duration = .zero,
        diagnosticSink: @escaping IdentityDiagnosticSink
    ) async throws -> CoreMLIdentityCalibrationService {
        do {
            try Task.checkCancellation()
            diagnosticSink(.identityFactoryLoadStarted)
            guard isCompiledModelURL(
                sFaceModelURL,
                expectedName: "AdaFaceIR18"
            ), isCompiledModelURL(
                yuNetModelURL,
                expectedName: "YuNet"
            ) else {
                diagnosticSink(.identityFactoryFailedInvalidModelResources)
                throw IdentityCalibrationError.failed
            }

            let sFaceConfiguration = MLModelConfiguration()
            let yuNetConfiguration = MLModelConfiguration()
            async let loadedSFaceModel = MLModel.load(
                contentsOf: sFaceModelURL,
                configuration: sFaceConfiguration
            )
            async let loadedYuNetModel = MLModel.load(
                contentsOf: yuNetModelURL,
                configuration: yuNetConfiguration
            )

            let sFaceModel: MLModel
            do {
                sFaceModel = try await loadedSFaceModel
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                if Task.isCancelled { throw CancellationError() }
                diagnosticSink(.identityFactoryFailedSFaceModelLoad)
                throw error
            }
            try Task.checkCancellation()
            let yuNetModel: MLModel
            do {
                yuNetModel = try await loadedYuNetModel
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                if Task.isCancelled { throw CancellationError() }
                diagnosticSink(.identityFactoryFailedYuNetModelLoad)
                throw error
            }
            try Task.checkCancellation()

            let sFaceInference: SFaceCoreMLInference
            do {
                sFaceInference = try SFaceCoreMLInference(model: sFaceModel)
            } catch {
                diagnosticSink(.identityFactoryFailedSFaceConfiguration)
                throw error
            }
            let yuNetInference: YuNetCoreMLRawInference
            let postprocessor: YuNetPostprocessor
            do {
                yuNetInference = try YuNetCoreMLRawInference(model: yuNetModel)
                postprocessor = try YuNetPostprocessor(
                    configuration: .validationDefault
                )
            } catch {
                diagnosticSink(.identityFactoryFailedYuNetConfiguration)
                throw error
            }
            let yuNetCandidates = YuNetFaceCandidatePipeline(
                inference: yuNetInference,
                postprocessor: postprocessor
            )
            let faceMaskClassifier: FaceMaskCoreMLClassifier?
            if let faceMaskModelURL,
               isCompiledModelURL(faceMaskModelURL, expectedName: "FaceMask"),
               let faceMaskModel = try? await MLModel.load(
                   contentsOf: faceMaskModelURL,
                   configuration: MLModelConfiguration()
               ) {
                faceMaskClassifier = try? FaceMaskCoreMLClassifier(model: faceMaskModel)
            } else {
                faceMaskClassifier = nil
            }
            try Task.checkCancellation()
            let embeddingPipeline = SFaceFrameEmbeddingPipeline(
                visionDetector: VisionFaceDetector(),
                yuNetDetector: yuNetCandidates,
                sFaceInference: sFaceInference,
                faceMaskClassifier: faceMaskClassifier
            )

#if canImport(SQLite3)
            let store: SQLiteFaceEmbeddingStore
            do {
                store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
            } catch {
                diagnosticSink(.identityFactoryFailedDatabase)
                throw error
            }
#if os(iOS)
            let permission = AVFoundationCameraPermissionClient()
#else
            let permission = AVFoundationCameraPermissionClient(
                statusReader: { .denied },
                accessRequester: { completion in completion(false) }
            )
#endif
            let cameraAdapter = CameraCaptureAdapter(
                permission: permission,
                backend: AVFoundationCameraCaptureBackend()
            )
            let frameSource = IdentityCalibrationCameraFrameSource(
                adapter: cameraAdapter
            )
            let service = CoreMLIdentityCalibrationService(
                frameSource: frameSource,
                embeddingPipeline: embeddingPipeline,
                store: store,
                visitorEnrollmentStore: store,
                enrollmentEvaluationFrameLimit: 45,
                cameraStopGracePeriod: cameraStopGracePeriod,
                enrollmentSampleSpacing: .milliseconds(350)
            )
            diagnosticSink(.identityFactoryLoadSucceeded)
            return service
#else
            diagnosticSink(.identityFactoryFailedDatabase)
            throw IdentityCalibrationError.failed
#endif
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw IdentityCalibrationError.failed
        }
    }

    static func isCompiledModelURL(
        _ url: URL,
        expectedName: String
    ) -> Bool {
        url.isFileURL
            && url.lastPathComponent == "\(expectedName).mlmodelc"
            && url.pathExtension == "mlmodelc"
            && FileManager.default.fileExists(atPath: url.path)
    }
}

#if canImport(SQLite3)
extension SQLiteFaceEmbeddingStore: IdentityCalibrationStore {}
extension SQLiteFaceEmbeddingStore: VisitorEnrollmentStore {}
#endif

extension SFaceFrameEmbeddingPipeline: IdentityCalibrationEmbeddingProducing {}
extension CameraCaptureAdapter: IdentityCalibrationCameraAdapter {}
