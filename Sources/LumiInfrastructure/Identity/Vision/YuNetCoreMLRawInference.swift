// Xcode 26 still imports MLModel without complete concurrency annotations.
// Keep that compatibility shim local: MLModel stays actor-isolated and no
// Core ML object crosses the Sendable driver boundary.
#if canImport(Accelerate)
import Accelerate
#endif
@preconcurrency import CoreML
import Foundation

/// Stable, payload-free failures at the YuNet Core ML raw-output boundary.
enum YuNetCoreMLRawInferenceError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case failed

    var description: String { "YuNet Core ML raw inference failed." }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .enum)
    }
}

/// Framework-free driver boundary used by the facade and deterministic tests.
/// Core ML objects remain inside the concrete actor implementation.
protocol YuNetCoreMLRawInferenceDriver: Sendable {
    func predict(values: [Float]) async throws -> [YuNetRawTensor]
}

/// Validates the YuNet input contract and canonicalizes raw Core ML outputs.
///
/// The facade is a value so callers can move it between concurrency domains.
/// The concrete Core ML driver is an actor, keeping its non-Sendable `MLModel`
/// and all SDK feature values isolated while prediction is in flight.
struct YuNetCoreMLRawInference: Sendable {
    private let driver: any YuNetCoreMLRawInferenceDriver

    init(driver: any YuNetCoreMLRawInferenceDriver) {
        self.driver = driver
    }

    init(
        model: sending MLModel
    ) throws(YuNetCoreMLRawInferenceError) {
        do {
            self.driver = try YuNetCoreMLModelDriver(model: model)
        } catch {
            throw .failed
        }
    }

    func predict(
        _ input: YuNetVImagePreprocessorOutput
    ) async throws -> [YuNetRawTensor] {
        try Task.checkCancellation()
        // This internal boundary is intentionally fail-closed: preprocessor
        // output values must remain finite bytes before entering Core ML.
        guard input.values.count == YuNetCoreMLRawInferenceContract.inputCount,
              input.isValidatedByteRange || Self.isValidByteRange(input.values) else {
            throw YuNetCoreMLRawInferenceError.failed
        }

        do {
            let tensors = try await driver.predict(values: input.values)
            try Task.checkCancellation()
            return try Self.canonicalize(tensors)
        } catch let cancellation as CancellationError {
            // Caller cancellation is a control-flow signal, not an adapter
            // failure. Preserve the original error unchanged.
            throw cancellation
        } catch {
            // If cancellation races a generic driver failure, cancellation
            // wins and the SDK error remains private.
            if Task.isCancelled {
                throw CancellationError()
            }
            throw YuNetCoreMLRawInferenceError.failed
        }
    }

    private static func canonicalize(_ tensors: [YuNetRawTensor])
        throws(YuNetCoreMLRawInferenceError) -> [YuNetRawTensor] {
        guard tensors.count == YuNetCoreMLRawInferenceContract.outputSpecs.count
        else {
            throw .failed
        }

        var tensorsByName: [String: YuNetRawTensor] = [:]
        for tensor in tensors {
            guard YuNetCoreMLRawInferenceContract.outputSpecs.contains(where: {
                $0.name == tensor.name
            }),
                  tensorsByName[tensor.name] == nil else {
                throw .failed
            }
            tensorsByName[tensor.name] = tensor
        }

        var canonical: [YuNetRawTensor] = []
        canonical.reserveCapacity(YuNetCoreMLRawInferenceContract.outputSpecs.count)
        for spec in YuNetCoreMLRawInferenceContract.outputSpecs {
            guard let tensor = tensorsByName[spec.name],
                  tensor.shape == spec.shape,
                  tensor.values.count == spec.count,
                  Self.allFinite(tensor.values) else {
                throw .failed
            }
            canonical.append(tensor)
        }
        return canonical
    }

    private static func isValidByteRange(_ values: [Float]) -> Bool {
        guard !values.isEmpty else { return true }
#if canImport(Accelerate)
        var sum: Float = 0
        var minimum: Float = 0
        var maximum: Float = 0
        let count = vDSP_Length(values.count)
        vDSP_sve(values, 1, &sum, count)
        guard sum.isFinite else { return false }
        vDSP_minv(values, 1, &minimum, count)
        vDSP_maxv(values, 1, &maximum, count)
        return minimum >= 0 && maximum <= 255
#else
        return values.allSatisfy { $0.isFinite && (0...255).contains($0) }
#endif
    }

