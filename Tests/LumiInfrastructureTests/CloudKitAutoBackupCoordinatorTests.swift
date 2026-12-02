import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("CloudKit auto-backup and restore coordinator")
struct CloudKitAutoBackupCoordinatorTests {
    @Test("backfills existing device data and automatically restores onto a brand new device")
    func backfillsAndRestoresOntoNewDevice() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let cloud = InMemoryCloudKitZoneServer()
        let identityA = try SQLiteFaceEmbeddingStore(databaseURL: dirA.appendingPathComponent("id.sqlite"))
        let memoryA = try SQLiteMemberInteractionMemoryStore(databaseURL: dirA.appendingPathComponent("mem.sqlite"))
        let memberID = try MemberID(rawValue: "member-meiling")
        let address = try VoiceMemberAddress(spokenLabel: "美玲")
        let embeddings = try [0, 1, 2].map(makeEmbedding)
        let day1 = Date(timeIntervalSince1970: 1_764_500_000)

        // Device A already had enrolled member + encounter before backup started
        try await identityA.commitVisitorEnrollment(
            memberID: memberID,
            address: address,
            consentedAt: day1,
            completedAt: day1,
            embeddings: embeddings
        )
        try await identityA.updateMemberProfile(
            for: memberID,
            address: address,
            details: MemberProfileDetails(
                memberNumber: try MemberNumber(rawValue: "CK-1001"),
                realName: "張美玲",
                birthday: try MemberBirthday(month: 9, day: 28),
                coachNotes: "偏好下午時段"
            )
        )
        let batch0 = try await memoryA.loadBatch(for: memberID, at: day1)
        _ = try await memoryA.append(
            MemberMemoryEvent(
                eventID: "meeting:1",
                interactionID: "session-1",
                kind: .meeting,
                source: .lumiObserved,
                recordedAt: day1,
                exerciseDisclosure: nil
            ),
            for: memberID,
            expectedRevision: batch0.revision
        )

