import Combine
import LumiApplication
import LumiDomain
import LumiInfrastructure
import LumiPresentation
import OSLog

/// App-internal controls that exist only for deterministic Mock voice flows.
///
/// Live composition passes `nil`; provider startup and events then remain owned
/// by `AssistantSessionCoordinator` and its injected `VoiceSessionPort`.
struct VoiceSimulationControls: Sendable {
    let hasPendingStart: @Sendable () async -> Bool
    let completeStart: @Sendable () async -> Void
    let emit: @Sendable (VoiceSessionEvent) async -> Void

    init(
        hasPendingStart: @escaping @Sendable () async -> Bool,
        completeStart: @escaping @Sendable () async -> Void,
        emit: @escaping @Sendable (VoiceSessionEvent) async -> Void
    ) {
        self.hasPendingStart = hasPendingStart
        self.completeStart = completeStart
        self.emit = emit
    }

    /// Compatibility adapter for the existing deterministic Mock actor.
    init(voice: MockVoiceSessionPort) {
        self.init(
            hasPendingStart: { await voice.hasPendingStart },
            completeStart: { await voice.completeStart() },
            emit: { event in await voice.emit(event) }
        )
    }
}

/// App-side adapter for the deterministic Phase 1.3 session simulation.
///
/// The coordinator remains the only owner of the active session state. This
/// model observes its read-only stream, maps Domain state at the App boundary,
/// and exposes only the staged actions that the Simulator needs.
@MainActor
final class SessionSimulationModel: ObservableObject {
    enum VisitorIdentityChoice: String, CaseIterable, Identifiable {
        case unknown
        case known

        var id: Self { self }

        var label: String {
            switch self {
            case .unknown:
                "未知"
            case .known:
                "已知"
            }
        }
    }

    /// App-owned, payload-free focus for the next voice conversation.
    enum ConversationDirectionChoice: String, CaseIterable, Identifiable, Equatable {
        case general
        case preWorkoutReminder
        case postWorkoutReview

        var id: Self { self }

        var label: String {
            switch self {
            case .general:
                "一般"
            case .preWorkoutReminder:
                "運動前提醒"
            case .postWorkoutReview:
                "運動後 review"
            }
        }

        var applicationDirection: VoiceConversationDirection {
            switch self {
            case .general:
                .general
            case .preWorkoutReminder:
                .preWorkoutReminder
            case .postWorkoutReview:
                .postWorkoutReview
            }
        }
    }

    /// App-only copy context for the two end-session Simulator actions. This
    /// never crosses the coordinator or Application boundary.
    enum EndSessionCause: Equatable {
        case timeout
        case visitorLeft
        case conversationEnded

        var label: String {
            switch self {
            case .timeout:
                "逾時"
            case .visitorLeft:
                "訪客離開"
            case .conversationEnded:
                "對話自然收尾"
            }
        }
    }

    /// Privacy-safe lifecycle stages for local Debug-Live diagnostics. These
    /// values deliberately carry no identity, media, embedding, or error
    /// payload, so the UI can keep its generic recovery copy.
    enum ContinuousExperienceStage: String, Equatable, Sendable {
        case waitForArrival = "wait-for-arrival"
        case welcomeIdentityAndVoice = "welcome-identity-and-voice"
        case waitForDeparture = "wait-for-departure"
        case finishSession = "finish-session"
    }

    enum ContinuousExperienceOperation: String, Equatable, Sendable {
        case waitForArrival = "wait-for-arrival"
        case confirmPresence = "confirm-presence"
        case orientToVisitor = "orient-to-visitor"
        case recognizeVisitor = "recognize-visitor"
        case startVoiceSession = "start-voice-session"
        case waitForDeparture = "wait-for-departure"
        case finishSession = "finish-session"
    }

    enum ContinuousExperienceDiagnostic: Equatable, Sendable {
        case stageStarted(ContinuousExperienceStage)
        case stageFailed(ContinuousExperienceStage)
        case operationStarted(ContinuousExperienceOperation)
        case operationSucceeded(ContinuousExperienceOperation)
        case operationCancelled(ContinuousExperienceOperation)
        case operationFailed(ContinuousExperienceOperation)
        case rearmed(RearmReason)
    }

    enum RearmReason: String, Equatable, Sendable {
        case timeout
        case manual
    }

    /// Presentation-safe identity status for the ready Avatar overlay.
    /// Low-level recognition reasons and raw identity values never reach UI.
    enum RecognitionDisplayStatus: Equatable, Sendable {
        case waiting
        case recognizing
        case known
        case unknown
    }

    enum PendingAction: Equatable {
        case confirmingPresence
        case beginningRotation
        case completingRotation
        case resolvingVisitor
        case startingVoice
        case userSpeechStarted
        case userSpeechEnded
        case responseReady
        case voiceFailure
        case ending(EndSessionCause)
        case returningHome(EndSessionCause)

        var label: String {
            switch self {
            case .confirmingPresence:
                "正在確認來訪者"
            case .beginningRotation:
                "等待轉向完成"
            case .completingRotation:
                "正在完成轉向"
            case .resolvingVisitor:
                "等待確認訪客身分"
            case .startingVoice:
                "正在啟動語音"
            case .userSpeechStarted:
                "正在模擬開始說話"
            case .userSpeechEnded:
                "正在模擬說話結束"
            case .responseReady:
                "正在模擬回覆就緒"
            case .voiceFailure:
                "正在模擬語音錯誤"
            case let .ending(cause):
                "正在結束工作階段（\(cause.label)）"
            case let .returningHome(cause):
                "等待回到原位（\(cause.label)）"
            }
        }
    }

    private enum SimulatedReturnHomeError: Error, Sendable {
        case injected
    }

    @Published private(set) var assistantState: AssistantState
    @Published private(set) var avatarState: AvatarVisualState
    @Published private(set) var pendingAction: PendingAction?
    @Published private(set) var errorMessage: String?
    @Published private(set) var visitorGreeting: String?
    @Published private(set) var pendingAvatarEvent: AvatarEventCommand?
    @Published private(set) var isContinuousExperienceRunning = false
    @Published private(set) var isAwake = false
    @Published private(set) var isWakingUp = false
    @Published private(set) var recognitionDisplayStatus: RecognitionDisplayStatus = .waiting
    @Published private(set) var activeSpokenLabel: String?
    @Published private(set) var activeWeeklyMeetingDayCount: Int?
    @Published private(set) var isEnrollmentVoiceActive = false
    @Published private(set) var visitorPresenceGuidance: VisitorPresenceGuidance = .none
    @Published private(set) var enrolledMemberCount: Int?
    @Published private(set) var arrivalVitality: StoreArrivalVitality = .calm

    private let coordinator: AssistantSessionCoordinator
    private let hardware: MockHardwareControlPort
    private let manualIdentity: MockIdentityRecognitionAdapter?
    private let voiceSimulationControls: VoiceSimulationControls?
    private let memberAddressResolver:
        @Sendable (MemberID) async -> VoiceMemberAddress?
    private let visitorPresenceMonitor: (any VisitorPresenceMonitoringPort)?
    private let storeArrivalVitalityService: StoreArrivalVitalityService?
    private let identityEnrollmentSummary: (any IdentityEnrollmentSummaryPort)?
    private let calendarAutomationModel: CalendarAutomationModel?
    private let onAuthorizationRequired: @MainActor () async -> Void
    private let rearmDelay: Duration
    private let retryDelays: [Duration]
    private let onContinuousExperienceDiagnostic:
        @MainActor (ContinuousExperienceDiagnostic) -> Void
    private let mapper: AvatarStateMapper
    private let eventMapper: AvatarEventCommandMapper

    nonisolated static let debugKnownMemberID: MemberID = {
        do {
            return try MemberID(rawValue: "simulator-known-visitor")
        } catch {
            preconditionFailure("Simulator known identity constants must remain valid")
        }
    }()

