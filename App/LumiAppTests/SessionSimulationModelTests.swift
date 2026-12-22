import Foundation
import Combine
import LumiDomain
import LumiApplication
import LumiInfrastructure
import LumiPresentation
import Testing
@testable import LumiApp

@MainActor
@Suite("Session simulation dual-mode wrapper", .serialized, .timeLimit(.minutes(1)))
struct SessionSimulationModelTests {
    @Test("returning to ready resumes an awake kiosk but preserves initial manual wake")
    func returningToReadyResumesOnlyAwakeKiosk() async throws {
        let hardware = MockHardwareControlPort()
        let presence = ControlledVisitorPresenceMonitor()
        let voice = MockVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: ImmediateIdentityRecognitionPort(result: .unknown),
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator, hardware: hardware,
            visitorPresenceMonitor: presence
        )
        await model.resumeContinuousExperienceIfAwake()
        #expect(!model.isAwake)
        #expect(!model.isContinuousExperienceRunning)
        #expect(await voice.prewarmCallCount == 0)

        await model.wakeUp()
        await presence.waitForArrivalRequest()
        model.stopContinuousExperience()
        #expect(model.isAwake)
        #expect(!model.isContinuousExperienceRunning)

        await model.resumeContinuousExperienceIfAwake()
        await presence.waitForArrivalRequest(count: 2)
        #expect(model.isContinuousExperienceRunning)
        #expect(await voice.prewarmCallCount == 1)
        await model.resumeContinuousExperienceIfAwake()
        #expect(await presence.arrivalRequestCount == 2)
        model.stopContinuousExperience()
    }

    @Test("cancelled ready-route resumption cannot restart after delayed teardown")
    func cancelledReadyResumptionCannotRestart() async throws {
        let presence = DeterministicRestartPresenceMonitor()
        let hardware = MockHardwareControlPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: ImmediateIdentityRecognitionPort(result: .unknown),
            voice: ImmediateVoiceSessionPort()
        )
        let model = SessionSimulationModel(
            coordinator: coordinator, hardware: hardware,
            visitorPresenceMonitor: presence
        )
        model.startContinuousExperience()
        try #require(await presence.waitForVisitorRequest(count: 1))
        model.stopContinuousExperience()
        let resumption = Task { @MainActor in
            await model.resumeContinuousExperienceIfAwake()
        }
        await presence.waitForStopCall(count: 1)
        resumption.cancel()
        await presence.releaseStop()
        await resumption.value
        #expect(!model.isContinuousExperienceRunning)
        #expect(await presence.visitorWaitCount == 1)
        await presence.releaseAllVisitorsAsCancellation()
    }

    @Test("releasing the model cancels its pending vitality refresh immediately")
    func releasingModelCancelsVitalityRefresh() async throws {
        let hardware = MockHardwareControlPort()
        let presence = ControlledVisitorPresenceMonitor()
        defer { Task { await presence.stop() } }
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: ImmediateIdentityRecognitionPort(result: .unknown),
            voice: ImmediateVoiceSessionPort()
        )
        var model: SessionSimulationModel? = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            visitorPresenceMonitor: presence,
            storeArrivalVitalityService: StoreArrivalVitalityService()
        )
        model?.startContinuousExperience()
        await presence.waitForArrivalRequest()

        // Inspect the owned handle without adding a production API for tests.
        let refresh: Task<Void, Never> = try {
            let reflectedModel = try #require(model)
            return try #require(
                Mirror(reflecting: reflectedModel).children
                    .first { $0.label == "vitalityRefreshTask" }?.value
                    as? Task<Void, Never>
            )
        }()
        defer { refresh.cancel() }
        #expect(!refresh.isCancelled)
        weak var releasedModel = model
        model = nil

        try #require(await waitUntilCurrent { releasedModel == nil })
        #expect(refresh.isCancelled)
    }

    @Test("Conversation direction choices are payload-free and use the product labels")
    func conversationDirectionChoicesArePayloadFreeAndLabelled() {
        let choices = SessionSimulationModel.ConversationDirectionChoice.allCases

        #expect(choices == [
            .general,
            .preWorkoutReminder,
            .postWorkoutReview
        ])
        #expect(choices.map(\.label) == ["一般", "運動前提醒", "運動後 review"])

        for choice in choices {
            #expect(Mirror(reflecting: choice).children.isEmpty)
        }
    }

    @Test("memory mutation preparation succeeds while the kiosk is idle")
    func memoryMutationPreparationSucceedsWhileIdle() async {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = MockVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: VoiceSimulationControls(voice: voice)
        )

        #expect(await model.prepareForMemberMemoryMutation())
        #expect(await hardware.returnHomeCallCount == 0)
    }

    @Test("Selected direction reaches voice startup for an unknown visitor")
    func selectedDirectionReachesVoiceStartupForUnknownVisitor() async throws {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = MockVoiceSessionPort()
        let controlsRecorder = MockControlsRecorder(voice: voice)
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: controlsRecorder.controls()
        )

        try await moveToGreeting(model: model, hardware: hardware)
        #expect(model.canStartVoiceSession)

        model.startVoiceSession(direction: .postWorkoutReview)
        try #require(await controlsRecorder.waitForCompleteStartCall())
        #expect(await voice.startContexts == [.visitor])
        #expect(await voice.startDirections == [.postWorkoutReview])
        #expect(model.canStartVoiceSession == false)

        await controlsRecorder.allowCompleteStart()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
    }

    @Test("Failed direction startup remains retryable with the selected direction")
    func failedDirectionStartupRetainsRetryChoice() async throws {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = MockVoiceSessionPort()
        let controlsRecorder = MockControlsRecorder(voice: voice)
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: controlsRecorder.controls()
        )

        try await moveToGreeting(model: model, hardware: hardware)
        model.startVoiceSession(direction: .preWorkoutReminder)
        try #require(await controlsRecorder.waitForCompleteStartCall())
        await voice.failStart(with: TestVoiceFailure.injected)
        await controlsRecorder.allowCompleteStart()

        try #require(await waitUntilCurrent {
            model.errorMessage == "語音啟動失敗，請再試一次。"
        })
        #expect(model.canStartVoiceSession)

        await controlsRecorder.resetCompleteStartGate()
        model.startVoiceSession(direction: .preWorkoutReminder)
        try #require(await controlsRecorder.waitForCompleteStartCall())
        await controlsRecorder.allowCompleteStart()

        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        #expect(await voice.startDirections == [
            .preWorkoutReminder,
            .preWorkoutReminder
        ])
    }

    @Test("Mock mode keeps explicit readiness and injected event controls")
    func mockModeKeepsReadinessAndEvents() async throws {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = MockVoiceSessionPort()
        let controlsRecorder = MockControlsRecorder(voice: voice)
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: controlsRecorder.controls()
        )

        try await moveToGreeting(model: model, hardware: hardware)
        #expect(model.hasArtificialVoiceControls)

        model.startVoiceSession()
        try #require(await controlsRecorder.waitForCompleteStartCall())
        #expect(await voice.hasPendingStart)
        #expect(model.canSimulateUserSpeechStarted == false)

        await controlsRecorder.allowCompleteStart()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        #expect(await controlsRecorder.completeStartCallCount == 1)
        #expect(model.canSimulateUserSpeechStarted)

        model.simulateUserSpeechStarted()
        try #require(await waitUntilCurrent { model.assistantState == .listening })
        model.simulateUserSpeechEnded()
        try #require(await waitUntilCurrent { model.assistantState == .thinking })
        model.simulateResponseReady()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
    }

    @Test("Mock pending startup cancellation remains retryable and does not route setup")
    func pendingStartupCancellationRemainsRetryable() async throws {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = MockVoiceSessionPort()
        let controlsRecorder = MockControlsRecorder(voice: voice)
        let routing = RoutingRecorder()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: controlsRecorder.controls(),
            onAuthorizationRequired: {
                routing.recordRequest()
            }
        )

        try await moveToGreeting(model: model, hardware: hardware)
        model.startVoiceSession()
        try #require(await controlsRecorder.waitForCompleteStartCall())
        #expect(await voice.hasPendingStart)

        model.endSession(cause: .timeout)
        try #require(await waitUntilCurrent {
            if case .returningHome = model.pendingAction { return true }
            return false
        })
        #expect(await voice.hasPendingStart == false)
        #expect(model.errorMessage == nil)
        #expect(routing.requested == 0)

        await controlsRecorder.allowCompleteStart()
        model.completeReturnHome()
        try #require(await waitUntilCurrent { model.assistantState == .idle })
        #expect(model.errorMessage == nil)
    }

    @Test("Mock startup failure keeps exact generic retry copy and can retry")
    func mockStartupFailureKeepsRetryCopyAndRetryability() async throws {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = MockVoiceSessionPort()
        let controlsRecorder = MockControlsRecorder(voice: voice)
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: controlsRecorder.controls()
        )

        try await moveToGreeting(model: model, hardware: hardware)
        model.startVoiceSession()
        try #require(await controlsRecorder.waitForCompleteStartCall())
        #expect(await voice.hasPendingStart)
        await voice.failStart(with: TestVoiceFailure.injected)
        await controlsRecorder.allowCompleteStart()

        try #require(await waitUntilCurrent {
            model.errorMessage == "語音啟動失敗，請再試一次。"
        })
        #expect(model.pendingAction == nil)
        #expect(model.hasArtificialVoiceControls)

        await controlsRecorder.resetCompleteStartGate()
        model.startVoiceSession()
        try #require(await controlsRecorder.waitForCompleteStartCall())
        await controlsRecorder.allowCompleteStart()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
    }

    @Test("Live mode awaits the coordinator without artificial voice controls")
    func liveModeAwaitsCoordinatorWithoutMockControls() async throws {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = ImmediateVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: nil
        )

        try await moveToGreeting(model: model, hardware: hardware)
        #expect(model.hasArtificialVoiceControls == false)
        #expect(model.canSimulateUserSpeechStarted == false)
        #expect(model.canSimulateUserSpeechEnded == false)
        #expect(model.canSimulateResponseReady == false)
        #expect(model.canSimulateVoiceFailure == false)

        model.startVoiceSession()
        await voice.waitForStartCall()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        #expect(await voice.startCallCount == 1)
    }

    @Test("Automatic identity mode recognizes a known member and starts returning-member voice")
    func automaticIdentityStartsReturningMemberVoice() async throws {
        let hardware = MockHardwareControlPort()
        let memberID = try MemberID(rawValue: "tony")
        let confidence = try RecognitionConfidence(value: 0.78)
        let identity = ImmediateIdentityRecognitionPort(
            result: .known(memberID: memberID, confidence: confidence)
        )
        let voice = ImmediateVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            memberAddressResolver: { memberID in
                try? VoiceMemberAddress(spokenLabel: memberID.rawValue)
            }
        )

        try await moveToRecognizing(model: model, hardware: hardware)
        #expect(model.hasManualIdentityControls == false)
        model.recognizeVisitor()

        try #require(await waitUntilCurrent {
            model.assistantState == .greeting && model.pendingAction == nil
        })
        #expect(model.visitorGreeting == "tony，歡迎回來～")
        #expect(await identity.callCount == 1)

        model.startVoiceSession()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        #expect(await voice.startContexts == [.returningMember])
    }

    @Test("Automatic known identity without an approved address stays anonymous")
    func automaticIdentityWithoutAddressStaysAnonymous() async throws {
        let hardware = MockHardwareControlPort()
        let memberID = try MemberID(rawValue: "private-member-id")
        let confidence = try RecognitionConfidence(value: 0.78)
        let identity = ImmediateIdentityRecognitionPort(
            result: .known(memberID: memberID, confidence: confidence)
        )
        let voice = ImmediateVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil
        )

        try await moveToRecognizing(model: model, hardware: hardware)
        model.recognizeVisitor()

        try #require(await waitUntilCurrent {
            model.assistantState == .greeting && model.pendingAction == nil
        })
        #expect(model.visitorGreeting == "歡迎回來～")
    }

    @Test("Automatic identity mode keeps an unknown visitor on generic voice")
    func automaticIdentityStartsVisitorVoiceForUnknown() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil
        )

        try await moveToRecognizing(model: model, hardware: hardware)
        model.recognizeVisitor()

        try #require(await waitUntilCurrent {
            model.assistantState == .greeting && model.pendingAction == nil
        })
        #expect(model.visitorGreeting == "嗨，歡迎妳！")

        model.startVoiceSession()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        #expect(await voice.startContexts == [.visitor])
    }

    @Test("continuous experience recognizes, greets, and starts voice without manual controls")
    func continuousExperienceGreetsAutomatically() async throws {
        let hardware = MockHardwareControlPort()
        let memberID = try MemberID(rawValue: "ruby")
        let identity = ImmediateIdentityRecognitionPort(
            result: .known(
                memberID: memberID,
                confidence: try RecognitionConfidence(value: 0.82)
            )
        )
        let voice = ImmediateVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            memberAddressResolver: { candidate in
                candidate == memberID
                    ? try? VoiceMemberAddress(spokenLabel: "Ruby")
                    : nil
            },
            visitorPresenceMonitor: presence
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()

        try #require(await waitUntilCurrent {
            model.assistantState == .speaking
        })
        #expect(model.visitorGreeting == "Ruby，歡迎回來～")
        #expect(await identity.callCount == 1)
        #expect(await voice.startContexts == [.returningMember])
        #expect(model.isContinuousExperienceRunning)
    }

    @Test("arrival vitality is applied before automatic voice startup")
    func arrivalVitalityPrecedesVoice() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = DeferredStartVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let vitality = StoreArrivalVitalityService(
            clock: FixedStoreArrivalVitalityClock(value: .seconds(20))
        )
        for second in [0, 4, 8, 12, 16] {
            _ = await vitality.recordArrival(at: .seconds(second))
            _ = await vitality.markDeparture(at: .seconds(second + 3))
        }

        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence,
            storeArrivalVitalityService: vitality
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        await voice.waitForStartCall()

        #expect(model.arrivalVitality == .excited)
        #expect(model.avatarState == AvatarStateMapper().map(.greeting, vitality: .excited))
        #expect(await identity.callCount == 1)

        await voice.completeStart()
        model.stopContinuousExperience()
    }

    @Test("voice startup failure does not rearm the arrival latch")
    func voiceStartupFailureDoesNotRecountArrival() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = RetryingVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let vitality = StoreArrivalVitalityService(
            clock: FixedStoreArrivalVitalityClock(value: .seconds(16))
        )
        for second in [0, 4, 8, 12] {
            _ = await vitality.recordArrival(at: .seconds(second))
            _ = await vitality.markDeparture(at: .seconds(second + 3))
        }
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence,
            storeArrivalVitalityService: vitality
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()

        // The second monitor request proves the failed welcome completed its
        // existing cleanup/continue path before inspecting the first attempt.
        await presence.waitForArrivalRequest(count: 2)
        try #require(await waitUntilCurrent { model.assistantState == .idle })
        #expect(await voice.startCallCount == 1)
        #expect(await identity.callCount == 1)
        #expect(model.arrivalVitality == .happy)

        // The monitor can see the same face again after the failed welcome.
        // Existing retry behavior remains available, while the deduplicator
        // keeps the repeated observation out of the arrival count.
        await presence.signalArrival()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        #expect(await voice.startCallCount == 2)
        #expect(await identity.callCount == 2)
        #expect(model.arrivalVitality == .happy)

        model.stopContinuousExperience()
    }

    @Test("idle model can refresh vitality after the rolling window expires")
    func idleVitalityRefreshesAfterExpiry() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let vitality = StoreArrivalVitalityService()
        for second in [0, 4, 8, 12, 16, 20] {
            _ = await vitality.recordArrival(at: .seconds(second))
            if second < 20 {
                _ = await vitality.markDeparture(at: .seconds(second + 3))
            }
        }

        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence,
            storeArrivalVitalityService: vitality
        )

        await model.refreshArrivalVitality(at: .seconds(600))
        #expect(model.arrivalVitality == .happy)
        await model.refreshArrivalVitality(at: .seconds(612))
        #expect(model.arrivalVitality == .calm)
        #expect(model.assistantState == .idle)
    }

    @Test("a naturally stopped loop can restart its idle vitality refresh")
    func naturalStopThenRestartResumesVitalityRefresh() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let clock = MutableStoreArrivalVitalityClock(value: .seconds(16))
        let vitality = StoreArrivalVitalityService(clock: clock)
        for second in [0, 4, 8, 12] {
            _ = await vitality.recordArrival(at: .seconds(second))
            _ = await vitality.markDeparture(at: .seconds(second + 3))
        }
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence,
            storeArrivalVitalityService: vitality
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        await presence.waitForDepartureRequest()
        // Cancellation is the one monitor outcome that still ends the loop.
        await presence.failDeparture(with: CancellationError())
        try #require(await waitUntilCurrent {
            model.isContinuousExperienceRunning == false
        })

        clock.set(.seconds(612))
        model.startContinuousExperience()
        await presence.waitForArrivalRequest(count: 2)
        try await Task.sleep(for: .milliseconds(1_100))

        #expect(model.arrivalVitality == .calm)
        model.stopContinuousExperience()
    }

    @Test("wakeUp transitions isAwake, calls prewarm, and starts continuous experience")
    func wakeUpTransitionsStateAndStartsContinuousExperience() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = MockVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence
        )

        #expect(model.isAwake == false)
        #expect(model.isWakingUp == false)
        #expect(model.isContinuousExperienceRunning == false)
        #expect(await voice.prewarmCallCount == 0)

        await model.wakeUp()

        #expect(model.isAwake == true)
        #expect(model.isWakingUp == false)
        #expect(model.isContinuousExperienceRunning == true)
        #expect(await voice.prewarmCallCount == 1)

        model.stopContinuousExperience()
    }

    @Test("continuous experience waits for voice readiness before monitoring departure")
    func continuousExperienceWaitsForVoiceReadiness() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = DeferredStartVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        await voice.waitForStartCall()

        for _ in 0..<256 {
            await Task.yield()
        }
        #expect(await presence.departureRequestCount == 0)

        await voice.completeStart()
        await presence.waitForDepartureRequest()
        #expect(await presence.departureRequestCount == 1)

        model.stopContinuousExperience()
    }

    @Test("continuous experience publishes enrolled count and recognition display state")
    func continuousExperiencePublishesHomeStatus() async throws {
        let hardware = MockHardwareControlPort()
        let memberID = try MemberID(rawValue: "ruby")
        let identity = ImmediateIdentityRecognitionPort(
            result: .known(
                memberID: memberID,
                confidence: try RecognitionConfidence(value: 0.82)
            )
        )
        let voice = ImmediateVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let summary = FixedIdentityEnrollmentSummaryPort(count: 3)
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            memberAddressResolver: { candidate in
                candidate == memberID
                    ? try? VoiceMemberAddress(spokenLabel: "Ruby")
                    : nil
            },
            visitorPresenceMonitor: presence,
            identityEnrollmentSummary: summary
        )

        model.startContinuousExperience()
        try #require(await waitUntilCurrent {
            model.enrolledMemberCount == 3
        })
        #expect(model.recognitionDisplayStatus == .waiting)

        await presence.waitForArrivalRequest()
        await presence.signalArrival()

        try #require(await waitUntilCurrent {
            model.assistantState == .speaking
        })
        #expect(model.recognitionDisplayStatus == .known)
        #expect(await summary.callCount == 1)
    }

    @Test("confirmed departure ends the session and rearms recognition")
    func continuousExperienceRearmsAfterDeparture() async throws {
        var diagnostics: [SessionSimulationModel.ContinuousExperienceDiagnostic] = []
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence,
            onContinuousExperienceDiagnostic: { diagnostic in
                diagnostics.append(diagnostic)
            }
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        await presence.waitForDepartureRequest()
        await presence.signalDeparture()

        try #require(await waitUntilCurrent { model.assistantState == .idle })
        await presence.waitForArrivalRequest(count: 2)
        #expect(diagnostics.contains(.stageStarted(.finishSession)))
        #expect(await voice.startContexts == [.visitor])
        #expect(await hardware.returnHomeCallCount == 1)
    }

    @Test("idle session re-arms recognition after the rearm delay without confirmed departure")
    func idleTimeoutRearmsWithoutDeparture() async throws {
        var diagnostics: [SessionSimulationModel.ContinuousExperienceDiagnostic] = []
        let (model, presence, voice) = makeRearmModel(delay: .milliseconds(200)) {
            diagnostics.append($0)
        }
        try await endConversation(model: model, presence: presence, voice: voice)

        await presence.waitForArrivalRequest(count: 2)
        #expect(await presence.departureCancelCount == 1)
        #expect(diagnostics.contains(.rearmed(.timeout)))
        #expect(await presence.arrivalRequestCount == 2)
        model.stopContinuousExperience()
    }

    @Test("manual rearm after the session ended re-arms without waiting for the delay")
    func manualRearmAfterSessionEnded() async throws {
        var diagnostics: [SessionSimulationModel.ContinuousExperienceDiagnostic] = []
        let (model, presence, voice) = makeRearmModel(delay: .seconds(60)) {
            diagnostics.append($0)
        }
        try await endConversation(model: model, presence: presence, voice: voice)

        model.rearmContinuousExperience()
        await presence.waitForArrivalRequest(count: 2)
        #expect(await presence.departureCancelCount == 1)
        #expect(diagnostics.contains(.rearmed(.manual)))
        model.stopContinuousExperience()
    }

    @Test("rearm is ignored while the conversation is active")
    func rearmIgnoredDuringActiveConversation() async throws {
        let (model, presence, _) = makeRearmModel(delay: .milliseconds(100)) { _ in }
        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        await presence.waitForDepartureRequest()

        model.rearmContinuousExperience()
        try await Task.sleep(for: .milliseconds(500))
        #expect(model.assistantState == .speaking)
        #expect(await presence.arrivalRequestCount == 1)
        #expect(await presence.departureCancelCount == 0)
        model.stopContinuousExperience()
    }

    @Test("goodbye returns home but requires departure before greeting again")
    func naturalClosingWaitsForDepartureBeforeRearming() async throws {
        let hardware = MockHardwareControlPort()
        let voice = ImmediateVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: ImmediateIdentityRecognitionPort(result: .unknown),
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator, hardware: hardware,
            voiceSimulationControls: nil, visitorPresenceMonitor: presence
        )
        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        await presence.waitForDepartureRequest()
        await voice.emit(.conversationEndRequested)
        try #require(await waitUntilCurrent {
            model.assistantState == .idle && model.pendingAction == nil
        })
        #expect(await voice.stopCallCount == 1)
        #expect(await voice.startCallCount == 1)
        #expect(await presence.arrivalRequestCount == 1)
        #expect(await presence.departureRequestCount == 1)
        #expect(await hardware.returnHomeCallCount == 1)

        await presence.signalDeparture()
        await presence.waitForArrivalRequest(count: 2)
        await presence.signalArrival()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        #expect(await voice.startCallCount == 2)
        model.stopContinuousExperience()
    }

    @Test("confirmed departure cannot stop active assistant audio")
    func continuousDepartureWaitsForAssistantOutputToEnd() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort(
            automaticallyCompletesInitialOutput: false
        )
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        await voice.emit(.assistantOutputStarted)
        await presence.waitForDepartureRequest()
        await presence.signalDeparture()

        // Face presence is required for interaction: confirmed departure
        // immediately stops active voice output and returns to idle.
        try #require(await waitUntilCurrent { model.assistantState == .idle })
        #expect(await voice.stopCallCount == 1)
    }

    @Test("a stopped continuous generation cannot clear a freshly restarted loop")
    func stoppedContinuousGenerationCannotClearRestart() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let presence = DeferredStopVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest(count: 1)
        let restartTask = Task { @MainActor in
            await model.restartContinuousExperience()
        }

        await presence.waitForStopCall(count: 1)
        await presence.releaseFirstArrivalAsCancellation()
        await restartTask.value
        await presence.waitForArrivalRequest(count: 2)
        #expect(model.isContinuousExperienceRunning)

        model.stopContinuousExperience()
        await presence.releaseAllArrivalsAsCancellation()
    }

    @Test("continuous restart waits for presence teardown before a new visitor wait")
    func continuousRestartWaitsForPresenceTeardown() async throws {
        let presence = DeterministicRestartPresenceMonitor()
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence
        )

        model.startContinuousExperience()
        await presence.waitForVisitorRequest(count: 1)

        let restartTask = Task { @MainActor in
            await model.restartContinuousExperience()
        }

        await presence.waitForStopCall(count: 1)
        #expect(await presence.visitorWaitCount == 1)
        #expect(await presence.overlapDetected == false)

        await presence.releaseStop()
        await restartTask.value

        #expect(await presence.waitForVisitorRequest(count: 2))
        #expect(await presence.visitorWaitCount == 2)
        #expect(await presence.overlapDetected == false)

        model.stopContinuousExperience()
        await presence.releaseAllVisitorsAsCancellation()
    }

    @Test("a stop during pending restart prevents the loop from returning")
    func stopDuringPendingRestartPreventsLoopReturn() async throws {
        let presence = DeterministicRestartPresenceMonitor()
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence
        )

        model.startContinuousExperience()
        await presence.waitForVisitorRequest(count: 1)

        let restartTask = Task { @MainActor in
            await model.restartContinuousExperience()
        }
        await presence.waitForStopCall(count: 1)

        // Mirrors the view disappearing while the unstructured retry task is
        // still waiting for the prior monitor teardown.
        model.stopContinuousExperience()
        await presence.releaseStop()
        await restartTask.value

        #expect(model.isContinuousExperienceRunning == false)
        #expect(await presence.visitorWaitCount == 1)
        await presence.releaseAllVisitorsAsCancellation()
    }

    @Test("automatic retry delays back off and cap")
    func retryDelaysBackOffAndCap() {
        let delays = SessionSimulationModel.defaultRetryDelays
        #expect((1...6).map {
            SessionSimulationModel.retryDelay(afterFailure: $0, delays: delays)
        } == [2, 5, 10, 30, 30, 30].map { Duration.seconds($0) })
    }

    @Test("repeated camera stalls retry on their own and flowing frames clear and reset them")
    func repeatedStallsRecoverAutomatically() async throws {
        let kiosk = makeKiosk(retryDelays: [.zero, .seconds(3600)])
        kiosk.model.startContinuousExperience()
        await kiosk.presence.waitForArrivalRequest()
        await kiosk.presence.stallArrival()
        await kiosk.presence.waitForArrivalRequest(count: 2)
        #expect(kiosk.model.errorMessage != nil)

        await kiosk.presence.reportArrivalFrames()
        #expect(kiosk.model.errorMessage == nil)

        // The reset count makes the next failure use the first delay again.
        await kiosk.presence.stallArrival()
        await kiosk.presence.waitForArrivalRequest(count: 3)

        // A second consecutive failure takes the next, longer delay.
        await kiosk.presence.stallArrival()
        for _ in 0..<512 { await Task.yield() }
        #expect(await kiosk.presence.arrivalRequestCount == 3)
        #expect(kiosk.model.errorMessage != nil)
        #expect(kiosk.model.isContinuousExperienceRunning)
        kiosk.model.stopContinuousExperience()
    }

    @Test("a failed return home is retried instead of hanging the kiosk")
    func failedVisitEndIsRetried() async throws {
        let modelHardware = MockHardwareControlPort()
        let hardware = FailingOnceReturnHomePort()
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: ImmediateIdentityRecognitionPort(result: .unknown),
            voice: ImmediateVoiceSessionPort()
        )
        let model = SessionSimulationModel(
            coordinator: coordinator, hardware: modelHardware,
            voiceSimulationControls: nil, visitorPresenceMonitor: presence,
            retryDelays: [.zero]
        )
        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        await presence.waitForDepartureRequest()
        await presence.signalDeparture()

        // The same visit is finished again; no new arrival is needed.
        try #require(await waitUntilCurrent { model.errorMessage != nil })
        await presence.waitForDepartureRequest()
        #expect(await presence.arrivalRequestCount == 1)
        await presence.signalDeparture()
        await presence.waitForArrivalRequest(count: 2)
        #expect(model.assistantState == .idle)
        #expect(model.errorMessage == nil)
        #expect(await hardware.returnHomeCallCount == 2)
        model.stopContinuousExperience()
    }

    @Test("stopping during a backoff cancels it at once")
    func stopDuringBackoffCancelsIt() async throws {
        let kiosk = makeKiosk(retryDelays: [.seconds(3600)])
        kiosk.model.startContinuousExperience()
        await kiosk.presence.waitForArrivalRequest()
        await kiosk.presence.stallArrival()
        try #require(await waitUntilCurrent { kiosk.model.errorMessage != nil })

        #expect(await kiosk.model.prepareForMemberMemoryMutation())

        #expect(!kiosk.model.isContinuousExperienceRunning)
        #expect(kiosk.model.errorMessage == nil)
        #expect(await kiosk.presence.arrivalRequestCount == 1)
    }

    @Test("unexplained failures stay silent until the third consecutive one")
    func genericFailuresSurfaceOnThirdAttempt() async throws {
        let kiosk = makeKiosk(retryDelays: [.zero])
        kiosk.model.startContinuousExperience()
        for attempt in 1...2 {
            await kiosk.presence.waitForArrivalRequest(count: attempt)
            await kiosk.presence.failArrival()
        }
        await kiosk.presence.waitForArrivalRequest(count: 3)
        #expect(kiosk.model.errorMessage == nil)
        await kiosk.presence.failArrival()
        await kiosk.presence.waitForArrivalRequest(count: 4)
        #expect(kiosk.model.errorMessage == "自動辨識暫時無法使用，請再試一次。")
        await kiosk.presence.reportArrivalFrames()
        #expect(kiosk.model.errorMessage == nil)
        kiosk.model.stopContinuousExperience()
    }

    @Test("denied camera access is named from the first failure and still retried")
    func deniedCameraAccessIsSurfaced() async throws {
        let kiosk = makeKiosk(retryDelays: [.zero])
        kiosk.model.startContinuousExperience()
        await kiosk.presence.waitForArrivalRequest()
        await kiosk.presence.failArrival(
            with: VisitorPresenceMonitoringError.cameraPermissionDenied
        )
        await kiosk.presence.waitForArrivalRequest(count: 2)
        #expect(kiosk.model.errorMessage == "請到「設定」開啟 Lumi 的相機權限。")
        kiosk.model.stopContinuousExperience()
    }

    @Test("a voice fault is not cleared by camera frames but by the next successful welcome")
    func voiceFaultClearsAfterSuccessfulWelcome() async throws {
        let kiosk = makeKiosk(retryDelays: [.zero], voiceStart: .timedOutOnce)
        kiosk.model.startContinuousExperience()
        await kiosk.presence.waitForArrivalRequest()
        await kiosk.presence.signalArrival()
        await kiosk.presence.waitForArrivalRequest(count: 2)
        await kiosk.presence.reportArrivalFrames()
        #expect(kiosk.model.errorMessage == "語音啟動失敗，請再試一次。")

        await kiosk.presence.signalArrival()
        await kiosk.presence.waitForDepartureRequest()
        #expect(kiosk.model.errorMessage == nil)
        #expect(await kiosk.voice.startCallCount == 2)
        kiosk.model.stopContinuousExperience()
    }

    @Test("an ended conversation keeps the camera fault visible and waits for a fresh arrival")
    func departureFaultSurvivesIdleAndRearms() async throws {
        let kiosk = makeKiosk(retryDelays: [.milliseconds(200)])
        kiosk.model.startContinuousExperience()
        await kiosk.presence.waitForArrivalRequest()
        await kiosk.presence.signalArrival()
        await kiosk.presence.waitForDepartureRequest()
        await kiosk.presence.stallDeparture()
        try #require(await waitUntilCurrent { kiosk.model.errorMessage != nil })

        await kiosk.voice.emit(.conversationEndRequested)
        try #require(await waitUntilCurrent { kiosk.model.assistantState == .idle })
        #expect(kiosk.model.errorMessage != nil)

        await kiosk.presence.waitForArrivalRequest(count: 2)
        #expect(await kiosk.presence.departureRequestCount == 1)
        await kiosk.presence.reportArrivalFrames()
        #expect(kiosk.model.errorMessage == nil)
        kiosk.model.stopContinuousExperience()
    }

    @Test("background during the arrival wait stops the loop and return resumes it")
    func backgroundDuringArrivalWait() async throws {
        let kiosk = makeKiosk()
        await kiosk.model.wakeUp()
        await kiosk.presence.waitForArrivalRequest()

        await kiosk.model.enterBackground().value
        #expect(!kiosk.model.isContinuousExperienceRunning)
        #expect(await kiosk.voice.stopCallCount == 1)

        await kiosk.model.returnToForeground(isHomeSettingsPresented: false).value
        await kiosk.presence.waitForArrivalRequest(count: 2)
        #expect(kiosk.model.isContinuousExperienceRunning)
        #expect(kiosk.model.errorMessage == nil)
        kiosk.model.stopContinuousExperience()
    }

    @Test("background during speech ends the session without recording a departure")
    func backgroundDuringSpeech() async throws {
        var diagnostics: [SessionSimulationModel.ContinuousExperienceDiagnostic] = []
        let kiosk = makeKiosk(diagnostic: { diagnostics.append($0) })
        await kiosk.model.wakeUp()
        await kiosk.presence.waitForArrivalRequest()
        await kiosk.presence.signalArrival()
        await kiosk.presence.waitForDepartureRequest()
        try #require(await waitUntilCurrent { kiosk.model.assistantState == .speaking })

        await kiosk.model.enterBackground().value

        #expect(kiosk.model.assistantState == .idle)
        #expect(!kiosk.model.isContinuousExperienceRunning)
        #expect(await kiosk.voice.stopCallCount == 1)
        #expect(!diagnostics.contains(.operationSucceeded(.waitForDeparture)))

        await kiosk.model.returnToForeground(isHomeSettingsPresented: false).value
        await kiosk.presence.waitForArrivalRequest(count: 2)
        #expect(kiosk.model.errorMessage == nil)
        kiosk.model.stopContinuousExperience()
    }

    @Test("background during recognition abandons the visit and resumes cleanly")
    func backgroundDuringRecognition() async throws {
        let identity = SuspendingIdentityRecognitionPort()
        let kiosk = makeKiosk(identity: identity)
        await kiosk.model.wakeUp()
        await kiosk.presence.waitForArrivalRequest()
        await kiosk.presence.signalArrival()
        try #require(await waitUntilCurrent { kiosk.model.assistantState == .recognizing })

        await kiosk.model.enterBackground().value
        #expect(kiosk.model.assistantState == .idle)
        #expect(await kiosk.voice.startCallCount == 0)

        await kiosk.model.returnToForeground(isHomeSettingsPresented: false).value
        await kiosk.presence.waitForArrivalRequest(count: 2)
        #expect(kiosk.model.isContinuousExperienceRunning)
        #expect(kiosk.model.errorMessage == nil)
        kiosk.model.stopContinuousExperience()
    }

    @Test("quick background and active flips never run two loops")
    func quickForegroundFlips() async throws {
        let kiosk = makeKiosk()
        await kiosk.model.wakeUp()
        await kiosk.presence.waitForArrivalRequest()

        let first = kiosk.model.enterBackground()
        let second = kiosk.model.returnToForeground(isHomeSettingsPresented: false)
        await first.value
        await second.value
        await kiosk.presence.waitForArrivalRequest(count: 2)
        for _ in 0..<512 { await Task.yield() }
        #expect(await kiosk.presence.arrivalRequestCount == 2)
        #expect(kiosk.model.isContinuousExperienceRunning)

        let third = kiosk.model.enterBackground()
        let fourth = kiosk.model.returnToForeground(isHomeSettingsPresented: false)
        let fifth = kiosk.model.enterBackground()
        await third.value
        await fourth.value
        await fifth.value
        for _ in 0..<512 { await Task.yield() }
        #expect(!kiosk.model.isContinuousExperienceRunning)
        #expect(await kiosk.presence.arrivalRequestCount == 2)
    }

    @Test("return never resumes behind the settings sheet or before the first wake-up")
    func returnDoesNotResumeWhenNotReady() async throws {
        let kiosk = makeKiosk()
        await kiosk.model.enterBackground().value
        await kiosk.model.returnToForeground(isHomeSettingsPresented: false).value
        #expect(!kiosk.model.isContinuousExperienceRunning)
        #expect(!kiosk.model.isAwake)

        await kiosk.model.wakeUp()
        await kiosk.presence.waitForArrivalRequest()
        kiosk.model.stopContinuousExperience()
        await kiosk.model.enterBackground().value
        await kiosk.model.returnToForeground(isHomeSettingsPresented: true).value
        #expect(!kiosk.model.isContinuousExperienceRunning)
        #expect(await kiosk.presence.arrivalRequestCount == 1)
    }

    @Test("return during a fault retry resumes without the old message")
    func returnAfterBackoffClearsMessage() async throws {
        let kiosk = makeKiosk(retryDelays: [.seconds(3600)])
        await kiosk.model.wakeUp()
        await kiosk.presence.waitForArrivalRequest()
        await kiosk.presence.stallArrival()
        try #require(await waitUntilCurrent { kiosk.model.errorMessage != nil })

        await kiosk.model.enterBackground().value
        await kiosk.model.returnToForeground(isHomeSettingsPresented: false).value
        await kiosk.presence.waitForArrivalRequest(count: 2)
        #expect(kiosk.model.errorMessage == nil)
        kiosk.model.stopContinuousExperience()
    }

    @Test("continuous failures report a privacy-safe lifecycle stage")
    func continuousFailureReportsPrivacySafeStage() async throws {
        var diagnostics: [SessionSimulationModel.ContinuousExperienceDiagnostic] = []
        let presence = ControlledVisitorPresenceMonitor()
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence,
            retryDelays: [.seconds(3600)],
            onContinuousExperienceDiagnostic: { diagnostic in
                diagnostics.append(diagnostic)
            }
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        #expect(diagnostics == [
            .stageStarted(.waitForArrival),
            .operationStarted(.waitForArrival),
        ])

        await presence.signalArrival()
        try #require(await waitUntilCurrent {
            diagnostics.contains(.stageStarted(.welcomeIdentityAndVoice))
        })
        await presence.waitForDepartureRequest()
        #expect(diagnostics.contains(.stageStarted(.waitForDeparture)))
        #expect(diagnostics.contains(.operationSucceeded(.confirmPresence)))
        #expect(diagnostics.contains(.operationSucceeded(.orientToVisitor)))
        #expect(diagnostics.contains(.operationSucceeded(.recognizeVisitor)))
        #expect(diagnostics.contains(.operationSucceeded(.startVoiceSession)))
        #expect(diagnostics.contains(.operationStarted(.waitForDeparture)))

        await presence.failDeparture()
        try #require(await waitUntilCurrent {
            diagnostics.contains(.stageFailed(.waitForDeparture))
        })
        #expect(diagnostics.contains(.operationFailed(.waitForDeparture)))
        try #require(await waitUntilCurrent {
            model.errorMessage == "自動辨識暫時無法使用，請再試一次。"
        })

        let failureDiagnostics = diagnostics.filter {
            if case .stageFailed = $0 { return true }
            return false
        }
        #expect(failureDiagnostics == [.stageFailed(.waitForDeparture)])
        #expect(model.isContinuousExperienceRunning)
        model.stopContinuousExperience()
    }

    @Test("departure monitor failure preserves the conversation and resumes monitoring")
    func continuousDepartureFailurePreservesConversation() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence,
            retryDelays: [.zero]
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        await presence.waitForDepartureRequest()
        await presence.failDeparture()
        try #require(await waitUntilCurrent { model.errorMessage != nil })
        await presence.waitForDepartureRequest()

        #expect(await presence.departureRequestCount == 2)
        #expect(await presence.arrivalRequestCount == 1)
        #expect(model.isContinuousExperienceRunning)
        #expect(model.assistantState == .speaking)
        #expect(await voice.stopCallCount == 0)
        #expect(await hardware.returnHomeCallCount == 0)

        await presence.reportDepartureFrames()
        #expect(model.errorMessage == nil)
        model.stopContinuousExperience()
    }

    @Test("manual retry after a departure camera stall resumes monitoring the active visit")
    func departureCameraStallRetryPreservesVisit() async throws {
        let hardware = MockHardwareControlPort()
        let presence = ControlledVisitorPresenceMonitor()
        let voice = ImmediateVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware, identity: ImmediateIdentityRecognitionPort(result: .unknown), voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator, hardware: hardware,
            voiceSimulationControls: nil, visitorPresenceMonitor: presence,
            retryDelays: [.seconds(3600)]
        )
        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        await presence.waitForDepartureRequest()
        await presence.stallDeparture()
        try #require(await waitUntilCurrent { model.errorMessage != nil })
        #expect(model.isContinuousExperienceRunning)
        #expect(await presence.departureRequestCount == 1)
        await model.restartContinuousExperience()
        try #require(await waitUntilCurrent { model.isContinuousExperienceRunning })
        for _ in 0..<4_096 {
            if await presence.departureRequestCount == 2 { break }
            await Task.yield()
        }
        #expect(await presence.departureRequestCount == 2)
        #expect(await presence.arrivalRequestCount == 1)
        #expect(await voice.startCallCount == 1)
        model.stopContinuousExperience()
    }

    @Test("camera stall shows a retry action at once and the button restarts during backoff")
    func cameraStallOffersImmediateManualRetry() async throws {
        let hardware = MockHardwareControlPort()
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: ImmediateIdentityRecognitionPort(result: .unknown),
            voice: ImmediateVoiceSessionPort()
        )
        let model = SessionSimulationModel(
            coordinator: coordinator, hardware: hardware,
            voiceSimulationControls: nil, visitorPresenceMonitor: presence,
            retryDelays: [.seconds(3600)]
        )
        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.stallArrival()
        try #require(await waitUntilCurrent {
            model.errorMessage == "自動辨識暫時無法使用，請再試一次。"
        })
        #expect(model.isContinuousExperienceRunning)
        #expect(await presence.arrivalRequestCount == 1)
        await model.restartContinuousExperience()
        await presence.waitForArrivalRequest(count: 2)
        #expect(model.errorMessage == nil)
        model.stopContinuousExperience()
    }

    @Test("voice startup timeout shows a retry action and keeps the loop waiting")
    func voiceTimeoutShowsRetryActionWhileBackingOff() async throws {
        let hardware = MockHardwareControlPort()
        let presence = ControlledVisitorPresenceMonitor()
        let voice = ImmediateVoiceSessionPort(startBehavior: .timedOut)
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware, identity: ImmediateIdentityRecognitionPort(result: .unknown), voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator, hardware: hardware,
            voiceSimulationControls: nil, visitorPresenceMonitor: presence,
            retryDelays: [.seconds(3600)]
        )
        model.startContinuousExperience()
        await presence.waitForArrivalRequest()
        await presence.signalArrival()
        try #require(await waitUntilCurrent {
            model.errorMessage == "語音啟動失敗，請再試一次。"
        })
        #expect(model.isContinuousExperienceRunning)
        #expect(await voice.startCallCount == 1)
        #expect(await presence.arrivalRequestCount == 1)
        model.stopContinuousExperience()
    }

    @Test("transient arrival failure does not stop continuous experience and resumes waiting")
    func continuousArrivalFailureRecoversAndResumes() async throws {
        let hardware = MockHardwareControlPort()
        let identity = ImmediateIdentityRecognitionPort(result: .unknown)
        let voice = ImmediateVoiceSessionPort()
        let presence = ControlledVisitorPresenceMonitor()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            voiceSimulationControls: nil,
            visitorPresenceMonitor: presence
        )

        model.startContinuousExperience()
        await presence.waitForArrivalRequest(count: 1)
        await presence.failArrival()

        await presence.waitForArrivalRequest(count: 2)
        #expect(model.isContinuousExperienceRunning)

        await presence.signalArrival()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })
        #expect(model.isContinuousExperienceRunning)

        model.stopContinuousExperience()
    }

    @Test("Authorization-required startup invokes routing exactly once")
    func authorizationRequiredRoutesExactlyOnce() async throws {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = ImmediateVoiceSessionPort(startBehavior: .authorizationRequired)
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let routing = RoutingRecorder()
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: nil,
            onAuthorizationRequired: {
                routing.recordRequest()
            }
        )

        try await moveToGreeting(model: model, hardware: hardware)
        model.startVoiceSession()

        await voice.waitForStartCall()
        try #require(await waitUntilCurrent { routing.requested > 0 })
        #expect(routing.requested == 1)
        #expect(model.errorMessage == nil)
        #expect(model.assistantState == .greeting)
    }

    @Test("Active authorization-required event routes setup exactly once")
    func activeAuthorizationRequiredRoutesExactlyOnce() async throws {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = ImmediateVoiceSessionPort()
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let routing = RoutingRecorder()
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: nil,
            onAuthorizationRequired: {
                routing.recordRequest()
            }
        )

        try await moveToGreeting(model: model, hardware: hardware)
        model.startVoiceSession()
        await voice.waitForStartCall()
        try #require(await waitUntilCurrent { model.assistantState == .speaking })

        await voice.emit(.authorizationRequired)
        try #require(await waitUntilCurrent { routing.requested > 0 })
        #expect(routing.requested == 1)
        #expect(model.assistantState == .speaking)
        #expect(model.errorMessage == nil)

        await voice.emit(.authorizationRequired)
        try #require(await waitUntilCurrent { routing.requested > 1 })
        #expect(routing.requested == 2)
    }

    @Test("Ordinary startup failure keeps generic retry and never routes setup")
    func ordinaryStartupFailureDoesNotRouteSetup() async throws {
        let hardware = MockHardwareControlPort()
        let identity = MockIdentityRecognitionAdapter()
        let voice = ImmediateVoiceSessionPort(startBehavior: .ordinaryFailure)
        let coordinator = AssistantSessionCoordinator(
            hardware: hardware,
            identity: identity,
            voice: voice
        )
        let routing = RoutingRecorder()
        let model = SessionSimulationModel(
            coordinator: coordinator,
            hardware: hardware,
            identity: identity,
            voiceSimulationControls: nil,
            onAuthorizationRequired: {
                routing.recordRequest()
            }
        )

        try await moveToGreeting(model: model, hardware: hardware)
        model.startVoiceSession()

        await voice.waitForStartCall()
        try #require(await waitUntilCurrent {
            model.errorMessage == "語音啟動失敗，請再試一次。"
        })
        #expect(routing.requested == 0)
        #expect(model.assistantState == .greeting)
    }
}