        let coordinatorA = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identityA,
            memoryStore: memoryA,
            stateFileURL: dirA.appendingPathComponent("sync-state.json")
        )
        let summaryA = await coordinatorA.syncNow()
        #expect(summaryA.uploadedRecords == 2)
        #expect(summaryA.restoredIdentityChanges == 0)

        // Brand new Device B (e.g. iPhone 19) with empty SQLite databases
        let identityB = try SQLiteFaceEmbeddingStore(databaseURL: dirB.appendingPathComponent("id.sqlite"))
        let memoryB = try SQLiteMemberInteractionMemoryStore(databaseURL: dirB.appendingPathComponent("mem.sqlite"))
        let restoredProbe = RestoredNotificationProbe()
        let coordinatorB = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identityB,
            memoryStore: memoryB,
            stateFileURL: dirB.appendingPathComponent("sync-state.json"),
            onIdentityGalleryChanged: {
                await restoredProbe.markNotified()
            }
        )

        let summaryB = await coordinatorB.syncNow()
        #expect(summaryB.restoredIdentityChanges == 1)
        #expect(summaryB.restoredMemoryChanges == 1)
        #expect(await restoredProbe.count == 1)
        #expect(try await identityB.address(for: memberID) == address)
        #expect(try await identityB.localMemberProfiles() == [
            MemberMemoryProfile(
                memberID: memberID,
                spokenLabel: "美玲",
                memberNumber: try MemberNumber(rawValue: "CK-1001"),
                realName: "張美玲",
                birthday: try MemberBirthday(month: 9, day: 28),
                coachNotes: "偏好下午時段"
            )
        ])
        #expect(try await identityB.sFaceSamples(for: memberID).map(\.embedding) == embeddings)
        #expect(try await memoryB.loadBatch(for: memberID, at: day1).events.count == 1)
    }

    @Test("queues mutations while offline and flushes them automatically after restart when back online")
    func queuesOfflineMutationsAndRetriesAfterRestart() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cloud = InMemoryCloudKitZoneServer()
        await cloud.setOffline(true)
        let identity = try SQLiteFaceEmbeddingStore(databaseURL: dir.appendingPathComponent("id.sqlite"))
        let memory = try SQLiteMemberInteractionMemoryStore(databaseURL: dir.appendingPathComponent("mem.sqlite"))
        let stateURL = dir.appendingPathComponent("sync-state.json")
        let memberID = try MemberID(rawValue: "member-offline")
        let day1 = Date(timeIntervalSince1970: 1_764_500_000)

        try await identity.commitVisitorEnrollment(
            memberID: memberID,
            address: try VoiceMemberAddress(spokenLabel: "小芸"),
            consentedAt: day1,
            completedAt: day1,
            embeddings: try [3, 4, 5].map(makeEmbedding)
        )

        let coordinatorBeforeRestart = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identity,
            memoryStore: memory,
            stateFileURL: stateURL
        )
        await coordinatorBeforeRestart.recordIdentityMutation(for: memberID, kind: .upsert)
        #expect(await cloud.recordCount == 0)

        // Network returns after app relaunch
        await cloud.setOffline(false)
        let coordinatorAfterRestart = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identity,
            memoryStore: memory,
            stateFileURL: stateURL
        )
        let summary = await coordinatorAfterRestart.syncNow()
        #expect(summary.uploadedRecords >= 1)
        #expect(await cloud.recordCount == 1)
    }

    @Test("propagates member deletion to peer device on incremental sync")
    func propagatesDeletionToPeerDevice() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let cloud = InMemoryCloudKitZoneServer()
        let identityA = try SQLiteFaceEmbeddingStore(databaseURL: dirA.appendingPathComponent("id.sqlite"))
        let memoryA = try SQLiteMemberInteractionMemoryStore(databaseURL: dirA.appendingPathComponent("mem.sqlite"))
        let identityB = try SQLiteFaceEmbeddingStore(databaseURL: dirB.appendingPathComponent("id.sqlite"))
        let memoryB = try SQLiteMemberInteractionMemoryStore(databaseURL: dirB.appendingPathComponent("mem.sqlite"))
        let memberID = try MemberID(rawValue: "member-delete")
        let day1 = Date(timeIntervalSince1970: 1_764_500_000)

        try await identityA.commitVisitorEnrollment(
            memberID: memberID,
            address: try VoiceMemberAddress(spokenLabel: "小芳"),
            consentedAt: day1,
            completedAt: day1,
            embeddings: try [0, 1, 2].map(makeEmbedding)
        )

        let coordinatorA = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identityA,
            memoryStore: memoryA,
            stateFileURL: dirA.appendingPathComponent("sync-state.json")
        )
        let coordinatorB = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identityB,
            memoryStore: memoryB,
            stateFileURL: dirB.appendingPathComponent("sync-state.json")
        )

        _ = await coordinatorA.syncNow()
        _ = await coordinatorB.syncNow()
        #expect(try await identityB.address(for: memberID)?.spokenLabel == "小芳")

        // Delete on Device A
        try await identityA.deleteMemberIdentity(for: memberID)
        await coordinatorA.recordIdentityMutation(for: memberID, kind: .delete)

        // Peer Device B syncs incrementally and removes local copy
        let syncB = await coordinatorB.syncNow()
        #expect(syncB.deletedIdentityCount == 1)
        #expect(try await identityB.address(for: memberID) == nil)
        #expect(try await identityB.sFaceSamples(for: memberID).isEmpty)
    }

    @Test("recovers automatically when CloudKit reports an expired change token")
    func recoversFromExpiredChangeToken() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cloud = InMemoryCloudKitZoneServer()
        let identity = try SQLiteFaceEmbeddingStore(databaseURL: dir.appendingPathComponent("id.sqlite"))
        let memory = try SQLiteMemberInteractionMemoryStore(databaseURL: dir.appendingPathComponent("mem.sqlite"))
        let memberID = try MemberID(rawValue: "member-token")
        let day1 = Date(timeIntervalSince1970: 1_764_500_000)

        let snapshot = MemberIdentityBackupSnapshot(
            memberID: memberID.rawValue,
            spokenLabel: "莉莉",
            consentedAt: day1,
            completedAt: day1,
            samples: try [0, 1, 2].map { axis in
                FaceEmbeddingBackupSample(
                    modelVersion: SFaceEmbeddingRecordCodec.modelVersion,
                    embeddingData: try SFaceEmbeddingRecordCodec.encode(try makeEmbedding(axis: axis)),
                    createdAt: day1
                )
            }
        )
        try await cloud.save(CloudKitZoneBackupRecord(
            recordName: CloudKitAutoBackupCoordinator.identityRecordName(for: memberID),
            kind: .memberIdentity,
            schemaVersion: 1,
            payload: try JSONEncoder().encode(snapshot)
        ))
        await cloud.expireNextNonNilToken()

        let coordinator = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identity,
            memoryStore: memory,
            stateFileURL: dir.appendingPathComponent("sync-state.json")
        )
        // First sync stores a token
        _ = await coordinator.syncNow()
        // Delete locally to verify full re-fetch after token expiration restores it
        try await identity.deleteMemberIdentity(for: memberID)

        let recovered = await coordinator.syncNow()
        #expect(recovered.restoredIdentityChanges == 1)
        #expect(try await identity.address(for: memberID)?.spokenLabel == "莉莉")
    }

    @Test("offline clearMemory upsert is not resurrected by remote merge during syncNow")
    func offlineClearMemoryIsNotResurrectedDuringSync() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cloud = InMemoryCloudKitZoneServer()
        let identity = try SQLiteFaceEmbeddingStore(databaseURL: dir.appendingPathComponent("id.sqlite"))
        let memory = try SQLiteMemberInteractionMemoryStore(databaseURL: dir.appendingPathComponent("mem.sqlite"))
        let memberID = try MemberID(rawValue: "member-clear-sync")
        let day1 = Date(timeIntervalSince1970: 1_764_500_000)

        let batch0 = try await memory.loadBatch(for: memberID, at: day1)
        _ = try await memory.append(
            MemberMemoryEvent(
                eventID: "meeting:1",
                interactionID: "s1",
                kind: .meeting,
                source: .lumiObserved,
                recordedAt: day1,
                exerciseDisclosure: nil
            ),
            for: memberID,
            expectedRevision: batch0.revision
        )

        let coordinator = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identity,
            memoryStore: memory,
            stateFileURL: dir.appendingPathComponent("sync-state.json")
        )
        _ = await coordinator.syncNow()

        // Go offline, clear memory, and expire token so next sync re-fetches remote record
        await cloud.setOffline(true)
        try await memory.clearMemory(for: memberID)
        await coordinator.recordMemoryMutation(for: memberID, kind: .upsert)
        await cloud.expireNextNonNilToken()

        // Reconnect and sync: local cleared state must win and be uploaded, not resurrected
        await cloud.setOffline(false)
        _ = await coordinator.syncNow()

        #expect(try await memory.loadBatch(for: memberID, at: day1).events.isEmpty)
    }

    @Test("deleting an enrolled member propagates both identity and memory deletion to peer device")
    func deletingMemberPropagatesIdentityAndMemoryDeletion() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let cloud = InMemoryCloudKitZoneServer()
        let identityA = try SQLiteFaceEmbeddingStore(databaseURL: dirA.appendingPathComponent("id.sqlite"))
        let memoryA = try SQLiteMemberInteractionMemoryStore(databaseURL: dirA.appendingPathComponent("mem.sqlite"))
        let identityB = try SQLiteFaceEmbeddingStore(databaseURL: dirB.appendingPathComponent("id.sqlite"))
        let memoryB = try SQLiteMemberInteractionMemoryStore(databaseURL: dirB.appendingPathComponent("mem.sqlite"))
        let memberID = try MemberID(rawValue: "member-full-delete")
        let day1 = Date(timeIntervalSince1970: 1_764_500_000)

        try await identityA.commitVisitorEnrollment(
            memberID: memberID,
            address: try VoiceMemberAddress(spokenLabel: "小玉"),
            consentedAt: day1,
            completedAt: day1,
            embeddings: try [0, 1, 2].map(makeEmbedding)
        )
        let batch0 = try await memoryA.loadBatch(for: memberID, at: day1)
        _ = try await memoryA.append(
            MemberMemoryEvent(
                eventID: "meeting:1",
                interactionID: "s1",
                kind: .meeting,
                source: .lumiObserved,
                recordedAt: day1,
                exerciseDisclosure: nil
            ),
            for: memberID,
            expectedRevision: batch0.revision
        )

        let coordinatorA = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identityA,
            memoryStore: memoryA,
            stateFileURL: dirA.appendingPathComponent("sync-state.json")
        )
        let coordinatorB = CloudKitAutoBackupCoordinator(
            client: cloud,
            identityStore: identityB,
            memoryStore: memoryB,
            stateFileURL: dirB.appendingPathComponent("sync-state.json")
        )
        _ = await coordinatorA.syncNow()
        _ = await coordinatorB.syncNow()
        #expect(try await memoryB.loadBatch(for: memberID, at: day1).events.count == 1)

        try await identityA.deleteMemberIdentity(for: memberID)
        try await memoryA.deleteMemory(for: memberID)
        await coordinatorA.recordIdentityMutation(for: memberID, kind: .delete)
        await coordinatorA.recordMemoryMutation(for: memberID, kind: .delete)

        let syncB = await coordinatorB.syncNow()
        #expect(syncB.deletedIdentityCount == 1)
        #expect(syncB.deletedMemoryCount == 1)
        #expect(try await identityB.address(for: memberID) == nil)
        #expect(try await memoryB.loadBatch(for: memberID, at: day1).events.isEmpty)
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-ck-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeEmbedding(axis: Int) throws -> FaceEmbedding {
        var components = Array(repeating: Float.zero, count: SFaceEmbeddingRecordCodec.componentCount)
        components[axis] = 1
        return try FaceEmbedding(
            modelVersion: SFaceEmbeddingRecordCodec.modelVersion,
            components: components
        )
    }
}

