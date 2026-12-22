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

    @Test("birthday and spoken member reminder trigger once on arrival, and duplicate nicknames are safely skipped")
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
                notes: "記得報名女神比賽喔！",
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

        // First arrival for Amy: birthday greeting + celebration AND spoken member reminder
        let amyArrival1 = await dispatcher.resolveVisit(
            memberID: amy,
            visitStage: .arrival,
            enrolledDirectory: directory,
            at: now
        )
        #expect(amyArrival1.voiceDirectives.birthdayGreetingMessage == "Amy 生日大快樂！今天運動完記得去吃大餐！")
        #expect(amyArrival1.triggersCelebrationEvent)
        #expect(amyArrival1.voiceDirectives.memberReminderMessage == "記得報名女神比賽喔！")
        #expect(!amyArrival1.voiceDirectives.showsCoachReminderCue)
        #expect(amyArrival1.showsMemberCoachReminderCard)
        #expect(amyArrival1.memberReminderSubtitle == "記得報名女神比賽喔！")

        // Second arrival for Amy same day: both deduplicated
        let amyArrival2 = await dispatcher.resolveVisit(
            memberID: amy,
            visitStage: .arrival,
            enrolledDirectory: directory,
            at: now.addingTimeInterval(300)
        )
        #expect(amyArrival2.voiceDirectives.birthdayGreetingMessage == nil)
        #expect(!amyArrival2.triggersCelebrationEvent)
        #expect(amyArrival2.voiceDirectives.memberReminderMessage == nil)
        #expect(!amyArrival2.showsMemberCoachReminderCard)

        // Departure (>=35m) for Amy: reminder already delivered on arrival so does not repeat
        let amyDeparture = await dispatcher.resolveVisit(
            memberID: amy,
            visitStage: .departure,
            enrolledDirectory: directory,
            at: now.addingTimeInterval(2400)
        )
        #expect(!amyDeparture.voiceDirectives.showsCoachReminderCue)
        #expect(amyDeparture.voiceDirectives.memberReminderMessage == nil)
        #expect(!amyDeparture.showsMemberCoachReminderCard)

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

    @Test("disambiguates duplicate-nickname members when calendar events target member numbers")
    func resolvesBirthdayAndReminderByMemberNumber() async throws {
        let now = Self.taipeiDate(2026, 12, 1, 11, 0)
        let mei1 = try MemberID(rawValue: "m-mei-1")
        let mei2 = try MemberID(rawValue: "m-mei-2")
        let directory: [StoreCalendarMemberEntry] = [
            StoreCalendarMemberEntry(
                id: mei1,
                spokenLabel: "小美",
                memberNumber: try MemberNumber(rawValue: "A-1001")
            ),
            StoreCalendarMemberEntry(
                id: mei2,
                spokenLabel: "小美",
                memberNumber: try MemberNumber(rawValue: "A-1002")
            ),
        ]

        let events = [
            StoreCalendarEventRecord(
                eventIdentifier: "bday-mei2",
                title: "[生日祝賀] 小美 #A-1002",
                notes: "小美生日大快樂！",
                startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 23, 59),
                isAllDay: true
            ),
            StoreCalendarEventRecord(
                eventIdentifier: "rem-mei1",
                title: "[提醒會員] A-1001",
                notes: nil,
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

        let mei1Arrival = await dispatcher.resolveVisit(
            memberID: mei1,
            visitStage: .arrival,
            memberDirectory: directory,
            at: now
        )
        #expect(mei1Arrival.voiceDirectives.birthdayGreetingMessage == nil)
        #expect(mei1Arrival.showsMemberCoachReminderCard)
        #expect(mei1Arrival.voiceDirectives.showsCoachReminderCue)
        #expect(mei1Arrival.memberReminderSubtitle == nil)

        let mei2Arrival = await dispatcher.resolveVisit(
            memberID: mei2,
            visitStage: .arrival,
            memberDirectory: directory,
            at: now
        )
        #expect(mei2Arrival.voiceDirectives.birthdayGreetingMessage == "小美生日大快樂！")
        #expect(mei2Arrival.triggersCelebrationEvent)
        #expect(!mei2Arrival.showsMemberCoachReminderCard)

        let previews = await dispatcher.todayTaskPreviews(
            memberDirectory: directory,
            at: now
        )
        #expect(previews.allSatisfy { $0.nicknameConflictCount == nil })
        #expect(previews.first(where: { $0.task.eventIdentifier == "bday-mei2" })?.status == .executed)
        #expect(previews.first(where: { $0.task.eventIdentifier == "rem-mei1" })?.status == .executed)
    }

    @Test("broadcast speaks once per member on arrival (never to an empty room) and coexists with member reminder")
    func dispatchesBroadcastPerMemberOnArrivalAlongsideMemberReminder() async throws {
        let now = Self.taipeiDate(2026, 12, 1, 15, 0)
        let sherry = try MemberID(rawValue: "m-sherry")
        let amy = try MemberID(rawValue: "m-amy")
        let directory = [
            StoreCalendarMemberEntry(id: sherry, spokenLabel: "Sherry"),
            StoreCalendarMemberEntry(id: amy, spokenLabel: "Amy"),
        ]
        let events = [
            StoreCalendarEventRecord(
                eventIdentifier: "bc-allday",
                externalIdentifier: "ext-bc-allday",
                title: "[廣播] 補水提醒",
                notes: "運動記得多喝水喔！",
                startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 7, 23, 59),
                isAllDay: true
            ),
            StoreCalendarEventRecord(
                eventIdentifier: "rem-sherry",
                title: "[提醒會員] Sherry",
                notes: "是否要參加女神比賽？",
                startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 1, 23, 59),
                isAllDay: true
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

        // Sherry arrives: hears BOTH her personal reminder AND the store broadcast
        let sherryArrival1 = await dispatcher.resolveVisit(
            memberID: sherry,
            visitStage: .arrival,
            memberDirectory: directory,
            at: now
        )
        #expect(sherryArrival1.voiceDirectives.memberReminderMessage == "是否要參加女神比賽？")
        #expect(sherryArrival1.voiceDirectives.storeBroadcastMessage == "運動記得多喝水喔！")
        #expect(sherryArrival1.storeBroadcastSubtitle == "運動記得多喝水喔！")

        // Sherry arrives again same day: neither repeats
        let sherryArrival2 = await dispatcher.resolveVisit(
            memberID: sherry,
            visitStage: .arrival,
            memberDirectory: directory,
            at: now.addingTimeInterval(300)
        )
        #expect(sherryArrival2.voiceDirectives.memberReminderMessage == nil)
        #expect(sherryArrival2.voiceDirectives.storeBroadcastMessage == nil)

        // Amy arrives later same day: independently hears the store broadcast once
        let amyArrival = await dispatcher.resolveVisit(
            memberID: amy,
            visitStage: .arrival,
            memberDirectory: directory,
            at: now.addingTimeInterval(600)
        )
        #expect(amyArrival.voiceDirectives.memberReminderMessage == nil)
        #expect(amyArrival.voiceDirectives.storeBroadcastMessage == "運動記得多喝水喔！")
        #expect(amyArrival.storeBroadcastSubtitle == "運動記得多喝水喔！")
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
        await dispatcher.playCoachNotifyChime()
        #expect(await audio.chimeCount == 0)
    }

    @Test("deferred execution mode retries reminder and broadcast after interrupted playback until explicitly committed")
    func deferredExecutionCommitsOnlyAfterPlaybackCompletes() async throws {
        let now = Self.taipeiDate(2026, 12, 2, 12, 3)
        let sherry = try MemberID(rawValue: "m-sherry")
        let directory = [
            StoreCalendarMemberEntry(id: sherry, spokenLabel: "Sherry", memberNumber: nil),
        ]

        let events = [
            StoreCalendarEventRecord(
                eventIdentifier: "rem-sherry",
                title: "[提醒會員] Sherry",
                notes: "記得報名女神比賽喔！",
                startDate: Self.taipeiDate(2026, 12, 2, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 2, 23, 59),
                isAllDay: true
            ),
            StoreCalendarEventRecord(
                eventIdentifier: "bc-all-day",
                title: "[廣播] 運動補水",
                notes: "今天氣溫較低，運動前記得多暖身喔！",
                startDate: Self.taipeiDate(2026, 12, 2, 0, 0),
                endDate: Self.taipeiDate(2026, 12, 2, 23, 59),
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

        // First attempt: playback is interrupted before completion, so keys are NOT committed.
        let interruptedAttempt = await dispatcher.resolveVisit(
            memberID: sherry,
            visitStage: .arrival,
            memberDirectory: directory,
            commitsExecutionImmediately: false,
            at: now
        )
        #expect(interruptedAttempt.voiceDirectives.memberReminderMessage == "記得報名女神比賽喔！")
        #expect(interruptedAttempt.voiceDirectives.storeBroadcastMessage == "今天氣溫較低，運動前記得多暖身喔！")
        #expect(interruptedAttempt.pendingExecutionKeys.count == 2)

        // Second attempt 8 seconds later: both messages MUST still resolve!
        let retryAttempt = await dispatcher.resolveVisit(
            memberID: sherry,
            visitStage: .arrival,
            memberDirectory: directory,
            commitsExecutionImmediately: false,
            at: now.addingTimeInterval(8)
        )
        #expect(retryAttempt.voiceDirectives.memberReminderMessage == "記得報名女神比賽喔！")
        #expect(retryAttempt.voiceDirectives.storeBroadcastMessage == "今天氣溫較低，運動前記得多暖身喔！")
        #expect(retryAttempt.pendingExecutionKeys == interruptedAttempt.pendingExecutionKeys)

        // Playback completes cleanly -> commit execution keys.
        await dispatcher.commitVisitExecution(
            keys: retryAttempt.pendingExecutionKeys,
            at: now.addingTimeInterval(20)
        )

        // Third attempt same day: now deduplicated!
        let afterCommit = await dispatcher.resolveVisit(
            memberID: sherry,
            visitStage: .arrival,
            memberDirectory: directory,
            commitsExecutionImmediately: false,
            at: now.addingTimeInterval(60)
        )
        #expect(afterCommit.voiceDirectives.memberReminderMessage == nil)
        #expect(afterCommit.voiceDirectives.storeBroadcastMessage == nil)
        #expect(afterCommit.pendingExecutionKeys.isEmpty)
    }
    private enum RepeatVisitScenario: CaseIterable, Sendable {
        case silentMode, missingClips, voicePlayed
    }

    @Test("birthday, reminder, and broadcast visuals are not repeated on re-recognition")
    func visualsAreDeduplicatedIndependentlyOfAudio() async throws {
        for scenario in RepeatVisitScenario.allCases {
            let amy = try MemberID(rawValue: "member-amy")
            let now = Self.taipeiDate(2026, 12, 2, 10, 0)
            var events = ["[生日祝賀] Amy", "[提醒會員] Amy", "[廣播] 補水"].enumerated().map { index, title in
                StoreCalendarEventRecord(
                    eventIdentifier: "visual-\(index)",
                    title: title,
                    notes: "訊息\(index)",
                    startDate: Self.taipeiDate(2026, 12, 2, 0, 0),
                    endDate: Self.taipeiDate(2026, 12, 3, 23, 59),
                    isAllDay: true
                )
            }
            if scenario == .silentMode {
                events.append(StoreCalendarEventRecord(
                    eventIdentifier: "silent",
                    title: "[暫停語音]",
                    notes: nil,
                    startDate: Self.taipeiDate(2026, 12, 2, 0, 0),
                    endDate: Self.taipeiDate(2026, 12, 3, 23, 59),
                    isAllDay: true
                ))
            }
            let dispatcher = StoreCalendarDispatcher(
                source: MockCalendarSource(events: events),
                cacheStore: InMemoryCalendarCacheStore(),
                executionLogStore: InMemoryCalendarExecutionLogStore(),
                broadcastPlayer: SpyCalendarBroadcastPlayer(),
                now: { now }
            )
            await dispatcher.refresh()
            func visit(at date: Date) async -> StoreCalendarVisitResolution {
                await dispatcher.resolveVisit(
                    memberID: amy,
                    visitStage: .arrival,
                    enrolledDirectory: [(id: amy, spokenLabel: "Amy")],
                    commitsExecutionImmediately: false,
                    at: date
                )
            }

            let first = await visit(at: now)
            #expect(first.triggersCelebrationEvent)
            #expect(first.birthdaySubtitle == "訊息0")
            #expect(first.pendingExecutionKeys.count == 3)
            #expect(first.pendingVisualExecutionKeys == first.pendingExecutionKeys.map { $0 + ":visual" })

            // An interrupted greeting commits nothing, so the visuals return.
            #expect(await visit(at: now.addingTimeInterval(5)) == first)

            await dispatcher.commitVisitExecution(
                keys: first.pendingVisualExecutionKeys
                    + (scenario == .voicePlayed ? first.pendingExecutionKeys : []),
                at: now
            )
            let second = await visit(at: now.addingTimeInterval(60))
            #expect(!second.triggersCelebrationEvent)
            #expect(second.pendingVisualExecutionKeys.isEmpty)
            switch scenario {
            case .silentMode:
                #expect(second.birthdaySubtitle == nil)
                #expect(second.memberReminderSubtitle == nil)
                #expect(second.storeBroadcastSubtitle == nil)
                #expect(!second.showsMemberCoachReminderCard)
                // Birthday voice stays pending; shown reminder and broadcast are skipped.
                #expect(second.pendingExecutionKeys == Array(first.pendingExecutionKeys.prefix(1)))
            case .missingClips:
                #expect(second.birthdaySubtitle == "訊息0")
                #expect(second.memberReminderSubtitle == "訊息1")
                #expect(second.storeBroadcastSubtitle == "訊息2")
                #expect(second.showsMemberCoachReminderCard)
                #expect(second.voiceDirectives == first.voiceDirectives)
                #expect(second.pendingExecutionKeys == first.pendingExecutionKeys)
            case .voicePlayed:
                #expect(!second.voiceDirectives.hasAnyOverride)
                #expect(second.birthdaySubtitle == nil)
                #expect(second.pendingExecutionKeys.isEmpty)
            }

            let nextDay = await visit(at: Self.taipeiDate(2026, 12, 3, 10, 0))
            #expect(nextDay.triggersCelebrationEvent)
            #expect(nextDay.birthdaySubtitle == "訊息0")
            #expect(nextDay.memberReminderSubtitle == "訊息1")
            #expect(nextDay.storeBroadcastSubtitle == "訊息2")
        }
    }
    @Test("silent mode advances to the next broadcast and keeps every voice pending for later")
    func silentModeShowsEachBroadcastOnce() async throws {
        let amy = try MemberID(rawValue: "member-amy")
        let now = Self.taipeiDate(2026, 12, 2, 10, 0)
        let events = [("[廣播] 一", "第一則", 0), ("[廣播] 二", "第二則", 1), ("[暫停語音]", nil, 0)]
            .enumerated().map { index, event in
                StoreCalendarEventRecord(
                    eventIdentifier: "silent-bc-\(index)",
                    title: event.0,
                    notes: event.1,
                    startDate: Self.taipeiDate(2026, 12, 2, event.2, 0),
                    endDate: Self.taipeiDate(2026, 12, 2, index == 2 ? 12 : 23, 0),
                    isAllDay: false
                )
            }
        let dispatcher = StoreCalendarDispatcher(
            source: MockCalendarSource(events: events),
            cacheStore: InMemoryCalendarCacheStore(),
            executionLogStore: InMemoryCalendarExecutionLogStore(),
            broadcastPlayer: SpyCalendarBroadcastPlayer(),
            now: { now }
        )
        await dispatcher.refresh()
        func visit(at date: Date) async -> StoreCalendarVisitResolution {
            let resolution = await dispatcher.resolveVisit(
                memberID: amy,
                visitStage: .arrival,
                enrolledDirectory: [(id: amy, spokenLabel: "Amy")],
                commitsExecutionImmediately: false,
                at: date
            )
            await dispatcher.commitVisitExecution(keys: resolution.pendingVisualExecutionKeys, at: date)
            return resolution
        }

        let first = await visit(at: now)
        #expect(first.storeBroadcastSubtitle == "第一則")
        let second = await visit(at: now.addingTimeInterval(60))
        #expect(second.storeBroadcastSubtitle == "第二則")
        #expect(second.pendingExecutionKeys.count == 1)
        #expect(second.pendingExecutionKeys != first.pendingExecutionKeys)
        let third = await visit(at: now.addingTimeInterval(120))
        #expect(third.storeBroadcastSubtitle == nil)
        #expect(third.voiceDirectives.storeBroadcastMessage == nil)
        #expect(third.pendingExecutionKeys.isEmpty)

        let afterSilence = Self.taipeiDate(2026, 12, 2, 13, 0)
        let firstVoice = await visit(at: afterSilence)
        #expect(firstVoice.voiceDirectives.storeBroadcastMessage == "第一則")
        #expect(firstVoice.storeBroadcastSubtitle == "第一則")
        #expect(firstVoice.pendingExecutionKeys == first.pendingExecutionKeys)
        await dispatcher.commitVisitExecution(keys: firstVoice.pendingExecutionKeys, at: afterSilence)
        let secondVoice = await visit(at: afterSilence.addingTimeInterval(60))
        #expect(secondVoice.voiceDirectives.storeBroadcastMessage == "第二則")
        #expect(secondVoice.pendingExecutionKeys == second.pendingExecutionKeys)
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
    private(set) var chimeCount = 0

    func warmCalendarAudio(tasks: [StoreCalendarTask]) async {
        warmedTasks = tasks
    }

    func playCoachNotifyChime() async {
        chimeCount += 1
    }
}
