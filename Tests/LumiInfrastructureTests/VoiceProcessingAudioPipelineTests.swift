import Foundation
import Testing
@testable import LumiInfrastructure

@Suite("Unified VoiceProcessing audio pipeline")
struct VoiceProcessingAudioPipelineTests {
    @Test("decoder parses all 23 bundled RecordedVoice WAV clips as 24 kHz mono PCM16")
    func decoderParsesAllBundledClips() throws {
        #expect(RecordedVoiceClip.allCases.count == 23)
        for clip in RecordedVoiceClip.allCases {
            let url = try #require(clip.resource.url())
            let buffer = try RecordedVoicePCMDecoder.decode(url: url)
            #expect(buffer.sampleRate == 24_000)
            #expect(buffer.samples.count >= 24_000)
            #expect(buffer.samples.contains { $0 != 0 })
        }
    }

    @Test("resampling 24 kHz mono PCM16 to 48 kHz doubles frame count and preserves peak level")
    func resamples24kTo48kDeterministically() {
        let source = RecordedVoicePCMBuffer(
            sampleRate: 24_000,
            samples: [0, 10_000, 20_000, -10_000, -20_000, 0]
        )

        let resampled = source.resampled(to: 48_000)
        #expect(resampled.count == 12)
        #expect(resampled[0] == 0)
        #expect(resampled[1] == 5_000)
        #expect(resampled[2] == 10_000)
        #expect(resampled[3] == 15_000)
        #expect(resampled[4] == 20_000)
        #expect(resampled.max() == 20_000)
        #expect(resampled.min() == -20_000)
    }

