import Foundation
import LumiApplication
#if os(iOS) && canImport(Speech) && canImport(AVFoundation)
import AVFoundation
import Speech
#endif

/// Strictly on-device `zh-TW` speech-to-text adapter for L2 turn-based Q&A.
/// Never falls back to cloud dictation so raw member audio never leaves the iPad.
public actor OnDeviceSpeechDictationAdapter: SpeechDictationPort {
    private let localeIdentifier: String
    private let maxListenDuration: Duration

    #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var autoStopTask: Task<Void, Never>?
    private var activeContinuation: AsyncStream<SpeechDictationEvent>.Continuation?
    private var latestTranscript = ""
    #endif

    public init(
        localeIdentifier: String = "zh-TW",
        maxListenDuration: Duration = .seconds(8)
    ) {
        self.localeIdentifier = localeIdentifier
        self.maxListenDuration = maxListenDuration
    }

    public func startListening() async throws -> AsyncStream<SpeechDictationEvent> {
        #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
        await stopListening()

        let speechStatus = await Self.requestSpeechAuthorization()
        guard speechStatus == .authorized else {
            throw SpeechDictationFailure.permissionDenied
        }
        let micGranted = await Self.requestMicrophoneAuthorization()
        guard micGranted else {
            throw SpeechDictationFailure.permissionDenied
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition
        else {
            throw SpeechDictationFailure.onDeviceUnavailable
        }

        let pair = AsyncStream<SpeechDictationEvent>.makeStream(
            of: SpeechDictationEvent.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        activeContinuation = pair.continuation
        latestTranscript = ""

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.duckOthers, .defaultToSpeaker]
            )
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            finishStream(event: .failed(.audioUnavailable))
            throw SpeechDictationFailure.audioUnavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        recognitionRequest = request

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
            request?.append(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            finishStream(event: .failed(.audioUnavailable))
            throw SpeechDictationFailure.audioUnavailable
        }
        audioEngine = engine

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let hasError = error != nil
            Task { [weak self] in
                await self?.handleRecognitionCallback(
                    transcript: transcript,
                    isFinal: isFinal,
                    hasError: hasError
                )
            }
        }

        let duration = maxListenDuration
        autoStopTask = Task { [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            await self?.stopListening()
        }

        pair.continuation.onTermination = { @Sendable [weak self] _ in
            Task { [weak self] in
                await self?.cleanupResourcesOnly()
            }
        }

        return pair.stream
        #else
        throw SpeechDictationFailure.onDeviceUnavailable
        #endif
    }

    public func stopListening() async {
        #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
        autoStopTask?.cancel()
        autoStopTask = nil

        let finalTranscript = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        cleanupAudioEngine()
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        let task = recognitionTask
        recognitionTask = nil
        task?.cancel()

        if let continuation = activeContinuation {
            activeContinuation = nil
            if !finalTranscript.isEmpty {
                continuation.yield(.final(finalTranscript))
            }
            continuation.finish()
        }
        latestTranscript = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    #if os(iOS) && canImport(Speech) && canImport(AVFoundation)
    private func handleRecognitionCallback(
        transcript: String?,
        isFinal: Bool,
        hasError: Bool
    ) {
        if let transcript {
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                latestTranscript = trimmed
                if isFinal {
                    let finalText = trimmed
                    cleanupResourcesOnly()
                    finishStream(event: .final(finalText))
                    return
                } else {
                    activeContinuation?.yield(.partial(trimmed))
                }
            }
        }
        if hasError {
            let fallback = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            cleanupResourcesOnly()
            if !fallback.isEmpty {
                finishStream(event: .final(fallback))
            } else {
                finishStream(event: .failed(.failed))
            }
        }
    }

    private func cleanupResourcesOnly() {
        autoStopTask?.cancel()
        autoStopTask = nil
        cleanupAudioEngine()
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func cleanupAudioEngine() {
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
    }

    private func finishStream(event: SpeechDictationEvent) {
        guard let continuation = activeContinuation else { return }
        activeContinuation = nil
        continuation.yield(event)
        continuation.finish()
        latestTranscript = ""
    }

    private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private static func requestMicrophoneAuthorization() async -> Bool {
        if #available(iOS 17.0, *) {
            return await AVAudioApplication.requestRecordPermission()
        } else {
            return await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }
    #endif
}
