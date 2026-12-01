// Xcode 26 still imports Core ML without complete concurrency annotations.
// Keep the compatibility shim local: MLModel remains actor-isolated and no
// Core ML object crosses the Sendable driver boundary.
@preconcurrency import CoreML
import Foundation

/// Stable, payload-free failures at the face-mask Core ML boundary.
enum FaceMaskCoreMLClassifierError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case failed

    var description: String { "Face mask Core ML classification failed." }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .enum)
    }
}

/// Narrow asynchronous boundary for face-mask detection on a Vision face box.
protocol FaceMaskClassifying: Sendable {
    /// Returns the probability in `0...1` that the detected face is wearing a mask.
    func maskProbability(
        in frame: CameraFrame,
        face: DetectedFace
    ) async throws -> Double
}

/// Framework-free driver seam for deterministic tests.
protocol FaceMaskCoreMLInferenceDriver: Sendable {
    func predict(values: [Float]) async throws -> [Float]
}

/// Crops the Vision face rectangle from a BGRA `CameraFrame`, resizes to
/// 224x224 RGB normalized to `[-1, 1]` (MobileNetV2 `preprocess_input`), and
/// returns the `mask` class probability (output index 0).
struct FaceMaskCoreMLClassifier: FaceMaskClassifying, Sendable {
    static let inputWidth = 224
    static let inputHeight = 224
    static let inputChannelCount = 3
    static let inputCount = inputWidth * inputHeight * inputChannelCount
    static let outputCount = 2
    /// Slight expansion around Vision's tight face box so the chin, mask edges,
    /// and forehead match the upstream SSD face-crop framing.
    static let cropPaddingRatio = 0.12

    private let driver: any FaceMaskCoreMLInferenceDriver

    init(driver: any FaceMaskCoreMLInferenceDriver) {
        self.driver = driver
    }

    init(model: sending MLModel) throws(FaceMaskCoreMLClassifierError) {
        do {
            self.driver = try FaceMaskCoreMLModelDriver(model: model)
        } catch {
            throw .failed
        }
    }

    func maskProbability(
        in frame: CameraFrame,
        face: DetectedFace
    ) async throws -> Double {
        try Task.checkCancellation()

        do {
            let inputValues = Self.extractMobileNetRGBNHWC(from: frame, boundingBox: face.boundingBox)
            try Task.checkCancellation()
            let probabilities = try await driver.predict(values: inputValues)
            try Task.checkCancellation()
            guard probabilities.count == Self.outputCount,
                  probabilities.allSatisfy(\.isFinite) else {
                throw FaceMaskCoreMLClassifierError.failed
            }
            return min(1, max(0, Double(probabilities[0])))
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw FaceMaskCoreMLClassifierError.failed
        }
    }

    /// Converts lower-left normalized Vision bounds to top-left `CameraFrame`
    /// coordinates, expands slightly for mask context, and bilinearly resizes
    /// BGRA pixels into `[1, 224, 224, 3]` RGB floats in `[-1, 1]`.
    private static func extractMobileNetRGBNHWC(
        from frame: CameraFrame,
        boundingBox: NormalizedRect
    ) -> [Float] {
        let frameWidth = Double(frame.width)
        let frameHeight = Double(frame.height)
        let padX = boundingBox.width * frameWidth * cropPaddingRatio
        let padY = boundingBox.height * frameHeight * cropPaddingRatio

        let rawMinX = boundingBox.x * frameWidth - padX
        let rawMaxX = boundingBox.maxX * frameWidth + padX
        // Vision uses lower-left origin; CameraFrame uses top-left origin.
        let rawMinY = (1.0 - boundingBox.maxY) * frameHeight - padY
        let rawMaxY = (1.0 - boundingBox.y) * frameHeight + padY

        let minX = max(0, min(frameWidth - 1, rawMinX))
        let maxX = max(minX + 1, min(frameWidth, rawMaxX))
        let minY = max(0, min(frameHeight - 1, rawMinY))
        let maxY = max(minY + 1, min(frameHeight, rawMaxY))

        let cropWidth = maxX - minX
        let cropHeight = maxY - minY
        let outW = inputWidth
        let outH = inputHeight
        let srcMaxX = frame.width - 1
        let srcMaxY = frame.height - 1
        let bytesPerRow = frame.bytesPerRow
        let scaleX = cropWidth / Double(outW)
        let scaleY = cropHeight / Double(outH)
        let invScale: Float = 1.0 / 127.5

        return [Float](unsafeUninitializedCapacity: inputCount) { destination, initializedCount in
            guard let dst = destination.baseAddress else {
                initializedCount = 0
                return
            }
            frame.bytes.withUnsafeBytes { rawBuffer in
                guard let src = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    initializedCount = 0
                    return
                }
                var outOffset = 0
                for dstY in 0..<outH {
                    let sy = min(Double(srcMaxY), max(0, minY + (Double(dstY) + 0.5) * scaleY - 0.5))
                    let y0 = Int(sy)
                    let y1 = min(srcMaxY, y0 + 1)
                    let wy = Float(sy - Double(y0))
                    let wy0 = 1.0 - wy
                    let row0 = y0 * bytesPerRow
                    let row1 = y1 * bytesPerRow

                    for dstX in 0..<outW {
                        let sx = min(Double(srcMaxX), max(0, minX + (Double(dstX) + 0.5) * scaleX - 0.5))
                        let x0 = Int(sx)
                        let x1 = min(srcMaxX, x0 + 1)
                        let wx = Float(sx - Double(x0))
                        let wx0 = 1.0 - wx

                        let o00 = row0 + x0 * 4
                        let o01 = row0 + x1 * 4
                        let o10 = row1 + x0 * 4
                        let o11 = row1 + x1 * 4

                        let w00 = wx0 * wy0
                        let w01 = wx * wy0
                        let w10 = wx0 * wy
                        let w11 = wx * wy

                        // BGRA -> RGB normalized via (c / 127.5) - 1.0
                        let r = Float(src[o00 + 2]) * w00
                            + Float(src[o01 + 2]) * w01
                            + Float(src[o10 + 2]) * w10
                            + Float(src[o11 + 2]) * w11
                        let g = Float(src[o00 + 1]) * w00
                            + Float(src[o01 + 1]) * w01
                            + Float(src[o10 + 1]) * w10
                            + Float(src[o11 + 1]) * w11
                        let b = Float(src[o00]) * w00
                            + Float(src[o01]) * w01
                            + Float(src[o10]) * w10
                            + Float(src[o11]) * w11

                        dst[outOffset] = r * invScale - 1.0
                        dst[outOffset + 1] = g * invScale - 1.0
                        dst[outOffset + 2] = b * invScale - 1.0
                        outOffset += 3
                    }
                }
            }
            initializedCount = inputCount
        }
    }
}

