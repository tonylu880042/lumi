import Foundation
import LumiDomain

/// A single capture's neutral geometry. It remains transient through shadow
/// capture; no image, embedding or Vision value is retained. In an opt-in
/// validation run, per-sample scores temporarily retain member keys in memory
/// until the live-query recorder replaces them with P tokens.
struct CapturedRecognitionFace: Sendable {
    let bounds: NormalizedFaceBounds
    let qualityInput: FaceQualityInput
    let captureOffsetMilliseconds: Int
    let trackedSimilarity: Double?
    let sampleSimilarities: [FaceMatchSampleSimilarity]
    let alignmentGeometry: SFaceAlignmentGeometry?
}

/// The image pipeline records one selected face while V1 continues to receive
/// its original embedding-only result. Quality is evaluated later in shadow.
final class RecognitionObservationCaptureContext: @unchecked Sendable {
    private let startedAt: ContinuousClock.Instant
    let groundTruthMemberID: MemberID?
    private let lock = NSLock()
    private var face: CapturedRecognitionFace?
    private var trackedSimilarity: Double?
    private var sampleSimilarities: [FaceMatchSampleSimilarity] = []
    private var alignmentGeometry: SFaceAlignmentGeometry?

    init(startedAt: ContinuousClock.Instant, groundTruthMemberID: MemberID? = nil) {
        self.startedAt = startedAt
        self.groundTruthMemberID = groundTruthMemberID
    }

    func record(_ input: FaceQualityInput, at instant: ContinuousClock.Instant = .now) {
        let duration = startedAt.duration(to: instant)
        let parts = duration.components
        let milliseconds = max(0, Int(
            Double(parts.seconds) * 1_000
                + Double(parts.attoseconds) / 1_000_000_000_000_000
        ))
        lock.lock()
        face = CapturedRecognitionFace(
            bounds: input.bounds,
            qualityInput: input,
            captureOffsetMilliseconds: milliseconds,
            trackedSimilarity: trackedSimilarity,
            sampleSimilarities: sampleSimilarities,
            alignmentGeometry: alignmentGeometry
        )
        lock.unlock()
    }

    func recordTrackedSimilarity(_ similarity: Double?) {
        guard let similarity, similarity.isFinite else { return }
        lock.lock()
        trackedSimilarity = similarity
        if let prior = face {
            face = CapturedRecognitionFace(
                bounds: prior.bounds,
                qualityInput: prior.qualityInput,
                captureOffsetMilliseconds: prior.captureOffsetMilliseconds,
                trackedSimilarity: similarity,
                sampleSimilarities: sampleSimilarities,
                alignmentGeometry: alignmentGeometry
            )
        }
        lock.unlock()
    }

    func recordSampleSimilarities(_ scores: [FaceMatchSampleSimilarity]) {
        lock.lock()
        sampleSimilarities = scores
        if let prior = face {
            face = CapturedRecognitionFace(
                bounds: prior.bounds,
                qualityInput: prior.qualityInput,
                captureOffsetMilliseconds: prior.captureOffsetMilliseconds,
                trackedSimilarity: trackedSimilarity,
                sampleSimilarities: scores,
                alignmentGeometry: alignmentGeometry
            )
        }
        lock.unlock()
    }

    func recordAlignmentGeometry(_ geometry: SFaceAlignmentGeometry?) {
        guard let geometry else { return }
        lock.lock()
        alignmentGeometry = geometry
        if let prior = face {
            face = CapturedRecognitionFace(
                bounds: prior.bounds,
                qualityInput: prior.qualityInput,
                captureOffsetMilliseconds: prior.captureOffsetMilliseconds,
                trackedSimilarity: trackedSimilarity,
                sampleSimilarities: sampleSimilarities,
                alignmentGeometry: geometry
            )
        }
        lock.unlock()
    }

    func snapshot() -> CapturedRecognitionFace? {
        lock.lock()
        defer { lock.unlock() }
        return face
    }
}

enum RecognitionObservationTrace {
    @TaskLocal static var context: RecognitionObservationCaptureContext?
}
