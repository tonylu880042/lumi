import Dispatch
import Foundation
import os
import OSLog
#if os(iOS)
import AudioToolbox
import AVFoundation
@preconcurrency import WebRTC
#endif

/// Decoded mono 16-bit signed integer PCM buffer for a pre-recorded voice clip.
struct RecordedVoicePCMBuffer: Equatable, Sendable {
    let sampleRate: Int
    let samples: [Int16]

    init(sampleRate: Int, samples: [Int16]) {
        self.sampleRate = sampleRate
        self.samples = samples
    }

    /// Resamples the mono PCM16 buffer to the active `VoiceProcessingIO`
    /// output sample rate using linear interpolation so clip duration, pitch,
    /// and peak headroom remain unchanged.
    func resampled(to targetSampleRate: Double) -> [Int16] {
        guard targetSampleRate > 0, sampleRate > 0, !samples.isEmpty else {
            return []
        }
        let sourceRate = Double(sampleRate)
        if abs(targetSampleRate - sourceRate) < 0.5 {
            return samples
        }
        if abs(targetSampleRate - sourceRate * 2.0) < 0.5 {
            var output = [Int16]()
            output.reserveCapacity(samples.count * 2)
            for index in samples.indices {
                let current = Int32(samples[index])
                let next = index + 1 < samples.count ? Int32(samples[index + 1]) : current
                output.append(Int16(clamping: current))
                output.append(Int16(clamping: (current + next) / 2))
            }
            return output
        }

        let ratio = targetSampleRate / sourceRate
        let outputCount = max(1, Int((Double(samples.count) * ratio).rounded()))
        var output = [Int16]()
        output.reserveCapacity(outputCount)
        let maxSourceIndex = samples.count - 1
        for outputIndex in 0 ..< outputCount {
            let sourcePosition = Double(outputIndex) / ratio
            let lowerIndex = min(maxSourceIndex, max(0, Int(sourcePosition.rounded(.down))))
            let upperIndex = min(maxSourceIndex, lowerIndex + 1)
            let fraction = sourcePosition - Double(lowerIndex)
            let lower = Double(samples[lowerIndex])
            let upper = Double(samples[upperIndex])
            let interpolated = (lower + (upper - lower) * fraction).rounded()
            output.append(Int16(clamping: Int32(interpolated)))
        }
        return output
    }
}

/// Deterministic RIFF WAVE (`pcm_s16le`, mono) decoder for bundled voice clips.
enum RecordedVoicePCMDecoder {
    static func decode(url: URL) throws -> RecordedVoicePCMBuffer {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw RecordedVoicePlaybackError.playbackFailed
        }
        return try decode(data: data)
    }

    static func decode(data: Data) throws -> RecordedVoicePCMBuffer {
        guard data.count >= 44,
              String(data: data.subdata(in: 0 ..< 4), encoding: .ascii) == "RIFF",
              String(data: data.subdata(in: 8 ..< 12), encoding: .ascii) == "WAVE"
        else {
            throw RecordedVoicePlaybackError.playbackFailed
        }

        var offset = 12
        var audioFormat: UInt16?
        var channels: UInt16?
        var sampleRate: UInt32?
        var bitsPerSample: UInt16?
        var pcmSlice: Data?

        while offset + 8 <= data.count {
            let chunkID = String(data: data.subdata(in: offset ..< offset + 4), encoding: .ascii)
            let chunkSize = Int(readUInt32LE(from: data, at: offset + 4))
            let payloadStart = offset + 8
            guard chunkSize >= 0, payloadStart <= data.count else {
                throw RecordedVoicePlaybackError.playbackFailed
            }
            let clampedEnd = min(data.count, payloadStart + chunkSize)

            switch chunkID {
            case "fmt ":
                guard clampedEnd - payloadStart >= 16 else {
                    throw RecordedVoicePlaybackError.playbackFailed
                }
                audioFormat = readUInt16LE(from: data, at: payloadStart)
                channels = readUInt16LE(from: data, at: payloadStart + 2)
                sampleRate = readUInt32LE(from: data, at: payloadStart + 4)
                bitsPerSample = readUInt16LE(from: data, at: payloadStart + 14)

            case "data":
                guard payloadStart + chunkSize <= data.count else {
                    throw RecordedVoicePlaybackError.playbackFailed
                }
                pcmSlice = data.subdata(in: payloadStart ..< (payloadStart + chunkSize))

            default:
                break
            }

            let paddedChunkSize = chunkSize + (chunkSize & 1)
            offset = payloadStart + paddedChunkSize
            if pcmSlice != nil, audioFormat != nil {
                break
            }
        }

        guard audioFormat == 1,
              channels == 1,
              bitsPerSample == 16,
              let resolvedRate = sampleRate,
              resolvedRate > 0,
              let pcmData = pcmSlice,
              pcmData.count >= 2,
              pcmData.count.isMultiple(of: 2)
        else {
            throw RecordedVoicePlaybackError.playbackFailed
        }

        let sampleCount = pcmData.count / 2
        var samples = [Int16](repeating: 0, count: sampleCount)
        pcmData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            for index in 0 ..< sampleCount {
                let rawSample = baseAddress.loadUnaligned(
                    fromByteOffset: index * 2,
                    as: Int16.self
                )
                samples[index] = Int16(littleEndian: rawSample)
            }
        }
        return RecordedVoicePCMBuffer(
            sampleRate: Int(resolvedRate),
            samples: samples
        )
    }

    private static func readUInt16LE(from data: Data, at offset: Int) -> UInt16 {
        data.withUnsafeBytes { rawBuffer in
            let value = rawBuffer.baseAddress!.loadUnaligned(
                fromByteOffset: offset,
                as: UInt16.self
            )
            return UInt16(littleEndian: value)
        }
    }

    private static func readUInt32LE(from data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { rawBuffer in
            let value = rawBuffer.baseAddress!.loadUnaligned(
                fromByteOffset: offset,
                as: UInt32.self
            )
            return UInt32(littleEndian: value)
        }
    }
}

/// Real-time-safe PCM16 playout mixer shared by pre-recorded clips and WebRTC
/// inside the single `VoiceProcessingIO` output callback.
final class VoiceProcessingPlayoutMixer: Sendable {
    struct RenderOutcome: Equatable, Sendable {
        let wroteNonSilentAudio: Bool
        let completedToken: UInt64?
    }

    private struct State: Sendable {
        struct ActiveClip: Sendable {
            let token: UInt64
            let sourceBuffer: RecordedVoicePCMBuffer
            var renderedSamples: [Int16]
            var renderedSampleRate: Double
            var cursor: Int
        }

        var nextToken: UInt64 = 0
        var activeClip: ActiveClip?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var hasActiveClip: Bool {
        state.withLock { $0.activeClip != nil }
    }

    @discardableResult
    func start(buffer: RecordedVoicePCMBuffer, outputSampleRate: Double) -> UInt64 {
        let resolvedRate = outputSampleRate > 0 ? outputSampleRate : Double(buffer.sampleRate)
        let resampled = buffer.resampled(to: resolvedRate)
        return state.withLock { state in
            state.nextToken &+= 1
            let token = state.nextToken
            state.activeClip = State.ActiveClip(
                token: token,
                sourceBuffer: buffer,
                renderedSamples: resampled,
                renderedSampleRate: resolvedRate,
                cursor: 0
            )
            return token
        }
    }

    /// Stops the clip only if it is still the one identified by `token`.
    func stop(token: UInt64) {
        state.withLock { state in
            if state.activeClip?.token == token {
                state.activeClip = nil
            }
        }
    }

    @discardableResult
    func stop() -> UInt64? {
        state.withLock { state in
            let token = state.activeClip?.token
            state.activeClip = nil
            return token
        }
    }