@MainActor
private func makeKiosk(
    retryDelays: [Duration] = SessionSimulationModel.defaultRetryDelays,
    voiceStart: ImmediateVoiceSessionPort.StartBehavior = .success,
    identity: any IdentityRecognitionPort =
        ImmediateIdentityRecognitionPort(result: .unknown),
    diagnostic: @escaping @MainActor
        (SessionSimulationModel.ContinuousExperienceDiagnostic) -> Void = { _ in }
) -> (
    model: SessionSimulationModel,
    presence: ControlledVisitorPresenceMonitor,
    voice: ImmediateVoiceSessionPort
) {
    let hardware = MockHardwareControlPort()
    let voice = ImmediateVoiceSessionPort(startBehavior: voiceStart)
    let presence = ControlledVisitorPresenceMonitor()
    let coordinator = AssistantSessionCoordinator(
        hardware: hardware, identity: identity, voice: voice
    )
    let model = SessionSimulationModel(
        coordinator: coordinator,
        hardware: hardware,
        voiceSimulationControls: nil,
        visitorPresenceMonitor: presence,
        retryDelays: retryDelays,
        onContinuousExperienceDiagnostic: diagnostic
    )
    return (model, presence, voice)
}

private actor SuspendingIdentityRecognitionPort: IdentityRecognitionPort {
    func recognizeCurrentVisitor() async throws -> RecognitionResult {
        try await Task.sleep(for: .seconds(3600))
        return .unknown
    }
}

