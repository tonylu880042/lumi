// Xcode 26 still imports Core ML without complete concurrency annotations.
// Keep the compatibility shim local: MLModel remains actor-isolated and no
// Core ML object crosses the Sendable driver boundary.
#if canImport(Accelerate)
import Accelerate
#endif
@preconcurrency import CoreML
import Foundation

/// Stable, payload-free failures at the SFace Core ML boundary.
enum SFaceCoreMLInferenceError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case failed

    var description: String { "SFace Core ML inference failed." }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .enum)
    }
}

/// Framework-free driver boundary used by the facade and deterministic tests.
protocol SFaceCoreMLInferenceDriver: Sendable {
    func predict(values: [Float]) async throws -> [Float]
}

/// Packs an aligned BGRA face, invokes AdaFace IR-18, and returns a normalized 512D vector.
struct SFaceCoreMLInference: Sendable {
    static let modelVersion = "adaface-ir18-webface4m-fp16"

    private let driver: any SFaceCoreMLInferenceDriver

    init(driver: any SFaceCoreMLInferenceDriver) {
        self.driver = driver
    }

    init(
        model: sending MLModel
    ) throws(SFaceCoreMLInferenceError) {
        do {
            self.driver = try SFaceCoreMLModelDriver(model: model)
        } catch {
            throw .failed
        }
    }

    func embedding(
        for face: SFaceAlignedFace
    ) async throws -> FaceEmbedding {
        try Task.checkCancellation()

        do {
            let values = try Self.normalizedBGRNCHWValues(from: face)
            try Task.checkCancellation()
            let rawValues = try await driver.predict(values: values)
            try Task.checkCancellation()
            guard rawValues.count == SFaceCoreMLInferenceContract.outputCount,
                  rawValues.allSatisfy(\.isFinite) else {
                throw SFaceCoreMLInferenceError.failed
            }
            return try FaceEmbedding(
                modelVersion: Self.modelVersion,
                components: rawValues
            )
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            // Cancellation wins a race with a generic driver failure.
            if Task.isCancelled {
                throw CancellationError()
            }
            throw SFaceCoreMLInferenceError.failed
        }
    }

    private static func normalizedBGRNCHWValues(
        from face: SFaceAlignedFace
    ) throws(SFaceCoreMLInferenceError) -> [Float] {
        let width = SFaceAlignedFace.outputWidth
        let height = SFaceAlignedFace.outputHeight
        let bytesPerRow = SFaceAlignedFace.outputBytesPerRow
        let planeSize = width * height
        let expectedByteCount = bytesPerRow * height
        guard face.width == width, face.height == height,
              face.bytesPerRow == bytesPerRow,
              face.bytes.count == expectedByteCount else {
            throw .failed
        }

        let totalCount = SFaceCoreMLInferenceContract.inputCount
        let values = [Float](unsafeUninitializedCapacity: totalCount) { destination, initializedCount in
            face.bytes.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
                guard rawBuffer.count == expectedByteCount,
                      let sourceBase = rawBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let destinationBase = destination.baseAddress else {
                    initializedCount = 0
                    return
                }
#if canImport(Accelerate)
                let length = vDSP_Length(planeSize)
                // Camera/SFaceAlignedFace bytes are BGRA; AdaFace expects BGR
                // normalized via (x - 127.5) / 127.5 = x * (1 / 127.5) - 1.0.
                vDSP_vfltu8(sourceBase, 4, destinationBase, 1, length)
                vDSP_vfltu8(sourceBase.advanced(by: 1), 4, destinationBase.advanced(by: planeSize), 1, length)
                vDSP_vfltu8(sourceBase.advanced(by: 2), 4, destinationBase.advanced(by: planeSize * 2), 1, length)
                var scale: Float = 1.0 / 127.5
                var bias: Float = -1.0
                vDSP_vsmsa(destinationBase, 1, &scale, &bias, destinationBase, 1, vDSP_Length(totalCount))
#else
                let invStd: Float = 1.0 / 127.5
                for index in 0..<planeSize {
                    let pixelOffset = index * 4
                    destinationBase[index] = Float(sourceBase[pixelOffset]) * invStd - 1.0
                    destinationBase[planeSize + index] = Float(sourceBase[pixelOffset + 1]) * invStd - 1.0
                    destinationBase[planeSize * 2 + index] = Float(sourceBase[pixelOffset + 2]) * invStd - 1.0
                }
#endif
                initializedCount = totalCount
            }
        }
        guard values.count == totalCount else {
            throw .failed
        }
        return values
    }
}