private enum FaceMaskCoreMLContract {
    static let inputName = "face_rgb"
    static let outputName = "probabilities"
    static let inputShape = [1, 224, 224, 3]
    static let packedStrides = [224 * 224 * 3, 224 * 3, 3, 1]
}

private actor FaceMaskCoreMLModelDriver: FaceMaskCoreMLInferenceDriver {
    private let model: MLModel
    private var reusableInput: (array: MLMultiArray, provider: MLDictionaryFeatureProvider)?

    init(model: sending MLModel) throws(FaceMaskCoreMLClassifierError) {
        let inputs = model.modelDescription.inputDescriptionsByName
        let outputs = model.modelDescription.outputDescriptionsByName
        guard let inputDesc = inputs[FaceMaskCoreMLContract.inputName],
              inputDesc.type == .multiArray,
              outputs[FaceMaskCoreMLContract.outputName]?.type == .multiArray else {
            throw .failed
        }
        self.model = model
    }

    func predict(values: [Float]) async throws -> [Float] {
        try Task.checkCancellation()
        guard values.count == FaceMaskCoreMLClassifier.inputCount else {
            throw FaceMaskCoreMLClassifierError.failed
        }
        let slot = try prepareInputSlot(values: values)
        let outputProvider = try await model.prediction(from: slot.provider)
        try Task.checkCancellation()
        guard let outputArray = outputProvider
            .featureValue(for: FaceMaskCoreMLContract.outputName)?
            .multiArrayValue,
            outputArray.count == FaceMaskCoreMLClassifier.outputCount else {
            throw FaceMaskCoreMLClassifierError.failed
        }
        let maskProb = outputArray[[0, 0] as [NSNumber]].floatValue
        let noMaskProb = outputArray[[0, 1] as [NSNumber]].floatValue
        return [maskProb, noMaskProb]
    }

    private func prepareInputSlot(
        values: [Float]
    ) throws -> (array: MLMultiArray, provider: MLDictionaryFeatureProvider) {
        let slot: (array: MLMultiArray, provider: MLDictionaryFeatureProvider)
        if let existing = reusableInput {
            slot = existing
        } else {
            let shape = FaceMaskCoreMLContract.inputShape.map { NSNumber(value: $0) }
            let array = try MLMultiArray(shape: shape, dataType: .float32)
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                FaceMaskCoreMLContract.inputName: MLFeatureValue(multiArray: array)
            ])
            slot = (array, provider)
            reusableInput = slot
        }

        try slot.array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            guard let destination = buffer.baseAddress else {
                throw FaceMaskCoreMLClassifierError.failed
            }
            if strides == FaceMaskCoreMLContract.packedStrides, buffer.count == values.count {
                values.withUnsafeBufferPointer { source in
                    guard let sourceBase = source.baseAddress else { return }
                    memcpy(destination, sourceBase, values.count * MemoryLayout<Float>.stride)
                }
            } else {
                guard strides.count == 4 else {
                    throw FaceMaskCoreMLClassifierError.failed
                }
                let yStride = strides[1]
                let xStride = strides[2]
                let cStride = strides[3]
                var srcIndex = 0
                for y in 0..<FaceMaskCoreMLClassifier.inputHeight {
                    let yOffset = y * yStride
                    for x in 0..<FaceMaskCoreMLClassifier.inputWidth {
                        let xyOffset = yOffset + x * xStride
                        destination[xyOffset] = values[srcIndex]
                        destination[xyOffset + cStride] = values[srcIndex + 1]
                        destination[xyOffset + 2 * cStride] = values[srcIndex + 2]
                        srcIndex += 3
                    }
                }
            }
        }
        return slot
    }
}
