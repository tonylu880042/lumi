import Foundation
import LumiDomain
import OSLog

/// Record type stored in the private CloudKit backup zone.
public enum CloudKitBackupRecordKind: String, Codable, Equatable, Sendable {
    case memberIdentity = "LumiMemberIdentityBackup"
    case memberMemory = "LumiMemberMemoryBackup"
}

/// Framework-neutral CloudKit record envelope owned by Infrastructure.
public struct CloudKitZoneBackupRecord: Equatable, Sendable {
    public let recordName: String
    public let kind: CloudKitBackupRecordKind
    public let schemaVersion: Int
    public let payload: Data

    public init(
        recordName: String,
        kind: CloudKitBackupRecordKind,
        schemaVersion: Int,
        payload: Data
    ) {
        self.recordName = recordName
        self.kind = kind
        self.schemaVersion = schemaVersion
        self.payload = payload
    }
}

/// Incremental change batch returned by a custom CloudKit record zone.
public struct CloudKitZoneChangeBatch: Equatable, Sendable {
    public let changedRecords: [CloudKitZoneBackupRecord]
    public let deletedRecordNames: [String]
    public let nextChangeTokenData: Data?

    public init(
        changedRecords: [CloudKitZoneBackupRecord],
        deletedRecordNames: [String],
        nextChangeTokenData: Data?
    ) {
        self.changedRecords = changedRecords
        self.deletedRecordNames = deletedRecordNames
        self.nextChangeTokenData = nextChangeTokenData
    }
}

/// Typed, payload-free errors emitted by the CloudKit zone transport seam.
public enum CloudKitZoneSyncError: Error, Equatable, Sendable {
    case accountUnavailable
    case changeTokenExpired
    case unavailable
}

/// Narrow CloudKit custom-zone boundary so sync orchestration is 100% unit-testable offline.
public protocol CloudKitZoneSyncClient: Sendable {
    func ensureZoneExists() async throws
    func save(_ record: CloudKitZoneBackupRecord) async throws
    func delete(recordName: String) async throws
    func fetchChanges(since changeTokenData: Data?) async throws -> CloudKitZoneChangeBatch
}

/// Summary of one backup/restore sync pass (privacy-safe counts only).
public struct CloudKitBackupSyncSummary: Equatable, Sendable {
    public let uploadedRecords: Int
    public let deletedRemoteRecords: Int
    public let restoredIdentityChanges: Int
    public let deletedIdentityCount: Int
    public let restoredMemoryChanges: Int
    public let deletedMemoryCount: Int
    public let succeeded: Bool

    public static let failed = CloudKitBackupSyncSummary(
        uploadedRecords: 0,
        deletedRemoteRecords: 0,
        restoredIdentityChanges: 0,
        deletedIdentityCount: 0,
        restoredMemoryChanges: 0,
        deletedMemoryCount: 0,
        succeeded: false
    )
}

protocol IdentityBackupSyncStore: Sendable {
    func exportIdentityBackup(for memberID: MemberID) async throws -> MemberIdentityBackupSnapshot?
    func exportAllIdentityBackups() async throws -> [MemberIdentityBackupSnapshot]
    @discardableResult
    func mergeIdentityBackup(
        _ snapshot: MemberIdentityBackupSnapshot,
        maxSamplesPerMember: Int
    ) async throws -> Bool
    func deleteMemberIdentity(for memberID: MemberID) async throws
}

protocol MemoryBackupSyncStore: Sendable {
    func exportMemoryBackup(for memberID: MemberID) async throws -> MemberMemoryBackupSnapshot?
    func exportAllMemoryBackups() async throws -> [MemberMemoryBackupSnapshot]
    @discardableResult
    func mergeMemoryBackup(_ snapshot: MemberMemoryBackupSnapshot) async throws -> Bool
    func deleteMemoryBackup(for memberID: MemberID) async throws
}

#if canImport(SQLite3)
extension SQLiteFaceEmbeddingStore: IdentityBackupSyncStore {}
extension SQLiteMemberInteractionMemoryStore: MemoryBackupSyncStore {}
#endif

