import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import LumiApplication
import LumiDomain
import LumiInfrastructure
import LumiPresentation

/// The non-view result of composing one compile-time App graph.
///
/// A Mock destination contains only deterministic in-process adapters. A Live
/// destination retains the one setup model that both root routing and the
/// semantic authorization callback use. An unavailable destination contains
/// only static copy and therefore cannot initialize authorization or voice
/// dependencies.
@MainActor
enum AppCompositionDestination {
    case mock(simulationModel: SessionSimulationModel)
    case live(
        setupModel: DeviceSetupModel,
        simulationModel: SessionSimulationModel,
        memberMemoryManagementModel: MemberMemoryManagementModel?,
        calendarAutomationModel: CalendarAutomationModel?,
        diagnosticLogExportModel: DiagnosticLogExportModel,
        quickInteractionModel: QuickInteractionModel? = nil
    )
    case unavailable(message: String)
}

/// Builds App destinations from a pure plan.
///
/// The closure is an App-internal test seam. Production uses the explicit
/// builder below; tests can record invocation and return a deterministic graph
/// without touching Keychain, network, WebRTC, or microphone services.
@MainActor
struct AppCompositionFactory {
    typealias Builder = @MainActor (AppCompositionPlan) -> AppCompositionDestination

    struct VoiceToolCapabilities: Equatable, Sendable {
        let enablesWeeklySummaryTool: Bool
        let enablesVisitorEnrollmentTools: Bool
        let enablesMemberMemoryTool: Bool
    }

    private let builder: Builder

    init(builder: Builder? = nil) {
        self.builder = builder ?? Self.productionBuilder
    }

    /// Member interaction memory and profile management are enabled for Live
    /// builds (`Debug-Live` and `Release-Live` / TestFlight) and remain absent
    /// in Mock compositions.
    static func memberMemoryManagementEnabled(for plan: AppCompositionPlan) -> Bool {
#if LUMI_LIVE
        if case .live = plan { return true }
#endif
        return false
    }

    /// Keeps synthetic exercise data out of the Debug-Live member-memory pilot.
    /// The capability plan is shared by composition and tests so a future Live
    /// wiring change cannot silently re-register the weekly-summary tool.
    static func voiceToolCapabilities(
        for plan: AppCompositionPlan
    ) -> VoiceToolCapabilities {
        guard case .live = plan else {
            return VoiceToolCapabilities(
                enablesWeeklySummaryTool: false,
                enablesVisitorEnrollmentTools: false,
                enablesMemberMemoryTool: false
            )
        }

#if LUMI_LIVE
        return VoiceToolCapabilities(
            enablesWeeklySummaryTool: false,
            enablesVisitorEnrollmentTools: true,
            enablesMemberMemoryTool: true
        )
#elseif DEBUG
        return VoiceToolCapabilities(
            enablesWeeklySummaryTool: true,
            enablesVisitorEnrollmentTools: true,
            enablesMemberMemoryTool: false
        )
#else
        return VoiceToolCapabilities(
            enablesWeeklySummaryTool: false,
            enablesVisitorEnrollmentTools: false,
            enablesMemberMemoryTool: false
        )
#endif
    }

    func make(plan: AppCompositionPlan) -> AppCompositionDestination {
        switch plan {
        case let .unavailable(message):
            // Configuration failure is resolved before this seam; no builder
            // is invoked, so it cannot construct a Mock fallback or Keychain.
            return .unavailable(message: message)
        case .mock, .live:
            return builder(plan)
        }
    }

    private static func productionBuilder(
        _ plan: AppCompositionPlan
    ) -> AppCompositionDestination {
        switch plan {
        case .mock:
            return makeMockDestination()
        case let .live(environment, brokerEndpoint):
            return makeLiveDestination(
                environment: environment,
                brokerEndpoint: brokerEndpoint,
                keychainService: AppRuntimeConfiguration.keychainService(for: environment)
            )
        case let .unavailable(message):
            return .unavailable(message: message)
        }
    }

