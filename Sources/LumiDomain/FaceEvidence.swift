/// Neutral lower-left normalized geometry. No Vision or image type crosses
/// this boundary.
public struct NormalizedFaceBounds: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) throws(FaceEvidenceError) {
        guard [x, y, width, height].allSatisfy(\.isFinite),
              x >= 0, y >= 0, width > 0, height > 0,
              x + width <= 1, y + height <= 1 else {
            throw .invalidGeometry
        }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var centerX: Double { x + width / 2 }
    public var centerY: Double { y + height / 2 }
    public var edgeInset: Double { min(x, y, 1 - x - width, 1 - y - height) }
}

public enum FaceEvidenceError: Error, Equatable, Sendable {
    case invalidGeometry
    case invalidInput
    case invalidConfiguration
}

public struct FaceQualityInput: Equatable, Sendable {
    public let bounds: NormalizedFaceBounds
    public let frameWidth: Int
    public let frameHeight: Int
    public let detectionConfidence: Double
    public let yawRadians: Double?
    public let rollRadians: Double?

    public init(
        bounds: NormalizedFaceBounds,
        frameWidth: Int,
        frameHeight: Int,
        detectionConfidence: Double,
        yawRadians: Double? = nil,
        rollRadians: Double? = nil
    ) throws(FaceEvidenceError) {
        guard frameWidth > 0, frameHeight > 0,
              detectionConfidence.isFinite, (0...1).contains(detectionConfidence),
              yawRadians.map(\.isFinite) ?? true,
              rollRadians.map(\.isFinite) ?? true else {
            throw .invalidInput
        }
        self.bounds = bounds
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.detectionConfidence = detectionConfidence
        self.yawRadians = yawRadians
        self.rollRadians = rollRadians
    }
}

/// UNVALIDATED INITIAL QUALITY HEURISTICS. These are comparison parameters,
/// not empirically calibrated production recognition gates.
public struct FaceQualityConfiguration: Equatable, Sendable {
    public let minimumFaceSidePixels: Double
    public let targetFaceSidePixels: Double
    public let minimumDetectionConfidence: Double
    public let targetDetectionConfidence: Double
    public let safeEdgeInset: Double
    public let maximumYawRadians: Double
    public let maximumRollRadians: Double

    public init(
        minimumFaceSidePixels: Double,
        targetFaceSidePixels: Double,
        minimumDetectionConfidence: Double,
        targetDetectionConfidence: Double,
        safeEdgeInset: Double,
        maximumYawRadians: Double,
        maximumRollRadians: Double
    ) throws(FaceEvidenceError) {
        guard [minimumFaceSidePixels, targetFaceSidePixels,
               minimumDetectionConfidence, targetDetectionConfidence,
               safeEdgeInset, maximumYawRadians, maximumRollRadians]
            .allSatisfy(\.isFinite),
              minimumFaceSidePixels > 0,
              targetFaceSidePixels > minimumFaceSidePixels,
              (0...1).contains(minimumDetectionConfidence),
              targetDetectionConfidence > minimumDetectionConfidence,
              targetDetectionConfidence <= 1,
              safeEdgeInset > 0, safeEdgeInset <= 0.5,
              maximumYawRadians > 0, maximumRollRadians > 0 else {
            throw .invalidConfiguration
        }
        self.minimumFaceSidePixels = minimumFaceSidePixels
        self.targetFaceSidePixels = targetFaceSidePixels
        self.minimumDetectionConfidence = minimumDetectionConfidence
        self.targetDetectionConfidence = targetDetectionConfidence
        self.safeEdgeInset = safeEdgeInset
        self.maximumYawRadians = maximumYawRadians
        self.maximumRollRadians = maximumRollRadians
    }

    public static let unvalidatedInitial = try! FaceQualityConfiguration(
        minimumFaceSidePixels: 32,
        targetFaceSidePixels: 160,
        minimumDetectionConfidence: 0.40,
        targetDetectionConfidence: 0.95,
        safeEdgeInset: 0.03,
        maximumYawRadians: 0.70,
        maximumRollRadians: 0.65
    )
}

public enum FaceQualityReason: String, Equatable, Sendable {
    case faceTooSmall
    case nearImageEdge
    case lowDetectionConfidence
    case extremePose
}

