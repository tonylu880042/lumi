import CoreML
import Foundation
@testable import LumiInfrastructure
import Testing

@Suite("SFace Core ML inference", .serialized)
struct SFaceCoreMLInferenceTests {
    @Test("converts BGRA pixels to exact normalized BGR NCHW in [-1, 1] and ignores alpha")
    func convertsBGRAtoNormalizedBGRNCHWAndIgnoresAlpha() async throws {
        let first = try makeAlignedFace(alpha: { x, y in
            UInt8((x + y) & 0xFF)
        })
        let second = try makeAlignedFace(alpha: { x, y in
            UInt8(255 - ((x * 3 + y * 5) & 0xFF))
        })
        let firstDriver = RecordingDriver(outputs: Self.normalizedFixture)
        let secondDriver = RecordingDriver(outputs: Self.normalizedFixture)
        let firstInference = SFaceCoreMLInference(driver: firstDriver)
        let secondInference = SFaceCoreMLInference(driver: secondDriver)

        _ = try await firstInference.embedding(for: first)
        _ = try await secondInference.embedding(for: second)

        let firstValues = try #require(await firstDriver.receivedValues)
        let secondValues = try #require(await secondDriver.receivedValues)
        #expect(firstValues == secondValues)
        #expect(firstValues.count == Self.inputCount)
        for (actual, expected) in zip(firstValues, Self.expectedNormalizedBGRValues) {
            #expect(abs(actual - expected) < 0.000_01)
        }
    }

    @Test("normalizes exactly 512 outputs and preserves the AdaFace IR-18 model version")
    func normalizesOutputAndUsesPinnedModelVersion() async throws {
        let driver = RecordingDriver(
            outputs: [3, 4] + Array(repeating: Float.zero, count: 510)
        )
        let inference = SFaceCoreMLInference(driver: driver)

        let embedding = try await inference.embedding(for: makeAlignedFace())

        #expect(embedding.modelVersion == SFaceCoreMLInference.modelVersion)
        #expect(embedding.modelVersion == "adaface-ir18-webface4m-fp16")
        #expect(embedding.components.count == 512)
        #expect(abs(embedding.components[0] - 0.6) < 0.000_001)
        #expect(abs(embedding.components[1] - 0.8) < 0.000_001)
        #expect(embedding.components.dropFirst(2).allSatisfy { $0 == 0 })
    }

