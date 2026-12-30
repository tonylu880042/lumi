import Foundation
import Testing
@testable import LumiApp
import LumiApplication
import LumiInfrastructure
import LumiPresentation

@Suite("App runtime composition")
struct AppCompositionTests {
    private let previewEndpoint = "https://preview-broker.example.test/api/realtime/client-secret"
    private let deployedPreviewEndpoint =
        "https://curves-lumi-realtime-preview.vercel.app/api/realtime/client-secret"

    @Test("Invalid Live composition is unavailable before the builder runs")
    @MainActor
    func invalidLiveCompositionDoesNotInvokeBuilder() throws {
        let plan = AppRuntimeConfiguration.compositionPlan(
            isLive: true,
            brokerEndpoint: nil,
            brokerEnvironment: "preview"
        )
        #expect(
            plan == .unavailable(
                message: AppRuntimeConfiguration.liveUnavailableMessage
            )
        )

        let recorder = CompositionBuilderRecorder()
        let destination = AppCompositionFactory(builder: recorder.build).make(plan: plan)

        guard case let .unavailable(message) = destination else {
            Issue.record("Invalid Live plan must produce unavailable destination")
            return
        }
        #expect(message == AppRuntimeConfiguration.liveUnavailableMessage)
        #expect(recorder.buildCallCount == 0)
    }

    @Test("Live plan maps each broker environment to its isolated Keychain service")
    func livePlanMapsEnvironmentToKeychainNamespace() throws {
        let preview = AppRuntimeConfiguration.compositionPlan(
            isLive: true,
            brokerEndpoint: previewEndpoint,
            brokerEnvironment: "preview"
        )
        let production = AppRuntimeConfiguration.compositionPlan(
            isLive: true,
            brokerEndpoint: "https://production-broker.example.test/api/realtime/client-secret",
            brokerEnvironment: "production"
        )

        #expect(
            preview == .live(
                environment: .preview,
                brokerEndpoint: URL(string: previewEndpoint)!
            )
        )
        #expect(
            production == .live(
                environment: .production,
                brokerEndpoint: URL(string: "https://production-broker.example.test/api/realtime/client-secret")!
            )
        )
        #expect(
            AppRuntimeConfiguration.keychainService(for: .preview)
                == "com.curves.lumi.live.preview"
        )
        #expect(
            AppRuntimeConfiguration.keychainService(for: .production)
                == "com.curves.lumi.live.production"
        )
    }

    @Test("Mock composition does not construct authorization or provider voice")
    @MainActor
    func mockCompositionUsesOfflineVoicePlan() throws {
        let plan = AppRuntimeConfiguration.compositionPlan(
            isLive: false,
            brokerEndpoint: nil,
            brokerEnvironment: nil
        )
        #expect(plan == .mock)

        let recorder = CompositionBuilderRecorder()
        let destination = AppCompositionFactory(builder: recorder.build).make(plan: plan)

        #expect(recorder.buildCallCount == 1)
        guard case .mock(let simulationModel) = destination else {
            Issue.record("Mock plan must produce the direct Mock destination")
            return
        }
        #expect(simulationModel.hasArtificialVoiceControls)
    }

    @Test("Valid Live composition remains a concrete Live plan without Mock fallback")
    @MainActor
    func validLiveCompositionUsesLiveBuilderPlan() throws {
        let plan = AppRuntimeConfiguration.compositionPlan(
            isLive: true,
            brokerEndpoint: previewEndpoint,
            brokerEnvironment: "preview"
        )
        let recorder = CompositionBuilderRecorder()
        let destination = AppCompositionFactory(builder: recorder.build).make(plan: plan)

        #expect(recorder.buildCallCount == 1)
        #expect(recorder.lastPlan == plan)
        guard case .live = destination else {
            Issue.record("Valid Live plan must not fall back to Mock")
            return
        }
    }

    @Test("Production Live composition uses real voice capabilities and fresh roots")
    @MainActor
    func productionLiveCompositionUsesRealVoiceAndFreshRoots() throws {
        let plan = AppRuntimeConfiguration.compositionPlan(
            isLive: true,
            brokerEndpoint: previewEndpoint,
            brokerEnvironment: "preview"
        )

        let first = AppCompositionFactory().make(plan: plan)
        let second = AppCompositionFactory().make(plan: plan)

        guard case let .live(
            firstSetup,
            firstSimulation,
            firstMemoryManagement,
            _,
            firstDiagnosticLogExport,
            _
        ) = first,
              case let .live(
                  secondSetup,
                  secondSimulation,
                  secondMemoryManagement,
                  _,
                  secondDiagnosticLogExport,
                  _
              ) = second
        else {
            Issue.record("Production Live plan must build the Live destination")
            return
        }

        #expect(!firstSimulation.hasArtificialVoiceControls)
        #expect(!secondSimulation.hasArtificialVoiceControls)
#if DEBUG
        #expect(!firstSimulation.hasManualIdentityControls)
        #expect(!secondSimulation.hasManualIdentityControls)
        #expect(firstSimulation.supportsContinuousExperience)
        #expect(secondSimulation.supportsContinuousExperience)
#endif
        #expect(firstSetup !== secondSetup)
        #expect(firstSimulation !== secondSimulation)
        #expect(firstDiagnosticLogExport !== secondDiagnosticLogExport)
        #expect(firstDiagnosticLogExport.state == .idle)
        #expect(secondDiagnosticLogExport.state == .idle)
        #expect(firstSetup.state == .loading)
        #expect(secondSetup.state == .loading)
#if LUMI_LIVE
        #expect(firstMemoryManagement != nil)
        #expect(secondMemoryManagement != nil)
#else
        #expect(firstMemoryManagement == nil)
        #expect(secondMemoryManagement == nil)
#endif
    }

    @Test("Mock composition never exposes the member-memory management surface")
    @MainActor
    func mockCompositionDoesNotExposeMemberMemoryManagement() throws {
        let destination = AppCompositionFactory().make(plan: .mock)

        guard case .mock = destination else {
            Issue.record("Mock plan must produce the direct Mock destination")
            return
        }

        // The associated value is deliberately absent from Mock. The only
        // composition that may construct the management model is Debug-Live.
        #expect(AppCompositionFactory.memberMemoryManagementEnabled(for: .mock) == false)
    }

    @Test("Debug-Live keeps synthetic weekly summary isolated from member memory")
    @MainActor
    func debugLiveVoiceCapabilitiesKeepSyntheticDataIsolated() {
        let plan = AppCompositionPlan.live(
            environment: .preview,
            brokerEndpoint: URL(string: previewEndpoint)!
        )
        let capabilities = AppCompositionFactory.voiceToolCapabilities(for: plan)

#if LUMI_LIVE
        #expect(capabilities.enablesWeeklySummaryTool == false)
        #expect(capabilities.enablesVisitorEnrollmentTools)
        #expect(capabilities.enablesMemberMemoryTool)
#else
        #expect(capabilities.enablesMemberMemoryTool == false)
#endif
    }

    @Test("Member-memory entry requires both the Debug-Live model and kiosk mode")
    func memberMemoryEntryRequiresLiveModelAndKioskMode() {
        #expect(
            ContentView.shouldShowMemberMemoryManagementEntry(
                hasManagementModel: true,
                supportsContinuousExperience: true
            )
        )
        #expect(
            !ContentView.shouldShowMemberMemoryManagementEntry(
                hasManagementModel: false,
                supportsContinuousExperience: true
            )
        )
        #expect(
            !ContentView.shouldShowMemberMemoryManagementEntry(
                hasManagementModel: true,
                supportsContinuousExperience: false
            )
        )
    }

    @Test("Unavailable copy is exact and renders an independent destination")
    @MainActor
    func unavailableCopyIsExact() {
        #expect(AppRuntimeConfiguration.liveUnavailableMessage == "語音服務尚未完成設定，請聯絡管理員。")

        let view = AppCompositionUnavailableView(
            message: AppRuntimeConfiguration.liveUnavailableMessage
        )
        _ = view.body
    }

    @Test("Production Mock composition stays offline and creates fresh models")
    @MainActor
    func productionMockCompositionStaysOffline() {
        let first = AppCompositionFactory().make(plan: .mock)
        let second = AppCompositionFactory().make(plan: .mock)

        guard case let .mock(firstModel) = first,
              case let .mock(secondModel) = second
        else {
            Issue.record("Mock plan must build the direct Mock destination")
            return
        }

        #expect(firstModel.hasArtificialVoiceControls)
        #expect(secondModel.hasArtificialVoiceControls)
        #expect(firstModel.hasManualIdentityControls)
        #expect(secondModel.hasManualIdentityControls)
        #expect(firstModel !== secondModel)
    }

    @Test("Debug-Live build setting selects the public Preview broker")
    func debugLiveBuildSettingUsesPublicPreviewBroker() throws {
        let settings = try #require(appBuildSettings(named: "Debug-Live"))

        #expect(
            settings.contains(
                "LUMI_BROKER_ENDPOINT = \"\(deployedPreviewEndpoint)\";"
            )
        )
        #expect(settings.contains("LUMI_BROKER_ENVIRONMENT = preview;"))

        let descriptor = try AppRuntimeConfiguration.descriptor(
            isLive: true,
            brokerEndpoint: deployedPreviewEndpoint,
            brokerEnvironment: "preview"
        )
        #expect(
            descriptor == .live(
                environment: .preview,
                brokerEndpoint: URL(string: deployedPreviewEndpoint)!
            )
        )
    }

    @Test("Release-Live points to Preview broker with TestFlight camera usage and team")
    func releaseLiveBuildSettingTargetsTestFlightPreview() throws {
        let settings = try #require(appBuildSettings(named: "Release-Live"))

        #expect(settings.contains("LUMI_BROKER_ENDPOINT = \"\(deployedPreviewEndpoint)\";"))
        #expect(settings.contains("LUMI_BROKER_ENVIRONMENT = preview;"))
        #expect(settings.contains("DEVELOPMENT_TEAM = 85867ARTR8;"))
        #expect(settings.contains("INFOPLIST_KEY_NSCameraUsageDescription"))
    }

    @Test("Compiled descriptor follows the selected build mode")
    func compiledDescriptorFollowsBuildMode() throws {
        #if LUMI_LIVE
        #expect(
            try AppRuntimeConfiguration.descriptor()
                == .live(
                    environment: .preview,
                    brokerEndpoint: URL(string: deployedPreviewEndpoint)!
                )
        )
        #else
        #expect(try AppRuntimeConfiguration.descriptor() == .mock)
        #endif
    }

    @Test("Compiled composition plan follows the selected build mode")
    func compiledCompositionPlanFollowsBuildMode() {
        #if LUMI_LIVE
        #expect(
            AppRuntimeConfiguration.compositionPlan()
                == .live(
                    environment: .preview,
                    brokerEndpoint: URL(string: deployedPreviewEndpoint)!
                )
        )
        #else
        #expect(AppRuntimeConfiguration.compositionPlan() == .mock)
        #endif
    }

    @Test("Mock descriptor is selected without Live configuration")
    func mockDescriptorDoesNotNeedLiveConfiguration() throws {
        let descriptor = try AppRuntimeConfiguration.descriptor(
            isLive: false,
            brokerEndpoint: nil,
            brokerEnvironment: nil
        )

        #expect(descriptor == .mock)
    }

    @Test("Live descriptor selects the Preview broker")
    func liveDescriptorSelectsPreview() throws {
        let descriptor = try AppRuntimeConfiguration.descriptor(
            isLive: true,
            brokerEndpoint: previewEndpoint,
            brokerEnvironment: "preview"
        )

        #expect(
            descriptor == .live(
                environment: .preview,
                brokerEndpoint: URL(string: previewEndpoint)!
            )
        )
    }

    @Test("Live descriptor fails with a typed missing endpoint")
    func liveDescriptorRejectsMissingEndpoint() {
        #expect(throws: AppRuntimeConfigurationError.missingBrokerEndpoint) {
            try AppRuntimeConfiguration.descriptor(
                isLive: true,
                brokerEndpoint: nil,
                brokerEnvironment: "preview"
            )
        }
    }

    @Test("Empty or whitespace-only Live endpoint is missing")
    func liveDescriptorRejectsEmptyEndpointAsMissing() {
        #expect(throws: AppRuntimeConfigurationError.missingBrokerEndpoint) {
            try AppRuntimeConfiguration.descriptor(
                isLive: true,
                brokerEndpoint: " \n\t",
                brokerEnvironment: "preview"
            )
        }
    }

    @Test("Live descriptor rejects a non-HTTPS endpoint")
    func liveDescriptorRejectsHTTP() {
        #expect(throws: AppRuntimeConfigurationError.malformedBrokerEndpoint) {
            try AppRuntimeConfiguration.descriptor(
                isLive: true,
                brokerEndpoint: "http://broker.example.test/client-secret",
                brokerEnvironment: "preview"
            )
        }
    }

    @Test("Live descriptor rejects an endpoint with credentials")
    func liveDescriptorRejectsCredentials() {
        #expect(throws: AppRuntimeConfigurationError.malformedBrokerEndpoint) {
            try AppRuntimeConfiguration.descriptor(
                isLive: true,
                brokerEndpoint: "https://user:password@broker.example.test/client-secret",
                brokerEnvironment: "preview"
            )
        }
    }

    @Test("Live descriptor rejects an endpoint with a query or fragment")
    func liveDescriptorRejectsQueryAndFragment() {
        #expect(throws: AppRuntimeConfigurationError.malformedBrokerEndpoint) {
            try AppRuntimeConfiguration.descriptor(
                isLive: true,
                brokerEndpoint: "https://broker.example.test/client-secret?mode=preview",
                brokerEnvironment: "preview"
            )
        }

        #expect(throws: AppRuntimeConfigurationError.malformedBrokerEndpoint) {
            try AppRuntimeConfiguration.descriptor(
                isLive: true,
                brokerEndpoint: "https://broker.example.test/client-secret#preview",
                brokerEnvironment: "preview"
            )
        }
    }

    @Test("Live descriptor rejects a relative endpoint")
    func liveDescriptorRejectsRelativeEndpoint() {
        #expect(throws: AppRuntimeConfigurationError.malformedBrokerEndpoint) {
            try AppRuntimeConfiguration.descriptor(
                isLive: true,
                brokerEndpoint: "/api/realtime/client-secret",
                brokerEnvironment: "preview"
            )
        }
    }

    @Test("Live descriptor reports missing environment")
    func liveDescriptorRejectsMissingEnvironment() {
        #expect(throws: AppRuntimeConfigurationError.missingBrokerEnvironment) {
            try AppRuntimeConfiguration.descriptor(
                isLive: true,
                brokerEndpoint: previewEndpoint,
                brokerEnvironment: nil
            )
        }
    }

    @Test("Live descriptor rejects an unsupported environment")
    func liveDescriptorRejectsMalformedEnvironment() {
        #expect(throws: AppRuntimeConfigurationError.malformedBrokerEnvironment) {
            try AppRuntimeConfiguration.descriptor(
                isLive: true,
                brokerEndpoint: previewEndpoint,
                brokerEnvironment: "staging"
            )
        }
    }

    @Test("Default device token is accepted only for preview builds with a valid token")
    func defaultDeviceTokenOnlyAppliesToValidPreviewValues() {
        let validRaw = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY"

        let previewToken = AppRuntimeConfiguration.defaultDeviceToken(
            for: .preview,
            rawValue: "  \(validRaw)\n"
        )
        #expect(previewToken?.rawValue == validRaw)

        // Production must never auto-provision a bundled token.
        #expect(
            AppRuntimeConfiguration.defaultDeviceToken(
                for: .production,
                rawValue: validRaw
            ) == nil
        )

        // Empty, unresolved, or malformed build settings fail safely to nil.
        #expect(AppRuntimeConfiguration.defaultDeviceToken(for: .preview, rawValue: nil) == nil)
        #expect(AppRuntimeConfiguration.defaultDeviceToken(for: .preview, rawValue: "   ") == nil)
        #expect(
            AppRuntimeConfiguration.defaultDeviceToken(
                for: .preview,
                rawValue: "$(LUMI_DEFAULT_DEVICE_TOKEN)"
            ) == nil
        )
        #expect(
            AppRuntimeConfiguration.defaultDeviceToken(
                for: .preview,
                rawValue: "not-a-valid-token"
            ) == nil
        )
    }

    @Test("Live Info plist declares LUMI_DEFAULT_DEVICE_TOKEN and Live configs include Live.xcconfig")
    func liveConfigurationWiresOptionalDefaultDeviceToken() throws {
        let infoPlistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("LumiApp/Info-Live.plist")
        let infoPlist = try String(contentsOf: infoPlistURL, encoding: .utf8)
        #expect(infoPlist.contains("<key>LUMI_DEFAULT_DEVICE_TOKEN</key>"))
        #expect(infoPlist.contains("<string>$(LUMI_DEFAULT_DEVICE_TOKEN)</string>"))

        let projectURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("LumiApp.xcodeproj/project.pbxproj")
        let project = try String(contentsOf: projectURL, encoding: .utf8)
        #expect(project.contains("Live.xcconfig"))
    }

    private func appBuildSettings(named configuration: String) -> String? {
        let projectURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("LumiApp.xcodeproj/project.pbxproj")

        guard let project = try? String(contentsOf: projectURL, encoding: .utf8) else {
            return nil
        }

        let nameMarker = "name = \"\(configuration)\";"
        let appMarker = "INFOPLIST_FILE = LumiApp/Info-Live.plist;"
        var searchStart = project.startIndex

        while let nameRange = project.range(
            of: nameMarker,
            range: searchStart ..< project.endIndex
        ) {
            guard let settingsRange = project.range(
                of: "buildSettings = {",
                options: .backwards,
                range: project.startIndex ..< nameRange.lowerBound
            ) else {
                searchStart = nameRange.upperBound
                continue
            }

            let candidate = String(project[settingsRange.lowerBound ..< nameRange.upperBound])
            if candidate.contains(appMarker) {
                return candidate
            }
            searchStart = nameRange.upperBound
        }

        return nil
    }
}

