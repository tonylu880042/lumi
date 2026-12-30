import LumiApplication
import LumiDomain
import LumiPresentation
import Testing

@Suite("QuickInteractionModel L1/L2 behavior")
@MainActor
struct QuickInteractionModelTests {
    private actor StubTurnPort: QuickTurnPort {
        var responses: [Result<QuickTurnResponse, QuickTurnError>]
        var receivedRequests: [QuickTurnRequest] = []

        init(responses: [Result<QuickTurnResponse, QuickTurnError>]) {
            self.responses = responses
        }

        func submit(_ request: QuickTurnRequest) async throws -> QuickTurnResponse {
            receivedRequests.append(request)
            guard !responses.isEmpty else { throw QuickTurnError.unavailable }
            switch responses.removeFirst() {
            case let .success(response): return response
            case let .failure(error): throw error
            }
        }
    }

    @Test("L1 weekly count and call coach stay strictly local without calling turn port")
    func l1ActionsStayLocal() async {
        let turnPort = StubTurnPort(responses: [])
        var coachNotified = 0
        var spoken: [(String, QuickInteractionIntent, Bool)] = []

        let model = QuickInteractionModel(
            turnPort: turnPort,
            dictationPort: nil,
            contextProvider: {
                QuickInteractionVisitContext(
                    isReturningMember: true,
                    spokenLabel: "小美",
                    weeklyCount: 3,
                    isMeasurementWeek: true,
                    isSilentMode: false
                )
            },
            onNotifyCoach: { coachNotified += 1 },
            onSpeakShortReply: { text, intent, silent in
                spoken.append((text, intent, silent))
            }
        )

        await model.handleWeeklyCountTapped()
        #expect(model.replyBanner?.contains("3 次") == true)
        #expect(spoken.count == 1)
        #expect(spoken.first?.1 == .weeklyCount)
        #expect(model.turnsUsed == 0)

        await model.handleCallCoachTapped()
        #expect(coachNotified == 1)
        #expect(model.replyBanner == QuickInteractionPolicy.callCoachCopy)
        #expect(await turnPort.receivedRequests.isEmpty)
    }

    @Test("L2 enforces two-turn cap per visit and resets for new visit")
    func l2EnforcesTwoTurnCap() async {
        let turnPort = StubTurnPort(responses: [
            .success(QuickTurnResponse(intent: .generalReply, replyText: "第一題回覆", remainingDailyTurns: 50)),
            .success(QuickTurnResponse(intent: .privacyPolicy, replyText: "模型文字", remainingDailyTurns: 49)),
            .success(QuickTurnResponse(intent: .generalReply, replyText: "不該出現", remainingDailyTurns: 48)),
        ])

        let model = QuickInteractionModel(
            turnPort: turnPort,
            dictationPort: nil,
            contextProvider: {
                QuickInteractionVisitContext(isReturningMember: true, spokenLabel: "小美", weeklyCount: 2)
            },
            onNotifyCoach: {}
        )

        await model.submitUtterance("第一題")
        #expect(model.turnsUsed == 1)
        #expect(model.remainingTurns == 1)
        #expect(model.replyBanner == "第一題回覆")

        await model.submitUtterance("會存照片嗎？")
        #expect(model.turnsUsed == 2)
        #expect(model.remainingTurns == 0)
        // Known intent routes to $0 local copy instead of raw model text.
        #expect(model.replyBanner == QuickInteractionPolicy.privacyPolicyCopy)
        #expect(model.statusMessage == QuickInteractionModel.turnLimitReachedCopy)

        await model.submitUtterance("第三題")
        #expect(await turnPort.receivedRequests.count == 2)

        model.resetForNewVisit()
        #expect(model.turnsUsed == 0)
        #expect(model.remainingTurns == 2)
        #expect(model.replyBanner == nil)
    }

    @Test("L2 degrades gracefully to local-only mode on dailyBudgetReached")
    func l2DegradesOnDailyBudgetReached() async {
        let turnPort = StubTurnPort(responses: [.failure(.dailyBudgetReached)])
        let model = QuickInteractionModel(
            turnPort: turnPort,
            dictationPort: nil,
            contextProvider: {
                QuickInteractionVisitContext(isReturningMember: false)
            },
            onNotifyCoach: {}
        )

        await model.submitUtterance("請問這裡有體驗嗎？")
        #expect(model.isDegradedToLocalOnly)
        #expect(model.canStartAnotherTurn == false)
        #expect(model.statusMessage == QuickInteractionModel.localOnlyNoticeCopy)
    }

