#if DEBUG

import Foundation
import LumiApplication
import LumiDomain
import OSLog

/// Debug-Live only, explicitly opt-in exact-score dataset for controlled
/// trials. Ground-truth MemberID never reaches this adapter or the JSON file.
public actor RecognitionValidationJSONLRecorder: RecognitionShadowTelemetryPort {
    private let fileURL: URL
    private let encoder = JSONEncoder()
    private var recordedEventsBySession: [String: Int] = [:]
    private let logger = Logger(
        subsystem: "com.curves.lumi", category: "recognition-v2-validation"
    )

    public init(directoryURL: URL) throws {
        try FileManager.default.createDirectory(
            at: directoryURL, withIntermediateDirectories: true
        )
        var directory = directoryURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        fileURL = directoryURL.appendingPathComponent("trials.jsonl")
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try Data().write(to: fileURL, options: .atomic)
        }
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
    }

    public func record(_ record: RecognitionShadowTelemetryRecord) async {
        guard let validation = record.validation else { return }
        let sessionID = validation.session.sessionID
        guard recordedEventsBySession[sessionID, default: 0]
            < validation.session.plannedEvents else { return }
        let row = ValidationRow(record: record, validation: validation)
        do {
            var bytes = try encoder.encode(row)
            bytes.append(0x0A)
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
            recordedEventsBySession[sessionID, default: 0] += 1
        } catch {
            logger.error("event=validation-write-failed")
        }
    }
}

/// Keeps ordinary coarse OSLog diagnostics alongside the opt-in local export.
public struct CombinedRecognitionShadowTelemetry: RecognitionShadowTelemetryPort {
    private let ports: [any RecognitionShadowTelemetryPort]

    public init(ports: [any RecognitionShadowTelemetryPort]) {
        self.ports = ports
    }

    public func record(_ record: RecognitionShadowTelemetryRecord) async {
        for port in ports {
            await port.record(record)
        }
    }
}

private struct ValidationRow: Encodable {
    let schemaVersion = 2
    let timestamp: Date
    let eventID: String
    let session: ValidationSessionRow
    let trialID: String
    let scenario: String
    let groundTruthType: String
    let groundTruthToken: String
    let productionPredictedToken: String?
    let shadowPredictedToken: String?
    let productionKnownCorrect: Bool?
    let shadowKnownCorrect: Bool?
    let productionDecisionType: String
    let shadowDecisionType: String
    let disagreement: String
    let reason: String
    let top1Score: Double?
    let top2Score: Double?
    let candidateMargin: Double?
    let observationCount: Int
    let observationScores: [ValidationObservationRow]
    let temporalConsistency: Double?
    let faceQuality: Double?
    let qualityReasons: [String]
    let detectionConfidence: Double?
    let continuityScore: Double?
    let spatialConsistency: Double?
    let timeConsistency: Double?
    let continuityBreakDetected: Bool?
    let frameAvailabilityMilliseconds: Int?
    let faceDetectionMilliseconds: Int?
    let faceQualityMilliseconds: Int?
    let cropPreprocessingMilliseconds: Int?
    let embeddingGenerationMilliseconds: Int?
    let galleryLoadMilliseconds: Int?
    let galleryQueryMilliseconds: Int?
    let galleryDecodeMilliseconds: Int?
    let galleryLoadCount: Int?
    let galleryDecodeCount: Int?
    let gallerySampleCount: Int?
    let candidateMatchingMilliseconds: Int?
    let observationCollectionMilliseconds: Int?
    let continuityMilliseconds: Int?
    let productionDecisionMilliseconds: Int
    let shadowDecisionMilliseconds: Int
    let totalDecisionMilliseconds: Int
    let faceDetectionToStableIdentityMilliseconds: Int?