    private static let debugKnownResult: RecognitionResult = {
        do {
            let confidence = try RecognitionConfidence(value: 1.0)
            return .known(memberID: debugKnownMemberID, confidence: confidence)
        } catch {
            preconditionFailure("Simulator known identity constants must remain valid")
        }
    }()

    nonisolated static let defaultRetryDelays: [Duration] = [
        .seconds(2), .seconds(5), .seconds(10), .seconds(30),
    ]

    nonisolated static func retryDelay(
        afterFailure count: Int,
        delays: [Duration]
    ) -> Duration {
        guard !delays.isEmpty else { return .zero }
        return delays[min(max(count, 1), delays.count) - 1]
    }

    /// The loop fault currently on screen. It stays until the stage that
    /// raised it works again, whatever the session does meanwhile.
    private struct ContinuousFault {
        let stage: ContinuousExperienceStage
        let message: String
        let clearsWhenFramesFlow: Bool
    }

    private static let maxPendingRequestYields = 128
    private static let continuousExperienceLogger = Logger(
        subsystem: "com.curves.lumi",
        category: "continuous-experience"
    )

    private var stateUpdatesTask: Task<Void, Never>?
    private var authorizationRegistrationTask: Task<AsyncStream<Void>, Never>?
    private var authorizationUpdatesTask: Task<Void, Never>?
    private var conversationEndUpdatesTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var continuousExperienceTask: Task<Void, Never>?
    private var continuousExperienceTeardownTask: Task<Void, Never>?
    private var vitalityRefreshTask: Task<Void, Never>?
    private var continuousExperienceTeardownGeneration: UInt64 = 0
    private var actionGeneration: UInt64 = 0
    private var continuousExperienceGeneration: UInt64 = 0
    /// A departure monitor failed: the next loop goes back to the same visit.
    private var isDepartureInterrupted = false
    private var continuousFault: ContinuousFault?
    private var consecutiveFailures: [ContinuousExperienceStage: Int] = [:]
    private var isInBackground = false
    private var lifecycleGeneration: UInt64 = 0
    private var backgroundShutdownTask: Task<Void, Never>?
    private var isWaitingForDeparture = false
    private var manualRearmRequested = false

    private init(
        coordinator: AssistantSessionCoordinator,
        hardware: MockHardwareControlPort,
        manualIdentity: MockIdentityRecognitionAdapter?,
        voiceSimulationControls: VoiceSimulationControls? = nil,
        memberAddressResolver: @escaping @Sendable (MemberID) async ->
            VoiceMemberAddress? = { _ in nil },
        visitorPresenceMonitor: (any VisitorPresenceMonitoringPort)? = nil,
        storeArrivalVitalityService: StoreArrivalVitalityService? = nil,
        identityEnrollmentSummary: (any IdentityEnrollmentSummaryPort)? = nil,
        calendarAutomationModel: CalendarAutomationModel? = nil,
        mapper: AvatarStateMapper = AvatarStateMapper(),
        eventMapper: AvatarEventCommandMapper = AvatarEventCommandMapper(),
        onAuthorizationRequired: @escaping @MainActor () async -> Void = {},
        rearmDelay: Duration = .seconds(30),
        retryDelays: [Duration] = SessionSimulationModel.defaultRetryDelays,
        onContinuousExperienceDiagnostic: @escaping @MainActor
            (ContinuousExperienceDiagnostic) -> Void =
                SessionSimulationModel.logContinuousExperienceDiagnostic
    ) {
        self.rearmDelay = rearmDelay
        self.retryDelays = retryDelays
        self.coordinator = coordinator
        self.hardware = hardware
        self.manualIdentity = manualIdentity
        self.voiceSimulationControls = voiceSimulationControls
        self.memberAddressResolver = memberAddressResolver
        self.visitorPresenceMonitor = visitorPresenceMonitor
        self.storeArrivalVitalityService = storeArrivalVitalityService
        self.identityEnrollmentSummary = identityEnrollmentSummary
        self.calendarAutomationModel = calendarAutomationModel
        self.onAuthorizationRequired = onAuthorizationRequired
        self.onContinuousExperienceDiagnostic = onContinuousExperienceDiagnostic
        self.mapper = mapper
        self.eventMapper = eventMapper
        self.assistantState = .idle
        self.avatarState = mapper.map(.idle, vitality: .calm)
        subscribeToStateUpdates()
        subscribeToAuthorizationUpdates()
        subscribeToConversationEndRequests()
    }

    convenience init(
        coordinator: AssistantSessionCoordinator,
        hardware: MockHardwareControlPort,
        identity: MockIdentityRecognitionAdapter,
        voiceSimulationControls: VoiceSimulationControls? = nil,
        mapper: AvatarStateMapper = AvatarStateMapper(),
        eventMapper: AvatarEventCommandMapper = AvatarEventCommandMapper(),
        onAuthorizationRequired: @escaping @MainActor () async -> Void = {},
        onContinuousExperienceDiagnostic: @escaping @MainActor
            (ContinuousExperienceDiagnostic) -> Void =
                SessionSimulationModel.logContinuousExperienceDiagnostic
    ) {
        self.init(
            coordinator: coordinator,
            hardware: hardware,
            manualIdentity: identity,
            voiceSimulationControls: voiceSimulationControls,
            mapper: mapper,
            eventMapper: eventMapper,
            onAuthorizationRequired: onAuthorizationRequired,
            onContinuousExperienceDiagnostic: onContinuousExperienceDiagnostic
        )
    }

    /// Creates the live identity mode. The coordinator's injected identity
    /// port owns recognition; no deterministic completion control is exposed.
    convenience init(
        coordinator: AssistantSessionCoordinator,
        hardware: MockHardwareControlPort,
        voiceSimulationControls: VoiceSimulationControls? = nil,
        memberAddressResolver: @escaping @Sendable (MemberID) async ->
            VoiceMemberAddress? = { _ in nil },
        visitorPresenceMonitor: (any VisitorPresenceMonitoringPort)? = nil,
        storeArrivalVitalityService: StoreArrivalVitalityService? = nil,
        identityEnrollmentSummary: (any IdentityEnrollmentSummaryPort)? = nil,
        calendarAutomationModel: CalendarAutomationModel? = nil,
        mapper: AvatarStateMapper = AvatarStateMapper(),
        eventMapper: AvatarEventCommandMapper = AvatarEventCommandMapper(),
        onAuthorizationRequired: @escaping @MainActor () async -> Void = {},
        rearmDelay: Duration = .seconds(30),
        retryDelays: [Duration] = SessionSimulationModel.defaultRetryDelays,
        onContinuousExperienceDiagnostic: @escaping @MainActor
            (ContinuousExperienceDiagnostic) -> Void =
                SessionSimulationModel.logContinuousExperienceDiagnostic
    ) {
        self.init(
            coordinator: coordinator,
            hardware: hardware,
            manualIdentity: nil,
            voiceSimulationControls: voiceSimulationControls,
            memberAddressResolver: memberAddressResolver,
            visitorPresenceMonitor: visitorPresenceMonitor,
            storeArrivalVitalityService: storeArrivalVitalityService,
            identityEnrollmentSummary: identityEnrollmentSummary,
            calendarAutomationModel: calendarAutomationModel,
            mapper: mapper,
            eventMapper: eventMapper,
            onAuthorizationRequired: onAuthorizationRequired,
            rearmDelay: rearmDelay,
            retryDelays: retryDelays,
            onContinuousExperienceDiagnostic: onContinuousExperienceDiagnostic
        )
    }

    /// Keeps the existing Mock App composition source-compatible while the
    /// model itself stores only the narrow optional capability seam.
    convenience init(
        coordinator: AssistantSessionCoordinator,
        hardware: MockHardwareControlPort,
        identity: MockIdentityRecognitionAdapter,
        voice: MockVoiceSessionPort,
        mapper: AvatarStateMapper = AvatarStateMapper(),
        eventMapper: AvatarEventCommandMapper = AvatarEventCommandMapper(),
        onAuthorizationRequired: @escaping @MainActor () async -> Void = {}
    ) {
        self.init(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: VoiceSimulationControls(voice: voice),
            mapper: mapper,
            eventMapper: eventMapper,
            onAuthorizationRequired: onAuthorizationRequired
        )
    }