    @Test("rejects malformed, non-finite, and zero output vectors")
    func rejectsMalformedOutputs() async throws {
        let malformed: [[Float]] = [
            Array(repeating: 1, count: 511),
            [Float.nan] + Array(repeating: 1, count: 511),
            Array(repeating: Float.zero, count: 512)
        ]

        for output in malformed {
            let inference = SFaceCoreMLInference(
                driver: RecordingDriver(outputs: output)
            )
            await #expect(throws: SFaceCoreMLInferenceError.failed) {
                _ = try await inference.embedding(for: makeAlignedFace())
            }
        }
    }

    @Test("redacts generic driver failures to one fixed error")
    func redactsDriverFailure() async throws {
        let inference = SFaceCoreMLInference(driver: FailingDriver())

        do {
            _ = try await inference.embedding(for: makeAlignedFace())
            Issue.record("expected driver failure")
        } catch let error as SFaceCoreMLInferenceError {
            #expect(error == .failed)
            #expect(String(describing: error) == "SFace Core ML inference failed.")
            #expect(String(reflecting: error) == "SFace Core ML inference failed.")
            #expect(Mirror(reflecting: error).children.isEmpty)
            #expect(!String(reflecting: error).contains(FailingDriver.marker))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test("preserves direct driver cancellation")
    func preservesDirectCancellation() async throws {
        let inference = SFaceCoreMLInference(driver: CancellationDriver())

        await #expect(throws: CancellationError.self) {
            _ = try await inference.embedding(for: makeAlignedFace())
        }
    }

    @Test("pre-cancellation does not call the driver")
    func rejectsPreCancellationBeforeDriver() async throws {
        let driver = RecordingDriver(outputs: Self.normalizedFixture)
        let inference = SFaceCoreMLInference(driver: driver)
        let face = try makeAlignedFace()
        let task = Task {
            withUnsafeCurrentTask { currentTask in
                currentTask?.cancel()
            }
            _ = try await inference.embedding(for: face)
        }

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(await driver.callCount == 0)
    }

    @Test("preserves caller cancellation while the driver is suspended")
    func preservesCallerCancellation() async throws {
        let driver = SuspendedDriver()
        let inference = SFaceCoreMLInference(driver: driver)
        let face = try makeAlignedFace()
        let task = Task {
            _ = try await inference.embedding(for: face)
        }

        await driver.waitForStart()
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("caller cancellation wins when the driver throws a generic failure")
    func cancellationWinsGenericDriverFailure() async throws {
        let driver = GenericFailureAfterCancellationDriver()
        let inference = SFaceCoreMLInference(driver: driver)
        let face = try makeAlignedFace()
        let task = Task {
            _ = try await inference.embedding(for: face)
        }

        await driver.waitForStart()
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("copies logical values from a padded output stride")
    func copiesPaddedOutputStride() throws {
        let array = try makePaddedOutputArray()

        let values = try SFaceCoreMLModelDriver.copyOutput(
            named: "embedding",
            array: array
        )

        #expect(values == (0..<512).map(Float.init))
    }

    @Test("keeps the facade, error, and embedding Sendable")
    func valuesAreSendable() throws {
        let inference = SFaceCoreMLInference(
            driver: RecordingDriver(outputs: Self.normalizedFixture)
        )
        acceptsSendable(inference)
        acceptsSendable(SFaceCoreMLInferenceError.failed)
        acceptsSendable(
            try FaceEmbedding(
                modelVersion: SFaceCoreMLInference.modelVersion,
                components: [1]
            )
        )
    }

    @Test("compiles and executes the bundled AdaFaceIR18 Core ML package")
    func executesBundledAdaFaceModelPackage() async throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let packageURL = repositoryRoot
            .appendingPathComponent("App/LumiApp/Resources/Models/AdaFaceIR18.mlpackage")
        let compiledURL = try await MLModel.compileModel(at: packageURL)
        defer { try? FileManager.default.removeItem(at: compiledURL) }
        let model = try await MLModel.load(
            contentsOf: compiledURL,
            configuration: MLModelConfiguration()
        )
        let inference = try SFaceCoreMLInference(model: model)

        let embedding = try await inference.embedding(for: makeAlignedFace())

        #expect(embedding.modelVersion == "adaface-ir18-webface4m-fp16")
        #expect(embedding.components.count == 512)
        let allFinite = embedding.components.allSatisfy(\.isFinite)
        #expect(allFinite)
        let normSquared = embedding.components.reduce(Float.zero) { $0 + $1 * $1 }
        #expect(abs(normSquared - 1.0) < 0.001)
    }

    private static let inputPlaneSize = 112 * 112
    private static let inputCount = inputPlaneSize * 3
    private static let normalizedFixture = [
        Float(1), Float(0)
    ] + Array(repeating: Float.zero, count: 510)
    private static let expectedNormalizedBGRValues =
        Array(repeating: (Float(11) - 127.5) / 127.5, count: inputPlaneSize)
        + Array(repeating: (Float(22) - 127.5) / 127.5, count: inputPlaneSize)
        + Array(repeating: (Float(33) - 127.5) / 127.5, count: inputPlaneSize)

    private func makeAlignedFace(
        alpha: (Int, Int) -> UInt8 = { _, _ in 255 }
    ) throws -> SFaceAlignedFace {
        let width = 112
        let height = 112
        var bytes = Array(repeating: UInt8.zero, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                bytes[offset] = 11
                bytes[offset + 1] = 22
                bytes[offset + 2] = 33
                bytes[offset + 3] = alpha(x, y)
            }
        }
        let frame = try CameraFrame(
            bytes: Data(bytes),
            width: width,
            height: height,
            bytesPerRow: width * 4,
            orientation: .upright
        )
        let landmarks = try canonicalLandmarks()
        return try SFaceAlignmentCropper().crop(
            frame: frame,
            landmarks: landmarks
        )
    }

    private func canonicalLandmarks() throws -> SFaceAlignmentLandmarks {
        let points = [
            (38.2946, 51.6963),
            (73.5318, 51.5014),
            (56.0252, 71.7366),
            (41.5493, 92.3655),
            (70.7299, 92.2041)
        ]
        let values = try zip(SFaceAlignmentLandmarkRole.allCases, points).map {
            role,
            point in
            (
                role,
                try NormalizedPoint(
                    x: point.0 / 112,
                    y: 1 - point.1 / 112
                )
            )
        }
        return try SFaceAlignmentLandmarks(
            points: Dictionary(uniqueKeysWithValues: values)
        )
    }

    private func makePaddedOutputArray() throws -> MLMultiArray {
        let physicalCount = 1024
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: physicalCount)
        for index in 0..<physicalCount {
            buffer[index] = -999
        }
        for index in 0..<512 {
            buffer[index * 2] = Float(index)
        }

        return try MLMultiArray(
            dataPointer: UnsafeMutableRawPointer(buffer),
            shape: [1, 512],
            dataType: .float32,
            strides: [1024, 2],
            deallocator: { pointer in
                pointer.assumingMemoryBound(to: Float.self).deallocate()
            }
        )
    }
}