    private actor StubDictationPort: SpeechDictationPort {
        var reportedAvailability: SpeechDictationAvailability
        let failure: SpeechDictationFailure?
        var downloadCalled = 0

        init(
            availability: SpeechDictationAvailability,
            failure: SpeechDictationFailure? = nil
        ) {
            self.reportedAvailability = availability
            self.failure = failure
        }

        func availability() async -> SpeechDictationAvailability {
            reportedAvailability
        }

        func downloadModel(onProgress: @escaping @Sendable (Double) -> Void) async throws {
            downloadCalled += 1
            onProgress(0.5)
            onProgress(1.0)
            reportedAvailability = SpeechDictationAvailability(
                speechPermission: reportedAvailability.speechPermission,
                microphonePermission: reportedAvailability.microphonePermission,
                supportsOnDeviceRecognition: true,
                assetStatus: .installed
            )
        }

        func startListening() async throws -> AsyncStream<SpeechDictationEvent> {
            if let failure { throw failure }
            return AsyncStream { $0.finish() }
        }

        func stopListening() async {}
    }

    @Test("downloads offline speech model via AssetInventory port and transitions to ready")
    func downloadsOfflineSpeechModel() async {
        let port = StubDictationPort(
            availability: SpeechDictationAvailability(
                speechPermission: .authorized,
                microphonePermission: .authorized,
                supportsOnDeviceRecognition: false,
                assetStatus: .notInstalled
            ),
            failure: .onDeviceUnavailable
        )
        let model = QuickInteractionModel(
            turnPort: nil,
            dictationPort: port,
            contextProvider: { QuickInteractionVisitContext(isReturningMember: true) },
            onNotifyCoach: {}
        )

        await model.refreshDictationAvailability()
        #expect(model.dictationAvailability?.canDownloadAsset == true)
        #expect(model.dictationAvailability?.isReady == false)

        await model.toggleListening()
        #expect(model.showsDictationGuide)

        await model.downloadOfflineModel()
        #expect(await port.downloadCalled == 1)
        #expect(model.isDownloadingModel == false)
        #expect(model.dictationAvailability?.assetStatus == .installed)
        #expect(model.dictationAvailability?.isReady == true)
        #expect(!model.showsDictationGuide)
    }

    @Test("refreshes speech dictation availability and surfaces actionable permission/download guidance")
    func dictationAvailabilityAndGuidance() async {
        let deniedPort = StubDictationPort(
            availability: SpeechDictationAvailability(
                speechPermission: .denied,
                microphonePermission: .authorized,
                supportsOnDeviceRecognition: true
            ),
            failure: .permissionDenied
        )
        let deniedModel = QuickInteractionModel(
            turnPort: nil,
            dictationPort: deniedPort,
            contextProvider: { QuickInteractionVisitContext(isReturningMember: true) },
            onNotifyCoach: {}
        )

        await deniedModel.refreshDictationAvailability()
        #expect(deniedModel.dictationAvailability?.needsPermissionSettings == true)
        #expect(deniedModel.dictationAvailability?.isReady == false)

        await deniedModel.toggleListening()
        #expect(deniedModel.showsOpenSettingsAction)
        #expect(!deniedModel.showsDictationGuide)

        deniedModel.closeAskLumi()
        #expect(!deniedModel.showsOpenSettingsAction)

        let missingModelPort = StubDictationPort(
            availability: SpeechDictationAvailability(
                speechPermission: .authorized,
                microphonePermission: .authorized,
                supportsOnDeviceRecognition: false
            ),
            failure: .onDeviceUnavailable
        )
        let missingModel = QuickInteractionModel(
            turnPort: nil,
            dictationPort: missingModelPort,
            contextProvider: { QuickInteractionVisitContext(isReturningMember: true) },
            onNotifyCoach: {}
        )

        await missingModel.toggleListening()
        #expect(missingModel.showsDictationGuide)
        #expect(!missingModel.showsOpenSettingsAction)

        missingModel.resetForNewVisit()
        #expect(!missingModel.showsDictationGuide)
    }
}