    deinit {
        stateUpdatesTask?.cancel()
        authorizationRegistrationTask?.cancel()
        authorizationUpdatesTask?.cancel()
        conversationEndUpdatesTask?.cancel()
        actionTask?.cancel()
        vitalityRefreshTask?.cancel()
        continuousExperienceTask?.cancel()
        continuousExperienceTeardownTask?.cancel()
    }

    var canChooseDirection: Bool {
        assistantState == .idle && pendingAction == nil
    }

    /// End-session is available for every active semantic state, including
    /// while a normal Simulator action is waiting for its mock completion.
    var canEndSession: Bool {
        switch assistantState {
        case .idle, .offline:
            false
        default:
            !isEndSessionPending
        }
    }

    var canCompleteReturnHome: Bool {
        if case .returningHome = pendingAction { return true }
        return false
    }

    var canFailReturnHome: Bool {
        canCompleteReturnHome
    }

    private var isEndSessionPending: Bool {
        switch pendingAction {
        case .ending, .returningHome:
            true
        default:
            false
        }
    }

    var canConfirmPresence: Bool {
        canChooseDirection
    }

    var canBeginRotation: Bool {
        if case .detected = assistantState {
            return pendingAction == nil
        }
        return false
    }

    var canCompleteRotation: Bool {
        assistantState == .rotating && pendingAction == .beginningRotation
    }

    var canResolveVisitor: Bool {
        assistantState == .recognizing && pendingAction == nil
    }

    var hasManualIdentityControls: Bool {
        manualIdentity != nil
    }

    /// Voice startup is legal only after identity resolution reaches greeting.
    var canStartVoiceSession: Bool {
        assistantState == .greeting && pendingAction == nil
    }

    /// Whether the UI may expose deterministic artificial voice controls.
    var hasArtificialVoiceControls: Bool {
        voiceSimulationControls != nil
    }

    var supportsContinuousExperience: Bool {
        visitorPresenceMonitor != nil && manualIdentity == nil
    }

    /// Performs the wake-up ceremony and warms up pipeline resources.
    func wakeUp() async {
        guard !isAwake, !isWakingUp else { return }
        isWakingUp = true
        if calendarAutomationModel?.isSilentModeActive != true {
            await coordinator.prewarmVoiceSession()
        }
        isAwake = true
        isWakingUp = false
        if isInBackground {
            // Backgrounded while pre-warming: release the warmed voice again.
            await enterBackground().value
        } else if supportsContinuousExperience {
            startContinuousExperience()
        }
    }

    /// Starts the owner-approved kiosk loop. One usable face arms one welcome;
    /// the monitor must then observe the configured continuous absence interval
    /// before another welcome can be armed.
    func startContinuousExperience() {
        guard supportsContinuousExperience, continuousExperienceTask == nil,
              !isInBackground,
              let visitorPresenceMonitor else { return }

        isAwake = true
        resetContinuousFaults()
        errorMessage = nil
        isContinuousExperienceRunning = true
        continuousExperienceGeneration &+= 1
        let acceptedGeneration = continuousExperienceGeneration
        let resumesDeparture = consumeInterruptedDeparture()
        startVitalityRefresh(generation: acceptedGeneration)
        let predecessor = continuousExperienceTeardownTask
        continuousExperienceTask = Task { [weak self, storeArrivalVitalityService] in
            if let predecessor {
                await predecessor.value
            }
            guard !Task.isCancelled else { return }

            let recordDiagnostic:
                @MainActor (ContinuousExperienceDiagnostic) -> Void = {
                    [weak self] diagnostic in
                    self?.recordContinuousExperienceDiagnostic(diagnostic)
                }

            var resumeDeparture = resumesDeparture
            while !Task.isCancelled {
                guard self != nil else { break }
                var stage = ContinuousExperienceStage.waitForArrival
                if !resumeDeparture {
                    self?.recordContinuousExperienceDiagnostic(.stageStarted(stage))
                    await self?.refreshEnrollmentSummary()
                    try? Task.checkCancellation()
                    guard !Task.isCancelled else { break }

                    do {
                        try await Self.runContinuousOperation(
                            .waitForArrival,
                            record: recordDiagnostic
                        ) {
                            try await visitorPresenceMonitor.waitForVisitor(
                                onGuidanceChange: { [weak self] guidance in
                                    await MainActor.run { [weak self] in
                                        guard let self,
                                              self.continuousExperienceGeneration == acceptedGeneration else {
                                            return
                                        }
                                        self.visitorPresenceGuidance = guidance
                                    }
                                },
                                onFramesFlowing: { [weak self] in
                                    await self?.cameraFramesFlowed(generation: acceptedGeneration)
                                }
                            )
                        }
                        self?.visitorPresenceGuidance = .none
                    } catch is CancellationError {
                        self?.visitorPresenceGuidance = .none
                        break
                    } catch {
                        self?.visitorPresenceGuidance = .none
                        guard !Task.isCancelled else { break }
                        self?.recordContinuousExperienceDiagnostic(.stageFailed(.waitForArrival))
                        await visitorPresenceMonitor.stop()
                        let failure = error as? VisitorPresenceMonitoringError
                        let isDenied = failure == .cameraPermissionDenied
                        guard let delay = self?.registerFailure(
                            at: .waitForArrival,
                            message: isDenied
                                ? Self.cameraPermissionMessage
                                : Self.automaticFailureMessage,
                            showsAtOnce: isDenied || failure == .stalled,
                            clearsWhenFramesFlow: true,
                            generation: acceptedGeneration
                        ), await Self.backOff(delay) else { break }
                        continue
                    }
                    self?.cameraFramesFlowed(generation: acceptedGeneration)
                    guard !Task.isCancelled else { break }

                    if let vitalityService = storeArrivalVitalityService {
                        let update = await vitalityService.recordArrival()
                        guard !Task.isCancelled else { break }
                        self?.applyArrivalVitality(update.vitality)
                    }

                    stage = .welcomeIdentityAndVoice
                    self?.recordContinuousExperienceDiagnostic(.stageStarted(stage))
                    guard self != nil else { break }

                    let welcomeFailure: (
                        message: String, showsAtOnce: Bool, clearsWhenFramesFlow: Bool
                    )?
                    do {
                        let didWelcome = try await self?.runAutomaticWelcome(
                            recordDiagnostic: recordDiagnostic
                        )
                        if didWelcome == true {
                            self?.stageSucceeded(.welcomeIdentityAndVoice)
                        }
                        welcomeFailure = nil
                    } catch is CancellationError {
                        break
                    } catch IdentityRecognitionError.cameraStalled {
                        welcomeFailure = (Self.automaticFailureMessage, true, true)
                    } catch OpenAIRealtimeAdapterError.startTimedOut,
                            GeminiLiveAdapterError.startTimedOut {
                        welcomeFailure = (Self.voiceStartErrorMessage, true, false)
                    } catch {
                        welcomeFailure = (Self.automaticFailureMessage, false, false)
                    }
                    if let welcomeFailure {
                        guard !Task.isCancelled else { break }
                        self?.recordContinuousExperienceDiagnostic(.stageFailed(.welcomeIdentityAndVoice))
                        if self?.canEndSession == true {
                            try? await self?.finishAutomaticVisit()
                        }
                        await visitorPresenceMonitor.stop()
                        guard let delay = self?.registerFailure(
                            at: .welcomeIdentityAndVoice,
                            message: welcomeFailure.message,
                            showsAtOnce: welcomeFailure.showsAtOnce,
                            clearsWhenFramesFlow: welcomeFailure.clearsWhenFramesFlow,
                            generation: acceptedGeneration
                        ), await Self.backOff(delay) else { break }
                        continue
                    }
                    guard !Task.isCancelled else { break }
                }
                resumeDeparture = false

                stage = .waitForDeparture
                self?.recordContinuousExperienceDiagnostic(.stageStarted(stage))
                do {
                    try await self?.waitForDepartureAndRefreshVitality(
                        monitor: visitorPresenceMonitor,
                        service: storeArrivalVitalityService,
                        generation: acceptedGeneration,
                        recordDiagnostic: recordDiagnostic
                    )
                } catch is CancellationError {
                    break
                } catch {
                    guard !Task.isCancelled else { break }
                    self?.recordContinuousExperienceDiagnostic(.stageFailed(stage))
                    await visitorPresenceMonitor.stop()
                    // Never a departure: the conversation stays as it is.
                    self?.isDepartureInterrupted = true
                    let isDenied = (error as? VisitorPresenceMonitoringError)
                        == .cameraPermissionDenied
                    guard let delay = self?.registerFailure(
                        at: .waitForDeparture,
                        message: isDenied
                            ? Self.cameraPermissionMessage
                            : Self.automaticFailureMessage,
                        showsAtOnce: true,
                        clearsWhenFramesFlow: true,
                        generation: acceptedGeneration
                    ), await Self.backOff(delay) else { break }
                    resumeDeparture = self?.consumeInterruptedDeparture() ?? false
                    continue
                }
                guard !Task.isCancelled else { break }

                stage = .finishSession
                self?.recordContinuousExperienceDiagnostic(.stageStarted(stage))
                do {
                    try await Self.runContinuousOperation(
                        .finishSession,
                        record: recordDiagnostic
                    ) { [weak self] in
                        guard let self else { throw CancellationError() }
                        try await self.finishAutomaticVisit()
                    }
                    self?.stageSucceeded(.finishSession)
                } catch is CancellationError {
                    break
                } catch {
                    guard !Task.isCancelled else { break }
                    self?.recordContinuousExperienceDiagnostic(.stageFailed(.finishSession))
                    await visitorPresenceMonitor.stop()
                    guard let delay = self?.registerFailure(
                        at: .finishSession,
                        message: Self.automaticFailureMessage,
                        showsAtOnce: false,
                        clearsWhenFramesFlow: false,
                        generation: acceptedGeneration
                    ), await Self.backOff(delay) else { break }
                    // Retry this visit's end; a new arrival cannot be greeted
                    // until the old session is over.
                    self?.isDepartureInterrupted = true
                    resumeDeparture = self?.consumeInterruptedDeparture() ?? false
                    continue
                }
            }

            if self?.continuousExperienceTeardownTask == nil {
                await visitorPresenceMonitor.stop()
            }
            self?.finishContinuousExperience(generation: acceptedGeneration)
        }
    }

