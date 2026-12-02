import Foundation
import Testing
@testable import LumiApplication
@testable import LumiDomain
@testable import LumiInfrastructure

@Suite("Personalized Leda greeting audio & cache")
struct PersonalizedGreetingVoiceTests {
    @Test("trims leading and trailing silence, normalizes loudness, concatenates with 180ms pause, and round-trips WAV")
    func audioProcessorRoundTripAndConcatenation() throws {
        let sampleRate = 24_000
        let silence = [Int16](repeating: 0, count: 4_800) // 200ms silence
        let quietTone = (0 ..< 2_400).map { index -> Int16 in
            let phase = 2.0 * Double.pi * 440.0 * Double(index) / Double(sampleRate)
            return Int16(sin(phase) * 1_200.0)
        }
        let rawPrefix = RecordedVoicePCMBuffer(
            sampleRate: sampleRate,
            samples: silence + quietTone + silence
        )

        let trimmed = PersonalizedGreetingAudioProcessor.trimSilence(buffer: rawPrefix)
        #expect(trimmed.samples.count < rawPrefix.samples.count)
        #expect(trimmed.samples.count >= quietTone.count)

        let normalized = PersonalizedGreetingAudioProcessor.normalizeLoudness(buffer: trimmed)
        let peakBefore = trimmed.samples.map { abs(Int32($0)) }.max() ?? 0
        let peakAfter = normalized.samples.map { abs(Int32($0)) }.max() ?? 0
        #expect(peakAfter > peakBefore)
        #expect(peakAfter <= 27_600) // respects -1.5 dBFS ceiling (~27,550)

        let suffix = RecordedVoicePCMBuffer(sampleRate: sampleRate, samples: quietTone)
        let combined = PersonalizedGreetingAudioProcessor.concatenate(
            buffers: [normalized, suffix],
            pauseMilliseconds: 180
        )
        let expectedPauseFrames = Int((Double(sampleRate) * 0.180).rounded())
        #expect(combined.sampleRate == sampleRate)
        #expect(combined.samples.count == normalized.samples.count + expectedPauseFrames + suffix.samples.count)

        let wavData = PersonalizedGreetingAudioProcessor.encodeWAV(buffer: combined)
        let decoded = try RecordedVoicePCMDecoder.decode(data: wavData)
        #expect(decoded == combined)
    }

    @Test("cache returns nil on cold miss, warms prefix and suffix clips once, and returns 2-clip sequence on hit")
    func cacheMissWarmsAndThenHits() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-voice-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stubTTS = StubPersonalizedTTSSource(wavData: Self.makeToneWAV(sampleRate: 24_000, frames: 2_400))
        let cache = PersonalizedGreetingVoiceCache(
            directoryURL: tempDir,
            ttsSource: stubTTS
        )

        let opening = RecordedGreetingOpening.weeklyArrival(count: 2)
        let coldResult = await cache.cachedPlaybackSequence(for: opening, spokenLabel: "小美")
        #expect(coldResult == nil)

        await cache.warm(spokenLabel: "小美", weeklyCount: 2)