public struct FaceQualityEvidence: Equatable, Sendable {
    public let overallScore: Double
    public let detectionConfidence: Double
    public let relativeFaceSize: Double
    public let edgeSafety: Double
    public let poseScore: Double?
    public let reasons: [FaceQualityReason]
}

/// Deterministic, cheap quality from an existing face rectangle. The minimum
/// component prevents a high score from hiding a severely weak signal.
public struct FaceQualityPolicy: Sendable {
    public let configuration: FaceQualityConfiguration

    public init(configuration: FaceQualityConfiguration) {
        self.configuration = configuration
    }

    public func evaluate(_ input: FaceQualityInput) -> FaceQualityEvidence {
        let sidePixels = min(
            input.bounds.width * Double(input.frameWidth),
            input.bounds.height * Double(input.frameHeight)
        )
        let sizeScore = Self.unit(
            (sidePixels - configuration.minimumFaceSidePixels)
                / (configuration.targetFaceSidePixels - configuration.minimumFaceSidePixels)
        )
        let detectionScore = Self.unit(
            (input.detectionConfidence - configuration.minimumDetectionConfidence)
                / (configuration.targetDetectionConfidence
                    - configuration.minimumDetectionConfidence)
        )
        let edgeScore = Self.unit(input.bounds.edgeInset / configuration.safeEdgeInset)
        let poseScore: Double?
        if input.yawRadians != nil || input.rollRadians != nil {
            poseScore = 1 - min(1, max(
                abs(input.yawRadians ?? 0) / configuration.maximumYawRadians,
                abs(input.rollRadians ?? 0) / configuration.maximumRollRadians
            ))
        } else {
            poseScore = nil
        }
        var reasons: [FaceQualityReason] = []
        if sizeScore < 0.5 { reasons.append(.faceTooSmall) }
        if edgeScore < 0.5 { reasons.append(.nearImageEdge) }
        if detectionScore < 0.5 { reasons.append(.lowDetectionConfidence) }
        if let poseScore, poseScore < 0.5 { reasons.append(.extremePose) }
        return FaceQualityEvidence(
            overallScore: min(sizeScore, detectionScore, edgeScore, poseScore ?? 1),
            detectionConfidence: input.detectionConfidence,
            relativeFaceSize: Self.unit(
                sidePixels / Double(min(input.frameWidth, input.frameHeight))
            ),
            edgeSafety: edgeScore,
            poseScore: poseScore,
            reasons: reasons
        )
    }

    private static func unit(_ value: Double) -> Double { min(1, max(0, value)) }
}

/// One existing V1 observation plus optional shadow-only geometric evidence.
/// Offset is monotonic elapsed time from the start of this recognition event.
public struct RecognitionObservationEvidence: Equatable, Sendable {
    public let observation: RecognitionObservation
    public let bounds: NormalizedFaceBounds?
    public let faceQuality: FaceQualityEvidence?
    public let captureOffsetMilliseconds: Int?

    public init(
        observation: RecognitionObservation,
        bounds: NormalizedFaceBounds? = nil,
        faceQuality: FaceQualityEvidence? = nil,
        captureOffsetMilliseconds: Int? = nil
    ) {
        self.observation = observation
        self.bounds = bounds
        self.faceQuality = faceQuality
        self.captureOffsetMilliseconds = captureOffsetMilliseconds
    }
}

public struct FaceContinuityEvidence: Equatable, Sendable {
    public let overallScore: Double?
    public let spatialConsistency: Double?
    public let timeConsistency: Double?
    public let observationCount: Int
    public let continuityBreakDetected: Bool
}

/// UNVALIDATED INITIAL CONTINUITY HEURISTICS. Geometry is compared without
/// using member identity or embedding similarity as a proxy for a face track.
public struct FaceContinuityConfiguration: Equatable, Sendable {
    public let requiredObservationCount: Int
    public let maximumCenterShiftInFaceWidths: Double
    public let maximumFaceSizeRatio: Double
    public let preferredGapMilliseconds: Int
    public let maximumGapMilliseconds: Int

