import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
#if canImport(SQLite3)
import SQLite3
#endif
import Testing

@Suite("SQLite face embedding store")
struct SQLiteFaceEmbeddingStoreTests {
    @Test("one recognition sequence reuses decoded gallery and refreshes after local or external updates")
    func perSequenceGallerySnapshotInvalidation() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let otherConnection = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let firstMember = try MemberID(rawValue: "first")
        let secondMember = try MemberID(rawValue: "second")
        let embedding = try makeEmbedding(axis: 0)
        try await store.save(memberID: firstMember, embedding: embedding, createdAt: .now)

        let first = try await store.sFaceGallerySnapshot(reusing: nil)
        let second = try await store.sFaceGallerySnapshot(reusing: first.snapshot)
        let third = try await store.sFaceGallerySnapshot(reusing: second.snapshot)
        #expect(first.wasLoaded)
        #expect(!second.wasLoaded)
        #expect(!third.wasLoaded)
        #expect(third.snapshot.samples.count == 1)

        try await store.save(memberID: secondMember, embedding: embedding, createdAt: .now)
        let afterLocalWrite = try await store.sFaceGallerySnapshot(reusing: third.snapshot)
        #expect(afterLocalWrite.wasLoaded)
        #expect(afterLocalWrite.snapshot.samples.count == 2)

