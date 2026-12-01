import Foundation

/// Stable, payload-free failures at the SFace alignment boundary.
enum SFaceAlignmentCropperError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case failed

    var description: String { "SFace alignment crop failed." }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .enum)
    }
}

/// The owned, framework-neutral result of SFace's five-point alignment.
///
/// Pixels are top-left-origin, row-major BGRA8 bytes. Keeping the camera's
/// BGRA layout here deliberately defers alpha removal and BGR/RGB graph-order
/// selection to the later SFace inference adapter.
struct SFaceAlignedFace: Equatable, Sendable {
    static let outputWidth = 112
    static let outputHeight = 112
    static let outputBytesPerRow = outputWidth * 4

    let bytes: Data
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let geometry: SFaceAlignmentGeometry?

    fileprivate init(bytes: Data, geometry: SFaceAlignmentGeometry?) {
        self.bytes = bytes
        self.width = Self.outputWidth
        self.height = Self.outputHeight
        self.bytesPerRow = Self.outputBytesPerRow
        self.geometry = geometry
    }
}

/// Axis-aligned envelope of the affine 112×112 output's four source corners.
/// It is diagnostic geometry, not a rectangular crop operation.
struct SFacePixelEnvelope: Equatable, Sendable {
    let minX: Double
    let minY: Double
    let maxX: Double
    let maxY: Double
}

struct SFaceAlignmentGeometry: Equatable, Sendable {
    let sourceEnvelope: SFacePixelEnvelope
    let clippedEnvelope: SFacePixelEnvelope
}

/// Pure five-point SFace alignment and 112×112 crop.
///
/// This is a source-equivalent continuous implementation of OpenCV Zoo's
/// pinned `FaceRecognizerSF.alignCrop` geometry. It uses OpenCV's reference
/// points and an analytic 2×2 Procrustes solution numerically equivalent to
/// the source's SVD for full-rank landmark sets. Sampling follows the
/// `warpAffine(..., INTER_LINEAR)` inverse map with a zero constant border;
/// byte-for-byte parity with OpenCV's fixed-point interpolation tables remains
/// a real-model/fixture validation gate for the next integration slice.
struct SFaceAlignmentCropper: Sendable {
    private static let destinationPoints: [(x: Double, y: Double)] = [
        (38.2946, 51.6963),
        (73.5318, 51.5014),
        (56.0252, 71.7366),
        (41.5493, 92.3655),
        (70.7299, 92.2041)
    ]

    // OpenCV 4.10.0 uses these rounded destination means in its source.
    private static let destinationMean = (x: 56.0262, y: 71.9008)

    init() {}

    func crop(
        frame: CameraFrame,
        landmarks: SFaceAlignmentLandmarks,
        includeGeometry: Bool = false
    ) throws(SFaceAlignmentCropperError) -> SFaceAlignedFace {
        do {
            let sourcePoints = try Self.sourcePoints(
                landmarks: landmarks,
                width: frame.width,
                height: frame.height
            )
            let transform = try Self.similarityTransform(sourcePoints)
            let bytes = try Self.render(frame: frame, transform: transform)
            return SFaceAlignedFace(
                bytes: bytes,
                geometry: includeGeometry
                    ? Self.geometry(transform: transform, frame: frame) : nil
            )
        } catch {
            throw .failed
        }
    }

    private static func geometry(
        transform: AffineTransform,
        frame: CameraFrame
    ) -> SFaceAlignmentGeometry? {
        let determinant = transform.a * transform.d - transform.b * transform.c
        guard determinant.isFinite, abs(determinant) > 1e-12 else { return nil }
        let inverseA = transform.d / determinant
        let inverseB = -transform.b / determinant
        let inverseC = -transform.c / determinant
        let inverseD = transform.a / determinant
        let width = Double(SFaceAlignedFace.outputWidth - 1)
        let height = Double(SFaceAlignedFace.outputHeight - 1)
        let corners = [(0.0, 0.0), (width, 0.0),
                       (width, height), (0.0, height)].map { x, y in
            let dx = x - transform.tx
            let dy = y - transform.ty
            return (inverseA * dx + inverseB * dy,
                    inverseC * dx + inverseD * dy)
        }
        guard corners.allSatisfy({ $0.0.isFinite && $0.1.isFinite }),
              let minX = corners.map(\.0).min(),
              let minY = corners.map(\.1).min(),
              let maxX = corners.map(\.0).max(),
              let maxY = corners.map(\.1).max() else { return nil }
        let source = SFacePixelEnvelope(
            minX: minX, minY: minY, maxX: maxX, maxY: maxY
        )
        let clipped = SFacePixelEnvelope(
            minX: min(Double(frame.width), max(0, minX)),
            minY: min(Double(frame.height), max(0, minY)),
            maxX: min(Double(frame.width), max(0, maxX)),
            maxY: min(Double(frame.height), max(0, maxY))
        )
        return SFaceAlignmentGeometry(
            sourceEnvelope: source,
            clippedEnvelope: clipped
        )
    }