        let arrivalHit = try #require(
            await cache.cachedPlaybackSequence(for: .weeklyArrival(count: 2), spokenLabel: "小美")
        )
        #expect(arrivalHit.count == 2)
        #expect(FileManager.default.fileExists(atPath: arrivalHit[0].path))
        #expect(FileManager.default.fileExists(atPath: arrivalHit[1].path))

        let departureHit = try #require(
            await cache.cachedPlaybackSequence(for: .weeklyDeparture(count: 2), spokenLabel: "小美")
        )
        #expect(departureHit.count == 2)

        let requestedBeforeSecondWarm = await stubTTS.requestedKinds
        #expect(requestedBeforeSecondWarm.count == 5)

        // Warming again for the same label & count must be a no-op (zero extra TTS calls).
        await cache.warm(spokenLabel: "小美", weeklyCount: 2)
        #expect(await stubTTS.requestedKinds.count == 5)

        // A second member with a different name reuses the shared count-2 suffix clips (only 3 new prefix calls).
        await cache.warm(spokenLabel: "Amy", weeklyCount: 2)
        #expect(await stubTTS.requestedKinds.count == 8)
    }

    @Test("weekly counts 4-6 rotate across two v2 suffix variants without repeating and mid-visit buffer uses neutral prefix")
    func variantPoolRotationAndMidVisitBuffer() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-voice-variant-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stubTTS = StubPersonalizedTTSSource(wavData: Self.makeToneWAV(sampleRate: 24_000, frames: 2_400))
        let cache = PersonalizedGreetingVoiceCache(directoryURL: tempDir, ttsSource: stubTTS)

        await cache.warm(spokenLabel: "小美", weeklyCount: 4)

        let firstArrival = try #require(
            await cache.cachedPlaybackSequence(for: .weeklyArrival(count: 4), spokenLabel: "小美")
        )
        let secondArrival = try #require(
            await cache.cachedPlaybackSequence(for: .weeklyArrival(count: 4), spokenLabel: "小美")
        )
        let thirdArrival = try #require(
            await cache.cachedPlaybackSequence(for: .weeklyArrival(count: 4), spokenLabel: "小美")
        )
        #expect(firstArrival[1].lastPathComponent.contains("-v2-"))
        #expect(firstArrival[1] != secondArrival[1])
        #expect(thirdArrival[1] == firstArrival[1])

        let midVisit = try #require(
            await cache.cachedPlaybackSequence(for: .weeklyMidVisitBuffer(count: 4), spokenLabel: "小美")
        )
        #expect(midVisit.count == 2)
        #expect(midVisit[0].lastPathComponent.hasPrefix("midvisit-"))
        #expect(midVisit[1].lastPathComponent.hasPrefix("weekly-arrival-suffix-4-v2-"))

        let firstDeparture = try #require(
            await cache.cachedPlaybackSequence(for: .weeklyDeparture(count: 4), spokenLabel: "小美")
        )
        let secondDeparture = try #require(
            await cache.cachedPlaybackSequence(for: .weeklyDeparture(count: 4), spokenLabel: "小美")
        )
        #expect(firstDeparture[1].lastPathComponent.hasPrefix("weekly-departure-suffix-4-v2-"))
        #expect(firstDeparture[1] != secondDeparture[1])
    }

    @Test("VercelGeminiTTSSource derives /api/gemini/tts and sends Bearer auth + closed template payload")
    func vercelTTSSourceContract() async throws {
        let derived = try #require(
            VercelGeminiTTSSource.endpointURL(
                fromBrokerEndpoint: URL(string: "https://curves-lumi-realtime-preview.vercel.app/api/realtime/client-secret")!
            )
        )
        #expect(derived.absoluteString == "https://curves-lumi-realtime-preview.vercel.app/api/gemini/tts")

        let wav = Self.makeToneWAV(sampleRate: 24_000, frames: 1_200)
        let loader = RecordingTTSDataLoader(responseData: wav, statusCode: 200)
        let validToken = String(repeating: "A", count: 43)
        let store = InMemoryTTSAuthStore(token: DeviceAuthorizationToken(rawValue: validToken))
        let source = VercelGeminiTTSSource(
            endpointURL: derived,
            store: store,
            dataLoader: loader
        )

        let received = try await source.synthesizeWAV(for: .arrivalPrefix(spokenLabel: "小美"))
        #expect(received == wav)

        let request = try #require(await loader.lastRequest)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(validToken)")
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["kind"] as? String == "arrival_prefix")
        #expect(json["spokenLabel"] as? String == "小美")
    }

    @Test("RecordedGreetingCoordinator plays personalized 2-clip sequence on cache hit and falls back to bundled clip on miss")
    func coordinatorUsesCacheHitAndFallsBackOnMiss() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-coordinator-voice-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stubTTS = StubPersonalizedTTSSource(wavData: Self.makeToneWAV(sampleRate: 24_000, frames: 1_200))
        let cache = PersonalizedGreetingVoiceCache(directoryURL: tempDir, ttsSource: stubTTS)
        let spyPlayer = SequenceSpyRecordedVoicePlayer()
        let coordinator = RecordedGreetingCoordinator(
            playback: RecordedVoicePlayback(player: spyPlayer),
            vitalityProvider: { .happy },
            personalizedVoiceCache: cache
        )

        // Cold miss -> plays standard bundled weeklyArrival2 immediately without blocking.
        try await coordinator.play(opening: .weeklyArrival(count: 2), spokenLabel: "小美")
        #expect(await spyPlayer.playedClips == [.weeklyArrival2])
        #expect(await spyPlayer.playedSequences.isEmpty)

        // Warm cache -> next greeting plays seamless 2-clip personalized sequence!
        await cache.warm(spokenLabel: "小美", weeklyCount: 2)
        try await coordinator.play(opening: .weeklyArrival(count: 2), spokenLabel: "小美")
        let sequences = await spyPlayer.playedSequences
        #expect(sequences.count == 1)
        #expect(sequences[0].count == 2)
    }

    @Test("fallback playback on name cache miss appends measurement-week suffix and combines follow-ups into one sequence")
    func fallbackPlaybackIncludesMeasurementWeekAndUsesSingleSequence() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-coordinator-fallback-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stubTTS = StubPersonalizedTTSSource(wavData: Self.makeToneWAV(sampleRate: 24_000, frames: 1_200))
        let cache = PersonalizedGreetingVoiceCache(directoryURL: tempDir, ttsSource: stubTTS)
        await cache.warmCalendarAudio(tasks: [
            StoreCalendarTask(
                id: "mw-1",
                eventIdentifier: "ek-mw",
                tag: .measurementWeek,
                startDate: Date(),
                endDate: Date().addingTimeInterval(3600),
                isAllDay: true
            ),
            StoreCalendarTask(
                id: "rem-1",
                eventIdentifier: "ek-rem",
                tag: .memberReminder,
                targetNickname: "未快取會員",
                sanitizedNotes: "記得找教練量身喔！",
                startDate: Date(),
                endDate: Date().addingTimeInterval(3600),
                isAllDay: true
            ),
        ])

        let spyPlayer = SequenceSpyRecordedVoicePlayer()
        let coordinator = RecordedGreetingCoordinator(
            playback: RecordedVoicePlayback(player: spyPlayer),
            vitalityProvider: { .happy },
            personalizedVoiceCache: cache
        )

        // Member name is NOT cached, so coordinator must fall back to bundled weeklyDeparture2
        // AND still include the cached measurement-week + reminder clips in one single sequence.
        try await coordinator.play(
            opening: .weeklyDeparture(count: 2),
            spokenLabel: "未快取會員",
            calendarDirectives: VoiceCalendarDirectives(
                appendsMeasurementWeekReminder: true,
                memberReminderMessage: "記得找教練量身喔！"
            )
        )

        #expect(await spyPlayer.playedClips.isEmpty)
        let sequences = await spyPlayer.playedSequences
        try #require(sequences.count == 1)
        try #require(sequences[0].count == 3)
        #expect(sequences[0][0].lastPathComponent == "weekly-departure-2.wav")
        #expect(sequences[0][1].lastPathComponent == "measurement-week-suffix.wav")
        #expect(sequences[0][2].path.contains("calendar"))
    }

    private static func makeToneWAV(sampleRate: Int, frames: Int) -> Data {
        let samples = (0 ..< frames).map { index -> Int16 in
            let phase = 2.0 * Double.pi * 440.0 * Double(index) / Double(sampleRate)
            return Int16(sin(phase) * 8_000.0)
        }
        return PersonalizedGreetingAudioProcessor.encodeWAV(
            buffer: RecordedVoicePCMBuffer(sampleRate: sampleRate, samples: samples)
        )
    }
}

private actor StubPersonalizedTTSSource: PersonalizedGreetingTTSSource {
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

private actor RecordingTTSDataLoader: VercelOpenAIRealtimeClientSecretDataLoader {
    let responseData: Data
    let statusCode: Int
    private(set) var lastRequest: URLRequest?

    init(responseData: Data, statusCode: Int) {
        self.responseData = responseData
        self.statusCode = statusCode
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lastRequest = request
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "audio/wav"]
        )!
        return (responseData, response)
    }
}

private struct InMemoryTTSAuthStore: DeviceAuthorizationStore {
    let token: DeviceAuthorizationToken?
    func load() async throws -> DeviceAuthorizationToken? { token }
    func save(_: DeviceAuthorizationToken) async throws {}
    func remove() async throws {}
}

private actor SequenceSpyRecordedVoicePlayer: RecordedVoicePlayer {
    private(set) var playedClips: [RecordedVoiceClip] = []
    private(set) var playedSequences: [[URL]] = []

    func play(_ clip: RecordedVoiceClip, resource: RecordedVoiceResource) async throws {
        playedClips.append(clip)
    }

    func playSequence(urls: [URL], pauseMilliseconds: Int) async throws {
        playedSequences.append(urls)
    }

    func stop() async {}
}
