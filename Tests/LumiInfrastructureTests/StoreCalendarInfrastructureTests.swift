import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("Store calendar infrastructure stores and Leda voice cache")
struct StoreCalendarInfrastructureTests {
    private static func makeSampleWAVData(sampleCount: Int = 2_400) -> Data {
        var samples = [Int16](repeating: 0, count: sampleCount)
        for i in 0 ..< sampleCount {
            let phase = 2.0 * .pi * 440.0 * Double(i) / 24_000.0
            samples[i] = Int16((sin(phase) * 8_000.0).rounded())
        }
        return PersonalizedGreetingAudioProcessor.encodeWAV(
            buffer: RecordedVoicePCMBuffer(sampleRate: 24_000, samples: samples)
        )
    }

    @Test("persists 7-day cached events and selected calendar title across store reloads")
    func persistsCacheAndSelectedTitle() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-cal-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_796_090_400)
        let event = StoreCalendarEventRecord(
            eventIdentifier: "evt-1",
            externalIdentifier: "ext-1",
            title: "[量身週]",
            notes: nil,
            startDate: now,
            endDate: now.addingTimeInterval(3600),
            isAllDay: true
        )

        let store1 = FileStoreCalendarCacheStore(directoryURL: dir)
        #expect(await store1.loadSelectedCalendarTitle() == StoreCalendarPolicy.defaultCalendarTitle)
        await store1.saveSelectedCalendarTitle("門市測試行事曆")
        await store1.saveCachedEvents([event])

        let store2 = FileStoreCalendarCacheStore(directoryURL: dir)
        #expect(await store2.loadSelectedCalendarTitle() == "門市測試行事曆")
        #expect(await store2.loadCachedEvents() == [event])
    }

    @Test("persists execution keys and prunes entries older than retention window")
    func persistsAndPrunesExecutionLog() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-cal-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_796_090_400)
        let oldDate = now.addingTimeInterval(-20 * 86_400)

        let log1 = FileStoreCalendarExecutionLogStore(directoryURL: dir)
        await log1.markExecuted(key: "old-key", at: oldDate)
        await log1.markExecuted(key: "recent-key", at: now)

        let log2 = FileStoreCalendarExecutionLogStore(directoryURL: dir)
        #expect(await log2.hasExecuted(key: "old-key"))
        #expect(await log2.hasExecuted(key: "recent-key"))

        await log2.pruneOldEntries(keepingDays: 14, relativeTo: now)
        let log3 = FileStoreCalendarExecutionLogStore(directoryURL: dir)
        #expect(!(await log3.hasExecuted(key: "old-key")))
        #expect(await log3.hasExecuted(key: "recent-key"))
    }

    @Test("warms calendar Leda clips, appends measurement-week and coach-reminder suffixes, and generates offline chime")
    func warmsCalendarLedaAudioAndGeneratesChime() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-cal-voice-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = MockCalendarTTSSource(wavData: Self.makeSampleWAVData())
        let cache = PersonalizedGreetingVoiceCache(directoryURL: dir, ttsSource: source)
        let now = Date(timeIntervalSince1970: 1_796_090_400)

        await cache.warm(spokenLabel: "小美", weeklyCount: 3)
        await cache.warmCalendarAudio(tasks: [
            StoreCalendarTask(
                id: "1", eventIdentifier: "1", tag: .trialDay,
                startDate: now, endDate: now.addingTimeInterval(3600), isAllDay: false
            ),
            StoreCalendarTask(
                id: "2", eventIdentifier: "2", tag: .measurementWeek,
                startDate: now, endDate: now.addingTimeInterval(3600), isAllDay: true
            ),
            StoreCalendarTask(
                id: "3", eventIdentifier: "3", tag: .memberReminder, targetNickname: "小美",
                startDate: now, endDate: now.addingTimeInterval(3600), isAllDay: true
            ),
            StoreCalendarTask(
                id: "3b", eventIdentifier: "3b", tag: .memberReminder, targetNickname: "Sherry",
                sanitizedNotes: "是否要參加女神比賽？",
                startDate: now, endDate: now.addingTimeInterval(3600), isAllDay: true
            ),
            StoreCalendarTask(
                id: "4", eventIdentifier: "4", tag: .birthdayGreeting, targetNickname: "小美",
                sanitizedNotes: "小美生日快樂！",
                startDate: now, endDate: now.addingTimeInterval(3600), isAllDay: true
            ),
            StoreCalendarTask(
                id: "5", eventIdentifier: "5", tag: .broadcast,
                sanitizedNotes: "記得多補充水分喔！",
                startDate: now, endDate: now.addingTimeInterval(300), isAllDay: false
            ),
        ])

        // Trial day sequence
        let trialSeq = await cache.cachedPlaybackSequence(
            for: .standard(.visitor),
            spokenLabel: nil,
            calendarDirectives: VoiceCalendarDirectives(isTrialDay: true)
        )
        #expect(trialSeq?.count == 1)

        // Birthday greeting sequence (personalized arrival prefix + birthday announcement)
        let birthdaySeq = await cache.cachedPlaybackSequence(
            for: .weeklyArrival(count: 3),
            spokenLabel: "小美",
            calendarDirectives: VoiceCalendarDirectives(birthdayGreetingMessage: "小美生日快樂！")
        )
        #expect(birthdaySeq?.count == 2)

        // Arrival with spoken member reminder appends the synthesized reminder announcement!
        let arrivalWithSpokenReminder = await cache.cachedPlaybackSequence(
            for: .weeklyArrival(count: 3),
            spokenLabel: "小美",
            calendarDirectives: VoiceCalendarDirectives(
                memberReminderMessage: "是否要參加女神比賽？"
            )
        )
        #expect(arrivalWithSpokenReminder?.count == 3)

        // Arrival with BOTH spoken member reminder AND store broadcast appends both clips in sequence!
        let arrivalWithReminderAndBroadcast = await cache.cachedPlaybackSequence(
            for: .weeklyArrival(count: 3),
            spokenLabel: "小美",
            calendarDirectives: VoiceCalendarDirectives(
                memberReminderMessage: "是否要參加女神比賽？",
                storeBroadcastMessage: "記得多補充水分喔！"
            )
        )
        #expect(arrivalWithReminderAndBroadcast?.count == 4)

        // Arrival with blank-note member reminder appends generic coach reminder cue!
        let arrivalWithGenericCue = await cache.cachedPlaybackSequence(
            for: .weeklyArrival(count: 3),
            spokenLabel: "小美",
            calendarDirectives: VoiceCalendarDirectives(
                showsCoachReminderCue: true
            )
        )
        #expect(arrivalWithGenericCue?.count == 3)

        // Departure with measurement week appends measurement week suffix
        let departureSeq = await cache.cachedPlaybackSequence(
            for: .weeklyDeparture(count: 3),
            spokenLabel: "小美",
            calendarDirectives: VoiceCalendarDirectives(
                appendsMeasurementWeekReminder: true
            )
        )
        #expect(departureSeq?.count == 3)

        // Silent mode returns nil sequence
        let silentSeq = await cache.cachedPlaybackSequence(
            for: .weeklyArrival(count: 3),
            spokenLabel: "小美",
            calendarDirectives: VoiceCalendarDirectives(isSilentMode: true)
        )
        #expect(silentSeq == nil)

        // Offline coach-notify chime decodes cleanly as 24 kHz mono PCM16
        let chimeURL = try #require(await cache.ensureCoachNotifyChimeURL())
        let chimeData = try Data(contentsOf: chimeURL)
        let decoded = try RecordedVoicePCMDecoder.decode(data: chimeData)
        #expect(decoded.sampleRate == 24_000)
        #expect(!decoded.samples.isEmpty)

        // Broadcast player plays offline coach-notify chime cleanly
        let recorder = RecordingVoicePlayer()
        let broadcastPlayer = CalendarLedaBroadcastPlayer(
            cache: cache,
            playback: RecordedVoicePlayback(player: recorder)
        )
        await broadcastPlayer.playCoachNotifyChime()
        #expect(await recorder.playedURLCount == 1)
    }

    @Test("GeminiLiveAdapter mutes audio and skips live WebSocket in silent mode")
    func geminiLiveAdapterHonorsSilentMode() async throws {
        let player = SpyDirectiveGreetingPlayer()
        let transportFactory = SpyForbiddenTransportFactory()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                usesExternalGreeting: true,
                interactionPolicy: .enrollmentOnly
            ),
            tokenSource: FailingTokenSource(),
            transportFactory: transportFactory,
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: player
        )
        let stream = await adapter.eventUpdates()
        try await adapter.start(
            context: .visitor,
            direction: .general,
            memberAddress: nil,
            memoryContext: VoiceMemberMemoryContext(
                highlight: nil,
                exerciseMemoryEnabled: false,
                calendarDirectives: VoiceCalendarDirectives(isSilentMode: true)
            )
        )

        var iterator = stream.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .greetingCompleted)
        #expect(await player.recordedCalls.isEmpty)
        #expect(await transportFactory.makeCount == 0)
        await adapter.stop()
    }

    @Test("GeminiLiveAdapter suppresses visitor enrollment and skips WebSocket during trial day")
    func geminiLiveAdapterHonorsTrialDayMode() async throws {
        let player = SpyDirectiveGreetingPlayer()
        let transportFactory = SpyForbiddenTransportFactory()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                usesExternalGreeting: true,
                interactionPolicy: .enrollmentOnly
            ),
            tokenSource: FailingTokenSource(),
            transportFactory: transportFactory,
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: player
        )
        let stream = await adapter.eventUpdates()
        try await adapter.start(
            context: .visitor,
            direction: .general,
            memberAddress: nil,
            memoryContext: VoiceMemberMemoryContext(
                highlight: nil,
                exerciseMemoryEnabled: false,
                calendarDirectives: VoiceCalendarDirectives(isTrialDay: true)
            )
        )

        var collected: [VoiceSessionEvent] = []
        for await event in stream {
            collected.append(event)
            if event == .greetingCompleted { break }
        }
        #expect(collected == [.assistantOutputStarted, .assistantOutputEnded, .greetingCompleted])
        let calls = await player.recordedCalls
        #expect(calls.count == 1)
        #expect(calls.first?.opening == .standard(.visitor))
        #expect(calls.first?.directives.isTrialDay == true)
        #expect(await transportFactory.makeCount == 0)
        await adapter.stop()
    }

    @Test("RecordedGreetingCoordinator and GeminiLiveAdapter report only calendar directives whose cached audio actually played")
    func reportsOnlyPlayedCalendarDirectivesWhenSomeAudioIsMissing() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-cal-played-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tts = MockCalendarTTSSource(wavData: Self.makeSampleWAVData())
        let cache = PersonalizedGreetingVoiceCache(directoryURL: dir, ttsSource: tts)
        // Warm ONLY the member greeting and store broadcast; leave memberReminder uncached!
        await cache.warm(spokenLabel: "小美", weeklyCount: 3)
        let now = Date()
        let broadcastTask = StoreCalendarTask(
            id: "b1",
            eventIdentifier: "b1",
            tag: .broadcast,
            sanitizedNotes: "記得多補充水分喔！",
            startDate: now.addingTimeInterval(-60),
            endDate: now.addingTimeInterval(3600),
            isAllDay: false
        )
        await cache.warmCalendarAudio(tasks: [broadcastTask])

        let recorder = RecordingVoicePlayer()
        let coordinator = RecordedGreetingCoordinator(
            playback: RecordedVoicePlayback(player: recorder),
            vitalityProvider: { .happy },
            personalizedVoiceCache: cache
        )

        let directives = VoiceCalendarDirectives(
            memberReminderMessage: "這句提醒沒有合成快取",
            storeBroadcastMessage: "記得多補充水分喔！"
        )

        let played = try await coordinator.playReportingCalendarDirectives(
            opening: .weeklyArrival(count: 3),
            spokenLabel: "小美",
            calendarDirectives: directives
        )
        #expect(played == Set<CalendarDirectivePlaybackKind>([.storeBroadcast]))

        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                usesExternalGreeting: true,
                interactionPolicy: .enrollmentOnly
            ),
            tokenSource: FailingTokenSource(),
            transportFactory: SpyForbiddenTransportFactory(),
            enablesVisitorEnrollmentTools: false,
            recordedGreeting: coordinator
        )
        let stream = await adapter.eventUpdates()
        let address = try VoiceMemberAddress(spokenLabel: "小美")
        try await adapter.start(
            context: .returningMember,
            direction: .general,
            memberAddress: address,
            memoryContext: VoiceMemberMemoryContext(
                highlight: nil,
                exerciseMemoryEnabled: false,
                calendarDirectives: directives
            )
        )

        var collected: [VoiceSessionEvent] = []
        for await event in stream {
            collected.append(event)
            if event == .greetingCompleted { break }
        }
        #expect(collected == [
            .assistantOutputStarted,
            .assistantOutputEnded,
            .calendarDirectivesPlayed([.storeBroadcast]),
            .greetingCompleted,
        ])
        await adapter.stop()
    }
}

