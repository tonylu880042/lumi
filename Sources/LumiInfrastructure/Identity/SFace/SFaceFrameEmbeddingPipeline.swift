import Foundation
import LumiDomain

/// Stable, payload-free failure for the frame-to-embedding composition.
enum SFaceFrameEmbeddingPipelineError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case failed

    var description: String {
        "SFace frame embedding pipeline failed."
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .enum)
    }
}

/// Narrow asynchronous Vision rectangle boundary used by the composition.
protocol VisionFaceDetecting: Sendable {
    func detect(frame: CameraFrame) async throws -> [DetectedFace]
}

/// Narrow asynchronous YuNet candidate boundary used by the composition.
protocol YuNetFaceCandidateDetecting: Sendable {
    func detect(frame: CameraFrame) async throws -> [DetectedFace]
}

/// Narrow asynchronous SFace embedding boundary used by the composition.
protocol SFaceEmbeddingInferring: Sendable {
    func embedding(for face: SFaceAlignedFace) async throws -> FaceEmbedding
}

/// Composes Vision target selection, YuNet candidate pairing, SFace alignment,
/// and embedding inference for one owned camera frame.
///
/// Vision remains authoritative for the frame-level face rectangle and
/// confidence. This type only returns an embedding when Vision produced one
/// face and exactly one YuNet candidate could be paired with it; it performs no
/// identity selection, matching, thresholding, enrollment, or persistence.
struct SFaceFrameEmbeddingPipeline: Sendable {
    private let visionDetector: any VisionFaceDetecting
    private let yuNetDetector: any YuNetFaceCandidateDetecting
    private let sFaceInference: any SFaceEmbeddingInferring
    private let diagnosticSink: IdentityDiagnosticSink
    private let timingSink: RecognitionStageTimingSink
    private let targetSelector = FaceTargetSelector()
    private let pairer = VisionYuNetCandidatePairer()
    private let cropper = SFaceAlignmentCropper()

    init(
        visionDetector: any VisionFaceDetecting,
        yuNetDetector: any YuNetFaceCandidateDetecting,
        sFaceInference: any SFaceEmbeddingInferring,
        diagnosticSink: @escaping IdentityDiagnosticSink =
            IdentityDiagnostics.record,
        timingSink: @escaping RecognitionStageTimingSink =
            RecognitionTimingDiagnostics.record
    ) {
        self.visionDetector = visionDetector
        self.yuNetDetector = yuNetDetector
        self.sFaceInference = sFaceInference
        self.diagnosticSink = diagnosticSink
        self.timingSink = timingSink
    }

    /// Lightweight presence check: runs Vision face-rectangle detection only
    /// and skips YuNet, alignment, and SFace embedding inference.
    func hasSingleFace(in frame: CameraFrame) async throws -> Bool {
        try Task.checkCancellation()

        let visionFaces = try await runStage(
            failure: .framePipelineFailedVision,
            timingStage: .faceDetection
        ) {
            try await visionDetector.detect(frame: frame)
        }
        try Task.checkCancellation()
        return targetSelector.select(from: visionFaces) != nil
    }

    /// Returns one normalized embedding only for a unique, pairable face.
    ///
    /// A zero or multi-face Vision result, a zero or multi-candidate YuNet
    /// result, or a failed strict pair is an intentional `nil`: there is no
    /// unique pairable target. Stage failures are redacted as `.failed`.
    /// Cancellation is preserved exactly and wins a generic failure race.
    func embedding(for frame: CameraFrame) async throws -> FaceEmbedding? {
        try Task.checkCancellation()

        let visionFaces = try await runStage(
            failure: .framePipelineFailedVision,
            timingStage: .faceDetection
        ) {
            try await visionDetector.detect(frame: frame)
        }
        try Task.checkCancellation()
        guard let visionTarget = targetSelector.select(from: visionFaces)
        else {
            try Task.checkCancellation()
            return nil
        }
        RecognitionTimingTrace.context?.markFaceDetected()
        if let capture = RecognitionObservationTrace.context,
           let bounds = try? NormalizedFaceBounds(
               x: visionTarget.boundingBox.x,
               y: visionTarget.boundingBox.y,
               width: visionTarget.boundingBox.width,
               height: visionTarget.boundingBox.height
           ),
           let input = try? FaceQualityInput(
               bounds: bounds,
               frameWidth: frame.width,
               frameHeight: frame.height,
               detectionConfidence: visionTarget.confidence,
               yawRadians: visionTarget.pose?.yawRadians,
               rollRadians: visionTarget.pose?.rollRadians
           ) {
            capture.record(input)
        }

        let yuNetCandidates = try await runStage(
            failure: .framePipelineFailedYuNet,
            timingStage: .yuNetCandidates
        ) {
            try await yuNetDetector.detect(frame: frame)
        }
        try Task.checkCancellation()

        guard let pairedFace = pairer.pair(
            visionFaces: [visionTarget],
            yuNetCandidates: yuNetCandidates
        ), let landmarks = pairedFace.alignmentLandmarks else {
            try Task.checkCancellation()
            return nil
        }

        try Task.checkCancellation()
        let alignedFace = try await runStage(
            failure: .framePipelineFailedAlignment,
            timingStage: .alignment
        ) {
            try cropper.crop(
                frame: frame,
                landmarks: landmarks,
                includeGeometry:
                    RecognitionObservationTrace.context?.groundTruthMemberID != nil
            )
        }
        RecognitionObservationTrace.context?.recordAlignmentGeometry(
            alignedFace.geometry
        )
        try Task.checkCancellation()

        let embedding = try await runStage(
            failure: .framePipelineFailedSFace,
            timingStage: .embeddingGeneration
        ) {
            try await sFaceInference.embedding(
                for: alignedFace
            )
        }
        try Task.checkCancellation()
        return embedding
    }

    private func runStage<Value: Sendable>(
        failure event: IdentityDiagnosticEvent,
        timingStage: RecognitionTimingStage,
        _ operation: () async throws -> Value
    ) async throws -> Value {
        let started = ContinuousClock.now
        defer { timingSink(timingStage, started.duration(to: .now)) }
        do {
            return try await operation()
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            diagnosticSink(event)
            throw SFaceFrameEmbeddingPipelineError.failed
        }
    }
}

// Existing concrete infrastructure components satisfy the narrow seams used
// by this composition. No framework object crosses any of these boundaries.
extension VisionFaceDetector: VisionFaceDetecting {}
extension YuNetFaceCandidatePipeline: YuNetFaceCandidateDetecting {}
extension SFaceCoreMLInference: SFaceEmbeddingInferring {}
