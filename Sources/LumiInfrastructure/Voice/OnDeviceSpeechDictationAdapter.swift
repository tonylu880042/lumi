import Foundation
import LumiApplication
#if os(iOS) && canImport(Speech) && canImport(AVFoundation)
import AVFoundation
import Speech
#endif

/// Strictly on-device `zh-TW` speech-to-text adapter powered by iOS 26+
/// `SpeechAnalyzer` + `SpeechTranscriber` + `AssetInventory`.
/// Never falls back to cloud dictation so raw member audio never leaves the iPad.
public actor OnDeviceSpeechDictationAdapter: SpeechDictationPort {
    private let localeIdentifier: String
    private let maxListenDuration: Duration

    #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
    private var audioEngine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var autoStopTask: Task<Void, Never>?
    private var activeContinuation: AsyncStream<SpeechDictationEvent>.Continuation?
    private var finalizedTranscript = ""
    private var latestTranscript = ""
    private var nextSessionID: UInt64 = 0
    private var latestRequestedSessionID: UInt64?
    private var activeSessionID: UInt64?
    #endif

    public init(
        localeIdentifier: String = "zh-TW",
        maxListenDuration: Duration = .seconds(8)
    ) {
        self.localeIdentifier = localeIdentifier
        self.maxListenDuration = maxListenDuration
    }

    public func availability() async -> SpeechDictationAvailability {
        #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
        let speechStatus: SpeechPermissionStatus
        switch SFSpeechRecognizer.authorizationStatus() {
        case .notDetermined: speechStatus = .notDetermined
        case .authorized: speechStatus = .authorized
        case .denied: speechStatus = .denied
        case .restricted: speechStatus = .restricted
        @unknown default: speechStatus = .notDetermined
        }

        let micStatus: MicrophonePermissionStatus
        switch AVAudioApplication.shared.recordPermission {
        case .undetermined: micStatus = .notDetermined
        case .granted: micStatus = .authorized
        case .denied: micStatus = .denied
        @unknown default: micStatus = .notDetermined
        }

        let assetStatus = await currentAssetStatus()
        return SpeechDictationAvailability(
            speechPermission: speechStatus,
            microphonePermission: micStatus,
            supportsOnDeviceRecognition: assetStatus == .installed,
            assetStatus: assetStatus
        )
        #else
        return SpeechDictationAvailability(
            speechPermission: .notDetermined,
            microphonePermission: .notDetermined,
            supportsOnDeviceRecognition: false,
            assetStatus: .unsupported
        )
        #endif
    }

    public func downloadModel(
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: localeIdentifier)
        ) else {
            throw SpeechDictationFailure.onDeviceUnavailable
        }

        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            preset: .progressiveTranscription
        )
        let status = await AssetInventory.status(forModules: [transcriber])
        if status == .installed {
            onProgress(1.0)
            return
        }
        guard status != .unsupported else {
            throw SpeechDictationFailure.onDeviceUnavailable
        }

        try? await AssetInventory.reserve(locale: resolvedLocale)
        guard let request = try await AssetInventory.assetInstallationRequest(
            supporting: [transcriber]
        ) else {
            let refreshed = await AssetInventory.status(forModules: [transcriber])
            if refreshed == .installed {
                onProgress(1.0)
                return
            }
            throw SpeechDictationFailure.onDeviceUnavailable
        }

        let progress = request.progress
        let progressTask = Task {
            while !Task.isCancelled {
                onProgress(min(1.0, max(0.0, progress.fractionCompleted)))
                do {
                    try await Task.sleep(for: .milliseconds(200))
                } catch {
                    return
                }
            }
        }
        defer { progressTask.cancel() }

        do {
            try await request.downloadAndInstall()
            onProgress(1.0)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SpeechDictationFailure.failed
        }
        #else
        throw SpeechDictationFailure.onDeviceUnavailable
        #endif
    }

    public func startListening() async throws -> AsyncStream<SpeechDictationEvent> {
        try await startListeningSession().stream
    }

    public func startListeningSession() async throws -> (id: UInt64, stream: AsyncStream<SpeechDictationEvent>) {
        #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
        nextSessionID &+= 1
        let sessionID = nextSessionID
        latestRequestedSessionID = sessionID

        await stopActiveSession()
        guard latestRequestedSessionID == sessionID else {
            throw CancellationError()
        }

        let speechStatus = await Self.requestSpeechAuthorization()
        guard latestRequestedSessionID == sessionID else {
            throw CancellationError()
        }
        guard speechStatus == .authorized else {
            throw SpeechDictationFailure.permissionDenied
        }
        let micGranted = await AVAudioApplication.requestRecordPermission()
        guard latestRequestedSessionID == sessionID else {
            throw CancellationError()
        }
        guard micGranted else {
            throw SpeechDictationFailure.permissionDenied
        }

        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: localeIdentifier)
        ) else {
            throw SpeechDictationFailure.onDeviceUnavailable
        }
        guard latestRequestedSessionID == sessionID else {
            throw CancellationError()
        }

        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            preset: .progressiveTranscription
        )
        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        guard latestRequestedSessionID == sessionID else {
            throw CancellationError()
        }
        guard assetStatus == .installed else {
            throw SpeechDictationFailure.onDeviceUnavailable
        }

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.duckOthers, .defaultToSpeaker]
            )
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            throw SpeechDictationFailure.audioUnavailable
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: inputFormat
        ) ?? inputFormat
        guard latestRequestedSessionID == sessionID else {
            try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            throw CancellationError()
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            try await analyzer.prepareToAnalyze(in: targetFormat)
        } catch {
            if latestRequestedSessionID == sessionID {
                try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            }
            throw SpeechDictationFailure.onDeviceUnavailable
        }
        guard latestRequestedSessionID == sessionID else {
            await analyzer.cancelAndFinishNow()
            throw CancellationError()
        }

        let eventPair = AsyncStream<SpeechDictationEvent>.makeStream(
            of: SpeechDictationEvent.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let inputPair = AsyncStream<AnalyzerInput>.makeStream(
            of: AnalyzerInput.self,
            bufferingPolicy: .unbounded
        )
        activeSessionID = sessionID
        activeContinuation = eventPair.continuation
        inputContinuation = inputPair.continuation
        finalizedTranscript = ""
        latestTranscript = ""
        self.analyzer = analyzer

        Self.installConvertedTap(
            on: inputNode,
            inputFormat: inputFormat,
            targetFormat: targetFormat,
            continuation: inputPair.continuation
        )

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            inputPair.continuation.finish()
            await analyzer.cancelAndFinishNow()
            if activeSessionID == sessionID {
                activeSessionID = nil
                activeContinuation = nil
                inputContinuation = nil
                self.analyzer = nil
                try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            }
            throw SpeechDictationFailure.audioUnavailable
        }
        guard latestRequestedSessionID == sessionID, activeSessionID == sessionID else {
            engine.stop()
            inputNode.removeTap(onBus: 0)
            inputPair.continuation.finish()
            await analyzer.cancelAndFinishNow()
            throw CancellationError()
        }
        audioEngine = engine

        do {
            try await analyzer.start(inputSequence: inputPair.stream)
        } catch {
            cleanupResourcesOnly(sessionID: sessionID)
            await analyzer.cancelAndFinishNow()
            finishStream(event: .failed(.onDeviceUnavailable), sessionID: sessionID)
            throw SpeechDictationFailure.onDeviceUnavailable
        }

        guard latestRequestedSessionID == sessionID, activeSessionID == sessionID else {
            await analyzer.cancelAndFinishNow()
            throw CancellationError()
        }

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    let segmentText = String(result.text.characters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let isFinal = result.isFinal
                    await self?.handleTranscriberSegment(segmentText, isFinal: isFinal, sessionID: sessionID)
                }
                await self?.finishWithCurrentTranscript(sessionID: sessionID)
            } catch is CancellationError {
                return
            } catch {
                await self?.finishWithErrorOrTranscript(sessionID: sessionID)
            }
        }

        let duration = maxListenDuration
        autoStopTask = Task { [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            await self?.stopListening(sessionID: sessionID)
        }

        eventPair.continuation.onTermination = { @Sendable [weak self] _ in
            Task { [weak self] in
                await self?.cleanupResourcesOnly(sessionID: sessionID)
            }
        }

        return (sessionID, eventPair.stream)
        #else
        throw SpeechDictationFailure.onDeviceUnavailable
        #endif
    }

    public func stopListening() async {
        #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
        await stopActiveSession()
        #endif
    }

    public func stopListening(sessionID: UInt64) async {
        #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
        guard activeSessionID == sessionID else { return }
        await stopActiveSession()
        #endif
    }

    #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
    private func stopActiveSession() async {
        guard let sessionID = activeSessionID else { return }
        autoStopTask?.cancel()
        autoStopTask = nil

        cleanupAudioEngine()
        inputContinuation?.finish()
        inputContinuation = nil

        let currentAnalyzer = analyzer
        analyzer = nil
        if let currentAnalyzer {
            try? await currentAnalyzer.finalizeAndFinishThroughEndOfInput()
        }

        if let task = resultsTask {
            resultsTask = nil
            await task.value
        }

        finishWithCurrentTranscript(sessionID: sessionID)
        if activeSessionID == nil {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func currentAssetStatus() async -> SpeechAssetStatus {
        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: localeIdentifier)
        ) else {
            return .unsupported
        }
        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            preset: .progressiveTranscription
        )
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return .installed
        case .downloading: return .downloading
        case .supported: return .notInstalled
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }

    private func handleTranscriberSegment(_ text: String, isFinal: Bool, sessionID: UInt64) {
        guard activeSessionID == sessionID, activeContinuation != nil else { return }
        if isFinal {
            if !text.isEmpty {
                finalizedTranscript += text
            }
            latestTranscript = finalizedTranscript
        } else {
            latestTranscript = finalizedTranscript + text
        }
        let trimmed = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            activeContinuation?.yield(.partial(trimmed))
        }
    }

    private func finishWithCurrentTranscript(sessionID: UInt64) {
        guard activeSessionID == sessionID else { return }
        let trimmed = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let continuation = activeContinuation else {
            activeSessionID = nil
            return
        }
        activeContinuation = nil
        activeSessionID = nil
        if !trimmed.isEmpty {
            continuation.yield(.final(trimmed))
        }
        continuation.finish()
        finalizedTranscript = ""
        latestTranscript = ""
    }

    private func finishWithErrorOrTranscript(sessionID: UInt64) {
        guard activeSessionID == sessionID else { return }
        let trimmed = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            finishWithCurrentTranscript(sessionID: sessionID)
        } else {
            finishStream(event: .failed(.failed), sessionID: sessionID)
        }
    }

    private func cleanupResourcesOnly(sessionID: UInt64) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        autoStopTask?.cancel()
        autoStopTask = nil
        cleanupAudioEngine()
        inputContinuation?.finish()
        inputContinuation = nil
        resultsTask?.cancel()
        resultsTask = nil
        let currentAnalyzer = analyzer
        analyzer = nil
        if let currentAnalyzer {
            Task { await currentAnalyzer.cancelAndFinishNow() }
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func cleanupAudioEngine() {
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
    }

    private func finishStream(event: SpeechDictationEvent, sessionID: UInt64) {
        guard activeSessionID == sessionID else { return }
        guard let continuation = activeContinuation else {
            activeSessionID = nil
            return
        }
        activeContinuation = nil
        activeSessionID = nil
        continuation.yield(event)
        continuation.finish()
        finalizedTranscript = ""
        latestTranscript = ""
    }

    private nonisolated static func installConvertedTap(
        on inputNode: AVAudioInputNode,
        inputFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) {
        inputNode.removeTap(onBus: 0)
        let needsConversion = inputFormat != targetFormat
        let converter = needsConversion
            ? AVAudioConverter(from: inputFormat, to: targetFormat)
            : nil

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { buffer, _ in
            if let converter {
                let ratio = targetFormat.sampleRate / max(1, inputFormat.sampleRate)
                let frameCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 16)
                guard let converted = AVAudioPCMBuffer(
                    pcmFormat: targetFormat,
                    frameCapacity: frameCapacity
                ) else { return }
                var provided = false
                var error: NSError?
                converter.convert(to: converted, error: &error) { _, outStatus in
                    if provided {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    provided = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                if error == nil, converted.frameLength > 0 {
                    continuation.yield(AnalyzerInput(buffer: converted))
                }
            } else {
                continuation.yield(AnalyzerInput(buffer: buffer))
            }
        }
    }

    private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }
    #endif
}