    private static func makeMockDestination() -> AppCompositionDestination {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = MockVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let simulationModel = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: VoiceSimulationControls(voice: voice)
        )
        return .mock(simulationModel: simulationModel)
    }

    private static func makeLiveDestination(
        environment: AppRuntimeEnvironment,
        brokerEndpoint: URL,
        keychainService: String
    ) -> AppCompositionDestination {
        do {
            // The service namespace comes only from the validated pure plan.
            // Every App root receives a fresh store and fresh voice graph.
            let store = try KeychainDeviceAuthorizationStore(service: keychainService)
            let controller = DeviceAuthorizationController(
                store: store,
                defaultToken: AppRuntimeConfiguration.defaultDeviceToken(for: environment)
            )
            let setupModel = DeviceSetupModel(controller: controller)
            guard let geminiEndpoint = VercelGeminiEphemeralTokenSource.endpointURL(
                fromBrokerEndpoint: brokerEndpoint
            ) else {
                return .unavailable(
                    message: AppRuntimeConfiguration.liveUnavailableMessage
                )
            }
            let geminiTokenSource = VercelGeminiEphemeralTokenSource(
                endpointURL: geminiEndpoint,
                store: store
            )
            let personalizedVoiceCache: PersonalizedGreetingVoiceCache?
            if let ttsEndpoint = VercelGeminiTTSSource.endpointURL(
                fromBrokerEndpoint: brokerEndpoint
            ),
               let appSupportDir = FileManager.default.urls(
                   for: .applicationSupportDirectory,
                   in: .userDomainMask
               ).first
            {
                let voiceCacheDir = appSupportDir.appendingPathComponent(
                    "LumiVoiceCache",
                    isDirectory: true
                )
                let ttsSource = VercelGeminiTTSSource(
                    endpointURL: ttsEndpoint,
                    store: store
                )
                personalizedVoiceCache = PersonalizedGreetingVoiceCache(
                    directoryURL: voiceCacheDir,
                    ttsSource: ttsSource
                )
            } else {
                personalizedVoiceCache = nil
            }
            let storeArrivalVitalityService = StoreArrivalVitalityService()
            let audioPipeline = VoiceProcessingAudioPipeline()
            let recordedVoicePlayback = RecordedVoicePlayback(
                player: AVFoundationRecordedVoicePlayer(pipeline: audioPipeline)
            )
            let recordedGreeting = RecordedGreetingCoordinator(
                playback: recordedVoicePlayback,
                vitalityProvider: {
                    await storeArrivalVitalityService.currentVitality()
                },
                personalizedVoiceCache: personalizedVoiceCache
            )
            let calendarDispatcher: StoreCalendarDispatcher?
            if let appSupportDir = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first {
                let calendarDir = appSupportDir.appendingPathComponent(
                    "LumiCalendar",
                    isDirectory: true
                )
                let calendarSource = EventKitStoreCalendarAdapter()
                let calendarCache = FileStoreCalendarCacheStore(directoryURL: calendarDir)
                let calendarLog = FileStoreCalendarExecutionLogStore(directoryURL: calendarDir)
                let calendarBroadcastPlayer: (any StoreCalendarBroadcastPlayer)? =
                    personalizedVoiceCache.map { cache in
                        CalendarLedaBroadcastPlayer(
                            cache: cache,
                            playback: recordedVoicePlayback
                        )
                    }
                calendarDispatcher = StoreCalendarDispatcher(
                    source: calendarSource,
                    cacheStore: calendarCache,
                    executionLogStore: calendarLog,
                    broadcastPlayer: calendarBroadcastPlayer
                )
            } else {
                calendarDispatcher = nil
            }
            let voiceConfiguration = GeminiLiveConfiguration(
                usesExternalGreeting: true,
                allowsConversationClosing: true
            )
            let voiceToolCallConfiguration: VoiceToolCallSessionConfiguration?
            let visitorEnrollmentToolCallConfiguration:
                VisitorEnrollmentToolCallSessionConfiguration?
            let voiceToolCapabilities = Self.voiceToolCapabilities(
                for: .live(
                    environment: environment,
                    brokerEndpoint: brokerEndpoint
                )
            )
#if LUMI_LIVE
            guard let applicationSupportURL = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first else {
                throw IdentityCalibrationError.failed
            }
            let identityDatabaseURL = try AppIdentityCalibrationComposition
                .prepareDatabaseURL(
                    applicationSupportURL: applicationSupportURL,
                    fileManager: .default
                )
            let memberMemoryDatabaseURL = try AppIdentityCalibrationComposition
                .prepareMemberMemoryDatabaseURL(
                    applicationSupportURL: applicationSupportURL,
                    fileManager: .default
                )
            let memberMemoryDirectoryURL = memberMemoryDatabaseURL
                .deletingLastPathComponent()
            try SQLiteMemberInteractionMemoryStoreMaintenance
                .excludeDirectoryFromBackup(directoryURL: memberMemoryDirectoryURL)
            let memberMemoryStore = try SQLiteMemberInteractionMemoryStore(
                databaseURL: memberMemoryDatabaseURL
            )
            let memberMemoryConfiguration:
                MemberInteractionMemorySessionConfiguration? =
                MemberInteractionMemorySessionConfiguration(store: memberMemoryStore)
            let simulationRefreshBox = LiveSimulationRefreshBox()
#if canImport(CloudKit)
            let cloudKitSyncStateURL = AppIdentityCalibrationComposition
                .cloudKitSyncStateURL(applicationSupportURL: applicationSupportURL)
            let cloudKitBackupCoordinator = try? CloudKitAutoBackupCoordinator
                .makeLiveCoordinator(
                    identityDatabaseURL: identityDatabaseURL,
                    memoryStore: memberMemoryStore,
                    stateFileURL: cloudKitSyncStateURL,
                    client: AppleCloudKitZoneSyncClient(),
                    onIdentityGalleryChanged: {
                        await simulationRefreshBox.refreshEnrolledMemberCount()
                    }
                )
#else
            let cloudKitBackupCoordinator: CloudKitAutoBackupCoordinator? = nil
#endif
            Task {
                try? await memberMemoryStore.pruneExpired(at: Date())
                if let cloudKitBackupCoordinator {
                    await memberMemoryStore.setMutationObserver { memberID, kind in
                        await cloudKitBackupCoordinator.recordMemoryMutation(
                            for: memberID,
                            kind: kind
                        )
                    }
                    _ = await cloudKitBackupCoordinator.syncNow()
#if canImport(UIKit)
                    for await _ in NotificationCenter.default.notifications(
                        named: UIApplication.didBecomeActiveNotification
                    ) {
                        _ = await cloudKitBackupCoordinator.syncNow()
                    }
#endif
                }
            }
            let identityServiceLoader = AppCoreMLIdentityServiceLoader {
                try await AppIdentityCalibrationComposition.loadProductionService(
                    cameraStopGracePeriod: .seconds(2),
                    identityMutationObserver: cloudKitBackupCoordinator.map { coordinator in
                        { @Sendable memberID, kind in
                            await coordinator.recordIdentityMutation(
                                for: memberID,
                                kind: kind
                            )
                        }
                    }
                )
            }
#elseif DEBUG
            let identityServiceLoader = AppCoreMLIdentityServiceLoader()
            let repository = try DebugMemberFixture.makeRepository()
            let memberMemoryConfiguration:
                MemberInteractionMemorySessionConfiguration? = nil
#endif
            let voice = GeminiLiveAdapter(
                configuration: voiceConfiguration,
                tokenSource: geminiTokenSource,
                audioPipeline: audioPipeline,
                enablesWeeklySummaryTool:
                    voiceToolCapabilities.enablesWeeklySummaryTool,
                enablesVisitorEnrollmentTools:
                    voiceToolCapabilities.enablesVisitorEnrollmentTools,
                enablesMemberMemoryTool:
                    voiceToolCapabilities.enablesMemberMemoryTool,
                recordedGreeting: recordedGreeting,
                personalizedVoiceCache: personalizedVoiceCache
            )

#if DEBUG && !LUMI_LIVE
            voiceToolCallConfiguration = VoiceToolCallSessionConfiguration(
                port: voice,
                weeklySummaryUseCase: GetMemberWeeklySummaryUseCase(
                    repository: repository
                )
            )
#elseif LUMI_LIVE
            // The memory runner remains installed, but its weekly-summary
            // dependency is intentionally absent in the Live pilot.
            voiceToolCallConfiguration = VoiceToolCallSessionConfiguration(
                port: voice
            )
#else
            voiceToolCallConfiguration = nil
#endif

#if DEBUG || LUMI_LIVE
            let visitorEnrollment = AppVisitorEnrollmentPortProxy {
                try await identityServiceLoader.load()
            }
            visitorEnrollmentToolCallConfiguration =
                VisitorEnrollmentToolCallSessionConfiguration(
                    port: voice,
                    enrollmentPort: visitorEnrollment
                )
#else
            visitorEnrollmentToolCallConfiguration = nil
#endif

            let hardware = MockHardwareControlPort()
#if DEBUG || LUMI_LIVE
#if DEBUG
            let validationTrial = AppPilotIdentityRecognitionComposition
                .validationTrial(environment: ProcessInfo.processInfo.environment)
            let liveQueryCapture = AppPilotIdentityRecognitionComposition
                .makeLiveQueryCaptureController(
                    validationTrial: validationTrial,
                    environment: ProcessInfo.processInfo.environment
                )
            let shadowEvaluator =
                AppPilotIdentityRecognitionComposition.makeShadowEvaluator(
                    validationTrial: validationTrial,
                    liveQueryCapture: liveQueryCapture
                )
            let identity = AppPilotIdentityRecognitionComposition.makePort {
                let service = try await identityServiceLoader.load()
                return PilotIdentityRecognitionAdapter(
                    source: service,
                    shadowEvaluator: shadowEvaluator,
                    liveQueryCapture: liveQueryCapture
                )
            }
            let visitorPresence = AppVisitorPresenceMonitoringPortProxy {
                let service = try await identityServiceLoader.load()
                return PilotVisitorPresenceMonitor(
                    source: service,
                    onConfirmedDeparture: liveQueryCapture.map { capture in
                        { @Sendable in await capture.confirmDeparture() }
                    }
                )
            }
#else
            let identity = AppPilotIdentityRecognitionComposition.makePort {
                let service = try await identityServiceLoader.load()
                return PilotIdentityRecognitionAdapter(source: service)
            }
            let visitorPresence = AppVisitorPresenceMonitoringPortProxy {
                let service = try await identityServiceLoader.load()
                return PilotVisitorPresenceMonitor(source: service)
            }
#endif
            let memberAddressResolver:
                @Sendable (MemberID) async -> VoiceMemberAddress? = { memberID in
                    if let storedAddress = try? await visitorEnrollment.address(
                        for: memberID
                    ) {
                        return storedAddress
                    }
                    return AppPilotIdentityRecognitionComposition
                        .voiceMemberAddress(for: memberID)
                }
            let memberDirectoryProvider:
                @Sendable () async -> [StoreCalendarMemberEntry] = {
                    guard let profiles = try? await identityServiceLoader.memberMemoryProfiles() else {
                        return []
                    }
                    return profiles.map {
                        StoreCalendarMemberEntry(
                            id: $0.memberID,
                            spokenLabel: $0.spokenLabel,
                            memberNumber: $0.memberNumber
                        )
                    }
                }
            let calendarAutomationModel: CalendarAutomationModel? = calendarDispatcher.map { dispatcher in
                CalendarAutomationModel(
                    dispatcher: dispatcher,
                    memberEntryDirectoryProvider: memberDirectoryProvider
                )
            }
            let calendarVisitResolver:
                (@Sendable (MemberID?, MemberVisitGreetingStage) async -> StoreCalendarVisitResolution)? =
                calendarDispatcher.map { dispatcher in
                    { @Sendable memberID, stage in
                        let directory = await memberDirectoryProvider()
                        return await dispatcher.resolveVisit(
                            memberID: memberID,
                            visitStage: stage,
                            memberDirectory: directory,
                            commitsExecutionImmediately: false
                        )
                    }
                }
            let calendarVisitExecutionCommitter: (@Sendable ([String]) async -> Void)? =
                calendarDispatcher.map { dispatcher in
                    { @Sendable keys in
                        await dispatcher.commitVisitExecution(keys: keys)
                    }
                }
            let coordinator = AssistantSessionCoordinator(
                hardware: hardware,
                identity: identity,
                voice: voice,
                memberAddressResolver: memberAddressResolver,
                voiceToolCallConfiguration: voiceToolCallConfiguration,
                visitorEnrollmentToolCallConfiguration:
                    visitorEnrollmentToolCallConfiguration,
                memberMemoryConfiguration: memberMemoryConfiguration,
                calendarVisitResolver: calendarVisitResolver,
                calendarVisitExecutionCommitter: calendarVisitExecutionCommitter
            )
            let simulationModel = SessionSimulationModel(
                coordinator: coordinator,
                hardware: hardware,
                voiceSimulationControls: nil,
                memberAddressResolver: memberAddressResolver,
                visitorPresenceMonitor: visitorPresence,
                storeArrivalVitalityService: storeArrivalVitalityService,
                identityEnrollmentSummary: identityServiceLoader,
                calendarAutomationModel: calendarAutomationModel,
                onAuthorizationRequired: {
                    await setupModel.authorizationInvalidated()
                }
            )
#if LUMI_LIVE
            simulationRefreshBox.attach(simulationModel)
            let memberMemoryManagementModel: MemberMemoryManagementModel? =
                MemberMemoryManagementModel(
                    store: memberMemoryStore,
                    directory: identityServiceLoader,
                    consentUseCase: SetMemberMemoryConsentUseCase(
                        store: memberMemoryStore
                    ),
                    clearUseCase: ClearMemberMemoryUseCase(
                        store: memberMemoryStore
                    ),
                    renameUseCase: RenameEnrolledMemberUseCase(
                        identityManagement: identityServiceLoader
                    ),
                    updateProfileUseCase: UpdateEnrolledMemberProfileUseCase(
                        identityManagement: identityServiceLoader
                    ),
                    deleteUseCase: DeleteEnrolledMemberUseCase(
                        identityManagement: identityServiceLoader,
                        memoryStore: memberMemoryStore
                    ),
                    onBeforeMemoryMutation: {
                        await simulationModel.prepareForMemberMemoryMutation()
                    },
                    onAfterMemoryMutation: {
                        // Keep the continuous camera loop paused while the
                        // unified Settings sheet remains open; refresh local
                        // calendar task previews immediately so resolved
                        // duplicate-nickname conflicts reflect right away.
                        await calendarAutomationModel?.reloadTaskPreviews()
                    },
                    onIdentityGalleryChanged: {
                        await simulationModel.refreshEnrollmentSummary()
                    },
                    onSpokenLabelUpdated: { newLabel in
                        await personalizedVoiceCache?.warmInBackground(
                            spokenLabel: newLabel,
                            weeklyCount: nil
                        )
                    }
                )
#else
            let memberMemoryManagementModel: MemberMemoryManagementModel? = nil
#endif
#else
            let identity = MockIdentityRecognitionAdapter()
            let coordinator = AssistantSessionCoordinator(
                hardware: hardware,
                identity: identity,
                voice: voice,
                voiceToolCallConfiguration: voiceToolCallConfiguration
            )
            let simulationModel = SessionSimulationModel(
                coordinator: coordinator,
                hardware: hardware,
                identity: identity,
                voiceSimulationControls: nil,
                storeArrivalVitalityService: storeArrivalVitalityService,
                onAuthorizationRequired: {
                    await setupModel.authorizationInvalidated()
                }
            )
            let memberMemoryManagementModel: MemberMemoryManagementModel? = nil
            let calendarAutomationModel: CalendarAutomationModel? = nil
#endif
            let diagnosticLogExportModel = makeDiagnosticLogExportModel(
                environment: environment
            )
            let quickTurnClient: (any QuickTurnPort)? = VercelGeminiTurnClient
                .endpointURL(fromBrokerEndpoint: brokerEndpoint)
                .map { endpoint in
                    VercelGeminiTurnClient(endpointURL: endpoint, store: store)
                }
            let speechDictation = OnDeviceSpeechDictationAdapter()
            let quickInteractionModel = QuickInteractionModel(
                turnPort: quickTurnClient,
                dictationPort: speechDictation,
                contextProvider: { [weak simulationModel, weak calendarAutomationModel] in
                    let badges = calendarAutomationModel?.activeModeBadges ?? []
                    let isTrialDay = badges.contains(where: { $0.tone == .trial })
                    let isSilentMode = badges.contains(where: { $0.tone == .silent })
                    return QuickInteractionVisitContext(
                        isReturningMember: simulationModel?.recognitionDisplayStatus == .known,
                        spokenLabel: simulationModel?.activeSpokenLabel,
                        weeklyCount: simulationModel?.activeWeeklyMeetingDayCount,
                        isMeasurementWeek: badges.contains(where: { $0.tone == .measurement }),
                        isSilentMode: isSilentMode,
                        isEnrollmentVoiceActive: (simulationModel?.isEnrollmentVoiceActive == true)
                            && !isTrialDay
                            && !isSilentMode
                    )
                },
                onNotifyCoach: { [weak calendarAutomationModel] in
                    let isTrialDay = calendarAutomationModel?.activeModeBadges.contains(
                        where: { $0.tone == .trial }
                    ) == true
                    if isTrialDay {
                        await calendarAutomationModel?.notifyCoachButtonTapped()
                    } else {
                        await calendarAutomationModel?.notifyMemberCoachRequested()
                    }
                },
                onSpeakShortReply: { [weak simulationModel, weak calendarAutomationModel] text, intent, shouldContinue in
                    guard shouldContinue() else { return }
                    let isMeasurementWeek = calendarAutomationModel?.activeModeBadges.contains(
                        where: { $0.tone == .measurement }
                    ) == true
                    switch intent {
                    case .weeklyCount:
                        if let count = simulationModel?.activeWeeklyMeetingDayCount,
                           (1 ... 7).contains(count)
                        {
                            guard shouldContinue() else { return }
                            // Strictly $0 local lookup: never trigger background TTS warmup from L1.
                            _ = try? await recordedGreeting.playReportingCalendarDirectives(
                                opening: .weeklyArrival(count: count),
                                spokenLabel: simulationModel?.activeSpokenLabel,
                                calendarDirectives: .none,
                                warmOnMiss: false
                            )
                        }
                    case .measurementWeek:
                        guard isMeasurementWeek else { return }
                        if let url = await personalizedVoiceCache?.cachedURL(for: .measurementWeekSuffix) {
                            guard shouldContinue() else { return }
                            try? await recordedVoicePlayback.playSequence(urls: [url])
                        }
                    case .generalReply:
                        if let url = await personalizedVoiceCache?.cachedOrSynthesizedDynamicReplyURL(
                            for: text
                        ) {
                            guard shouldContinue() else { return }
                            try? await recordedVoicePlayback.playSequence(urls: [url])
                        }
                    case .callCoach, .privacyPolicy, .goodbye:
                        // Handled strictly locally with $0 cloud TTS.
                        break
                    }
                },
                onCancelSpeech: {
                    Task { await recordedVoicePlayback.cancel() }
                },
                onAuthorizationRequired: { [weak setupModel] in
                    await setupModel?.authorizationInvalidated()
                }
            )
            return .live(
                setupModel: setupModel,
                simulationModel: simulationModel,
                memberMemoryManagementModel: memberMemoryManagementModel,
                calendarAutomationModel: calendarAutomationModel,
                diagnosticLogExportModel: diagnosticLogExportModel,
                quickInteractionModel: quickInteractionModel
            )
        } catch {
            // A validated plan should always contain one of the approved
            // service names. Keep this boundary fail-closed if that invariant
            // changes rather than attempting Mock voice as a fallback.
            return .unavailable(
                message: AppRuntimeConfiguration.liveUnavailableMessage
            )
        }
    }

    private static func makeDiagnosticLogExportModel(
        environment: AppRuntimeEnvironment
    ) -> DiagnosticLogExportModel {
        let appVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "unknown"
        let buildNumber = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "unknown"
        let useCase = ExportDiagnosticLogUseCase(
            port: OSLogDiagnosticLogExporter(),
            metadata: DiagnosticLogExportMetadata(
                appVersion: appVersion,
                buildNumber: buildNumber,
                environment: environment.rawValue
            )
        )
        return DiagnosticLogExportModel(useCase: useCase)
    }
}

