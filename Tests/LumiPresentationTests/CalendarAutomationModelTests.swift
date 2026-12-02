import Foundation
import LumiApplication
import LumiDomain
import LumiPresentation
import Testing

@Suite("Calendar automation presentation model")
struct CalendarAutomationModelTests {
    private static func taipeiDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int = 0
    ) -> Date {
        let calendar = StoreCalendarPolicy.taipeiCalendar()
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        guard let date = calendar.date(from: components) else {
            preconditionFailure("Invalid date")
        }
        return date
    }

    @Test("maps active modes, duplicate nickname warnings, broadcast banner, and coach notify tap")
    @MainActor
    func mapsModesWarningsBroadcastAndCoachTap() async throws {
        let now = Self.taipeiDate(2026, 12, 1, 14, 0)
        let m1 = try MemberID(rawValue: "m1")
        let m2 = try MemberID(rawValue: "m2")
        let directory = [(id: m1, spokenLabel: "小美"), (id: m2, spokenLabel: "小美")]

        let events = [
            StoreCalendarEventRecord(
                eventIdentifier: "trial-1",
                title: "[體驗日]",
                startDate: Self.taipeiDate(2026, 12, 1, 9, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 18, 0),
                isAllDay: false
            ),
            StoreCalendarEventRecord(
                eventIdentifier: "bday-dup",
                title: "[生日祝賀] 小美",
                notes: "生日快樂！",
                startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 23, 59),
                isAllDay: true
            ),
            StoreCalendarEventRecord(
                eventIdentifier: "bc-now",
                title: "[廣播] 補水",
                notes: "記得多補充水分喔！",
                startDate: now,
                endDate: now.addingTimeInterval(300),
                isAllDay: false
            ),
        ]

        let audio = PresentationSpyBroadcastPlayer()
        let dispatcher = StoreCalendarDispatcher(
            source: PresentationMockCalendarSource(events: events),
            cacheStore: PresentationInMemoryCalendarCacheStore(),
            executionLogStore: PresentationInMemoryExecutionLog(),
            broadcastPlayer: audio,
            now: { now }
        )

        let model = CalendarAutomationModel(
            dispatcher: dispatcher,
            memberDirectoryProvider: { directory },
            bannerAutoHideDuration: .seconds(60)
        )

        await model.refresh(forceSourceRefresh: false)

        #expect(model.authorizationStatus == .authorized)
        #expect(!model.isSilentModeActive)
        #expect(model.activeModeBadges.map(\.label) == ["體驗日模式"])
        #expect(model.activeBroadcastBanner == nil)
        #expect(model.todayTasks.contains(where: { $0.isWarning && $0.statusLabel.contains("同名衝突") }))
        #expect(model.todayTasks.contains(where: { $0.tagLabel == "門市廣播" && $0.isActive }))

        // Apply visit resolution carrying both personal reminder and store broadcast
        model.applyVisitResolution(
            StoreCalendarVisitResolution(
                voiceDirectives: VoiceCalendarDirectives(
                    memberReminderMessage: "是否要參加女神比賽？",
                    storeBroadcastMessage: "記得多補充水分喔！"
                ),
                triggersCelebrationEvent: false,
                showsTrialCoachNotifyButton: false,
                showsMemberCoachReminderCard: true,
                birthdaySubtitle: nil,
                memberReminderSubtitle: "是否要參加女神比賽？",
                storeBroadcastSubtitle: "記得多補充水分喔！"
            )
        )
        #expect(model.coachReminderBanner == "是否要參加女神比賽？")
        #expect(model.activeBroadcastBanner == "記得多補充水分喔！")
        model.clearVisitBanners()
        #expect(model.coachReminderBanner == nil)
        #expect(model.activeBroadcastBanner == nil)

        // Apply visit resolution for trial visitor & tap coach notify
        model.applyVisitResolution(
            StoreCalendarVisitResolution(
                voiceDirectives: VoiceCalendarDirectives(isTrialDay: true),
                triggersCelebrationEvent: false,
                showsTrialCoachNotifyButton: true,
                showsMemberCoachReminderCard: false,
                birthdaySubtitle: nil
            )
        )
        #expect(model.showsTrialCoachNotifyButton)

        await model.notifyCoachButtonTapped()
        #expect(model.trialDayCoachAlertBanner == CalendarAutomationModel.trialCoachNotifiedCopy)
        #expect(await audio.chimeCount == 1)

        // Apply arrival member reminder card with spoken custom message
        model.applyVisitResolution(
            StoreCalendarVisitResolution(
                voiceDirectives: VoiceCalendarDirectives(memberReminderMessage: "是否要參加女神比賽？"),
                triggersCelebrationEvent: false,
                showsTrialCoachNotifyButton: false,
                showsMemberCoachReminderCard: true,
                birthdaySubtitle: nil,
                memberReminderSubtitle: "是否要參加女神比賽？"
            )
        )
        #expect(model.coachReminderBanner == "是否要參加女神比賽？")

        // Blank-note reminder falls back to generic coach reminder copy
        model.applyVisitResolution(
            StoreCalendarVisitResolution(
                voiceDirectives: VoiceCalendarDirectives(showsCoachReminderCue: true),
                triggersCelebrationEvent: false,
                showsTrialCoachNotifyButton: false,
                showsMemberCoachReminderCard: true,
                birthdaySubtitle: nil
            )
        )
        #expect(model.coachReminderBanner == CalendarAutomationModel.coachReminderCardCopy)
        model.clearVisitBanners()
        #expect(model.coachReminderBanner == nil)
        #expect(!model.showsTrialCoachNotifyButton)
    }

    @Test("resolves duplicate nicknames cleanly in task previews when member entries include unique member numbers")
    @MainActor
    func resolvesTaskPreviewsWithMemberNumberDisambiguation() async throws {
        let now = Self.taipeiDate(2026, 12, 1, 14, 0)
        let m1 = try MemberID(rawValue: "m1")
        let m2 = try MemberID(rawValue: "m2")
        let entries = [
            StoreCalendarMemberEntry(id: m1, spokenLabel: "小美", memberNumber: try MemberNumber(rawValue: "A-1001")),
            StoreCalendarMemberEntry(id: m2, spokenLabel: "小美", memberNumber: try MemberNumber(rawValue: "A-1002")),
        ]
        let events = [
            StoreCalendarEventRecord(
                eventIdentifier: "bday-by-number",
                title: "[生日祝賀] 小美 #A-1002",
                notes: "生日快樂！",
                startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 23, 59),
                isAllDay: true
            ),
        ]

        let dispatcher = StoreCalendarDispatcher(
            source: PresentationMockCalendarSource(events: events),
            cacheStore: PresentationInMemoryCalendarCacheStore(),
            executionLogStore: PresentationInMemoryExecutionLog(),
            broadcastPlayer: PresentationSpyBroadcastPlayer(),
            now: { now }
        )

        let directoryBox = MutableMemberDirectoryBox(initial: [
            StoreCalendarMemberEntry(id: m1, spokenLabel: "小美", memberNumber: nil),
            StoreCalendarMemberEntry(id: m2, spokenLabel: "小美", memberNumber: nil),
        ])
        let model = CalendarAutomationModel(
            dispatcher: dispatcher,
            memberEntryDirectoryProvider: { await directoryBox.current() },
            bannerAutoHideDuration: .seconds(60)
        )

        await model.refresh(forceSourceRefresh: false)
        let unresolved = try #require(model.todayTasks.first)
        #expect(unresolved.isWarning)

        // Updating member numbers and calling reloadTaskPreviews resolves the
        // warning immediately without requiring a new EventKit refresh.
        await directoryBox.update(entries)
        await model.reloadTaskPreviews()
        let task = try #require(model.todayTasks.first)
        #expect(!task.isWarning)
        #expect(task.isActive)
        #expect(task.statusLabel == "進行中")
    }
}