    func render(
        frameCount: Int,
        outputSampleRate: Double,
        into buffer: UnsafeMutableBufferPointer<Int16>,
        additive: Bool
    ) -> RenderOutcome {
        let targetCount = min(frameCount, buffer.count)
        guard targetCount > 0 else {
            return RenderOutcome(wroteNonSilentAudio: false, completedToken: nil)
        }

        let (slice, outcome) = state.withLock { state -> (ArraySlice<Int16>, RenderOutcome) in
            guard var clip = state.activeClip else {
                return (
                    ArraySlice<Int16>(),
                    RenderOutcome(wroteNonSilentAudio: false, completedToken: nil)
                )
            }

            let resolvedRate = outputSampleRate > 0 ? outputSampleRate : clip.renderedSampleRate
            if abs(clip.renderedSampleRate - resolvedRate) >= 0.5 {
                let progress = clip.renderedSamples.isEmpty
                    ? 0.0
                    : Double(clip.cursor) / Double(clip.renderedSamples.count)
                clip.renderedSamples = clip.sourceBuffer.resampled(to: resolvedRate)
                clip.renderedSampleRate = resolvedRate
                clip.cursor = min(
                    clip.renderedSamples.count,
                    Int((progress * Double(clip.renderedSamples.count)).rounded(.down))
                )
            }

            let remaining = clip.renderedSamples.count - clip.cursor
            let copyCount = min(targetCount, max(0, remaining))
            let copiedSlice = copyCount > 0
                ? clip.renderedSamples[clip.cursor ..< (clip.cursor + copyCount)]
                : ArraySlice<Int16>()

            clip.cursor += copyCount
            if clip.cursor >= clip.renderedSamples.count {
                let completed = clip.token
                state.activeClip = nil
                return (
                    copiedSlice,
                    RenderOutcome(
                        wroteNonSilentAudio: copyCount > 0,
                        completedToken: completed
                    )
                )
            } else {
                state.activeClip = clip
                return (
                    copiedSlice,
                    RenderOutcome(
                        wroteNonSilentAudio: copyCount > 0,
                        completedToken: nil
                    )
                )
            }
        }

        let copyCount = slice.count
        if copyCount > 0 {
            if additive {
                for (offset, sample) in slice.enumerated() {
                    let mixed = Int32(buffer[offset]) + Int32(sample)
                    buffer[offset] = Int16(clamping: mixed)
                }
            } else {
                for (offset, sample) in slice.enumerated() {
                    buffer[offset] = sample
                }
            }
        }
        if copyCount < targetCount, !additive {
            for index in copyCount ..< targetCount {
                buffer[index] = 0
            }
        }
        return outcome
    }
}

/// Real-time-safe PCM16 streaming playout queue used by direct WebSocket
/// providers (e.g. Gemini Live 24 kHz mono PCM16) sharing the same
/// `VoiceProcessingIO` output bus as pre-recorded clips.
final class VoiceProcessingStreamPlayoutQueue: Sendable {
    private struct State: Sendable {
        var chunks: [[Int16]] = []
        var chunkIndex = 0
        var sampleCursor = 0
        var queuedSamples = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var hasQueuedAudio: Bool {
        state.withLock { $0.queuedSamples > 0 }
    }

    func enqueue(samples: [Int16]) {
        guard !samples.isEmpty else { return }
        state.withLock { state in
            state.chunks.append(samples)
            state.queuedSamples += samples.count
        }
    }

    func clear() {
        state.withLock { state in
            state.chunks.removeAll(keepingCapacity: true)
            state.chunkIndex = 0
            state.sampleCursor = 0
            state.queuedSamples = 0
        }
    }

    /// Renders up to `frameCount` samples into `buffer`. Returns `(wroteAudio, drainedEmpty)`.
    func render(
        frameCount: Int,
        into buffer: UnsafeMutableBufferPointer<Int16>,
        additive: Bool
    ) -> (wroteAudio: Bool, drainedEmpty: Bool) {
        let targetCount = min(frameCount, buffer.count)
        guard targetCount > 0 else { return (false, false) }

        let (slices, written, drained) = state.withLock {
            state -> ([ArraySlice<Int16>], Int, Bool) in
            guard state.queuedSamples > 0 else { return ([], 0, false) }
            var copiedSlices: [ArraySlice<Int16>] = []
            var total = 0
            while total < targetCount, state.chunkIndex < state.chunks.count {
                let chunk = state.chunks[state.chunkIndex]
                let available = chunk.count - state.sampleCursor
                let copyCount = min(targetCount - total, available)
                if copyCount > 0 {
                    copiedSlices.append(chunk[state.sampleCursor ..< (state.sampleCursor + copyCount)])
                    total += copyCount
                    state.sampleCursor += copyCount
                    state.queuedSamples -= copyCount
                }
                if state.sampleCursor >= chunk.count {
                    state.chunkIndex += 1
                    state.sampleCursor = 0
                }
            }
            var emptied = false
            if state.chunkIndex >= state.chunks.count {
                state.chunks.removeAll(keepingCapacity: true)
                state.chunkIndex = 0
                state.sampleCursor = 0
                state.queuedSamples = 0
                emptied = total > 0
            } else if state.chunkIndex >= 16 {
                state.chunks.removeFirst(state.chunkIndex)
                state.chunkIndex = 0
            }
            return (copiedSlices, total, emptied)
        }

        var cursor = 0
        if additive {
            for slice in slices {
                for sample in slice {
                    let mixed = Int32(buffer[cursor]) + Int32(sample)
                    buffer[cursor] = Int16(clamping: mixed)
                    cursor += 1
                }
            }
        } else {
            for slice in slices {
                for sample in slice {
                    buffer[cursor] = sample
                    cursor += 1
                }
            }
            if cursor < targetCount {
                for index in cursor ..< targetCount {
                    buffer[index] = 0
                }
            }
        }
        return (written > 0, drained)
    }
}

/// Playout callback signature used by the `VoiceProcessingUnitBackend`.
/// Returns `true` when non-silent audio was written into the buffer.
typealias VoiceProcessingPlayoutRenderHandler =
    @Sendable (Int, Double, UnsafeMutableBufferPointer<Int16>) -> Bool

/// Low-level audio unit boundary so macOS unit tests can drive frame rendering
/// deterministically while iOS production uses `kAudioUnitSubType_VoiceProcessingIO`.
protocol VoiceProcessingUnitBackend: AnyObject, Sendable {
    var sampleRate: Double { get }
    /// True when a unit believed to be running is dead or was configured for a
    /// sample rate the audio route no longer uses.
    var needsRestart: Bool { get }
    func installRenderHandler(_ handler: @escaping VoiceProcessingPlayoutRenderHandler)
    func start() -> Bool
    func stop()
}

extension VoiceProcessingUnitBackend {
    var needsRestart: Bool { false }
}

/// Shared single-unit `VoiceProcessingIO` pipeline used by both
/// `AVFoundationRecordedVoicePlayer` and WebRTC (`RTCAudioDevice`).
public final class VoiceProcessingAudioPipeline: Sendable {
    private struct DeviceRegistration: Sendable {
        var playoutActive = false
        var recordingActive = false
    }

    private struct PipelineState: Sendable {
        var isSessionAudioEnabled = false
        var isDirectLiveStreamingActive = false
        var isLiveMicrophoneInputEnabled = false
        var liveMicrophoneHandler: (@Sendable (Data) -> Void)?
        var livePlayoutDrainedHandler: (@Sendable () -> Void)?
        var liveMicrophoneAccumulator: [Int16] = []
        var liveMicrophoneResamplePhase: Double = 0
        var nextDeviceID: UInt64 = 0
        var devices: [UInt64: DeviceRegistration] = [:]
        var activeDeviceID: UInt64?
        var activeClipToken: UInt64?
        var activeClipCompletion: (@MainActor @Sendable (RecordedVoicePlayerDriverCompletion) -> Void)?
        var clipWatchdogTask: Task<Void, Never>?
        var stopGraceGeneration: UInt64 = 0
        var graceStopTask: Task<Void, Never>?
    }

