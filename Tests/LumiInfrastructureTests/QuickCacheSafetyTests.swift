import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("Quick interaction cache safety")
struct QuickCacheSafetyTests {
    private actor CountingTTSSource: PersonalizedGreetingTTSSource {
        var callCount = 0
        private let validWAV: Data

        init() {
            let samples = [Int16](repeating: 1000, count: 4800)
            self.validWAV = PersonalizedGreetingAudioProcessor.encodeWAV(
                buffer: RecordedVoicePCMBuffer(sampleRate: 24_000, samples: samples)
            )
        }

        func synthesizeWAV(for kind: PersonalizedGreetingTTSKind) async throws -> Data {
            callCount += 1
            return validWAV
        }
    }

    @Test("partial weekly suffix cache miss triggers zero TTS calls when warmMissingVariants is false")
    func partialWeeklyCacheNeverWarmsWhenDisabled() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fm = FileManager.default
        let prefixesDir = tempDir.appendingPathComponent("prefixes", isDirectory: true)
        let suffixesDir = tempDir.appendingPathComponent("suffixes", isDirectory: true)
        try fm.createDirectory(at: prefixesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: suffixesDir, withIntermediateDirectories: true)

        let tts = CountingTTSSource()
        let cache = PersonalizedGreetingVoiceCache(directoryURL: tempDir, ttsSource: tts)
        // Seed prefix + only variant 0 of weekly arrival 4 (variant 1 missing).
        _ = await cache.cachedOrSynthesizedURL(for: .arrivalPrefix(spokenLabel: "小美"))
        _ = await cache.cachedOrSynthesizedURL(for: .arrivalSuffix(count: 4, variant: 0))
        let countBefore = await tts.callCount
        #expect(countBefore == 2)

        let plan = await cache.cachedPlaybackPlan(
            for: .weeklyArrival(count: 4),
            spokenLabel: "小美",
            calendarDirectives: .none,
            warmMissingVariants: false
        )
        #expect(plan?.urls.count == 2)
        // Give any accidental fire-and-forget Task a moment to start.
        try await Task.sleep(for: .milliseconds(50))
        #expect(await tts.callCount == countBefore)
    }

    @Test("expired dynamic reply WAV (>7 days old) is purged and re-synthesized on read")
    func expiredDynamicReplyIsRefreshedOnRead() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-dynamic-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tts = CountingTTSSource()
        let cache = PersonalizedGreetingVoiceCache(directoryURL: tempDir, ttsSource: tts)

        let firstURL = try #require(
            await cache.cachedOrSynthesizedDynamicReplyURL(for: "今天加油喔")
        )
        #expect(await tts.callCount == 1)

        // Fresh hit reuses disk cache without calling TTS again.
        _ = await cache.cachedOrSynthesizedDynamicReplyURL(for: "今天加油喔")
        #expect(await tts.callCount == 1)

        // Backdate file to 8 days ago; next read must treat it as expired and re-synthesize.
        let eightDaysAgo = Date().addingTimeInterval(-8 * 24 * 60 * 60)
        try FileManager.default.setAttributes(
            [.modificationDate: eightDaysAgo],
            ofItemAtPath: firstURL.path
        )
        _ = await cache.cachedOrSynthesizedDynamicReplyURL(for: "今天加油喔")
        #expect(await tts.callCount == 2)
    }
}
