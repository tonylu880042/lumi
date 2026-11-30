import Foundation
import LumiApplication
import OSLog

enum RecognitionTimingStage: String, Equatable, Hashable, Sendable {
    case faceDetection = "face-detection"
    case frameAvailability = "frame-availability"
    case yuNetCandidates = "yunet-candidates"
    case alignment
    case embeddingGeneration = "embedding-generation"
    case galleryLoading = "gallery-loading"
    case galleryQuery = "gallery-query"
    case galleryDecoding = "gallery-decoding"
    case candidateMatching = "candidate-matching"
    case observationCollection = "observation-collection"
    case presenceProbe = "presence-probe"
    case productionDecision = "production-decision"
}

typealias RecognitionStageTimingSink =
    @Sendable (RecognitionTimingStage, Duration) -> Void

/// One event-local accumulator. It contains timing only, never biometric data.
final class RecognitionTimingContext: @unchecked Sendable {
    let traceID = UUID()
    let emitStageLogs: Bool
    private let lock = NSLock()
    private var totals: [RecognitionTimingStage: Duration] = [:]
    private var counts: [RecognitionTimingStage: Int] = [:]
    private var gallerySampleCount: Int?
    private var firstFaceDetectedAt: ContinuousClock.Instant?

    init(emitStageLogs: Bool = true) {
        self.emitStageLogs = emitStageLogs
    }

    func record(_ stage: RecognitionTimingStage, _ duration: Duration) {
        lock.lock()
        defer { lock.unlock() }
        totals[stage, default: .zero] += duration
        counts[stage, default: 0] += 1
    }

    func recordGallerySamples(_ count: Int) {
        lock.lock()
        gallerySampleCount = count
        lock.unlock()
    }

    func stageCount(_ stage: RecognitionTimingStage) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[stage, default: 0]
    }

    func stageMilliseconds(_ stage: RecognitionTimingStage) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return totals[stage].map(Self.milliseconds)
    }

    func markFaceDetected() {
        lock.lock()
        defer { lock.unlock() }
        if firstFaceDetectedAt == nil {
            firstFaceDetectedAt = .now
        }
    }

    func timing(
        decisionLatency: Duration,
        decisionWasKnown: Bool,
        at decisionAt: ContinuousClock.Instant
    ) -> RecognitionShadowTiming {
        lock.lock()
        defer { lock.unlock() }
        let stableDuration: Duration?
        if decisionWasKnown, let firstFaceDetectedAt {
            stableDuration = firstFaceDetectedAt.duration(to: decisionAt)
        } else {
            stableDuration = nil
        }
        return RecognitionShadowTiming(
            decisionLatencyMilliseconds: Self.milliseconds(decisionLatency),
            productionDecisionMilliseconds: Self.milliseconds(
                totals[.productionDecision] ?? .zero
            ),
            faceDetectionToStableIdentityMilliseconds: stableDuration.map(Self.milliseconds),
            traceID: traceID,
            faceDetectionMilliseconds: totals[.faceDetection].map(Self.milliseconds),
            embeddingGenerationMilliseconds: totals[.embeddingGeneration].map(Self.milliseconds),
            galleryLoadMilliseconds: totals[.galleryLoading].map(Self.milliseconds),
            candidateMatchingMilliseconds: totals[.candidateMatching].map(Self.milliseconds),
            frameAvailabilityMilliseconds: totals[.frameAvailability].map(Self.milliseconds),
            cropPreprocessingMilliseconds: totals[.alignment].map(Self.milliseconds),
            galleryQueryMilliseconds: totals[.galleryQuery].map(Self.milliseconds),
            galleryDecodeMilliseconds: totals[.galleryDecoding].map(Self.milliseconds),
            observationCollectionMilliseconds:
                totals[.observationCollection].map(Self.milliseconds),
            galleryLoadCount: counts[.galleryLoading],
            galleryDecodeCount: counts[.galleryDecoding],
            gallerySampleCount: gallerySampleCount
        )
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        let total = Double(parts.seconds) * 1_000
            + Double(parts.attoseconds) / 1_000_000_000_000_000
        return total.isFinite ? max(0, Int(total.rounded())) : 0
    }
}

enum RecognitionTimingTrace {
    @TaskLocal static var context: RecognitionTimingContext?
}

enum RecognitionTimingDiagnostics {
    private static let logger = Logger(
        subsystem: "com.curves.lumi",
        category: "recognition-v2-timing"
    )