    let mixer = VoiceProcessingPlayoutMixer()
    let liveStreamPlayoutQueue = VoiceProcessingStreamPlayoutQueue()
    private let backend: any VoiceProcessingUnitBackend
    private let stopGracePeriod: Duration
    private let clipWatchdogSleep: @Sendable (Duration) async throws -> Void
    /// Slack added to a clip's own duration before it counts as stuck.
    private static let clipWatchdogMargin: Duration = .seconds(3)
    private let state = OSAllocatedUnfairLock(initialState: PipelineState())
    /// Serializes all `backend.start()` / `backend.stop()` transitions with
    /// `isPipelineActive` re-checks so a stale async completion or prewarm
    /// can never stop an AudioUnit that a newer clip or live session just claimed.
    /// NEVER acquired on the CoreAudio real-time render/input threads.
    private let backendLifecycleLock = NSLock()
    private let backendLifecycleQueue = DispatchQueue(
        label: "com.curves.lumi.vpio.lifecycle",
        qos: .userInitiated
    )
    private let liveCaptureDeliveryQueue = DispatchQueue(
        label: "com.curves.lumi.vpio.live-capture",
        qos: .userInteractive
    )
    private static let liveInputTargetSampleRate: Double = 16_000
    private static let liveInputPacketSampleCount = 640 // 40 ms @ 16 kHz (1,280 bytes)
    #if os(iOS)
    private let webRTCDelegateStore = WebRTCDelegateStore()
    private let sessionObservers = AudioSessionObservers()
    #endif

    public convenience init() {
        #if os(iOS)
        let delegateStore = WebRTCDelegateStore()
        let backend = CoreAudioVoiceProcessingUnitBackend(delegateStore: delegateStore)
        self.init(backend: backend, delegateStore: delegateStore, stopGracePeriod: .seconds(3))
        #else
        self.init(backend: SimulatedVoiceProcessingUnitBackend(), stopGracePeriod: .zero)
        #endif
    }

    init(
        backend: any VoiceProcessingUnitBackend,
        stopGracePeriod: Duration = .zero,
        clipWatchdogSleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.backend = backend
        self.stopGracePeriod = stopGracePeriod
        self.clipWatchdogSleep = clipWatchdogSleep
        bindBackendRenderHandler()
    }

    #if os(iOS)
    private init(
        backend: CoreAudioVoiceProcessingUnitBackend,
        delegateStore: WebRTCDelegateStore,
        stopGracePeriod: Duration
    ) {
        self.backend = backend
        self.stopGracePeriod = stopGracePeriod
        self.clipWatchdogSleep = { try await Task.sleep(for: $0) }
        self.webRTCDelegateStore.adopt(from: delegateStore)
        backend.installPipelineInputFilter { [weak self] frameCount, samples in
            guard let self else { return false }
            return self.processRecordedInput(frameCount: frameCount, samples: samples)
        }
        backend.installWebRTCPlayoutProvider { [weak self] actionFlags, timestamp, busNumber, frameCount, outputData in
            guard let self else { return false }
            return self.pullWebRTCPlayout(
                actionFlags: actionFlags,
                timestamp: timestamp,
                busNumber: busNumber,
                frameCount: frameCount,
                outputData: outputData
            )
        }
        bindBackendRenderHandler()
        observeAudioSession()
    }

