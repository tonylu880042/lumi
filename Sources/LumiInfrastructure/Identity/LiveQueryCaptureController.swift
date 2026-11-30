#if DEBUG

import Foundation
import LumiApplication
import LumiDomain
import OSLog

public enum LiveQueryCaptureError: Error, Sendable {
    case invalidConfiguration
}

/// Opt-in Debug-Live recorder. One successful recognition encounter contributes
/// at most one live-camera query; the existing confirmed-absence path rearms it.
/// No image, crop, embedding, name or MemberID is encoded to disk.
public actor LiveQueryCaptureController: RecognitionShadowTelemetryPort {
    public let groundTruthMemberID: MemberID
    private let trial: RecognitionValidationTrial
    private let targetValidQueries: Int
    private let fileURL: URL
    private let encoder = JSONEncoder()
    private let logger = Logger(
        subsystem: "com.curves.lumi", category: "recognition-live-query-capture"
    )
    private var pending: [UUID: RecognitionShadowTelemetryRecord] = [:]
    private var generation = 0
    private var armed = true
    public private(set) var acceptedCount = 0

    public var encounterGeneration: Int { generation }
    public var isComplete: Bool { acceptedCount >= targetValidQueries }

    public init(
        directoryURL: URL,
        trial: RecognitionValidationTrial,
        targetValidQueries: Int
    ) throws {
        guard case let .known(memberID) = trial.groundTruth,
              (1...100).contains(targetValidQueries),
              targetValidQueries == trial.session.plannedEvents else {
            throw LiveQueryCaptureError.invalidConfiguration
        }
        self.groundTruthMemberID = memberID
        self.trial = trial
        self.targetValidQueries = targetValidQueries
        try FileManager.default.createDirectory(
            at: directoryURL, withIntermediateDirectories: true
        )
        var directory = directoryURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        fileURL = directoryURL.appendingPathComponent("live_queries.jsonl")
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try Data().write(to: fileURL, options: .atomic)
        }
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
    }

    /// The shadow use case has already computed V2 and tokenized identities.
    /// Pair with the capture by its existing recognition trace ID.
    public func record(_ record: RecognitionShadowTelemetryRecord) async {
        guard armed, !isComplete,
              let id = record.timing.traceID,
              record.validation?.session.sessionID == trial.session.sessionID,
              record.validation?.trialID == trial.trialID else { return }
        pending[id] = record
        if pending.count > 4, let oldest = pending.keys.first {
            pending.removeValue(forKey: oldest)
        }
    }

    /// Called only after the existing three-second usable-face absence succeeds.
    /// A delayed shadow task from an earlier encounter cannot claim this arm.
    public func confirmDeparture() {
        generation &+= 1
        pending.removeAll()
        armed = !isComplete
        if armed {
            logger.info("event=LIVE-QUERY-CAPTURE-REARMED generation=\(self.generation)")
        }
    }

    func capture(
        eventID: UUID,
        encounterGeneration: Int,
        observationIndex: Int,
        trackedSimilarity: Double,
        sampleSimilarities: [FaceMatchSampleSimilarity] = [],
        qualityInput: FaceQualityInput? = nil,
        alignmentGeometry: SFaceAlignmentGeometry? = nil
    ) {
        guard let record = pending.removeValue(forKey: eventID),
              armed, !isComplete, encounterGeneration == generation,
              trackedSimilarity.isFinite,
              (-1...1).contains(trackedSimilarity),
              let validation = record.validation,
              record.observationScores.indices.contains(observationIndex),
              validation.observations.indices.contains(observationIndex),
              let top1Score = record.observationScores[observationIndex].top1Score,
              let top1Token = validation.observations[observationIndex].top1Token
        else { return }

        let numeric = record.observationScores[observationIndex]
        let impostor: Double?
        if top1Token == validation.groundTruthToken {
            impostor = numeric.top2Score
        } else {
            impostor = top1Score
        }
        let row = LiveQueryRow(
            record: record, validation: validation,
            eventID: eventID, observationIndex: observationIndex,
            genuineSimilarity: trackedSimilarity,
            maximumImpostorSimilarity: impostor,
            sampleSimilarities: sampleSimilarities,
            trial: trial,
            qualityInput: qualityInput,
            alignmentGeometry: alignmentGeometry
        )
        do {
            var bytes = try encoder.encode(row)
            bytes.append(0x0A)
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
            acceptedCount += 1
            armed = false
            logger.info(
                "event=LIVE-QUERY-CAPTURE-ACCEPTED token=\(validation.groundTruthToken, privacy: .public) count=\(self.acceptedCount) target=\(self.targetValidQueries)"
            )
            if isComplete {
                logger.notice(
                    "event=LIVE-QUERY-CAPTURE-COMPLETE token=\(validation.groundTruthToken, privacy: .public) count=\(self.acceptedCount)"
                )
            }
        } catch {
            logger.error("event=LIVE-QUERY-CAPTURE-WRITE-FAILED")
        }
    }
}