@main
@MainActor
struct LumiAppApp: App {
    private let destination: AppCompositionDestination

    init() {
        let plan = AppRuntimeConfiguration.compositionPlan()
        destination = AppCompositionFactory().make(plan: plan)
    }

    var body: some Scene {
        WindowGroup {
            destinationView
                .modifier(AppDisplayWakeModifier())
        }
    }

    @ViewBuilder
    private var destinationView: some View {
        switch destination {
        case let .mock(simulationModel):
            MockCompositionRootView(simulationModel: simulationModel)
        case let .live(
            setupModel,
            simulationModel,
            memberMemoryManagementModel,
            calendarAutomationModel,
            diagnosticLogExportModel,
            quickInteractionModel
        ):
            LiveCompositionRootView(
                setupModel: setupModel,
                simulationModel: simulationModel,
                memberMemoryManagementModel: memberMemoryManagementModel,
                calendarAutomationModel: calendarAutomationModel,
                diagnosticLogExportModel: diagnosticLogExportModel,
                quickInteractionModel: quickInteractionModel
            )
        case let .unavailable(message):
            AppCompositionUnavailableView(message: message)
        }
    }
}

#if LUMI_LIVE
@MainActor
private final class LiveSimulationRefreshBox: Sendable {
    private weak var simulationModel: SessionSimulationModel?