    /// Counts one consecutive failure of `stage`, shows it when due, and
    /// returns the wait before the automatic retry.
    private func registerFailure(
        at stage: ContinuousExperienceStage,
        message: String,
        showsAtOnce: Bool,
        clearsWhenFramesFlow: Bool,
        generation: UInt64
    ) -> Duration? {
        guard continuousExperienceGeneration == generation else { return nil }
        let count = consecutiveFailures[stage, default: 0] + 1
        consecutiveFailures[stage] = count
        if showsAtOnce || count >= 3 {
            continuousFault = ContinuousFault(
                stage: stage,
                message: message,
                clearsWhenFramesFlow: clearsWhenFramesFlow
            )
            errorMessage = message
        }
        return Self.retryDelay(afterFailure: count, delays: retryDelays)
    }

    /// False when the loop was cancelled during the wait.
    private static func backOff(_ delay: Duration) async -> Bool {
        (try? await Task.sleep(for: delay)) != nil
    }

    private func stageSucceeded(_ stage: ContinuousExperienceStage) {
        consecutiveFailures[stage] = nil
        if continuousFault?.stage == stage {
            clearContinuousFault()
        }
    }

    private func cameraFramesFlowed(generation: UInt64) {
        guard continuousExperienceGeneration == generation else { return }
        consecutiveFailures[.waitForArrival] = nil
        consecutiveFailures[.waitForDeparture] = nil
        if continuousFault?.clearsWhenFramesFlow == true {
            clearContinuousFault()
        }
    }

    private func clearContinuousFault() {
        continuousFault = nil
        errorMessage = nil
    }

    private func resetContinuousFaults() {
        consecutiveFailures = [:]
        if continuousFault != nil {
            clearContinuousFault()
        }
    }

    private func consumeInterruptedDeparture() -> Bool {
        defer { isDepartureInterrupted = false }
        return isDepartureInterrupted && assistantState != .idle
    }

    private func recordContinuousExperienceDiagnostic(
        _ diagnostic: ContinuousExperienceDiagnostic
    ) {
        onContinuousExperienceDiagnostic(diagnostic)
    }

    private static func logContinuousExperienceDiagnostic(
        _ diagnostic: ContinuousExperienceDiagnostic
    ) {
        switch diagnostic {
        case let .stageStarted(stage):
            continuousExperienceLogger.info(
                "continuous stage started: \(stage.rawValue, privacy: .public)"
            )
        case let .stageFailed(stage):
            continuousExperienceLogger.error(
                "continuous stage failed: \(stage.rawValue, privacy: .public)"
            )
        case let .operationStarted(operation):
            continuousExperienceLogger.info(
                "continuous operation started: \(operation.rawValue, privacy: .public)"
            )
        case let .operationSucceeded(operation):
            continuousExperienceLogger.info(
                "continuous operation succeeded: \(operation.rawValue, privacy: .public)"
            )
        case let .operationCancelled(operation):
            continuousExperienceLogger.notice(
                "continuous operation cancelled: \(operation.rawValue, privacy: .public)"
            )
        case let .operationFailed(operation):
            continuousExperienceLogger.error(
                "continuous operation failed: \(operation.rawValue, privacy: .public)"
            )
        case let .rearmed(reason):
            continuousExperienceLogger.notice(
                "continuous re-armed: \(reason.rawValue, privacy: .public)"
            )
        }
    }

    private static func runContinuousOperation<Value>(
        _ operation: ContinuousExperienceOperation,
        record: @MainActor (ContinuousExperienceDiagnostic) -> Void,
        action: () async throws -> Value
    ) async throws -> Value {
        record(.operationStarted(operation))
        do {
            let value = try await action()
            record(.operationSucceeded(operation))
            return value
        } catch let cancellation as CancellationError {
            record(.operationCancelled(operation))
            throw cancellation
        } catch {
            if Task.isCancelled {
                record(.operationCancelled(operation))
                throw CancellationError()
            }
            record(.operationFailed(operation))
            throw error
        }
    }

    func stopContinuousExperience() {
        continuousExperienceGeneration &+= 1
        isContinuousExperienceRunning = false
        visitorPresenceGuidance = .none
        resetContinuousFaults()
        vitalityRefreshTask?.cancel()
        vitalityRefreshTask = nil
        guard continuousExperienceTask != nil else { return }
        guard let visitorPresenceMonitor else {
            continuousExperienceTask?.cancel()
            continuousExperienceTask = nil
            return
        }
        let activeTask = continuousExperienceTask
        _ = scheduleContinuousExperienceTeardown(
            monitor: visitorPresenceMonitor,
            activeTask: activeTask
        )
        activeTask?.cancel()
        continuousExperienceTask = nil
    }

    /// Reentering the ready route resumes an already-awake kiosk after any
    /// previous teardown. A fresh launch still waits for manual wake-up.
    func resumeContinuousExperienceIfAwake() async {
        guard supportsContinuousExperience, isAwake,
              !isContinuousExperienceRunning else { return }
        let acceptedGeneration = continuousExperienceGeneration
        await continuousExperienceTeardownTask?.value
        guard !Task.isCancelled,
              continuousExperienceGeneration == acceptedGeneration,
              isAwake else { return }
        startContinuousExperience()
    }