    private static func allFinite(_ values: [Float]) -> Bool {
        guard !values.isEmpty else { return true }
#if canImport(Accelerate)
        var sum: Float = 0
        vDSP_sve(values, 1, &sum, vDSP_Length(values.count))
        if sum.isFinite { return true }
        return values.allSatisfy(\.isFinite)
#else
        return values.allSatisfy(\.isFinite)
#endif
    }
}

/// Actor-isolated Core ML bridge. Model loading and bundle policy stay outside
/// this slice; callers pass an already-loaded model through the `sending`
/// initializer.
actor YuNetCoreMLModelDriver: YuNetCoreMLRawInferenceDriver {
    private let model: MLModel
    private var reusableInputs: [(array: MLMultiArray, provider: MLDictionaryFeatureProvider)] = []

    init(
        model: sending MLModel
    ) throws(YuNetCoreMLRawInferenceError) {
        // Validate metadata once; each prediction validates the returned data.
        guard Self.validateModelDescription(model.modelDescription) else {
            throw .failed
        }
        self.model = model
    }

    func predict(values: [Float]) async throws -> [YuNetRawTensor] {
        do {
            let slot = try acquireInputSlot(values: values)
            defer { reusableInputs.append(slot) }
            let output = try await model.prediction(from: slot.provider)
            guard output.featureNames == YuNetCoreMLRawInferenceContract.outputNames else {
                throw YuNetCoreMLRawInferenceError.failed
            }

            return try Self.copyOutputs(from: output)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            throw YuNetCoreMLRawInferenceError.failed
        }
    }

    private func acquireInputSlot(
        values: [Float]
    ) throws -> (array: MLMultiArray, provider: MLDictionaryFeatureProvider) {
        guard values.count == YuNetCoreMLRawInferenceContract.inputCount else {
            throw YuNetCoreMLRawInferenceError.failed
        }

        let slot: (array: MLMultiArray, provider: MLDictionaryFeatureProvider)
        if let existing = reusableInputs.popLast() {
            slot = existing
        } else {
            // Use the iOS 17 imported [NSNumber] initializer explicitly. The
            // [Int] shaped-array convenience is newer than this package's target.
            let shape = YuNetCoreMLRawInferenceContract.inputShape.map { NSNumber(value: $0) }
            let array = try MLMultiArray(shape: shape, dataType: .float32)
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                YuNetCoreMLRawInferenceContract.inputName: MLFeatureValue(multiArray: array)
            ])
            slot = (array, provider)
        }

        try slot.array.withUnsafeMutableBufferPointer(ofType: Float.self) {
            buffer,
            strides in
            guard strides == YuNetCoreMLRawInferenceContract.inputStrides,
                  buffer.count == values.count,
                  let destination = buffer.baseAddress else {
                throw YuNetCoreMLRawInferenceError.failed
            }
            values.withUnsafeBufferPointer { source in
                guard let sourceBase = source.baseAddress else { return }
                memcpy(destination, sourceBase, values.count * MemoryLayout<Float>.stride)
            }
        }
        return slot
    }

    private static func copyOutputs(from provider: any MLFeatureProvider)
        throws -> [YuNetRawTensor] {
        try YuNetCoreMLRawInferenceContract.outputSpecs.map { spec in
            guard let feature = provider.featureValue(for: spec.name),
                  feature.type == .multiArray,
                  let array = feature.multiArrayValue else {
                throw YuNetCoreMLRawInferenceError.failed
            }
            return try copyOutput(named: spec.name, array: array)
        }
    }

    static func copyOutput(
        named name: String,
        array: MLMultiArray
    ) throws -> YuNetRawTensor {
        guard let spec = YuNetCoreMLRawInferenceContract.outputSpecs.first(where: {
            $0.name == name
        }) else {
            throw YuNetCoreMLRawInferenceError.failed
        }
        guard let shape = YuNetCoreMLRawInferenceContract.exactIntegers(array.shape),
              let strides = YuNetCoreMLRawInferenceContract.exactIntegers(array.strides),
              array.dataType == .float32,
              shape == spec.shape,
              strides.count == shape.count,
              strides.allSatisfy({ $0 > 0 }),
              array.count == spec.count else {
            throw YuNetCoreMLRawInferenceError.failed
        }

        let values = try array.withUnsafeBufferPointer(ofType: Float.self) { buffer -> [Float] in
            guard checkedMaximumOffset(
                shape: spec.shape,
                strides: strides,
                bufferCount: buffer.count
            ) != nil, let sourceBase = buffer.baseAddress else {
                throw YuNetCoreMLRawInferenceError.failed
            }

            let batches = spec.shape[0]
            let cells = spec.shape[1]
            let channels = spec.shape[2]
            let stride0 = strides[0]
            let stride1 = strides[1]
            let stride2 = strides[2]
            let floatSize = MemoryLayout<Float>.stride

            return [Float](unsafeUninitializedCapacity: spec.count) { destination, initializedCount in
                guard let destinationBase = destination.baseAddress else {
                    initializedCount = 0
                    return
                }
                if stride2 == 1 && stride1 == channels && (batches == 1 || stride0 == cells * channels) {
                    memcpy(destinationBase, sourceBase, spec.count * floatSize)
                } else if stride2 == 1 {
                    let rowBytes = channels * floatSize
                    var dstOffset = 0
                    for batch in 0..<batches {
                        let batchBase = batch * stride0
                        for cell in 0..<cells {
                            memcpy(
                                destinationBase.advanced(by: dstOffset),
                                sourceBase.advanced(by: batchBase + cell * stride1),
                                rowBytes
                            )
                            dstOffset += channels
                        }
                    }
                } else {
                    var dstOffset = 0
                    for batch in 0..<batches {
                        let batchBase = batch * stride0
                        for cell in 0..<cells {
                            let cellBase = batchBase + cell * stride1
                            for channel in 0..<channels {
                                destinationBase[dstOffset] = sourceBase[cellBase + channel * stride2]
                                dstOffset += 1
                            }
                        }
                    }
                }
                initializedCount = spec.count
            }
        }
        guard values.count == spec.count else {
            throw YuNetCoreMLRawInferenceError.failed
        }
        return YuNetRawTensor(name: spec.name, shape: spec.shape, values: values)
    }

    private static func checkedMaximumOffset(
        shape: [Int],
        strides: [Int],
        bufferCount: Int
    ) -> Int? {
        guard shape.count == 3, strides.count == 3, bufferCount > 0 else {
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
        let inputDescriptions = model.inputDescriptionsByName
        guard Set(inputDescriptions.keys) == [YuNetCoreMLRawInferenceContract.inputName],
              let input = inputDescriptions[YuNetCoreMLRawInferenceContract.inputName],
              input.type == .multiArray,
              let inputConstraint = input.multiArrayConstraint,
              YuNetCoreMLRawInferenceContract.exactIntegers(inputConstraint.shape)
                    == YuNetCoreMLRawInferenceContract.inputShape,
              inputConstraint.dataType == .float32 else {
            return false
        }

        let outputDescriptions = model.outputDescriptionsByName
        guard Set(outputDescriptions.keys) == YuNetCoreMLRawInferenceContract.outputNames
        else {
            return false
        }

        return YuNetCoreMLRawInferenceContract.outputSpecs.allSatisfy { spec in
            guard let output = outputDescriptions[spec.name],
                  output.type == .multiArray,
                  let constraint = output.multiArrayConstraint else {
                return false
            }
            return YuNetCoreMLRawInferenceContract.exactIntegers(constraint.shape) == spec.shape
                && constraint.dataType == .float32
        }
    }
}

