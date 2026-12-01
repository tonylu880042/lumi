enum FaceTargetSelectionMode: Equatable, Sendable {
    /// Fail closed whenever zero or more than one face is detected.
    case strictSingleFace
    /// Accepts a sole detected face, or selects the clearly dominant foreground
    /// face when background bystanders are substantially smaller.
    case primaryDominantFace(
        minimumArea: Double = 0.015,
        minimumDominanceRatio: Double = 1.35
    )
}

/// Selects the active face target from Vision face detections.
///
/// Defaults to `.strictSingleFace` for callers that require an unambiguous
/// single face in frame. Live recognition uses `.primaryDominantFace()` so
/// distant background store traffic does not block a foreground visitor while
/// side-by-side visitors still fail closed.
struct FaceTargetSelector: Sendable {
    let mode: FaceTargetSelectionMode

    init(mode: FaceTargetSelectionMode = .strictSingleFace) {
        self.mode = mode
    }

    func select(from faces: [DetectedFace]) -> DetectedFace? {
        guard !faces.isEmpty else { return nil }
        if faces.count == 1 {
            return faces[0]
        }

        switch mode {
        case .strictSingleFace:
            return nil
        case let .primaryDominantFace(minimumArea, minimumDominanceRatio):
            var largestFace = faces[0]
            var largestArea = Self.area(of: largestFace)
            var secondLargestArea = 0.0

            for face in faces.dropFirst() {
                let candidateArea = Self.area(of: face)
                if candidateArea > largestArea {
                    secondLargestArea = largestArea
                    largestArea = candidateArea
                    largestFace = face
                } else if candidateArea > secondLargestArea {
                    secondLargestArea = candidateArea
                }
            }

            guard largestArea >= minimumArea,
                  secondLargestArea > 0,
                  largestArea >= secondLargestArea * minimumDominanceRatio else {
                return nil
            }
            return largestFace
        }
    }

    private static func area(of face: DetectedFace) -> Double {
        face.boundingBox.width * face.boundingBox.height
    }
}