private struct LiveQueryRow: Encodable {
    let schemaVersion = 1
    let sampleClass = "LIVE_CAMERA_QUERY"
    let timestamp: Date
    let eventID: String
    let sessionID: String
    let trialID: String
    let scenario: String
    let groundTruthToken: String
    let observationIndex: Int
    let top1Token: String
    let top2Token: String?
    let correctTop1: Bool?
    let top1Score: Double?
    let top2Score: Double?
    let candidateMargin: Double?
    let genuineSimilarity: Double
    let maximumImpostorSimilarity: Double?
    let faceQuality: Double?
    let detectionConfidence: Double?
    let relativeFaceSize: Double?
    let edgeSafety: Double?
    let poseScore: Double?
    let qualityReasons: [String]
    let continuityScore: Double?
    let continuityBreakDetected: Bool?
    let productionDecisionType: String
    let shadowDecisionType: String
    let decisionReason: String
    let gallerySampleCount: Int?
    let gallerySampleMatrixComplete: Bool
    let gallerySampleSimilarities: [AnonymousSampleSimilarity]?
    let cropGeometry: LiveQueryCropGeometry?
    let preprocessingFingerprint: String
    let faceDetectionMilliseconds: Int?
    let cropPreprocessingMilliseconds: Int?
    let embeddingGenerationMilliseconds: Int?
    let galleryLoadMilliseconds: Int?
    let candidateMatchingMilliseconds: Int?
    let totalDecisionMilliseconds: Int

    init(
        record: RecognitionShadowTelemetryRecord,
        validation: RecognitionValidationSummary,
        eventID: UUID,
        observationIndex: Int,
        genuineSimilarity: Double,
        maximumImpostorSimilarity: Double?,
        sampleSimilarities: [FaceMatchSampleSimilarity],
        trial: RecognitionValidationTrial,
        qualityInput: FaceQualityInput?,
        alignmentGeometry: SFaceAlignmentGeometry?
    ) {
        let numeric = record.observationScores[observationIndex]
        let identity = validation.observations[observationIndex]
        timestamp = record.timestamp
        self.eventID = eventID.uuidString
        sessionID = validation.session.sessionID
        trialID = validation.trialID
        scenario = validation.scenario.rawValue
        groundTruthToken = validation.groundTruthToken
        self.observationIndex = observationIndex
        top1Token = identity.top1Token ?? "OTHER_GALLERY"
        top2Token = identity.top2Token
        correctTop1 = identity.top1MatchesGroundTruth
        top1Score = numeric.top1Score
        top2Score = numeric.top2Score
        candidateMargin = numeric.candidateMargin
        self.genuineSimilarity = genuineSimilarity
        self.maximumImpostorSimilarity = maximumImpostorSimilarity
        faceQuality = numeric.faceQuality
        detectionConfidence = numeric.detectionConfidence
        relativeFaceSize = numeric.relativeFaceSize
        edgeSafety = numeric.edgeSafety
        poseScore = numeric.poseScore
        qualityReasons = record.qualityReasons.map(\.rawValue)
        continuityScore = record.continuityScore
        continuityBreakDetected = record.continuityBreakDetected
        productionDecisionType = record.productionDecisionType.rawValue
        shadowDecisionType = record.shadowDecisionType.rawValue
        decisionReason = record.reason.rawValue
        gallerySampleCount = record.timing.gallerySampleCount
        gallerySampleMatrixComplete = !sampleSimilarities.isEmpty
            && sampleSimilarities.count == record.timing.gallerySampleCount
            && sampleSimilarities.allSatisfy {
                trial.token(for: $0.memberID) != "OTHER_GALLERY"
            }
        gallerySampleSimilarities = sampleSimilarities.isEmpty ? nil :
            sampleSimilarities.map {
                AnonymousSampleSimilarity(
                    token: trial.token(for: $0.memberID),
                    sampleIndex: $0.sampleIndex,
                    similarity: $0.similarity
                )
            }.sorted {
                $0.token == $1.token
                    ? $0.sampleIndex < $1.sampleIndex
                    : $0.token < $1.token
            }
        cropGeometry = qualityInput.map {
            LiveQueryCropGeometry($0, alignmentGeometry: alignmentGeometry)
        }
        preprocessingFingerprint = LiveQueryPreprocessingFingerprint.camera
        faceDetectionMilliseconds = record.timing.faceDetectionMilliseconds
        cropPreprocessingMilliseconds = record.timing.cropPreprocessingMilliseconds
        embeddingGenerationMilliseconds = record.timing.embeddingGenerationMilliseconds
        galleryLoadMilliseconds = record.timing.galleryLoadMilliseconds
        candidateMatchingMilliseconds = record.timing.candidateMatchingMilliseconds
        totalDecisionMilliseconds = record.decisionLatencyMilliseconds
    }
}

