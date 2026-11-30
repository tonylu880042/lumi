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
    func evidence(
        for query: FaceEmbedding,
        against samples: [StoredFaceEmbeddingSample],
        trackingMemberID: MemberID? = nil,
        includeSampleSimilarities: Bool = false
    ) throws(FaceMatcherError) -> FaceMatchEvidence {
        var bestByMember: [MemberID: Double] = [:]
        var sampleIndices: [MemberID: Int] = [:]
        var sampleSimilarities: [FaceMatchSampleSimilarity] = []
        if includeSampleSimilarities {
            sampleSimilarities.reserveCapacity(samples.count)
        }

        for sample in samples where sample.embedding.modelVersion == query.modelVersion {
            guard sample.embedding.components.count == query.components.count else {
                throw .dimensionMismatch(
                    expected: query.components.count,
                    actual: sample.embedding.components.count
                )
            }

            let similarity: Double
#if canImport(Accelerate)
            var dotProduct: Float = 0
            vDSP_dotpr(
                query.components, 1,
                sample.embedding.components, 1,
                &dotProduct,
                vDSP_Length(query.components.count)
            )
            similarity = Double(dotProduct)
#else
            similarity = zip(query.components, sample.embedding.components)
                .reduce(Double.zero) { partial, pair in
                    partial + Double(pair.0) * Double(pair.1)
                }
#endif
            bestByMember[sample.memberID] = max(
                bestByMember[sample.memberID] ?? -1,
                min(1, max(-1, similarity))
            )
            if includeSampleSimilarities {
                let index = sampleIndices[sample.memberID, default: 0] + 1
                sampleIndices[sample.memberID] = index
                sampleSimilarities.append(FaceMatchSampleSimilarity(
                    memberID: sample.memberID,
                    sampleIndex: index,
                    similarity: min(1, max(-1, similarity))
                ))
            }
        }

        var bestCandidate: FaceMatchCandidate?
        var secondCandidate: FaceMatchCandidate?
        for (memberID, similarity) in bestByMember {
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
            trackedSimilarity: trackingMemberID.flatMap { bestByMember[$0] },
            sampleSimilarities: sampleSimilarities
        )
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
