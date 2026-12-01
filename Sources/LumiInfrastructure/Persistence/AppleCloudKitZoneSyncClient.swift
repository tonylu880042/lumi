#if canImport(CloudKit)
import CloudKit
import Foundation

/// Production CloudKit Private Database transport backed by a dedicated custom
/// record zone (`LumiMemberBackupZone`). Custom zones support incremental
/// server-change-token sync and deletion tombstones with zero manual CloudKit
/// Dashboard index configuration.
public actor AppleCloudKitZoneSyncClient: CloudKitZoneSyncClient {
    public static let defaultContainerIdentifier = "iCloud.com.curves.lumi.live"
    public static let zoneName = "LumiMemberBackupZone"

    private enum FieldKey {
        static let schemaVersion = "schemaVersion"
        static let payload = "payload"
    }

    private let containerIdentifier: String
    private lazy var container = CKContainer(identifier: containerIdentifier)
    private let zoneID = CKRecordZone.ID(
        zoneName: AppleCloudKitZoneSyncClient.zoneName,
        ownerName: CKCurrentUserDefaultName
    )

    public init(containerIdentifier: String = AppleCloudKitZoneSyncClient.defaultContainerIdentifier) {
        self.containerIdentifier = containerIdentifier
    }

    public func ensureZoneExists() async throws {
        let status = try await container.accountStatus()
        guard status == .available else {
            throw CloudKitZoneSyncError.accountUnavailable
        }
        let zone = CKRecordZone(zoneID: zoneID)
        do {
            _ = try await container.privateCloudDatabase.save(zone)
        } catch {
            throw Self.mapError(error)
        }
    }

    public func save(_ record: CloudKitZoneBackupRecord) async throws {
        let ckRecordID = CKRecord.ID(recordName: record.recordName, zoneID: zoneID)
        let ckRecord = CKRecord(recordType: record.kind.rawValue, recordID: ckRecordID)
        ckRecord[FieldKey.schemaVersion] = NSNumber(value: record.schemaVersion)
        ckRecord[FieldKey.payload] = record.payload as NSData

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let operation = CKModifyRecordsOperation(recordsToSave: [ckRecord], recordIDsToDelete: nil)
            operation.savePolicy = .changedKeys
            operation.qualityOfService = .utility
            operation.modifyRecordsResultBlock = { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: Self.mapError(error))
                }
            }
            self.container.privateCloudDatabase.add(operation)
        }
    }

    public func delete(recordName: String) async throws {
        let ckRecordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
        do {
            _ = try await container.privateCloudDatabase.deleteRecord(withID: ckRecordID)
        } catch let ckError as CKError where ckError.code == .unknownItem {
            // Already deleted on server — treat as idempotent success.
            return
        } catch {
            throw Self.mapError(error)
        }
    }

    public func fetchChanges(since changeTokenData: Data?) async throws -> CloudKitZoneChangeBatch {
        let previousToken: CKServerChangeToken?
        if let changeTokenData {
            previousToken = try? NSKeyedUnarchiver.unarchivedObject(
                ofClass: CKServerChangeToken.self,
                from: changeTokenData
            )
        } else {
            previousToken = nil
        }

        let collector = ZoneFetchCollector()
        let zoneConfig = CKFetchRecordZoneChangesOperation.ZoneConfiguration(
            previousServerChangeToken: previousToken
        )

        return try await withCheckedThrowingContinuation { continuation in
            let operation = CKFetchRecordZoneChangesOperation(
                recordZoneIDs: [zoneID],
                configurationsByRecordZoneID: [zoneID: zoneConfig]
            )
            operation.fetchAllChanges = true
            operation.qualityOfService = .utility

            operation.recordWasChangedBlock = { _, result in
                guard case .success(let ckRecord) = result,
                      let kind = CloudKitBackupRecordKind(rawValue: ckRecord.recordType),
                      let payload = ckRecord[FieldKey.payload] as? Data else {
                    return
                }
                let version = (ckRecord[FieldKey.schemaVersion] as? NSNumber)?.intValue ?? 1
                collector.addChanged(CloudKitZoneBackupRecord(
                    recordName: ckRecord.recordID.recordName,
                    kind: kind,
                    schemaVersion: version,
                    payload: payload
                ))
            }

            operation.recordWithIDWasDeletedBlock = { recordID, _ in
                collector.addDeleted(recordID.recordName)
            }

            operation.recordZoneFetchResultBlock = { _, result in
                switch result {
                case .success(let (serverChangeToken, _, _)):
                    let tokenData = try? NSKeyedArchiver.archivedData(
                        withRootObject: serverChangeToken,
                        requiringSecureCoding: true
                    )
                    collector.setNextTokenData(tokenData)
                case .failure(let error):
                    collector.setZoneError(Self.mapError(error))
                }
            }

            operation.fetchRecordZoneChangesResultBlock = { result in
                if let zoneError = collector.zoneError {
                    continuation.resume(throwing: zoneError)
                    return
                }
                switch result {
                case .success:
                    continuation.resume(returning: collector.makeBatch())
                case .failure(let error):
                    continuation.resume(throwing: Self.mapError(error))
                }
            }

            self.container.privateCloudDatabase.add(operation)
        }
    }

    private static func mapError(_ error: Error) -> CloudKitZoneSyncError {
        if let ckError = error as? CKError {
            switch ckError.code {
            case .notAuthenticated:
                return .accountUnavailable
            case .changeTokenExpired:
                return .changeTokenExpired
            default:
                return .unavailable
            }
        }
        return .unavailable
    }
}

private final class ZoneFetchCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var changedRecords: [CloudKitZoneBackupRecord] = []
    private var deletedRecordNames: [String] = []
    private var nextTokenData: Data?
    private var recordedError: CloudKitZoneSyncError?

    var zoneError: CloudKitZoneSyncError? {
        lock.withLock { recordedError }
    }

    func addChanged(_ record: CloudKitZoneBackupRecord) {
        lock.withLock { changedRecords.append(record) }
    }

    func addDeleted(_ recordName: String) {
        lock.withLock { deletedRecordNames.append(recordName) }
    }

    func setNextTokenData(_ data: Data?) {
        lock.withLock { nextTokenData = data }
    }

    func setZoneError(_ error: CloudKitZoneSyncError) {
        lock.withLock {
            if recordedError == nil { recordedError = error }
        }
    }

    func makeBatch() -> CloudKitZoneChangeBatch {
        lock.withLock {
            CloudKitZoneChangeBatch(
                changedRecords: changedRecords,
                deletedRecordNames: deletedRecordNames,
                nextChangeTokenData: nextTokenData
            )
        }
    }
}
#endif