    /// Calls, Siri, alarms, a media-services reset and route changes can stop
    /// the unit behind the backend's back. Every reaction runs on the lifecycle
    /// queue, never on the posting or render thread.
    private func observeAudioSession() {
        let queue = backendLifecycleQueue
        func observe(
            _ name: Notification.Name,
            key: String? = nil,
            _ react: @escaping @Sendable (VoiceProcessingAudioPipeline, UInt?) -> Void
        ) {
            sessionObservers.tokens.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: nil
            ) { [weak self] notification in
                let value = key.flatMap { notification.userInfo?[$0] as? UInt }
                queue.async { [weak self] in
                    guard let self else { return }
                    react(self, value)
                }
            })
        }
        observe(
            AVAudioSession.interruptionNotification,
            key: AVAudioSessionInterruptionTypeKey
        ) { pipeline, type in
            switch type.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
            case .began: pipeline.handleAudioInterruptionBegan()
            case .ended: pipeline.handleAudioInterruptionEnded()
            default: break
            }
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { pipeline, _ in
            pipeline.handleMediaServicesReset()
        }
        observe(
            AVAudioSession.routeChangeNotification,
            key: AVAudioSessionRouteChangeReasonKey
        ) { pipeline, reason in
            // Only a device coming or going. Starting the unit posts category
            // and configuration changes itself; reacting to those could loop.
            switch reason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) {
            case .newDeviceAvailable, .oldDeviceUnavailable:
                pipeline.handleAudioRouteChange()
            default: break
            }
        }
    }
    #endif

    private func bindBackendRenderHandler() {
        backend.installRenderHandler { [weak self] frameCount, sampleRate, buffer in
            guard let self else { return false }
            return self.renderLocalPlayout(
                frameCount: frameCount,
                sampleRate: sampleRate,
                into: buffer,
                additive: false
            )
        }
    }

    var hasActiveRecordedClip: Bool {
        mixer.hasActiveClip
    }

    var isWebRTCPlayoutActive: Bool {
        state.withLock { state in
            guard let activeID = state.activeDeviceID,
                  let registration = state.devices[activeID]
            else { return false }
            return registration.playoutActive
        }
    }

    var isWebRTCRecordingActive: Bool {
        state.withLock { state in
            guard let activeID = state.activeDeviceID,
                  let registration = state.devices[activeID]
            else { return false }
            return registration.recordingActive
        }
    }

    func setSessionAudioEnabled(_ enabled: Bool) {
        state.withLock { $0.isSessionAudioEnabled = enabled }
        updateBackendRunningState()
    }

    public func setDirectLiveStreamingActive(_ enabled: Bool) {
        state.withLock { state in
            state.isDirectLiveStreamingActive = enabled
            if !enabled {
                state.isLiveMicrophoneInputEnabled = false
                state.liveMicrophoneHandler = nil
                state.livePlayoutDrainedHandler = nil
                state.liveMicrophoneAccumulator.removeAll(keepingCapacity: false)
                state.liveMicrophoneResamplePhase = 0
            }
        }
        if !enabled {
            liveStreamPlayoutQueue.clear()
        }
        updateBackendRunningState()
    }

    public var hasQueuedLivePlayout: Bool {
        liveStreamPlayoutQueue.hasQueuedAudio
    }

    public func setLivePlayoutDrainedHandler(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.livePlayoutDrainedHandler = handler }
    }

    public func enqueueLivePlayoutPCM24k(_ pcm24kData: Data, gain: Double = 1.0) {
        let sampleCount = pcm24kData.count / 2
        guard sampleCount > 0 else { return }
        var sourceSamples = [Int16](repeating: 0, count: sampleCount)
        pcm24kData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            for index in 0 ..< sampleCount {
                let raw = baseAddress.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                let decoded = Int16(littleEndian: raw)
                if abs(gain - 1.0) < 0.001 {
                    sourceSamples[index] = decoded
                } else {
                    let scaled = (Double(decoded) * gain).rounded()
                    sourceSamples[index] = Int16(clamping: Int32(scaled))
                }
            }
        }
        let targetRate = backend.sampleRate
        let resampled = RecordedVoicePCMBuffer(
            sampleRate: 24_000,
            samples: sourceSamples
        ).resampled(to: targetRate)
        liveStreamPlayoutQueue.enqueue(samples: resampled)
    }

    public func clearLivePlayout() {
        liveStreamPlayoutQueue.clear()
    }

    public func setLiveMicrophoneInputEnabled(
        _ enabled: Bool,
        handler: (@Sendable (Data) -> Void)?
    ) {
        state.withLock { state in
            state.isLiveMicrophoneInputEnabled = enabled
            state.liveMicrophoneHandler = enabled ? handler : nil
            state.liveMicrophoneAccumulator.removeAll(keepingCapacity: enabled)
            state.liveMicrophoneResamplePhase = 0
        }
    }

    @discardableResult
    func registerWebRTCDevice() -> UInt64 {
        let deviceID = state.withLock { state -> UInt64 in
            state.nextDeviceID &+= 1
            let id = state.nextDeviceID
            state.devices[id] = DeviceRegistration()
            state.activeDeviceID = id
            return id
        }
        updateBackendRunningState()
        return deviceID
    }

    func unregisterWebRTCDevice(_ deviceID: UInt64) {
        state.withLock { state in
            state.devices.removeValue(forKey: deviceID)
            if state.activeDeviceID == deviceID {
                state.activeDeviceID = state.devices.keys.max()
            }
        }
        #if os(iOS)
        webRTCDelegateStore.clearIfMatching(deviceID: deviceID)
        #endif
        updateBackendRunningState()
    }

    func setWebRTCPlayoutActive(_ active: Bool, for deviceID: UInt64) {
        state.withLock { state in
            guard state.devices[deviceID] != nil else { return }
            state.devices[deviceID]?.playoutActive = active
            state.activeDeviceID = deviceID
        }
        updateBackendRunningState()
    }

    func setWebRTCRecordingActive(_ active: Bool, for deviceID: UInt64) {
        state.withLock { state in
            guard state.devices[deviceID] != nil else { return }
            state.devices[deviceID]?.recordingActive = active
            state.activeDeviceID = deviceID
        }
        updateBackendRunningState()
    }

    /// Filters recorded microphone frames on the VPIO input bus.
    /// While a local greeting or farewell clip is playing, microphone frames
    /// are zeroed and suppressed so the local clip can never echo into WebRTC
    /// or direct live WebSocket input.
    func processRecordedInput(
        frameCount: Int,
        samples: UnsafeMutableBufferPointer<Int16>
    ) -> Bool {
        let count = min(frameCount, samples.count)
        let (liveMicEnabled, liveHandler) = state.withLock {
            ($0.isLiveMicrophoneInputEnabled, $0.liveMicrophoneHandler)
        }
        let hasActiveInputConsumer = isWebRTCRecordingActive || (liveMicEnabled && liveHandler != nil)
        let shouldSuppress = mixer.hasActiveClip || !hasActiveInputConsumer
        if shouldSuppress {
            for index in 0 ..< count {
                samples[index] = 0
            }
            return false
        }

        if liveMicEnabled, let liveHandler, count > 0 {
            let inputRate = max(8_000.0, backend.sampleRate)
            let packetsToDeliver = decimateAndBufferLiveMicInput(
                samples: samples,
                count: count,
                inputSampleRate: inputRate
            )
            if !packetsToDeliver.isEmpty {
                liveCaptureDeliveryQueue.async {
                    for packet in packetsToDeliver {
                        liveHandler(packet)
                    }
                }
            }
        }
        return true
    }

    private func decimateAndBufferLiveMicInput(
        samples: UnsafeMutableBufferPointer<Int16>,
        count: Int,
        inputSampleRate: Double
    ) -> [Data] {
        let step = inputSampleRate / Self.liveInputTargetSampleRate
        let packetSize = Self.liveInputPacketSampleCount
        let initialPhase = state.withLock { $0.liveMicrophoneResamplePhase }

        var decimated: [Int16] = []
        decimated.reserveCapacity(max(1, Int(Double(count) / step) + 1))
        var phase = initialPhase
        if abs(step - 3.0) < 0.01 {
            // Fast exact 48 kHz -> 16 kHz 3-tap boxcar decimation for clean anti-aliasing.
            var index = Int(phase.rounded(.down))
            while index + 2 < count {
                let avg = (Int32(samples[index]) + Int32(samples[index + 1]) + Int32(samples[index + 2])) / 3
                decimated.append(Int16(clamping: avg))
                index += 3
            }
            phase = Double(index - count)
            if phase < 0 { phase += 3.0 }
            if phase >= 3.0 { phase = 0 }
        } else {
            var pos = phase
            let limit = Double(count)
            while pos < limit {
                let idx = min(count - 1, max(0, Int(pos)))
                decimated.append(samples[idx])
                pos += step
            }
            phase = pos - limit
        }

        let newSamples = decimated
        let finalPhase = phase
        return state.withLock { state in
            state.liveMicrophoneResamplePhase = finalPhase
            state.liveMicrophoneAccumulator.append(contentsOf: newSamples)

            var packets: [Data] = []
            while state.liveMicrophoneAccumulator.count >= packetSize {
                var data = Data(capacity: packetSize * 2)
                for index in 0 ..< packetSize {
                    var le = state.liveMicrophoneAccumulator[index].littleEndian
                    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
                }
                state.liveMicrophoneAccumulator.removeFirst(packetSize)
                packets.append(data)
            }
            return packets
        }
    }

    @MainActor
    func startRecordedClip(
        url: URL,
        completion: @escaping @MainActor @Sendable (RecordedVoicePlayerDriverCompletion) -> Void
    ) throws {
        try startRecordedSequence(urls: [url], pauseMilliseconds: 0, completion: completion)
    }

    @MainActor
    func startRecordedSequence(
        urls: [URL],
        pauseMilliseconds: Int,
        completion: @escaping @MainActor @Sendable (RecordedVoicePlayerDriverCompletion) -> Void
    ) throws {
        guard !mixer.hasActiveClip else {
            throw RecordedVoicePlaybackError.alreadyPlaying
        }
        guard !urls.isEmpty else {
            throw RecordedVoicePlaybackError.invalidResource
        }

        let buffers = try urls.map { try RecordedVoicePCMDecoder.decode(url: $0) }
        let combinedBuffer = PersonalizedGreetingAudioProcessor.concatenate(
            buffers: buffers,
            pauseMilliseconds: pauseMilliseconds
        )
        guard !combinedBuffer.samples.isEmpty else {
            throw RecordedVoicePlaybackError.playbackFailed
        }

        let token = mixer.start(buffer: combinedBuffer, outputSampleRate: backend.sampleRate)
        state.withLock { state in
            state.activeClipToken = token
            state.activeClipCompletion = completion
        }

        guard ensureBackendRunningForClip() else {
            _ = mixer.stop()
            state.withLock { state in
                if state.activeClipToken == token {
                    state.activeClipToken = nil
                    state.activeClipCompletion = nil
                }
            }
            throw RecordedVoicePlaybackError.playbackFailed
        }
        startClipWatchdog(
            token: token,
            limit: .milliseconds(
                combinedBuffer.samples.count * 1_000 / Int(combinedBuffer.sampleRate)
            ) + Self.clipWatchdogMargin
        )
    }

    /// A unit that stopped rendering never completes its clip, which would
    /// leave the greeting waiting for ever.
    private func startClipWatchdog(token: UInt64, limit: Duration) {
        let sleep = clipWatchdogSleep
        let task = Task { [weak self] in
            do {
                try await sleep(limit)
            } catch {
                return
            }
            guard let self, self.failActiveClip(token: token) else { return }
            self.backendLifecycleQueue.async { [weak self] in
                self?.rebuildBackend()
            }
        }
        let isStillActive = state.withLock { state -> Bool in
            guard state.activeClipToken == token else { return false }
            state.clipWatchdogTask = task
            return true
        }
        if !isStillActive {
            task.cancel()
        }
    }

    private func cancelClipWatchdog() {
        let task = state.withLock { state -> Task<Void, Never>? in
            // A newer clip owns the stored task while it is active.
            guard state.activeClipToken == nil else { return nil }
            defer { state.clipWatchdogTask = nil }
            return state.clipWatchdogTask
        }
        task?.cancel()
    }

    /// Ends the active clip as failed, exactly once. A `nil` token means
    /// whichever clip is active.
    @discardableResult
    private func failActiveClip(token: UInt64? = nil) -> Bool {
        let claimed = state.withLock { state -> (UInt64, (@MainActor @Sendable (RecordedVoicePlayerDriverCompletion) -> Void)?)? in
            guard let active = state.activeClipToken,
                  token == nil || token == active
            else { return nil }
            state.activeClipToken = nil
            let callback = state.activeClipCompletion
            state.activeClipCompletion = nil
            return (active, callback)
        }
        guard let (active, completion) = claimed else { return false }
        mixer.stop(token: active)
        cancelClipWatchdog()
        if let completion {
            Task { @MainActor in
                completion(.completionFailed)
            }
        }
        return true
    }

    @MainActor
    func stopRecordedClip() {
        let stoppedToken = mixer.stop()
        state.withLock { state in
            if stoppedToken == nil || state.activeClipToken == stoppedToken {
                state.activeClipToken = nil
                state.activeClipCompletion = nil
            }
        }
        cancelClipWatchdog()
        updateBackendRunningState()
    }

    /// The system has stopped the unit: discard it so the next `start()`
    /// builds a new one instead of reporting success for a dead one.
    func handleAudioInterruptionBegan() {
        backendLifecycleLock.withLock {
            cancelGraceStop()
            backend.stop()
        }
        failActiveClip()
    }

    func handleAudioInterruptionEnded() {
        rebuildBackend()
    }

    func handleMediaServicesReset() {
        rebuildBackend()
    }

    func handleAudioRouteChange() {
        guard backendLifecycleLock.withLock({ backend.needsRestart }) else { return }
        rebuildBackend()
    }

    private func rebuildBackend() {
        backendLifecycleLock.withLock {
            cancelGraceStop()
            backend.stop()
            if isPipelineActive {
                _ = backend.start()
            }
        }
    }

    func renderLocalPlayout(
        frameCount: Int,
        sampleRate: Double,
        into buffer: UnsafeMutableBufferPointer<Int16>,
        additive: Bool
    ) -> Bool {
        let outcome = mixer.render(
            frameCount: frameCount,
            outputSampleRate: sampleRate,
            into: buffer,
            additive: additive
        )
        if let completedToken = outcome.completedToken {
            handleClipCompleted(token: completedToken)
        }
        let streamOutcome = liveStreamPlayoutQueue.render(
            frameCount: frameCount,
            into: buffer,
            additive: additive || outcome.wroteNonSilentAudio
        )
        if streamOutcome.drainedEmpty {
            let drainedHandler = state.withLock { $0.livePlayoutDrainedHandler }
            if let drainedHandler {
                liveCaptureDeliveryQueue.async {
                    drainedHandler()
                }
            }
        }
        return outcome.wroteNonSilentAudio || streamOutcome.wroteAudio
    }

    private func handleClipCompleted(token: UInt64) {
        let completion = state.withLock { state -> (@MainActor @Sendable (RecordedVoicePlayerDriverCompletion) -> Void)? in
            guard state.activeClipToken == token else { return nil }
            state.activeClipToken = nil
            let callback = state.activeClipCompletion
            state.activeClipCompletion = nil
            return callback
        }
        // NEVER stop the CoreAudio unit synchronously from inside the render
        // callback thread (AudioOutputUnitStop waits for the render thread to
        // exit and deadlocks). Dispatch lifecycle updates asynchronously off
        // the real-time audio thread onto the dedicated lifecycle queue.
        backendLifecycleQueue.async { [weak self] in
            self?.cancelClipWatchdog()
            self?.updateBackendRunningState()
        }
        guard let completion else { return }
        Task { @MainActor in
            completion(.finished)
        }
    }

    /// Pre-warms `VoiceProcessingIO` and `AVAudioSession` off the main thread so
    /// the subsequent local greeting clip plays with < 10 ms latency and a single
    /// consistent system volume. Automatically stops after `stopGracePeriod` if
    /// no playback or live session begins.
    public func prewarm() {
        let (previousTask, targetGeneration) = state.withLock { state -> (Task<Void, Never>?, UInt64) in
            let prev = state.graceStopTask
            state.graceStopTask = nil
            state.stopGraceGeneration &+= 1
            return (prev, state.stopGraceGeneration)
        }
        previousTask?.cancel()

        backendLifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.backendLifecycleLock.withLock {
                let stillCurrent = self.state.withLock {
                    $0.stopGraceGeneration == targetGeneration
                }
                guard stillCurrent || self.isPipelineActive else { return }
                _ = self.backend.start()
                if self.stopGracePeriod > .zero, !self.isPipelineActive {
                    self.scheduleGraceStop()
                }
            }
        }
    }

    private var isPipelineActive: Bool {
        state.withLock { state in
            state.isSessionAudioEnabled
                || state.isDirectLiveStreamingActive
                || state.activeClipToken != nil
        } || mixer.hasActiveClip
    }

    private func ensureBackendRunningForClip() -> Bool {
        backendLifecycleLock.withLock {
            cancelGraceStop()
            return backend.start()
        }
    }

    private func updateBackendRunningState() {
        backendLifecycleLock.withLock {
            if isPipelineActive {
                cancelGraceStop()
                _ = backend.start()
            } else {
                // Release VoiceProcessingIO immediately once playback and live
                // voice are idle so the iOS microphone indicator turns off right away.
                cancelGraceStop()
                backend.stop()
            }
        }
    }

    private func cancelGraceStop() {
        let task = state.withLock { state -> Task<Void, Never>? in
            state.stopGraceGeneration &+= 1
            let existing = state.graceStopTask
            state.graceStopTask = nil
            return existing
        }
        task?.cancel()
    }

    private func scheduleGraceStop() {
        let delay = stopGracePeriod
        guard delay > .zero else { return }
        let (previousTask, generation) = state.withLock { state -> (Task<Void, Never>?, UInt64) in
            let prev = state.graceStopTask
            state.stopGraceGeneration &+= 1
            return (prev, state.stopGraceGeneration)
        }
        previousTask?.cancel()

        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self else { return }
            self.finishGraceStop(generation: generation)
        }
        let superseded = state.withLock { state -> Bool in
            guard state.stopGraceGeneration == generation else { return true }
            state.graceStopTask = task
            return false
        }
        if superseded {
            task.cancel()
        }
    }

    private func finishGraceStop(generation: UInt64) {
        let shouldStop = state.withLock { state -> Bool in
            guard state.stopGraceGeneration == generation else { return false }
            state.graceStopTask = nil
            return !(state.isSessionAudioEnabled
                || state.isDirectLiveStreamingActive
                || state.activeClipToken != nil)
        } && !mixer.hasActiveClip

        guard shouldStop else { return }
        backendLifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.backendLifecycleLock.withLock {
                let stillIdle = self.state.withLock { state in
                    state.stopGraceGeneration == generation
                        && !(state.isSessionAudioEnabled
                            || state.isDirectLiveStreamingActive
                            || state.activeClipToken != nil)
                } && !self.mixer.hasActiveClip
                if stillIdle {
                    self.backend.stop()
                }
            }
        }
    }

    #if os(iOS)
    @MainActor
    func makePeerConnectionFactory() -> RTCPeerConnectionFactory {
        let device = WebRTCVoiceProcessingAudioDevice(
            pipeline: self,
            delegateStore: webRTCDelegateStore,
            backend: backend
        )
        return RTCPeerConnectionFactory(
            encoderFactory: nil,
            decoderFactory: nil,
            audioDevice: device
        )
    }

    private func pullWebRTCPlayout(
        actionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        busNumber: Int,
        frameCount: UInt32,
        outputData: UnsafeMutablePointer<AudioBufferList>
    ) -> Bool {
        guard isWebRTCPlayoutActive,
              let getPlayoutData = webRTCDelegateStore.currentPlayoutBlock()
        else {
            return false
        }
        let status = getPlayoutData(
            actionFlags,
            timestamp,
            busNumber,
            frameCount,
            outputData
        )
        let isSilent = (actionFlags.pointee.rawValue & AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue) != 0
        return status == noErr && !isSilent
    }
    #endif
}

