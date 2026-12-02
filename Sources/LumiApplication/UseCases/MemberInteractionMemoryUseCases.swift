import Foundation
import LumiDomain

/// Fixed failures for malformed inputs at the Application memory boundary.
public enum MemberMemoryUseCaseError: Error, Equatable, Sendable {
    case invalidSessionID
    case invalidInteractionID
    case invalidDate
    case invalidSpokenLabel
    case invalidMemberNumber
    case duplicateMemberNumber
    case invalidRealName
    case invalidBirthday
    case invalidCoachNotes
}

/// Result of loading mandatory encounters and optionally consented exercise facts.
public enum MemberMemoryLoadResult: Equatable, Sendable {
    case disabled
    case available(MemberMemorySessionContext)
}

public struct MemberMemorySessionContext: Equatable, Sendable {
    public let snapshot: MemberMemorySnapshot
    public let revision: UInt64
    public let exerciseMemoryEnabled: Bool

    public init(
        snapshot: MemberMemorySnapshot,
        revision: UInt64,
        exerciseMemoryEnabled: Bool = false
    ) {
        self.snapshot = snapshot
        self.revision = revision
        self.exerciseMemoryEnabled = exerciseMemoryEnabled
    }
}

/// Loads historical facts before the current meeting is recorded.
public struct LoadMemberMemoryUseCase: Sendable {
    private let store: any MemberInteractionMemoryStore
    private let policy: MemberInteractionMemoryPolicy

    public init(
        store: any MemberInteractionMemoryStore,
        policy: MemberInteractionMemoryPolicy = MemberInteractionMemoryPolicy()
    ) {
        self.store = store
        self.policy = policy
    }

    public func execute(
        for memberID: MemberID,
        at now: Date
    ) async throws -> MemberMemoryLoadResult {
        try Task.checkCancellation()
        let consent = try await store.consentStatus(for: memberID)
        let exerciseMemoryEnabled = if case .enabled = consent { true } else { false }
        let batch = try await store.loadBatch(for: memberID, at: now)
        try Task.checkCancellation()
        let events = exerciseMemoryEnabled ? batch.events : batch.events.filter {
            $0.kind == .meeting && $0.source == .lumiObserved
        }
        return .available(MemberMemorySessionContext(
            snapshot: policy.snapshot(
                from: events, at: now,
                timeZone: MemberInteractionMemoryPolicy.storeTimeZone
            ),
            revision: batch.revision,
            exerciseMemoryEnabled: exerciseMemoryEnabled
        ))
    }
}

/// Writes a reliable known-member observation independently of voice output.
public struct RecordMemberMeetingUseCase: Sendable {
    private let store: any MemberInteractionMemoryStore

    public init(store: any MemberInteractionMemoryStore) {
        self.store = store
    }

    public func execute(
        for memberID: MemberID,
        sessionID: String,
        at recordedAt: Date,
        expectedRevision: UInt64
    ) async throws -> MemberMemoryAppendResult {
        guard !sessionID.isEmpty else {
            throw MemberMemoryUseCaseError.invalidSessionID
        }
        guard recordedAt.timeIntervalSinceReferenceDate.isFinite else {
            throw MemberMemoryUseCaseError.invalidDate
        }

        let event = MemberMemoryEvent(
            eventID: "meeting:\(sessionID)",
            interactionID: sessionID,
            kind: .meeting,
            source: .lumiObserved,
            recordedAt: recordedAt,
            exerciseDisclosure: nil
        )
        try Task.checkCancellation()
        return try await store.append(
            event,
            for: memberID,
            expectedRevision: expectedRevision
        )
    }
}

/// Writes the only persistent exercise disclosure: an explicit statement that
/// the member completed exercise today. Session-only disclosures stay in the
/// active coordinator context.
public struct RecordMemberExerciseDisclosureUseCase: Sendable {
    private let store: any MemberInteractionMemoryStore

    public init(store: any MemberInteractionMemoryStore) {
        self.store = store
    }

