import Foundation
import LumiApplication
import LumiDomain
import Testing

@Suite("Store calendar task dispatcher")
struct StoreCalendarDispatcherTests {
    private static func taipeiDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 0,
        _ minute: Int = 0,
        _ second: Int = 0
    ) -> Date {
        let calendar = StoreCalendarPolicy.taipeiCalendar()
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let date = calendar.date(from: components) else {
            preconditionFailure("Invalid date")
        }
        return date
    }

    @Test("falls back to 7-day cached events when live EventKit fetch fails")
    func fallsBackToCachedEventsWhenOffline() async throws {
        let now = Self.taipeiDate(2026, 12, 1, 10, 0)
        let cachedEvent = StoreCalendarEventRecord(
            eventIdentifier: "cached-trial",
            externalIdentifier: nil,
            title: "[體驗日] 週末體驗",
            notes: nil,
            startDate: Self.taipeiDate(2026, 12, 1, 9, 0),
            endDate: Self.taipeiDate(2026, 12, 1, 18, 0),
            isAllDay: false
        )

        let source = MockCalendarSource(shouldThrow: true)
        let cache = InMemoryCalendarCacheStore(events: [cachedEvent])
        let log = InMemoryCalendarExecutionLogStore()
        let audio = SpyCalendarBroadcastPlayer()

        let dispatcher = StoreCalendarDispatcher(
            source: source,
            cacheStore: cache,
            executionLogStore: log,
            broadcastPlayer: audio,
            now: { now }
        )

        await dispatcher.refresh()
        let modes = await dispatcher.activeModes(at: now)
        #expect(modes.isTrialDayActive)
        #expect(modes.activeModes == [.trialDay])
        #expect(await audio.warmedTasks.count == 1)
    }

    @Test("enforces silent mode, trial day, measurement week (departure-only), and once-per-day dedup")
    func resolvesStateOverridesAndMeasurementWeekDepartureOnly() async throws {
        let now = Self.taipeiDate(2026, 12, 1, 14, 0)
        let memberID = try MemberID(rawValue: "m-amy")
        let directory = [(id: memberID, spokenLabel: "Amy")]

        let events = [
            StoreCalendarEventRecord(
                eventIdentifier: "trial-1",
                title: "[體驗日]",
                startDate: Self.taipeiDate(2026, 12, 1, 9, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 18, 0),
                isAllDay: false
            ),
            StoreCalendarEventRecord(
                eventIdentifier: "measure-1",
                title: "[量身週]",
                startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 10, 23, 59),
                isAllDay: true
            ),
        ]

        let dispatcher = StoreCalendarDispatcher(
            source: MockCalendarSource(events: events),
            cacheStore: InMemoryCalendarCacheStore(),
            executionLogStore: InMemoryCalendarExecutionLogStore(),
            broadcastPlayer: SpyCalendarBroadcastPlayer(),
            now: { now }
        )
        await dispatcher.refresh()

        // Unknown visitor during [體驗日]: suppress enrollment & show notify coach button
        let unknownVisit = await dispatcher.resolveVisit(
            memberID: nil,
            visitStage: .arrival,
            enrolledDirectory: directory,
            at: now
        )
        #expect(unknownVisit.voiceDirectives.isTrialDay)
        #expect(unknownVisit.showsTrialCoachNotifyButton)
        #expect(!unknownVisit.voiceDirectives.isSilentMode)

        // Known member arrival (<20m) & mid-visit buffer (20-35m): NO measurement week suffix
        let arrivalVisit = await dispatcher.resolveVisit(
            memberID: memberID,
            visitStage: .arrival,
            enrolledDirectory: directory,
            at: now
        )
        #expect(!arrivalVisit.voiceDirectives.appendsMeasurementWeekReminder)

        let bufferVisit = await dispatcher.resolveVisit(
            memberID: memberID,
            visitStage: .midVisitBuffer,
            enrolledDirectory: directory,
            at: now
        )
        #expect(!bufferVisit.voiceDirectives.appendsMeasurementWeekReminder)

        // Known member departure (>=35m): appends measurement week once per day
        let firstDeparture = await dispatcher.resolveVisit(
            memberID: memberID,
            visitStage: .departure,
            enrolledDirectory: directory,
            at: now
        )
        #expect(firstDeparture.voiceDirectives.appendsMeasurementWeekReminder)

        let secondDeparture = await dispatcher.resolveVisit(
            memberID: memberID,
            visitStage: .departure,
            enrolledDirectory: directory,
            at: now.addingTimeInterval(60)
        )
        #expect(!secondDeparture.voiceDirectives.appendsMeasurementWeekReminder)
    }

    @Test("birthday triggers once on arrival with celebration, reminder triggers once on departure, and duplicate nicknames are safely skipped")
    func handlesBirthdayReminderAndDuplicateNicknameSafeguard() async throws {
        let now = Self.taipeiDate(2026, 12, 1, 11, 0)
        let amy = try MemberID(rawValue: "m-amy")
        let mei1 = try MemberID(rawValue: "m-mei-1")
        let mei2 = try MemberID(rawValue: "m-mei-2")
        let directory = [
            (id: amy, spokenLabel: "Amy"),
            (id: mei1, spokenLabel: "小美"),
            (id: mei2, spokenLabel: "小美"),
        ]

        let events = [
            StoreCalendarEventRecord(
                eventIdentifier: "bday-amy",
                title: "[生日祝賀] Amy",
                notes: "Amy 生日大快樂！今天運動完記得去吃大餐！",
                startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 23, 59),
                isAllDay: true
            ),
            StoreCalendarEventRecord(
                eventIdentifier: "rem-amy",
                title: "[提醒會員] Amy",
                notes: "敏感合約事項不可公開",
                startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 23, 59),
                isAllDay: true
            ),
            StoreCalendarEventRecord(
                eventIdentifier: "bday-mei",
                title: "[生日祝賀] 小美",
                notes: "小美生日快樂！",
                startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 23, 59),
                isAllDay: true
            ),
        ]

        let dispatcher = StoreCalendarDispatcher(
            source: MockCalendarSource(events: events),
            cacheStore: InMemoryCalendarCacheStore(),
            executionLogStore: InMemoryCalendarExecutionLogStore(),
            broadcastPlayer: SpyCalendarBroadcastPlayer(),
            now: { now }
        )
        await dispatcher.refresh()

        // First arrival for Amy: birthday greeting + celebration, NO departure reminder yet
        let amyArrival1 = await dispatcher.resolveVisit(
            memberID: amy,
            visitStage: .arrival,
            enrolledDirectory: directory,
            at: now
        )
        #expect(amyArrival1.voiceDirectives.birthdayGreetingMessage == "Amy 生日大快樂！今天運動完記得去吃大餐！")
        #expect(amyArrival1.triggersCelebrationEvent)
        #expect(!amyArrival1.showsMemberCoachReminderCard)

        // Second arrival for Amy same day: deduplicated
        let amyArrival2 = await dispatcher.resolveVisit(
            memberID: amy,
            visitStage: .arrival,
            enrolledDirectory: directory,
            at: now.addingTimeInterval(300)
        )
        #expect(amyArrival2.voiceDirectives.birthdayGreetingMessage == nil)
        #expect(!amyArrival2.triggersCelebrationEvent)

        // Departure (>=35m) for Amy: reminder card + discreet cue once per day
        let amyDeparture1 = await dispatcher.resolveVisit(
            memberID: amy,
            visitStage: .departure,
            enrolledDirectory: directory,
            at: now.addingTimeInterval(2400)
        )
        #expect(amyDeparture1.voiceDirectives.showsCoachReminderCue)
        #expect(amyDeparture1.showsMemberCoachReminderCard)

        let amyDeparture2 = await dispatcher.resolveVisit(
            memberID: amy,
            visitStage: .departure,
            enrolledDirectory: directory,
            at: now.addingTimeInterval(2700)
        )
        #expect(!amyDeparture2.voiceDirectives.showsCoachReminderCue)
        #expect(!amyDeparture2.showsMemberCoachReminderCard)

        // Duplicate nickname 小美: strictly skipped!
        let meiVisit = await dispatcher.resolveVisit(
            memberID: mei1,
            visitStage: .arrival,
            enrolledDirectory: directory,
            at: now
        )
        #expect(meiVisit.voiceDirectives.birthdayGreetingMessage == nil)
        #expect(!meiVisit.triggersCelebrationEvent)

        // Task previews flag duplicate nickname conflict for settings UI
        let previews = await dispatcher.todayTaskPreviews(
            enrolledDirectory: directory,
            at: now
        )
        let meiPreview = previews.first(where: { $0.task.eventIdentifier == "bday-mei" })
        #expect(meiPreview?.nicknameConflictCount == 2)
    }

    @Test("broadcast defers while busy, fires once when idle, and is suppressed in silent mode")
    func dispatchesBroadcastOnlyWhenIdleAndRespectsSilentMode() async throws {
        let broadcastTime = Self.taipeiDate(2026, 12, 1, 15, 0)
        let broadcastEvent = StoreCalendarEventRecord(
            eventIdentifier: "bc-1500",
            externalIdentifier: "ext-1500",
            title: "[廣播] 補水提醒",
            notes: "運動記得多喝水喔！",
            startDate: broadcastTime,
            endDate: broadcastTime.addingTimeInterval(300),
            isAllDay: false
        )

        let audio = SpyCalendarBroadcastPlayer()
        let dispatcher = StoreCalendarDispatcher(
            source: MockCalendarSource(events: [broadcastEvent]),
            cacheStore: InMemoryCalendarCacheStore(),
            executionLogStore: InMemoryCalendarExecutionLogStore(),
            broadcastPlayer: audio,
            now: { broadcastTime.addingTimeInterval(30) }
        )
        await dispatcher.refresh()

        // Busy with visitor: defer without marking executed
        let whileBusy = await dispatcher.dispatchDueBroadcastIfIdle(
            isAssistantIdle: false,
            at: broadcastTime.addingTimeInterval(30)
        )
        #expect(whileBusy == nil)

        // Now idle within 3-minute window: plays once
        let firstIdle = await dispatcher.dispatchDueBroadcastIfIdle(
            isAssistantIdle: true,
            at: broadcastTime.addingTimeInterval(60)
        )
        #expect(firstIdle?.text == "運動記得多喝水喔！")
        #expect(await audio.playedBroadcasts == ["運動記得多喝水喔！"])

        // Next tick: already executed today
        let secondIdle = await dispatcher.dispatchDueBroadcastIfIdle(
            isAssistantIdle: true,
            at: broadcastTime.addingTimeInterval(120)
        )
        #expect(secondIdle == nil)
    }

    @Test("silent mode overrides audio for both visits and scheduled broadcasts")
    func silentModeSuppressesAllAudio() async throws {
        let now = Self.taipeiDate(2026, 12, 1, 15, 0)
        let events = [
            StoreCalendarEventRecord(
                eventIdentifier: "silent-1",
                title: "[暫停語音]",
                startDate: Self.taipeiDate(2026, 12, 1, 14, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 16, 0),
                isAllDay: false
            ),
            StoreCalendarEventRecord(
                eventIdentifier: "bc-silent",
                title: "[廣播] 測試",
                notes: "這句不該在靜音時播出來",
                startDate: now,
                endDate: now.addingTimeInterval(300),
                isAllDay: false
            ),
        ]

        let audio = SpyCalendarBroadcastPlayer()
        let dispatcher = StoreCalendarDispatcher(
            source: MockCalendarSource(events: events),
            cacheStore: InMemoryCalendarCacheStore(),
            executionLogStore: InMemoryCalendarExecutionLogStore(),
            broadcastPlayer: audio,
            now: { now }
        )
        await dispatcher.refresh()

        let visit = await dispatcher.resolveVisit(
            memberID: nil,
            visitStage: .arrival,
            enrolledDirectory: [],
            at: now
        )
        #expect(visit.voiceDirectives.isSilentMode)

        let broadcast = await dispatcher.dispatchDueBroadcastIfIdle(
            isAssistantIdle: true,
            at: now
        )
        #expect(broadcast == nil)
        #expect(await audio.playedBroadcasts.isEmpty)
    }
}

