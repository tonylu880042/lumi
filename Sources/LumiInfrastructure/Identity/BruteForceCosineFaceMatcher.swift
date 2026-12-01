#if canImport(Accelerate)
import Accelerate
#endif
import Foundation
import LumiDomain

enum FaceEmbeddingError: Error, Equatable, Sendable {
    case empty
    case nonFinite
    case zeroMagnitude
}

/// Model-versioned, L2-normalized embedding owned by Infrastructure.
struct FaceEmbedding: Equatable, Sendable {
    let modelVersion: String
    let components: [Float]

    init(modelVersion: String, components: [Float]) throws(FaceEmbeddingError) {
        guard !components.isEmpty else { throw .empty }

        let squaredMagnitude: Float
#if canImport(Accelerate)
        var dot: Float = 0
        vDSP_dotpr(components, 1, components, 1, &dot, vDSP_Length(components.count))
        squaredMagnitude = dot
#else
        guard components.allSatisfy(\.isFinite) else { throw .nonFinite }
        squaredMagnitude = components.reduce(Float.zero) { partial, component in
            partial + component * component
        }
#endif
        guard squaredMagnitude.isFinite else { throw .nonFinite }
        guard squaredMagnitude > 0 else { throw .zeroMagnitude }

        try self.init(
            modelVersion: modelVersion,
            validatedComponents: components,
            squaredMagnitude: squaredMagnitude
        )
    }

    init(
        modelVersion: String,
        validatedComponents components: [Float],
        squaredMagnitude: Float
    ) throws(FaceEmbeddingError) {
        guard !components.isEmpty else { throw .empty }
        guard squaredMagnitude.isFinite else { throw .nonFinite }
        guard squaredMagnitude > 0 else { throw .zeroMagnitude }

        self.modelVersion = modelVersion
        if squaredMagnitude == 1 {
            self.components = components
        } else {
            var magnitude = sqrt(squaredMagnitude)
#if canImport(Accelerate)
            let count = components.count
            self.components = [Float](unsafeUninitializedCapacity: count) { destination, initializedCount in
                guard let destinationBase = destination.baseAddress else {
                    initializedCount = 0
                    return
                }
                vDSP_vsdiv(components, 1, &magnitude, destinationBase, 1, vDSP_Length(count))
                initializedCount = count
            }
#else
            self.components = components.map { $0 / magnitude }
#endif
        }
    }

    func cosineSimilarity(with other: FaceEmbedding) -> Double? {
        guard modelVersion == other.modelVersion,
              components.count == other.components.count else {
            return nil
        }
        let similarity: Double
#if canImport(Accelerate)
        var dotProduct: Float = 0
        vDSP_dotpr(
            components, 1,
            other.components, 1,
            &dotProduct,
            vDSP_Length(components.count)
        )
        similarity = Double(dotProduct)
#else
        similarity = zip(components, other.components).reduce(Double.zero) {
            partial, pair in
            partial + Double(pair.0) * Double(pair.1)
        }
#endif
        guard similarity.isFinite else { return nil }
        return min(1, max(-1, similarity))
    }

    /// Computes the L2-normalized centroid of compatible embeddings.
    /// Returns `nil` when empty, mismatched in modelVersion/dimension, or
    /// canceling to zero magnitude.
    static func normalizedCentroid(of embeddings: [FaceEmbedding]) -> FaceEmbedding? {
        guard let first = embeddings.first else { return nil }
        let modelVersion = first.modelVersion
        let dimension = first.components.count
        guard dimension > 0 else { return nil }

        if embeddings.count == 1 {
            return first
        }

        var sum = Array(repeating: Float.zero, count: dimension)
        for embedding in embeddings {
            guard embedding.modelVersion == modelVersion,
                  embedding.components.count == dimension else {
                return nil
            }
            for index in 0..<dimension {
                sum[index] += embedding.components[index]
            }
        }
        return try? FaceEmbedding(modelVersion: modelVersion, components: sum)
    }
}

