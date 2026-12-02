import Foundation
import LumiDomain

/// Independent consent for optional member-reported exercise-state memory.
/// Lumi-observed encounters do not require this operator enable setting.
public enum MemberMemoryConsentStatus: Equatable, Sendable {
    case disabled
    case enabled(consentedAt: Date)
}

/// A revisioned read used to prevent a clear/disable operation from being
/// undone by a late session callback.
public struct MemberMemoryEventBatch: Equatable, Sendable {
    public let events: [MemberMemoryEvent]
    public let revision: UInt64

    public init(events: [MemberMemoryEvent], revision: UInt64) {
        self.events = events
        self.revision = revision
    }
}

/// The result of one revision-guarded write. The returned revision lets one
/// active session continue with a second independent write (for example, a
/// completed meeting followed by a same-session exercise disclosure).
public struct MemberMemoryAppendResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case appended
        case duplicate
        case rejected
        case ignored
    }

    public let outcome: Outcome
    public let revision: UInt64

    public init(outcome: Outcome, revision: UInt64) {
        self.outcome = outcome
        self.revision = revision
    }

    public var wasAccepted: Bool {
        outcome == .appended || outcome == .duplicate
    }
}

/// Result of correcting the one persistent exercise disclosure allowed by the
/// pilot. A correction removes the current-day structured fact; it never
/// appends free-form history or rewrites an official workout record.
public struct MemberMemoryCorrectionResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case corrected
        case notFound
        case rejected
    }

    public let outcome: Outcome
    public let revision: UInt64

    public init(outcome: Outcome, revision: UInt64) {
        self.outcome = outcome
        self.revision = revision
    }
}

/// An identity projection owned by the local identity boundary. Contains the
/// local opaque ID, volunteered spoken label, and optional coach-only metadata;
/// it contains no face data or memory events.
public struct MemberMemoryProfile: Equatable, Sendable {
    public let memberID: MemberID
    public let spokenLabel: String
    public let memberNumber: MemberNumber?
    public let realName: String?
    public let birthday: MemberBirthday?
    public let coachNotes: String?

    public init(
        memberID: MemberID,
        spokenLabel: String,
        memberNumber: MemberNumber? = nil,
        realName: String? = nil,
        birthday: MemberBirthday? = nil,
        coachNotes: String? = nil
    ) {
        self.memberID = memberID
        self.spokenLabel = spokenLabel
        self.memberNumber = memberNumber
        self.realName = realName
        self.birthday = birthday
        self.coachNotes = coachNotes
    }
}

/// Read-only identity projection used by the operator memory-management
/// surface. Infrastructure implements this from its actual local profile
/// table; the memory database never joins or guesses identity data.
public protocol MemberMemoryProfileDirectory: Sendable {
    func memberMemoryProfiles() async throws -> [MemberMemoryProfile]
}

/// Typed errors emitted by `LocalMemberIdentityManagementPort`.
public enum LocalMemberIdentityManagementError: Error, Equatable, Sendable {
    case duplicateMemberNumber
}

/// Operator management boundary for updating or removing locally enrolled
/// face-identity profiles. Keeps SQLite, Core ML, and CloudKit details inside
/// Infrastructure while giving Presentation/Application a narrow port.
public protocol LocalMemberIdentityManagementPort: Sendable {
    func updateSpokenLabel(
        for memberID: MemberID,
        address: VoiceMemberAddress
    ) async throws

    func updateMemberProfile(
        for memberID: MemberID,
        address: VoiceMemberAddress,
        details: MemberProfileDetails
    ) async throws

    func deleteEnrolledMember(for memberID: MemberID) async throws
}

public extension LocalMemberIdentityManagementPort {
    func updateMemberProfile(
        for memberID: MemberID,
        address: VoiceMemberAddress,
        details _: MemberProfileDetails
    ) async throws {
        try await updateSpokenLabel(for: memberID, address: address)
    }
}

/// The minimum member directory data needed by the local management surface.
/// The opaque ID and coach-only metadata remain local and are never sent to
/// the voice provider.
public struct MemberMemoryManagementProfile: Equatable, Sendable {
    public let memberID: MemberID
    public let spokenLabel: String
    public let memberNumber: MemberNumber?
    public let realName: String?
    public let birthday: MemberBirthday?
    public let coachNotes: String?
    public let consent: MemberMemoryConsentStatus
    public let weeklyMeetingDayCount: Int

    public init(
        memberID: MemberID,
        spokenLabel: String,
        memberNumber: MemberNumber? = nil,
        realName: String? = nil,
        birthday: MemberBirthday? = nil,
        coachNotes: String? = nil,
        consent: MemberMemoryConsentStatus,
        weeklyMeetingDayCount: Int = 0
    ) {
        self.memberID = memberID
        self.spokenLabel = spokenLabel
        self.memberNumber = memberNumber
        self.realName = realName
        self.birthday = birthday
        self.coachNotes = coachNotes
        self.consent = consent
        self.weeklyMeetingDayCount = max(0, weeklyMeetingDayCount)
    }
}

/// Local persistence boundary for member interaction memory.
public protocol MemberInteractionMemoryStore: Sendable {
    func consentStatus(for memberID: MemberID) async throws -> MemberMemoryConsentStatus

    /// Always loads observed meetings; exercise facts require enabled consent.
    func loadBatch(
        for memberID: MemberID,
        at now: Date
    ) async throws -> MemberMemoryEventBatch

    /// Observed meeting writes are always enabled; exercise writes require consent.
    /// Returns a new revision on both successful and duplicate writes. A
    /// rejected write carries the current revision when it is available.
    func append(
        _ event: MemberMemoryEvent,
        for memberID: MemberID,
        expectedRevision: UInt64
    ) async throws -> MemberMemoryAppendResult

    /// Removes a same-day `completedToday` disclosure under the loaded
    /// revision. Session-only states are held in Application memory and never
    /// reach this persistence operation.
    func correctExerciseDisclosure(
        for memberID: MemberID,
        at now: Date,
        expectedRevision: UInt64
    ) async throws -> MemberMemoryCorrectionResult

    func setConsent(
        for memberID: MemberID,
        status: MemberMemoryConsentStatus
    ) async throws

    /// Clears only interaction-memory records and leaves identity records intact.
    func clearMemory(for memberID: MemberID) async throws

    /// Permanently removes all interaction-memory records and consent rows for
    /// a member whose enrolled identity is being deleted.
    func deleteMemory(for memberID: MemberID) async throws

    /// Startup maintenance prunes expired structured events for every member
    /// and advances affected revisions. Implementations that do not persist
    /// memory may use the default no-op.
    func pruneExpired(at now: Date) async throws
}

public extension MemberInteractionMemoryStore {
    func deleteMemory(for memberID: MemberID) async throws {
        try await clearMemory(for: memberID)
    }

    func correctExerciseDisclosure(
        for _: MemberID,
        at _: Date,
        expectedRevision: UInt64
    ) async throws -> MemberMemoryCorrectionResult {
        MemberMemoryCorrectionResult(
            outcome: .rejected,
            revision: expectedRevision
        )
    }

    func pruneExpired(at _: Date) async throws {}
}