    @Test("decoder rejects corrupt WAV bytes with playbackFailed")
    func decoderRejectsInvalidWAV() {
        #expect(throws: RecordedVoicePlaybackError.playbackFailed) {
            _ = try RecordedVoicePCMDecoder.decode(data: Data("not-a-wav".utf8))
        }
    }

    @Test("playout mixer renders pre-recorded samples into VPIO buffer and saturates when mixed with WebRTC playout")
    func mixerRendersAndSaturatesCleanly() {
        let mixer = VoiceProcessingPlayoutMixer()
        let clip = RecordedVoicePCMBuffer(
            sampleRate: 48_000,
            samples: [10_000, 25_000, -25_000, 5_000]
        )
        let token = mixer.start(buffer: clip, outputSampleRate: 48_000)
        #expect(mixer.hasActiveClip)

        var frameBuffer: [Int16] = [5_000, 15_000, -15_000, 0]
        let outcome = frameBuffer.withUnsafeMutableBufferPointer { ptr in
            mixer.render(
                frameCount: 4,
                outputSampleRate: 48_000,
                into: ptr,
                additive: true
            )
        }

        #expect(outcome.wroteNonSilentAudio)
        #expect(outcome.completedToken == token)
        #expect(!mixer.hasActiveClip)
        #expect(frameBuffer == [15_000, Int16.max, Int16.min, 5_000])
    }

    @Test("single VoiceProcessingIO unit stays running across greeting, WebRTC conversation, and goodbye without restarting")
    @MainActor
    func singleAudioUnitRunsAcrossGreetingConversationAndGoodbye() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        let player = AVFoundationRecordedVoicePlayer(pipeline: pipeline)

        let clipURL = try writeTemporaryWAV(
            sampleRate: 24_000,
            samples: Array(repeating: 4_000, count: 240)
        )
        defer { try? FileManager.default.removeItem(at: clipURL) }

        // 1. Standby WebRTC preparation must not start the hardware VPIO unit.
        let deviceID = pipeline.registerWebRTCDevice()
        pipeline.setWebRTCPlayoutActive(true, for: deviceID)
        pipeline.setWebRTCRecordingActive(true, for: deviceID)
        #expect(backend.startCount == 0)
        #expect(!backend.isRunning)

        // 2. Session activation starts the single VPIO unit once.
        pipeline.setSessionAudioEnabled(true)
        #expect(backend.startCount == 1)
        #expect(backend.stopCount == 0)
        #expect(backend.isRunning)

        // 3. Play pre-recorded opening clip through the same VPIO unit.
        let resource = RecordedVoiceResource(
            name: clipURL.deletingPathExtension().lastPathComponent,
            fileExtension: "wav"
        )
        let playTask = Task { @MainActor in
            try await player.play(
                .welcome01,
                resource: resource,
                bundleURLOverride: clipURL
            )
        }
        await waitUntil { pipeline.hasActiveRecordedClip }

        // While the recorded greeting is active, microphone capture is muted
        // so the greeting cannot echo into WebRTC input.
        var micFrames: [Int16] = [1_200, -1_200, 800, -800]
        let forwardedDuringGreeting = micFrames.withUnsafeMutableBufferPointer { ptr in
            pipeline.processRecordedInput(frameCount: 4, samples: ptr)
        }
        #expect(!forwardedDuringGreeting)
        #expect(micFrames == [0, 0, 0, 0])

        // Pull 480 frames at 48 kHz (corresponding to 240 source frames at 24 kHz).
        let renderedGreeting = backend.pullPlayoutFrames(count: 480)
        #expect(renderedGreeting.contains { $0 != 0 })
        try await playTask.value

        // 4. Transition to live WebRTC conversation: VPIO unit never stopped or restarted.
        #expect(backend.startCount == 1)
        #expect(backend.stopCount == 0)
        #expect(backend.isRunning)

        var liveMicFrames: [Int16] = [1_200, -1_200, 800, -800]
        let forwardedDuringConversation = liveMicFrames.withUnsafeMutableBufferPointer { ptr in
            pipeline.processRecordedInput(frameCount: 4, samples: ptr)
        }
        #expect(forwardedDuringConversation)
        #expect(liveMicFrames == [1_200, -1_200, 800, -800])

        // 5. Play pre-recorded goodbye clip through the same VPIO unit.
        let goodbyeTask = Task { @MainActor in
            try await player.play(
                .goodbye07,
                resource: resource,
                bundleURLOverride: clipURL
            )
        }
        await waitUntil { pipeline.hasActiveRecordedClip }
        _ = backend.pullPlayoutFrames(count: 480)
        try await goodbyeTask.value

        #expect(backend.startCount == 1)
        #expect(backend.stopCount == 0)
        #expect(backend.isRunning)

        // 6. Session deactivation stops the VPIO unit once.
        pipeline.setSessionAudioEnabled(false)
        pipeline.unregisterWebRTCDevice(deviceID)
        #expect(backend.startCount == 1)
        #expect(backend.stopCount == 1)
        #expect(!backend.isRunning)
    }

    @Test("terminating an older WebRTC device after reconnect does not disrupt the newer device")
    func overlappingWebRTCDeviceRegistrationIsIsolated() {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        pipeline.setSessionAudioEnabled(true)

        let firstDevice = pipeline.registerWebRTCDevice()
        pipeline.setWebRTCPlayoutActive(true, for: firstDevice)
        #expect(pipeline.isWebRTCPlayoutActive)

        let secondDevice = pipeline.registerWebRTCDevice()
        pipeline.setWebRTCPlayoutActive(true, for: secondDevice)
        pipeline.unregisterWebRTCDevice(firstDevice)

        #expect(pipeline.isWebRTCPlayoutActive)
        #expect(backend.isRunning)

        pipeline.unregisterWebRTCDevice(secondDevice)
        #expect(!pipeline.isWebRTCPlayoutActive)
    }

    @Test("direct live PCM24k playout queue renders resampled audio and flushes cleanly on clear")
    func directLiveStreamingPlayoutAndClear() {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        pipeline.setDirectLiveStreamingActive(true)
        #expect(backend.isRunning)

        // 4 samples at 24 kHz -> 8 samples at 48 kHz
        let inputSamples: [Int16] = [1_000, 2_000, 3_000, 4_000]
        var pcmData = Data()
        for sample in inputSamples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcmData.append(contentsOf: $0) }
        }
        pipeline.enqueueLivePlayoutPCM24k(pcmData)
        #expect(pipeline.hasQueuedLivePlayout)

        let rendered = backend.pullPlayoutFrames(count: 4)
        #expect(rendered == [1_000, 1_500, 2_000, 2_500])
        #expect(pipeline.hasQueuedLivePlayout)

        pipeline.clearLivePlayout()
        #expect(!pipeline.hasQueuedLivePlayout)
        let afterClear = backend.pullPlayoutFrames(count: 4)
        #expect(afterClear == [0, 0, 0, 0])

        pipeline.setDirectLiveStreamingActive(false)
        #expect(!backend.isRunning)
    }

    @Test("direct live microphone capture decimates 48 kHz input to 16 kHz PCM16 and mutes during local clip")
    func directLiveMicrophoneDecimationAndLocalMute() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        let captured = CapturedAudioChunks()

        pipeline.setDirectLiveStreamingActive(true)
        pipeline.setLiveMicrophoneInputEnabled(true) { chunk in
            captured.append(chunk)
        }

        // Feed 1920 samples at 48 kHz (40 ms) -> expects 640 samples (1280 bytes) at 16 kHz
        var micSamples = Array(repeating: Int16(3_000), count: 1_920)
        let forwarded = micSamples.withUnsafeMutableBufferPointer { ptr in
            pipeline.processRecordedInput(frameCount: ptr.count, samples: ptr)
        }
        #expect(forwarded)
        for _ in 0 ..< 200 {
            if captured.totalBytes >= 1_280 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(captured.totalBytes == 1_280)

        // When a local clip is active, live mic capture must be suppressed and zeroed.
        let clipBuffer = RecordedVoicePCMBuffer(sampleRate: 48_000, samples: Array(repeating: 500, count: 960))
        _ = pipeline.mixer.start(buffer: clipBuffer, outputSampleRate: 48_000)
        var mutedSamples = Array(repeating: Int16(4_000), count: 1_920)
        let forwardedDuringClip = mutedSamples.withUnsafeMutableBufferPointer { ptr in
            pipeline.processRecordedInput(frameCount: ptr.count, samples: ptr)
        }
        #expect(!forwardedDuringClip)
        #expect(mutedSamples.allSatisfy { $0 == 0 })
        #expect(captured.totalBytes == 1_280)

        _ = pipeline.mixer.stop()
        pipeline.setLiveMicrophoneInputEnabled(false, handler: nil)
        pipeline.setDirectLiveStreamingActive(false)
    }

    @Test("completing a standalone local clip never calls backend.stop synchronously on the render callback thread")
    @MainActor
    func standaloneClipCompletionStopsBackendAsynchronouslyOffRenderCallback() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        let player = AVFoundationRecordedVoicePlayer(pipeline: pipeline)

        let clipURL = try writeTemporaryWAV(
            sampleRate: 24_000,
            samples: Array(repeating: 2_000, count: 120)
        )
        defer { try? FileManager.default.removeItem(at: clipURL) }

        let resource = RecordedVoiceResource(
            name: clipURL.deletingPathExtension().lastPathComponent,
            fileExtension: "wav"
        )
        let playTask = Task { @MainActor in
            try await player.play(
                .weeklyArrival1,
                resource: resource,
                bundleURLOverride: clipURL
            )
        }
        await waitUntil { pipeline.hasActiveRecordedClip }

        // Drain the entire clip inside a single render callback while no live
        // session is active. Stopping the AudioUnit synchronously inside the
        // CoreAudio render callback deadlocks iOS AudioOutputUnitStop.
        _ = backend.pullPlayoutFrames(count: 240)
        #expect(!backend.stopCalledInsideRenderCallback)

        try await playTask.value
        for _ in 0 ..< 200 {
            if !backend.isRunning { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!backend.isRunning)
        #expect(backend.stopCount == 1)
    }

    @Test("warm grace period keeps backend running across back-to-back clips and stops after expiry")
    @MainActor
    func warmGracePeriodKeepsBackendRunningAndStopsAfterExpiry() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(
            backend: backend,
            stopGracePeriod: .milliseconds(250)
        )

        pipeline.prewarm()
        for _ in 0 ..< 100 {
            if backend.startCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(backend.startCount == 1)
        #expect(backend.isRunning)
        #expect(backend.stopCount == 0)

        // Grace stop expires when idle, cleanly stopping the hardware unit.
        for _ in 0 ..< 150 {
            if !backend.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!backend.isRunning)
        #expect(backend.stopCount == 1)
    }

    @Test("standalone local clip reuses prewarmed unit without restart and stops immediately after completion even with prewarm grace period")
    @MainActor
    func standaloneClipReusesPrewarmedUnitAndStopsImmediatelyOnCompletion() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(
            backend: backend,
            stopGracePeriod: .seconds(12)
        )
        let player = AVFoundationRecordedVoicePlayer(pipeline: pipeline)

        let clipURL = try writeTemporaryWAV(
            sampleRate: 24_000,
            samples: Array(repeating: 2_000, count: 120)
        )
        defer { try? FileManager.default.removeItem(at: clipURL) }

        pipeline.prewarm()
        for _ in 0 ..< 100 {
            if backend.startCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(backend.startCount == 1)
        #expect(backend.isRunning)

        let resource = RecordedVoiceResource(
            name: clipURL.deletingPathExtension().lastPathComponent,
            fileExtension: "wav"
        )
        let playTask = Task { @MainActor in
            try await player.play(
                .weeklyArrival1,
                resource: resource,
                bundleURLOverride: clipURL
            )
        }
        await waitUntil { pipeline.hasActiveRecordedClip }
        #expect(backend.startCount == 1)

        _ = backend.pullPlayoutFrames(count: 240)
        try await playTask.value

        // Once playback ends with no live session, the audio unit must stop
        // immediately so the iOS microphone indicator does not linger.
        for _ in 0 ..< 100 {
            if !backend.isRunning { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!backend.isRunning)
        #expect(backend.startCount == 1)
        #expect(backend.stopCount == 1)
    }

    @Test("direct live streaming shares prewarmed unit with zero restart and stops immediately on close even with grace period")
    @MainActor
    func directLiveStreamingSharesWarmUnitAndStopsImmediatelyOnClose() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(
            backend: backend,
            stopGracePeriod: .seconds(12)
        )

        pipeline.prewarm()
        for _ in 0 ..< 100 {
            if backend.startCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(backend.startCount == 1)
        #expect(backend.isRunning)

        pipeline.setDirectLiveStreamingActive(true)
        #expect(backend.startCount == 1)
        #expect(backend.stopCount == 0)
        #expect(backend.isRunning)

        pipeline.setDirectLiveStreamingActive(false)
        #expect(!backend.isRunning)
        #expect(backend.stopCount == 1)
    }

    @Test("normal recorded clip completion stops the audio unit off the main thread")
    @MainActor
    func normalClipCompletionStopsBackendOffMainThread() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        let player = AVFoundationRecordedVoicePlayer(pipeline: pipeline)

        let clipURL = try writeTemporaryWAV(
            sampleRate: 24_000,
            samples: Array(repeating: 2_000, count: 120)
        )
        defer { try? FileManager.default.removeItem(at: clipURL) }

        let resource = RecordedVoiceResource(
            name: clipURL.deletingPathExtension().lastPathComponent,
            fileExtension: "wav"
        )
        let playTask = Task { @MainActor in
            try await player.play(
                .weeklyArrival1,
                resource: resource,
                bundleURLOverride: clipURL
            )
        }
        await waitUntil { pipeline.hasActiveRecordedClip }

        _ = backend.pullPlayoutFrames(count: 240)
        try await playTask.value

        for _ in 0 ..< 200 {
            if !backend.isRunning { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!backend.isRunning)
        #expect(!backend.stopCalledOnMainThread)
        #expect(!backend.stopCalledInsideRenderCallback)
    }

    @Test("a queued prewarm does not restart the backend after a later explicit stop")
    func queuedPrewarmDoesNotRestartBackendAfterExplicitStop() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(
            backend: backend,
            stopGracePeriod: .zero
        )

        // Hold the first prewarm on backendLifecycleQueue so a second prewarm
        // is guaranteed to queue behind it, then stop explicitly before #2 runs.
        backend.holdNextStart()
        pipeline.prewarm()
        for _ in 0 ..< 200 {
            if backend.isHoldingStart { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(backend.isHoldingStart)

        pipeline.prewarm()
        backend.releaseHeldStart()

        for _ in 0 ..< 200 {
            if backend.startCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        pipeline.setDirectLiveStreamingActive(true)
        pipeline.setDirectLiveStreamingActive(false)

        try await Task.sleep(for: .milliseconds(50))
        #expect(!backend.isRunning)
    }

    @Test("back-to-back standalone clips never lose the audio unit to a stale clip-completion stop")
    @MainActor
    func backToBackStandaloneClipsNeverLoseAudioUnit() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        let player = AVFoundationRecordedVoicePlayer(pipeline: pipeline)

        let clipURL = try writeTemporaryWAV(
            sampleRate: 24_000,
            samples: Array(repeating: 2_000, count: 120)
        )
        defer { try? FileManager.default.removeItem(at: clipURL) }

        let resource = RecordedVoiceResource(
            name: clipURL.deletingPathExtension().lastPathComponent,
            fileExtension: "wav"
        )

        for _ in 0 ..< 15 {
            let firstTask = Task { @MainActor in
                try await player.play(
                    .weeklyArrival1,
                    resource: resource,
                    bundleURLOverride: clipURL
                )
            }
            await waitUntil { pipeline.hasActiveRecordedClip }
            _ = backend.pullPlayoutFrames(count: 240)
            try await firstTask.value

            let secondTask = Task { @MainActor in
                try await player.play(
                    .weeklyArrival2,
                    resource: resource,
                    bundleURLOverride: clipURL
                )
            }
            await waitUntil { pipeline.hasActiveRecordedClip }
            try await Task.sleep(for: .milliseconds(5))
            #expect(backend.isRunning)
            _ = backend.pullPlayoutFrames(count: 240)
            try await secondTask.value
        }

        for _ in 0 ..< 200 {
            if !backend.isRunning { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!backend.isRunning)
    }

    // MARK: - Interruption, reset and clip watchdog

    @Test("a clip that never completes is failed once after its duration plus 3 s")
    @MainActor
    func clipWatchdogFailsStuckClip() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let sleeper = ManualSleeper()
        let pipeline = VoiceProcessingAudioPipeline(
            backend: backend, clipWatchdogSleep: sleeper.sleep
        )
        let results = ClipResults()
        let url = try writeTemporaryWAV(sampleRate: 24_000, samples: Array(repeating: 1, count: 12_000))
        defer { try? FileManager.default.removeItem(at: url) }

        try pipeline.startRecordedClip(url: url) { results.values.append($0) }
        await waitUntil { sleeper.requested.count == 1 }
        #expect(sleeper.requested == [.milliseconds(3_500)])

        sleeper.fire(0)
        await waitUntil { !results.values.isEmpty }
        #expect(results.values == [.completionFailed])
        #expect(!pipeline.hasActiveRecordedClip)
        await waitUntil { !backend.isRunning }
    }

    @Test("a stale watchdog cannot stop a newer clip")
    @MainActor
    func staleWatchdogIsIgnored() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let sleeper = ManualSleeper()
        let pipeline = VoiceProcessingAudioPipeline(
            backend: backend, clipWatchdogSleep: sleeper.sleep
        )
        let first = ClipResults()
        let second = ClipResults()
        let url = try writeTemporaryWAV(sampleRate: 24_000, samples: Array(repeating: 1, count: 120))
        defer { try? FileManager.default.removeItem(at: url) }

        try pipeline.startRecordedClip(url: url) { first.values.append($0) }
        await waitUntil { sleeper.requested.count == 1 }
        _ = backend.pullPlayoutFrames(count: 240)
        await waitUntil { !first.values.isEmpty }
        try pipeline.startRecordedClip(url: url) { second.values.append($0) }
        await waitUntil { sleeper.requested.count == 2 }

        sleeper.fire(0)
        for _ in 0 ..< 256 { await Task.yield() }

        #expect(first.values == [.finished])
        #expect(second.values.isEmpty)
        #expect(pipeline.hasActiveRecordedClip)
        #expect(sleeper.cancelled(0))
        pipeline.stopRecordedClip()
        await waitUntil { sleeper.cancelled(1) }
    }

    @Test("an interruption fails the active clip once and leaves a truthful stopped unit")
    @MainActor
    func interruptionFailsActiveClip() async throws {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        let results = ClipResults()
        let url = try writeTemporaryWAV(sampleRate: 24_000, samples: Array(repeating: 1, count: 12_000))
        defer { try? FileManager.default.removeItem(at: url) }
        try pipeline.startRecordedClip(url: url) { results.values.append($0) }

        pipeline.handleAudioInterruptionBegan()
        pipeline.handleAudioInterruptionBegan()
        await waitUntil { !results.values.isEmpty }
        pipeline.handleAudioInterruptionEnded()
        for _ in 0 ..< 256 { await Task.yield() }

        #expect(results.values == [.completionFailed])
        #expect(!pipeline.hasActiveRecordedClip)
        #expect(!backend.isRunning)
        #expect(backend.startCount == 1)
    }

    @Test("the unit restarts after an interruption only while the pipeline has users")
    func interruptionRestartsLiveSession() {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        pipeline.handleAudioInterruptionBegan()
        pipeline.handleAudioInterruptionEnded()
        #expect(backend.startCount == 0)

        pipeline.setDirectLiveStreamingActive(true)
        pipeline.handleAudioInterruptionBegan()
        #expect(!backend.isRunning)
        pipeline.handleAudioInterruptionEnded()
        #expect(backend.isRunning)
        #expect(backend.startCount == 2)
        #expect(backend.stopCount == 1)
    }

    @Test("a media services reset discards the old unit and starts a new one")
    func mediaServicesResetRebuildsUnit() {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        pipeline.setSessionAudioEnabled(true)

        pipeline.handleMediaServicesReset()

        #expect(backend.stopCount == 1)
        #expect(backend.startCount == 2)
        #expect(backend.isRunning)
    }

    @Test("a route change rebuilds only a dead or wrongly configured unit")
    func routeChangeRebuildsDeadUnit() {
        let backend = ManualVoiceProcessingUnitBackend(sampleRate: 48_000)
        let pipeline = VoiceProcessingAudioPipeline(backend: backend)
        pipeline.setSessionAudioEnabled(true)

        pipeline.handleAudioRouteChange()
        #expect(backend.startCount == 1)

        backend.needsRestart = true
        pipeline.handleAudioRouteChange()
        #expect(backend.stopCount == 1)
        #expect(backend.startCount == 2)
    }

    private func writeTemporaryWAV(sampleRate: UInt32, samples: [Int16]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-vpio-test-\(UUID().uuidString).wav")
        let dataByteCount = UInt32(samples.count * MemoryLayout<Int16>.size)
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        var riffChunkSize = (36 + dataByteCount).littleEndian
        withUnsafeBytes(of: &riffChunkSize) { data.append(contentsOf: $0) }
        data.append(contentsOf: "WAVEfmt ".utf8)
        var fmtChunkSize = UInt32(16).littleEndian
        var audioFormat = UInt16(1).littleEndian
        var numChannels = UInt16(1).littleEndian
        var rate = sampleRate.littleEndian
        var byteRate = (sampleRate * 2).littleEndian
        var blockAlign = UInt16(2).littleEndian
        var bitsPerSample = UInt16(16).littleEndian
        withUnsafeBytes(of: &fmtChunkSize) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &audioFormat) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &numChannels) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &rate) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &byteRate) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &blockAlign) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &bitsPerSample) { data.append(contentsOf: $0) }
        data.append(contentsOf: "data".utf8)
        var subchunk2Size = dataByteCount.littleEndian
        withUnsafeBytes(of: &subchunk2Size) { data.append(contentsOf: $0) }
        for sample in samples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        try data.write(to: url)
        return url
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool) async {
        // Bounded so a missing callback fails the test instead of hanging it.
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline {
            await Task.yield()
        }
    }
}