        try await otherConnection.deleteRecords(for: firstMember)
        let afterExternalWrite = try await store.sFaceGallerySnapshot(
            reusing: afterLocalWrite.snapshot
        )
        #expect(afterExternalWrite.wasLoaded)
        #expect(afterExternalWrite.snapshot.samples.map(\.memberID) == [secondMember])
    }

    @Test("store-level gallery cache reuses decoded samples across sequences and invalidates on writes")
    func crossSequenceGalleryCacheReusesAndInvalidates() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let otherConnection = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let firstMember = try MemberID(rawValue: "first")
        let secondMember = try MemberID(rawValue: "second")
        let embedding = try makeEmbedding(axis: 0)
        try await store.save(memberID: firstMember, embedding: embedding, createdAt: .now)

        let firstSequence = try await store.sFaceGallerySnapshot(reusing: nil)
        let secondSequence = try await store.sFaceGallerySnapshot(reusing: nil)
        #expect(firstSequence.wasLoaded)
        #expect(!secondSequence.wasLoaded)
        #expect(secondSequence.snapshot.samples.map(\.memberID) == [firstMember])

        try await store.save(memberID: secondMember, embedding: embedding, createdAt: .now)
        let afterLocalWrite = try await store.sFaceGallerySnapshot(reusing: nil)
        #expect(afterLocalWrite.wasLoaded)
        #expect(afterLocalWrite.snapshot.samples.count == 2)

        try await otherConnection.deleteRecords(for: firstMember)
        let afterExternalWrite = try await store.sFaceGallerySnapshot(reusing: nil)
        #expect(afterExternalWrite.wasLoaded)
        #expect(afterExternalWrite.snapshot.samples.map(\.memberID) == [secondMember])
    }

    @Test("enrolledSFaceMemberCount counts distinct SFace members without decoding embeddings")
    func enrolledSFaceMemberCountCountsDistinctSFaceMembers() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let firstMember = try MemberID(rawValue: "member-a")
        let secondMember = try MemberID(rawValue: "member-b")
        let otherModelMember = try MemberID(rawValue: "member-other")
        let embedding = try makeEmbedding(axis: 0)

        #expect(try await store.enrolledSFaceMemberCount() == 0)

        try await store.save(memberID: firstMember, embedding: embedding, createdAt: .now)
        try await store.save(memberID: firstMember, embedding: embedding, createdAt: .now)
        try await store.save(memberID: secondMember, embedding: embedding, createdAt: .now)
        try await store.save(FaceEmbeddingRecord(
            memberID: otherModelMember,
            modelVersion: "other-model",
            embedding: Data([1, 2, 3]),
            createdAt: .now
        ))

        #expect(try await store.enrolledSFaceMemberCount() == 2)
    }

    @Test("stores multiple opaque samples with model version")
    func storesMultipleSamples() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let memberID = try MemberID(rawValue: "member-001")
        let first = FaceEmbeddingRecord(
            memberID: memberID,
            modelVersion: "sface-opencv-zoo-4.10.0-fp32",
            embedding: Data([1, 2, 3]),
            createdAt: Date(timeIntervalSince1970: 100)
        )
        let second = FaceEmbeddingRecord(
            memberID: memberID,
            modelVersion: "sface-opencv-zoo-4.10.0-fp32",
            embedding: Data([4, 5, 6]),
            createdAt: Date(timeIntervalSince1970: 200)
        )

        try await store.save(first)
        try await store.save(second)

        let records = try await store.records(for: memberID)
        #expect(records == [first, second])
    }

    @Test("deletes every sample for a member without affecting another member")
    func deletesMemberSamples() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let firstMember = try MemberID(rawValue: "member-001")
        let secondMember = try MemberID(rawValue: "member-002")
        let firstRecord = FaceEmbeddingRecord(
            memberID: firstMember,
            modelVersion: "sface-opencv-zoo-4.10.0-fp32",
            embedding: Data([1]),
            createdAt: Date(timeIntervalSince1970: 100)
        )
        let secondRecord = FaceEmbeddingRecord(
            memberID: secondMember,
            modelVersion: "sface-opencv-zoo-4.10.0-fp32",
            embedding: Data([2]),
            createdAt: Date(timeIntervalSince1970: 100)
        )

        try await store.save(firstRecord)
        try await store.save(secondRecord)
        try await store.deleteRecords(for: firstMember)

        #expect(try await store.records(for: firstMember).isEmpty)
        #expect(try await store.records(for: secondMember) == [secondRecord])
    }

    @Test("reopening preserves opaque samples byte-for-byte")
    func reopensWithExactBytes() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let memberID = try MemberID(rawValue: "member-001")
        let record = FaceEmbeddingRecord(
            memberID: memberID,
            modelVersion: "sface-opencv-zoo-4.10.0-fp32",
            embedding: Data([0, 127, 255]),
            createdAt: Date(timeIntervalSince1970: 123.5)
        )

        do {
            let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
            try await store.save(record)
        }

        let reopened = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        #expect(try await reopened.records(for: memberID) == [record])
    }

    @Test("stores typed SFace samples with deterministic gallery and member ordering")
    func storesTypedSamplesWithDeterministicOrdering() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let memberA = try MemberID(rawValue: "member-a")
        let memberB = try MemberID(rawValue: "member-b")
        let aEarly = try makeEmbedding(axis: 0)
        let aLate = try makeEmbedding(axis: 1)
        let bEarly = try makeEmbedding(axis: 2)
        let bLate = try makeEmbedding(axis: 3)

        do {
            let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
            try await store.save(
                memberID: memberB,
                embedding: bLate,
                createdAt: Date(timeIntervalSince1970: 200)
            )
            try await store.save(
                memberID: memberA,
                embedding: aLate,
                createdAt: Date(timeIntervalSince1970: 300)
            )
            try await store.save(
                memberID: memberA,
                embedding: aEarly,
                createdAt: Date(timeIntervalSince1970: 100)
            )
            try await store.save(
                memberID: memberB,
                embedding: bEarly,
                createdAt: Date(timeIntervalSince1970: 50)
            )

            let all = try await store.sFaceSamples()
            #expect(all.count == 4)
            #expect(all[0].memberID == memberA)
            #expect(all[0].embedding == aEarly)
            #expect(all[1].memberID == memberA)
            #expect(all[1].embedding == aLate)
            #expect(all[2].memberID == memberB)
            #expect(all[2].embedding == bEarly)
            #expect(all[3].memberID == memberB)
            #expect(all[3].embedding == bLate)

            let memberSamples = try await store.sFaceSamples(for: memberA)
            #expect(memberSamples == [
                StoredFaceEmbeddingSample(memberID: memberA, embedding: aEarly),
                StoredFaceEmbeddingSample(memberID: memberA, embedding: aLate)
            ])
        }

        let reopened = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let reopenedSamples = try await reopened.sFaceSamples()
        #expect(reopenedSamples.count == 4)
        #expect(reopenedSamples[0].embedding == aEarly)
        #expect(reopenedSamples[1].embedding == aLate)
        #expect(reopenedSamples[2].embedding == bEarly)
        #expect(reopenedSamples[3].embedding == bLate)
    }

    @Test("typed SFace queries isolate rows from other model versions")
    func typedQueriesFilterOtherModelRows() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let member = try MemberID(rawValue: "member-001")
        let sFaceEmbedding = try makeEmbedding(axis: 0)
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)

        try await store.save(
            memberID: member,
            embedding: sFaceEmbedding,
            createdAt: Date(timeIntervalSince1970: 100)
        )
        try await store.save(FaceEmbeddingRecord(
            memberID: member,
            modelVersion: "intel-face-reidentification-retail-0095",
            embedding: try SFaceEmbeddingRecordCodec.encode(sFaceEmbedding),
            createdAt: Date(timeIntervalSince1970: 200)
        ))

        #expect(try await store.sFaceSamples() == [
            StoredFaceEmbeddingSample(memberID: member, embedding: sFaceEmbedding)
        ])
        #expect(try await store.sFaceSamples(for: member) == [
            StoredFaceEmbeddingSample(memberID: member, embedding: sFaceEmbedding)
        ])
    }

    @Test("member profile projection reads only enrolled spoken labels")
    func projectsLocalMemberProfilesWithoutIdentityFallback() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let first = try MemberID(rawValue: "member-a")
        let second = try MemberID(rawValue: "member-b")
        let embedding = try makeEmbedding(axis: 0)
        let firstAddress = try VoiceMemberAddress(spokenLabel: "小美")
        let secondAddress = try VoiceMemberAddress(spokenLabel: "小芳")

        try await store.commitVisitorEnrollment(
            memberID: first,
            address: firstAddress,
            consentedAt: Date(timeIntervalSince1970: 1),
            completedAt: Date(timeIntervalSince1970: 2),
            embeddings: [embedding, embedding, embedding]
        )
        try await store.commitVisitorEnrollment(
            memberID: second,
            address: secondAddress,
            consentedAt: Date(timeIntervalSince1970: 3),
            completedAt: Date(timeIntervalSince1970: 4),
            embeddings: [embedding, embedding, embedding]
        )

        let projectedProfiles = try await store.localMemberProfiles()
        #expect(projectedProfiles == [
            MemberMemoryProfile(memberID: first, spokenLabel: "小美"),
            MemberMemoryProfile(memberID: second, spokenLabel: "小芳"),
        ])
    }

    @Test("updateSpokenLabel edits an enrolled member's spoken name and preserves embeddings")
    func updateSpokenLabelEditsNameAndPreservesEmbeddings() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let memberID = try MemberID(rawValue: "member-edit")
        let embedding = try makeEmbedding(axis: 0)

        try await store.commitVisitorEnrollment(
            memberID: memberID,
            address: try VoiceMemberAddress(spokenLabel: "小美"),
            consentedAt: Date(timeIntervalSince1970: 1),
            completedAt: Date(timeIntervalSince1970: 2),
            embeddings: [embedding, embedding, embedding]
        )

        try await store.updateSpokenLabel(
            for: memberID,
            address: try VoiceMemberAddress(spokenLabel: "大美")
        )

        #expect(try await store.address(for: memberID)?.spokenLabel == "大美")
        #expect(try await store.sFaceSamples(for: memberID).count == 3)
    }

    @Test("updateMemberProfile persists metadata, enforces case-insensitive unique member numbers, and preserves embeddings")
    func updateMemberProfilePersistsMetadataAndEnforcesUniqueMemberNumber() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let firstID = try MemberID(rawValue: "member-1")
        let secondID = try MemberID(rawValue: "member-2")
        let embedding = try makeEmbedding(axis: 0)

        try await store.commitVisitorEnrollment(
            memberID: firstID,
            address: try VoiceMemberAddress(spokenLabel: "小美"),
            consentedAt: Date(timeIntervalSince1970: 1),
            completedAt: Date(timeIntervalSince1970: 2),
            embeddings: [embedding, embedding, embedding]
        )
        try await store.commitVisitorEnrollment(
            memberID: secondID,
            address: try VoiceMemberAddress(spokenLabel: "小芳"),
            consentedAt: Date(timeIntervalSince1970: 3),
            completedAt: Date(timeIntervalSince1970: 4),
            embeddings: [embedding, embedding, embedding]
        )

        let firstDetails = MemberProfileDetails(
            memberNumber: try MemberNumber(rawValue: "A-1001"),
            realName: "林小美",
            birthday: try MemberBirthday(month: 3, day: 15),
            coachNotes: "左肩注意伸展"
        )
        try await store.updateMemberProfile(
            for: firstID,
            address: try VoiceMemberAddress(spokenLabel: "美美"),
            details: firstDetails
        )

        // Updating the same member with their own number (different casing) succeeds
        try await store.updateMemberProfile(
            for: firstID,
            address: try VoiceMemberAddress(spokenLabel: "美美"),
            details: MemberProfileDetails(
                memberNumber: try MemberNumber(rawValue: "a-1001"),
                realName: "林小美",
                birthday: try MemberBirthday(month: 3, day: 15),
                coachNotes: "左肩注意伸展"
            )
        )

        // Assigning the same member number (case-insensitive) to a different member fails
        await #expect(throws: SQLiteFaceEmbeddingStoreError.duplicateMemberNumber) {
            try await store.updateMemberProfile(
                for: secondID,
                address: try VoiceMemberAddress(spokenLabel: "芳芳"),
                details: MemberProfileDetails(
                    memberNumber: try MemberNumber(rawValue: "A-1001")
                )
            )
        }

        let profiles = try await store.localMemberProfiles()
        #expect(profiles == [
            MemberMemoryProfile(
                memberID: firstID,
                spokenLabel: "美美",
                memberNumber: try MemberNumber(rawValue: "a-1001"),
                realName: "林小美",
                birthday: try MemberBirthday(month: 3, day: 15),
                coachNotes: "左肩注意伸展"
            ),
            MemberMemoryProfile(
                memberID: secondID,
                spokenLabel: "小芳"
            ),
        ])
        #expect(try await store.sFaceSamples(for: firstID).count == 3)
    }

    @Test("migrates legacy 4-column local_member_profiles table without losing existing profiles")
    func migratesLegacyLocalMemberProfilesSchema() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        #if canImport(SQLite3)
        var handle: OpaquePointer?
        #expect(sqlite3_open(databaseURL.path, &handle) == SQLITE_OK)
        let legacySQL = """
        CREATE TABLE local_member_profiles (
            member_id TEXT PRIMARY KEY,
            spoken_label TEXT NOT NULL,
            consented_at REAL NOT NULL,
            completed_at REAL NOT NULL
        );
        INSERT INTO local_member_profiles (member_id, spoken_label, consented_at, completed_at)
        VALUES ('legacy-1', '阿花', 100, 200);
        """
        #expect(sqlite3_exec(handle, legacySQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        #endif

        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let legacyID = try MemberID(rawValue: "legacy-1")
        let initialProfiles = try await store.localMemberProfiles()
        #expect(initialProfiles == [
            MemberMemoryProfile(memberID: legacyID, spokenLabel: "阿花")
        ])

        try await store.updateMemberProfile(
            for: legacyID,
            address: try VoiceMemberAddress(spokenLabel: "花花"),
            details: MemberProfileDetails(
                memberNumber: try MemberNumber(rawValue: "C-7788"),
                realName: "陳阿花",
                birthday: try MemberBirthday(month: 11, day: 9),
                coachNotes: "早班常客"
            )
        )

        let updatedProfiles = try await store.localMemberProfiles()
        #expect(updatedProfiles == [
            MemberMemoryProfile(
                memberID: legacyID,
                spokenLabel: "花花",
                memberNumber: try MemberNumber(rawValue: "C-7788"),
                realName: "陳阿花",
                birthday: try MemberBirthday(month: 11, day: 9),
                coachNotes: "早班常客"
            )
        ])
    }

    @Test("typed reads fail the whole query for a corrupt exact-version row")
    func corruptTypedRowFailsClosedWithoutPartialResult() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let member = try MemberID(rawValue: "member-001")
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        try await store.save(FaceEmbeddingRecord(
            memberID: member,
            modelVersion: SFaceEmbeddingRecordCodec.modelVersion,
            embedding: try SFaceEmbeddingRecordCodec.encode(try makeEmbedding(axis: 0)),
            createdAt: Date(timeIntervalSince1970: 100)
        ))
        try await store.save(FaceEmbeddingRecord(
            memberID: member,
            modelVersion: SFaceEmbeddingRecordCodec.modelVersion,
            embedding: Data([0x01, 0x02, 0x03]),
            createdAt: Date(timeIntervalSince1970: 200)
        ))

        await #expect(throws: SQLiteFaceEmbeddingStoreError.invalidStoredRecord) {
            _ = try await store.sFaceSamples()
        }
    }

    @Test("typed save rejects wrong model version or component count without inserting")
    func typedSaveRejectsInvalidEmbedding() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let member = try MemberID(rawValue: "member-001")
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let wrongVersion = try FaceEmbedding(
            modelVersion: "intel-face-reidentification-retail-0095",
            components: [1]
        )
        let wrongCount = try FaceEmbedding(
            modelVersion: SFaceEmbeddingRecordCodec.modelVersion,
            components: [1, 0]
        )

        await #expect(throws: SQLiteFaceEmbeddingStoreError.invalidEmbedding) {
            try await store.save(
                memberID: member,
                embedding: wrongVersion,
                createdAt: Date(timeIntervalSince1970: 100)
            )
        }
        await #expect(throws: SQLiteFaceEmbeddingStoreError.invalidEmbedding) {
            try await store.save(
                memberID: member,
                embedding: wrongCount,
                createdAt: Date(timeIntervalSince1970: 200)
            )
        }
        #expect(try await store.records(for: member).isEmpty)
    }

    @Test("visitor enrollment atomically stores profile and exactly three samples")
    func visitorEnrollmentStoresProfileAndSamples() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let memberID = try MemberID(rawValue: "local-uuid")
        let address = try VoiceMemberAddress(spokenLabel: "Tony")
        let embeddings = try [0, 1, 2].map(makeEmbedding)

        do {
            let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
            try await store.commitVisitorEnrollment(
                memberID: memberID,
                address: address,
                consentedAt: Date(timeIntervalSince1970: 100),
                completedAt: Date(timeIntervalSince1970: 200),
                embeddings: embeddings
            )
        }

        let reopened = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        #expect(try await reopened.address(for: memberID) == address)
        #expect(try await reopened.sFaceSamples(for: memberID) == [
            StoredFaceEmbeddingSample(memberID: memberID, embedding: embeddings[0]),
            StoredFaceEmbeddingSample(memberID: memberID, embedding: embeddings[1]),
            StoredFaceEmbeddingSample(memberID: memberID, embedding: embeddings[2])
        ])
    }

    @Test("duplicate local member ID rolls back without adding embeddings")
    func duplicateVisitorEnrollmentRollsBack() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let memberID = try MemberID(rawValue: "local-duplicate")
        let originalAddress = try VoiceMemberAddress(spokenLabel: "Tony")
        let firstEmbeddings = try [0, 1, 2].map(makeEmbedding)
        try await store.commitVisitorEnrollment(
            memberID: memberID,
            address: originalAddress,
            consentedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 200),
            embeddings: firstEmbeddings
        )

        await #expect(throws: SQLiteFaceEmbeddingStoreError.operationFailed) {
            try await store.commitVisitorEnrollment(
                memberID: memberID,
                address: VoiceMemberAddress(spokenLabel: "Ruby"),
                consentedAt: Date(timeIntervalSince1970: 300),
                completedAt: Date(timeIntervalSince1970: 400),
                embeddings: try [3, 4, 5].map(makeEmbedding)
            )
        }

        #expect(try await store.address(for: memberID) == originalAddress)
        #expect(try await store.sFaceSamples(for: memberID).count == 3)
    }

    @Test("merging enrollment samples preserves existing spoken label and caps samples at newest six")
    func mergePreservesSpokenLabelAndCapsNewestSix() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let memberID = try MemberID(rawValue: "existing-member")
        let bystanderID = try MemberID(rawValue: "bystander-member")
        let originalAddress = try VoiceMemberAddress(spokenLabel: "美玲")
        let batch1 = try [0, 1, 2].map(makeEmbedding)
        let batch2 = try [3, 4, 5].map(makeEmbedding)
        let batch3 = try [6, 7, 8].map(makeEmbedding)
        let bystanderSamples = try [9, 10, 11].map(makeEmbedding)

        try await store.commitVisitorEnrollment(
            memberID: memberID,
            address: originalAddress,
            consentedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 110),
            embeddings: batch1
        )
        try await store.commitVisitorEnrollment(
            memberID: bystanderID,
            address: try VoiceMemberAddress(spokenLabel: "小芳"),
            consentedAt: Date(timeIntervalSince1970: 120),
            completedAt: Date(timeIntervalSince1970: 130),
            embeddings: bystanderSamples
        )

        // First merge: 3 -> 6 samples, original spoken label strictly preserved
        try await store.mergeVisitorEnrollmentSamples(
            into: memberID,
            fallbackAddress: try VoiceMemberAddress(spokenLabel: "聽錯的名字"),
            consentedAt: Date(timeIntervalSince1970: 200),
            completedAt: Date(timeIntervalSince1970: 210),
            embeddings: batch2,
            maxSamplesPerMember: 6
        )

        #expect(try await store.address(for: memberID) == originalAddress)
        #expect(try await store.sFaceSamples(for: memberID).map(\.embedding) == batch1 + batch2)

        // Second merge: 6 + 3 -> pruned to newest 6 (batch2 + batch3)
        try await store.mergeVisitorEnrollmentSamples(
            into: memberID,
            fallbackAddress: try VoiceMemberAddress(spokenLabel: "另一個名字"),
            consentedAt: Date(timeIntervalSince1970: 300),
            completedAt: Date(timeIntervalSince1970: 310),
            embeddings: batch3,
            maxSamplesPerMember: 6
        )

        #expect(try await store.address(for: memberID) == originalAddress)
        #expect(try await store.sFaceSamples(for: memberID).map(\.embedding) == batch2 + batch3)
        #expect(try await store.sFaceSamples(for: bystanderID).map(\.embedding) == bystanderSamples)
    }

    @Test("exports and idempotently merges identity backup snapshots across devices")
    func exportsAndMergesIdentityBackupSnapshots() async throws {
        let sourceURL = try temporaryDatabaseURL()
        let restoredURL = try temporaryDatabaseURL()
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: restoredURL)
        }
        let sourceStore = try SQLiteFaceEmbeddingStore(databaseURL: sourceURL)
        let restoredStore = try SQLiteFaceEmbeddingStore(databaseURL: restoredURL)
        let memberID = try MemberID(rawValue: "member-iphone-15")
        let address = try VoiceMemberAddress(spokenLabel: "美玲")
        let embeddings = try [0, 1, 2].map(makeEmbedding)

        try await sourceStore.commitVisitorEnrollment(
            memberID: memberID,
            address: address,
            consentedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 200),
            embeddings: embeddings
        )
        try await sourceStore.updateMemberProfile(
            for: memberID,
            address: address,
            details: MemberProfileDetails(
                memberNumber: try MemberNumber(rawValue: "M-2048"),
                realName: "王美玲",
                birthday: try MemberBirthday(month: 6, day: 18),
                coachNotes: "每週一三五來店"
            )
        )

        let snapshot = try #require(await sourceStore.exportIdentityBackup(for: memberID))
        #expect(snapshot.memberID == memberID.rawValue)
        #expect(snapshot.spokenLabel == "美玲")
        #expect(snapshot.memberNumber == "M-2048")
        #expect(snapshot.realName == "王美玲")
        #expect(snapshot.birthdayMonth == 6)
        #expect(snapshot.birthdayDay == 18)
        #expect(snapshot.coachNotes == "每週一三五來店")
        #expect(snapshot.samples.count == 3)

        // Restore into empty device (e.g. new iPhone 19)
        let firstMergeChanged = try await restoredStore.mergeIdentityBackup(snapshot)
        #expect(firstMergeChanged == true)
        #expect(try await restoredStore.address(for: memberID) == address)
        #expect(try await restoredStore.localMemberProfiles() == [
            MemberMemoryProfile(
                memberID: memberID,
                spokenLabel: "美玲",
                memberNumber: try MemberNumber(rawValue: "M-2048"),
                realName: "王美玲",
                birthday: try MemberBirthday(month: 6, day: 18),
                coachNotes: "每週一三五來店"
            )
        ])
        #expect(try await restoredStore.sFaceSamples(for: memberID).map(\.embedding) == embeddings)

        // Idempotent re-merge of exact same snapshot inserts zero duplicates
        let secondMergeChanged = try await restoredStore.mergeIdentityBackup(snapshot)
        #expect(secondMergeChanged == false)
        #expect(try await restoredStore.sFaceSamples(for: memberID).count == 3)

        // Remote deletion removes both embeddings and profile
        try await restoredStore.deleteMemberIdentity(for: memberID)
        #expect(try await restoredStore.address(for: memberID) == nil)
        #expect(try await restoredStore.sFaceSamples(for: memberID).isEmpty)
    }

    @Test("merging a legacy v1 snapshot without metadata fields preserves existing local coach metadata")
    func mergingLegacySnapshotPreservesLocalCoachMetadata() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let memberID = try MemberID(rawValue: "member-legacy-merge")
        let address = try VoiceMemberAddress(spokenLabel: "美玲")
        let embeddings = try [0, 1, 2].map(makeEmbedding)

        try await store.commitVisitorEnrollment(
            memberID: memberID,
            address: address,
            consentedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 200),
            embeddings: embeddings
        )
        try await store.updateMemberProfile(
            for: memberID,
            address: address,
            details: MemberProfileDetails(
                memberNumber: try MemberNumber(rawValue: "M-2048"),
                realName: "王美玲",
                birthday: try MemberBirthday(month: 6, day: 18),
                coachNotes: "每週一三五來店"
            )
        )

        // Legacy snapshot from v1.0 (5) decoded without metadata fields
        let legacySnapshot = MemberIdentityBackupSnapshot(
            memberID: memberID.rawValue,
            spokenLabel: "美玲",
            consentedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 200),
            samples: []
        )

        let changed = try await store.mergeIdentityBackup(legacySnapshot)
        #expect(changed == false)
        #expect(try await store.localMemberProfiles() == [
            MemberMemoryProfile(
                memberID: memberID,
                spokenLabel: "美玲",
                memberNumber: try MemberNumber(rawValue: "M-2048"),
                realName: "王美玲",
                birthday: try MemberBirthday(month: 6, day: 18),
                coachNotes: "每週一三五來店"
            )
        ])
    }

    @Test("merging a snapshot with one invalid metadata field still imports sibling valid fields")
    func mergingSnapshotValidatesMetadataFieldsIndependently() async throws {
        let databaseURL = try temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteFaceEmbeddingStore(databaseURL: databaseURL)
        let memberID = try MemberID(rawValue: "member-partial-valid")

        let partiallyInvalidSnapshot = MemberIdentityBackupSnapshot(
            memberID: memberID.rawValue,
            spokenLabel: "小玉",
            memberNumber: "B-7788",
            realName: "林小玉",
            birthdayMonth: 8,
            birthdayDay: 12,
            coachNotes: String(repeating: "超", count: MemberProfileDetails.maxCoachNotesLength + 10),
            consentedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 200),
            samples: []
        )

        let changed = try await store.mergeIdentityBackup(partiallyInvalidSnapshot)
        #expect(changed == true)
        #expect(try await store.localMemberProfiles() == [
            MemberMemoryProfile(
                memberID: memberID,
                spokenLabel: "小玉",
                memberNumber: try MemberNumber(rawValue: "B-7788"),
                realName: "林小玉",
                birthday: try MemberBirthday(month: 8, day: 12),
                coachNotes: nil
            )
        ])

        // A metadata-versioned snapshot with explicit nil fields clears those fields cleanly.
        let clearedSnapshot = MemberIdentityBackupSnapshot(
            memberID: memberID.rawValue,
            spokenLabel: "小玉",
            profileMetadataVersion: MemberIdentityBackupSnapshot.currentProfileMetadataVersion,
            memberNumber: nil,
            realName: nil,
            birthdayMonth: nil,
            birthdayDay: nil,
            coachNotes: nil,
            consentedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 200),
            samples: []
        )
        #expect(try await store.mergeIdentityBackup(clearedSnapshot) == true)
        #expect(try await store.localMemberProfiles() == [
            MemberMemoryProfile(memberID: memberID, spokenLabel: "小玉")
        ])
    }

    private func makeEmbedding(axis: Int) throws -> FaceEmbedding {
        var components = Array(repeating: Float.zero, count: SFaceEmbeddingRecordCodec.componentCount)
        components[axis] = 1
        return try FaceEmbedding(
            modelVersion: SFaceEmbeddingRecordCodec.modelVersion,
            components: components
        )
    }

    private func temporaryDatabaseURL() throws -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-face-embedding-\(UUID().uuidString)")
            .appendingPathExtension("sqlite")
    }
}
