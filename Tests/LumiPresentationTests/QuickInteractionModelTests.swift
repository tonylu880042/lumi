import Foundation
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

    private final class MutableBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ newValue: T) { lock.withLock { value = newValue } }
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        func now() -> Date { lock.withLock { date } }
        func set(_ newDate: Date) { lock.withLock { date = newDate } }
        func advance(by interval: TimeInterval) { lock.withLock { date = date.addingTimeInterval(interval) } }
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

    private actor SuspendedTurnPort: QuickTurnPort {
        var requests: [QuickTurnRequest] = []
        private var continuations: [CheckedContinuation<QuickTurnResponse, Error>] = []

        func submit(_ request: QuickTurnRequest) async throws -> QuickTurnResponse {
            requests.append(request)
            return try await withCheckedThrowingContinuation { continuation in
                continuations.append(continuation)
            }
        }

        func resolveNext(_ response: QuickTurnResponse) {
            continuations.removeFirst().resume(returning: response)
        }
    }

    private actor SessionedDictationPort: SpeechDictationPort {
        var nextID: UInt64 = 0
        var activeID: UInt64?
        var stopCalls: [UInt64] = []
        private var startEnteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var startContinuations: [UInt64: CheckedContinuation<AsyncStream<SpeechDictationEvent>, Error>] = [:]
        private var streamContinuations: [UInt64: AsyncStream<SpeechDictationEvent>.Continuation] = [:]
        private var finalOnStop: [UInt64: String] = [:]

        func configureFinalOnStop(_ text: String, forSessionID id: UInt64) {
            finalOnStop[id] = text
        }

        func startListening() async throws -> AsyncStream<SpeechDictationEvent> {
            try await startListeningSession().stream
        }

        func startListeningSession() async throws -> (id: UInt64, stream: AsyncStream<SpeechDictationEvent>) {
            nextID &+= 1
            let id = nextID
            let stream = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AsyncStream<SpeechDictationEvent>, Error>) in
                startContinuations[id] = continuation
                let waiters = startEnteredWaiters
                startEnteredWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
            }
            return (id, stream)
        }

        func waitForStartEntered() async {
            if !startContinuations.isEmpty { return }
            await withCheckedContinuation { continuation in
                startEnteredWaiters.append(continuation)
            }
        }

        func resumeStart(sessionID id: UInt64) {
            let pair = AsyncStream<SpeechDictationEvent>.makeStream(of: SpeechDictationEvent.self)
            streamContinuations[id] = pair.continuation
            activeID = id
            startContinuations.removeValue(forKey: id)?.resume(returning: pair.stream)
        }

        func emit(_ event: SpeechDictationEvent, sessionID id: UInt64) {
            streamContinuations[id]?.yield(event)
        }

        func stopListening() async {
            if let activeID {
                await stopListening(sessionID: activeID)
            }
        }

        func stopListening(sessionID id: UInt64) async {
            stopCalls.append(id)
            guard activeID == id else { return }
            activeID = nil
            if let text = finalOnStop.removeValue(forKey: id) {
                streamContinuations[id]?.yield(.final(text))
            }
            streamContinuations.removeValue(forKey: id)?.finish()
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
            onSpeakShortReply: { text, intent, shouldContinue in
                spoken.append((text, intent, shouldContinue()))
            }
        )

        await model.handleWeeklyCountTapped()
        #expect(model.replyBanner?.contains("3 次") == true)
        #expect(spoken.count == 1)
        #expect(spoken.first?.1 == .weeklyCount)
        #expect(spoken.first?.2 == true)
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
        #expect(model.replyBanner == QuickInteractionPolicy.privacyPolicyCopy)
        #expect(model.statusMessage == QuickInteractionModel.turnLimitReachedCopy)

        await model.submitUtterance("第三題")
        #expect(await turnPort.receivedRequests.count == 2)

        model.resetForNewVisit()
        #expect(model.turnsUsed == 0)
        #expect(model.remainingTurns == 2)
        #expect(model.replyBanner == nil)
    }

    @Test("delayed TTS synthesis sees shouldContinue == false after visitor leaves")
    func delayedSynthesisRefusesPlaybackAfterVisitReset() async {
        let port = StubTurnPort(responses: [
            .success(QuickTurnResponse(intent: .generalReply, replyText: "舊回覆", remainingDailyTurns: 50))
        ])
        var canPlayAfterSynth = true
        var cancelSpeechCalls = 0
        var synthGate: CheckedContinuation<Void, Never>?

        let model = QuickInteractionModel(
            turnPort: port,
            dictationPort: nil,
            contextProvider: { QuickInteractionVisitContext(isReturningMember: true, spokenLabel: "A") },
            onNotifyCoach: {},
            onSpeakShortReply: { _, _, shouldContinue in
                await withCheckedContinuation { continuation in
                    synthGate = continuation
                }
                canPlayAfterSynth = shouldContinue()
            },
            onCancelSpeech: { cancelSpeechCalls += 1 }
        )

        let submitTask = Task { await model.submitUtterance("嗨") }
        while synthGate == nil { await Task.yield() }

        model.resetForNewVisit()
        synthGate?.resume()
        await submitTask.value

        #expect(cancelSpeechCalls == 1)
        #expect(!canPlayAfterSynth)
    }

    @Test("manual stop submits full final transcript once (both with partial and empty partial)")
    func manualStopDeliversFinalTranscriptOnce() async {
        for partial in ["幫我", ""] {
            let dictation = SessionedDictationPort()
            let turnPort = StubTurnPort(responses: [
                .success(QuickTurnResponse(intent: .callCoach, replyText: "好喔", remainingDailyTurns: 10))
            ])
            let model = QuickInteractionModel(
                turnPort: turnPort,
                dictationPort: dictation,
                contextProvider: { QuickInteractionVisitContext(isReturningMember: true) },
                onNotifyCoach: {}
            )

            model.openAskLumi()
            let startTask = Task { await model.toggleListening() }
            await dictation.waitForStartEntered()
            await dictation.resumeStart(sessionID: 1)
            await startTask.value

            await dictation.configureFinalOnStop("幫我叫教練", forSessionID: 1)
            if !partial.isEmpty {
                await dictation.emit(.partial(partial), sessionID: 1)
                await Task.yield()
            }

            await model.toggleListening()
            let sent = await turnPort.receivedRequests
            #expect(sent.count == 1)
            #expect(sent.first?.utterance == "幫我叫教練")
        }
    }

    @Test("rapid close and reopen ensures old startListening never stops the new recording")
    func rapidCloseReopenDoesNotStopNewSession() async {
        let dictation = SessionedDictationPort()
        let model = QuickInteractionModel(
            turnPort: nil,
            dictationPort: dictation,
            contextProvider: { QuickInteractionVisitContext(isReturningMember: true) },
            onNotifyCoach: {}
        )

        model.openAskLumi()
        let taskA = Task { await model.toggleListening() }
        await dictation.waitForStartEntered()
        model.closeAskLumi()

        model.openAskLumi()
        let taskB = Task { await model.toggleListening() }
        while await dictation.nextID < 2 { await Task.yield() }
        await dictation.resumeStart(sessionID: 2)
        await taskB.value
        #expect(model.isListening)

        // Now late session A finishes starting and must ONLY stop session 1, never session 2.
        await dictation.resumeStart(sessionID: 1)
        await taskA.value
        #expect(model.isListening)
        #expect(await dictation.stopCalls.contains(2) == false)
    }

    @Test("ignores final transcript if enrollment voice became active while listening")
    func ignoresFinalWhenEnrollmentStartsMidListen() async {
        let dictation = SessionedDictationPort()
        let turnPort = StubTurnPort(responses: [
            .success(QuickTurnResponse(intent: .generalReply, replyText: "不該送出"))
        ])
        let enrollmentActive = MutableBox(false)
        let model = QuickInteractionModel(
            turnPort: turnPort,
            dictationPort: dictation,
            contextProvider: {
                QuickInteractionVisitContext(
                    isReturningMember: false,
                    isEnrollmentVoiceActive: enrollmentActive.get()
                )
            },
            onNotifyCoach: {}
        )

        model.openAskLumi()
        let startTask = Task { await model.toggleListening() }
        await dictation.waitForStartEntered()
        await dictation.resumeStart(sessionID: 1)
        await startTask.value

        enrollmentActive.set(true)
        await dictation.emit(.final("請問"), sessionID: 1)
        await dictation.stopListening(sessionID: 1)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await turnPort.receivedRequests.isEmpty)
    }

    @Test("does not enter listening state when Ask Lumi closes while startListening is suspended")
    func closingWhileStartingStopsMic() async {
        let dictation = SessionedDictationPort()
        let model = QuickInteractionModel(
            turnPort: nil,
            dictationPort: dictation,
            contextProvider: { QuickInteractionVisitContext(isReturningMember: true) },
            onNotifyCoach: {}
        )

        model.openAskLumi()
        let startTask = Task { await model.toggleListening() }
        await dictation.waitForStartEntered()
        model.closeAskLumi()
        await dictation.resumeStart(sessionID: 1)
        await startTask.value

        #expect(!model.isPanelPresented)
        #expect(!model.isListening)
        #expect(await dictation.stopCalls.contains(1))
    }

    @Test("ignores stale reply from previous member after visit reset")
    func ignoresStaleReplyAcrossVisits() async {
        let port = SuspendedTurnPort()
        let currentContext = MutableBox(
            QuickInteractionVisitContext(isReturningMember: true, spokenLabel: "A", weeklyCount: 4)
        )
        var spoken: [String] = []

        let model = QuickInteractionModel(
            turnPort: port,
            dictationPort: nil,
            contextProvider: { currentContext.get() },
            onNotifyCoach: {},
            onSpeakShortReply: { text, _, shouldContinue in
                if shouldContinue() { spoken.append(text) }
            }
        )

        let taskA = Task { await model.submitUtterance("我這週來幾次") }
        while await port.requests.count < 1 { await Task.yield() }

        model.resetForNewVisit()
        currentContext.set(QuickInteractionVisitContext(isReturningMember: false))

        await port.resolveNext(QuickTurnResponse(intent: .weeklyCount, replyText: "A的舊回覆"))
        await taskA.value

        #expect(model.turnsUsed == 0)
        #expect(model.replyBanner == nil)
        #expect(spoken.isEmpty)

        let taskB = Task { await model.submitUtterance("請問有體驗嗎") }
        while await port.requests.count < 2 { await Task.yield() }
        #expect(await port.requests[1].priorSummary == nil)
        await port.resolveNext(QuickTurnResponse(intent: .generalReply, replyText: "歡迎來體驗"))
        await taskB.value
        #expect(model.replyBanner == "歡迎來體驗")
    }

    @Test("401 clears visit state and triggers auth callback; midnight rollover uses response taipeiDate")
    func clearsVisitOn401AndUsesResponseTaipeiDate() async {
        // 2026-12-30 23:59:59 Asia/Taipei == 2026-12-30 15:59:59 UTC
        let beforeMidnight = Date(timeIntervalSince1970: 1_798_646_399)
        let afterMidnight = beforeMidnight.addingTimeInterval(2)
        let clock = MutableClock(beforeMidnight)
        var authInvalidated = 0

        let port = StubTurnPort(responses: [
            .success(QuickTurnResponse(
                intent: .generalReply,
                replyText: "最後一題",
                remainingDailyTurns: 0,
                taipeiDate: "2026-12-30"
            )),
            .failure(.authorizationRequired),
        ])
        let model = QuickInteractionModel(
            turnPort: port,
            dictationPort: nil,
            contextProvider: { QuickInteractionVisitContext(isReturningMember: true) },
            onNotifyCoach: {},
            onSpeakShortReply: { _, _, _ in
                // Playback crosses midnight into 2026-12-31.
                clock.set(afterMidnight)
            },
            onAuthorizationRequired: { authInvalidated += 1 },
            now: { clock.now() }
        )

        await model.submitUtterance("跨午夜提問")
        // Already past midnight into 2026-12-31, so reopening recovers immediately.
        model.openAskLumi()
        #expect(!model.isDegradedToLocalOnly)

        await model.submitUtterance("授權失效")
        #expect(authInvalidated == 1)
        #expect(model.turnsUsed == 0)
        #expect(model.replyBanner == nil)
        #expect(model.statusMessage == QuickInteractionModel.authorizationExpiredCopy)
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

    @Test("refuses Ask Lumi while new-visitor enrollment voice is active")
    func refusesAskLumiDuringEnrollment() async {
        let dictation = SessionedDictationPort()
        let model = QuickInteractionModel(
            turnPort: nil,
            dictationPort: dictation,
            contextProvider: {
                QuickInteractionVisitContext(
                    isReturningMember: false,
                    isEnrollmentVoiceActive: true
                )
            },
            onNotifyCoach: {}
        )

        model.openAskLumi()
        #expect(!model.isPanelPresented)
        await model.toggleListening()
        #expect(!model.isListening)
    }
}