    /// Serializes the UI's stop-then-start retry sequence. The old generation
    /// must finish monitor teardown before a new presence wait can begin.
    func restartContinuousExperience() async {
        stopContinuousExperience()
        let acceptedGeneration = continuousExperienceGeneration
        if let teardown = continuousExperienceTeardownTask {
            await teardown.value
        }
        guard !Task.isCancelled,
              continuousExperienceGeneration == acceptedGeneration else {
            return
        }
        startContinuousExperience()
    }

    /// Quiesces the kiosk before an operator changes member-memory consent or
    /// clears a member's local memory. The continuous presence loop is stopped
    /// and fully torn down first so a late arrival cannot start a voice session
    /// while the storage mutation is in flight. The coordinator then cancels
    /// any startup/voice work, invalidates its session-bound memory context,
    /// and returns the hardware home. A failed shutdown leaves the caller
    /// unable to report the storage mutation as successful.
    func prepareForMemberMemoryMutation() async -> Bool {
        stopContinuousExperience()
        if let teardown = continuousExperienceTeardownTask {
            await teardown.value
        }

        guard !Task.isCancelled else { return false }

        let coordinator = coordinator
        let hardware = hardware
        let shutdownTask = Task {
            try await coordinator.prepareForMemberMemoryMutation()
        }

        // MockHardwareControlPort waits for an explicit Home confirmation in
        // the same way as the Simulator's existing end-session flow. Keep a
        // watcher alive until the coordinator has either requested Home or
        // finished an idle/no-op shutdown, then cancel it deterministically.
        let homeCompletionTask = Task {
            while !Task.isCancelled {
                if await hardware.hasPendingReturnHome {
                    await hardware.completeCurrentOrNextReturnHome()
                    return
                }
                await Task.yield()
            }
        }

        do {
            try await withTaskCancellationHandler(operation: {
                try await shutdownTask.value
            }, onCancel: {
                shutdownTask.cancel()
            })
            homeCompletionTask.cancel()
            await homeCompletionTask.value
            return !Task.isCancelled
        } catch {
            shutdownTask.cancel()
            _ = try? await shutdownTask.value
            homeCompletionTask.cancel()
            await homeCompletionTask.value
            return false
        }
    }

    /// iOS is about to suspend the app: the camera, audio unit and provider
    /// socket cannot survive that, so stop the loop and end the session without
    /// a departure. Synchronous bookkeeping keeps quick phase flips ordered.
    @discardableResult
    func enterBackground() -> Task<Void, Never> {
        guard supportsContinuousExperience else { return Task {} }
        isInBackground = true
        lifecycleGeneration &+= 1
        stopContinuousExperience()
        let predecessor = backgroundShutdownTask
        let shutdown = Task { [weak self] in
            await predecessor?.value
            await self?.endSessionForBackground()
        }
        backgroundShutdownTask = shutdown
        return shutdown
    }

    /// Resumes an awake kiosk once the background shutdown has finished. The
    /// settings sheet resumes by itself when it is dismissed.
    @discardableResult
    func returnToForeground(isHomeSettingsPresented: Bool) -> Task<Void, Never> {
        guard isInBackground else { return Task {} }
        isInBackground = false
        lifecycleGeneration &+= 1
        let acceptedGeneration = lifecycleGeneration
        let shutdown = backgroundShutdownTask
        return Task { [weak self] in
            await shutdown?.value
            guard let self,
                  self.lifecycleGeneration == acceptedGeneration,
                  !isHomeSettingsPresented else { return }
            await self.resumeContinuousExperienceIfAwake()
        }
    }

    private func endSessionForBackground() async {
        // An end already in flight owns the return-home transaction.
        if isEndSessionPending {
            await actionTask?.value
        }
        _ = await prepareForMemberMemoryMutation()
        receive(await coordinator.state)
    }

    private func scheduleContinuousExperienceTeardown(
        monitor: any VisitorPresenceMonitoringPort,
        activeTask: Task<Void, Never>? = nil
    ) -> Task<Void, Never> {
        let predecessor = continuousExperienceTeardownTask
        continuousExperienceTeardownGeneration &+= 1
        let acceptedGeneration = continuousExperienceTeardownGeneration
        let teardown = Task { [weak self] in
            await predecessor?.value
            await monitor.stop()
            await activeTask?.value
            self?.finishContinuousExperienceTeardown(
                generation: acceptedGeneration
            )
        }
        continuousExperienceTeardownTask = teardown
        return teardown
    }

    private func finishContinuousExperienceTeardown(generation: UInt64) {
        guard continuousExperienceTeardownGeneration == generation else {
            return
        }
        continuousExperienceTeardownTask = nil
    }

    private func finishContinuousExperience(generation: UInt64) {
        guard continuousExperienceGeneration == generation else { return }
        isContinuousExperienceRunning = false
        continuousExperienceTask = nil
        vitalityRefreshTask?.cancel()
        vitalityRefreshTask = nil
    }