/// `RecordedVoicePlayerDriver` backed by the unified `VoiceProcessingAudioPipeline`.
@MainActor
final class VoiceProcessingRecordedVoiceDriver: RecordedVoicePlayerDriver {
    private let pipeline: VoiceProcessingAudioPipeline

    init(pipeline: VoiceProcessingAudioPipeline) {
        self.pipeline = pipeline
    }

    func start(
        url: URL,
        completion: @escaping (RecordedVoicePlayerDriverCompletion) -> Void
    ) throws {
        try pipeline.startRecordedClip(url: url) { result in
            completion(result)
        }
    }

    func startSequence(
        urls: [URL],
        pauseMilliseconds: Int,
        completion: @escaping (RecordedVoicePlayerDriverCompletion) -> Void
    ) throws {
        try pipeline.startRecordedSequence(urls: urls, pauseMilliseconds: pauseMilliseconds) { result in
            completion(result)
        }
    }

    func stop() {
        pipeline.stopRecordedClip()
    }
}

/// Lightweight timer-driven backend used on macOS where iOS `VoiceProcessingIO`
/// hardware is absent. Unit tests inject `ManualVoiceProcessingUnitBackend` for
/// deterministic synchronous frame stepping.
final class SimulatedVoiceProcessingUnitBackend: VoiceProcessingUnitBackend, @unchecked Sendable {
    let sampleRate: Double = 48_000
    private let lock = OSAllocatedUnfairLock()
    private var renderHandler: VoiceProcessingPlayoutRenderHandler?
    private var workerTask: Task<Void, Never>?