@MainActor
private func makeRearmModel(
    delay: Duration,
    diagnostic: @escaping @MainActor (SessionSimulationModel.ContinuousExperienceDiagnostic) -> Void
) -> (SessionSimulationModel, ControlledVisitorPresenceMonitor, ImmediateVoiceSessionPort) {
    let hardware = MockHardwareControlPort()
    let voice = ImmediateVoiceSessionPort()
    let presence = ControlledVisitorPresenceMonitor()
    let coordinator = AssistantSessionCoordinator(
        hardware: hardware,
        identity: ImmediateIdentityRecognitionPort(result: .unknown),
        voice: voice
    )
    let model = SessionSimulationModel(
        coordinator: coordinator,
        hardware: hardware,
        voiceSimulationControls: nil,
        visitorPresenceMonitor: presence,
        rearmDelay: delay,
        onContinuousExperienceDiagnostic: diagnostic
    )
    return (model, presence, voice)
}

@MainActor
private func endConversation(
    model: SessionSimulationModel,
    presence: ControlledVisitorPresenceMonitor,
    voice: ImmediateVoiceSessionPort
) async throws {
    model.startContinuousExperience()
    await presence.waitForArrivalRequest()
    await presence.signalArrival()
    try #require(await waitUntilCurrent { model.assistantState == .speaking })
    await presence.waitForDepartureRequest()
    await voice.emit(.conversationEndRequested)
    try #require(await waitUntilCurrent {
        model.assistantState == .idle && model.pendingAction == nil
    })
}