private actor MockCalendarSource: StoreCalendarSourcePort {
    var status: StoreCalendarAuthorizationStatus = .authorized
    var calendars: [StoreCalendarDescriptor] = [
        StoreCalendarDescriptor(id: "cal-1", title: "Curves_Lumi任務", sourceTitle: "Google"),
    ]
    var events: [StoreCalendarEventRecord]
    var shouldThrow: Bool

    init(events: [StoreCalendarEventRecord] = [], shouldThrow: Bool = false) {
        self.events = events
        self.shouldThrow = shouldThrow
    }

    func authorizationStatus() async -> StoreCalendarAuthorizationStatus { status }
    func requestFullAccess() async -> StoreCalendarAuthorizationStatus {
        status = .authorized
        return status
    }
    func availableCalendars() async -> [StoreCalendarDescriptor] { calendars }
    func fetchEvents(
        calendarTitle _: String,
        from _: Date,
        to _: Date
    ) async throws -> [StoreCalendarEventRecord] {
        if shouldThrow {
            throw CancellationError()
        }
        return events
    }
    func refreshSourcesIfNecessary() async {}
    func storeChangeNotifications() async -> AsyncStream<Void> {
        AsyncStream { $0.finish() }
    }
}

private actor InMemoryCalendarCacheStore: StoreCalendarCacheStore {
    private var events: [StoreCalendarEventRecord]
    private var selectedTitle: String

    init(
        events: [StoreCalendarEventRecord] = [],
        selectedTitle: String = StoreCalendarPolicy.defaultCalendarTitle
    ) {
        self.events = events
        self.selectedTitle = selectedTitle
    }

    func loadCachedEvents() async -> [StoreCalendarEventRecord] { events }
    func saveCachedEvents(_ events: [StoreCalendarEventRecord]) async { self.events = events }
    func loadSelectedCalendarTitle() async -> String { selectedTitle }
    func saveSelectedCalendarTitle(_ title: String) async { selectedTitle = title }
}

private actor InMemoryCalendarExecutionLogStore: StoreCalendarExecutionLogStore {
    private var keys: Set<String> = []
    func hasExecuted(key: String) async -> Bool { keys.contains(key) }
    func markExecuted(key: String, at _: Date) async { keys.insert(key) }
    func pruneOldEntries(keepingDays _: Int, relativeTo _: Date) async {}
}

private actor SpyCalendarBroadcastPlayer: StoreCalendarBroadcastPlayer {
    private(set) var warmedTasks: [StoreCalendarTask] = []
    private(set) var playedBroadcasts: [String] = []
    private(set) var chimeCount = 0

    func warmCalendarAudio(tasks: [StoreCalendarTask]) async {
        warmedTasks = tasks
    }

    func playBroadcast(text: String) async -> Bool {
        playedBroadcasts.append(text)
        return true
    }

    func playCoachNotifyChime() async {
        chimeCount += 1
    }
}