@MainActor
private final class ClipResults {
    var values: [RecordedVoicePlayerDriverCompletion] = []
}

/// Sleeps until the test fires it; records whether it was cancelled.
private final class ManualSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []
    private var gates: [AsyncStream<Void>.Continuation] = []
    private var cancelledIndices: Set<Int> = []

    var requested: [Duration] { lock.withLock { durations } }
    func cancelled(_ index: Int) -> Bool { lock.withLock { cancelledIndices.contains(index) } }
    func fire(_ index: Int) {
        let gate = lock.withLock { gates[index] }
        gate.yield()
    }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in
            let gate = AsyncStream<Void>.makeStream()
            let index = lock.withLock {
                durations.append(duration)
                gates.append(gate.continuation)
                return gates.count - 1
            }
            for await _ in gate.stream { return }
            lock.withLock { _ = cancelledIndices.insert(index) }
            throw CancellationError()
        }
    }
}

private final class ManualVoiceProcessingUnitBackend: VoiceProcessingUnitBackend, @unchecked Sendable {
    var needsRestart = false
    private let lock = NSLock()
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var isRunning = false
    private(set) var stopCalledInsideRenderCallback = false
    private(set) var stopCalledOnMainThread = false
    private var shouldHoldNextStart = false
    private var holdingStart = false
    private var startReleaseSemaphore: DispatchSemaphore?
    private var renderThread: Thread?
    let sampleRate: Double
    private var renderHandler: VoiceProcessingPlayoutRenderHandler?