@MainActor
private func moveToGreeting(
    model: SessionSimulationModel,
    hardware: MockHardwareControlPort
) async throws {
    model.confirm(direction: .center)
    try #require(await waitUntilCurrent {
        model.assistantState == .detected(direction: .center) && model.pendingAction == nil
    })

    model.begin()
    try #require(await waitUntilCurrent { model.assistantState == .rotating })
    #expect(model.canCompleteRotation)
    model.completeArrival()
    try #require(await waitUntilCurrent {
        model.assistantState == .recognizing && model.pendingAction == nil
    })

    model.resolveVisitor(.unknown)
    try #require(await waitUntilCurrent {
        model.assistantState == .greeting && model.pendingAction == nil
    })
}

@MainActor
private func moveToRecognizing(
    model: SessionSimulationModel,
    hardware: MockHardwareControlPort
) async throws {
    model.confirm(direction: .center)
    try #require(await waitUntilCurrent {
        model.assistantState == .detected(direction: .center) && model.pendingAction == nil
    })

    model.begin()
    try #require(await waitUntilCurrent { model.assistantState == .rotating })
    model.completeArrival()
    try #require(await waitUntilCurrent {
        model.assistantState == .recognizing && model.pendingAction == nil
    })
}

@MainActor
private func waitUntilCurrent(
    _ condition: @escaping @MainActor () -> Bool
) async -> Bool {
    // The full App test target runs multiple Swift Testing suites in parallel.
    // Keep this bounded while allowing the coordinator and its state-stream
    // consumer enough executor turns under that load.
    for _ in 0..<4_096 {
        if condition() { return true }
        await Task.yield()
    }
    return condition()
}

