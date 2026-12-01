import Foundation
import OSLog

/// A clock boundary kept inside Infrastructure so credential lifetime checks
/// remain deterministic without introducing a timeout or safety margin.
protocol OpenAIRealtimeClock: Sendable {
    func now() async -> Date
}

struct OpenAIRealtimeSystemClock: OpenAIRealtimeClock, Sendable {
    func now() async -> Date { Date() }
}

/// Stable failures exposed by the concrete transport.
///
/// Collaborator errors are translated at this boundary. No framework error,
/// token, SDP, or provider payload is retained in a case or its diagnostics.
public enum OpenAIWebRTCTransportError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case expiredClientSecret
    case microphonePermissionDenied
    case audioSessionFailure
    case peerFailure
    case signalingRejected(statusCode: Int)
    case signalingFailure
    case invalidRemoteDescription
    case dataChannelUnavailable
    case transportFailure
    case closed

    public var description: String {
        switch self {
        case .expiredClientSecret:
            return "OpenAI Realtime client secret is expired."
        case .microphonePermissionDenied:
            return "Microphone permission was denied."
        case .audioSessionFailure:
            return "Audio-session setup failed."
        case .peerFailure:
            return "WebRTC peer setup failed."
        case .signalingRejected(let statusCode):
            return "SDP signaling was rejected (HTTP \(statusCode))."
        case .signalingFailure:
            return "SDP signaling failed."
        case .invalidRemoteDescription:
            return "WebRTC remote description was rejected."
        case .dataChannelUnavailable:
            return "WebRTC data channel is unavailable."
        case .transportFailure:
            return "Realtime transport failed."
        case .closed:
            return "Realtime transport is closed."
        }
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["reason": description], displayStyle: .enum)
    }
}

