import Foundation
import LumiApplication
import LumiDomain
import Testing

@Suite("Member interaction memory use cases")
struct MemberInteractionMemoryUseCaseTests {
    @Test("automatic encounters do not enable optional exercise disclosures")
    func automaticEncounterSessionDoesNotEnableExercise() async throws {
        let now = date("2026-10-08T11:00:00+08:00")
        let store = MemoryStoreFake(consent: .disabled, events: [])
        let session = MemberInteractionMemorySession(
            memberID: try MemberID(rawValue: "mandatory-encounters"),
            sessionID: "first", initialRevision: 7,
            exerciseMemoryEnabled: false, store: store
        )
        #expect(try await session.recordMeeting(at: now).wasAccepted)
        #expect(try await session.recordExerciseDisclosure(.preparing, at: now).outcome == .rejected)
        #expect(await session.currentExerciseState(at: now) == nil)
        #expect(await store.events.count == 1)
    }
    @Test("loads a policy snapshot only when independent memory consent is enabled")
    func loadsConsentedSnapshot() async throws {
        let memberID = try MemberID(rawValue: "member-memory")
        let store = MemoryStoreFake(
            consent: .enabled(consentedAt: date("2026-09-01T09:00:00+08:00")),
            events: [
                MemberMemoryEvent(
                    eventID: "meeting-1",
                    interactionID: "session-1",
                    kind: .meeting,
                    source: .lumiObserved,
                    recordedAt: date("2026-09-18T09:00:00+08:00"),
                    exerciseDisclosure: nil
                )
            ]
        )

        let result = try await LoadMemberMemoryUseCase(store: store).execute(
            for: memberID,
            at: date("2026-09-18T12:00:00+08:00")
        )

        guard case let .available(context) = result else {
            Issue.record("Expected an available memory context")
            return
        }
        #expect(context.snapshot.hasSeenToday)
        #expect(context.snapshot.weeklyMeetingDayCount == 1)
        #expect(context.snapshot.isDepartureEncouragementEligible)
        #expect(context.revision == 7)
    }

    @Test("separate completed greetings on the same day still contribute one weekly count")
    func deduplicatesSameDayGreetingsInLoadedCount() async throws {
        let memberID = try MemberID(rawValue: "member-memory")
        let store = MemoryStoreFake(
            consent: .enabled(consentedAt: date("2026-09-01T09:00:00+08:00")),
            events: []
        )
        let recorder = RecordMemberMeetingUseCase(store: store)
        let first = try await recorder.execute(
            for: memberID, sessionID: "morning",
            at: date("2026-10-01T09:00:00+08:00"), expectedRevision: 7
        )
        _ = try await recorder.execute(
            for: memberID, sessionID: "afternoon",
            at: date("2026-10-01T14:00:00+08:00"), expectedRevision: first.revision
        )
        let result = try await LoadMemberMemoryUseCase(store: store).execute(
            for: memberID, at: date("2026-10-01T15:00:00+08:00")
        )
        guard case let .available(context) = result else {
            Issue.record("Expected consented counts")
            return
        }
        #expect(context.snapshot.weeklyMeetingDayCount == 1)
    }

    @Test("observed encounters load without optional exercise-memory consent")
    func refusesUnconsentedSnapshot() async throws {
        let memberID = try MemberID(rawValue: "member-memory")
        let store = MemoryStoreFake(consent: .disabled, events: [])

        let result = try await LoadMemberMemoryUseCase(store: store).execute(
            for: memberID,
            at: date("2026-09-18T12:00:00+08:00")
        )

        guard case let .available(context) = result else {
            Issue.record("Expected mandatory encounter context")
            return
        }
        #expect(context.snapshot.arrivalWeeklyMeetingDayCount == 1)
        #expect(await store.loadedBatchCount == 1)
    }

    @Test("records only an explicit completed-today disclosure")
    func recordsPersistentExerciseDisclosure() async throws {
        let memberID = try MemberID(rawValue: "member-memory")
        let store = MemoryStoreFake(
            consent: .enabled(consentedAt: date("2026-09-01T09:00:00+08:00")),
            events: []
        )

        let recorded = try await RecordMemberExerciseDisclosureUseCase(store: store)
            .execute(
                for: memberID,
                disclosure: .completedToday,
                interactionID: "exercise:2026-09-18",
                at: date("2026-09-18T12:00:00+08:00"),
                expectedRevision: 7
            )

        #expect(recorded.outcome == .appended)
        let event = try #require(await store.events.first)
        #expect(event.kind == .exerciseDisclosure)
        #expect(event.source == .memberReported)
        #expect(event.exerciseDisclosure == .completedToday)
    }