private struct AnonymousSampleSimilarity: Encodable {
    let token: String
    let sampleIndex: Int
    let similarity: Double
}

/// Vision's lower-left normalized rectangle converted to top-left pixels.
/// SFace uses a five-landmark affine warp, so there is no expanded/clipped
/// axis-aligned crop rectangle to report.
private struct LiveQueryCropGeometry: Encodable {
    let sourceWidth: Int
    let sourceHeight: Int
    let visionNormalizedX: Double
    let visionNormalizedY: Double
    let visionNormalizedWidth: Double
    let visionNormalizedHeight: Double
    let visionPixelX: Double
    let visionPixelY: Double
    let visionPixelWidth: Double
    let visionPixelHeight: Double
    let alignedCropWidth = SFaceAlignedFace.outputWidth
    let alignedCropHeight = SFaceAlignedFace.outputHeight
    let affineSourceEnvelope: LiveQueryPixelEnvelope?
    let affineClippedEnvelope: LiveQueryPixelEnvelope?

    init(_ input: FaceQualityInput, alignmentGeometry: SFaceAlignmentGeometry?) {
        sourceWidth = input.frameWidth
        sourceHeight = input.frameHeight
        visionNormalizedX = input.bounds.x
        visionNormalizedY = input.bounds.y
        visionNormalizedWidth = input.bounds.width
        visionNormalizedHeight = input.bounds.height
        visionPixelX = input.bounds.x * Double(input.frameWidth)
        visionPixelY = (1 - input.bounds.y - input.bounds.height)
            * Double(input.frameHeight)
        visionPixelWidth = input.bounds.width * Double(input.frameWidth)
        visionPixelHeight = input.bounds.height * Double(input.frameHeight)
        affineSourceEnvelope = alignmentGeometry.map {
            LiveQueryPixelEnvelope($0.sourceEnvelope)
        }
        affineClippedEnvelope = alignmentGeometry.map {
            LiveQueryPixelEnvelope($0.clippedEnvelope)
        }
    }
}

private struct LiveQueryPixelEnvelope: Encodable {
    let minX: Double
    let minY: Double
    let maxX: Double
    let maxY: Double

    init(_ envelope: SFacePixelEnvelope) {
        minX = envelope.minX
        minY = envelope.minY
        maxX = envelope.maxX
        maxY = envelope.maxY
    }
}

private enum LiveQueryPreprocessingFingerprint {
    static let camera = "front-wide|BGRA32|horizon-rotation|unmirrored|Vision-up|YuNet-640-letterbox|five-landmark-affine-112|RGB-NCHW-0to255|L2|\(SFaceCoreMLInference.modelVersion)"
}

#endif