    func attach(_ model: SessionSimulationModel) {
        simulationModel = model
    }

    func refreshEnrolledMemberCount() async {
        await simulationModel?.refreshEnrollmentSummary()
    }
}
#endif

/// Mock owns its session model directly and deliberately never enters setup
/// routing or loads device authorization.
@MainActor
private struct MockCompositionRootView: View {
    @StateObject private var simulationModel: SessionSimulationModel
#if DEBUG
    @State private var calibrationModel: DebugIdentityCalibrationModel
#endif

    init(simulationModel: SessionSimulationModel) {
        _simulationModel = StateObject(wrappedValue: simulationModel)
#if DEBUG
        _calibrationModel = State(
            initialValue: AppIdentityCalibrationComposition.makeModel()
        )
#endif
    }

    var body: some View {
#if DEBUG
        ContentView(
            simulationModel: simulationModel,
            calibrationModel: calibrationModel
        )
        .preferredColorScheme(.light)
#else
        ContentView(simulationModel: simulationModel)
            .preferredColorScheme(.light)
#endif
    }
}

/// Live retains each root model exactly once. The task guard is set before the
/// asynchronous load begins, preventing repeated uncontrolled loads if SwiftUI
/// recreates the task after a view update.
@MainActor
private struct LiveCompositionRootView: View {
    @State private var setupModel: DeviceSetupModel
    @StateObject private var simulationModel: SessionSimulationModel
    private let memberMemoryManagementModel: MemberMemoryManagementModel?
    private let calendarAutomationModel: CalendarAutomationModel?
    private let diagnosticLogExportModel: DiagnosticLogExportModel
    private let quickInteractionModel: QuickInteractionModel?
    @State private var hasStartedSetupLoad = false
#if DEBUG
    @State private var calibrationModel: DebugIdentityCalibrationModel
#endif