    init(record: RecognitionShadowTelemetryRecord, validation: RecognitionValidationSummary) {
        let timing = record.timing
        timestamp = record.timestamp
        eventID = validation.eventID
        session = ValidationSessionRow(validation.session)
        trialID = validation.trialID
        scenario = validation.scenario.rawValue
        groundTruthType = validation.groundTruthType.rawValue
        groundTruthToken = validation.groundTruthToken
        productionPredictedToken = validation.productionPredictedToken
        shadowPredictedToken = validation.shadowPredictedToken
        productionKnownCorrect = validation.productionKnownCorrect
        shadowKnownCorrect = validation.shadowKnownCorrect
        productionDecisionType = record.productionDecisionType.rawValue
        shadowDecisionType = record.shadowDecisionType.rawValue
        disagreement = record.disagreement.rawValue
        reason = record.reason.rawValue
        top1Score = record.top1Score
        top2Score = record.top2Score
        candidateMargin = record.candidateMargin
        observationCount = record.observationCount
        observationScores = record.observationScores.enumerated().map { index, observation in
            ValidationObservationRow(
                index: index, observation: observation,
                identity: validation.observations[index]
            )
        }
        temporalConsistency = record.temporalConsistency
        faceQuality = record.faceQuality
        qualityReasons = record.qualityReasons.map(\.rawValue)
        detectionConfidence = record.detectionConfidence
        continuityScore = record.continuityScore
        spatialConsistency = record.spatialConsistency
        timeConsistency = record.timeConsistency
        continuityBreakDetected = record.continuityBreakDetected
        frameAvailabilityMilliseconds = timing.frameAvailabilityMilliseconds
        faceDetectionMilliseconds = timing.faceDetectionMilliseconds
        faceQualityMilliseconds = timing.faceQualityMilliseconds
        cropPreprocessingMilliseconds = timing.cropPreprocessingMilliseconds
        embeddingGenerationMilliseconds = timing.embeddingGenerationMilliseconds
        galleryLoadMilliseconds = timing.galleryLoadMilliseconds
        galleryQueryMilliseconds = timing.galleryQueryMilliseconds
        galleryDecodeMilliseconds = timing.galleryDecodeMilliseconds
        galleryLoadCount = timing.galleryLoadCount
        galleryDecodeCount = timing.galleryDecodeCount
        gallerySampleCount = timing.gallerySampleCount
        candidateMatchingMilliseconds = timing.candidateMatchingMilliseconds
        observationCollectionMilliseconds = timing.observationCollectionMilliseconds
        continuityMilliseconds = timing.continuityMilliseconds
        productionDecisionMilliseconds = timing.productionDecisionMilliseconds
        shadowDecisionMilliseconds = record.shadowDecisionMilliseconds
        totalDecisionMilliseconds = timing.decisionLatencyMilliseconds
        faceDetectionToStableIdentityMilliseconds =
            timing.faceDetectionToStableIdentityMilliseconds
    }
}

private struct ValidationSessionRow: Encodable {
    let sessionID: String
    let startedAt: Date
    let deviceModel: String
    let osVersion: String
    let appVersion: String
    let buildNumber: String
    let modelIdentifier: String
    let expectedGallerySamples: Int
    let plannedEvents: Int
    let notesCode: String?
    let configuration: ValidationConfigurationRow

    init(_ session: RecognitionValidationSession) {
        sessionID = session.sessionID
        startedAt = session.startedAt
        deviceModel = session.deviceModel
        osVersion = session.osVersion
        appVersion = session.appVersion
        buildNumber = session.buildNumber
        modelIdentifier = session.modelIdentifier
        expectedGallerySamples = session.expectedGallerySamples
        plannedEvents = session.plannedEvents
        notesCode = session.notesCode
        configuration = ValidationConfigurationRow(session)
    }
}

