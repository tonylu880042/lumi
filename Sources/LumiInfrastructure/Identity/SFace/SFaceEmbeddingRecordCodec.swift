#if canImport(Accelerate)
import Accelerate
#endif
import Foundation

/// Stable, payload-free failure for the SFace embedding record codec.
enum SFaceEmbeddingRecordCodecError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case failed

    var description: String {
        "SFace embedding record codec failed."
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .enum)
    }
}

/// Deterministic binary representation for one versioned SFace embedding.
///
/// The model version is stored in SQLite's adjacent text column, so the
/// payload is exactly 128 IEEE754 Float32 values in little-endian order with
/// no header or checksum.
struct SFaceEmbeddingRecordCodec: Sendable {
    static let modelVersion = SFaceCoreMLInference.modelVersion
    static let componentCount = 128
    static let byteCount = 512

    init() {}

    static func encode(
        _ embedding: FaceEmbedding
    ) throws(SFaceEmbeddingRecordCodecError) -> Data {
        guard embedding.modelVersion == modelVersion,
              embedding.components.count == componentCount,
              embedding.components.allSatisfy(\.isFinite) else {
            throw .failed
        }

        let payload: Data
#if _endian(little)
        payload = embedding.components.withUnsafeBytes { bytes in
            Data(bytes)
        }
#else
        var buffer = Data(capacity: byteCount)
        for component in embedding.components {
            var littleEndianBits = component.bitPattern.littleEndian
            withUnsafeBytes(of: &littleEndianBits) { bytes in
                buffer.append(contentsOf: bytes)
            }
        }
        payload = buffer
#endif

        guard payload.count == byteCount else {
            throw .failed
        }
        return payload
    }

    static func decode(
        _ data: Data,
        modelVersion: String
    ) throws(SFaceEmbeddingRecordCodecError) -> FaceEmbedding {
        guard modelVersion == Self.modelVersion,
              data.count == byteCount else {
            throw .failed
        }

        let components = [Float](unsafeUninitializedCapacity: componentCount) { destination, initializedCount in
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                guard bytes.count == byteCount,
                      let sourceBase = bytes.baseAddress,
                      let destinationBase = destination.baseAddress else {
                    initializedCount = 0
                    return
                }
#if _endian(little)
                memcpy(destinationBase, sourceBase, byteCount)
#else
                for index in 0..<componentCount {
                    let offset = index * 4
                    let bits = UInt32(bytes[offset])
                        | (UInt32(bytes[offset + 1]) << 8)
                        | (UInt32(bytes[offset + 2]) << 16)
                        | (UInt32(bytes[offset + 3]) << 24)
                    destinationBase[index] = Float(bitPattern: bits)
                }
#endif
                initializedCount = componentCount
            }
        }

        guard components.count == componentCount else {
            throw .failed
        }

        let squaredMagnitude: Float
#if canImport(Accelerate)
        var dot: Float = 0
        vDSP_dotpr(components, 1, components, 1, &dot, vDSP_Length(componentCount))
        squaredMagnitude = dot
#else
        guard components.allSatisfy(\.isFinite) else {
            throw .failed
        }
        squaredMagnitude = components.reduce(Float.zero) { $0 + $1 * $1 }
#endif
        guard squaredMagnitude.isFinite, squaredMagnitude > 0 else {
            throw .failed
        }

        do {
            return try FaceEmbedding(
                modelVersion: modelVersion,
                validatedComponents: components,
                squaredMagnitude: squaredMagnitude
            )
        } catch {
            throw .failed
        }
    }
}