private enum TestVoiceFailure: Error, Equatable, Sendable {
    case injected
}

@MainActor
private final class RoutingRecorder {
    var requested = 0

    func recordRequest() {
        requested += 1
    }
}

private actor MockControlsRecorder {
    private let voice: MockVoiceSessionPort
    private let completeStartCallContinuation: AsyncStream<Void>.Continuation
    private var completeStartCallIterator: AsyncStream<Void>.Iterator
    private(set) var completeStartCallCount = 0
    private var completeStartGateContinuation: CheckedContinuation<Void, Never>?
    private var completeStartGateIsOpen = false

    init(voice: MockVoiceSessionPort) {
        self.voice = voice
        let completeStartCall = AsyncStream<Void>.makeStream(
            of: Void.self,
            bufferingPolicy: .unbounded
        )
        self.completeStartCallContinuation = completeStartCall.continuation
        self.completeStartCallIterator = completeStartCall.stream.makeAsyncIterator()
    }

    nonisolated func controls() -> VoiceSimulationControls {
        let recorder = self
        return VoiceSimulationControls(
            hasPendingStart: {
                await recorder.hasPendingStart()
            },
            completeStart: {
                await recorder.completeStart()
            },
            emit: { event in
                await recorder.emit(event)
            }
        )
    }

    func waitForCompleteStartCall() async -> Bool {
        var iterator = completeStartCallIterator
        let event: Void? = await iterator.next()
        completeStartCallIterator = iterator
        return event != nil
    }

    func allowCompleteStart() {
        completeStartGateIsOpen = true
        completeStartGateContinuation?.resume()
        completeStartGateContinuation = nil
    }

    func resetCompleteStartGate() {
        completeStartGateIsOpen = false
        completeStartCallCount = 0
    }

    private func hasPendingStart() async -> Bool {
        await voice.hasPendingStart
    }

    private func completeStart() async {
        completeStartCallCount += 1
        completeStartCallContinuation.yield(())
        if !completeStartGateIsOpen {
            await withCheckedContinuation { continuation in
                if completeStartGateIsOpen {
                    continuation.resume()
                } else {
                    completeStartGateContinuation = continuation
                }
            }
        }
        await voice.completeStart()
    }

    private func emit(_ event: VoiceSessionEvent) async {
        await voice.emit(event)
    }
}

