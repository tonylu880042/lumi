import Foundation
import LumiApplication
import OSLog

/// Start and lifecycle failures owned by the Gemini Live adapter.
public enum GeminiLiveAdapterError: Error, Equatable, Sendable {
    case startInProgress
    case alreadyActive
    case startTimedOut
    case connectionEndedBeforeReady
    case recordedGreetingUnavailable
    case toolTransportUnavailable
    case toolResultSendFailed
}

/// Provider-independent `VoiceSessionPort` & `VoiceToolCallPort` backed by
/// Gemini 3.8 Live (`models/gemini-3.8-live`, voice `Leda`) with Scheme B
/// 0-ms decoupled local pre-recorded weekly greeting playback.
public actor GeminiLiveAdapter: VoiceSessionPort, VoiceToolCallPort {
    private static let logger = Logger(
        subsystem: "com.curves.lumi",
        category: "gemini-live"
    )

    private enum Phase {
        case idle
        case starting
        case active
    }

    private enum ConversationTurnPhase {
        case speaking
        case listening
        case thinking
    }

    private let baseConfiguration: GeminiLiveConfiguration
    private let tokenSource: any GeminiLiveEphemeralTokenSource
    private let transportFactory: any GeminiLiveTransportFactory
    private let audioPipeline: VoiceProcessingAudioPipeline?
    private let supportsWeeklySummaryTool: Bool
    private let supportsVisitorEnrollmentTools: Bool
    private let supportsMemberMemoryTool: Bool
    private let recordedGreeting: (any RecordedGreetingPlayer)?
    private let personalizedVoiceCache: PersonalizedGreetingVoiceCache?
    private let thinkingRecoveryTimeout: Duration
    private let postEnrollmentPlaybackTimeout: Duration
    private let now: @Sendable () -> Date

    private var phase: Phase = .idle
    private var turnPhase: ConversationTurnPhase = .speaking
    private var generation: UInt64 = 0
    private var currentTransport: (any GeminiLiveTransport)?
    private var connectionTask: Task<Void, Never>?
    private var localGreetingTask: Task<Void, Never>?
    private var closingTask: Task<Void, Never>?
    private var thinkingRecoveryTask: Task<Void, Never>?
    private var initialSilenceTask: Task<Void, Never>?
    private var maxDurationTask: Task<Void, Never>?
    private var postEnrollmentCloseTask: Task<Void, Never>?
    private var prewarmedTokenTask: Task<GeminiLiveEphemeralToken, any Error>?
    private var prewarmedToken: GeminiLiveEphemeralToken?

    private var transportReady = false
    private var localGreetingCompleted = false
    /// The visitor's recorded opening did not play: nothing in it was heard.
    private var localGreetingFailed = false
    private var microphoneEnabledAfterGreeting = false
    private var isMicrophoneCurrentlyEnabled = false
    private var microphoneMutedForEnrollmentPrompt = false
    private var oneWayLocalOnly = false
    private enum FarewellPhase { case precedingSpeech, waitingForAudio, playing }
    private var farewellPhase: FarewellPhase?
    private var liveConnectionQuietlyClosed = false
    private var assistantOutputIsActive = false
    private var sessionHasTrackableCalendarDirectives = false
    private var lastPlayedCalendarDirectives: Set<CalendarDirectivePlaybackKind>?
    private var backgroundConnectionFailed = false
    private var backgroundAuthRequired = false
    private var acceptedUserTurnForClosing = false
    private var conversationClosingActive = false
    private var conversationEndSent = false

    private var weeklySummaryToolEnabled = false
    private var visitorEnrollmentToolsEnabled = false
    private var memberMemoryToolEnabled = false
    private var conversationClosingToolEnabled = false
    private var pendingToolNamesByCallID: [String: String] = [:]

    private var startContinuation: AsyncThrowingStream<Void, any Error>.Continuation?
    private var nextSubscriberID: UInt64 = 0
    private var subscribers: [UInt64: AsyncStream<VoiceSessionEvent>.Continuation] = [:]
    private var nextToolSubscriberID: UInt64 = 0
    private var toolSubscribers: [UInt64: AsyncStream<VoiceToolCall>.Continuation] = [:]

    public init(
        configuration: GeminiLiveConfiguration = GeminiLiveConfiguration(),
        tokenSource: any GeminiLiveEphemeralTokenSource,
        audioPipeline: VoiceProcessingAudioPipeline,
        enablesWeeklySummaryTool: Bool = false,
        enablesVisitorEnrollmentTools: Bool = false,
        enablesMemberMemoryTool: Bool = false,
        recordedGreeting: (any RecordedGreetingPlayer)? = nil,
        personalizedVoiceCache: PersonalizedGreetingVoiceCache? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            configuration: configuration,
            tokenSource: tokenSource,
            transportFactory: GeminiLiveWebSocketTransportFactory(audioPipeline: audioPipeline),
            audioPipeline: audioPipeline,
            enablesWeeklySummaryTool: enablesWeeklySummaryTool,
            enablesVisitorEnrollmentTools: enablesVisitorEnrollmentTools,
            enablesMemberMemoryTool: enablesMemberMemoryTool,
            recordedGreeting: recordedGreeting,
            personalizedVoiceCache: personalizedVoiceCache,
            now: now
        )
    }

    init(
        configuration: GeminiLiveConfiguration = GeminiLiveConfiguration(),
        tokenSource: any GeminiLiveEphemeralTokenSource,
        transportFactory: any GeminiLiveTransportFactory,
        audioPipeline: VoiceProcessingAudioPipeline? = nil,
        enablesWeeklySummaryTool: Bool = false,
        enablesVisitorEnrollmentTools: Bool = false,
        enablesMemberMemoryTool: Bool = false,
        recordedGreeting: (any RecordedGreetingPlayer)? = nil,
        personalizedVoiceCache: PersonalizedGreetingVoiceCache? = nil,
        thinkingRecoveryTimeout: Duration = .seconds(4),
        postEnrollmentPlaybackTimeout: Duration = .seconds(12),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.baseConfiguration = configuration
        self.tokenSource = tokenSource
        self.transportFactory = transportFactory
        self.audioPipeline = audioPipeline
        self.supportsWeeklySummaryTool = enablesWeeklySummaryTool
        self.supportsVisitorEnrollmentTools = enablesVisitorEnrollmentTools
        self.supportsMemberMemoryTool = enablesMemberMemoryTool
        self.recordedGreeting = recordedGreeting
        self.personalizedVoiceCache = personalizedVoiceCache
        self.thinkingRecoveryTimeout = thinkingRecoveryTimeout
        self.postEnrollmentPlaybackTimeout = postEnrollmentPlaybackTimeout
        self.now = now
    }

    public func start(context: VoiceContext) async throws {
        try await start(
            context: context,
            direction: .general,
            memberAddress: nil,
            memoryContext: nil
        )
    }

    public func start(
        context: VoiceContext,
        direction: VoiceConversationDirection
    ) async throws {
        try await start(
            context: context,
            direction: direction,
            memberAddress: nil,
            memoryContext: nil
        )
    }

    public func start(
        context: VoiceContext,
        direction: VoiceConversationDirection,
        memberAddress: VoiceMemberAddress?
    ) async throws {
        try await start(
            context: context,
            direction: direction,
            memberAddress: memberAddress,
            memoryContext: nil
        )
    }

    public func start(
        context: VoiceContext,
        direction: VoiceConversationDirection,
        memberAddress: VoiceMemberAddress?,
        memoryContext: VoiceMemberMemoryContext?
    ) async throws {
        switch phase {
        case .starting:
            throw GeminiLiveAdapterError.startInProgress
        case .active:
            throw GeminiLiveAdapterError.alreadyActive
        case .idle:
            break
        }

        let effectiveMemory = memoryContext?.effective(at: now())
        let calendarDirectives = effectiveMemory?.calendarDirectives ?? .none
        let allowsVisitorEnrollment = supportsVisitorEnrollmentTools
            && context == .visitor
            && !calendarDirectives.isTrialDay
            && !calendarDirectives.isSilentMode
        let localOpening = selectLocalOpening(
            context: context,
            memoryContext: effectiveMemory,
            enablesVisitorEnrollment: allowsVisitorEnrollment
        )
        if baseConfiguration.usesExternalGreeting, recordedGreeting == nil {
            throw GeminiLiveAdapterError.recordedGreetingUnavailable
        }

        generation &+= 1
        let acceptedGeneration = generation
        resetSessionFlags()
        sessionHasTrackableCalendarDirectives = calendarDirectives.hasTrackableMemberDirectives

        // Silent subtitle mode ([暫停語音]): mute all audio playback and avoid
        // opening any live voice connection, completing cleanly for UI subtitles.
        if calendarDirectives.isSilentMode {
            phase = .active
            oneWayLocalOnly = true
            localGreetingCompleted = true
            transportReady = false
            localGreetingTask = Task { [weak self] in
                await self?.completeSilentGreeting(generation: acceptedGeneration)
            }
            return
        }

        weeklySummaryToolEnabled =
            supportsWeeklySummaryTool && context == .returningMember
        visitorEnrollmentToolsEnabled = allowsVisitorEnrollment
        memberMemoryToolEnabled =
            supportsMemberMemoryTool
                && context == .returningMember
                && effectiveMemory?.exerciseMemoryEnabled == true
        conversationClosingToolEnabled =
            baseConfiguration.allowsConversationClosing && recordedGreeting != nil

        let sessionConfig = buildConfiguration(
            context: context,
            direction: direction,
            memberAddress: memberAddress,
            memoryContext: effectiveMemory,
            localOpening: localOpening
        )

        // One-way local-only path ($0 API cost, zero network, zero microphone):
        // under `.enrollmentOnly`, returning members and non-enrollment visitors
        // receive immediate local Leda emotional greetings without opening Gemini Live.
        let opensLiveConnection = shouldOpenLiveConnection(
            context: context,
            enablesVisitorEnrollment: allowsVisitorEnrollment
        )
        if !opensLiveConnection, let player = recordedGreeting {
            let opening = localOpening ?? .standard(context)
            phase = .active
            oneWayLocalOnly = true
            localGreetingCompleted = false
            transportReady = false

            localGreetingTask = Task { [weak self] in
                await self?.runLocalGreeting(
                    generation: acceptedGeneration,
                    opening: opening,
                    spokenLabel: memberAddress?.spokenLabel,
                    calendarDirectives: calendarDirectives,
                    player: player
                )
            }
            return
        }

        // Scheme B fast path: start local Leda WAV immediately at 0 ms while
        // Gemini Live WebSocket connects in parallel in the background!
        if let localOpening, let player = recordedGreeting {
            phase = .active
            oneWayLocalOnly = false
            localGreetingCompleted = false
            transportReady = false

            localGreetingTask = Task { [weak self] in
                await self?.runLocalGreeting(
                    generation: acceptedGeneration,
                    opening: localOpening,
                    spokenLabel: memberAddress?.spokenLabel,
                    calendarDirectives: calendarDirectives,
                    player: player
                )
            }
            connectionTask = Task { [weak self] in
                await self?.runConnection(
                    generation: acceptedGeneration,
                    configuration: sessionConfig,
                    triggerModelOpeningPrompt: false
                )
            }
            return
        }

        // Fallback path when no local WAV applies (e.g. non-count highlight):
        // wait up to 3 seconds for WebSocket setupComplete, then let Gemini speak.
        phase = .starting
        localGreetingCompleted = true
        let readiness = AsyncThrowingStream<Void, any Error>.makeStream()
        startContinuation = readiness.continuation

        connectionTask = Task { [weak self] in
            await self?.runConnection(
                generation: acceptedGeneration,
                configuration: sessionConfig,
                triggerModelOpeningPrompt: true
            )
        }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for try await _ in readiness.stream {
                        return
                    }
                    throw GeminiLiveAdapterError.connectionEndedBeforeReady
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(3))
                    throw GeminiLiveAdapterError.startTimedOut
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            await stop()
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    public func eventUpdates() async -> AsyncStream<VoiceSessionEvent> {
        let id = nextSubscriberID
        nextSubscriberID &+= 1
        let pair = AsyncStream<VoiceSessionEvent>.makeStream(
            of: VoiceSessionEvent.self,
            bufferingPolicy: .unbounded
        )
        pair.continuation.onTermination = { @Sendable [weak self] _ in
            Task { [weak self] in
                await self?.removeSubscriber(id: id)
            }
        }
        subscribers[id] = pair.continuation
        return pair.stream
    }

    public func toolCallUpdates() async -> AsyncStream<VoiceToolCall> {
        let id = nextToolSubscriberID
        nextToolSubscriberID &+= 1
        let pair = AsyncStream<VoiceToolCall>.makeStream(
            of: VoiceToolCall.self,
            bufferingPolicy: .unbounded
        )
        pair.continuation.onTermination = { @Sendable [weak self] _ in
            Task { [weak self] in
                await self?.removeToolSubscriber(id: id)
            }
        }
        toolSubscribers[id] = pair.continuation
        return pair.stream
    }

    public func sendToolResult(_ result: VoiceToolResult) async throws {
        guard phase == .active,
              transportReady,
              let transport = currentTransport
        else {
            throw GeminiLiveAdapterError.toolTransportUnavailable
        }
        let acceptedGeneration = generation
        let functionName = pendingToolNamesByCallID.removeValue(forKey: result.callID)
            ?? fallbackFunctionName(for: result)

        // Enrollment is already committed locally. A WebSocket send can suspend
        // while the server starts (or even finishes) the farewell.
        if case .enrollmentCompleted = result.payload,
           baseConfiguration.interactionPolicy == .enrollmentOnly,
           farewellPhase == nil {
            cancelThinkingRecovery()
            cancelCostControlTimers()
            // Speech already playing here is pre-tool speech, not the farewell.
            armPostEnrollmentClose(
                generation: acceptedGeneration,
                phase: assistantOutputIsActive ? .precedingSpeech : .waitingForAudio
            )
        }
        do {
            try await transport.sendToolResult(result, functionName: functionName)
            if case let .enrollmentCompleted(address) = result.payload {
                await personalizedVoiceCache?.warmInBackground(
                    spokenLabel: address.spokenLabel,
                    weeklyCount: 1
                )
            } else if acceptedGeneration == generation, phase == .active,
                      !liveConnectionQuietlyClosed, farewellPhase == nil,
                      turnPhase == .thinking || microphoneMutedForEnrollmentPrompt {
                armThinkingRecovery(generation: acceptedGeneration)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard acceptedGeneration == generation, !liveConnectionQuietlyClosed else { return }
            await unmuteAfterEnrollmentPromptIfNeeded(generation: acceptedGeneration)
            throw GeminiLiveAdapterError.toolResultSendFailed
        }
    }

    public func stop() async {
        generation &+= 1
        phase = .idle
        finishStart(throwing: CancellationError())

        let localTask = localGreetingTask
        localGreetingTask = nil
        localTask?.cancel()

        let closeTask = closingTask
        closingTask = nil
        closeTask?.cancel()

        let recoveryTask = thinkingRecoveryTask
        thinkingRecoveryTask = nil
        recoveryTask?.cancel()

        cancelCostControlTimers()

        let worker = connectionTask
        connectionTask = nil
        worker?.cancel()

        if localTask != nil || closeTask != nil {
            await recordedGreeting?.stop()
        }
        await localTask?.value
        await closeTask?.value

        let transport = currentTransport
        currentTransport = nil
        await transport?.close()

        resetSessionFlags()
        finishSubscribers()
        finishToolSubscribers()
    }

    public func prewarm() async {
        // Warm VPIO audio hardware off-main-thread while face recognition runs.
        audioPipeline?.prewarm()

        // Under `.enrollmentOnly`, returning members (95%+ of store traffic)
        // never connect to Gemini Live. Skip pre-minting tokens so zero API
        // calls are wasted; unknown visitors connect while their ~6 s local
        // enrollment-invite clip plays.
        guard baseConfiguration.interactionPolicy == .alwaysInteractive else {
            return
        }

        // Reuse an already fresh standby token or in-flight mint task.
        // Never block prewarm() on network I/O so local 0 ms greeting starts
        // immediately after face recognition completes.
        if let existing = prewarmedToken,
           existing.expiresAt > now().addingTimeInterval(20)
        {
            return
        }
        if prewarmedTokenTask != nil {
            return
        }

        let source = tokenSource
        prewarmedTokenTask = Task<GeminiLiveEphemeralToken, any Error> {
            try await source.ephemeralToken()
        }
    }

    private func consumeEphemeralToken() async throws -> GeminiLiveEphemeralToken {
        if let cached = prewarmedToken {
            prewarmedToken = nil
            if cached.expiresAt > now().addingTimeInterval(20) {
                return cached
            }
        }
        if let task = prewarmedTokenTask {
            prewarmedTokenTask = nil
            if let token = try? await task.value,
               token.expiresAt > now().addingTimeInterval(20)
            {
                return token
            }
        }
        return try await tokenSource.ephemeralToken()
    }

    public func invalidateMemberMemoryContext() async {
        memberMemoryToolEnabled = false
    }

    public func updateMemberMemoryContext(_: VoiceMemberMemoryContext) async {}

    // MARK: - Local Greeting (0 ms Scheme B)

    private func selectLocalOpening(
        context: VoiceContext,
        memoryContext: VoiceMemberMemoryContext?,
        enablesVisitorEnrollment: Bool
    ) -> RecordedGreetingOpening? {
        guard baseConfiguration.usesExternalGreeting, recordedGreeting != nil else {
            return nil
        }
        switch context {
        case .visitor:
            return enablesVisitorEnrollment ? .visitorEnrollInvite : .standard(.visitor)
        case .returningMember:
            if let count = memoryContext?.departureWeeklyMeetingDayCount,
               RecordedVoiceClip.weeklyDeparture(count: count) != nil
            {
                return .weeklyDeparture(count: count)
            }
            if let count = memoryContext?.midVisitBufferWeeklyMeetingDayCount,
               RecordedVoiceClip.weeklyArrival(count: count) != nil
            {
                return .weeklyMidVisitBuffer(count: count)
            }
            if let count = memoryContext?.arrivalWeeklyMeetingDayCount,
               RecordedVoiceClip.weeklyArrival(count: count) != nil
            {
                return .weeklyArrival(count: count)
            }
            if memoryContext?.hasPersonalizedOpening == true {
                return nil
            }
            return .standard(.returningMember)
        }
    }

    private func completeSilentGreeting(generation acceptedGeneration: UInt64) async {
        defer {
            if acceptedGeneration == generation {
                localGreetingTask = nil
            }
        }
        guard acceptedGeneration == generation, phase == .active, !Task.isCancelled else {
            return
        }
        await completeHandoffIfReady(generation: acceptedGeneration)
    }

    private func runLocalGreeting(
        generation acceptedGeneration: UInt64,
        opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives: VoiceCalendarDirectives,
        player: any RecordedGreetingPlayer
    ) async {
        defer {
            if acceptedGeneration == generation {
                localGreetingTask = nil
            }
        }
        guard acceptedGeneration == generation, phase == .active, !Task.isCancelled else {
            return
        }

        publish(.assistantOutputStarted)
        let playedDirectives: Set<CalendarDirectivePlaybackKind>
        do {
            try Task.checkCancellation()
            playedDirectives = try await player.playReportingCalendarDirectives(
                opening: opening,
                spokenLabel: spokenLabel,
                calendarDirectives: calendarDirectives
            )
            try Task.checkCancellation()
        } catch is CancellationError {
            if acceptedGeneration == generation, phase == .active {
                publish(.assistantOutputEnded)
            }
            return
        } catch {
            guard acceptedGeneration == generation, phase == .active else { return }
            publish(.assistantOutputEnded)
            let isNewVisitor = opening == .visitorEnrollInvite
                || opening == .standard(.visitor)
            guard isNewVisitor, !oneWayLocalOnly else {
                publish(.failure)
                return
            }
            // Silence would strand the visitor: open the conversation anyway.
            localGreetingFailed = true
            localGreetingCompleted = true
            await completeHandoffIfReady(generation: acceptedGeneration)
            return
        }

        guard acceptedGeneration == generation, phase == .active, !Task.isCancelled else {
            return
        }
        lastPlayedCalendarDirectives = playedDirectives
        publish(.assistantOutputEnded)
        localGreetingCompleted = true
        await completeHandoffIfReady(generation: acceptedGeneration)
    }

    // MARK: - Background Gemini Live Connection

    private func runConnection(
        generation acceptedGeneration: UInt64,
        configuration: GeminiLiveConfiguration,
        triggerModelOpeningPrompt: Bool
    ) async {
        defer {
            if acceptedGeneration == generation {
                connectionTask = nil
            }
        }

        do {
            let token = try await consumeEphemeralToken()
            guard acceptedGeneration == generation, !Task.isCancelled else { return }

            let transport = await transportFactory.makeTransport()
            let events = await transport.eventUpdates()
            guard acceptedGeneration == generation, !Task.isCancelled else {
                await transport.close()
                return
            }
            currentTransport = transport

            try await transport.connect(
                token: token,
                configuration: configuration,
                enablesWeeklySummaryTool: weeklySummaryToolEnabled,
                enablesVisitorEnrollmentTools: visitorEnrollmentToolsEnabled,
                enablesMemberMemoryTool: memberMemoryToolEnabled
            )
            guard acceptedGeneration == generation, !Task.isCancelled else {
                await transport.close()
                return
            }

            for await event in events {
                guard acceptedGeneration == generation, !Task.isCancelled,
                      !liveConnectionQuietlyClosed else { return }
                if conversationClosingActive { continue }

                switch event {
                case .ready:
                    transportReady = true
                    if phase == .starting {
                        phase = .active
                        finishStartSuccessfully()
                        await setMicrophoneEnabled(true, on: transport)
                        microphoneEnabledAfterGreeting = true
                        if triggerModelOpeningPrompt {
                            try? await transport.sendClientPrompt("（會員已站到鏡頭前，請開始簡短開場問候）")
                        }
                    } else {
                        await completeHandoffIfReady(generation: acceptedGeneration)
                    }

                case .assistantOutputStarted:
                    cancelInitialSilenceTimer()
                    cancelThinkingRecovery()
                    if farewellPhase == .waitingForAudio {
                        armPostEnrollmentClose(generation: acceptedGeneration, phase: .playing)
                    } else if farewellPhase != nil {
                        continue
                    }
                    switch turnPhase {
                    case .listening:
                        publish(.userSpeechEnded)
                        publish(.responseReady)
                        turnPhase = .speaking
                    case .thinking:
                        publish(.responseReady)
                        turnPhase = .speaking
                    case .speaking:
                        break
                    }
                    publish(.assistantOutputStarted)

                case .assistantOutputEnded:
                    publish(.assistantOutputEnded)
                    if farewellPhase == .precedingSpeech {
                        armPostEnrollmentClose(generation: acceptedGeneration, phase: .waitingForAudio)
                        continue
                    }
                    if farewellPhase != nil {
                        await closeLiveConnectionQuietly(
                            generation: acceptedGeneration,
                            reason: "enrollment_farewell_done"
                        )
                        return
                    }
                    await unmuteAfterEnrollmentPromptIfNeeded(generation: acceptedGeneration)

                case .assistantInterrupted:
                    // Interruption clears playout without an output-ended event.
                    if farewellPhase == .precedingSpeech {
                        armPostEnrollmentClose(generation: acceptedGeneration, phase: .waitingForAudio)
                    }
                    if microphoneMutedForEnrollmentPrompt { continue }
                    acceptedUserTurnForClosing = true
                    cancelInitialSilenceTimer()
                    cancelThinkingRecovery()
                    if turnPhase == .speaking {
                        turnPhase = .listening
                        publish(.assistantInterrupted)
                    }

                case .userSpeechStarted:
                    if microphoneMutedForEnrollmentPrompt { continue }
                    acceptedUserTurnForClosing = true
                    cancelInitialSilenceTimer()
                    cancelThinkingRecovery()
                    if turnPhase == .speaking {
                        turnPhase = .listening
                        publish(.userSpeechStarted)
                    }

                case .userSpeechEnded:
                    if microphoneMutedForEnrollmentPrompt { continue }
                    if turnPhase == .listening {
                        turnPhase = .thinking
                        publish(.userSpeechEnded)
                        armThinkingRecovery(generation: acceptedGeneration)
                    }

                case .turnCompletedWithoutAudio:
                    await recoverFromSilentTurn(generation: acceptedGeneration)
                    if farewellPhase != nil, farewellPhase != .precedingSpeech {
                        await closeLiveConnectionQuietly(
                            generation: acceptedGeneration,
                            reason: "enrollment_farewell_silent"
                        )
                        return
                    }

                case .toolCall(let call, let functionName):
                    guard farewellPhase == nil else { continue }
                    cancelInitialSilenceTimer()
                    cancelThinkingRecovery()
                    if call.kind == .endConversation {
                        guard conversationClosingToolEnabled,
                              (acceptedUserTurnForClosing || microphoneEnabledAfterGreeting),
                              phase == .active
                        else { continue }
                        beginConversationClosing(generation: acceptedGeneration)
                        continue
                    }
                    if localGreetingFailed, Self.isEnrollmentToolCall(call.kind) {
                        // The face-feature explanation was never heard, so
                        // nothing may be captured in this visit.
                        try? await currentTransport?.sendToolResult(
                            VoiceToolResult(
                                callID: call.callID,
                                payload: .failure(.enrollmentUnavailable)
                            ),
                            functionName: functionName
                        )
                        continue
                    }
                    if sessionHasTools, phase == .active {
                        if Self.isEnrollmentToolCall(call.kind) {
                            microphoneMutedForEnrollmentPrompt = true
                            Self.logger.notice("enrollment mic muted")
                            await setMicrophoneEnabled(false, on: currentTransport)
                        }
                        pendingToolNamesByCallID[call.callID] = functionName
                        publishToolCall(call)
                    }

                case .failure:
                    handleConnectionFailure(
                        generation: acceptedGeneration,
                        authRequired: false
                    )
                    return
                }
            }

            guard acceptedGeneration == generation, !Task.isCancelled else { return }
            if !conversationClosingActive, !liveConnectionQuietlyClosed {
                handleConnectionFailure(
                    generation: acceptedGeneration,
                    authRequired: false
                )
            }
        } catch is CancellationError {
            return
        } catch let authError as VoiceSessionAuthorizationError where authError == .authorizationRequired {
            guard acceptedGeneration == generation, !Task.isCancelled else { return }
            if phase == .starting {
                finishStart(throwing: authError)
                phase = .idle
            } else {
                handleConnectionFailure(
                    generation: acceptedGeneration,
                    authRequired: true
                )
            }
        } catch {
            guard acceptedGeneration == generation, !Task.isCancelled else { return }
            Self.logger.error("gemini connection failed")
            if phase == .starting {
                finishStart(throwing: error)
                phase = .idle
            } else {
                handleConnectionFailure(
                    generation: acceptedGeneration,
                    authRequired: false
                )
            }
        }
    }

    private func completeHandoffIfReady(generation acceptedGeneration: UInt64) async {
        guard acceptedGeneration == generation, phase == .active else { return }

        if oneWayLocalOnly, localGreetingCompleted {
            publishCalendarDirectivesPlayedIfNeeded()
            publish(.greetingCompleted)
            return
        }

        if backgroundAuthRequired, localGreetingCompleted {
            publish(.authorizationRequired)
            return
        }
        if backgroundConnectionFailed, localGreetingCompleted {
            publish(.failure)
            return
        }

        guard localGreetingCompleted,
              transportReady,
              !liveConnectionQuietlyClosed,
              !microphoneEnabledAfterGreeting,
              let transport = currentTransport
        else { return }

        microphoneEnabledAfterGreeting = true
        Self.logger.notice("handoff: local greeting completed -> mic enabled")
        await setMicrophoneEnabled(true, on: transport)
        guard acceptedGeneration == generation, phase == .active, !liveConnectionQuietlyClosed else {
            return
        }
        armCostControlTimers(generation: acceptedGeneration)
        // Calendar tasks are never marked done for audio that did not play.
        guard !localGreetingFailed else { return }
        publishCalendarDirectivesPlayedIfNeeded()
        publish(.greetingCompleted)
    }

    private func publishCalendarDirectivesPlayedIfNeeded() {
        guard sessionHasTrackableCalendarDirectives else { return }
        publish(.calendarDirectivesPlayed(lastPlayedCalendarDirectives ?? []))
    }

    private func handleConnectionFailure(
        generation acceptedGeneration: UInt64,
        authRequired: Bool
    ) {
        guard acceptedGeneration == generation, phase == .active else { return }
        if authRequired {
            backgroundAuthRequired = true
        } else {
            backgroundConnectionFailed = true
        }
        // Let any in-flight local Leda greeting finish smoothly before reporting
        // a background connection error so the visitor isn't cut off mid-sentence.
        guard localGreetingCompleted else { return }
        if authRequired {
            publish(.authorizationRequired)
        } else {
            publish(.failure)
        }
    }

    // MARK: - Conversation Closing

    private func beginConversationClosing(generation acceptedGeneration: UInt64) {
        guard !conversationClosingActive,
              let player = recordedGreeting
        else { return }
        conversationClosingActive = true
        closingTask = Task { [weak self] in
            await self?.runConversationClosing(
                generation: acceptedGeneration,
                player: player
            )
        }
    }

    private func runConversationClosing(
        generation acceptedGeneration: UInt64,
        player: any RecordedGreetingPlayer
    ) async {
        defer {
            if acceptedGeneration == generation {
                closingTask = nil
            }
        }
        guard acceptedGeneration == generation, phase == .active, !Task.isCancelled else {
            return
        }

        await setMicrophoneEnabled(false, on: currentTransport)
        cancelThinkingRecovery()
        if turnPhase == .listening {
            publish(.userSpeechEnded)
            turnPhase = .thinking
        }
        if turnPhase == .thinking {
            publish(.responseReady)
            turnPhase = .speaking
        }
        publish(.assistantOutputStarted)
        do {
            try await player.playGoodbye()
            try Task.checkCancellation()
        } catch is CancellationError {
            return
        } catch {
            // Still end the session cleanly if goodbye playback fails.
        }

        guard acceptedGeneration == generation, phase == .active, !Task.isCancelled else {
            return
        }
        publish(.assistantOutputEnded)
        if !conversationEndSent {
            conversationEndSent = true
            publish(.conversationEndRequested)
        }
    }

    // MARK: - Prompt & Helpers

    private func buildConfiguration(
        context: VoiceContext,
        direction: VoiceConversationDirection,
        memberAddress: VoiceMemberAddress?,
        memoryContext: VoiceMemberMemoryContext?,
        localOpening: RecordedGreetingOpening?
    ) -> GeminiLiveConfiguration {
        let contextPrompt: String
        switch context {
        case .returningMember:
            if let memberAddress {
                contextPrompt = OpenAIConversationPrompts.returningMember(
                    address: memberAddress,
                    memoryContext: localOpening == nil ? memoryContext : nil,
                    includesWeeklySummaryTool: weeklySummaryToolEnabled
                )
            } else {
                contextPrompt = OpenAIConversationPrompts.anonymousReturningMemberPrompt(
                    memoryContext: localOpening == nil ? memoryContext : nil,
                    includesWeeklySummaryTool: weeklySummaryToolEnabled
                )
            }
        case .visitor:
            contextPrompt = visitorEnrollmentToolsEnabled
                ? OpenAIConversationPrompts.enrollmentCapableVisitor
                : OpenAIConversationPrompts.anonymousVisitor
        }

        var instructions = baseConfiguration.instructions + "\n" + contextPrompt
        switch direction {
        case .general:
            break
        case .preWorkoutReminder:
            instructions += "\n" + OpenAIConversationPrompts.preWorkoutReminder
        case .postWorkoutReview:
            instructions += "\n" + OpenAIConversationPrompts.postWorkoutReview
        }

        if let localOpening {
            switch localOpening {
            case .visitorEnrollInvite:
                instructions += "\n本機剛剛已經用你的聲音向這位新訪客自我介紹「我是 Curves 小助手 Lumi，可以幫妳打招呼和提醒重要通知喔！如果妳同意，我會記下三份臉部特徵方便下次認出妳，不存照片。」，並已經問完「我可以跟妳認識嗎？」。現在正在等待對方回覆：絕對不要重複打招呼或重講整段開場；若對方詢問「認識我做什麼？」或用途，簡短說明自己是店內小助手，下次來可以幫妳打招呼、提醒運動進度與轉達教練／門市重要通知，且只記特徵不存照片，說完再溫柔確認一次是否同意；只要對方明確同意（例如說「好」、「可以」、「沒問題」），就立刻呼叫 begin_visitor_enrollment，擷取成功後立刻簡短詢問「我該怎麼稱呼您呢？」，取得稱呼後呼叫 complete_visitor_enrollment；工具成功回傳後，務必立刻用對方剛說的稱呼開心地說一句簡短結束語（例如「太棒了，[稱呼]，我認識妳囉！下次來我就會認出妳，祝妳今天運動愉快！」），說完自然收尾不再提問。若對方婉拒或聊別的話題，自然回應即可不要勉強。"
            case .weeklyArrival(let count), .weeklyMidVisitBuffer(let count):
                instructions += "\n" + OpenAIConversationPrompts.externalGreetingAlreadyPlayed
                instructions += "\n本機剛剛已經用你的聲音向會員播報「這週已經來 \(count) 次」的進店鼓勵；絕對不要再重複打招呼或重報次數，靜待會員主動開口說話後再自然回應。"
            case .weeklyDeparture(let count):
                instructions += "\n" + OpenAIConversationPrompts.externalGreetingAlreadyPlayed
                instructions += "\n本機剛剛已經用你的聲音向會員播報「這週已經來 \(count) 次」的離店鼓勵；絕對不要再重複打招呼或重報次數，靜待會員主動開口說話後再自然回應。"
            case .standard:
                instructions += "\n" + OpenAIConversationPrompts.externalGreetingAlreadyPlayed
            }
        }
        if conversationClosingToolEnabled {
            instructions += "\n" + OpenAIConversationPrompts.naturalConversationClosing
        }

        return GeminiLiveConfiguration(
            model: baseConfiguration.model,
            voice: baseConfiguration.voice,
            instructions: instructions,
            usesExternalGreeting: localOpening != nil,
            allowsConversationClosing: conversationClosingToolEnabled,
            interactionPolicy: baseConfiguration.interactionPolicy,
            initialSilenceTimeout: baseConfiguration.initialSilenceTimeout,
            maxLiveConversationDuration: baseConfiguration.maxLiveConversationDuration,
            postEnrollmentClosingTimeout: baseConfiguration.postEnrollmentClosingTimeout,
            maxOutputTokens: baseConfiguration.maxOutputTokens
        )
    }

    private var sessionHasTools: Bool {
        weeklySummaryToolEnabled
            || visitorEnrollmentToolsEnabled
            || memberMemoryToolEnabled
            || conversationClosingToolEnabled
    }

    private func fallbackFunctionName(for result: VoiceToolResult) -> String {
        switch result.payload {
        case .success: "get_member_weekly_summary"
        case .exerciseDisclosureRecorded: "record_member_exercise_disclosure"
        case .exerciseDisclosureCorrected, .exerciseDisclosureCorrectionNotFound:
            "correct_member_exercise_disclosure"
        case .enrollmentSamplesCaptured: "begin_visitor_enrollment"
        case .enrollmentCompleted: "complete_visitor_enrollment"
        case .failure: "tool_response"
        }
    }

    private func resetSessionFlags() {
        turnPhase = .speaking
        cancelThinkingRecovery()
        cancelCostControlTimers()
        transportReady = false
        localGreetingCompleted = false
        localGreetingFailed = false
        microphoneEnabledAfterGreeting = false
        isMicrophoneCurrentlyEnabled = false
        microphoneMutedForEnrollmentPrompt = false
        oneWayLocalOnly = false
        farewellPhase = nil
        liveConnectionQuietlyClosed = false
        assistantOutputIsActive = false
        sessionHasTrackableCalendarDirectives = false
        lastPlayedCalendarDirectives = nil
        backgroundConnectionFailed = false
        backgroundAuthRequired = false
        acceptedUserTurnForClosing = false
        conversationClosingActive = false
        conversationEndSent = false
        weeklySummaryToolEnabled = false
        visitorEnrollmentToolsEnabled = false
        memberMemoryToolEnabled = false
        conversationClosingToolEnabled = false
        pendingToolNamesByCallID.removeAll()
    }

    private func finishStartSuccessfully() {
        guard let continuation = startContinuation else { return }
        startContinuation = nil
        continuation.yield()
        continuation.finish()
    }

    private func finishStart(throwing error: any Error) {
        guard let continuation = startContinuation else { return }
        startContinuation = nil
        continuation.finish(throwing: error)
    }

    private func publish(_ event: VoiceSessionEvent) {
        switch event {
        case .assistantOutputStarted:
            assistantOutputIsActive = true
        case .assistantOutputEnded,
             .assistantOutputCleared,
             .assistantInterrupted,
             .userSpeechStarted,
             .responseReady:
            assistantOutputIsActive = false
        default:
            break
        }
        var terminated: [UInt64] = []
        for (id, continuation) in subscribers {
            if case .terminated = continuation.yield(event) {
                terminated.append(id)
            }
        }
        for id in terminated {
            subscribers.removeValue(forKey: id)
        }
    }

    private func publishToolCall(_ call: VoiceToolCall) {
        var terminated: [UInt64] = []
        for (id, continuation) in toolSubscribers {
            if case .terminated = continuation.yield(call) {
                terminated.append(id)
            }
        }
        for id in terminated {
            toolSubscribers.removeValue(forKey: id)
        }
    }

    private func removeSubscriber(id: UInt64) {
        subscribers.removeValue(forKey: id)
    }

    private func removeToolSubscriber(id: UInt64) {
        toolSubscribers.removeValue(forKey: id)
    }

    private func finishSubscribers() {
        let all = Array(subscribers.values)
        subscribers.removeAll()
        for continuation in all {
            continuation.finish()
        }
    }

    private func finishToolSubscribers() {
        let all = Array(toolSubscribers.values)
        toolSubscribers.removeAll()
        for continuation in all {
            continuation.finish()
        }
    }

    private func armThinkingRecovery(generation acceptedGeneration: UInt64) {
        cancelThinkingRecovery()
        let timeout = thinkingRecoveryTimeout
        thinkingRecoveryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await self?.recoverFromSilentTurn(generation: acceptedGeneration)
        }
    }

    private func cancelThinkingRecovery() {
        thinkingRecoveryTask?.cancel()
        thinkingRecoveryTask = nil
    }

    private func recoverFromSilentTurn(generation acceptedGeneration: UInt64) async {
        guard acceptedGeneration == generation, phase == .active, !conversationClosingActive else {
            return
        }
        cancelThinkingRecovery()
        switch turnPhase {
        case .listening:
            publish(.userSpeechEnded)
            publish(.responseReady)
            turnPhase = .speaking
            publish(.assistantOutputStarted)
            publish(.assistantOutputEnded)
        case .thinking:
            publish(.responseReady)
            turnPhase = .speaking
            publish(.assistantOutputStarted)
            publish(.assistantOutputEnded)
        case .speaking:
            break
        }
        await unmuteAfterEnrollmentPromptIfNeeded(generation: acceptedGeneration)
    }

    private func setMicrophoneEnabled(
        _ enabled: Bool,
        on transport: (any GeminiLiveTransport)?
    ) async {
        guard let transport, isMicrophoneCurrentlyEnabled != enabled else { return }
        isMicrophoneCurrentlyEnabled = enabled
        await transport.setMicrophoneEnabled(enabled)
    }

    private func unmuteAfterEnrollmentPromptIfNeeded(generation acceptedGeneration: UInt64) async {
        guard acceptedGeneration == generation,
              phase == .active,
              !conversationClosingActive,
              !liveConnectionQuietlyClosed,
              farewellPhase == nil,
              microphoneMutedForEnrollmentPrompt
        else { return }
        microphoneMutedForEnrollmentPrompt = false
        Self.logger.notice("enrollment mic unmuted")
        await setMicrophoneEnabled(true, on: currentTransport)
    }

    private static func isEnrollmentToolCall(_ kind: VoiceToolCallKind) -> Bool {
        switch kind {
        case .beginVisitorEnrollment, .completeVisitorEnrollment:
            true
        default:
            false
        }
    }

    private func shouldOpenLiveConnection(
        context: VoiceContext,
        enablesVisitorEnrollment: Bool
    ) -> Bool {
        switch baseConfiguration.interactionPolicy {
        case .enrollmentOnly:
            return context == .visitor && enablesVisitorEnrollment
        case .alwaysInteractive:
            return true
        }
    }

    private func armCostControlTimers(generation acceptedGeneration: UInt64) {
        guard baseConfiguration.interactionPolicy == .enrollmentOnly else { return }
        cancelCostControlTimers()

        let silenceTimeout = baseConfiguration.initialSilenceTimeout
        if silenceTimeout > .zero {
            initialSilenceTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: silenceTimeout)
                } catch {
                    return
                }
                await self?.closeLiveConnectionQuietly(
                    generation: acceptedGeneration,
                    reason: "initial_silence_timeout"
                )
            }
        }

        let maxDuration = baseConfiguration.maxLiveConversationDuration
        if maxDuration > .zero {
            maxDurationTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: maxDuration)
                } catch {
                    return
                }
                await self?.closeLiveConnectionQuietly(
                    generation: acceptedGeneration,
                    reason: "max_duration_timeout"
                )
            }
        }
    }

    private func armPostEnrollmentClose(
        generation acceptedGeneration: UInt64,
        phase: FarewellPhase
    ) {
        farewellPhase = phase
        postEnrollmentCloseTask?.cancel()
        let effectiveTimeout = phase == .waitingForAudio
            ? baseConfiguration.postEnrollmentClosingTimeout : postEnrollmentPlaybackTimeout
        postEnrollmentCloseTask = Task { [weak self] in
            do {
                try await Task.sleep(for: effectiveTimeout)
            } catch {
                return
            }
            await self?.closeLiveConnectionQuietly(
                generation: acceptedGeneration,
                reason: "post_enrollment_timeout"
            )
        }
    }

    private func cancelInitialSilenceTimer() {
        initialSilenceTask?.cancel()
        initialSilenceTask = nil
    }

    private func cancelCostControlTimers() {
        initialSilenceTask?.cancel()
        initialSilenceTask = nil
        maxDurationTask?.cancel()
        maxDurationTask = nil
        postEnrollmentCloseTask?.cancel()
        postEnrollmentCloseTask = nil
    }

    private func closeLiveConnectionQuietly(
        generation acceptedGeneration: UInt64,
        reason: String
    ) async {
        // A superseded timer may have finished sleeping before it could enter the actor.
        guard !Task.isCancelled, acceptedGeneration == generation,
              phase == .active, !liveConnectionQuietlyClosed
        else { return }

        Self.logger.notice("live connection closed quietly: reason=\(reason, privacy: .public)")
        liveConnectionQuietlyClosed = true
        cancelThinkingRecovery()
        cancelCostControlTimers()

        if assistantOutputIsActive {
            publish(.assistantOutputCleared)
        } else if turnPhase != .speaking {
            await recoverFromSilentTurn(generation: acceptedGeneration)
        }

        if let transport = currentTransport {
            currentTransport = nil
            transportReady = false
            microphoneMutedForEnrollmentPrompt = false
            await setMicrophoneEnabled(false, on: transport)
            await transport.close()
        }
    }
}