private actor RestoredNotificationProbe {
    private(set) var count = 0
    func markNotified() { count += 1 }
}

private actor InMemoryCloudKitZoneServer: CloudKitZoneSyncClient {
    private struct ChangeEntry {
        let sequence: Int
        let recordName: String
        let record: CloudKitZoneBackupRecord?
    }

    private var offline = false
    private var shouldExpireNextNonNilToken = false
    private var recordsByName: [String: CloudKitZoneBackupRecord] = [:]
    private var changeLog: [ChangeEntry] = []
    private var sequence = 0

    var recordCount: Int { recordsByName.count }

    func setOffline(_ value: Bool) { offline = value }
    func expireNextNonNilToken() { shouldExpireNextNonNilToken = true }

    func ensureZoneExists() async throws {
        if offline { throw CloudKitZoneSyncError.unavailable }
    }

    func save(_ record: CloudKitZoneBackupRecord) async throws {
        if offline { throw CloudKitZoneSyncError.unavailable }
        recordsByName[record.recordName] = record
        sequence += 1
        changeLog.append(ChangeEntry(sequence: sequence, recordName: record.recordName, record: record))
    }

    func delete(recordName: String) async throws {
        if offline { throw CloudKitZoneSyncError.unavailable }
        recordsByName.removeValue(forKey: recordName)
        sequence += 1
        changeLog.append(ChangeEntry(sequence: sequence, recordName: recordName, record: nil))
    }

    func fetchChanges(since changeTokenData: Data?) async throws -> CloudKitZoneChangeBatch {
        if offline { throw CloudKitZoneSyncError.unavailable }
        if changeTokenData != nil, shouldExpireNextNonNilToken {
            shouldExpireNextNonNilToken = false
            throw CloudKitZoneSyncError.changeTokenExpired
        }

        let lastSeq: Int
        if let changeTokenData,
           let tokenString = String(data: changeTokenData, encoding: .utf8),
           let parsed = Int(tokenString) {
            lastSeq = parsed
        } else {
            // Full initial fetch of all live records
            return CloudKitZoneChangeBatch(
                changedRecords: Array(recordsByName.values),
                deletedRecordNames: [],
                nextChangeTokenData: Data("\(sequence)".utf8)
            )
        }

        let delta = changeLog.filter { $0.sequence > lastSeq }
        var changed: [String: CloudKitZoneBackupRecord] = [:]
        var deleted: Set<String> = []
        for entry in delta {
            if let record = entry.record {
                changed[entry.recordName] = record
                deleted.remove(entry.recordName)
            } else {
                changed.removeValue(forKey: entry.recordName)
                deleted.insert(entry.recordName)
            }
        }
        return CloudKitZoneChangeBatch(
            changedRecords: Array(changed.values),
            deletedRecordNames: Array(deleted),
            nextChangeTokenData: Data("\(sequence)".utf8)
        )
    }
}