    private func waitForDepartureAndRefreshVitality(
        monitor: any VisitorPresenceMonitoringPort,
        service: StoreArrivalVitalityService?,
        generation: UInt64,
        recordDiagnostic:
            @MainActor (ContinuousExperienceDiagnostic) -> Void
    ) async throws {
        isWaitingForDeparture = true
        manualRearmRequested = false
        defer { isWaitingForDeparture = false }

        let rearmReason: RearmReason? = try await Self.runContinuousOperation(
            .waitForDeparture,
            record: recordDiagnostic
        ) {
            let onFramesFlowing: @Sendable () async -> Void = { [weak self] in
                await self?.cameraFramesFlowed(generation: generation)
            }
            return try await withThrowingTaskGroup(of: RearmReason?.self) { group in
                let coordinator = self.coordinator
                group.addTask {
                    try await monitor.waitForDeparture(
                        allowsPersonChangeDetection: {
                            await coordinator.canEndWithoutTruncatingVoice
                        },
                        onFramesFlowing: onFramesFlowing
                    )
                    return nil
                }
                group.addTask { @MainActor [weak self] in
                    try await self?.awaitRearmReason()
                }
                // First finisher wins; leaving the scope cancels and awaits the
                // other child, and a non-cancellation departure error rethrows.
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
        }
        try Task.checkCancellation()

        if let rearmReason {
            // No confirmed departure: leave the arrival de-duplicator armed.
            recordDiagnostic(.rearmed(rearmReason))
            return
        }

        guard let service else { return }
        let vitality = await service.markDeparture()
        try Task.checkCancellation()
        applyArrivalVitality(vitality)
    }

    /// Returns when an ended session should re-arm arrival detection.
    /// ponytail: polling; switch to state-stream driven if this ever matters
    private func awaitRearmReason() async throws -> RearmReason {
        var idleSince: ContinuousClock.Instant?
        let poll = min(rearmDelay, .milliseconds(100))
        while true {
            try await Task.sleep(for: poll)
            guard assistantState == .idle else {
                idleSince = nil
                manualRearmRequested = false
                continue
            }
            if manualRearmRequested { return .manual }
            let start = idleSince ?? .now
            idleSince = start
            if ContinuousClock.now - start >= rearmDelay { return .timeout }
        }
    }

    /// Tap-to-rearm. Only effective while the loop waits for departure and the
    /// session has already ended; otherwise a no-op.
    func rearmContinuousExperience() {
        guard isWaitingForDeparture, assistantState == .idle else { return }
        manualRearmRequested = true
    }

    private func startVitalityRefresh(generation: UInt64) {
        guard let service = storeArrivalVitalityService,
              vitalityRefreshTask == nil else { return }

        vitalityRefreshTask = Task { [weak self, service] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }

                guard let self,
                      self.continuousExperienceGeneration == generation,
                      self.isContinuousExperienceRunning,
                      !Task.isCancelled else {
                    return
                }

                let vitality = await service.snapshot()
                guard !Task.isCancelled,
                      self.continuousExperienceGeneration == generation,
                      self.isContinuousExperienceRunning else {
                    return
                }
                self.applyArrivalVitality(vitality)
            }
        }
    }

    /// Refreshes the rolling window without adding an arrival. The timestamp
    /// overload keeps App tests deterministic and makes idle expiry explicit.
    func refreshArrivalVitality() async {
        guard let service = storeArrivalVitalityService else { return }
        let vitality = await service.snapshot()
        guard !Task.isCancelled else { return }
        applyArrivalVitality(vitality)
    }

    func refreshArrivalVitality(at time: Duration) async {
        guard let service = storeArrivalVitalityService else { return }
        let vitality = await service.snapshot(at: time)
        guard !Task.isCancelled else { return }
        applyArrivalVitality(vitality)
    }

    private func applyArrivalVitality(_ vitality: StoreArrivalVitality) {
        arrivalVitality = vitality
        avatarState = mapper.map(assistantState, vitality: vitality)
    }

    func refreshEnrollmentSummary() async {
        guard let identityEnrollmentSummary else {
            enrolledMemberCount = nil
            return
        }

        do {
            let count = try await identityEnrollmentSummary.enrolledMemberCount()
            guard !Task.isCancelled else { return }
            enrolledMemberCount = max(0, count)
        } catch is CancellationError {
            return
        } catch {
            enrolledMemberCount = nil
        }
    }

    /// Returns false when a session is still active and nothing was done.
    private func runAutomaticWelcome(
        recordDiagnostic:
            @MainActor (ContinuousExperienceDiagnostic) -> Void
    ) async throws -> Bool {
        guard assistantState == .idle else { return false }

        let shouldPrewarmVoice = calendarAutomationModel?.isSilentModeActive != true
        let prewarmTask: Task<Void, Never>? = shouldPrewarmVoice
            ? Task { [coordinator] in
                await coordinator.prewarmVoiceSession()
            }
            : nil

        let detected = try await Self.runContinuousOperation(
            .confirmPresence,
            record: recordDiagnostic
        ) {
            try await coordinator.confirmPresence(direction: .center)
        }
        receive(detected)

        let recognizing = try await Self.runContinuousOperation(
            .orientToVisitor,
            record: recordDiagnostic
        ) {
            let orientationTask = Task {
                try await coordinator.beginOrientation()
            }
            await hardware.completeCurrentOrNextRotation()
            return try await withTaskCancellationHandler(operation: {
                try await orientationTask.value
            }, onCancel: {
                orientationTask.cancel()
            })
        }
        receive(recognizing)

        let result = try await Self.runContinuousOperation(
            .recognizeVisitor,
            record: recordDiagnostic
        ) {
            try await coordinator.recognizeVisitor()
        }
        try Task.checkCancellation()
        receive(await coordinator.state)
        await applyRecognitionResult(result)
        _ = await authorizationRegistrationTask?.value
        try Task.checkCancellation()
        _ = await prewarmTask?.value

        let speaking = try await Self.runContinuousOperation(
            .startVoiceSession,
            record: recordDiagnostic
        ) {
            do {
                return try await coordinator.startVoiceSession(direction: .general)
            } catch let error as VoiceSessionAuthorizationError {
                guard error == .authorizationRequired else { throw error }
                await onAuthorizationRequired()
                throw CancellationError()
            }
        }
        try Task.checkCancellation()
        receive(speaking)
        let calendarResolution = await coordinator.activeCalendarResolution
        calendarAutomationModel?.applyVisitResolution(calendarResolution)
        if calendarResolution.triggersCelebrationEvent {
            pendingAvatarEvent = eventMapper.map(.goalAchieved)
        }
        if let birthdaySubtitle = calendarResolution.birthdaySubtitle {
            visitorGreeting = birthdaySubtitle
        } else if calendarResolution.voiceDirectives.isTrialDay {
            visitorGreeting = "歡迎參加 Curves 體驗日！"
        }
        return true
    }

    private func finishAutomaticVisit() async throws {
        guard canEndSession else { return }
        // Face presence is required for interaction: once continuous absence or
        // person change is confirmed, immediately stop active voice and return idle.
        endSession(cause: .visitorLeft, protectsVoiceOutput: false)
        await hardware.completeCurrentOrNextReturnHome()

        // Wait for the end action itself: a failed end never publishes idle.
        await actionTask?.value
        try Task.checkCancellation()
        let state = await coordinator.state
        guard state == .idle else { throw VisitorPresenceMonitoringError.failed }
        receive(state)
    }

    /// The Simulator exposes each lifecycle event as an explicit action. A
    /// pending action closes the small async gap between `emit` and the
    /// coordinator's state stream so a fast repeated tap cannot duplicate it.
    var canSimulateUserSpeechStarted: Bool {
        hasArtificialVoiceControls && assistantState == .speaking && pendingAction == nil
    }

    var canSimulateUserSpeechEnded: Bool {
        hasArtificialVoiceControls && assistantState == .listening && pendingAction == nil
    }

    var canSimulateResponseReady: Bool {
        hasArtificialVoiceControls && assistantState == .thinking && pendingAction == nil
    }

    var canSimulateVoiceFailure: Bool {
        guard hasArtificialVoiceControls else { return false }
        return switch assistantState {
        case .speaking, .listening, .thinking:
            pendingAction == nil
        default:
            false
        }
    }

    /// Confirms a visitor and preserves the selected direction in Domain state.
    func confirm(direction: PresenceDirection) {
        guard canConfirmPresence else { return }
        let operationID = beginAction(.confirmingPresence)
        visitorGreeting = nil
        pendingAvatarEvent = nil
        let coordinator = coordinator
        actionTask = Task { [weak self] in
            do {
                let nextState = try await coordinator.confirmPresence(direction: direction)
                guard !Task.isCancelled else { return }
                guard let self else { return }
                self.receive(nextState)
                self.finishAction(operationID)
            } catch {
                guard !Task.isCancelled else { return }
                self?.failAction(
                    message: "無法確認來訪者，請再試一次。",
                    operationID: operationID
                )
            }
        }
    }

    /// Starts the coordinator's arrival-gated orientation operation.
    func begin() {
        guard canBeginRotation else { return }
        let operationID = beginAction(.beginningRotation)
        let coordinator = coordinator
        actionTask = Task { [weak self] in
            do {
                let nextState = try await coordinator.beginOrientation()
                guard !Task.isCancelled else { return }
                guard let self else { return }
                self.receive(nextState)
                self.finishAction(operationID)
            } catch {
                guard !Task.isCancelled else { return }
                self?.failAction(
                    message: "轉向失敗，請再試一次。",
                    operationID: operationID
                )
            }
        }
    }

    /// Releases the mock adapter's pending arrival without inventing a delay.
    func completeArrival() {
        guard canCompleteRotation else { return }
        pendingAction = .completingRotation
        let hardware = hardware
        Task {
            await hardware.completeCurrentOrNextRotation()
        }
    }

    /// Starts recognition and explicitly completes the deterministic mock.
    ///
    /// The bounded yield loop observes the adapter's pending continuation
    /// without introducing wall-clock delays. The selected result is kept
    /// entirely inside this Simulator model; the UI only sees generic copy and
    /// a Presentation-owned event command.
    func resolveVisitor(_ choice: VisitorIdentityChoice) {
        guard canResolveVisitor, let identity = manualIdentity else { return }
        let operationID = beginAction(.resolvingVisitor)

        let coordinator = coordinator
        actionTask = Task { [weak self] in
            let recognitionTask = Task {
                try await coordinator.recognizeVisitor()
            }

            do {
                var requestIsPending = false
                for _ in 0 ..< Self.maxPendingRequestYields {
                    guard !Task.isCancelled else {
                        recognitionTask.cancel()
                        self?.finishAction(operationID)
                        return
                    }
                    if await identity.hasPendingRequest {
                        requestIsPending = true
                        break
                    }
                    await Task.yield()
                }

                guard requestIsPending else {
                    recognitionTask.cancel()
                    _ = try? await recognitionTask.value
                    guard !Task.isCancelled else {
                        self?.finishAction(operationID)
                        return
                    }
                    self?.failAction(
                        message: "無法確認訪客身分，請再試一次。",
                        operationID: operationID
                    )
                    return
                }

                await identity.complete(with: Self.result(for: choice))
                let result = try await recognitionTask.value
                guard !Task.isCancelled else {
                    self?.finishAction(operationID)
                    return
                }
                guard let self else { return }
                await self.applyRecognitionResult(result)
                self.finishAction(operationID)
            } catch is CancellationError {
                recognitionTask.cancel()
                if Task.isCancelled {
                    self?.finishAction(operationID)
                } else {
                    self?.failAction(
                        message: "無法確認訪客身分，請再試一次。",
                        operationID: operationID
                    )
                }
            } catch {
                guard !Task.isCancelled else {
                    self?.finishAction(operationID)
                    return
                }
                self?.failAction(
                    message: "無法確認訪客身分，請再試一次。",
                    operationID: operationID
                )
            }
        }
    }

    /// Runs the coordinator's concrete identity port without Simulator result
    /// injection. This is used only by the Debug-Live 44B pilot composition.
    func recognizeVisitor() {
        guard canResolveVisitor, manualIdentity == nil else { return }
        let operationID = beginAction(.resolvingVisitor)
        let coordinator = coordinator

        actionTask = Task { [weak self] in
            do {
                let result = try await coordinator.recognizeVisitor()
                guard !Task.isCancelled, let self else {
                    self?.finishAction(operationID)
                    return
                }
                await self.applyRecognitionResult(result)
                self.finishAction(operationID)
            } catch is CancellationError {
                self?.finishAction(operationID)
            } catch {
                guard !Task.isCancelled else {
                    self?.finishAction(operationID)
                    return
                }
                self?.failAction(
                    message: "無法確認訪客身分，請再試一次。",
                    operationID: operationID
                )
            }
        }
    }

    /// Starts the voice session. In Mock mode, the optional controls keep the
    /// deterministic readiness boundary explicit; Live mode simply awaits the
    /// coordinator's provider-owned startup.
    func startVoiceSession(
        direction: ConversationDirectionChoice = .general
    ) {
        guard canStartVoiceSession else { return }
        let operationID = beginAction(.startingVoice)

        let coordinator = coordinator
        let authorizationRegistrationTask = authorizationRegistrationTask
        let controls = voiceSimulationControls
        let applicationDirection = direction.applicationDirection
        actionTask = Task { [weak self] in
            _ = await authorizationRegistrationTask?.value

            if let controls {
                let startTask = Task {
                    try await coordinator.startVoiceSession(direction: applicationDirection)
                }

                do {
                    let requestIsPending = try await withTaskCancellationHandler(
                        operation: {
                            var pending = false
                            for _ in 0 ..< Self.maxPendingRequestYields {
                                try Task.checkCancellation()
                                if await controls.hasPendingStart() {
                                    pending = true
                                    break
                                }
                                await Task.yield()
                            }
                            return pending
                        },
                        onCancel: {
                            startTask.cancel()
                        }
                    )

                    guard requestIsPending else {
                        startTask.cancel()
                        let result = await startTask.result
                        if case let .failure(error) = result,
                           let authorizationError = error as? VoiceSessionAuthorizationError,
                           authorizationError == .authorizationRequired {
                            guard !Task.isCancelled else {
                                self?.finishAction(operationID)
                                return
                            }
                            await self?.onAuthorizationRequired()
                            self?.finishAction(operationID)
                            return
                        }
                        guard !Task.isCancelled else {
                            self?.finishAction(operationID)
                            return
                        }
                        self?.failAction(
                            message: Self.voiceStartErrorMessage,
                            operationID: operationID
                        )
                        return
                    }

                    try Task.checkCancellation()
                    await controls.completeStart()
                    _ = try await withTaskCancellationHandler(
                        operation: {
                            try await startTask.value
                        },
                        onCancel: {
                            startTask.cancel()
                        }
                    )
                    guard !Task.isCancelled else {
                        self?.finishAction(operationID)
                        return
                    }
                    // The coordinator's state stream publishes `speaking`; the
                    // model intentionally does not own or mutate Domain state.
                } catch let error as VoiceSessionAuthorizationError {
                    startTask.cancel()
                    _ = try? await startTask.value
                    guard error == .authorizationRequired, !Task.isCancelled else {
                        self?.finishAction(operationID)
                        return
                    }
                    await self?.onAuthorizationRequired()
                    self?.finishAction(operationID)
                } catch is CancellationError {
                    startTask.cancel()
                    _ = try? await startTask.value
                    self?.finishAction(operationID)
                } catch {
                    startTask.cancel()
                    _ = try? await startTask.value
                    guard !Task.isCancelled else {
                        self?.finishAction(operationID)
                        return
                    }
                    self?.failAction(
                        message: Self.voiceStartErrorMessage,
                        operationID: operationID
                    )
                }
                return
            }

            do {
                _ = try await coordinator.startVoiceSession(direction: applicationDirection)
                guard !Task.isCancelled else {
                    self?.finishAction(operationID)
                    return
                }
            } catch let error as VoiceSessionAuthorizationError {
                guard error == .authorizationRequired, !Task.isCancelled else {
                    self?.finishAction(operationID)
                    return
                }
                await self?.onAuthorizationRequired()
                self?.finishAction(operationID)
            } catch is CancellationError {
                self?.finishAction(operationID)
            } catch {
                guard !Task.isCancelled else {
                    self?.finishAction(operationID)
                    return
                }
                self?.failAction(
                    message: Self.voiceStartErrorMessage,
                    operationID: operationID
                )
            }
        }
    }

    /// Starts the shared timeout/person-left end-session action. A normal
    /// Simulator action may be interrupted. The coordinator owns cancellation
    /// of its child operation so the old App wrapper is not cancelled first
    /// (which could otherwise recover orientation before `endSession` obtains
    /// the actor); generation checks keep that wrapper from writing stale UI.
    func endSession(
        cause: EndSessionCause,
        protectsVoiceOutput: Bool = false
    ) {
        guard canEndSession else { return }
        let operationID = beginEndAction(.ending(cause))
        let coordinator = coordinator
        let hardware = hardware
        actionTask = Task { [weak self] in
            let endTask = Task {
                if protectsVoiceOutput {
                    return try await coordinator
                        .endSessionAfterCurrentVoiceTurnCompletes()
                }
                return try await coordinator.endSession()
            }

            do {
                let requestIsPending = try await withTaskCancellationHandler(
                    operation: {
                        try await Self.waitForReturnHome(
                            hardware: hardware,
                            maxYields: Self.maxPendingRequestYields
                        )
                    },
                    onCancel: {
                        endTask.cancel()
                    }
                )

                if requestIsPending {
                    guard !Task.isCancelled else {
                        endTask.cancel()
                        _ = try? await endTask.value
                        self?.finishAction(operationID)
                        return
                    }
                    self?.markReturningHome(cause: cause, operationID: operationID)
                }

                _ = try await withTaskCancellationHandler(
                    operation: {
                        try await endTask.value
                    },
                    onCancel: {
                        endTask.cancel()
                    }
                )
                guard !Task.isCancelled else {
                    self?.finishAction(operationID)
                    return
                }
                self?.finishAction(operationID)
            } catch is CancellationError {
                endTask.cancel()
                _ = try? await endTask.value
                self?.finishAction(operationID)
            } catch {
                endTask.cancel()
                _ = try? await endTask.value
                guard !Task.isCancelled else {
                    self?.finishAction(operationID)
                    return
                }
                self?.failAction(
                    message: Self.returnHomeErrorMessage,
                    operationID: operationID
                )
            }
        }
    }

    /// Confirms the MockHardware adapter's explicit Home arrival.
    func completeReturnHome() {
        guard canCompleteReturnHome else { return }
        let hardware = hardware
        Task {
            await hardware.completeReturnHome()
        }
    }

    /// Injects an App-local Home failure; coordinator state and context remain
    /// untouched so the end action can be retried.
    func failReturnHome() {
        guard canFailReturnHome else { return }
        let hardware = hardware
        Task {
            await hardware.failPendingReturnHome(
                with: SimulatedReturnHomeError.injected
            )
        }
    }

    /// Emits `UserSpeechStarted` only while Lumi is speaking.
    func simulateUserSpeechStarted() {
        guard canSimulateUserSpeechStarted else { return }
        emitVoiceEvent(.userSpeechStarted, pendingAction: .userSpeechStarted)
    }

    /// Emits `UserSpeechEnded` only while Lumi is listening.
    func simulateUserSpeechEnded() {
        guard canSimulateUserSpeechEnded else { return }
        emitVoiceEvent(.userSpeechEnded, pendingAction: .userSpeechEnded)
    }

    /// Emits `ResponseReady` only while Lumi is thinking.
    func simulateResponseReady() {
        guard canSimulateResponseReady else { return }
        emitVoiceEvent(.responseReady, pendingAction: .responseReady)
    }

    /// Injects a payload-free voice failure while preserving the semantic
    /// state. Adapter details never cross this App-side retry message.
    func simulateVoiceFailure() {
        guard canSimulateVoiceFailure else { return }
        let operationID = beginAction(.voiceFailure)
        guard let controls = voiceSimulationControls else { return }
        actionTask = Task { [weak self] in
            await controls.emit(.failure)
            guard !Task.isCancelled else {
                self?.finishAction(operationID)
                return
            }
            self?.failAction(
                message: Self.voiceRetryErrorMessage,
                operationID: operationID
            )
        }
    }

    /// Delivers the next event to the Avatar and clears it immediately.
    @discardableResult
    func consumeAvatarEvent() -> AvatarEventCommand? {
        defer { pendingAvatarEvent = nil }
        return pendingAvatarEvent
    }

    private func subscribeToStateUpdates() {
        let coordinator = coordinator
        stateUpdatesTask = Task { [weak self] in
            let updates = await coordinator.stateUpdates()
            for await nextState in updates {
                guard !Task.isCancelled else { return }
                self?.receive(nextState)
            }
        }
    }

    private func subscribeToAuthorizationUpdates() {
        let coordinator = coordinator
        let registrationTask = Task {
            await coordinator.authorizationRequiredUpdates()
        }
        authorizationRegistrationTask = registrationTask
        authorizationUpdatesTask = Task { [weak self] in
            let updates = await registrationTask.value
            for await _ in updates {
                guard !Task.isCancelled else { return }
                guard let self else { return }
                await self.onAuthorizationRequired()
            }
        }
    }

    private func subscribeToConversationEndRequests() {
        let coordinator = coordinator
        conversationEndUpdatesTask = Task { [weak self] in
            let updates = await coordinator.conversationEndRequests()
            for await _ in updates {
                guard !Task.isCancelled else { return }
                guard let self else { return }
                guard self.canEndSession else { continue }

                // The coordinator has already stopped voice and emitted this
                // payload-free signal. Reuse the normal end-session path so
                // the mock and physical hardware both confirm Home before the
                // state becomes idle. The continuous loop remains in its
                // existing waitForDeparture stage, so presence cannot trigger
                // an immediate re-greeting.
                self.endSession(cause: .conversationEnded)
                await self.hardware.completeCurrentOrNextReturnHome()
            }
        }
    }

    private func receive(_ state: AssistantState) {
        let previousState = assistantState
        assistantState = state
        avatarState = mapper.map(state, vitality: arrivalVitality)

        if state == .idle, previousState != .idle {
            visitorGreeting = nil
            errorMessage = continuousFault?.message
            pendingAvatarEvent = nil
            calendarAutomationModel?.clearVisitBanners()
        }

        switch state {
        case .idle:
            recognitionDisplayStatus = .waiting
            activeSpokenLabel = nil
            activeWeeklyMeetingDayCount = nil
            isEnrollmentVoiceActive = false
        case .recognizing:
            recognitionDisplayStatus = .recognizing
            isEnrollmentVoiceActive = false
        case .greeting, .speaking, .listening, .thinking:
            isEnrollmentVoiceActive = (recognitionDisplayStatus == .unknown)
        default:
            isEnrollmentVoiceActive = false
        }

        switch (pendingAction, state) {
        case (.startingVoice, .speaking),
             (.userSpeechStarted, .listening),
             (.userSpeechEnded, .thinking),
             (.responseReady, .speaking):
            // State changes are observed from the coordinator stream. This
            // clears only the matching pending action; no Domain state is
            // duplicated in the model.
            pendingAction = nil
        default:
            break
        }
    }

    private func applyRecognitionResult(_ result: RecognitionResult) async {
        switch result {
        case let .known(memberID, _):
            recognitionDisplayStatus = .known
            activeWeeklyMeetingDayCount = await coordinator.activeWeeklyMeetingDayCount
            if let memberAddress = await memberAddressResolver(memberID) {
                activeSpokenLabel = memberAddress.spokenLabel
                visitorGreeting = "\(memberAddress.spokenLabel)，歡迎回來～"
            } else {
                activeSpokenLabel = nil
                visitorGreeting = "歡迎回來～"
            }
            pendingAvatarEvent = eventMapper.map(.memberRecognized)
        case .unknown:
            recognitionDisplayStatus = .unknown
            activeSpokenLabel = nil
            activeWeeklyMeetingDayCount = nil
            visitorGreeting = "嗨，歡迎妳！"
            pendingAvatarEvent = nil
        }
    }

    private static func result(for choice: VisitorIdentityChoice) -> RecognitionResult {
        switch choice {
        case .known:
            debugKnownResult
        case .unknown:
            .unknown
        }
    }

    @discardableResult
    private func beginAction(_ action: PendingAction) -> UInt64 {
        actionGeneration &+= 1
        actionTask?.cancel()
        pendingAction = action
        errorMessage = continuousFault?.message
        return actionGeneration
    }

    /// Starts EndSession without cancelling the caller wrapper. The
    /// coordinator's generation/cancelPendingOperations sequence must observe
    /// and stop the active operation as one actor-owned transaction.
    @discardableResult
    private func beginEndAction(_ action: PendingAction) -> UInt64 {
        actionGeneration &+= 1
        pendingAction = action
        errorMessage = continuousFault?.message
        return actionGeneration
    }

    private func finishAction(_ operationID: UInt64) {
        guard operationID == actionGeneration else { return }
        pendingAction = nil
        actionTask = nil
    }

    private func failAction(message: String, operationID: UInt64) {
        guard operationID == actionGeneration else { return }
        pendingAction = nil
        actionTask = nil
        errorMessage = message
    }

    private func markReturningHome(cause: EndSessionCause, operationID: UInt64) {
        guard operationID == actionGeneration else { return }
        pendingAction = .returningHome(cause)
    }

    private static func waitForReturnHome(
        hardware: MockHardwareControlPort,
        maxYields: Int
    ) async throws -> Bool {
        for _ in 0 ..< maxYields {
            try Task.checkCancellation()
            if await hardware.hasPendingReturnHome {
                return true
            }
            await Task.yield()
        }
        return false
    }

    private func emitVoiceEvent(
        _ event: VoiceSessionEvent,
        pendingAction: PendingAction
    ) {
        guard let controls = voiceSimulationControls else { return }
        let operationID = beginAction(pendingAction)
        actionTask = Task { [weak self] in
            await controls.emit(event)
            guard !Task.isCancelled else {
                self?.finishAction(operationID)
                return
            }
            // Successful lifecycle events clear any prior retry message. The
            // matching state stream update clears the pending action.
            self?.errorMessage = nil
        }
    }

    private static let automaticFailureMessage = "自動辨識暫時無法使用，請再試一次。"
    private static let cameraPermissionMessage = "請到「設定」開啟 Lumi 的相機權限。"
    private static let voiceStartErrorMessage = "語音啟動失敗，請再試一次。"
    private static let voiceRetryErrorMessage = "語音發生問題，請再試一次。"
    private static let returnHomeErrorMessage = "無法回到原位，請再試一次。"
}
