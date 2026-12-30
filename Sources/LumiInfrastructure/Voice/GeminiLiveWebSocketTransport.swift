import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LumiApplication
import OSLog

/// Semantic transport events emitted by one Gemini Live WebSocket session.
enum GeminiLiveTransportEvent: Equatable, Sendable {
    case ready
    case assistantOutputStarted
    case assistantOutputEnded
    case assistantInterrupted
    case userSpeechStarted
    case userSpeechEnded
    case turnCompletedWithoutAudio
    case toolCall(VoiceToolCall, functionName: String)
    case failure
}

enum GeminiLiveTransportError: Error, Equatable, Sendable {
    case invalidEndpoint
    case microphonePermissionDenied
    case connectionFailed
    case sendFailed
    case closed
}

protocol GeminiLiveTransportFactory: Sendable {
    func makeTransport() async -> any GeminiLiveTransport
}

protocol GeminiLiveTransport: Sendable {
    func connect(
        token: GeminiLiveEphemeralToken,
        configuration: GeminiLiveConfiguration,
        enablesWeeklySummaryTool: Bool,
        enablesVisitorEnrollmentTools: Bool,
        enablesMemberMemoryTool: Bool
    ) async throws
    func setMicrophoneEnabled(_ enabled: Bool) async
    func sendToolResult(_ result: VoiceToolResult, functionName: String) async throws
    func sendClientPrompt(_ text: String) async throws
    func eventUpdates() async -> AsyncStream<GeminiLiveTransportEvent>
    func close() async
}

/// Concrete `URLSessionWebSocketTask` transport for Gemini 3.8 Live using
/// ephemeral tokens and Lumi's unified `VoiceProcessingAudioPipeline`.
struct GeminiLiveWebSocketTransportFactory: GeminiLiveTransportFactory {
    private let audioPipeline: VoiceProcessingAudioPipeline

    public init(audioPipeline: VoiceProcessingAudioPipeline) {
        self.audioPipeline = audioPipeline
    }

    func makeTransport() async -> any GeminiLiveTransport {
        #if os(iOS)
        return URLSessionGeminiLiveTransport(
            audioPipeline: audioPipeline,
            permission: OpenAIRealtimeMicrophonePermission()
        )
        #else
        return URLSessionGeminiLiveTransport(
            audioPipeline: audioPipeline,
            permission: AlwaysGrantedMicrophonePermission()
        )
        #endif
    }
}

private struct AlwaysGrantedMicrophonePermission: OpenAIRealtimeMicrophonePermissionClient {
    func authorize() async throws(OpenAIRealtimeMicrophonePermissionError) {}
}

/// Pure client-side silence gate keeping a small pre-roll buffer before speech
/// and a trailing hangover window so idle store silence is not streamed to the
/// billable Gemini Live WebSocket.
struct GeminiLiveAudioSendGate: Sendable {
    let speechThresholdRMS: Double
    let preRollFrameCount: Int
    let hangoverFrameCount: Int

    private var preRoll: [Data] = []
    private var isOpen = false
    private var trailingSilenceFrames = 0
    private(set) var gatedSilenceFrameCount = 0

    init(
        speechThresholdRMS: Double = VoiceAcousticTelemetryTracker.defaultSpeechThresholdRMS,
        preRollFrameCount: Int = 3,
        hangoverFrameCount: Int = 15
    ) {
        self.speechThresholdRMS = speechThresholdRMS
        self.preRollFrameCount = max(0, preRollFrameCount)
        self.hangoverFrameCount = max(0, hangoverFrameCount)
    }

    mutating func process(_ frame: Data, rms: Double) -> [Data] {
        if rms > speechThresholdRMS {
            trailingSilenceFrames = 0
            if !isOpen {
                isOpen = true
                var frames = preRoll
                preRoll.removeAll(keepingCapacity: true)
                frames.append(frame)
                return frames
            }
            return [frame]
        }

        if isOpen {
            trailingSilenceFrames += 1
            if trailingSilenceFrames <= hangoverFrameCount {
                return [frame]
            }
            isOpen = false
            trailingSilenceFrames = 0
        }

        gatedSilenceFrameCount += 1
        if preRollFrameCount > 0 {
            if preRoll.count == preRollFrameCount {
                preRoll.removeFirst()
            }
            preRoll.append(frame)
        }
        return []
    }

