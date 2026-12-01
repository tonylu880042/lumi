import Foundation
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("Brute-force cosine face matcher")
struct BruteForceCosineFaceMatcherTests {
    @Test("returns top two distinct members and their ambiguity margin")
    func returnsTopTwoEvidence() throws {
        let query = try FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0])
        let memberA = try MemberID(rawValue: "member-a")
        let memberB = try MemberID(rawValue: "member-b")
        let samples = [
            try StoredFaceEmbeddingSample(
                memberID: memberA,
                embedding: FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0])
            ),
            try StoredFaceEmbeddingSample(
                memberID: memberB,
                embedding: FaceEmbedding(modelVersion: "sface-4.10.0", components: [0.8, 0.6])
            )
        ]

        let evidence = try BruteForceCosineFaceMatcher().evidence(for: query, against: samples)

        #expect(evidence.bestCandidate?.memberID == memberA)
        #expect(evidence.bestCandidate?.cosineSimilarity == 1)
        #expect(evidence.secondCandidate?.memberID == memberB)
        #expect(abs((evidence.margin ?? 0) - 0.2) < 0.000_001)
    }

    @Test("uses only the best sample per member when producing top two")
    func aggregatesSamplesByMember() throws {
        let query = try FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0])
        let memberA = try MemberID(rawValue: "member-a")
        let memberB = try MemberID(rawValue: "member-b")
        let samples = [
            try sample(memberA, [0.7, 0.714_142]),
            try sample(memberA, [1, 0]),
            try sample(memberB, [0.9, 0.435_89])
        ]

        let evidence = try BruteForceCosineFaceMatcher().evidence(for: query, against: samples)

        #expect(evidence.bestCandidate?.memberID == memberA)
        #expect(evidence.secondCandidate?.memberID == memberB)
    }

    @Test("developer sample scores retain each member and enrollment sample index")
    func sampleScoresPreserveMemberAssociation() throws {
        let query = try FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0])
        let memberA = try MemberID(rawValue: "member-a")
        let memberB = try MemberID(rawValue: "member-b")
        let samples = [
            try sample(memberA, [0.8, 0.6]),
            try sample(memberB, [0.6, 0.8]),
            try sample(memberA, [1, 0]),
            try StoredFaceEmbeddingSample(
                memberID: memberB,
                embedding: FaceEmbedding(modelVersion: "other-model", components: [1, 0])
            ),
            try sample(memberB, [0, 1]),
        ]

        let evidence = try BruteForceCosineFaceMatcher().evidence(
            for: query, against: samples, includeSampleSimilarities: true
        )

        #expect(evidence.bestCandidate?.memberID == memberA)
        #expect(evidence.sampleSimilarities.map { ($0.memberID.rawValue, $0.sampleIndex) }
            .map { "\($0.0):\($0.1)" }
            == ["member-a:1", "member-b:1", "member-a:2", "member-b:2"])
        #expect(abs(evidence.sampleSimilarities[0].similarity - 0.8) < 0.000_001)
        #expect(abs(evidence.sampleSimilarities[2].similarity - 1.0) < 0.000_001)
        let ordinary = try BruteForceCosineFaceMatcher().evidence(for: query, against: samples)
        #expect(ordinary.sampleSimilarities.isEmpty)
        #expect(ordinary.bestCandidate == evidence.bestCandidate)
    }

    @Test("exposes a query's own gallery score even when its identity is outside Top-2")
    func exposesNonTopTwoGroundTruthScore() throws {
        let query = try FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0])
        let truth = try MemberID(rawValue: "truth")
        let first = try MemberID(rawValue: "first")
        let second = try MemberID(rawValue: "second")
        let samples = [
            try sample(truth, [0.2, 0.98]),
            try sample(truth, [0.3, 0.954]),
            try sample(first, [1, 0]),
            try sample(second, [0.8, 0.6]),
        ]
        let maxEvidence = try BruteForceCosineFaceMatcher(scoringStrategy: .maxSample).evidence(
            for: query,
            against: samples,
            trackingMemberID: truth
        )
        #expect(maxEvidence.bestCandidate?.memberID == first)
        #expect(maxEvidence.secondCandidate?.memberID == second)
        #expect(abs((maxEvidence.trackedSimilarity ?? 0) - 0.3) < 0.001)

        let hybridEvidence = try BruteForceCosineFaceMatcher().evidence(
            for: query,
            against: samples,
            trackingMemberID: truth
        )
        #expect(hybridEvidence.bestCandidate?.memberID == first)
        #expect(hybridEvidence.secondCandidate?.memberID == second)
        #expect(abs((hybridEvidence.trackedSimilarity ?? 0) - 0.270) < 0.002)
    }

    @Test("hybrid centroid scoring damps a single dirty outlier sample so consistent members win")
    func hybridCentroidDampsSingleDirtyOutlier() throws {
        let query = try FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0])
        let consistentMember = try MemberID(rawValue: "consistent")
        let noisyMember = try MemberID(rawValue: "noisy")
        let samples = [
            // Consistent member: all 3 samples tightly around query (~0.85)
            try sample(consistentMember, [0.85, 0.526_78]),
            try sample(consistentMember, [0.86, 0.510_29]),
            try sample(consistentMember, [0.84, 0.542_59]),
            // Noisy member: 2 unrelated samples + 1 lucky/dirty outlier sample (0.90)
            try sample(noisyMember, [0.1, 0.994_99]),
            try sample(noisyMember, [0.15, 0.988_69]),
            try sample(noisyMember, [0.90, 0.435_89]),
        ]

        let maxEvidence = try BruteForceCosineFaceMatcher(scoringStrategy: .maxSample)
            .evidence(for: query, against: samples)
        #expect(maxEvidence.bestCandidate?.memberID == noisyMember)

        let hybridEvidence = try BruteForceCosineFaceMatcher()
            .evidence(for: query, against: samples)
        #expect(hybridEvidence.bestCandidate?.memberID == consistentMember)
        #expect(hybridEvidence.secondCandidate?.memberID == noisyMember)
        #expect((hybridEvidence.margin ?? 0) > 0.15)
    }

    @Test("normalizedCentroid computes unit-length mean embedding for compatible samples")
    func normalizedCentroidComputesUnitMean() throws {
        let first = try FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0])
        let second = try FaceEmbedding(modelVersion: "sface-4.10.0", components: [0, 1])

        let centroid = FaceEmbedding.normalizedCentroid(of: [first, second])

        #expect(centroid != nil)
        #expect(abs((centroid?.cosineSimilarity(with: first) ?? 0) - 0.707_106_78) < 0.000_1)
        #expect(abs((centroid?.cosineSimilarity(with: second) ?? 0) - 0.707_106_78) < 0.000_1)
        #expect(FaceEmbedding.normalizedCentroid(of: []) == nil)
    }

    @Test("ignores samples from another model version")
    func ignoresIncompatibleModelVersion() throws {
        let query = try FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0])
        let memberID = try MemberID(rawValue: "member-a")
        let incompatible = try StoredFaceEmbeddingSample(
            memberID: memberID,
            embedding: FaceEmbedding(modelVersion: "intel-0095", components: [1, 0])
        )

        let evidence = try BruteForceCosineFaceMatcher().evidence(
            for: query,
            against: [incompatible]
        )

        #expect(evidence.bestCandidate == nil)
        #expect(evidence.secondCandidate == nil)
        #expect(evidence.margin == nil)
    }

    @Test("rejects a same-model sample with a different dimension")
    func rejectsDimensionMismatch() throws {
        let query = try FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0])
        let memberID = try MemberID(rawValue: "member-a")
        let malformed = try StoredFaceEmbeddingSample(
            memberID: memberID,
            embedding: FaceEmbedding(modelVersion: "sface-4.10.0", components: [1, 0, 0])
        )

        #expect(throws: FaceMatcherError.dimensionMismatch(expected: 2, actual: 3)) {
            try BruteForceCosineFaceMatcher().evidence(for: query, against: [malformed])
        }
    }

    @Test("ranks five enrollment samples for each of eight hundred members")
    func ranksFourThousandSamples() throws {
        let dimension = 128
        let query = try FaceEmbedding(
            modelVersion: "sface-4.10.0",
            components: [1] + Array(repeating: 0, count: dimension - 1)
        )
        let expectedID = try MemberID(rawValue: "member-0799")
        var samples: [StoredFaceEmbeddingSample] = []
        samples.reserveCapacity(4_000)

        for memberIndex in 0..<800 {
            let memberID = try MemberID(rawValue: String(format: "member-%04d", memberIndex))
            for sampleIndex in 0..<5 {
                var components = Array(repeating: Float(0), count: dimension)
                components[0] = memberIndex == 799 ? 1 : Float(memberIndex + 1) / 1_000
                components[(memberIndex + sampleIndex) % (dimension - 1) + 1] = 1
                samples.append(try StoredFaceEmbeddingSample(
                    memberID: memberID,
                    embedding: FaceEmbedding(
                        modelVersion: "sface-4.10.0",
                        components: components
                    )
                ))
            }
        }

        let evidence = try BruteForceCosineFaceMatcher().evidence(for: query, against: samples)

        #expect(samples.count == 4_000)
        #expect(evidence.bestCandidate?.memberID == expectedID)
        #expect(evidence.secondCandidate != nil)
    }

    @Test("ranks five enrollment samples for each of one thousand members with 256 dimensions")
    func ranksFiveThousandSamples256Dimensions() throws {
        let dimension = 256
        let query = try FaceEmbedding(
            modelVersion: "intel-0095",
            components: [1] + Array(repeating: 0, count: dimension - 1)
        )
        let expectedID = try MemberID(rawValue: "member-0999")
        var samples: [StoredFaceEmbeddingSample] = []
        samples.reserveCapacity(5_000)

        for memberIndex in 0..<1_000 {
            let memberID = try MemberID(rawValue: String(format: "member-%04d", memberIndex))
            for sampleIndex in 0..<5 {
                var components = Array(repeating: Float(0), count: dimension)
                components[0] = memberIndex == 999 ? 1 : Float(memberIndex + 1) / 1_500
                components[(memberIndex + sampleIndex) % (dimension - 1) + 1] = 1
                samples.append(try StoredFaceEmbeddingSample(
                    memberID: memberID,
                    embedding: FaceEmbedding(
                        modelVersion: "intel-0095",
                        components: components
                    )
                ))
            }
        }

        let evidence = try BruteForceCosineFaceMatcher().evidence(for: query, against: samples)

        #expect(samples.count == 5_000)
        #expect(evidence.bestCandidate?.memberID == expectedID)
        #expect(evidence.secondCandidate != nil)
    }

    @Test("rejects empty, zero, and non-finite embeddings")
    func rejectsInvalidEmbeddings() {
        #expect(throws: FaceEmbeddingError.empty) {
            try FaceEmbedding(modelVersion: "sface-4.10.0", components: [])
        }
        #expect(throws: FaceEmbeddingError.zeroMagnitude) {
            try FaceEmbedding(modelVersion: "sface-4.10.0", components: [0, 0])
        }
        #expect(throws: FaceEmbeddingError.nonFinite) {
            try FaceEmbedding(modelVersion: "sface-4.10.0", components: [.nan, 0])
        }
    }

    private func sample(_ memberID: MemberID, _ components: [Float]) throws -> StoredFaceEmbeddingSample {
        try StoredFaceEmbeddingSample(
            memberID: memberID,
            embedding: FaceEmbedding(modelVersion: "sface-4.10.0", components: components)
        )
    }
}