    public init(
        requiredObservationCount: Int,
        maximumCenterShiftInFaceWidths: Double,
        maximumFaceSizeRatio: Double,
        preferredGapMilliseconds: Int,
        maximumGapMilliseconds: Int
    ) throws(FaceEvidenceError) {
        guard requiredObservationCount >= 2,
              maximumCenterShiftInFaceWidths.isFinite,
              maximumCenterShiftInFaceWidths > 0,
              maximumFaceSizeRatio.isFinite,
              maximumFaceSizeRatio > 1,
              preferredGapMilliseconds > 0,
              maximumGapMilliseconds > preferredGapMilliseconds else {
            throw .invalidConfiguration
        }
        self.requiredObservationCount = requiredObservationCount
        self.maximumCenterShiftInFaceWidths = maximumCenterShiftInFaceWidths
        self.maximumFaceSizeRatio = maximumFaceSizeRatio
        self.preferredGapMilliseconds = preferredGapMilliseconds
        self.maximumGapMilliseconds = maximumGapMilliseconds
    }

    public static let unvalidatedInitial = try! FaceContinuityConfiguration(
        requiredObservationCount: 2,
        maximumCenterShiftInFaceWidths: 1.5,
        maximumFaceSizeRatio: 2.5,
        preferredGapMilliseconds: 750,
        maximumGapMilliseconds: 3_000
    )
}

public struct FaceContinuityPolicy: Sendable {
    public let configuration: FaceContinuityConfiguration

    public init(configuration: FaceContinuityConfiguration) {
        self.configuration = configuration
    }

    public func evaluate(_ observations: [RecognitionObservationEvidence]) -> FaceContinuityEvidence {
        let count = observations.count
        guard count >= configuration.requiredObservationCount,
              observations.allSatisfy({ $0.bounds != nil && $0.captureOffsetMilliseconds != nil })
        else {
            return FaceContinuityEvidence(
                overallScore: nil, spatialConsistency: nil,
                timeConsistency: nil, observationCount: count,
                continuityBreakDetected: false
            )
        }
        var spatial = 1.0
        var temporal = 1.0
        var broke = false
        for index in 1..<count {
            let previous = observations[index - 1]
            let current = observations[index]
            let a = previous.bounds!
            let b = current.bounds!
            let elapsed = current.captureOffsetMilliseconds! - previous.captureOffsetMilliseconds!
            guard elapsed >= 0 else {
                broke = true
                temporal = 0
                continue
            }
            let centerDistance = ((a.centerX - b.centerX) * (a.centerX - b.centerX)
                + (a.centerY - b.centerY) * (a.centerY - b.centerY)).squareRoot()
            let averageSide = (min(a.width, a.height) + min(b.width, b.height)) / 2
            let centerShift = centerDistance / averageSide
            let sizeRatio = max(
                a.width / b.width, b.width / a.width,
                a.height / b.height, b.height / a.height
            )
            let centerScore = 1 / (1 + centerShift)
            let sizeScore = 1 / sizeRatio
            let overlap = Self.intersectionOverUnion(a, b)
            let pairSpatial = min(centerScore, sizeScore, 0.5 + 0.5 * overlap)
            spatial = min(spatial, pairSpatial)
            let pairTemporal = elapsed <= configuration.preferredGapMilliseconds
                ? 1.0
                : max(0, 1 - Double(elapsed - configuration.preferredGapMilliseconds)
                    / Double(configuration.maximumGapMilliseconds
                        - configuration.preferredGapMilliseconds))
            temporal = min(temporal, pairTemporal)
            if centerShift > configuration.maximumCenterShiftInFaceWidths
                || sizeRatio > configuration.maximumFaceSizeRatio
                || elapsed > configuration.maximumGapMilliseconds {
                broke = true
            }
        }
        return FaceContinuityEvidence(
            overallScore: min(spatial, temporal),
            spatialConsistency: spatial,
            timeConsistency: temporal,
            observationCount: count,
            continuityBreakDetected: broke
        )
    }

    private static func intersectionOverUnion(
        _ a: NormalizedFaceBounds, _ b: NormalizedFaceBounds
    ) -> Double {
        let width = max(0, min(a.x + a.width, b.x + b.width) - max(a.x, b.x))
        let height = max(0, min(a.y + a.height, b.y + b.height) - max(a.y, b.y))
        let intersection = width * height
        let union = a.width * a.height + b.width * b.height - intersection
        return union > 0 ? intersection / union : 0
    }
}