    private struct AffineTransform: Sendable {
        let a: Double
        let b: Double
        let c: Double
        let d: Double
        let tx: Double
        let ty: Double
    }

    private static func sourcePoints(
        landmarks: SFaceAlignmentLandmarks,
        width: Int,
        height: Int
    ) throws(SFaceAlignmentCropperError) -> [(x: Double, y: Double)] {
        guard width > 0, height > 0,
              let widthValue = Double(exactly: width),
              let heightValue = Double(exactly: height),
              widthValue.isFinite, heightValue.isFinite else {
            throw .failed
        }

        let points = landmarks.openCVAlignCropOrder.map { point in
            (
                x: point.x * widthValue,
                y: (1 - point.y) * heightValue
            )
        }
        guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            throw .failed
        }
        return points
    }

    private static func similarityTransform(
        _ source: [(x: Double, y: Double)]
    ) throws(SFaceAlignmentCropperError) -> AffineTransform {
        guard source.count == destinationPoints.count else {
            throw .failed
        }

        let sourceMean = (
            x: source.reduce(0) { $0 + $1.x } / 5,
            y: source.reduce(0) { $0 + $1.y } / 5
        )
        guard sourceMean.x.isFinite, sourceMean.y.isFinite else {
            throw .failed
        }

        var denominator = 0.0
        var alphaNumerator = 0.0
        var betaNumerator = 0.0
        for (src, dst) in zip(source, destinationPoints) {
            let srcX = src.x - sourceMean.x
            let srcY = src.y - sourceMean.y
            let dstX = dst.x - destinationMean.x
            let dstY = dst.y - destinationMean.y
            denominator += srcX * srcX + srcY * srcY
            alphaNumerator += dstX * srcX + dstY * srcY
            betaNumerator += dstY * srcX - dstX * srcY
        }
        guard denominator.isFinite, alphaNumerator.isFinite,
              betaNumerator.isFinite, denominator > 1e-12 else {
            throw .failed
        }

        // A proper 2D similarity has matrix [[alpha, -beta], [beta, alpha]].
        // These constrained least-squares coefficients are the analytic
        // full-rank equivalent of OpenCV's U·D·Vᵀ SVD result; reflections are
        // not introduced because the fitted transform is restricted to proper
        // rotation plus uniform scale.
        let alpha = alphaNumerator / denominator
        let beta = betaNumerator / denominator
        let determinant = alpha * alpha + beta * beta
        guard alpha.isFinite, beta.isFinite,
              determinant.isFinite, determinant > 1e-24 else {
            throw .failed
        }

        let translation = (
            x: destinationMean.x - (alpha * sourceMean.x
                - beta * sourceMean.y),
            y: destinationMean.y - (beta * sourceMean.x
                + alpha * sourceMean.y)
        )
        guard translation.x.isFinite, translation.y.isFinite else {
            throw .failed
        }

        return AffineTransform(
            a: alpha,
            b: -beta,
            c: beta,
            d: alpha,
            tx: translation.x,
            ty: translation.y
        )
    }

    private static func render(
        frame: CameraFrame,
        transform: AffineTransform
    ) throws(SFaceAlignmentCropperError) -> Data {
        let determinant = transform.a * transform.d
            - transform.b * transform.c
        guard determinant.isFinite, abs(determinant) > 1e-12 else {
            throw .failed
        }

        let inverse = (
            a: transform.d / determinant,
            b: -transform.b / determinant,
            c: -transform.c / determinant,
            d: transform.a / determinant
        )
        guard [inverse.a, inverse.b, inverse.c, inverse.d]
            .allSatisfy(\.isFinite) else {
            throw .failed
        }

        let outputCount = SFaceAlignedFace.outputHeight * SFaceAlignedFace.outputBytesPerRow
        var output = Data(count: outputCount)
        let frameWidth = frame.width
        let frameHeight = frame.height
        let frameWidthDouble = Double(frameWidth)
        let frameHeightDouble = Double(frameHeight)
        let bytesPerRow = frame.bytesPerRow
        let (requiredSourceBytes, sourceOverflow) = bytesPerRow.multipliedReportingOverflow(
            by: frameHeight
        )
        guard !sourceOverflow, requiredSourceBytes <= frame.bytes.count else {
            throw .failed
        }

        do {
            try frame.bytes.withUnsafeBytes { sourceRawBuffer in
                guard let sourceBase = sourceRawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    throw SFaceAlignmentCropperError.failed
                }
                try output.withUnsafeMutableBytes { outputRawBuffer in
                    guard let destinationBase = outputRawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                        throw SFaceAlignmentCropperError.failed
                    }

                    let outWidth = SFaceAlignedFace.outputWidth
                    let outHeight = SFaceAlignedFace.outputHeight
                    let outStride = SFaceAlignedFace.outputBytesPerRow
                    let maxInteriorX = frameWidth - 1
                    let maxInteriorY = frameHeight - 1

                    for destinationY in 0..<outHeight {
                        let deltaY = Double(destinationY) - transform.ty
                        let rowBaseX = inverse.b * deltaY - inverse.a * transform.tx
                        let rowBaseY = inverse.d * deltaY - inverse.c * transform.tx
                        let outputRowOffset = destinationY * outStride

                        for destinationX in 0..<outWidth {
                            let dx = Double(destinationX)
                            let sourceX = rowBaseX + inverse.a * dx
                            let sourceY = rowBaseY + inverse.c * dx
                            guard sourceX.isFinite, sourceY.isFinite else {
                                throw SFaceAlignmentCropperError.failed
                            }
                            guard sourceX >= -1, sourceX < frameWidthDouble,
                                  sourceY >= -1, sourceY < frameHeightDouble else {
                                continue
                            }

                            let floorX = sourceX.rounded(.down)
                            let floorY = sourceY.rounded(.down)
                            let x0 = Int(floorX)
                            let y0 = Int(floorY)
                            let xWeight = sourceX - floorX
                            let yWeight = sourceY - floorY
                            let oneMinusX = 1.0 - xWeight
                            let oneMinusY = 1.0 - yWeight
                            let w00 = oneMinusX * oneMinusY
                            let w10 = xWeight * oneMinusY
                            let w01 = oneMinusX * yWeight
                            let w11 = xWeight * yWeight
                            let outputOffset = outputRowOffset + destinationX * 4

                            if x0 >= 0 && x0 < maxInteriorX && y0 >= 0 && y0 < maxInteriorY {
                                let row0 = y0 * bytesPerRow + x0 * 4
                                let row1 = row0 + bytesPerRow
                                let p00 = sourceBase.advanced(by: row0)
                                let p10 = sourceBase.advanced(by: row0 + 4)
                                let p01 = sourceBase.advanced(by: row1)
                                let p11 = sourceBase.advanced(by: row1 + 4)

                                let b = Double(p00[0]) * w00 + Double(p10[0]) * w10 + Double(p01[0]) * w01 + Double(p11[0]) * w11
                                let g = Double(p00[1]) * w00 + Double(p10[1]) * w10 + Double(p01[1]) * w01 + Double(p11[1]) * w11
                                let r = Double(p00[2]) * w00 + Double(p10[2]) * w10 + Double(p01[2]) * w01 + Double(p11[2]) * w11
                                let a = Double(p00[3]) * w00 + Double(p10[3]) * w10 + Double(p01[3]) * w01 + Double(p11[3]) * w11

                                destinationBase[outputOffset] = UInt8(max(0, min(255, b.rounded())))
                                destinationBase[outputOffset + 1] = UInt8(max(0, min(255, g.rounded())))
                                destinationBase[outputOffset + 2] = UInt8(max(0, min(255, r.rounded())))
                                destinationBase[outputOffset + 3] = UInt8(max(0, min(255, a.rounded())))
                            } else {
                                let x0Valid = x0 >= 0 && x0 < frameWidth
                                let x1Valid = (x0 + 1) >= 0 && (x0 + 1) < frameWidth
                                let y0Valid = y0 >= 0 && y0 < frameHeight
                                let y1Valid = (y0 + 1) >= 0 && (y0 + 1) < frameHeight
                                let row0Offset = y0 * bytesPerRow
                                let row1Offset = (y0 + 1) * bytesPerRow
                                let col0Offset = x0 * 4
                                let col1Offset = (x0 + 1) * 4

                                for channel in 0..<4 {
                                    let v00 = (x0Valid && y0Valid) ? Double(sourceBase[row0Offset + col0Offset + channel]) : 0
                                    let v10 = (x1Valid && y0Valid) ? Double(sourceBase[row0Offset + col1Offset + channel]) : 0
                                    let v01 = (x0Valid && y1Valid) ? Double(sourceBase[row1Offset + col0Offset + channel]) : 0
                                    let v11 = (x1Valid && y1Valid) ? Double(sourceBase[row1Offset + col1Offset + channel]) : 0
                                    let value = v00 * w00 + v10 * w10 + v01 * w01 + v11 * w11
                                    destinationBase[outputOffset + channel] = UInt8(max(0, min(255, value.rounded())))
                                }
                            }
                        }
                    }
                }
            }
        } catch {
            throw .failed
        }
        return output
    }
}