private actor RecordingDriver: SFaceCoreMLInferenceDriver {
    private let outputs: [Float]
    private(set) var receivedValues: [Float]?
    private(set) var callCount = 0

    init(outputs: [Float]) {
        self.outputs = outputs
    }

    func predict(values: [Float]) async throws -> [Float] {
        callCount += 1
        receivedValues = values
        return outputs
    }
}

private actor FailingDriver: SFaceCoreMLInferenceDriver {
    static let marker = "sface-driver-secret-marker"

    func predict(values: [Float]) async throws -> [Float] {
        _ = values
        struct InjectedFailure: Error {
            let marker: String
        }
        throw InjectedFailure(marker: Self.marker)
    }
}

private actor CancellationDriver: SFaceCoreMLInferenceDriver {
    func predict(values: [Float]) async throws -> [Float] {
        _ = values
        throw CancellationError()
    }
}

private actor SuspendedDriver: SFaceCoreMLInferenceDriver {
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var cancellationRequested = false
    private var resultContinuation: CheckedContinuation<[Float], Error>?

    func predict(values: [Float]) async throws -> [Float] {
        _ = values
        started = true
        startWaiter?.resume()
        startWaiter = nil

        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<[Float], Error>) in
                if cancellationRequested {
                    continuation.resume(throwing: CancellationError())
                } else {
                    resultContinuation = continuation
                }
            }
        }, onCancel: {
            Task { await self.cancelWithCancellationError() }
        })
    }

    func waitForStart() async {
        if started { return }

        await withCheckedContinuation { continuation in
            startWaiter = continuation
        }
    }

    private func cancelWithCancellationError() {
        cancellationRequested = true
        resultContinuation?.resume(throwing: CancellationError())
        resultContinuation = nil
    }
}

private actor GenericFailureAfterCancellationDriver: SFaceCoreMLInferenceDriver {
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var cancellationRequested = false
    private var resultContinuation: CheckedContinuation<[Float], Error>?

    func predict(values: [Float]) async throws -> [Float] {
        _ = values
        started = true
        startWaiter?.resume()
        startWaiter = nil

        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<[Float], Error>) in
                if cancellationRequested {
                    continuation.resume(throwing: GenericFailure())
                } else {
                    resultContinuation = continuation
                }
            }
        }, onCancel: {
            Task { await self.cancelWithGenericFailure() }
        })
    }

    func waitForStart() async {
        if started { return }

        await withCheckedContinuation { continuation in
            startWaiter = continuation
        }
    }

    private func cancelWithGenericFailure() {
        cancellationRequested = true
        resultContinuation?.resume(throwing: GenericFailure())
        resultContinuation = nil
    }

    private struct GenericFailure: Error {}
}

private func acceptsSendable<T: Sendable>(_ value: T) {
    _ = value
}