    func installRenderHandler(_ handler: @escaping VoiceProcessingPlayoutRenderHandler) {
        lock.withLock {
            renderHandler = handler
        }
    }

    func start() -> Bool {
        lock.withLock {
            guard workerTask == nil else { return true }
            let rate = sampleRate
            workerTask = Task.detached { [weak self] in
                let frameCount = 960 // 20 ms at 48 kHz
                var buffer = [Int16](repeating: 0, count: frameCount)
                while !Task.isCancelled {
                    guard let self else { return }
                    let handler = self.lock.withLock { self.renderHandler }
                    buffer.withUnsafeMutableBufferPointer { ptr in
                        _ = handler?(frameCount, rate, ptr)
                    }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            return true
        }
    }

    func stop() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            let current = workerTask
            workerTask = nil
            return current
        }
        task?.cancel()
    }
}

#if os(iOS)
/// Removes the pipeline's notification observers when it goes away.
private final class AudioSessionObservers: @unchecked Sendable {
    var tokens: [any NSObjectProtocol] = []

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// Thread-safe holder for the active WebRTC `RTCAudioDeviceDelegate`.
final class WebRTCDelegateStore: @unchecked Sendable {
    private struct Entry {
        var deviceID: UInt64?
        weak var delegate: (any RTCAudioDeviceDelegate)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: Entry())
    private var sharedStorage: WebRTCDelegateStore?

    func adopt(from other: WebRTCDelegateStore) {
        sharedStorage = other
    }

    private var target: WebRTCDelegateStore {
        sharedStorage ?? self
    }

    func set(delegate: (any RTCAudioDeviceDelegate)?, for deviceID: UInt64) {
        target.lock.withLock { entry in
            entry.deviceID = deviceID
            entry.delegate = delegate
        }
    }

    func clearIfMatching(deviceID: UInt64) {
        target.lock.withLock { entry in
            guard entry.deviceID == deviceID else { return }
            entry.deviceID = nil
            entry.delegate = nil
        }
    }

    func currentDelegate() -> (any RTCAudioDeviceDelegate)? {
        target.lock.withLock { $0.delegate }
    }

    func currentPlayoutBlock() -> RTCAudioDeviceGetPlayoutDataBlock? {
        currentDelegate()?.getPlayoutData
    }

    func currentRecordBlock() -> RTCAudioDeviceDeliverRecordedDataBlock? {
        currentDelegate()?.deliverRecordedData
    }
}

/// Per-`RTCPeerConnectionFactory` adapter conforming to WebRTC's `RTCAudioDevice`.
///
/// Each factory receives a fresh instance with its own initialization state, while
/// delegating actual `VoiceProcessingIO` playout and recording to the shared
/// `VoiceProcessingAudioPipeline`.
final class WebRTCVoiceProcessingAudioDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
    private struct DeviceState {
        var isInitialized = false
        var isPlayoutInitialized = false
        var isPlaying = false
        var isRecordingInitialized = false
        var isRecording = false
    }

    private let pipeline: VoiceProcessingAudioPipeline
    private let delegateStore: WebRTCDelegateStore
    private let backend: any VoiceProcessingUnitBackend
    private let deviceID: UInt64
    private let state = OSAllocatedUnfairLock(initialState: DeviceState())

    init(
        pipeline: VoiceProcessingAudioPipeline,
        delegateStore: WebRTCDelegateStore,
        backend: any VoiceProcessingUnitBackend
    ) {
        self.pipeline = pipeline
        self.delegateStore = delegateStore
        self.backend = backend
        self.deviceID = pipeline.registerWebRTCDevice()
        super.init()
    }

    var deviceInputSampleRate: Double {
        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        return sessionRate > 0 ? sessionRate : backend.sampleRate
    }

    var inputIOBufferDuration: TimeInterval {
        let duration = AVAudioSession.sharedInstance().ioBufferDuration
        return duration > 0 ? duration : 0.02
    }

    var inputNumberOfChannels: Int { 1 }

    var inputLatency: TimeInterval {
        AVAudioSession.sharedInstance().inputLatency
    }

    var deviceOutputSampleRate: Double {
        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        return sessionRate > 0 ? sessionRate : backend.sampleRate
    }

    var outputIOBufferDuration: TimeInterval {
        let duration = AVAudioSession.sharedInstance().ioBufferDuration
        return duration > 0 ? duration : 0.02
    }

    var outputNumberOfChannels: Int { 1 }

    var outputLatency: TimeInterval {
        AVAudioSession.sharedInstance().outputLatency
    }

    var isInitialized: Bool {
        state.withLock { $0.isInitialized }
    }

    func initialize(with delegate: any RTCAudioDeviceDelegate) -> Bool {
        let initialized = state.withLock { state -> Bool in
            guard !state.isInitialized else { return false }
            state.isInitialized = true
            return true
        }
        guard initialized else { return false }
        delegateStore.set(delegate: delegate, for: deviceID)
        return true
    }

    func terminateDevice() -> Bool {
        state.withLock { state in
            state.isInitialized = false
            state.isPlayoutInitialized = false
            state.isPlaying = false
            state.isRecordingInitialized = false
            state.isRecording = false
        }
        pipeline.unregisterWebRTCDevice(deviceID)
        return true
    }

    var isPlayoutInitialized: Bool {
        state.withLock { $0.isPlayoutInitialized }
    }

    func initializePlayout() -> Bool {
        state.withLock { state in
            guard state.isInitialized else { return false }
            state.isPlayoutInitialized = true
            return true
        }
    }

    var isPlaying: Bool {
        state.withLock { $0.isPlaying }
    }

    func startPlayout() -> Bool {
        let started = state.withLock { state -> Bool in
            guard state.isPlayoutInitialized else { return false }
            state.isPlaying = true
            return true
        }
        guard started else { return false }
        pipeline.setWebRTCPlayoutActive(true, for: deviceID)
        return true
    }

    func stopPlayout() -> Bool {
        state.withLock { state in
            state.isPlaying = false
        }
        pipeline.setWebRTCPlayoutActive(false, for: deviceID)
        return true
    }