/// Concrete startup lifecycle for one fresh OpenAI Realtime WebRTC transport.
///
/// The peer/media, audio, permission, clock, and signaling boundaries are
/// injected so macOS tests never need a microphone, network, or credential.
/// Provider data-channel events are decoded inside this actor and exposed as a
/// stable stream. Framework and raw provider payloads never leave
/// Infrastructure.
actor OpenAIWebRTCTransport: OpenAIRealtimeTransport {
    private static let diagnostics = Logger(
        subsystem: "com.curves.lumi",
        category: "realtime-barge-in"
    )

    private enum Lifecycle {
        case idle
        case connecting
        case connected
        case closed
    }

    private let clock: any OpenAIRealtimeClock
    private let permission: any OpenAIRealtimeMicrophonePermissionClient
    private let audioSession: any OpenAIRealtimeAudioSessionController
    private let peerDriver: any OpenAIRealtimePeerDriver
    private let signaling: any OpenAIRealtimeSDPSignaling
    private let bargeInDetector: any OpenAIRealtimeBargeInDetecting

    private let eventStream: AsyncStream<OpenAIRealtimeProviderEvent>
    private let eventContinuation: AsyncStream<OpenAIRealtimeProviderEvent>.Continuation

    // One-off Realtime cost-telemetry milestone: usage counters are decoded
    // and published independently of the provider-event stream above so the
    // existing event mapping and its exhaustive switches never change.
    private let usageStream: AsyncStream<OpenAIRealtimeResponseUsage>
    private let usageContinuation: AsyncStream<OpenAIRealtimeResponseUsage>.Continuation

    private var generation: UInt64 = 0
    private var lifecycle = Lifecycle.idle
    private var audioCleanupRequired = false
    private var conversationMediaEnabled = false
    private var activationInProgress = false
    private var pendingActivationEvents: [OpenAIRealtimeProviderEvent] = []
    private var peerWasStarted = false
    private var sessionCreatedHandled = false
    private var eventConsumerTask: Task<Void, Never>?
    private var nextOperationID: UInt64 = 0
    private var activeOperationID: UInt64?
    private var cancelActiveOperation: (@Sendable () -> Void)?
    private var assistantOutputIsActive = false
    private(set) var responseGenerationIsActive = false
    private var inputTurnDisposition = InputTurnDisposition.none
    private var inputSpeechHasStopped = false
    private var committedInputItemID: String?
    private(set) var processedProviderEventCount = 0
    private var bargeInCandidateGeneration: UInt64 = 0
    private var bargeInCandidateTask: Task<Void, Never>?

    private enum InputTurnDisposition {
        case none
        case candidate
        case accepted
        case rejected
    }

    internal init(
        clock: any OpenAIRealtimeClock,
        permission: any OpenAIRealtimeMicrophonePermissionClient,
        audioSession: any OpenAIRealtimeAudioSessionController,
        peerDriver: any OpenAIRealtimePeerDriver,
        signaling: any OpenAIRealtimeSDPSignaling,
        bargeInDetector: any OpenAIRealtimeBargeInDetecting
    ) {
        self.clock = clock
        self.permission = permission
        self.audioSession = audioSession
        self.peerDriver = peerDriver
        self.signaling = signaling
        self.bargeInDetector = bargeInDetector

        let stream = AsyncStream<OpenAIRealtimeProviderEvent>.makeStream(
            of: OpenAIRealtimeProviderEvent.self,
            bufferingPolicy: .unbounded
        )
        self.eventStream = stream.stream
        self.eventContinuation = stream.continuation

        let usageStreamAndContinuation = AsyncStream<OpenAIRealtimeResponseUsage>.makeStream(
            of: OpenAIRealtimeResponseUsage.self,
            bufferingPolicy: .unbounded
        )
        self.usageStream = usageStreamAndContinuation.stream
        self.usageContinuation = usageStreamAndContinuation.continuation
    }

    /// Starts this transport with the approved permission/media/signaling
    /// ordering. The connection purpose is captured by the generation-bound
    /// provider handshake consumer after startup completes.
    func connect(
        clientSecret: OpenAIRealtimeClientSecret,
        configuration: OpenAIRealtimeConfiguration,
        purpose: OpenAIRealtimeConnectionPurpose,
        enablesWeeklySummaryTool: Bool = false
    ) async throws {
        try await connect(
            clientSecret: clientSecret,
            configuration: configuration,
            purpose: purpose,
            enablesWeeklySummaryTool: enablesWeeklySummaryTool,
            enablesVisitorEnrollmentTools: false,
            enablesMemberMemoryTool: false
        )
    }

    func connect(
        clientSecret: OpenAIRealtimeClientSecret,
        configuration: OpenAIRealtimeConfiguration,
        purpose: OpenAIRealtimeConnectionPurpose,
        enablesWeeklySummaryTool: Bool,
        enablesVisitorEnrollmentTools: Bool
    ) async throws {
        try await connect(
            clientSecret: clientSecret,
            configuration: configuration,
            purpose: purpose,
            enablesWeeklySummaryTool: enablesWeeklySummaryTool,
            enablesVisitorEnrollmentTools: enablesVisitorEnrollmentTools,
            enablesMemberMemoryTool: false
        )
    }

    func connect(
        clientSecret: OpenAIRealtimeClientSecret,
        configuration: OpenAIRealtimeConfiguration,
        purpose: OpenAIRealtimeConnectionPurpose,
        enablesWeeklySummaryTool: Bool,
        enablesVisitorEnrollmentTools: Bool,
        enablesMemberMemoryTool: Bool
    ) async throws {
        guard lifecycle != .closed else { throw OpenAIWebRTCTransportError.closed }
        guard lifecycle == .idle else {
            throw OpenAIWebRTCTransportError.transportFailure
        }

        generation &+= 1
        let acceptedGeneration = generation
        lifecycle = .connecting
        let startsWithLocalGreeting = configuration.usesExternalGreeting
            && (purpose == .initial || purpose == .standby)

        do {
            try await validateCredential(
                clientSecret,
                generation: acceptedGeneration
            )

            if purpose == .standby {
                try await awaitCancellable {
                    await self.audioSession.prepareForStandby()
                }
                try ensureActive(acceptedGeneration)
            } else {
                try await awaitCancellable {
                    try await self.permission.authorize()
                }
                try ensureActive(acceptedGeneration)

                // Record the attempt before awaiting so cancellation cannot
                // leave an activated backend untracked between return and the
                // next generation check. The audio controller makes
                // deactivation idempotent when activation itself fails.
                audioCleanupRequired = true
                try await awaitCancellable {
                    try await self.audioSession.activate()
                }
                try ensureActive(acceptedGeneration)
            }

            // Mark the peer as started before preparation so a partial driver
            // setup is always closed on failure or cancellation. A local
            // opening keeps the microphone track disabled until playback has
            // finished; reconnects are already past the opening.
            peerWasStarted = true
            try await awaitCancellable {
                try await self.peerDriver.prepare(
                    mediaEnabled: purpose != .standby && !startsWithLocalGreeting
                )
            }
            try ensureActive(acceptedGeneration)
            conversationMediaEnabled = purpose != .standby && !startsWithLocalGreeting

            let offer = try await awaitCancellable {
                try await self.peerDriver.createLocalOffer()
            }
            try ensureActive(acceptedGeneration)

            // This is intentionally the last check before signaling. No
            // arbitrary expiry margin, timer, retry, or timeout is applied.
            try await validateCredential(
                clientSecret,
                generation: acceptedGeneration
            )

            let answer = try await awaitCancellable {
                try await self.signaling.exchange(
                    offerSDP: offer,
                    clientSecret: clientSecret
                )
            }
            try ensureActive(acceptedGeneration)

            try await awaitCancellable {
                try await self.peerDriver.setRemoteAnswer(answer)
            }
            try ensureActive(acceptedGeneration)

            sessionCreatedHandled = false
            let peerEvents = try await awaitCancellable {
                await self.peerDriver.eventUpdates()
            }
            try ensureActive(acceptedGeneration)
            startPeerEventConsumer(
                peerEvents,
                generation: acceptedGeneration,
                configuration: configuration,
                purpose: purpose,
                enablesWeeklySummaryTool: enablesWeeklySummaryTool,
                enablesVisitorEnrollmentTools: enablesVisitorEnrollmentTools,
                enablesMemberMemoryTool: enablesMemberMemoryTool
            )
            lifecycle = .connected
        } catch {
            await abortStartup(generation: acceptedGeneration)
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            throw map(error)
        }
    }

    /// Returns the decoded provider-event stream for this transport.
    func eventUpdates() async -> AsyncStream<OpenAIRealtimeProviderEvent> {
        eventStream
    }

    /// Returns the per-response usage stream for this transport.
    ///
    /// One-off Realtime cost-telemetry milestone only — see the usage
    /// counters wired up in `consume(_:generation:configuration:purpose:...)`.
    func usageUpdates() async -> AsyncStream<OpenAIRealtimeResponseUsage> {
        usageStream
    }

    /// Promotes a negotiated standby connection into the active conversation.
    /// Permission, manual WebRTC audio, final session capabilities, and the
    /// one initial greeting are all committed here as one generation-owned
    /// operation.
    func activate(
        configuration: OpenAIRealtimeConfiguration,
        enablesWeeklySummaryTool: Bool,
        enablesVisitorEnrollmentTools: Bool
    ) async throws {
        try await activate(
            configuration: configuration,
            enablesWeeklySummaryTool: enablesWeeklySummaryTool,
            enablesVisitorEnrollmentTools: enablesVisitorEnrollmentTools,
            enablesMemberMemoryTool: false
        )
    }

    func activate(
        configuration: OpenAIRealtimeConfiguration,
        enablesWeeklySummaryTool: Bool,
        enablesVisitorEnrollmentTools: Bool,
        enablesMemberMemoryTool: Bool
    ) async throws {
        guard lifecycle != .closed else { throw OpenAIWebRTCTransportError.closed }
        guard lifecycle == .connected, sessionCreatedHandled, !conversationMediaEnabled else {
            throw OpenAIWebRTCTransportError.transportFailure
        }

        let acceptedGeneration = generation
        activationInProgress = true
        pendingActivationEvents.removeAll()
        do {
            try await awaitCancellable {
                try await self.permission.authorize()
            }
            try ensureActive(acceptedGeneration)

            // Track the attempted activation before awaiting so cleanup can
            // always balance a partially activated audio session. Provider
            // input remains inert until the final session update and greeting
            // have both been sent.
            audioCleanupRequired = true
            try await awaitCancellable {
                try await self.audioSession.activate()
            }
            try ensureActive(acceptedGeneration)

            let update = try OpenAIRealtimeWireEncoder.sessionUpdate(
                for: configuration,
                enablesWeeklySummaryTool: enablesWeeklySummaryTool,
                enablesVisitorEnrollmentTools: enablesVisitorEnrollmentTools,
                enablesMemberMemoryTool: enablesMemberMemoryTool
            )
            try await awaitCancellable {
                try await self.peerDriver.send(update)
            }
            try ensureActive(acceptedGeneration)

            if !configuration.usesExternalGreeting {
                try await awaitCancellable {
                    try await self.peerDriver.setMediaEnabled(true)
                }
                try ensureActive(acceptedGeneration)

                let greeting = try OpenAIRealtimeWireEncoder.responseCreate()
                try await awaitCancellable {
                    try await self.peerDriver.send(greeting)
                }
                try ensureActive(acceptedGeneration)
                conversationMediaEnabled = true
            } else {
                conversationMediaEnabled = false
            }
            activationInProgress = false
            await replayPendingActivationEvents(generation: acceptedGeneration)
        } catch {
            activationInProgress = false
            pendingActivationEvents.removeAll()
            await close()
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            throw map(error)
        }
    }

    /// Opens or closes the conversation media gate after a local greeting.
    /// The transport remains connected while the gate is closed, so the local
    /// player can use the already configured audio route without feeding its
    /// output back as microphone input.
    func setConversationMediaEnabled(_ enabled: Bool) async throws {
        guard lifecycle != .closed else { throw OpenAIWebRTCTransportError.closed }
        guard lifecycle == .connected, sessionCreatedHandled else {
            throw OpenAIWebRTCTransportError.dataChannelUnavailable
        }

        let acceptedGeneration = generation
        do {
            try await awaitCancellable {
                try await self.peerDriver.setMediaEnabled(enabled)
            }
            try ensureActive(acceptedGeneration)
            conversationMediaEnabled = enabled
            if !enabled {
                assistantOutputIsActive = false
                await bargeInDetector.assistantOutputEnded()
                cancelBargeInCandidate()
                inputTurnDisposition = .none
                inputSpeechHasStopped = false
                committedInputItemID = nil
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            throw map(error)
        }
    }

    /// Closes startup resources at most once and finishes the stable stream.
    func close() async {
        guard lifecycle != .closed else { return }
        lifecycle = .closed
        generation &+= 1
        let cancel = cancelActiveOperation
        activeOperationID = nil
        cancelActiveOperation = nil
        cancel?()
        eventConsumerTask?.cancel()
        eventConsumerTask = nil
        cancelBargeInCandidate()
        await bargeInDetector.assistantOutputEnded()
        await cleanupStartedResources()
        eventContinuation.finish()
        usageContinuation.finish()
    }

    func send(_ data: Data) async throws {
        guard lifecycle != .closed else { throw OpenAIWebRTCTransportError.closed }
        guard lifecycle == .connected, sessionCreatedHandled, conversationMediaEnabled else {
            throw OpenAIWebRTCTransportError.dataChannelUnavailable
        }

        let acceptedGeneration = generation
        do {
            try await awaitCancellable {
                try await self.peerDriver.send(data)
            }
            try ensureActive(acceptedGeneration)
        } catch {
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            throw map(error)
        }
    }

    private func startPeerEventConsumer(
        _ peerEvents: AsyncStream<Data>,
        generation acceptedGeneration: UInt64,
        configuration: OpenAIRealtimeConfiguration,
        purpose: OpenAIRealtimeConnectionPurpose,
        enablesWeeklySummaryTool: Bool,
        enablesVisitorEnrollmentTools: Bool,
        enablesMemberMemoryTool: Bool
    ) {
        let task = Task { [weak self] in
            var iterator = peerEvents.makeAsyncIterator()
            while let data = await iterator.next() {
                guard let self else { return }
                await self.consume(
                    data,
                    generation: acceptedGeneration,
                    configuration: configuration,
                    purpose: purpose,
                    enablesWeeklySummaryTool: enablesWeeklySummaryTool,
                    enablesVisitorEnrollmentTools: enablesVisitorEnrollmentTools,
                    enablesMemberMemoryTool: enablesMemberMemoryTool
                )
            }

            guard let self else { return }
            await self.peerEventsFinished(generation: acceptedGeneration)
        }
        eventConsumerTask = task
    }

    private func consume(
        _ data: Data,
        generation acceptedGeneration: UInt64,
        configuration: OpenAIRealtimeConfiguration,
        purpose: OpenAIRealtimeConnectionPurpose,
        enablesWeeklySummaryTool: Bool,
        enablesVisitorEnrollmentTools: Bool,
        enablesMemberMemoryTool: Bool
    ) async {
        guard isGenerationActive(acceptedGeneration), !Task.isCancelled else {
            return
        }
        processedProviderEventCount &+= 1

        // Decoded independently of the event mapping below: a missing or
        // malformed usage payload must never affect the existing status
        // handling, and this never yields anything but integer counts.
        if let usage = OpenAIRealtimeWireDecoder.responseUsage(from: data) {
            usageContinuation.yield(usage)
        }

        guard let event = OpenAIRealtimeWireDecoder.decode(data) else {
            return
        }

        guard event == .sessionCreated else {
            await consumeSessionEvent(event, generation: acceptedGeneration)
            return
        }

        guard !sessionCreatedHandled else { return }

        do {
            let update = try OpenAIRealtimeWireEncoder.sessionUpdate(
                for: configuration,
                enablesWeeklySummaryTool: enablesWeeklySummaryTool,
                enablesVisitorEnrollmentTools: enablesVisitorEnrollmentTools,
                enablesMemberMemoryTool: enablesMemberMemoryTool
            )
            try await awaitCancellable {
                try await self.peerDriver.send(update)
            }
            try ensureActive(acceptedGeneration)

            if purpose == .initial, !configuration.usesExternalGreeting {
                let greeting = try OpenAIRealtimeWireEncoder.responseCreate()
                try await awaitCancellable {
                    try await self.peerDriver.send(greeting)
                }
                try ensureActive(acceptedGeneration)
            }

            sessionCreatedHandled = true
            eventContinuation.yield(.sessionCreated)
        } catch {
            await failHandshake(generation: acceptedGeneration)
        }
    }

    private func consumeSessionEvent(
        _ event: OpenAIRealtimeProviderEvent,
        generation acceptedGeneration: UInt64
    ) async {
        // A standby peer may receive provider events while it waits for
        // identity promotion. Keep those events out of turn state and rely on
        // the peer/audio controls to keep media itself disabled.
        guard sessionCreatedHandled else { return }
        if activationInProgress {
            switch event {
            case .responseStarted, .responseCompleted, .responseFailed,
                 .outputAudioStarted, .outputAudioStopped, .outputAudioCleared,
                 .error:
                pendingActivationEvents.append(event)
            default:
                break
            }
            return
        }
        guard conversationMediaEnabled else { return }

        switch event {
        case .responseStarted:
            Self.diagnostics.notice("provider response-started")
            responseGenerationIsActive = true

        case .responseCompleted:
            Self.diagnostics.notice("provider response-completed")
            responseGenerationIsActive = false
            await settleInputTurnIfPossible(generation: acceptedGeneration)

        case .responseFailed:
            Self.diagnostics.notice("provider response-failed")
            responseGenerationIsActive = false
            eventContinuation.yield(event)

        case .outputAudioStarted:
            Self.diagnostics.notice(
                "provider output-started input-accepted=\(self.inputTurnDisposition == .accepted)"
            )
            guard inputTurnDisposition != .accepted else {
                do {
                    try await peerDriver.send(
                        OpenAIRealtimeWireEncoder.outputAudioBufferClear()
                    )
                    try ensureActive(acceptedGeneration)
                    Self.diagnostics.notice("action output-clear reason=late-output")
                } catch {
                    await failHandshake(generation: acceptedGeneration)
                }
                return
            }
            assistantOutputIsActive = true
            await bargeInDetector.assistantOutputStarted()
            eventContinuation.yield(event)

        case .outputAudioStopped, .outputAudioCleared:
            Self.diagnostics.notice("provider output-ended")
            assistantOutputIsActive = false
            await bargeInDetector.assistantOutputEnded()
            if inputTurnDisposition == .candidate {
                rejectPendingCandidate()
            }
            eventContinuation.yield(event)

        case .inputAudioSpeechStarted:
            Self.diagnostics.notice(
                "provider speech-started output-active=\(self.assistantOutputIsActive) response-active=\(self.responseGenerationIsActive)"
            )
            await beginInputTurn(generation: acceptedGeneration)

        case .inputAudioSpeechStopped:
            Self.diagnostics.notice("provider speech-stopped")
            await finishInputSpeech(generation: acceptedGeneration)

        case .inputAudioCommitted(let itemID):
            Self.diagnostics.notice("provider input-committed")
            committedInputItemID = itemID
            await settleInputTurnIfPossible(generation: acceptedGeneration)

        default:
            eventContinuation.yield(event)
        }
    }

    private func beginInputTurn(generation acceptedGeneration: UInt64) async {
        guard inputTurnDisposition == .none else { return }

        cancelBargeInCandidate()
        inputSpeechHasStopped = false
        committedInputItemID = nil

        guard assistantOutputIsActive else {
            inputTurnDisposition = .accepted
            Self.diagnostics.notice("input accepted reason=no-active-output")
            if responseGenerationIsActive {
                do {
                    try await peerDriver.send(
                        OpenAIRealtimeWireEncoder.responseCancel()
                    )
                    try ensureActive(acceptedGeneration)
                    Self.diagnostics.notice("action response-cancel reason=pre-playout-speech")
                } catch {
                    await failHandshake(generation: acceptedGeneration)
                    return
                }
            }
            eventContinuation.yield(.inputAudioSpeechStarted)
            return
        }

        inputTurnDisposition = .candidate
        Self.diagnostics.notice("input candidate reason=active-output")
        bargeInCandidateGeneration &+= 1
        let acceptedCandidateGeneration = bargeInCandidateGeneration
        bargeInCandidateTask = Task { [weak self] in
            guard let self else { return }
            let confirmed = await self.bargeInDetector.confirmInterruption()
            guard !Task.isCancelled else { return }
            await self.resolveBargeInCandidate(
                confirmed: confirmed,
                candidateGeneration: acceptedCandidateGeneration,
                transportGeneration: acceptedGeneration
            )
        }
    }

    private func resolveBargeInCandidate(
        confirmed: Bool,
        candidateGeneration: UInt64,
        transportGeneration acceptedGeneration: UInt64
    ) async {
        guard isGenerationActive(acceptedGeneration),
              candidateGeneration == bargeInCandidateGeneration,
              inputTurnDisposition == .candidate,
              !inputSpeechHasStopped else {
            return
        }
        bargeInCandidateTask = nil

        guard confirmed else {
            Self.diagnostics.notice("input rejected reason=echo-policy")
            inputTurnDisposition = .rejected
            return
        }

        do {
            if responseGenerationIsActive {
                try await peerDriver.send(OpenAIRealtimeWireEncoder.responseCancel())
                try ensureActive(acceptedGeneration)
                Self.diagnostics.notice("action response-cancel reason=confirmed-barge-in")
            }
            try await peerDriver.send(OpenAIRealtimeWireEncoder.outputAudioBufferClear())
            try ensureActive(acceptedGeneration)
            Self.diagnostics.notice("action output-clear reason=confirmed-barge-in")
        } catch {
            await failHandshake(generation: acceptedGeneration)
            return
        }

        inputTurnDisposition = .accepted
        Self.diagnostics.notice("input accepted reason=confirmed-barge-in")
        assistantOutputIsActive = false
        await bargeInDetector.assistantOutputEnded()
        eventContinuation.yield(.inputAudioSpeechStarted)
    }

    private func finishInputSpeech(generation acceptedGeneration: UInt64) async {
        inputSpeechHasStopped = true
        switch inputTurnDisposition {
        case .accepted:
            eventContinuation.yield(.inputAudioSpeechStopped)
        case .candidate:
            rejectPendingCandidate()
            await bargeInDetector.rejectedInputEnded()
        case .rejected:
            await bargeInDetector.rejectedInputEnded()
        case .none:
            return
        }
        await settleInputTurnIfPossible(generation: acceptedGeneration)
    }

    private func rejectPendingCandidate() {
        bargeInCandidateGeneration &+= 1
        bargeInCandidateTask?.cancel()
        bargeInCandidateTask = nil
        inputTurnDisposition = .rejected
    }

    private func settleInputTurnIfPossible(
        generation acceptedGeneration: UInt64
    ) async {
        guard inputSpeechHasStopped, let itemID = committedInputItemID else {
            return
        }

        let data: Data
        do {
            switch inputTurnDisposition {
            case .accepted:
                guard !responseGenerationIsActive else { return }
                data = try OpenAIRealtimeWireEncoder.responseCreate()
                Self.diagnostics.notice("action response-create reason=accepted-input")
            case .rejected:
                data = try OpenAIRealtimeWireEncoder.conversationItemDelete(
                    itemID: itemID
                )
                Self.diagnostics.notice("action input-delete reason=rejected-echo")
            case .candidate, .none:
                return
            }
            try await peerDriver.send(data)
            try ensureActive(acceptedGeneration)
        } catch {
            await failHandshake(generation: acceptedGeneration)
            return
        }

        inputTurnDisposition = .none
        inputSpeechHasStopped = false
        committedInputItemID = nil
    }

    private func cancelBargeInCandidate() {
        bargeInCandidateGeneration &+= 1
        bargeInCandidateTask?.cancel()
        bargeInCandidateTask = nil
    }

    private func replayPendingActivationEvents(
        generation acceptedGeneration: UInt64
    ) async {
        let events = pendingActivationEvents
        pendingActivationEvents.removeAll()
        for event in events {
            await consumeSessionEvent(event, generation: acceptedGeneration)
        }
    }

    private func peerEventsFinished(generation acceptedGeneration: UInt64) async {
        guard isGenerationActive(acceptedGeneration) else { return }
        lifecycle = .closed
        generation &+= 1
        eventConsumerTask = nil
        cancelBargeInCandidate()
        await bargeInDetector.assistantOutputEnded()
        await cleanupStartedResources()
        eventContinuation.finish()
        usageContinuation.finish()
    }

    private func failHandshake(generation acceptedGeneration: UInt64) async {
        guard isGenerationActive(acceptedGeneration) else { return }
        lifecycle = .closed
        generation &+= 1
        eventConsumerTask = nil
        cancelBargeInCandidate()
        await bargeInDetector.assistantOutputEnded()
        await cleanupStartedResources()
        eventContinuation.yield(.error)
        eventContinuation.finish()
        usageContinuation.finish()
    }

    private func isGenerationActive(_ acceptedGeneration: UInt64) -> Bool {
        lifecycle != .closed && acceptedGeneration == generation
    }

    private func validateCredential(
        _ clientSecret: OpenAIRealtimeClientSecret,
        generation acceptedGeneration: UInt64
    ) async throws {
        try ensureActive(acceptedGeneration)
        let now = try await awaitCancellable { await self.clock.now() }
        try ensureActive(acceptedGeneration)
        guard clientSecret.expiresAt > now else {
            throw OpenAIWebRTCTransportError.expiredClientSecret
        }
    }

    private func ensureActive(_ acceptedGeneration: UInt64) throws {
        try Task.checkCancellation()
        guard lifecycle != .closed, acceptedGeneration == generation else {
            throw CancellationError()
        }
    }

    /// Runs one collaborator operation in a child task, retaining a
    /// generation-safe cancellation hook so close() can cancel a blocking
    /// permission, media, signaling, or handshake-send operation.
    private func awaitCancellable<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let child = Task { try await operation() }
        nextOperationID &+= 1
        let operationID = nextOperationID
        activeOperationID = operationID
        cancelActiveOperation = { child.cancel() }
        defer {
            if activeOperationID == operationID {
                activeOperationID = nil
                cancelActiveOperation = nil
            }
        }
        return try await withTaskCancellationHandler(operation: {
            let value = try await child.value
            try Task.checkCancellation()
            return value
        }, onCancel: {
            child.cancel()
        })
    }

    private func abortStartup(generation acceptedGeneration: UInt64) async {
        guard acceptedGeneration == generation else { return }
        lifecycle = .closed
        generation &+= 1
        let cancel = cancelActiveOperation
        activeOperationID = nil
        cancelActiveOperation = nil
        cancel?()
        eventConsumerTask?.cancel()
        eventConsumerTask = nil
        await cleanupStartedResources()
        eventContinuation.finish()
        usageContinuation.finish()
    }

    private func cleanupStartedResources() async {
        activationInProgress = false
        pendingActivationEvents.removeAll()
        if peerWasStarted {
            peerWasStarted = false
            await peerDriver.close()
        }
        conversationMediaEnabled = false
        if audioCleanupRequired {
            audioCleanupRequired = false
            await audioSession.deactivate()
        }
    }

    private func map(_ error: any Error) -> OpenAIWebRTCTransportError {
        if let transportError = error as? OpenAIWebRTCTransportError {
            return transportError
        }
        if error is OpenAIRealtimeMicrophonePermissionError {
            return .microphonePermissionDenied
        }
        if error is OpenAIRealtimeAudioSessionError {
            return .audioSessionFailure
        }
        if let peerError = error as? OpenAIRealtimePeerDriverError {
            switch peerError {
            case .invalidRemoteDescription:
                return .invalidRemoteDescription
            case .dataChannelUnavailable:
                return .dataChannelUnavailable
            default:
                return .peerFailure
            }
        }
        if let signalingError = error as? OpenAIRealtimeSDPSignalingError {
            switch signalingError {
            case .httpStatus(let statusCode):
                return .signalingRejected(statusCode: statusCode)
            default:
                return .signalingFailure
            }
        }
        return .transportFailure
    }
}