    mutating func reset() {
        preRoll.removeAll(keepingCapacity: true)
        isOpen = false
        trailingSilenceFrames = 0
    }
}

actor URLSessionGeminiLiveTransport: GeminiLiveTransport {
    private static let logger = Logger(
        subsystem: "com.curves.lumi",
        category: "gemini-live-transport"
    )
    private static let constrainedWebSocketBaseURL =
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained"

    /// Slight boost on Gemini 3.8 Live 24 kHz PCM16 output to match `-13.0 LUFS`
    /// calibrated Leda clips inside the shared `.videoChat` VoiceProcessingIO bus.
    private static let liveOutputGain: Double = 1.15

    private let audioPipeline: VoiceProcessingAudioPipeline
    private let permission: any OpenAIRealtimeMicrophonePermissionClient
    private let session: URLSession

    private let stream: AsyncStream<GeminiLiveTransportEvent>
    private let continuation: AsyncStream<GeminiLiveTransportEvent>.Continuation

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var isClosed = false
    private var setupCompleted = false
    private var isMicrophoneEnabled = false
    private var suppressesAudioDuringAssistantOutput = false
    private var assistantOutputIsActive = false
    private var turnCompletePendingDrain = false
    private var hasEmittedUserSpeechStarted = false
    private var hasEmittedUserSpeechEnded = false
    private var consecutiveSpeechFrames = 0
    private var consecutiveSilenceFrames = 0
    private var audioSendGate = GeminiLiveAudioSendGate(
        speechThresholdRMS: VoiceAcousticTelemetryTracker.defaultSpeechThresholdRMS,
        preRollFrameCount: 3,
        hangoverFrameCount: URLSessionGeminiLiveTransport.speechOffsetFrameCount
    )
    private var acousticTelemetry = VoiceAcousticTelemetryTracker()

    private static let speechOnsetFrameCount = 3   // ~120 ms of sustained speech
    private static let speechOffsetFrameCount = 15 // ~600 ms of post-speech silence

    init(
        audioPipeline: VoiceProcessingAudioPipeline,
        permission: any OpenAIRealtimeMicrophonePermissionClient,
        session: URLSession = .shared
    ) {
        self.audioPipeline = audioPipeline
        self.permission = permission
        self.session = session
        let pair = AsyncStream<GeminiLiveTransportEvent>.makeStream(
            of: GeminiLiveTransportEvent.self,
            bufferingPolicy: .unbounded
        )
        self.stream = pair.stream
        self.continuation = pair.continuation
    }

    func connect(
        token: GeminiLiveEphemeralToken,
        configuration: GeminiLiveConfiguration,
        enablesWeeklySummaryTool: Bool,
        enablesVisitorEnrollmentTools: Bool,
        enablesMemberMemoryTool: Bool
    ) async throws {
        guard !isClosed else { throw GeminiLiveTransportError.closed }

        do {
            try await permission.authorize()
        } catch {
            throw GeminiLiveTransportError.microphonePermissionDenied
        }
        try Task.checkCancellation()

        guard var components = URLComponents(string: Self.constrainedWebSocketBaseURL) else {
            throw GeminiLiveTransportError.invalidEndpoint
        }
        components.queryItems = [
            URLQueryItem(name: "access_token", value: token.value),
        ]
        guard let url = components.url else {
            throw GeminiLiveTransportError.invalidEndpoint
        }

        let setupData = try GeminiLiveWireEncoder.setupMessage(
            configuration: configuration,
            enablesWeeklySummaryTool: enablesWeeklySummaryTool,
            enablesVisitorEnrollmentTools: enablesVisitorEnrollmentTools,
            enablesMemberMemoryTool: enablesMemberMemoryTool
        )
        suppressesAudioDuringAssistantOutput =
            configuration.interactionPolicy == .enrollmentOnly

        audioPipeline.setDirectLiveStreamingActive(true)
        audioPipeline.setLivePlayoutDrainedHandler { [weak self] in
            Task { [weak self] in
                await self?.handlePlayoutDrained()
            }
        }

        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        do {
            let setupText = String(decoding: setupData, as: UTF8.self)
            try await task.send(.string(setupText))
        } catch {
            await close()
            throw GeminiLiveTransportError.connectionFailed
        }

        receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task)
        }
    }

    func setMicrophoneEnabled(_ enabled: Bool) async {
        guard !isClosed else { return }
        isMicrophoneEnabled = enabled
        Self.logger.notice("mic state: enabled=\(enabled, privacy: .public)")
        if enabled {
            audioPipeline.setLiveMicrophoneInputEnabled(true) { [weak self] pcm16kChunk in
                Task { [weak self] in
                    await self?.sendAudioChunk(pcm16kChunk)
                }
            }
        } else {
            resetUserSpeechTracking()
            audioPipeline.setLiveMicrophoneInputEnabled(false, handler: nil)
        }
    }

    func sendToolResult(_ result: VoiceToolResult, functionName: String) async throws {
        guard !isClosed, let task = webSocketTask else {
            throw GeminiLiveTransportError.closed
        }
        let data = try GeminiLiveWireEncoder.toolResponse(
            for: result,
            functionName: functionName
        )
        let text = String(decoding: data, as: UTF8.self)
        do {
            try await task.send(.string(text))
        } catch {
            throw GeminiLiveTransportError.sendFailed
        }
    }

    func sendClientPrompt(_ text: String) async throws {
        guard !isClosed, let task = webSocketTask else {
            throw GeminiLiveTransportError.closed
        }
        let data = try GeminiLiveWireEncoder.clientContentPrompt(text)
        let jsonText = String(decoding: data, as: UTF8.self)
        do {
            try await task.send(.string(jsonText))
        } catch {
            throw GeminiLiveTransportError.sendFailed
        }
    }

    func eventUpdates() async -> AsyncStream<GeminiLiveTransportEvent> {
        stream
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        if acousticTelemetry.hasSamples {
            let line = acousticTelemetry.snapshot().formattedLogLine
            let gated = audioSendGate.gatedSilenceFrameCount
            Self.logger.notice("\(line, privacy: .public) gatedSilenceFrames=\(gated, privacy: .public)")
        }
        isMicrophoneEnabled = false
        resetUserSpeechTracking()
        receiveTask?.cancel()
        receiveTask = nil
        audioPipeline.setLiveMicrophoneInputEnabled(false, handler: nil)
        audioPipeline.setLivePlayoutDrainedHandler(nil)
        audioPipeline.clearLivePlayout()
        audioPipeline.setDirectLiveStreamingActive(false)
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        continuation.finish()
    }

    private func sendAudioChunk(_ pcm16kChunk: Data) async {
        guard isMicrophoneEnabled, !isClosed, setupCompleted, let task = webSocketTask else { return }
        let rms = VoiceAcousticTelemetryTracker.computeRMS(pcm16kChunk)
        if suppressesAudioDuringAssistantOutput, assistantOutputIsActive {
            acousticTelemetry.recordSuppressedFrame(rms: rms)
            return
        }
        if !assistantOutputIsActive {
            acousticTelemetry.recordListeningFrame(rms: rms)
            if rms > VoiceAcousticTelemetryTracker.defaultSpeechThresholdRMS {
                consecutiveSilenceFrames = 0
                if !hasEmittedUserSpeechStarted {
                    consecutiveSpeechFrames += 1
                    if consecutiveSpeechFrames >= Self.speechOnsetFrameCount {
                        hasEmittedUserSpeechStarted = true
                        hasEmittedUserSpeechEnded = false
                        acousticTelemetry.recordSpeechStarted()
                        continuation.yield(.userSpeechStarted)
                    }
                }
            } else {
                consecutiveSpeechFrames = 0
                if hasEmittedUserSpeechStarted, !hasEmittedUserSpeechEnded {
                    consecutiveSilenceFrames += 1
                    if consecutiveSilenceFrames >= Self.speechOffsetFrameCount {
                        hasEmittedUserSpeechEnded = true
                        acousticTelemetry.recordSpeechEnded()
                        continuation.yield(.userSpeechEnded)
                        if let endData = try? GeminiLiveWireEncoder.audioStreamEnd() {
                            let endText = String(decoding: endData, as: UTF8.self)
                            try? await task.send(.string(endText))
                        }
                    }
                }
            }
        }
        let framesToSend = audioSendGate.process(pcm16kChunk, rms: rms)
        for frame in framesToSend {
            guard let encoded = try? GeminiLiveWireEncoder.realtimeAudioInput(frame) else {
                continue
            }
            let text = String(decoding: encoded, as: UTF8.self)
            try? await task.send(.string(text))
        }
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask) async {
        while !isClosed, !Task.isCancelled {
            do {
                let message = try await task.receive()
                let payloadData: Data
                switch message {
                case .data(let data):
                    payloadData = data
                case .string(let text):
                    payloadData = Data(text.utf8)
                @unknown default:
                    continue
                }
                handleServerPayload(payloadData)
            } catch {
                if !isClosed {
                    Self.logger.error("gemini websocket receive ended")
                    continuation.yield(.failure)
                    await close()
                }
                return
            }
        }
    }

    private func handleServerPayload(_ data: Data) {
        guard !isClosed else { return }
        let events = GeminiLiveWireDecoder.decode(data)
        for event in events {
            switch event {
            case .setupComplete:
                if !setupCompleted {
                    setupCompleted = true
                    continuation.yield(.ready)
                }

            case .audioChunk(let pcm24kData):
                turnCompletePendingDrain = false
                resetUserSpeechTracking()
                audioPipeline.enqueueLivePlayoutPCM24k(
                    pcm24kData,
                    gain: Self.liveOutputGain
                )
                if !assistantOutputIsActive {
                    assistantOutputIsActive = true
                    continuation.yield(.assistantOutputStarted)
                }

            case .interrupted:
                audioPipeline.clearLivePlayout()
                turnCompletePendingDrain = false
                hasEmittedUserSpeechStarted = true
                hasEmittedUserSpeechEnded = false
                consecutiveSpeechFrames = 0
                consecutiveSilenceFrames = 0
                acousticTelemetry.recordInterrupted()
                if assistantOutputIsActive {
                    assistantOutputIsActive = false
                    Self.logger.notice("gemini interrupted active assistant output")
                    continuation.yield(.assistantInterrupted)
                }

            case .turnComplete:
                if assistantOutputIsActive {
                    if audioPipeline.hasQueuedLivePlayout {
                        turnCompletePendingDrain = true
                    } else {
                        assistantOutputIsActive = false
                        turnCompletePendingDrain = false
                        continuation.yield(.assistantOutputEnded)
                    }
                } else if hasEmittedUserSpeechStarted {
                    resetUserSpeechTracking()
                    acousticTelemetry.recordSilentTurn()
                    continuation.yield(.turnCompletedWithoutAudio)
                }

            case .toolCall(let call, let functionName):
                continuation.yield(.toolCall(call, functionName: functionName))

            case .goAway:
                Self.logger.notice("gemini websocket received goAway")
                continuation.yield(.failure)
            }
        }
    }

    private func handlePlayoutDrained() {
        guard !isClosed, assistantOutputIsActive, turnCompletePendingDrain else { return }
        assistantOutputIsActive = false
        turnCompletePendingDrain = false
        continuation.yield(.assistantOutputEnded)
    }

    private func resetUserSpeechTracking() {
        hasEmittedUserSpeechStarted = false
        hasEmittedUserSpeechEnded = false
        consecutiveSpeechFrames = 0
        consecutiveSilenceFrames = 0
        audioSendGate.reset()
    }
}