    @Test("session-only exercise disclosures never reach the persistent store")
    func skipsSessionOnlyDisclosure() async throws {
        let memberID = try MemberID(rawValue: "member-memory")
        let store = MemoryStoreFake(
            consent: .enabled(consentedAt: date("2026-09-01T09:00:00+08:00")),
            events: []
        )

        let recorded = try await RecordMemberExerciseDisclosureUseCase(store: store)
            .execute(
                for: memberID,
                disclosure: .justCompleted,
                interactionID: "session-1",
                at: date("2026-09-18T12:00:00+08:00"),
                expectedRevision: 7
            )

        #expect(recorded.outcome == .ignored)
        #expect(await store.events.isEmpty)
    }

    @Test("meeting writes use the observed source and can be rejected as stale")
    func recordsMeetingWithRevisionGuard() async throws {
        let memberID = try MemberID(rawValue: "member-memory")
        let store = MemoryStoreFake(
            consent: .enabled(consentedAt: date("2026-09-01T09:00:00+08:00")),
            events: [],
            acceptedRevision: 8
        )

        let recorded = try await RecordMemberMeetingUseCase(store: store).execute(
            for: memberID,
            sessionID: "session-1",
            at: date("2026-09-18T12:00:00+08:00"),
            expectedRevision: 7
        )

        #expect(recorded.outcome == .rejected)
        #expect(await store.events.isEmpty)
    }

    @Test("a successful meeting write returns the revision for a second write")
    func chainsMeetingAndExerciseWrites() async throws {
        let memberID = try MemberID(rawValue: "member-memory")
        let store = MemoryStoreFake(
            consent: .enabled(consentedAt: date("2026-09-01T09:00:00+08:00")),
            events: []
        )
        let meeting = try await RecordMemberMeetingUseCase(store: store).execute(
            for: memberID,
            sessionID: "session-1",
            at: date("2026-09-18T12:00:00+08:00"),
            expectedRevision: 7
        )
        let exercise = try await RecordMemberExerciseDisclosureUseCase(store: store)
            .execute(
                for: memberID,
                disclosure: .completedToday,
                interactionID: "session-1-exercise",
                at: date("2026-09-18T12:01:00+08:00"),
                expectedRevision: meeting.revision
            )

        #expect(meeting.outcome == .appended)
        #expect(meeting.revision == 8)
        #expect(exercise.outcome == .appended)
        #expect(exercise.revision == 9)
        #expect(await store.events.count == 2)
    }

    @Test("management profiles include each member's weekly observed meeting count")
    func managementProfilesIncludeWeeklyMeetingCount() async throws {
        let memberID = try MemberID(rawValue: "member-weekly")
        let monday = date("2026-10-05T09:00:00+08:00")
        let wednesday = date("2026-10-07T09:00:00+08:00")
        let now = date("2026-10-07T12:00:00+08:00")
        let store = MemoryStoreFake(
            consent: .disabled,
            events: [
                MemberMemoryEvent(
                    eventID: "meeting:mon",
                    interactionID: "mon",
                    kind: .meeting,
                    source: .lumiObserved,
                    recordedAt: monday,
                    exerciseDisclosure: nil
                ),
                MemberMemoryEvent(
                    eventID: "meeting:wed",
                    interactionID: "wed",
                    kind: .meeting,
                    source: .lumiObserved,
                    recordedAt: wednesday,
                    exerciseDisclosure: nil
                )
            ]
        )
        let directory = ProfileDirectoryFake(profiles: [
            MemberMemoryProfile(memberID: memberID, spokenLabel: "小美")
        ])

        let profiles = try await LoadMemberMemoryManagementProfilesUseCase(
            store: store,
            directory: directory
        ).execute(at: now)

        #expect(profiles.count == 1)
        #expect(profiles.first?.weeklyMeetingDayCount == 2)
    }

