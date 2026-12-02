import Foundation
import LumiDomain

/// Mutation signal emitted by local SQLite stores for background CloudKit sync.
public enum BackupMutationKind: Equatable, Sendable {
    case upsert
    case delete
}

/// Serializable embedding sample inside a per-member CloudKit backup payload.
public struct FaceEmbeddingBackupSample: Equatable, Codable, Sendable {
    public let modelVersion: String
    public let embeddingData: Data
    public let createdAt: Date

    public init(modelVersion: String, embeddingData: Data, createdAt: Date) {
        self.modelVersion = modelVersion
        self.embeddingData = embeddingData
        self.createdAt = createdAt
    }
}

/// Serializable per-member face-recognition + spoken-label + coach-only profile backup snapshot.
public struct MemberIdentityBackupSnapshot: Equatable, Codable, Sendable {
    public static let currentProfileMetadataVersion = 1

    public let memberID: String
    public let spokenLabel: String?
    public let profileMetadataVersion: Int?
    public let memberNumber: String?
    public let realName: String?
    public let birthdayMonth: Int?
    public let birthdayDay: Int?
    public let coachNotes: String?
    public let consentedAt: Date?
    public let completedAt: Date?
    public let samples: [FaceEmbeddingBackupSample]

    public init(
        memberID: String,
        spokenLabel: String?,
        profileMetadataVersion: Int? = nil,
        memberNumber: String? = nil,
        realName: String? = nil,
        birthdayMonth: Int? = nil,
        birthdayDay: Int? = nil,
        coachNotes: String? = nil,
        consentedAt: Date?,
        completedAt: Date?,
        samples: [FaceEmbeddingBackupSample]
    ) {
        self.memberID = memberID
        self.spokenLabel = spokenLabel
        self.profileMetadataVersion = profileMetadataVersion
        self.memberNumber = memberNumber
        self.realName = realName
        self.birthdayMonth = birthdayMonth
        self.birthdayDay = birthdayDay
        self.coachNotes = coachNotes
        self.consentedAt = consentedAt
        self.completedAt = completedAt
        self.samples = samples
    }
}

/// Serializable interaction-memory event inside a per-member CloudKit backup payload.
public struct MemberMemoryBackupEvent: Equatable, Codable, Sendable {
    public let eventID: String
    public let interactionID: String
    public let kind: String
    public let source: String
    public let recordedAt: Date
    public let exerciseDisclosure: String?

    public init(
        eventID: String,
        interactionID: String,
        kind: String,
        source: String,
        recordedAt: Date,
        exerciseDisclosure: String?
    ) {
        self.eventID = eventID
        self.interactionID = interactionID
        self.kind = kind
        self.source = source
        self.recordedAt = recordedAt
        self.exerciseDisclosure = exerciseDisclosure
    }
}

/// Serializable per-member interaction-memory backup snapshot (weekly encounters
/// and optional exercise memory).
public struct MemberMemoryBackupSnapshot: Equatable, Codable, Sendable {
    public let memberID: String
    public let consentEnabled: Bool
    public let consentedAt: Date?
    public let events: [MemberMemoryBackupEvent]

    public init(
        memberID: String,
        consentEnabled: Bool,
        consentedAt: Date?,
        events: [MemberMemoryBackupEvent]
    ) {
        self.memberID = memberID
        self.consentEnabled = consentEnabled
        self.consentedAt = consentedAt
        self.events = events
    }
}
