import Foundation
import LumiApplication
import LumiDomain

#if canImport(SQLite3)
import SQLite3

/// An opaque, versioned embedding owned by the Infrastructure identity layer.
/// Its bytes never cross into Domain or Application.
struct FaceEmbeddingRecord: Equatable, Sendable {
    let memberID: MemberID
    let modelVersion: String
    let embedding: Data
    let createdAt: Date

    init(memberID: MemberID, modelVersion: String, embedding: Data, createdAt: Date) {
        self.memberID = memberID
        self.modelVersion = modelVersion
        self.embedding = embedding
        self.createdAt = createdAt
    }
}

enum SQLiteFaceEmbeddingStoreError: Error, Equatable, Sendable {
    case invalidDatabase
    case statementPreparationFailed
    case operationFailed
    case invalidEmbedding
    case invalidStoredRecord
    case duplicateMemberNumber
}

/// SQLite persistence for multiple enrollment samples per member.
///
/// This adapter intentionally does not select SFace confidence thresholds.
/// `modelVersion` isolates the SFace gallery from the Intel challenger and
/// makes later migration explicit and testable.
actor SQLiteFaceEmbeddingStore {
    private let connection: SQLiteEmbeddingConnection
    private let galleryStoreID = UUID()
    private var cachedGallerySnapshot: RecognitionGallerySnapshot?

    init(databaseURL: URL) throws(SQLiteFaceEmbeddingStoreError) {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(
            databaseURL.path,
            &handle,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw .invalidDatabase
        }

        do {
            try Self.createSchema(handle)
        } catch {
            sqlite3_close(handle)
            throw error
        }
        connection = SQLiteEmbeddingConnection(handle)
    }

    func save(_ record: FaceEmbeddingRecord) throws(SQLiteFaceEmbeddingStoreError) {
        let statement = try prepare(
            "INSERT INTO face_embeddings (member_id, model_version, embedding, created_at) VALUES (?, ?, ?, ?);"
        )
        defer { sqlite3_finalize(statement) }
        try bind(record.memberID.rawValue, at: 1, in: statement)
        try bind(record.modelVersion, at: 2, in: statement)
        try bind(record.embedding, at: 3, in: statement)
        guard sqlite3_bind_double(statement, 4, record.createdAt.timeIntervalSince1970) == SQLITE_OK else {
            throw .operationFailed
        }
        try step(statement, expecting: SQLITE_DONE)
    }

    func save(
        memberID: MemberID,
        embedding: FaceEmbedding,
        createdAt: Date
    ) throws(SQLiteFaceEmbeddingStoreError) {
        let encoded: Data
        do {
            encoded = try SFaceEmbeddingRecordCodec.encode(embedding)
        } catch {
            throw .invalidEmbedding
        }

        try save(FaceEmbeddingRecord(
            memberID: memberID,
            modelVersion: embedding.modelVersion,
            embedding: encoded,
            createdAt: createdAt
        ))
    }

    func records(for memberID: MemberID) throws(SQLiteFaceEmbeddingStoreError) -> [FaceEmbeddingRecord] {
        let statement = try prepare(
            "SELECT model_version, embedding, created_at FROM face_embeddings "
                + "WHERE member_id = ? ORDER BY created_at ASC, id ASC;"
        )
        defer { sqlite3_finalize(statement) }
        try bind(memberID.rawValue, at: 1, in: statement)

        var records: [FaceEmbeddingRecord] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            guard let modelPointer = sqlite3_column_text(statement, 0),
                  let modelVersion = modelPointer.withMemoryRebound(to: CChar.self, capacity: 1, {
                      String(validatingCString: $0)
                  })
            else { throw .invalidStoredRecord }

            let byteCount = Int(sqlite3_column_bytes(statement, 1))
            guard byteCount >= 0 else { throw .invalidStoredRecord }
            let embedding: Data
            if byteCount == 0 {
                embedding = Data()
            } else if let bytes = sqlite3_column_blob(statement, 1) {
                embedding = Data(bytes: bytes, count: byteCount)
            } else {
                throw .invalidStoredRecord
            }

            records.append(FaceEmbeddingRecord(
                memberID: memberID,
                modelVersion: modelVersion,
                embedding: embedding,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
            ))
            result = sqlite3_step(statement)
        }

        guard result == SQLITE_DONE else { throw .operationFailed }
        return records
    }

    func sFaceSamples() throws(SQLiteFaceEmbeddingStoreError) -> [StoredFaceEmbeddingSample] {
        let queryStarted = ContinuousClock.now
        let records = try sFaceRecords(memberID: nil)
        RecognitionTimingDiagnostics.record(
            .galleryQuery, queryStarted.duration(to: .now)
        )
        let decodeStarted = ContinuousClock.now
        let samples = try decodeSFaceSamples(from: records)
        RecognitionTimingDiagnostics.record(
            .galleryDecoding, decodeStarted.duration(to: .now)
        )
        return samples
    }

    /// Reuses the decoded gallery across observations and visits while the
    /// SQLite revision is unchanged. Local changes and external-connection
    /// writes both invalidate the cached snapshot.
    func sFaceGallerySnapshot(
        reusing previous: RecognitionGallerySnapshot?
    ) async throws -> RecognitionGalleryRead {
        let revisionBefore = try galleryRevision()
        if let previous, previous.revision == revisionBefore {
            return RecognitionGalleryRead(snapshot: previous, wasLoaded: false)
        }
        if let cached = cachedGallerySnapshot, cached.revision == revisionBefore {
            return RecognitionGalleryRead(snapshot: cached, wasLoaded: false)
        }
        let samples = try sFaceSamples()
        let revisionAfter = try galleryRevision()
        let snapshot = RecognitionGallerySnapshot(
            samples: samples,
            revision: revisionBefore == revisionAfter ? revisionBefore : nil
        )
        if snapshot.revision != nil {
            cachedGallerySnapshot = snapshot
        } else {
            cachedGallerySnapshot = nil
        }
        return RecognitionGalleryRead(
            snapshot: snapshot,
            wasLoaded: true
        )
    }

    func enrolledSFaceMemberCount() throws(SQLiteFaceEmbeddingStoreError) -> Int {
        let statement = try prepare(
            "SELECT COUNT(DISTINCT member_id) FROM face_embeddings WHERE model_version = ?;"
        )
        defer { sqlite3_finalize(statement) }
        try bind(SFaceEmbeddingRecordCodec.modelVersion, at: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw .operationFailed
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func galleryRevision() throws(SQLiteFaceEmbeddingStoreError)
        -> RecognitionGalleryRevision {
        let statement = try prepare("PRAGMA data_version;")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw .operationFailed }
        return RecognitionGalleryRevision(
            storeID: galleryStoreID,
            localChanges: Int64(sqlite3_total_changes(connection.pointer)),
            externalDataVersion: sqlite3_column_int64(statement, 0)
        )
    }

    func sFaceSamples(
        for memberID: MemberID
    ) throws(SQLiteFaceEmbeddingStoreError) -> [StoredFaceEmbeddingSample] {
        try decodeSFaceSamples(from: sFaceRecords(memberID: memberID))
    }

    func deleteRecords(for memberID: MemberID) throws(SQLiteFaceEmbeddingStoreError) {
        let statement = try prepare("DELETE FROM face_embeddings WHERE member_id = ?;")
        defer { sqlite3_finalize(statement) }
        try bind(memberID.rawValue, at: 1, in: statement)
        try step(statement, expecting: SQLITE_DONE)
    }

    func deleteMemberIdentity(for memberID: MemberID) async throws(SQLiteFaceEmbeddingStoreError) {
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            let deleteSamples = try prepare("DELETE FROM face_embeddings WHERE member_id = ?;")
            defer { sqlite3_finalize(deleteSamples) }
            try bind(memberID.rawValue, at: 1, in: deleteSamples)
            try step(deleteSamples, expecting: SQLITE_DONE)

            let deleteProfile = try prepare("DELETE FROM local_member_profiles WHERE member_id = ?;")
            defer { sqlite3_finalize(deleteProfile) }
            try bind(memberID.rawValue, at: 1, in: deleteProfile)
            try step(deleteProfile, expecting: SQLITE_DONE)

            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    func updateSpokenLabel(
        for memberID: MemberID,
        address: VoiceMemberAddress
    ) async throws(SQLiteFaceEmbeddingStoreError) {
        let now = Date().timeIntervalSince1970
        let statement = try prepare(
            "INSERT INTO local_member_profiles "
                + "(member_id, spoken_label, consented_at, completed_at) "
                + "VALUES (?, ?, ?, ?) "
                + "ON CONFLICT(member_id) DO UPDATE SET spoken_label = excluded.spoken_label;"
        )
        defer { sqlite3_finalize(statement) }
        try bind(memberID.rawValue, at: 1, in: statement)
        try bind(address.spokenLabel, at: 2, in: statement)
        guard sqlite3_bind_double(statement, 3, now) == SQLITE_OK,
              sqlite3_bind_double(statement, 4, now) == SQLITE_OK else {
            throw .operationFailed
        }
        try step(statement, expecting: SQLITE_DONE)
    }

    func updateMemberProfile(
        for memberID: MemberID,
        address: VoiceMemberAddress,
        details: MemberProfileDetails
    ) async throws(SQLiteFaceEmbeddingStoreError) {
        if let memberNumber = details.memberNumber,
           try hasOtherMember(withNormalizedNumber: memberNumber.normalizedKey, excluding: memberID)
        {
            throw .duplicateMemberNumber
        }

        let now = Date().timeIntervalSince1970
        let statement = try prepare(
            "INSERT INTO local_member_profiles "
                + "(member_id, spoken_label, consented_at, completed_at, "
                + "member_number, member_number_normalized, real_name, "
                + "birthday_month, birthday_day, coach_notes) "
                + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
                + "ON CONFLICT(member_id) DO UPDATE SET "
                + "spoken_label = excluded.spoken_label, "
                + "member_number = excluded.member_number, "
                + "member_number_normalized = excluded.member_number_normalized, "
                + "real_name = excluded.real_name, "
                + "birthday_month = excluded.birthday_month, "
                + "birthday_day = excluded.birthday_day, "
                + "coach_notes = excluded.coach_notes;"
        )
        defer { sqlite3_finalize(statement) }
        try bind(memberID.rawValue, at: 1, in: statement)
        try bind(address.spokenLabel, at: 2, in: statement)
        guard sqlite3_bind_double(statement, 3, now) == SQLITE_OK,
              sqlite3_bind_double(statement, 4, now) == SQLITE_OK else {
            throw .operationFailed
        }
        try bindOptional(details.memberNumber?.rawValue, at: 5, in: statement)
        try bindOptional(details.memberNumber?.normalizedKey, at: 6, in: statement)
        try bindOptional(details.realName, at: 7, in: statement)
        try bindOptionalInt(details.birthday?.month, at: 8, in: statement)
        try bindOptionalInt(details.birthday?.day, at: 9, in: statement)
        try bindOptional(details.coachNotes, at: 10, in: statement)

        let result = sqlite3_step(statement)
        if result == SQLITE_CONSTRAINT {
            throw .duplicateMemberNumber
        }
        guard result == SQLITE_DONE else {
            throw .operationFailed
        }
    }

    private func hasOtherMember(
        withNormalizedNumber normalizedNumber: String,
        excluding memberID: MemberID
    ) throws(SQLiteFaceEmbeddingStoreError) -> Bool {
        let statement = try prepare(
            "SELECT 1 FROM local_member_profiles "
                + "WHERE member_number_normalized = ? AND member_id != ? LIMIT 1;"
        )
        defer { sqlite3_finalize(statement) }
        try bind(normalizedNumber, at: 1, in: statement)
        try bind(memberID.rawValue, at: 2, in: statement)

        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw .operationFailed
        }
    }

    func exportIdentityBackup(
        for memberID: MemberID
    ) throws(SQLiteFaceEmbeddingStoreError) -> MemberIdentityBackupSnapshot? {
        let profile = try profileRecord(for: memberID)
        let storedRecords = try records(for: memberID)
        guard profile != nil || !storedRecords.isEmpty else {
            return nil
        }
        return MemberIdentityBackupSnapshot(
            memberID: memberID.rawValue,
            spokenLabel: profile?.spokenLabel,
            profileMetadataVersion: MemberIdentityBackupSnapshot.currentProfileMetadataVersion,
            memberNumber: profile?.memberNumber,
            realName: profile?.realName,
            birthdayMonth: profile?.birthdayMonth,
            birthdayDay: profile?.birthdayDay,
            coachNotes: profile?.coachNotes,
            consentedAt: profile?.consentedAt,
            completedAt: profile?.completedAt,
            samples: storedRecords.map {
                FaceEmbeddingBackupSample(
                    modelVersion: $0.modelVersion,
                    embeddingData: $0.embedding,
                    createdAt: $0.createdAt
                )
            }
        )
    }

    func exportAllIdentityBackups() throws(SQLiteFaceEmbeddingStoreError) -> [MemberIdentityBackupSnapshot] {
        let statement = try prepare(
            "SELECT member_id FROM local_member_profiles "
                + "UNION "
                + "SELECT DISTINCT member_id FROM face_embeddings "
                + "ORDER BY member_id ASC;"
        )
        defer { sqlite3_finalize(statement) }

        var memberIDs: [MemberID] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let raw = stringColumn(from: statement, at: 0),
                      let memberID = try? MemberID(rawValue: raw) else {
                    throw .invalidStoredRecord
                }
                memberIDs.append(memberID)
            case SQLITE_DONE:
                var snapshots: [MemberIdentityBackupSnapshot] = []
                snapshots.reserveCapacity(memberIDs.count)
                for memberID in memberIDs {
                    if let snapshot = try exportIdentityBackup(for: memberID) {
                        snapshots.append(snapshot)
                    }
                }
                return snapshots
            default:
                throw .operationFailed
            }
        }
    }

    /// Idempotently merges a backed-up member snapshot into the local store.
    /// Returns `true` when at least one profile or embedding row was inserted.
    @discardableResult
    func mergeIdentityBackup(
        _ snapshot: MemberIdentityBackupSnapshot,
        maxSamplesPerMember: Int = 6
    ) throws(SQLiteFaceEmbeddingStoreError) -> Bool {
        guard let memberID = try? MemberID(rawValue: snapshot.memberID),
              maxSamplesPerMember > 0 else {
            throw .invalidStoredRecord
        }

        let existingRecords = try records(for: memberID)
        var existingKeys = Set(existingRecords.map { "\($0.modelVersion)|\($0.embedding.base64EncodedString())" })
        var didChange = false
        var touchedModelVersions = Set<String>()

        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            if let spokenLabel = snapshot.spokenLabel,
               (try? VoiceMemberAddress(spokenLabel: spokenLabel)) != nil {
                let existingProfile = try profileRecord(for: memberID)
                let consentedAt = snapshot.consentedAt ?? snapshot.completedAt ?? Date(timeIntervalSince1970: 0)
                let completedAt = snapshot.completedAt ?? consentedAt

                let mergedDetails = try resolveMergedMetadata(
                    from: snapshot,
                    existing: existingProfile,
                    memberID: memberID
                )

                let profileStatement = try prepare(
                    "INSERT INTO local_member_profiles "
                        + "(member_id, spoken_label, consented_at, completed_at, "
                        + "member_number, member_number_normalized, real_name, "
                        + "birthday_month, birthday_day, coach_notes) "
                        + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
                        + "ON CONFLICT(member_id) DO UPDATE SET "
                        + "spoken_label = excluded.spoken_label, "
                        + "member_number = excluded.member_number, "
                        + "member_number_normalized = excluded.member_number_normalized, "
                        + "real_name = excluded.real_name, "
                        + "birthday_month = excluded.birthday_month, "
                        + "birthday_day = excluded.birthday_day, "
                        + "coach_notes = excluded.coach_notes;"
                )
                defer { sqlite3_finalize(profileStatement) }
                try bind(memberID.rawValue, at: 1, in: profileStatement)
                try bind(spokenLabel, at: 2, in: profileStatement)
                guard sqlite3_bind_double(profileStatement, 3, consentedAt.timeIntervalSince1970) == SQLITE_OK,
                      sqlite3_bind_double(profileStatement, 4, completedAt.timeIntervalSince1970) == SQLITE_OK else {
                    throw SQLiteFaceEmbeddingStoreError.operationFailed
                }
                try bindOptional(mergedDetails.memberNumber?.rawValue, at: 5, in: profileStatement)
                try bindOptional(mergedDetails.memberNumber?.normalizedKey, at: 6, in: profileStatement)
                try bindOptional(mergedDetails.realName, at: 7, in: profileStatement)
                try bindOptionalInt(mergedDetails.birthday?.month, at: 8, in: profileStatement)
                try bindOptionalInt(mergedDetails.birthday?.day, at: 9, in: profileStatement)
                try bindOptional(mergedDetails.coachNotes, at: 10, in: profileStatement)
                try step(profileStatement, expecting: SQLITE_DONE)
                if existingProfile?.spokenLabel != spokenLabel
                    || existingProfile?.memberNumber != mergedDetails.memberNumber?.rawValue
                    || existingProfile?.realName != mergedDetails.realName
                    || existingProfile?.birthdayMonth != mergedDetails.birthday?.month
                    || existingProfile?.birthdayDay != mergedDetails.birthday?.day
                    || existingProfile?.coachNotes != mergedDetails.coachNotes
                {
                    didChange = true
                }
            }

            for sample in snapshot.samples {
                let key = "\(sample.modelVersion)|\(sample.embeddingData.base64EncodedString())"
                guard !existingKeys.contains(key) else { continue }
                existingKeys.insert(key)
                try save(FaceEmbeddingRecord(
                    memberID: memberID,
                    modelVersion: sample.modelVersion,
                    embedding: sample.embeddingData,
                    createdAt: sample.createdAt
                ))
                touchedModelVersions.insert(sample.modelVersion)
                didChange = true
            }

            for modelVersion in touchedModelVersions {
                let pruneStatement = try prepare(
                    "DELETE FROM face_embeddings "
                        + "WHERE member_id = ? AND model_version = ? "
                        + "AND id NOT IN ("
                        + "SELECT id FROM face_embeddings "
                        + "WHERE member_id = ? AND model_version = ? "
                        + "ORDER BY created_at DESC, id DESC LIMIT ?);"
                )
                defer { sqlite3_finalize(pruneStatement) }
                try bind(memberID.rawValue, at: 1, in: pruneStatement)
                try bind(modelVersion, at: 2, in: pruneStatement)
                try bind(memberID.rawValue, at: 3, in: pruneStatement)
                try bind(modelVersion, at: 4, in: pruneStatement)
                guard sqlite3_bind_int64(pruneStatement, 5, Int64(maxSamplesPerMember)) == SQLITE_OK else {
                    throw SQLiteFaceEmbeddingStoreError.operationFailed
                }
                try step(pruneStatement, expecting: SQLITE_DONE)
            }

            try execute("COMMIT;")
            return didChange
        } catch {
            try? execute("ROLLBACK;")
            if let error = error as? SQLiteFaceEmbeddingStoreError {
                throw error
            }
            throw .operationFailed
        }
    }

    private struct StoredLocalProfile {
        let spokenLabel: String
        let consentedAt: Date
        let completedAt: Date
        let memberNumber: String?
        let realName: String?
        let birthdayMonth: Int?
        let birthdayDay: Int?
        let coachNotes: String?
    }

    private func resolveMergedMetadata(
        from snapshot: MemberIdentityBackupSnapshot,
        existing: StoredLocalProfile?,
        memberID: MemberID
    ) throws(SQLiteFaceEmbeddingStoreError) -> MemberProfileDetails {
        let allowsExplicitClear = (snapshot.profileMetadataVersion ?? 0) >= 1

        let existingNumber = existing?.memberNumber.flatMap { try? MemberNumber(rawValue: $0) }
        let resolvedNumber: MemberNumber?
        if let rawNumber = snapshot.memberNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawNumber.isEmpty
        {
            if let candidate = try? MemberNumber(rawValue: rawNumber) {
                if try hasOtherMember(withNormalizedNumber: candidate.normalizedKey, excluding: memberID) {
                    resolvedNumber = nil
                } else {
                    resolvedNumber = candidate
                }
            } else {
                resolvedNumber = existingNumber
            }
        } else {
            resolvedNumber = allowsExplicitClear ? nil : existingNumber
        }

        let resolvedRealName: String?
        if let rawName = snapshot.realName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawName.isEmpty
        {
            resolvedRealName = rawName.count <= MemberProfileDetails.maxRealNameLength
                ? rawName
                : existing?.realName
        } else {
            resolvedRealName = allowsExplicitClear ? nil : existing?.realName
        }

        let existingBirthday: MemberBirthday?
        if let month = existing?.birthdayMonth, let day = existing?.birthdayDay {
            existingBirthday = try? MemberBirthday(month: month, day: day)
        } else {
            existingBirthday = nil
        }
        let resolvedBirthday: MemberBirthday?
        switch (snapshot.birthdayMonth, snapshot.birthdayDay) {
        case (nil, nil):
            resolvedBirthday = allowsExplicitClear ? nil : existingBirthday
        case let (.some(month), .some(day)):
            resolvedBirthday = (try? MemberBirthday(month: month, day: day)) ?? existingBirthday
        default:
            resolvedBirthday = existingBirthday
        }

        let resolvedCoachNotes: String?
        if let rawNotes = snapshot.coachNotes?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawNotes.isEmpty
        {
            resolvedCoachNotes = rawNotes.count <= MemberProfileDetails.maxCoachNotesLength
                ? rawNotes
                : existing?.coachNotes
        } else {
            resolvedCoachNotes = allowsExplicitClear ? nil : existing?.coachNotes
        }

        return MemberProfileDetails(
            memberNumber: resolvedNumber,
            realName: resolvedRealName,
            birthday: resolvedBirthday,
            coachNotes: resolvedCoachNotes
        )
    }

    private func profileRecord(
        for memberID: MemberID
    ) throws(SQLiteFaceEmbeddingStoreError) -> StoredLocalProfile? {
        let statement = try prepare(
            "SELECT spoken_label, consented_at, completed_at, "
                + "member_number, real_name, birthday_month, birthday_day, coach_notes "
                + "FROM local_member_profiles WHERE member_id = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(statement) }
        try bind(memberID.rawValue, at: 1, in: statement)

        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW,
              let spokenLabel = stringColumn(from: statement, at: 0) else {
            throw .invalidStoredRecord
        }
        return StoredLocalProfile(
            spokenLabel: spokenLabel,
            consentedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
            completedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
            memberNumber: stringColumn(from: statement, at: 3),
            realName: stringColumn(from: statement, at: 4),
            birthdayMonth: optionalIntColumn(from: statement, at: 5),
            birthdayDay: optionalIntColumn(from: statement, at: 6),
            coachNotes: stringColumn(from: statement, at: 7)
        )
    }

    func localMemberProfiles() async throws(SQLiteFaceEmbeddingStoreError) -> [MemberMemoryProfile] {
        let statement = try prepare(
            "SELECT member_id, spoken_label, member_number, real_name, "
                + "birthday_month, birthday_day, coach_notes "
                + "FROM local_member_profiles "
                + "ORDER BY member_id ASC;"
        )
        defer { sqlite3_finalize(statement) }

        var profiles: [MemberMemoryProfile] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let memberIDValue = stringColumn(from: statement, at: 0),
                      let spokenLabel = stringColumn(from: statement, at: 1),
                      let memberID = try? MemberID(rawValue: memberIDValue),
                      (try? VoiceMemberAddress(spokenLabel: spokenLabel)) != nil
                else {
                    throw .invalidStoredRecord
                }
                let rawMemberNumber = stringColumn(from: statement, at: 2)
                let memberNumber = rawMemberNumber.flatMap { try? MemberNumber(rawValue: $0) }
                let realName = stringColumn(from: statement, at: 3)
                let birthday: MemberBirthday?
                if let month = optionalIntColumn(from: statement, at: 4),
                   let day = optionalIntColumn(from: statement, at: 5)
                {
                    birthday = try? MemberBirthday(month: month, day: day)
                } else {
                    birthday = nil
                }
                let coachNotes = stringColumn(from: statement, at: 6)
                profiles.append(
                    MemberMemoryProfile(
                        memberID: memberID,
                        spokenLabel: spokenLabel,
                        memberNumber: memberNumber,
                        realName: realName,
                        birthday: birthday,
                        coachNotes: coachNotes
                    )
                )
            case SQLITE_DONE:
                return profiles
            default:
                throw .operationFailed
            }
        }
    }

    func commitVisitorEnrollment(
        memberID: MemberID,
        address: VoiceMemberAddress,
        consentedAt: Date,
        completedAt: Date,
        embeddings: [FaceEmbedding]
    ) throws(SQLiteFaceEmbeddingStoreError) {
        guard
            embeddings.count == VisitorEnrollmentToolCallRouter.requiredSampleCount,
            consentedAt.timeIntervalSinceReferenceDate.isFinite,
            completedAt.timeIntervalSinceReferenceDate.isFinite
        else {
            throw .invalidEmbedding
        }

        let records: [FaceEmbeddingRecord]
        do {
            records = try embeddings.map { embedding in
                FaceEmbeddingRecord(
                    memberID: memberID,
                    modelVersion: embedding.modelVersion,
                    embedding: try SFaceEmbeddingRecordCodec.encode(embedding),
                    createdAt: completedAt
                )
            }
        } catch {
            throw .invalidEmbedding
        }

        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            let profileStatement = try prepare(
                "INSERT INTO local_member_profiles "
                    + "(member_id, spoken_label, consented_at, completed_at) "
                    + "VALUES (?, ?, ?, ?);"
            )
            defer { sqlite3_finalize(profileStatement) }
            try bind(memberID.rawValue, at: 1, in: profileStatement)
            try bind(address.spokenLabel, at: 2, in: profileStatement)
            guard
                sqlite3_bind_double(
                    profileStatement,
                    3,
                    consentedAt.timeIntervalSince1970
                ) == SQLITE_OK,
                sqlite3_bind_double(
                    profileStatement,
                    4,
                    completedAt.timeIntervalSince1970
                ) == SQLITE_OK
            else {
                throw SQLiteFaceEmbeddingStoreError.operationFailed
            }
            try step(profileStatement, expecting: SQLITE_DONE)

            for record in records {
                try save(record)
            }
            try execute("COMMIT;")
        } catch let error as SQLiteFaceEmbeddingStoreError {
            try? execute("ROLLBACK;")
            throw error
        } catch {
            try? execute("ROLLBACK;")
            throw .operationFailed
        }
    }

    func mergeVisitorEnrollmentSamples(
        into existingMemberID: MemberID,
        fallbackAddress: VoiceMemberAddress,
        consentedAt: Date,
        completedAt: Date,
        embeddings: [FaceEmbedding],
        maxSamplesPerMember: Int
    ) throws(SQLiteFaceEmbeddingStoreError) {
        guard
            embeddings.count == VisitorEnrollmentToolCallRouter.requiredSampleCount,
            maxSamplesPerMember >= embeddings.count,
            consentedAt.timeIntervalSinceReferenceDate.isFinite,
            completedAt.timeIntervalSinceReferenceDate.isFinite
        else {
            throw .invalidEmbedding
        }

        let records: [FaceEmbeddingRecord]
        do {
            records = try embeddings.map { embedding in
                FaceEmbeddingRecord(
                    memberID: existingMemberID,
                    modelVersion: embedding.modelVersion,
                    embedding: try SFaceEmbeddingRecordCodec.encode(embedding),
                    createdAt: completedAt
                )
            }
        } catch {
            throw .invalidEmbedding
        }

        let modelVersion = records[0].modelVersion
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            // Preserve the existing member's spoken label if a profile already
            // exists; only insert the fallback address when no profile row is present.
            let profileStatement = try prepare(
                "INSERT OR IGNORE INTO local_member_profiles "
                    + "(member_id, spoken_label, consented_at, completed_at) "
                    + "VALUES (?, ?, ?, ?);"
            )
            defer { sqlite3_finalize(profileStatement) }
            try bind(existingMemberID.rawValue, at: 1, in: profileStatement)
            try bind(fallbackAddress.spokenLabel, at: 2, in: profileStatement)
            guard
                sqlite3_bind_double(
                    profileStatement,
                    3,
                    consentedAt.timeIntervalSince1970
                ) == SQLITE_OK,
                sqlite3_bind_double(
                    profileStatement,
                    4,
                    completedAt.timeIntervalSince1970
                ) == SQLITE_OK
            else {
                throw SQLiteFaceEmbeddingStoreError.operationFailed
            }
            try step(profileStatement, expecting: SQLITE_DONE)

            for record in records {
                try save(record)
            }

            let pruneStatement = try prepare(
                "DELETE FROM face_embeddings "
                    + "WHERE member_id = ? AND model_version = ? "
                    + "AND id NOT IN ("
                    + "SELECT id FROM face_embeddings "
                    + "WHERE member_id = ? AND model_version = ? "
                    + "ORDER BY created_at DESC, id DESC LIMIT ?);"
            )
            defer { sqlite3_finalize(pruneStatement) }
            try bind(existingMemberID.rawValue, at: 1, in: pruneStatement)
            try bind(modelVersion, at: 2, in: pruneStatement)
            try bind(existingMemberID.rawValue, at: 3, in: pruneStatement)
            try bind(modelVersion, at: 4, in: pruneStatement)
            guard sqlite3_bind_int64(pruneStatement, 5, Int64(maxSamplesPerMember)) == SQLITE_OK else {
                throw SQLiteFaceEmbeddingStoreError.operationFailed
            }
            try step(pruneStatement, expecting: SQLITE_DONE)

            try execute("COMMIT;")
        } catch let error as SQLiteFaceEmbeddingStoreError {
            try? execute("ROLLBACK;")
            throw error
        } catch {
            try? execute("ROLLBACK;")
            throw .operationFailed
        }
    }

    func address(
        for memberID: MemberID
    ) throws(SQLiteFaceEmbeddingStoreError) -> VoiceMemberAddress? {
        let statement = try prepare(
            "SELECT spoken_label FROM local_member_profiles WHERE member_id = ?;"
        )
        defer { sqlite3_finalize(statement) }
        try bind(memberID.rawValue, at: 1, in: statement)

        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard
            result == SQLITE_ROW,
            let pointer = sqlite3_column_text(statement, 0),
            let spokenLabel = pointer.withMemoryRebound(
                to: CChar.self,
                capacity: 1,
                { String(validatingCString: $0) }
            ),
            let address = try? VoiceMemberAddress(spokenLabel: spokenLabel),
            sqlite3_step(statement) == SQLITE_DONE
        else {
            throw .invalidStoredRecord
        }
        return address
    }

    private func sFaceRecords(
        memberID: MemberID?
    ) throws(SQLiteFaceEmbeddingStoreError) -> [FaceEmbeddingRecord] {
        let sql: String
        if memberID == nil {
            sql = "SELECT member_id, model_version, embedding, created_at "
                + "FROM face_embeddings WHERE model_version = ? "
                + "ORDER BY member_id ASC, created_at ASC, id ASC;"
        } else {
            sql = "SELECT member_id, model_version, embedding, created_at "
                + "FROM face_embeddings WHERE member_id = ? AND model_version = ? "
                + "ORDER BY created_at ASC, id ASC;"
        }

        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }

        var parameterIndex: Int32 = 1
        if let memberID {
            try bind(memberID.rawValue, at: parameterIndex, in: statement)
            parameterIndex += 1
        }
        try bind(
            SFaceEmbeddingRecordCodec.modelVersion,
            at: parameterIndex,
            in: statement
        )

        var records: [FaceEmbeddingRecord] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            guard let memberPointer = sqlite3_column_text(statement, 0),
                  let rawMemberID = memberPointer.withMemoryRebound(
                      to: CChar.self,
                      capacity: 1,
                      {
                          String(validatingCString: $0)
                      }
                  ),
                  let storedMemberID = try? MemberID(rawValue: rawMemberID),
                  let storedModelPointer = sqlite3_column_text(statement, 1),
                  let storedModelVersion = storedModelPointer.withMemoryRebound(
                      to: CChar.self,
                      capacity: 1,
                      {
                          String(validatingCString: $0)
                      }
                  ),
                  storedModelVersion == SFaceEmbeddingRecordCodec.modelVersion
            else {
                throw .invalidStoredRecord
            }

            let byteCount = Int(sqlite3_column_bytes(statement, 2))
            guard byteCount >= 0 else { throw .invalidStoredRecord }
            let embedding: Data
            if byteCount == 0 {
                embedding = Data()
            } else if let bytes = sqlite3_column_blob(statement, 2) {
                embedding = Data(bytes: bytes, count: byteCount)
            } else {
                throw .invalidStoredRecord
            }

            records.append(FaceEmbeddingRecord(
                memberID: storedMemberID,
                modelVersion: storedModelVersion,
                embedding: embedding,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))
            ))
            result = sqlite3_step(statement)
        }

        guard result == SQLITE_DONE else { throw .operationFailed }
        return records
    }

    private func decodeSFaceSamples(
        from records: [FaceEmbeddingRecord]
    ) throws(SQLiteFaceEmbeddingStoreError) -> [StoredFaceEmbeddingSample] {
        var samples: [StoredFaceEmbeddingSample] = []
        samples.reserveCapacity(records.count)
        for record in records {
            do {
                let embedding = try SFaceEmbeddingRecordCodec.decode(
                    record.embedding,
                    modelVersion: record.modelVersion
                )
                samples.append(StoredFaceEmbeddingSample(
                    memberID: record.memberID,
                    embedding: embedding
                ))
            } catch {
                throw .invalidStoredRecord
            }
        }
        return samples
    }

    private func prepare(_ sql: String) throws(SQLiteFaceEmbeddingStoreError) -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection.pointer, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else { throw .statementPreparationFailed }
        return statement
    }

    private func bind(
        _ value: String,
        at index: Int32,
        in statement: OpaquePointer
    ) throws(SQLiteFaceEmbeddingStoreError) {
        let result = value.withCString { pointer in
            sqlite3_bind_text(
                statement,
                index,
                pointer,
                -1,
                unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            )
        }
        guard result == SQLITE_OK else { throw .operationFailed }
    }

    private func bind(
        _ value: Data,
        at index: Int32,
        in statement: OpaquePointer
    ) throws(SQLiteFaceEmbeddingStoreError) {
        let result = value.withUnsafeBytes { bytes in
            sqlite3_bind_blob(
                statement,
                index,
                bytes.baseAddress,
                Int32(value.count),
                unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            )
        }
        guard result == SQLITE_OK else { throw .operationFailed }
    }

    private func bindOptional(
        _ value: String?,
        at index: Int32,
        in statement: OpaquePointer
    ) throws(SQLiteFaceEmbeddingStoreError) {
        guard let value else {
            guard sqlite3_bind_null(statement, index) == SQLITE_OK else {
                throw .operationFailed
            }
            return
        }
        try bind(value, at: index, in: statement)
    }

    private func bindOptionalInt(
        _ value: Int?,
        at index: Int32,
        in statement: OpaquePointer
    ) throws(SQLiteFaceEmbeddingStoreError) {
        guard let value else {
            guard sqlite3_bind_null(statement, index) == SQLITE_OK else {
                throw .operationFailed
            }
            return
        }
        guard sqlite3_bind_int64(statement, index, Int64(value)) == SQLITE_OK else {
            throw .operationFailed
        }
    }

    private func optionalIntColumn(
        from statement: OpaquePointer,
        at index: Int32
    ) -> Int? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(statement, index))
    }

    private func stringColumn(
        from statement: OpaquePointer,
        at index: Int32
    ) -> String? {
        guard let pointer = sqlite3_column_text(statement, index) else { return nil }
        return pointer.withMemoryRebound(to: CChar.self, capacity: 1) {
            String(validatingCString: $0)
        }
    }

    private func step(
        _ statement: OpaquePointer,
        expecting expectedResult: Int32
    ) throws(SQLiteFaceEmbeddingStoreError) {
        guard sqlite3_step(statement) == expectedResult else { throw .operationFailed }
    }

    private func execute(_ sql: String) throws(SQLiteFaceEmbeddingStoreError) {
        guard sqlite3_exec(connection.pointer, sql, nil, nil, nil) == SQLITE_OK else {
            throw .operationFailed
        }
    }

    private static func createSchema(_ database: OpaquePointer) throws(SQLiteFaceEmbeddingStoreError) {
        let sql = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS face_embeddings (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            member_id TEXT NOT NULL,
            model_version TEXT NOT NULL,
            embedding BLOB NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS face_embeddings_member
            ON face_embeddings(member_id, created_at);
        CREATE INDEX IF NOT EXISTS face_embeddings_model_member
            ON face_embeddings(model_version, member_id, created_at);
        CREATE TABLE IF NOT EXISTS local_member_profiles (
            member_id TEXT PRIMARY KEY,
            spoken_label TEXT NOT NULL,
            consented_at REAL NOT NULL,
            completed_at REAL NOT NULL,
            member_number TEXT,
            member_number_normalized TEXT,
            real_name TEXT,
            birthday_month INTEGER,
            birthday_day INTEGER,
            coach_notes TEXT
        );
        """
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw .operationFailed
        }

        try migrateLocalMemberProfilesColumnsIfNeeded(database)

        let indexSQL = """
        CREATE UNIQUE INDEX IF NOT EXISTS local_member_profiles_member_number_unique
            ON local_member_profiles(member_number_normalized)
            WHERE member_number_normalized IS NOT NULL;
        """
        guard sqlite3_exec(database, indexSQL, nil, nil, nil) == SQLITE_OK else {
            throw .operationFailed
        }
    }

    private static func migrateLocalMemberProfilesColumnsIfNeeded(
        _ database: OpaquePointer
    ) throws(SQLiteFaceEmbeddingStoreError) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "PRAGMA table_info(local_member_profiles);",
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw .statementPreparationFailed
        }
        defer { sqlite3_finalize(statement) }

        var existingColumns = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let pointer = sqlite3_column_text(statement, 1) {
                let columnName = pointer.withMemoryRebound(to: CChar.self, capacity: 1) {
                    String(validatingCString: $0)
                }
                if let columnName {
                    existingColumns.insert(columnName)
                }
            }
        }

        let requiredColumns: [(name: String, definition: String)] = [
            ("member_number", "TEXT"),
            ("member_number_normalized", "TEXT"),
            ("real_name", "TEXT"),
            ("birthday_month", "INTEGER"),
            ("birthday_day", "INTEGER"),
            ("coach_notes", "TEXT"),
        ]
        for column in requiredColumns where !existingColumns.contains(column.name) {
            let alterSQL = "ALTER TABLE local_member_profiles ADD COLUMN \(column.name) \(column.definition);"
            guard sqlite3_exec(database, alterSQL, nil, nil, nil) == SQLITE_OK else {
                throw .operationFailed
            }
        }
    }
}

private final class SQLiteEmbeddingConnection: @unchecked Sendable {
    let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        sqlite3_close(pointer)
    }
}
#endif