private struct ValidationConfigurationRow: Encodable {
    let v1AcceptThreshold: Double
    let v1MinimumMargin: Double
    let v1ObservationCount: Int
    let v1RequiredConfirmations: Int
    let minimumKnownScore: Double
    let minimumCandidateMargin: Double
    let requiredObservationCount: Int
    let requiredConfirmations: Int
    let minimumTemporalConsistency: Double
    let minimumFaceQuality: Double?
    let minimumKnownFaceQuality: Double?
    let minimumKnownContinuity: Double?
    let qualityMinimumFaceSidePixels: Double
    let qualityTargetFaceSidePixels: Double
    let qualityMinimumDetectionConfidence: Double
    let qualityTargetDetectionConfidence: Double
    let qualitySafeEdgeInset: Double
    let qualityMaximumYawRadians: Double
    let qualityMaximumRollRadians: Double
    let continuityMaximumCenterShiftInFaceWidths: Double
    let continuityMaximumFaceSizeRatio: Double
    let continuityRequiredObservationCount: Int
    let continuityPreferredGapMilliseconds: Int
    let continuityMaximumGapMilliseconds: Int

    init(_ session: RecognitionValidationSession) {
        let decision = session.decisionConfiguration
        let quality = session.qualityConfiguration
        let continuity = session.continuityConfiguration
        let production = RecognitionConfidencePolicyConfiguration.pilot44B
        v1AcceptThreshold = production.acceptThreshold
        v1MinimumMargin = production.minimumMargin
        v1ObservationCount = production.observationCount
        v1RequiredConfirmations = production.requiredConfirmations
        minimumKnownScore = decision.minimumKnownScore
        minimumCandidateMargin = decision.minimumCandidateMargin
        requiredObservationCount = decision.requiredObservationCount
        requiredConfirmations = decision.requiredConfirmations
        minimumTemporalConsistency = decision.minimumTemporalConsistency
        minimumFaceQuality = decision.minimumFaceQuality
        minimumKnownFaceQuality = decision.minimumKnownFaceQuality
        minimumKnownContinuity = decision.minimumKnownContinuity
        qualityMinimumFaceSidePixels = quality.minimumFaceSidePixels
        qualityTargetFaceSidePixels = quality.targetFaceSidePixels
        qualityMinimumDetectionConfidence = quality.minimumDetectionConfidence
        qualityTargetDetectionConfidence = quality.targetDetectionConfidence
        qualitySafeEdgeInset = quality.safeEdgeInset
        qualityMaximumYawRadians = quality.maximumYawRadians
        qualityMaximumRollRadians = quality.maximumRollRadians
        continuityMaximumCenterShiftInFaceWidths = continuity.maximumCenterShiftInFaceWidths
        continuityMaximumFaceSizeRatio = continuity.maximumFaceSizeRatio
        continuityRequiredObservationCount = continuity.requiredObservationCount
        continuityPreferredGapMilliseconds = continuity.preferredGapMilliseconds
        continuityMaximumGapMilliseconds = continuity.maximumGapMilliseconds
    }
}

private struct ValidationObservationRow: Encodable {
    let observationIndex: Int
    let top1Token: String?
    let top2Token: String?
    let top1MatchesGroundTruth: Bool?
    let top1Score: Double?
    let top2Score: Double?
    let candidateMargin: Double?
    let faceQuality: Double?
    let detectionConfidence: Double?
    let relativeFaceSize: Double?
    let edgeSafety: Double?
    let poseScore: Double?
    let captureOffsetMilliseconds: Int?

    init(
        index: Int, observation: RecognitionObservationTelemetry,
        identity: RecognitionValidationObservationSummary
    ) {
        observationIndex = index
        top1Token = identity.top1Token
        top2Token = identity.top2Token
        top1MatchesGroundTruth = identity.top1MatchesGroundTruth
        top1Score = observation.top1Score
        top2Score = observation.top2Score
        candidateMargin = observation.candidateMargin
        faceQuality = observation.faceQuality
        detectionConfidence = observation.detectionConfidence
        relativeFaceSize = observation.relativeFaceSize
        edgeSafety = observation.edgeSafety
        poseScore = observation.poseScore
        captureOffsetMilliseconds = observation.captureOffsetMilliseconds
    }
}

#endif