/// Actor-isolated Core ML bridge. Model loading and bundle policy stay outside
/// this slice; callers pass an already-loaded model through `sending`.
actor SFaceCoreMLModelDriver: SFaceCoreMLInferenceDriver {
    private let model: MLModel
    private var reusableInputs: [(array: MLMultiArray, provider: MLDictionaryFeatureProvider)] = []

    init(
        model: sending MLModel
    ) throws(SFaceCoreMLInferenceError) {
        guard Self.validateModelDescription(model.modelDescription) else {
            throw .failed
        }
        self.model = model
    }

    func predict(values: [Float]) async throws -> [Float] {
        do {
            let slot = try acquireInputSlot(values: values)
            defer { reusableInputs.append(slot) }
            let output = try await model.prediction(from: slot.provider)
            guard output.featureNames == SFaceCoreMLInferenceContract.outputNames,
                  let feature = output.featureValue(
                    for: SFaceCoreMLInferenceContract.outputName
                  ),
                  feature.type == .multiArray,
                  let array = feature.multiArrayValue else {
                throw SFaceCoreMLInferenceError.failed
            }
            return try Self.copyOutput(
                named: SFaceCoreMLInferenceContract.outputName,
                array: array
            )
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            throw SFaceCoreMLInferenceError.failed
        }
    }

    private func acquireInputSlot(
        values: [Float]
    ) throws -> (array: MLMultiArray, provider: MLDictionaryFeatureProvider) {
        guard values.count == SFaceCoreMLInferenceContract.inputCount else {
            throw SFaceCoreMLInferenceError.failed
        }

        let slot: (array: MLMultiArray, provider: MLDictionaryFeatureProvider)
        if let existing = reusableInputs.popLast() {
            slot = existing
        } else {
            let shape = SFaceCoreMLInferenceContract.inputShape.map {
                NSNumber(value: $0)
            }
            let array = try MLMultiArray(shape: shape, dataType: .float32)
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                SFaceCoreMLInferenceContract.inputName:
                    MLFeatureValue(multiArray: array)
            ])
            slot = (array, provider)
        }

        try slot.array.withUnsafeMutableBufferPointer(ofType: Float.self) {
            buffer,
            strides in
            guard strides == SFaceCoreMLInferenceContract.inputStrides,
                  buffer.count == values.count,
                  let destination = buffer.baseAddress else {
                throw SFaceCoreMLInferenceError.failed
            }
            values.withUnsafeBufferPointer { source in
                guard let sourceBase = source.baseAddress else { return }
                memcpy(destination, sourceBase, values.count * MemoryLayout<Float>.stride)
            }
        }
        return slot
    }

    /// Internal regression seam for logical Float32 output copying. Core ML
    /// arrays may expose positive padded strides; physical padding is ignored.
    static func copyOutput(
        named name: String,
        array: MLMultiArray
    ) throws(SFaceCoreMLInferenceError) -> [Float] {
        guard name == SFaceCoreMLInferenceContract.outputName,
              let shape = SFaceCoreMLInferenceContract.exactIntegers(array.shape),
              let strides = SFaceCoreMLInferenceContract.exactIntegers(array.strides),
              array.dataType == .float32,
              shape == SFaceCoreMLInferenceContract.outputShape,
              strides.count == shape.count,
              strides.allSatisfy({ $0 > 0 }),
              array.count == SFaceCoreMLInferenceContract.outputCount else {
            throw .failed
        }

        let values: [Float]
        do {
            values = try array.withUnsafeBufferPointer(ofType: Float.self) { buffer -> [Float] in
                guard checkedMaximumOffset(
                    shape: shape,
                    strides: strides,
                    bufferCount: buffer.count
                ) != nil, let sourceBase = buffer.baseAddress else {
                    throw SFaceCoreMLInferenceError.failed
                }

                let outputCount = SFaceCoreMLInferenceContract.outputCount
                return [Float](unsafeUninitializedCapacity: outputCount) { destination, initializedCount in
                    guard let destinationBase = destination.baseAddress else {
                        initializedCount = 0
                        return
                    }
                    if strides[1] == 1 && (shape[0] == 1 || strides[0] == shape[1]) {
                        memcpy(destinationBase, sourceBase, outputCount * MemoryLayout<Float>.stride)
                    } else {
                        var dstOffset = 0
                        for batch in 0..<shape[0] {
                            let batchBase = batch * strides[0]
                            for index in 0..<shape[1] {
                                destinationBase[dstOffset] = sourceBase[batchBase + index * strides[1]]
                                dstOffset += 1
                            }
                        }
                    }
                    initializedCount = outputCount
                }
            }
        } catch let error as SFaceCoreMLInferenceError {
            throw error
        } catch {
            throw .failed
        }
        guard values.count == SFaceCoreMLInferenceContract.outputCount,
              values.allSatisfy(\.isFinite) else {
            throw .failed
        }
        return values
    }

    private static func checkedMaximumOffset(
        shape: [Int],
        strides: [Int],
        bufferCount: Int
    ) -> Int? {
        guard shape.count == 2, strides.count == 2, bufferCount > 0 else {
            return nil
        }

        var maximum = 0
        for index in shape.indices {
            guard shape[index] > 0, strides[index] > 0,
                  let term = checkedMultiply(strides[index], shape[index] - 1),
                  let next = checkedAdd(maximum, term) else {
                return nil
            }
            maximum = next
        }
        return maximum < bufferCount ? maximum : nil
    }

    private static func checkedMultiply(_ lhs: Int, _ rhs: Int) -> Int? {
        let result = lhs.multipliedReportingOverflow(by: rhs)
        return result.overflow ? nil : result.partialValue
    }

    private static func checkedAdd(_ lhs: Int, _ rhs: Int) -> Int? {
        let result = lhs.addingReportingOverflow(rhs)
        return result.overflow ? nil : result.partialValue
    }

    private static func validateModelDescription(_ model: MLModelDescription) -> Bool {
        let inputs = model.inputDescriptionsByName
        guard Set(inputs.keys) == SFaceCoreMLInferenceContract.inputNames,
              let input = inputs[SFaceCoreMLInferenceContract.inputName],
              input.type == .multiArray,
              let inputConstraint = input.multiArrayConstraint,
              SFaceCoreMLInferenceContract.exactIntegers(inputConstraint.shape)
                == SFaceCoreMLInferenceContract.inputShape,
              inputConstraint.dataType == .float32 else {
            return false
        }

        let outputs = model.outputDescriptionsByName
        guard Set(outputs.keys) == SFaceCoreMLInferenceContract.outputNames,
              let output = outputs[SFaceCoreMLInferenceContract.outputName],
              output.type == .multiArray,
              let outputConstraint = output.multiArrayConstraint else {
            return false
        }
        return SFaceCoreMLInferenceContract.exactIntegers(outputConstraint.shape)
                == SFaceCoreMLInferenceContract.outputShape
            && outputConstraint.dataType == .float32
    }
}

private enum SFaceCoreMLInferenceContract {
    static let inputName = "input"
    static let inputNames = Set([inputName])
    static let inputShape = [1, 3, 112, 112]
    static let inputCount = inputShape.reduce(1, *)
    static let inputStrides = [inputCount, 112 * 112, 112, 1]

    static let outputName = "embedding"
    static let outputNames = Set([outputName])
    static let outputShape = [1, 512]
    static let outputCount = outputShape.reduce(1, *)

    static func exactIntegers(_ values: [NSNumber]) -> [Int]? {
        var integers: [Int] = []
        integers.reserveCapacity(values.count)
        for value in values {
            guard value.doubleValue.isFinite,
                  let integer = Int(exactly: value),
                  Double(integer) == value.doubleValue else {
                return nil
            }
            integers.append(integer)
        }
        return integers
    }
}
