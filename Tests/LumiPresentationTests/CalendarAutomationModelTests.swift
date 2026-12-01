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
            isAssistantIdleProvider: { true },
            bannerAutoHideDuration: .seconds(60)
        )

        await model.refresh(forceSourceRefresh: false)

        #expect(model.authorizationStatus == .authorized)
        #expect(model.activeModeBadges.map(\.label) == ["體驗日模式"])
        #expect(model.activeBroadcastBanner == "記得多補充水分喔！")
        #expect(model.todayTasks.contains(where: { $0.isWarning && $0.statusLabel.contains("同名衝突") }))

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

        // Apply departure coach reminder card (never exposes notes)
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
    func playBroadcast(text _: String) async -> Bool { false }
    func playCoachNotifyChime() async { chimeCount += 1 }
}