    var isRecordingInitialized: Bool {
        state.withLock { $0.isRecordingInitialized }
    }

    func initializeRecording() -> Bool {
        state.withLock { state in
            guard state.isInitialized else { return false }
            state.isRecordingInitialized = true
            return true
        }
    }

    var isRecording: Bool {
        state.withLock { $0.isRecording }
    }

    func startRecording() -> Bool {
        let started = state.withLock { state -> Bool in
            guard state.isRecordingInitialized else { return false }
            state.isRecording = true
            return true
        }
        guard started else { return false }
        pipeline.setWebRTCRecordingActive(true, for: deviceID)
        return true
    }

    func stopRecording() -> Bool {
        state.withLock { state in
            state.isRecording = false
        }
        pipeline.setWebRTCRecordingActive(false, for: deviceID)
        return true
    }
}

/// Concrete iOS `kAudioUnitSubType_VoiceProcessingIO` backend that renders both
/// WebRTC remote audio and local pre-recorded clips through bus 0, and delivers
/// hardware echo-cancelled microphone input from bus 1.
final class CoreAudioVoiceProcessingUnitBackend: VoiceProcessingUnitBackend, @unchecked Sendable {
    typealias InputFilter = @Sendable (Int, UnsafeMutableBufferPointer<Int16>) -> Bool
    typealias WebRTCPlayoutProvider = @Sendable (
        UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        UnsafePointer<AudioTimeStamp>,
        Int,
        UInt32,
        UnsafeMutablePointer<AudioBufferList>
    ) -> Bool

    private struct SendableAudioUnit: @unchecked Sendable {
        let rawValue: AudioUnit
    }

    private let lifecycleLock = NSLock()
    private let lock = OSAllocatedUnfairLock()
    private let delegateStore: WebRTCDelegateStore
    private var audioUnit: SendableAudioUnit?
    private var isUnitRunning = false
    private var configuredSampleRate: Double = 48_000
    private var renderHandler: VoiceProcessingPlayoutRenderHandler?
    private var inputFilter: InputFilter?
    private var webRTCPlayoutProvider: WebRTCPlayoutProvider?
    private let inputSampleCapacity = 4096
    private let inputSampleBuffer: UnsafeMutablePointer<Int16>

    init(delegateStore: WebRTCDelegateStore) {
        self.delegateStore = delegateStore
        self.inputSampleBuffer = UnsafeMutablePointer<Int16>.allocate(capacity: inputSampleCapacity)
        self.inputSampleBuffer.initialize(repeating: 0, count: inputSampleCapacity)
    }

    deinit {
        stop()
        inputSampleBuffer.deinitialize(count: inputSampleCapacity)
        inputSampleBuffer.deallocate()
    }

    var sampleRate: Double {
        lock.withLock {
            let sessionRate = AVAudioSession.sharedInstance().sampleRate
            return sessionRate > 0 ? sessionRate : configuredSampleRate
        }
    }

    func installRenderHandler(_ handler: @escaping VoiceProcessingPlayoutRenderHandler) {
        lock.withLock {
            renderHandler = handler
        }
    }

    func installPipelineInputFilter(_ filter: @escaping InputFilter) {
        lock.withLock {
            inputFilter = filter
        }
    }

    func installWebRTCPlayoutProvider(_ provider: @escaping WebRTCPlayoutProvider) {
        lock.withLock {
            webRTCPlayoutProvider = provider
        }
    }

    private static let audioLogger = Logger(
        subsystem: "com.curves.lumi",
        category: "audio-pipeline"
    )

    func start() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        let alreadyRunning = lock.withLock { isUnitRunning && audioUnit != nil }
        if alreadyRunning {
            return true
        }

        let session = AVAudioSession.sharedInstance()
        let desiredOptions: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
        if session.category != .playAndRecord
            || session.mode != .videoChat
            || !session.categoryOptions.isSuperset(of: desiredOptions)
        {
            do {
                try session.setCategory(
                    .playAndRecord,
                    mode: .videoChat,
                    options: desiredOptions
                )
            } catch {
                Self.audioLogger.error(
                    "vpio setCategory failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        configureDirectionalInput(on: session)
        do {
            try session.setActive(true)
        } catch {
            Self.audioLogger.error(
                "vpio setActive failed: \(error.localizedDescription, privacy: .public)"
            )
        }
        let resolvedRate = session.sampleRate > 0 ? session.sampleRate : 48_000.0

        guard let unit = createAndInitializeAudioUnit(sampleRate: resolvedRate) else {
            return false
        }

        // Publish unit & sample rate under the tiny callback lock BEFORE
        // starting CoreAudio IO — NEVER hold `lock` across AudioOutputUnitStart
        // because CoreAudio callbacks acquire `lock` on the IO thread.
        let boxedUnit = SendableAudioUnit(rawValue: unit)
        let rateChanged = lock.withLock { () -> Bool in
            let changed = abs(resolvedRate - configuredSampleRate) >= 0.5
            configuredSampleRate = resolvedRate
            audioUnit = boxedUnit
            isUnitRunning = true
            return changed
        }

        let startStatus = AudioOutputUnitStart(unit)
        guard startStatus == noErr else {
            Self.audioLogger.error(
                "vpio AudioOutputUnitStart failed: status=\(startStatus, privacy: .public)"
            )
            lock.withLock {
                audioUnit = nil
                isUnitRunning = false
            }
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            return false
        }

        let outputs = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
        let activeInput = session.currentRoute.inputs.first
        let micSource = activeInput?.selectedDataSource?.dataSourceName
            ?? activeInput?.portType.rawValue
            ?? "unknown"
        let polarPattern = activeInput?.selectedDataSource?.selectedPolarPattern?.rawValue ?? "none"
        let modeName = session.mode.rawValue
        let volume = session.outputVolume
        Self.audioLogger.notice(
            "vpio started: mode=\(modeName, privacy: .public) route=\(outputs, privacy: .public) micSource=\(micSource, privacy: .public) polar=\(polarPattern, privacy: .public) sampleRate=\(Int(resolvedRate), privacy: .public) outputVolume=\(volume, format: .fixed(precision: 2), privacy: .public)"
        )

        if rateChanged, let delegate = delegateStore.currentDelegate() {
            delegate.dispatchAsync {
                delegate.notifyAudioInputParametersChange()
                delegate.notifyAudioOutputParametersChange()
            }
        }
        return true
    }

    func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        let unitToDispose: SendableAudioUnit? = lock.withLock {
            guard let unit = audioUnit else { return nil }
            audioUnit = nil
            isUnitRunning = false
            return unit
        }
        guard let unit = unitToDispose?.rawValue else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        if let delegate = delegateStore.currentDelegate() {
            delegate.dispatchAsync {
                delegate.notifyAudioInputInterrupted()
                delegate.notifyAudioOutputInterrupted()
            }
        }
    }

    var needsRestart: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        let (unitBox, configuredRate) = lock.withLock {
            (audioUnit, configuredSampleRate)
        }
        guard let unit = unitBox?.rawValue else { return false }
        var isRunning: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioUnitGetProperty(
            unit,
            kAudioOutputUnitProperty_IsRunning,
            kAudioUnitScope_Global,
            0,
            &isRunning,
            &size
        )
        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        return status != noErr
            || isRunning == 0
            || (sessionRate > 0 && abs(sessionRate - configuredRate) >= 0.5)
    }

    private func configureDirectionalInput(on session: AVAudioSession) {
        try? session.setPreferredInputOrientation(.portrait)

        guard let inputs = session.availableInputs else { return }
        for input in inputs where input.portType == .builtInMic {
            if let dataSources = input.dataSources,
               let frontSource = dataSources.first(where: {
                   $0.orientation == .front
                       || $0.dataSourceName.localizedCaseInsensitiveContains("Front")
               })
            {
                if let patterns = frontSource.supportedPolarPatterns,
                   patterns.contains(.cardioid)
                {
                    try? frontSource.setPreferredPolarPattern(.cardioid)
                }
                try? input.setPreferredDataSource(frontSource)
            }
            try? session.setPreferredInput(input)
            break
        }
    }