    static func record(_ stage: RecognitionTimingStage, _ duration: Duration) {
        guard let context = RecognitionTimingTrace.context else { return }
        context.record(stage, duration)
        guard context.emitStageLogs else { return }
        let parts = duration.components
        let milliseconds = max(0, Double(parts.seconds) * 1_000
            + Double(parts.attoseconds) / 1_000_000_000_000_000)
        logger.debug(
            "trace_id=\(context.traceID.uuidString, privacy: .public) stage=\(stage.rawValue, privacy: .public) duration_ms=\(milliseconds, privacy: .public)"
        )
    }
}

/// Only coarse numeric buckets leave the transient Application telemetry value.
/// No name, MemberID, image, embedding, or exact similarity is persisted.
enum RecognitionShadowLogFormatter {
    static func line(for record: RecognitionShadowTelemetryRecord) -> String {
        let timing = record.timing
        return [
            "event=recognition-shadow",
            "trace_id=\(record.timing.traceID?.uuidString ?? "na")",
            "timestamp_s=\(Int(record.timestamp.timeIntervalSince1970))",
            "production=\(record.productionDecisionType.rawValue)",
            "shadow=\(record.shadowDecisionType.rawValue)",
            "disagreement=\(record.disagreement.rawValue)",
            "reason=\(record.reason.rawValue)",
            "top1_bucket=\(bucket(record.top1Score))",
            "top2_bucket=\(bucket(record.top2Score))",
            "margin_bucket=\(bucket(record.candidateMargin))",
            "observations=\(record.observationCount)",
            "temporal_bucket=\(bucket(record.temporalConsistency))",
            "quality=\(bucket(record.faceQuality))",
            "quality_reasons=\(record.qualityReasons.map(\.rawValue).joined(separator: ","))",
            "detection_bucket=\(bucket(record.detectionConfidence))",
            "track=\(track(record.trackContinuity))",
            "continuity_bucket=\(bucket(record.continuityScore))",
            "spatial_bucket=\(bucket(record.spatialConsistency))",
            "time_bucket=\(bucket(record.timeConsistency))",
            "continuity_break=\(boolean(record.continuityBreakDetected))",
            "decision_ms=\(timing.decisionLatencyMilliseconds)",
            "v1_policy_ms=\(timing.productionDecisionMilliseconds)",
            "v2_policy_ms=\(record.shadowDecisionMilliseconds)",
            "face_detection_ms=\(milliseconds(timing.faceDetectionMilliseconds))",
            "frame_ms=\(milliseconds(timing.frameAvailabilityMilliseconds))",
            "quality_ms=\(milliseconds(timing.faceQualityMilliseconds))",
            "crop_ms=\(milliseconds(timing.cropPreprocessingMilliseconds))",
            "embedding_ms=\(milliseconds(timing.embeddingGenerationMilliseconds))",
            "gallery_ms=\(milliseconds(timing.galleryLoadMilliseconds))",
            "gallery_query_ms=\(milliseconds(timing.galleryQueryMilliseconds))",
            "gallery_decode_ms=\(milliseconds(timing.galleryDecodeMilliseconds))",
            "gallery_load_count=\(milliseconds(timing.galleryLoadCount))",
            "gallery_decode_count=\(milliseconds(timing.galleryDecodeCount))",
            "gallery_samples=\(milliseconds(timing.gallerySampleCount))",
            "matching_ms=\(milliseconds(timing.candidateMatchingMilliseconds))",
            "collection_ms=\(milliseconds(timing.observationCollectionMilliseconds))",
            "continuity_ms=\(milliseconds(timing.continuityMilliseconds))",
            "stable_ms=\(milliseconds(timing.faceDetectionToStableIdentityMilliseconds))",
        ].joined(separator: " ")
    }

    /// Integer bins of width 0.05; this is not a probability or calibrated
    /// identity confidence. Negative cosine scores remain representable.
    private static func bucket(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "na" }
        return String(Int((value * 20).rounded(.down)))
    }

    private static func milliseconds(_ value: Int?) -> String {
        value.map(String.init) ?? "na"
    }

    private static func track(_ value: Bool?) -> String {
        switch value {
        case true: "same"
        case false: "mismatch"
        case nil: "unavailable"
        }
    }

    private static func boolean(_ value: Bool?) -> String {
        switch value {
        case true: "true"
        case false: "false"
        case nil: "na"
        }
    }
}

public struct OSLogRecognitionShadowTelemetryAdapter: RecognitionShadowTelemetryPort {
    private static let logger = Logger(
        subsystem: "com.curves.lumi",
        category: "recognition-v2-shadow"
    )

    public init() {}

    public func record(_ record: RecognitionShadowTelemetryRecord) async {
        let line = RecognitionShadowLogFormatter.line(for: record)
        if record.disagreement == .v1KnownV2KnownDifferent {
            Self.logger.error("\(line, privacy: .public)")
        } else {
            Self.logger.info("\(line, privacy: .public)")
        }
    }
}