private actor SpyDirectiveGreetingPlayer: RecordedGreetingPlayer {
    struct Call: Sendable {
        let opening: RecordedGreetingOpening
        let directives: VoiceCalendarDirectives
    }

    private(set) var recordedCalls: [Call] = []

    func play(context _: VoiceContext) async throws {}

    func play(
        opening: RecordedGreetingOpening,
        spokenLabel _: String?,
        calendarDirectives: VoiceCalendarDirectives
    ) async throws {
        recordedCalls.append(Call(opening: opening, directives: calendarDirectives))
    }

    func stop() async {}
}

private actor SpyForbiddenTransportFactory: GeminiLiveTransportFactory {
    private(set) var makeCount = 0

    func makeTransport() async -> any GeminiLiveTransport {
        makeCount += 1
        return DummyGeminiTransport()
    }
}

private actor DummyGeminiTransport: GeminiLiveTransport {
    func connect(
        token _: GeminiLiveEphemeralToken,
        configuration _: GeminiLiveConfiguration,
        enablesWeeklySummaryTool _: Bool,
        enablesVisitorEnrollmentTools _: Bool,
        enablesMemberMemoryTool _: Bool
    ) async throws {}
    func setMicrophoneEnabled(_: Bool) async {}
    func sendToolResult(_: VoiceToolResult, functionName _: String) async throws {}
    func sendClientPrompt(_: String) async throws {}
    func eventUpdates() async -> AsyncStream<GeminiLiveTransportEvent> { AsyncStream { $0.finish() } }
    func close() async {}
}

private struct FailingTokenSource: GeminiLiveEphemeralTokenSource {
    func ephemeralToken() async throws -> GeminiLiveEphemeralToken {
        throw GeminiLiveTransportError.connectionFailed
    }
}

private actor MockCalendarTTSSource: PersonalizedGreetingTTSSource {
    let wavData: Data
    private(set) var requestedKinds: [PersonalizedGreetingTTSKind] = []

    init(wavData: Data) {
        self.wavData = wavData
    }

    func synthesizeWAV(for kind: PersonalizedGreetingTTSKind) async throws -> Data {
        requestedKinds.append(kind)
        return wavData
    }
}

private actor RecordingVoicePlayer: RecordedVoicePlayer {
    private(set) var playedURLCount = 0

    func play(_: RecordedVoiceClip, resource _: RecordedVoiceResource) async throws {}

    func playSequence(urls: [URL], pauseMilliseconds _: Int) async throws {
        playedURLCount += urls.count
    }

    func stop() async {}
}