private actor FailingOnceReturnHomePort: HardwareControlPort {
    private(set) var returnHomeCallCount = 0

    func rotate(to angle: RotationAngle) async throws {}

    func returnHome() async throws {
        returnHomeCallCount += 1
        if returnHomeCallCount == 1 { throw TestVoiceFailure.injected }
    }

    func stop() async {}
}

private actor ImmediateVoiceSessionPort: VoiceSessionPort {
    enum StartBehavior: Sendable {
        case success
        case authorizationRequired
        case ordinaryFailure
        case timedOut
        case timedOutOnce
    }

    private let startBehavior: StartBehavior
    private let automaticallyCompletesInitialOutput: Bool
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0
    private(set) var startContexts: [VoiceContext] = []
    private var continuation: AsyncStream<VoiceSessionEvent>.Continuation?
    private var startCallWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        startBehavior: StartBehavior = .success,
        automaticallyCompletesInitialOutput: Bool = true
    ) {
        self.startBehavior = startBehavior
        self.automaticallyCompletesInitialOutput = automaticallyCompletesInitialOutput
    }

    func start(context: VoiceContext) async throws {
        startCallCount += 1
        startContexts.append(context)
        let waiters = startCallWaiters
        startCallWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        switch startBehavior {
        case .success:
            if automaticallyCompletesInitialOutput {
                continuation?.yield(.assistantOutputStarted)
                continuation?.yield(.assistantOutputEnded)
            }
            return
        case .authorizationRequired:
            throw VoiceSessionAuthorizationError.authorizationRequired
        case .ordinaryFailure:
            throw TestVoiceFailure.injected
        case .timedOut:
            throw OpenAIRealtimeAdapterError.startTimedOut
        case .timedOutOnce:
            if startCallCount == 1 {
                throw OpenAIRealtimeAdapterError.startTimedOut
            }
            continuation?.yield(.assistantOutputStarted)
            continuation?.yield(.assistantOutputEnded)
        }
    }

    func waitForStartCall() async {
        if startCallCount > 0 { return }
        await withCheckedContinuation { waiter in
            if startCallCount > 0 {
                waiter.resume()
            } else {
                startCallWaiters.append(waiter)
            }
        }
    }

    func eventUpdates() async -> AsyncStream<VoiceSessionEvent> {
        let pair = AsyncStream<VoiceSessionEvent>.makeStream(
            of: VoiceSessionEvent.self,
            bufferingPolicy: .unbounded
        )
        continuation = pair.continuation
        return pair.stream
    }

    func emit(_ event: VoiceSessionEvent) {
        continuation?.yield(event)
    }

    func stop() async {
        stopCallCount += 1
        continuation?.finish()
        continuation = nil
    }
}