/// One source of truth for the Core ML feature contract and graph order.
private enum YuNetCoreMLRawInferenceContract {
    static let targetDimension = YuNetLetterboxTransform.targetDimension
    static let inputName = "input"
    static let inputShape = [1, 3, targetDimension, targetDimension]
    static let inputCount = inputShape.reduce(1, *)
    static let inputStrides = [inputCount, targetDimension * targetDimension, targetDimension, 1]

    struct OutputSpec {
        let name: String
        let shape: [Int]

        var count: Int { shape.reduce(1, *) }
    }

    // Preserve the pinned converter's graph order. Core ML feature providers
    // expose a name set, so no dictionary order is ever relied upon.
    static let outputSpecs: [OutputSpec] = ["cls", "obj", "bbox", "kps"].flatMap { group in
        [8, 16, 32].map { stride in
            let cells = (targetDimension / stride) * (targetDimension / stride)
            let channels = group == "bbox" ? 4 : (group == "kps" ? 10 : 1)
            return OutputSpec(
                name: "\(group)_\(stride)",
                shape: [1, cells, channels]
            )
        }
    }

    static let outputNames = Set(outputSpecs.map(\.name))

    static func exactIntegers(_ values: [NSNumber]) -> [Int]? {
        var integers: [Int] = []
        integers.reserveCapacity(values.count)
        for value in values {
            guard value.doubleValue.isFinite,
                  let integer = Int(exactly: value) else {
                return nil
            }
            integers.append(integer)
        }
        return integers
    }
}