    public func execute(
        for memberID: MemberID,
        disclosure: MemberExerciseDisclosure,
        interactionID: String,
        at recordedAt: Date,
        expectedRevision: UInt64
    ) async throws -> MemberMemoryAppendResult {
        guard !interactionID.isEmpty else {
            throw MemberMemoryUseCaseError.invalidInteractionID
        }
        guard recordedAt.timeIntervalSinceReferenceDate.isFinite else {
            throw MemberMemoryUseCaseError.invalidDate
        }
        guard disclosure.isPersistent else {
            return MemberMemoryAppendResult(
                outcome: .ignored,
                revision: expectedRevision
            )
        }

        let event = MemberMemoryEvent(
            eventID: "exercise:\(interactionID)",
            interactionID: interactionID,
            kind: .exerciseDisclosure,
            source: .memberReported,
            recordedAt: recordedAt,
            exerciseDisclosure: disclosure
        )
        try Task.checkCancellation()
        return try await store.append(
            event,
            for: memberID,
            expectedRevision: expectedRevision
        )
    }
}

/// Removes a previously persisted current-day completion after the member
/// clearly corrects or retracts it. The store enforces the session revision
/// and day boundary; this use case owns only input validation and cancellation.
public struct CorrectMemberExerciseDisclosureUseCase: Sendable {
    private let store: any MemberInteractionMemoryStore

    public init(store: any MemberInteractionMemoryStore) {
        self.store = store
    }

    public func execute(
        for memberID: MemberID,
        at now: Date,
        expectedRevision: UInt64
    ) async throws -> MemberMemoryCorrectionResult {
        guard now.timeIntervalSinceReferenceDate.isFinite else {
            throw MemberMemoryUseCaseError.invalidDate
        }
        try Task.checkCancellation()
        return try await store.correctExerciseDisclosure(
            for: memberID,
            at: now,
            expectedRevision: expectedRevision
        )
    }
}

/// Joins the local identity projection with consent state from the separate
/// interaction-memory store. This is the only Application boundary needed by
/// the Debug-Live operator screen; it never uses a display-name lookup or a
/// memory database `members` table.
public struct LoadMemberMemoryManagementProfilesUseCase: Sendable {
    private let store: any MemberInteractionMemoryStore
    private let directory: any MemberMemoryProfileDirectory
    private let policy: MemberInteractionMemoryPolicy

    public init(
        store: any MemberInteractionMemoryStore,
        directory: any MemberMemoryProfileDirectory,
        policy: MemberInteractionMemoryPolicy = MemberInteractionMemoryPolicy()
    ) {
        self.store = store
        self.directory = directory
        self.policy = policy
    }

    public func execute(at now: Date = Date()) async throws -> [MemberMemoryManagementProfile] {
        let profiles = try await directory.memberMemoryProfiles()
        var result: [MemberMemoryManagementProfile] = []
        result.reserveCapacity(profiles.count)
        for profile in profiles {
            let consent = try await store.consentStatus(for: profile.memberID)
            let batch = try await store.loadBatch(for: profile.memberID, at: now)
            let snapshot = policy.snapshot(
                from: batch.events,
                at: now,
                timeZone: MemberInteractionMemoryPolicy.storeTimeZone
            )
            result.append(
                MemberMemoryManagementProfile(
                    memberID: profile.memberID,
                    spokenLabel: profile.spokenLabel,
                    memberNumber: profile.memberNumber,
                    realName: profile.realName,
                    birthday: profile.birthday,
                    coachNotes: profile.coachNotes,
                    consent: consent,
                    weeklyMeetingDayCount: snapshot.weeklyMeetingDayCount
                )
            )
        }
        return result.sorted { lhs, rhs in
            lhs.memberID.rawValue < rhs.memberID.rawValue
        }
    }
}

/// Validated result returned after persisting an enrolled member profile update.
public struct UpdatedEnrolledMemberProfile: Equatable, Sendable {
    public let spokenLabel: String
    public let details: MemberProfileDetails

    public init(spokenLabel: String, details: MemberProfileDetails) {
        self.spokenLabel = spokenLabel
        self.details = details
    }
}

/// Validates and updates the locally enrolled spoken label and optional
/// coach-only profile fields (member number, real name, birthday, notes).
public struct UpdateEnrolledMemberProfileUseCase: Sendable {
    private let identityManagement: any LocalMemberIdentityManagementPort

    public init(identityManagement: any LocalMemberIdentityManagementPort) {
        self.identityManagement = identityManagement
    }