private actor RetryingVoiceSessionPort: VoiceSessionPort {
    private(set) var startCallCount = 0
    private var continuation: AsyncStream<VoiceSessionEvent>.Continuation?

    func start(context _: VoiceContext) async throws {
        startCallCount += 1
        if startCallCount == 1 {
            throw TestVoiceFailure.injected
        }
    }

    func eventUpdates() async -> AsyncStream<VoiceSessionEvent> {
        let pair = AsyncStream<VoiceSessionEvent>.makeStream(
            of: VoiceSessionEvent.self,
            bufferingPolicy: .unbounded
        )
        continuation = pair.continuation
        return pair.stream
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}

private struct FixedStoreArrivalVitalityClock:
    StoreArrivalVitalityClock,
    Sendable
{
    let value: Duration

    func now() -> Duration { value }
}

private final class MutableStoreArrivalVitalityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Duration

    init(value: Duration) {
        current = value
    }

    func set(_ value: Duration) {
        lock.lock()
        current = value
        lock.unlock()
    }

    func now() -> Duration {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
}

extension MutableStoreArrivalVitalityClock: StoreArrivalVitalityClock {}

private actor DeferredStartVoiceSessionPort: VoiceSessionPort {
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var startCallWaiters: [CheckedContinuation<Void, Never>] = []
    private var eventContinuation: AsyncStream<VoiceSessionEvent>.Continuation?

    func start(context _: VoiceContext) async throws {
        let waiters = startCallWaiters
        startCallWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        try await withCheckedThrowingContinuation {
            startContinuation = $0
        }
    }

    func waitForStartCall() async {
        if startContinuation != nil { return }
        await withCheckedContinuation { waiter in
            if startContinuation != nil {
                waiter.resume()
            } else {
                startCallWaiters.append(waiter)
            }
        }
    }

    func completeStart() {
        startContinuation?.resume()
        startContinuation = nil
    }

    func eventUpdates() async -> AsyncStream<VoiceSessionEvent> {
        let pair = AsyncStream<VoiceSessionEvent>.makeStream(
            of: VoiceSessionEvent.self,
            bufferingPolicy: .unbounded
        )
        eventContinuation = pair.continuation
        return pair.stream
    }

    func stop() async {
        startContinuation?.resume(throwing: CancellationError())
        startContinuation = nil
        eventContinuation?.finish()
        eventContinuation = nil
    }
}

private actor ImmediateIdentityRecognitionPort: IdentityRecognitionPort {
    private let result: RecognitionResult
    private(set) var callCount = 0

    init(result: RecognitionResult) {
        self.result = result
    }

    func recognizeCurrentVisitor() async throws -> RecognitionResult {
        callCount += 1
        return result
    }
}

private actor ControlledVisitorPresenceMonitor: VisitorPresenceMonitoringPort {
    private var arrivalContinuation: CheckedContinuation<Void, Error>?
    private var departureContinuation: CheckedContinuation<Void, Error>?
    private(set) var arrivalRequestCount = 0
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var departureWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopCallCount = 0
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var departureRequestCount = 0
    private(set) var departureCancelCount = 0
    private var arrivalFrames: (@Sendable () async -> Void)?
    private var departureFrames: (@Sendable () async -> Void)?

    func waitForVisitor(
        onGuidanceChange _: @escaping @Sendable (VisitorPresenceGuidance) async -> Void,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws {
        arrivalFrames = onFramesFlowing
        try await waitForVisitor()
    }

    func waitForDeparture(
        allowsPersonChangeDetection _: @escaping @Sendable () async -> Bool,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws {
        departureFrames = onFramesFlowing
        try await waitForDeparture()
    }

    func reportArrivalFrames() async { await arrivalFrames?() }
    func reportDepartureFrames() async { await departureFrames?() }

    func failArrival(with error: any Error) {
        arrivalContinuation?.resume(throwing: error)
        arrivalContinuation = nil
    }

    func waitForVisitor() async throws {
        arrivalRequestCount += 1
        let ready = arrivalWaiters.filter { arrivalRequestCount >= $0.0 }
        arrivalWaiters.removeAll { arrivalRequestCount >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
        try await withCheckedThrowingContinuation { arrivalContinuation = $0 }
    }

    func waitForDeparture() async throws {
        departureRequestCount += 1
        for waiter in departureWaiters { waiter.resume() }
        departureWaiters.removeAll()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    departureCancelCount += 1
                    continuation.resume(throwing: CancellationError())
                } else {
                    departureContinuation = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelDeparture() }
        }
    }

    private func cancelDeparture() {
        guard let continuation = departureContinuation else { return }
        departureCancelCount += 1
        departureContinuation = nil
        continuation.resume(throwing: CancellationError())
    }

    func stop() async {
        stopCallCount += 1
        let ready = stopWaiters
        stopWaiters.removeAll()
        for waiter in ready { waiter.resume() }
        arrivalContinuation?.resume(throwing: CancellationError())
        arrivalContinuation = nil
        departureContinuation?.resume(throwing: CancellationError())
        departureContinuation = nil
    }

    func waitForArrivalRequest(count: Int = 1) async {
        if arrivalRequestCount >= count { return }
        await withCheckedContinuation { arrivalWaiters.append((count, $0)) }
    }

    func waitForDepartureRequest() async {
        if departureContinuation != nil { return }
        await withCheckedContinuation { departureWaiters.append($0) }
    }

    func waitForStopCall() async {
        if stopCallCount > 0 { return }
        await withCheckedContinuation { stopWaiters.append($0) }
    }

    func signalArrival() {
        arrivalContinuation?.resume()
        arrivalContinuation = nil
    }

    func failArrival() {
        arrivalContinuation?.resume(throwing: TestVoiceFailure.injected)
        arrivalContinuation = nil
    }

    func stallArrival() {
        arrivalContinuation?.resume(throwing: VisitorPresenceMonitoringError.stalled)
        arrivalContinuation = nil
    }

    func signalDeparture() {
        departureContinuation?.resume()
        departureContinuation = nil
    }

    func failDeparture() {
        departureContinuation?.resume(throwing: TestVoiceFailure.injected)
        departureContinuation = nil
    }

    func failDeparture(with error: any Error) {
        departureContinuation?.resume(throwing: error)
        departureContinuation = nil
    }

    func stallDeparture() {
        departureContinuation?.resume(throwing: VisitorPresenceMonitoringError.stalled)
        departureContinuation = nil
    }
}

private actor DeferredStopVisitorPresenceMonitor: VisitorPresenceMonitoringPort {
    private var arrivalContinuations: [CheckedContinuation<Void, Error>] = []
    private var arrivalRequestCount = 0
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var stopCallCount = 0
    private var stopWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func waitForVisitor() async throws {
        arrivalRequestCount += 1
        let ready = arrivalWaiters.filter { arrivalRequestCount >= $0.0 }
        arrivalWaiters.removeAll { arrivalRequestCount >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
        try await withCheckedThrowingContinuation {
            arrivalContinuations.append($0)
        }
    }

    func waitForDeparture() async throws {
        throw CancellationError()
    }

    func stop() async {
        stopCallCount += 1
        let ready = stopWaiters.filter { stopCallCount >= $0.0 }
        stopWaiters.removeAll { stopCallCount >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
    }

    func waitForArrivalRequest(count: Int) async {
        if arrivalRequestCount >= count { return }
        await withCheckedContinuation { arrivalWaiters.append((count, $0)) }
    }

    func waitForStopCall(count: Int) async {
        if stopCallCount >= count { return }
        await withCheckedContinuation { stopWaiters.append((count, $0)) }
    }

    func releaseFirstArrivalAsCancellation() {
        guard !arrivalContinuations.isEmpty else { return }
        arrivalContinuations.removeFirst().resume(throwing: CancellationError())
    }

    func releaseAllArrivalsAsCancellation() {
        let continuations = arrivalContinuations
        arrivalContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: CancellationError())
        }
    }
}

private actor DeterministicRestartPresenceMonitor: VisitorPresenceMonitoringPort {
    private var visitorContinuations: [CheckedContinuation<Void, Error>] = []
    private var visitorRequestWaiters: [(Int, CheckedContinuation<Bool, Never>)] = []
    private var stopContinuations: [CheckedContinuation<Void, Never>] = []
    private var stopWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var stopReleased = false

    private(set) var visitorWaitCount = 0
    private(set) var stopCallCount = 0
    private(set) var overlapDetected = false

    func waitForVisitor() async throws {
        visitorWaitCount += 1
        let ready = visitorRequestWaiters.filter { visitorWaitCount >= $0.0 }
        visitorRequestWaiters.removeAll { visitorWaitCount >= $0.0 }
        for (_, waiter) in ready { waiter.resume(returning: true) }

        guard stopCallCount == 0 || stopReleased else {
            overlapDetected = true
            throw TestVoiceFailure.injected
        }

        try await withCheckedThrowingContinuation {
            visitorContinuations.append($0)
        }
    }

    func waitForDeparture() async throws {
        throw CancellationError()
    }

    func stop() async {
        stopCallCount += 1
        let ready = stopWaiters.filter { stopCallCount >= $0.0 }
        stopWaiters.removeAll { stopCallCount >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }

        if !stopReleased {
            await withCheckedContinuation {
                stopContinuations.append($0)
            }
        }

        let continuations = visitorContinuations
        visitorContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: CancellationError())
        }
    }

    func waitForVisitorRequest(count: Int) async -> Bool {
        if visitorWaitCount >= count { return true }
        return await withCheckedContinuation {
            visitorRequestWaiters.append((count, $0))
        }
    }

    func waitForStopCall(count: Int) async {
        if stopCallCount >= count { return }
        await withCheckedContinuation {
            stopWaiters.append((count, $0))
        }
    }

    func releaseStop() {
        stopReleased = true
        let continuations = stopContinuations
        stopContinuations.removeAll()
        for continuation in continuations { continuation.resume() }
    }

    func releaseAllVisitorsAsCancellation() {
        let continuations = visitorContinuations
        visitorContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: CancellationError())
        }
    }
}

private actor FixedIdentityEnrollmentSummaryPort: IdentityEnrollmentSummaryPort {
    private let count: Int
    private(set) var callCount = 0

    init(count: Int) {
        self.count = count
    }

    func enrolledMemberCount() async throws -> Int {
        callCount += 1
        return count
    }
}