@MainActor
private final class CompositionBuilderRecorder {
    private(set) var buildCallCount = 0
    private(set) var lastPlan: AppCompositionPlan?

    func build(_ plan: AppCompositionPlan) -> AppCompositionDestination {
        buildCallCount += 1
        lastPlan = plan

        switch plan {
        case .mock:
            let hardware = MockHardwareControlPort()
            let identity = MockIdentityRecognitionAdapter()
            let voice = MockVoiceSessionPort()
            let coordinator = AssistantSessionCoordinator(
                hardware: hardware,
                identity: identity,
                voice: voice
            )
            return .mock(
                simulationModel:
                SessionSimulationModel(
                    coordinator: coordinator,
                    hardware: hardware,
                    identity: identity,
                    voiceSimulationControls: VoiceSimulationControls(voice: voice)
                )
            )
        case .live:
            let hardware = MockHardwareControlPort()
            let identity = MockIdentityRecognitionAdapter()
            let voice = MockVoiceSessionPort()
            let coordinator = AssistantSessionCoordinator(
                hardware: hardware,
                identity: identity,
                voice: voice
            )
            let setupModel = DeviceSetupModel(
                controller: DeviceAuthorizationController(store: InMemoryDeviceAuthorizationStore())
            )
            let diagnosticLogExportModel = DiagnosticLogExportModel(
                useCase: ExportDiagnosticLogUseCase(
                    port: EmptyDiagnosticLogExportPort(),
                    metadata: DiagnosticLogExportMetadata(
                        appVersion: "1.0",
                        buildNumber: "1",
                        environment: "preview"
                    )
                )
            )
            return .live(
                setupModel: setupModel,
                simulationModel: SessionSimulationModel(
                    coordinator: coordinator,
                    hardware: hardware,
                    identity: identity
                ),
                memberMemoryManagementModel: nil,
                calendarAutomationModel: nil,
                diagnosticLogExportModel: diagnosticLogExportModel
            )
        case let .unavailable(message):
            return .unavailable(message: message)
        }
    }
}

private struct InMemoryDeviceAuthorizationStore: DeviceAuthorizationSetupStore {
    func setupState() async throws -> DeviceAuthorizationSetupState { .unconfigured }
    func insertDefaultIfAbsent(_: DeviceAuthorizationToken) async throws -> Bool { false }
    func save(_: DeviceAuthorizationToken) async throws {}
    func clearAuthorization(_: DeviceAuthorizationClearReason) async throws {}
}

private struct EmptyDiagnosticLogExportPort: DiagnosticLogExportPort {
    func fetchRecentEntries(since: Date) async throws -> [DiagnosticLogEntry] { [] }
}