    @discardableResult
    public func execute(
        for memberID: MemberID,
        spokenLabel: String,
        memberNumber: String?,
        realName: String?,
        birthdayMonth: Int?,
        birthdayDay: Int?,
        coachNotes: String?
    ) async throws -> UpdatedEnrolledMemberProfile {
        let trimmedLabel = spokenLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let address = try? VoiceMemberAddress(spokenLabel: trimmedLabel) else {
            throw MemberMemoryUseCaseError.invalidSpokenLabel
        }

        let details: MemberProfileDetails
        do {
            details = try MemberProfileDetails.validated(
                memberNumber: memberNumber,
                realName: realName,
                birthdayMonth: birthdayMonth,
                birthdayDay: birthdayDay,
                coachNotes: coachNotes
            )
        } catch MemberProfileDetailsError.invalidMemberNumber {
            throw MemberMemoryUseCaseError.invalidMemberNumber
        } catch MemberProfileDetailsError.invalidRealName {
            throw MemberMemoryUseCaseError.invalidRealName
        } catch MemberProfileDetailsError.invalidBirthday {
            throw MemberMemoryUseCaseError.invalidBirthday
        } catch MemberProfileDetailsError.invalidCoachNotes {
            throw MemberMemoryUseCaseError.invalidCoachNotes
        }

        try Task.checkCancellation()
        do {
            try await identityManagement.updateMemberProfile(
                for: memberID,
                address: address,
                details: details
            )
        } catch LocalMemberIdentityManagementError.duplicateMemberNumber {
            throw MemberMemoryUseCaseError.duplicateMemberNumber
        }

        return UpdatedEnrolledMemberProfile(
            spokenLabel: address.spokenLabel,
            details: details
        )
    }
}

/// Validates and updates the locally enrolled spoken label for a member.
public struct RenameEnrolledMemberUseCase: Sendable {
    private let identityManagement: any LocalMemberIdentityManagementPort

    public init(identityManagement: any LocalMemberIdentityManagementPort) {
        self.identityManagement = identityManagement
    }

    public func execute(
        for memberID: MemberID,
        spokenLabel: String
    ) async throws {
        let trimmed = spokenLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let address = try? VoiceMemberAddress(spokenLabel: trimmed) else {
            throw MemberMemoryUseCaseError.invalidSpokenLabel
        }
        try Task.checkCancellation()
        try await identityManagement.updateSpokenLabel(
            for: memberID,
            address: address
        )
    }
}

/// Permanently removes a member's enrolled face identity and interaction memory.
public struct DeleteEnrolledMemberUseCase: Sendable {
    private let identityManagement: any LocalMemberIdentityManagementPort
    private let memoryStore: any MemberInteractionMemoryStore

    public init(
        identityManagement: any LocalMemberIdentityManagementPort,
        memoryStore: any MemberInteractionMemoryStore
    ) {
        self.identityManagement = identityManagement
        self.memoryStore = memoryStore
    }

    public func execute(for memberID: MemberID) async throws {
        try Task.checkCancellation()
        try await identityManagement.deleteEnrolledMember(for: memberID)
        try await memoryStore.deleteMemory(for: memberID)
    }
}

/// Enables or disables optional member-reported exercise-state memory.
/// Observed encounters remain enabled independently of this setting.
public struct SetMemberMemoryConsentUseCase: Sendable {
    private let store: any MemberInteractionMemoryStore

    public init(store: any MemberInteractionMemoryStore) {
        self.store = store
    }

    public func execute(
        for memberID: MemberID,
        enabled: Bool,
        at consentedAt: Date
    ) async throws {
        guard consentedAt.timeIntervalSinceReferenceDate.isFinite else {
            throw MemberMemoryUseCaseError.invalidDate
        }
        let status: MemberMemoryConsentStatus = enabled
            ? .enabled(consentedAt: consentedAt)
            : .disabled
        try await store.setConsent(for: memberID, status: status)
    }
}

/// Removes interaction-memory records while preserving local identity data.
public struct ClearMemberMemoryUseCase: Sendable {
    private let store: any MemberInteractionMemoryStore

    public init(store: any MemberInteractionMemoryStore) {
        self.store = store
    }

    public func execute(for memberID: MemberID) async throws {
        try Task.checkCancellation()
        try await store.clearMemory(for: memberID)
    }
}