    private func createAndInitializeAudioUnit(sampleRate: Double) -> AudioUnit? {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_VoiceProcessingIO,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            Self.audioLogger.error("vpio component not found")
            return nil
        }
        var createdUnit: AudioUnit?
        let createStatus = AudioComponentInstanceNew(component, &createdUnit)
        guard createStatus == noErr, let unit = createdUnit else {
            Self.audioLogger.error("vpio instance creation failed: status=\(createStatus, privacy: .public)")
            return nil
        }

        let inputBus: AudioUnitElement = 1
        let outputBus: AudioUnitElement = 0
        var enableIO: UInt32 = 1
        let enableSize = UInt32(MemoryLayout<UInt32>.size)

        guard AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            inputBus,
            &enableIO,
            enableSize
        ) == noErr,
        AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output,
            outputBus,
            &enableIO,
            enableSize
        ) == noErr else {
            Self.audioLogger.error("vpio EnableIO failed")
            AudioComponentInstanceDispose(unit)
            return nil
        }

        let bytesPerSample: UInt32 = 2
        var streamFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: bytesPerSample,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerSample,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 8 * bytesPerSample,
            mReserved: 0
        )
        let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        guard AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            inputBus,
            &streamFormat,
            formatSize
        ) == noErr,
        AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            outputBus,
            &streamFormat,
            formatSize
        ) == noErr else {
            Self.audioLogger.error("vpio StreamFormat failed")
            AudioComponentInstanceDispose(unit)
            return nil
        }

        var shouldAllocateBuffer: UInt32 = 0
        _ = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_ShouldAllocateBuffer,
            kAudioUnitScope_Output,
            inputBus,
            &shouldAllocateBuffer,
            enableSize
        )

        var renderCallback = AURenderCallbackStruct(
            inputProc: Self.renderPlayoutCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var inputCallback = AURenderCallbackStruct(
            inputProc: Self.deliverInputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        let callbackSize = UInt32(MemoryLayout<AURenderCallbackStruct>.size)

        guard AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            outputBus,
            &renderCallback,
            callbackSize
        ) == noErr,
        AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            inputBus,
            &inputCallback,
            callbackSize
        ) == noErr else {
            Self.audioLogger.error("vpio callback setup failed")
            AudioComponentInstanceDispose(unit)
            return nil
        }

        var enableAGC: UInt32 = 1
        _ = AudioUnitSetProperty(
            unit,
            kAUVoiceIOProperty_VoiceProcessingEnableAGC,
            kAudioUnitScope_Global,
            inputBus,
            &enableAGC,
            enableSize
        )

        let initStatus = AudioUnitInitialize(unit)
        guard initStatus == noErr else {
            Self.audioLogger.error("vpio AudioUnitInitialize failed: status=\(initStatus, privacy: .public)")
            AudioComponentInstanceDispose(unit)
            return nil
        }
        return unit
    }

    private static let renderPlayoutCallback: AURenderCallback = {
        inRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData in
        guard let ioData else { return noErr }
        let backend = Unmanaged<CoreAudioVoiceProcessingUnitBackend>
            .fromOpaque(inRefCon)
            .takeUnretainedValue()
        return backend.handlePlayoutCallback(
            actionFlags: ioActionFlags,
            timestamp: inTimeStamp,
            busNumber: Int(inBusNumber),
            frameCount: inNumberFrames,
            outputData: ioData
        )
    }

    private static let deliverInputCallback: AURenderCallback = {
        inRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ in
        let backend = Unmanaged<CoreAudioVoiceProcessingUnitBackend>
            .fromOpaque(inRefCon)
            .takeUnretainedValue()
        return backend.handleInputCallback(
            actionFlags: ioActionFlags,
            timestamp: inTimeStamp,
            busNumber: inBusNumber,
            frameCount: inNumberFrames
        )
    }

    private func handlePlayoutCallback(
        actionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        busNumber: Int,
        frameCount: UInt32,
        outputData: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        let bufferList = UnsafeMutableAudioBufferListPointer(outputData)
        guard let firstBuffer = bufferList.first,
              let rawData = firstBuffer.mData
        else {
            return noErr
        }

        let (playoutProvider, localHandler, currentRate) = lock.withLock {
            (webRTCPlayoutProvider, renderHandler, configuredSampleRate)
        }

        let webRTCProducedAudio = playoutProvider?(
            actionFlags,
            timestamp,
            busNumber,
            frameCount,
            outputData
        ) ?? false

        let sampleCount = min(
            Int(frameCount),
            Int(firstBuffer.mDataByteSize) / MemoryLayout<Int16>.size
        )
        let samplesPointer = UnsafeMutableBufferPointer(
            start: rawData.assumingMemoryBound(to: Int16.self),
            count: sampleCount
        )

        if !webRTCProducedAudio {
            for index in 0 ..< sampleCount {
                samplesPointer[index] = 0
            }
        }

        let localProducedAudio: Bool
        if let localHandler {
            // Re-use the same mixer path; when WebRTC produced audio, mix additively.
            localProducedAudio = renderLocalWithWebRTCState(
                frameCount: sampleCount,
                sampleRate: currentRate,
                into: samplesPointer,
                webRTCProducedAudio: webRTCProducedAudio,
                fallbackHandler: localHandler
            )
        } else {
            localProducedAudio = false
        }

        if webRTCProducedAudio || localProducedAudio {
            actionFlags.pointee.remove(.unitRenderAction_OutputIsSilence)
        } else {
            actionFlags.pointee.insert(.unitRenderAction_OutputIsSilence)
        }
        return noErr
    }

    private func renderLocalWithWebRTCState(
        frameCount: Int,
        sampleRate: Double,
        into buffer: UnsafeMutableBufferPointer<Int16>,
        webRTCProducedAudio: Bool,
        fallbackHandler: VoiceProcessingPlayoutRenderHandler
    ) -> Bool {
        if !webRTCProducedAudio {
            return fallbackHandler(frameCount, sampleRate, buffer)
        }
        var localScratch = [Int16](repeating: 0, count: frameCount)
        let produced = localScratch.withUnsafeMutableBufferPointer { scratchPtr in
            fallbackHandler(frameCount, sampleRate, scratchPtr)
        }
        if produced {
            for index in 0 ..< frameCount {
                let sum = Int32(buffer[index]) + Int32(localScratch[index])
                buffer[index] = Int16(clamping: sum)
            }
        }
        return produced
    }

    private func handleInputCallback(
        actionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        busNumber: UInt32,
        frameCount: UInt32
    ) -> OSStatus {
        let (unitBox, filter) = lock.withLock { (audioUnit, inputFilter) }
        guard let unit = unitBox?.rawValue, frameCount <= UInt32(inputSampleCapacity) else {
            return noErr
        }

        let byteSize = frameCount * UInt32(MemoryLayout<Int16>.size)
        var bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: byteSize,
                mData: UnsafeMutableRawPointer(inputSampleBuffer)
            )
        )

        let status = AudioUnitRender(
            unit,
            actionFlags,
            timestamp,
            busNumber,
            frameCount,
            &bufferList
        )
        guard status == noErr else { return status }

        let samplesPointer = UnsafeMutableBufferPointer(
            start: inputSampleBuffer,
            count: Int(frameCount)
        )
        let shouldForward = filter?(Int(frameCount), samplesPointer) ?? true
        guard shouldForward,
              let deliverRecordedData = delegateStore.currentRecordBlock()
        else {
            return noErr
        }

        return deliverRecordedData(
            actionFlags,
            timestamp,
            Int(busNumber),
            frameCount,
            &bufferList,
            nil,
            nil
        )
    }
}
#endif