struct StoredFaceEmbeddingSample: Equatable, Sendable {
    let memberID: MemberID
    let embedding: FaceEmbedding
}

struct FaceMatchCandidate: Equatable, Sendable {
    let memberID: MemberID
    let cosineSimilarity: Double
}

/// Developer-only query-to-gallery diagnostic. The index is within the
/// member's version-compatible samples in the gallery's stored order.
struct FaceMatchSampleSimilarity: Equatable, Sendable {
    let memberID: MemberID
    let sampleIndex: Int
    let similarity: Double
}

struct FaceMatchEvidence: Equatable, Sendable {
    let bestCandidate: FaceMatchCandidate?
    let secondCandidate: FaceMatchCandidate?
    /// Debug validation only: max score for the declared ground-truth member.
    /// Derived from the existing matching scan; no second embedding or scan.
    let trackedSimilarity: Double?
    /// Empty unless explicitly requested by an opt-in validation capture.
    let sampleSimilarities: [FaceMatchSampleSimilarity]

    var margin: Double? {
        guard let bestCandidate, let secondCandidate else { return nil }
        return bestCandidate.cosineSimilarity - secondCandidate.cosineSimilarity
    }
}

enum FaceMatcherError: Error, Equatable, Sendable {
    case dimensionMismatch(expected: Int, actual: Int)
}

/// Exact linear cosine ranking for the current store-sized gallery.
///
/// It returns evidence only. Acceptance thresholds, ambiguity requirements,
/// quality gates, and temporal confirmation remain the Domain confidence
/// policy's responsibility and require store validation data.
struct BruteForceCosineFaceMatcher: Sendable {
    enum ScoringStrategy: Equatable, Sendable {
        /// Ranks each member by their single highest-scoring sample.
        case maxSample
        /// Blends each member's L2-normalized centroid similarity with their
        /// best individual sample so a single noisy sample cannot hijack top-1.
        case hybridCentroid(centroidWeight: Double = 0.6)
    }

    private struct MemberAccumulator {
        var maxSimilarity: Double
        var sumDotProducts: Double
        var sumComponents: [Float]
        var sampleCount: Int
    }

    let scoringStrategy: ScoringStrategy

    init(scoringStrategy: ScoringStrategy = .hybridCentroid()) {
        self.scoringStrategy = scoringStrategy
    }