    @Test("renaming an enrolled member validates spoken label before calling port")
    func renameEnrolledMemberValidatesAndUpdates() async throws {
        let memberID = try MemberID(rawValue: "member-rename")
        let port = IdentityManagementPortFake()
        let useCase = RenameEnrolledMemberUseCase(identityManagement: port)

        try await useCase.execute(for: memberID, spokenLabel: "阿美")
        let renamed = await port.renamedCalls
        #expect(renamed.count == 1)
        #expect(renamed.first?.0 == memberID)
        #expect(renamed.first?.1 == "阿美")

        await #expect(throws: MemberMemoryUseCaseError.invalidSpokenLabel) {
            try await useCase.execute(for: memberID, spokenLabel: "   ")
        }
        #expect(await port.renamedCalls.count == 1)
    }

    @Test("deleting an enrolled member removes both face identity and interaction memory")
    func deleteEnrolledMemberRemovesIdentityAndMemory() async throws {
        let memberID = try MemberID(rawValue: "member-delete")
        let store = MemoryStoreFake(consent: .disabled, events: [])
        let port = IdentityManagementPortFake()
        let useCase = DeleteEnrolledMemberUseCase(
            identityManagement: port,
            memoryStore: store
        )

        try await useCase.execute(for: memberID)

        #expect(await port.deletedMemberIDs == [memberID])
        #expect(await store.deletedMemoryMemberIDs == [memberID])
    }
}

private actor ProfileDirectoryFake: MemberMemoryProfileDirectory {
    let profiles: [MemberMemoryProfile]

    init(profiles: [MemberMemoryProfile]) {
        self.profiles = profiles
    }

    func memberMemoryProfiles() async throws -> [MemberMemoryProfile] {
        profiles
    }
}

private actor IdentityManagementPortFake: LocalMemberIdentityManagementPort {
    private(set) var renamedCalls: [(MemberID, String)] = []
    private(set) var deletedMemberIDs: [MemberID] = []

    func updateSpokenLabel(
        for memberID: MemberID,
        address: VoiceMemberAddress
    ) async throws {
        renamedCalls.append((memberID, address.spokenLabel))
    }

    func deleteEnrolledMember(for memberID: MemberID) async throws {
        deletedMemberIDs.append(memberID)
    }
}

private actor MemoryStoreFake: MemberInteractionMemoryStore {
    let consent: MemberMemoryConsentStatus
    private(set) var events: [MemberMemoryEvent]
    private(set) var revision: UInt64
    let acceptedRevisionOverride: UInt64?
    private(set) var loadedBatchCount = 0
    private(set) var deletedMemoryMemberIDs: [MemberID] = []

    init(
        consent: MemberMemoryConsentStatus,
        events: [MemberMemoryEvent],
        revision: UInt64 = 7,
        acceptedRevision: UInt64? = nil
    ) {
        self.consent = consent
        self.events = events
        self.revision = revision
        self.acceptedRevisionOverride = acceptedRevision
    }

    func consentStatus(for _: MemberID) async throws -> MemberMemoryConsentStatus {
        consent
    }

    func loadBatch(for _: MemberID, at _: Date) async throws -> MemberMemoryEventBatch {
        loadedBatchCount += 1
        return MemberMemoryEventBatch(events: events, revision: revision)
    }

    func append(
        _ event: MemberMemoryEvent,
        for _: MemberID,
        expectedRevision: UInt64
    ) async throws -> MemberMemoryAppendResult {
        guard expectedRevision == (acceptedRevisionOverride ?? revision) else {
            return MemberMemoryAppendResult(
                outcome: .rejected,
                revision: revision
            )
        }
        events.append(event)
        revision &+= 1
        return MemberMemoryAppendResult(outcome: .appended, revision: revision)
    }

    func setConsent(
        for _: MemberID,
        status _: MemberMemoryConsentStatus
    ) async throws {}

    func clearMemory(for _: MemberID) async throws {}

    func deleteMemory(for memberID: MemberID) async throws {
        deletedMemoryMemberIDs.append(memberID)
    }

    func managementProfiles() async throws -> [MemberMemoryManagementProfile] { [] }
}

private func date(_ value: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withColonSeparatorInTime]
    return formatter.date(from: value)!
}