private actor MutableMemberDirectoryBox {
    private var entries: [StoreCalendarMemberEntry]
    init(initial: [StoreCalendarMemberEntry]) { self.entries = initial }
    func current() -> [StoreCalendarMemberEntry] { entries }
    func update(_ updated: [StoreCalendarMemberEntry]) { entries = updated }
}

private actor PresentationMockCalendarSource: StoreCalendarSourcePort {
    let events: [StoreCalendarEventRecord]
    init(events: [StoreCalendarEventRecord]) { self.events = events }
    func authorizationStatus() async -> StoreCalendarAuthorizationStatus { .authorized }
    func requestFullAccess() async -> StoreCalendarAuthorizationStatus { .authorized }
    func availableCalendars() async -> [StoreCalendarDescriptor] {
        [StoreCalendarDescriptor(id: "1", title: "Curves_Lumi任務", sourceTitle: "Google")]
    }
    func fetchEvents(calendarTitle _: String, from _: Date, to _: Date) async throws -> [StoreCalendarEventRecord] {
        events
    }
    func refreshSourcesIfNecessary() async {}
    func storeChangeNotifications() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}

private actor PresentationInMemoryCalendarCacheStore: StoreCalendarCacheStore {
    private var events: [StoreCalendarEventRecord] = []
    private var title = StoreCalendarPolicy.defaultCalendarTitle
    func loadCachedEvents() async -> [StoreCalendarEventRecord] { events }
    func saveCachedEvents(_ events: [StoreCalendarEventRecord]) async { self.events = events }
    func loadSelectedCalendarTitle() async -> String { title }
    func saveSelectedCalendarTitle(_ title: String) async { self.title = title }
}

private actor PresentationInMemoryExecutionLog: StoreCalendarExecutionLogStore {
    private var keys: Set<String> = []
    func hasExecuted(key: String) async -> Bool { keys.contains(key) }
    func markExecuted(key: String, at _: Date) async { keys.insert(key) }
    func pruneOldEntries(keepingDays _: Int, relativeTo _: Date) async {}
}

private actor PresentationSpyBroadcastPlayer: StoreCalendarBroadcastPlayer {
    private(set) var chimeCount = 0
    func warmCalendarAudio(tasks _: [StoreCalendarTask]) async {}
    func playCoachNotifyChime() async { chimeCount += 1 }
}