    var isHoldingStart: Bool {
        lock.withLock { holdingStart }
    }

    func holdNextStart() {
        lock.withLock {
            shouldHoldNextStart = true
            holdingStart = false
            startReleaseSemaphore = DispatchSemaphore(value: 0)
        }
    }

    func releaseHeldStart() {
        let semaphore = lock.withLock { () -> DispatchSemaphore? in
            shouldHoldNextStart = false
            return startReleaseSemaphore
        }
        semaphore?.signal()
    }

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    func installRenderHandler(_ handler: @escaping VoiceProcessingPlayoutRenderHandler) {
        lock.withLock { self.renderHandler = handler }
    }

    func start() -> Bool {
        let semaphoreToWait: DispatchSemaphore? = lock.withLock {
            if shouldHoldNextStart {
                shouldHoldNextStart = false
                holdingStart = true
                return startReleaseSemaphore
            }
            return nil
        }
        if let semaphoreToWait {
            semaphoreToWait.wait()
            lock.withLock { holdingStart = false }
        }
        return lock.withLock {
            guard !isRunning else { return true }
            startCount += 1
            isRunning = true
            return true
        }
    }

    func stop() {
        lock.withLock {
            if let renderThread, renderThread === Thread.current {
                stopCalledInsideRenderCallback = true
            }
            if Thread.isMainThread {
                stopCalledOnMainThread = true
            }
            guard isRunning else { return }
            stopCount += 1
            isRunning = false
        }
    }

    func pullPlayoutFrames(count: Int) -> [Int16] {
        var samples = Array(repeating: Int16(0), count: count)
        let handler = lock.withLock { () -> VoiceProcessingPlayoutRenderHandler? in
            renderThread = Thread.current
            return renderHandler
        }
        defer {
            lock.withLock { renderThread = nil }
        }
        samples.withUnsafeMutableBufferPointer { buffer in
            _ = handler?(count, sampleRate, buffer)
        }
        return samples
    }
}

private final class CapturedAudioChunks: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []

    func append(_ data: Data) {
        lock.lock()
        chunks.append(data)
        lock.unlock()
    }

    var totalBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return chunks.reduce(0) { $0 + $1.count }
    }
}