    func evidence(
        for query: FaceEmbedding,
        against samples: [StoredFaceEmbeddingSample],
        trackingMemberID: MemberID? = nil,
        includeSampleSimilarities: Bool = false
    ) throws(FaceMatcherError) -> FaceMatchEvidence {
        let dimension = query.components.count
        let usesCentroid: Bool
        switch scoringStrategy {
        case .maxSample:
            usesCentroid = false
        case .hybridCentroid:
            usesCentroid = true
        }

        var accumulatorsByMember: [MemberID: MemberAccumulator] = [:]
        var sampleIndices: [MemberID: Int] = [:]
        var sampleSimilarities: [FaceMatchSampleSimilarity] = []
        if includeSampleSimilarities {
            sampleSimilarities.reserveCapacity(samples.count)
        }

        for sample in samples where sample.embedding.modelVersion == query.modelVersion {
            guard sample.embedding.components.count == dimension else {
                throw .dimensionMismatch(
                    expected: dimension,
                    actual: sample.embedding.components.count
                )
            }

            let rawDot: Double
#if canImport(Accelerate)
            var dotProduct: Float = 0
            vDSP_dotpr(
                query.components, 1,
                sample.embedding.components, 1,
                &dotProduct,
                vDSP_Length(dimension)
            )
            rawDot = Double(dotProduct)
#else
            rawDot = zip(query.components, sample.embedding.components)
                .reduce(Double.zero) { partial, pair in
                    partial + Double(pair.0) * Double(pair.1)
                }
#endif
            let clampedSimilarity = min(1, max(-1, rawDot))

            if var existing = accumulatorsByMember[sample.memberID] {
                existing.maxSimilarity = max(existing.maxSimilarity, clampedSimilarity)
                existing.sampleCount += 1
                if usesCentroid {
                    existing.sumDotProducts += rawDot
                    for index in 0..<dimension {
                        existing.sumComponents[index] += sample.embedding.components[index]
                    }
                }
                accumulatorsByMember[sample.memberID] = existing
            } else {
                accumulatorsByMember[sample.memberID] = MemberAccumulator(
                    maxSimilarity: clampedSimilarity,
                    sumDotProducts: rawDot,
                    sumComponents: usesCentroid ? sample.embedding.components : [],
                    sampleCount: 1
                )
            }

            if includeSampleSimilarities {
                let index = sampleIndices[sample.memberID, default: 0] + 1
                sampleIndices[sample.memberID] = index
                sampleSimilarities.append(FaceMatchSampleSimilarity(
                    memberID: sample.memberID,
                    sampleIndex: index,
                    similarity: clampedSimilarity
                ))
            }
        }

        var scoreByMember: [MemberID: Double] = [:]
        scoreByMember.reserveCapacity(accumulatorsByMember.count)
        for (memberID, accumulator) in accumulatorsByMember {
            scoreByMember[memberID] = Self.finalScore(
                for: accumulator,
                strategy: scoringStrategy
            )
        }

        var bestCandidate: FaceMatchCandidate?
        var secondCandidate: FaceMatchCandidate?
        for (memberID, similarity) in scoreByMember {
            let candidate = FaceMatchCandidate(memberID: memberID, cosineSimilarity: similarity)
            if let currentBest = bestCandidate {
                if Self.isHigherRanked(candidate, than: currentBest) {
                    secondCandidate = currentBest
                    bestCandidate = candidate
                } else if let currentSecond = secondCandidate {
                    if Self.isHigherRanked(candidate, than: currentSecond) {
                        secondCandidate = candidate
                    }
                } else {
                    secondCandidate = candidate
                }
            } else {
                bestCandidate = candidate
            }
        }

        return FaceMatchEvidence(
            bestCandidate: bestCandidate,
            secondCandidate: secondCandidate,
            trackedSimilarity: trackingMemberID.flatMap { scoreByMember[$0] },
            sampleSimilarities: sampleSimilarities
        )
    }

    private static func finalScore(
        for accumulator: MemberAccumulator,
        strategy: ScoringStrategy
    ) -> Double {
        guard accumulator.sampleCount > 1 else {
            return accumulator.maxSimilarity
        }
        switch strategy {
        case .maxSample:
            return accumulator.maxSimilarity
        case let .hybridCentroid(centroidWeight):
            let clampedWeight = min(1, max(0, centroidWeight))
            let squaredNorm: Float
#if canImport(Accelerate)
            var sumOfSquares: Float = 0
            vDSP_svesq(
                accumulator.sumComponents, 1,
                &sumOfSquares,
                vDSP_Length(accumulator.sumComponents.count)
            )
            squaredNorm = sumOfSquares
#else
            squaredNorm = accumulator.sumComponents.reduce(Float.zero) { partial, value in
                partial + value * value
            }
#endif
            guard squaredNorm.isFinite, squaredNorm > 0 else {
                return accumulator.maxSimilarity
            }
            let centroidSimilarity = min(
                1,
                max(-1, accumulator.sumDotProducts / Double(sqrt(squaredNorm)))
            )
            let hybrid = clampedWeight * centroidSimilarity
                + (1 - clampedWeight) * accumulator.maxSimilarity
            return min(1, max(-1, hybrid))
        }
    }

    private static func isHigherRanked(
        _ lhs: FaceMatchCandidate,
        than rhs: FaceMatchCandidate
    ) -> Bool {
        if lhs.cosineSimilarity == rhs.cosineSimilarity {
            return lhs.memberID.rawValue < rhs.memberID.rawValue
        }
        return lhs.cosineSimilarity > rhs.cosineSimilarity
    }
}