/// Coordinates event-triggered automatic backup, persistent offline retry queues,
/// and startup incremental restore across Apple CloudKit private databases.
public actor CloudKitAutoBackupCoordinator {
    static let identityRecordPrefix = "identity-"
    static let memoryRecordPrefix = "memory-"
    static let currentSchemaVersion = 1

    private struct PersistedSyncState: Codable, Equatable {
        var serverChangeTokenData: Data?
        var hasCompletedInitialBackfill: Bool = false
        var pendingUpsertIdentityMemberIDs: Set<String> = []
        var pendingDeleteIdentityMemberIDs: Set<String> = []
        var pendingUpsertMemoryMemberIDs: Set<String> = []
        var pendingDeleteMemoryMemberIDs: Set<String> = []
    }

    private static let logger = Logger(
        subsystem: "com.curves.lumi",
        category: "cloudkit-auto-backup"
    )

    private let client: any CloudKitZoneSyncClient
    private let identityStore: any IdentityBackupSyncStore
    private let memoryStore: any MemoryBackupSyncStore
    private let stateFileURL: URL
    private let onIdentityGalleryChanged: (@Sendable () async -> Void)?
    private var state: PersistedSyncState
    private var isZonePrepared = false
    private var syncInFlight = false

    init(
        client: any CloudKitZoneSyncClient,
        identityStore: any IdentityBackupSyncStore,
        memoryStore: any MemoryBackupSyncStore,
        stateFileURL: URL,
        onIdentityGalleryChanged: (@Sendable () async -> Void)? = nil
    ) {
        self.client = client
        self.identityStore = identityStore
        self.memoryStore = memoryStore
        self.stateFileURL = stateFileURL
        self.onIdentityGalleryChanged = onIdentityGalleryChanged
        self.state = Self.loadState(from: stateFileURL)
    }

    public static func identityRecordName(for memberID: MemberID) -> String {
        "\(identityRecordPrefix)\(memberID.rawValue)"
    }

    public static func memoryRecordName(for memberID: MemberID) -> String {
        "\(memoryRecordPrefix)\(memberID.rawValue)"
    }

#if canImport(SQLite3)
    /// Opens the shared WAL-mode identity SQLite database alongside the live
    /// memory store so startup CloudKit backup/restore can run immediately
    /// without waiting for Core ML models to load.
    public static func makeLiveCoordinator(
        identityDatabaseURL: URL,
        memoryStore: SQLiteMemberInteractionMemoryStore,
        stateFileURL: URL,
        client: any CloudKitZoneSyncClient,
        onIdentityGalleryChanged: (@Sendable () async -> Void)? = nil
    ) throws -> CloudKitAutoBackupCoordinator {
        let identityStore = try SQLiteFaceEmbeddingStore(databaseURL: identityDatabaseURL)
        return CloudKitAutoBackupCoordinator(
            client: client,
            identityStore: identityStore,
            memoryStore: memoryStore,
            stateFileURL: stateFileURL,
            onIdentityGalleryChanged: onIdentityGalleryChanged
        )
    }
#endif

    public func recordIdentityMutation(for memberID: MemberID, kind: BackupMutationKind) async {
        switch kind {
        case .upsert:
            state.pendingUpsertIdentityMemberIDs.insert(memberID.rawValue)
            state.pendingDeleteIdentityMemberIDs.remove(memberID.rawValue)
        case .delete:
            state.pendingDeleteIdentityMemberIDs.insert(memberID.rawValue)
            state.pendingUpsertIdentityMemberIDs.remove(memberID.rawValue)
        }
        persistState()
        await flushPendingQueue()
    }

    public func recordMemoryMutation(for memberID: MemberID, kind: BackupMutationKind) async {
        switch kind {
        case .upsert:
            state.pendingUpsertMemoryMemberIDs.insert(memberID.rawValue)
            state.pendingDeleteMemoryMemberIDs.remove(memberID.rawValue)
        case .delete:
            state.pendingDeleteMemoryMemberIDs.insert(memberID.rawValue)
            state.pendingUpsertMemoryMemberIDs.remove(memberID.rawValue)
        }
        persistState()
        await flushPendingQueue()
    }

    @discardableResult
    public func syncNow() async -> CloudKitBackupSyncSummary {
        guard !syncInFlight else { return .failed }
        syncInFlight = true
        defer { syncInFlight = false }

        do {
            try await ensureZonePrepared()
        } catch {
            Self.logger.notice("cloudkit_sync_skipped_zone_unavailable")
            return .failed
        }

        // 1. Pull remote changes (with automatic change-token-expired recovery)
        let batch: CloudKitZoneChangeBatch
        do {
            batch = try await fetchChangesWithTokenRecovery()
        } catch {
            Self.logger.notice("cloudkit_sync_fetch_failed")
            return .failed
        }

        var restoredIdentityChanges = 0
        var deletedIdentityCount = 0
        var restoredMemoryChanges = 0
        var deletedMemoryCount = 0
        var remotelyKnownIdentityIDs = Set<String>()
        var remotelyKnownMemoryIDs = Set<String>()

        let decoder = JSONDecoder()
        for record in batch.changedRecords {
            switch record.kind {
            case .memberIdentity:
                if let snapshot = try? decoder.decode(
                    MemberIdentityBackupSnapshot.self,
                    from: record.payload
                ) {
                    remotelyKnownIdentityIDs.insert(snapshot.memberID)
                    if !state.pendingDeleteIdentityMemberIDs.contains(snapshot.memberID),
                       !state.pendingUpsertIdentityMemberIDs.contains(snapshot.memberID),
                       let changed = try? await identityStore.mergeIdentityBackup(
                           snapshot,
                           maxSamplesPerMember: CoreMLIdentityCalibrationService.maxSamplesPerEnrolledMember
                       ),
                       changed {
                        restoredIdentityChanges += 1
                    }
                }
            case .memberMemory:
                if let snapshot = try? decoder.decode(
                    MemberMemoryBackupSnapshot.self,
                    from: record.payload
                ) {
                    remotelyKnownMemoryIDs.insert(snapshot.memberID)
                    if !state.pendingDeleteMemoryMemberIDs.contains(snapshot.memberID),
                       !state.pendingUpsertMemoryMemberIDs.contains(snapshot.memberID),
                       let changed = try? await memoryStore.mergeMemoryBackup(snapshot),
                       changed {
                        restoredMemoryChanges += 1
                    }
                }
            }
        }

        for deletedName in batch.deletedRecordNames {
            if let rawID = Self.memberIDRawValue(from: deletedName, prefix: Self.identityRecordPrefix),
               !state.pendingUpsertIdentityMemberIDs.contains(rawID),
               let memberID = try? MemberID(rawValue: rawID) {
                if (try? await identityStore.deleteMemberIdentity(for: memberID)) != nil {
                    deletedIdentityCount += 1
                }
            } else if let rawID = Self.memberIDRawValue(from: deletedName, prefix: Self.memoryRecordPrefix),
                      !state.pendingUpsertMemoryMemberIDs.contains(rawID),
                      let memberID = try? MemberID(rawValue: rawID) {
                if (try? await memoryStore.deleteMemoryBackup(for: memberID)) != nil {
                    deletedMemoryCount += 1
                }
            }
        }

        state.serverChangeTokenData = batch.nextChangeTokenData

        // 2. First-ever sync backfill: ensure pre-existing enrolled members on
        // this device are uploaded automatically to CloudKit.
        if !state.hasCompletedInitialBackfill {
            if let existingIdentities = try? await identityStore.exportAllIdentityBackups() {
                for snapshot in existingIdentities where !remotelyKnownIdentityIDs.contains(snapshot.memberID) {
                    if !state.pendingDeleteIdentityMemberIDs.contains(snapshot.memberID) {
                        state.pendingUpsertIdentityMemberIDs.insert(snapshot.memberID)
                    }
                }
            }
            if let existingMemories = try? await memoryStore.exportAllMemoryBackups() {
                for snapshot in existingMemories where !remotelyKnownMemoryIDs.contains(snapshot.memberID) {
                    if !state.pendingDeleteMemoryMemberIDs.contains(snapshot.memberID) {
                        state.pendingUpsertMemoryMemberIDs.insert(snapshot.memberID)
                    }
                }
            }
            state.hasCompletedInitialBackfill = true
        }
        persistState()

        // 3. Flush pending local upserts & deletions
        let flushCounts = await flushPendingQueue()

        if restoredIdentityChanges > 0 || deletedIdentityCount > 0 {
            await onIdentityGalleryChanged?()
        }

        Self.logger.info(
            "cloudkit_sync_completed uploaded=\(flushCounts.uploaded, privacy: .public) deleted_remote=\(flushCounts.deleted, privacy: .public) restored_identity=\(restoredIdentityChanges, privacy: .public) deleted_identity=\(deletedIdentityCount, privacy: .public) restored_memory=\(restoredMemoryChanges, privacy: .public)"
        )

        return CloudKitBackupSyncSummary(
            uploadedRecords: flushCounts.uploaded,
            deletedRemoteRecords: flushCounts.deleted,
            restoredIdentityChanges: restoredIdentityChanges,
            deletedIdentityCount: deletedIdentityCount,
            restoredMemoryChanges: restoredMemoryChanges,
            deletedMemoryCount: deletedMemoryCount,
            succeeded: true
        )
    }

    private func ensureZonePrepared() async throws {
        if isZonePrepared { return }
        try await client.ensureZoneExists()
        isZonePrepared = true
    }

    private func fetchChangesWithTokenRecovery() async throws -> CloudKitZoneChangeBatch {
        do {
            return try await client.fetchChanges(since: state.serverChangeTokenData)
        } catch CloudKitZoneSyncError.changeTokenExpired {
            state.serverChangeTokenData = nil
            persistState()
            return try await client.fetchChanges(since: nil)
        }
    }

    @discardableResult
    private func flushPendingQueue() async -> (uploaded: Int, deleted: Int) {
        guard !state.pendingUpsertIdentityMemberIDs.isEmpty
                || !state.pendingDeleteIdentityMemberIDs.isEmpty
                || !state.pendingUpsertMemoryMemberIDs.isEmpty
                || !state.pendingDeleteMemoryMemberIDs.isEmpty else {
            return (0, 0)
        }

        do {
            try await ensureZonePrepared()
        } catch {
            return (0, 0)
        }

        let encoder = JSONEncoder()
        var uploaded = 0
        var deleted = 0

        for rawID in Array(state.pendingUpsertIdentityMemberIDs) {
            guard let memberID = try? MemberID(rawValue: rawID) else {
                state.pendingUpsertIdentityMemberIDs.remove(rawID)
                continue
            }
            guard let snapshot = try? await identityStore.exportIdentityBackup(for: memberID) else {
                state.pendingUpsertIdentityMemberIDs.remove(rawID)
                continue
            }
            guard let payload = try? encoder.encode(snapshot) else { continue }
            do {
                try await client.save(CloudKitZoneBackupRecord(
                    recordName: Self.identityRecordName(for: memberID),
                    kind: .memberIdentity,
                    schemaVersion: Self.currentSchemaVersion,
                    payload: payload
                ))
                state.pendingUpsertIdentityMemberIDs.remove(rawID)
                uploaded += 1
            } catch {
                // Keep in queue for automatic retry when network/iCloud recovers.
                continue
            }
        }

        for rawID in Array(state.pendingDeleteIdentityMemberIDs) {
            guard let memberID = try? MemberID(rawValue: rawID) else {
                state.pendingDeleteIdentityMemberIDs.remove(rawID)
                continue
            }
            do {
                try await client.delete(recordName: Self.identityRecordName(for: memberID))
                state.pendingDeleteIdentityMemberIDs.remove(rawID)
                deleted += 1
            } catch {
                continue
            }
        }

        for rawID in Array(state.pendingUpsertMemoryMemberIDs) {
            guard let memberID = try? MemberID(rawValue: rawID) else {
                state.pendingUpsertMemoryMemberIDs.remove(rawID)
                continue
            }
            guard let snapshot = try? await memoryStore.exportMemoryBackup(for: memberID) else {
                state.pendingUpsertMemoryMemberIDs.remove(rawID)
                continue
            }
            guard let payload = try? encoder.encode(snapshot) else { continue }
            do {
                try await client.save(CloudKitZoneBackupRecord(
                    recordName: Self.memoryRecordName(for: memberID),
                    kind: .memberMemory,
                    schemaVersion: Self.currentSchemaVersion,
                    payload: payload
                ))
                state.pendingUpsertMemoryMemberIDs.remove(rawID)
                uploaded += 1
            } catch {
                continue
            }
        }

        for rawID in Array(state.pendingDeleteMemoryMemberIDs) {
            guard let memberID = try? MemberID(rawValue: rawID) else {
                state.pendingDeleteMemoryMemberIDs.remove(rawID)
                continue
            }
            do {
                try await client.delete(recordName: Self.memoryRecordName(for: memberID))
                state.pendingDeleteMemoryMemberIDs.remove(rawID)
                deleted += 1
            } catch {
                continue
            }
        }

        persistState()
        return (uploaded, deleted)
    }

    private func persistState() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        let directory = stateFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: stateFileURL, options: .atomic)
    }

    private static func loadState(from url: URL) -> PersistedSyncState {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PersistedSyncState.self, from: data) else {
            return PersistedSyncState()
        }
        return decoded
    }

    private static func memberIDRawValue(from recordName: String, prefix: String) -> String? {
        guard recordName.hasPrefix(prefix) else { return nil }
        let suffix = String(recordName.dropFirst(prefix.count))
        return suffix.isEmpty ? nil : suffix
    }
}