/// Creates a fresh concrete transport and fresh media collaborators each
/// time. The injected builder is internal so macOS tests can construct a
/// deterministic factory without pretending to have iOS audio hardware.
public struct OpenAIWebRTCTransportFactory: OpenAIRealtimeTransportFactory {
    private let builder: @Sendable () async -> any OpenAIRealtimeTransport

    internal init(
        _ builder: @escaping @Sendable () async -> any OpenAIRealtimeTransport
    ) {
        self.builder = builder
    }

    #if os(iOS)
    /// Production iOS composition. Every invocation creates new collaborators
    /// and a new actor; no process-wide transport singleton is used.
    @available(iOS 17.0, *)
    public init(
        audioPipeline: VoiceProcessingAudioPipeline = VoiceProcessingAudioPipeline()
    ) {
        self.builder = {
            let peer = await MainActor.run {
                OpenAIRealtimeWebRTCPeerDriver(
                    factory: audioPipeline.makePeerConnectionFactory()
                )
            }
            let bargeInDetector = OpenAIRealtimeAdaptiveBargeInDetector(
                levelSource: peer
            )
            return OpenAIWebRTCTransport(
                clock: OpenAIRealtimeSystemClock(),
                permission: OpenAIRealtimeMicrophonePermission(),
                audioSession: OpenAIRealtimeAudioSession(
                    audioPipeline: audioPipeline
                ),
                peerDriver: peer,
                signaling: OpenAIRealtimeSDPSignalingClient(),
                bargeInDetector: bargeInDetector
            )
        }
    }
    #endif

    public func makeTransport() async -> any OpenAIRealtimeTransport {
        await builder()
    }
}