    init(
        setupModel: DeviceSetupModel,
        simulationModel: SessionSimulationModel,
        memberMemoryManagementModel: MemberMemoryManagementModel?,
        calendarAutomationModel: CalendarAutomationModel?,
        diagnosticLogExportModel: DiagnosticLogExportModel,
        quickInteractionModel: QuickInteractionModel? = nil
    ) {
        _setupModel = State(initialValue: setupModel)
        _simulationModel = StateObject(wrappedValue: simulationModel)
        self.memberMemoryManagementModel = memberMemoryManagementModel
        self.calendarAutomationModel = calendarAutomationModel
        self.diagnosticLogExportModel = diagnosticLogExportModel
        self.quickInteractionModel = quickInteractionModel
#if DEBUG
        _calibrationModel = State(
            initialValue: AppIdentityCalibrationComposition.makeModel()
        )
#endif
    }

    var body: some View {
        AppRootView(
            setupModel: setupModel,
            showsFloatingResetButton: !simulationModel.supportsContinuousExperience
        ) {
#if DEBUG
            ContentView(
                simulationModel: simulationModel,
                calibrationModel: calibrationModel,
                memberMemoryManagementModel: memberMemoryManagementModel,
                calendarAutomationModel: calendarAutomationModel,
                diagnosticLogExportModel: diagnosticLogExportModel,
                quickInteractionModel: quickInteractionModel,
                onConfirmDeviceReset: {
                    await setupModel.confirmReset()
                }
            )
#else
            ContentView(
                simulationModel: simulationModel,
                memberMemoryManagementModel: memberMemoryManagementModel,
                calendarAutomationModel: calendarAutomationModel,
                diagnosticLogExportModel: diagnosticLogExportModel,
                quickInteractionModel: quickInteractionModel
            )
#endif
        }
        .preferredColorScheme(.light)
        .task {
            guard !hasStartedSetupLoad else { return }
            hasStartedSetupLoad = true
            await setupModel.load()
        }
    }
}

/// Independent fail-closed screen. It has no `DeviceSetupView` or
/// `SecureField`, so invalid Live configuration cannot prompt for a token or
/// touch Keychain state.
@MainActor
struct AppCompositionUnavailableView: View {
    let message: String

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
            Text(message)
                .font(.body)
                .multilineTextAlignment(.center)
                .padding(24)
        }
        .preferredColorScheme(.light)
    }
}
