import Foundation
@testable import LumiInfrastructure
import Testing

@Suite("Face mask Core ML classifier")
struct FaceMaskCoreMLClassifierTests {
    @Test("crops lower-left Vision face box into 224x224 MobileNetV2 RGB NHWC tensor and returns mask probability")
    func cropsVisionFaceBoxAndReturnsMaskProbability() async throws {
        // 40x40 BGRA frame: top half pure red (R=255, G=0, B=0), bottom half pure blue (R=0, G=0, B=255)
        let width = 40
        let height = 40
        let bytesPerRow = width * 4
        var bytes = Array(repeating: UInt8.zero, count: bytesPerRow * height)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                if y < height / 2 {
                    // BGRA for pure red
                    bytes[offset] = 0
                    bytes[offset + 1] = 0
                    bytes[offset + 2] = 255
                    bytes[offset + 3] = 255
                } else {
                    // BGRA for pure blue
                    bytes[offset] = 255
                    bytes[offset + 1] = 0
                    bytes[offset + 2] = 0
                    bytes[offset + 3] = 255
                }
            }
        }
        let frame = try CameraFrame(
            bytes: Data(bytes),
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            orientation: .upright
        )
        // Lower-left y=0.65, height=0.25 -> top-left y in [0.10, 0.35], squarely inside the top red half!
        let topHalfFace = try DetectedFace(
            boundingBox: NormalizedRect(x: 0.25, y: 0.65, width: 0.25, height: 0.25),
            confidence: 0.95
        )
        let driver = RecordingFaceMaskDriver(output: [0.94, 0.06])
        let classifier = FaceMaskCoreMLClassifier(driver: driver)

        let probability = try await classifier.maskProbability(in: frame, face: topHalfFace)

        #expect(abs(probability - 0.94) < 0.000_1)
        let received = try #require(await driver.lastInput)
        #expect(received.count == 224 * 224 * 3)
        // Center pixel of crop must be pure red in MobileNetV2 [-1, 1] RGB: (+1, -1, -1)
        let centerIndex = (112 * 224 + 112) * 3
        #expect(abs(received[centerIndex] - 1.0) < 0.02)
        #expect(abs(received[centerIndex + 1] - (-1.0)) < 0.02)
        #expect(abs(received[centerIndex + 2] - (-1.0)) < 0.02)
    }

    @Test("rejects malformed or non-finite classifier outputs")
    func rejectsMalformedOutputs() async throws {
        let frame = try CameraFrame(
            bytes: Data(repeating: 128, count: 16 * 16 * 4),
            width: 16,
            height: 16,
            bytesPerRow: 16 * 4,
            orientation: .upright
        )
        let face = try DetectedFace(
            boundingBox: NormalizedRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6),
            confidence: 0.9
        )

        let wrongLength = FaceMaskCoreMLClassifier(
            driver: RecordingFaceMaskDriver(output: [0.9])
        )
        await #expect(throws: FaceMaskCoreMLClassifierError.failed) {
            _ = try await wrongLength.maskProbability(in: frame, face: face)
        }

        let nonFinite = FaceMaskCoreMLClassifier(
            driver: RecordingFaceMaskDriver(output: [.nan, 0.1])
        )
        await #expect(throws: FaceMaskCoreMLClassifierError.failed) {
            _ = try await nonFinite.maskProbability(in: frame, face: face)
        }
    }
}

private actor RecordingFaceMaskDriver: FaceMaskCoreMLInferenceDriver {
    private let output: [Float]
    private(set) var lastInput: [Float]?

    init(output: [Float]) {
        self.output = output
    }

    func predict(values: [Float]) async throws -> [Float] {
        lastInput = values
        return output
    }
}
