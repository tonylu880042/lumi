import Foundation
import LumiApplication
import LumiDomain
import Observation

/// Lightweight context passed into L1/L2 interactions for the active visitor.
public struct QuickInteractionVisitContext: Equatable, Sendable {
    public let isReturningMember: Bool
    public let spokenLabel: String?
    public let weeklyCount: Int?
    public let isMeasurementWeek: Bool
    public let isSilentMode: Bool
    public let isEnrollmentVoiceActive: Bool

    public init(
        isReturningMember: Bool,
        spokenLabel: String? = nil,
        weeklyCount: Int? = nil,
        isMeasurementWeek: Bool = false,
        isSilentMode: Bool = false,
        isEnrollmentVoiceActive: Bool = false
    ) {
        self.isReturningMember = isReturningMember
        self.spokenLabel = spokenLabel
        self.weeklyCount = weeklyCount.flatMap { (1 ... 7).contains($0) ? $0 : nil }
        self.isMeasurementWeek = isMeasurementWeek
        self.isSilentMode = isSilentMode
        self.isEnrollmentVoiceActive = isEnrollmentVoiceActive
    }
}

/// Presentation-layer owner of L1 ($0 quick actions) and L2 (cost-capped
/// turn-based Q&A via on-device `SpeechAnalyzer` + `/api/gemini/turn`).
@MainActor
@Observable
public final class QuickInteractionModel {
    public static let localOnlyNoticeCopy =
        "今日語音問答額度已達上限，先使用快捷按鈕互動喔！"
    public static let turnLimitReachedCopy =
        "這次已經回答 2 個問題囉，有需要歡迎找教練聊聊！"
    public static let speechUnavailableCopy =
        "本機離線語音辨識尚未就緒，可直接點選快捷按鈕喔！"
    public static let permissionDeniedCopy =
        "請到「設定」開啟 Lumi 的麥克風與語音辨識權限。"
    public static let authorizationExpiredCopy =
        "裝置授權已失效，請重新設定裝置授權。"
    public static let dictationGuideCopy =
        "可直接在下方點選「下載繁體中文離線模型」，完成後即可全程本機離線辨識。"
    public static let downloadFailedCopy =
        "模型下載失敗，請確認 Wi-Fi 連線與剩餘儲存空間後再試一次。"
    public static let requestFailedCopy =
        "目前網路有點忙，請稍後再試或直接通知教練喔！"

    public private(set) var isPanelPresented = false
    public private(set) var turnsUsed = 0
    public private(set) var isListening = false
    public private(set) var isSubmitting = false
    public private(set) var liveTranscript = ""
    public private(set) var replyBanner: String?
    public private(set) var statusMessage: String?
    public private(set) var isDegradedToLocalOnly = false
    public private(set) var dictationAvailability: SpeechDictationAvailability?
    public private(set) var showsOpenSettingsAction = false
    public private(set) var showsDictationGuide = false
    public private(set) var isDownloadingModel = false
    public private(set) var modelDownloadProgress: Double = 0

    public var remainingTurns: Int {
        max(0, QuickInteractionPolicy.maxTurnsPerSession - turnsUsed)
    }

    public var maxTurnsPerSession: Int {
        QuickInteractionPolicy.maxTurnsPerSession
    }

    public var canStartAnotherTurn: Bool {
        !isDegradedToLocalOnly && QuickInteractionPolicy.canStartTurn(turnsUsed: turnsUsed)
    }

    private let turnPort: (any QuickTurnPort)?
    private let dictationPort: (any SpeechDictationPort)?
    private let contextProvider: @MainActor () -> QuickInteractionVisitContext
    private let onNotifyCoach: @MainActor () async -> Void
    private let onSpeakShortReply: (@MainActor (_ text: String, _ intent: QuickInteractionIntent, _ shouldContinue: @escaping @MainActor () -> Bool) async -> Void)?
    private let onCancelSpeech: (@MainActor () -> Void)?
    private let onAuthorizationRequired: (@MainActor () async -> Void)?
    private let now: @Sendable () -> Date

    private var visitGeneration: UInt64 = 0
    private var listenGeneration: UInt64 = 0
    private var activeListenSessionID: UInt64?
    private var finalSubmittedForListenID: UInt64?
    private var degradedOnTaipeiDate: String?
    private var priorSummary: String?
    private var dictationTask: Task<Void, Never>?
    private var bannerClearTask: Task<Void, Never>?

    public init(
        turnPort: (any QuickTurnPort)?,
        dictationPort: (any SpeechDictationPort)?,
        contextProvider: @escaping @MainActor () -> QuickInteractionVisitContext,
        onNotifyCoach: @escaping @MainActor () async -> Void,
        onSpeakShortReply: (@MainActor (_ text: String, _ intent: QuickInteractionIntent, _ shouldContinue: @escaping @MainActor () -> Bool) async -> Void)? = nil,
        onCancelSpeech: (@MainActor () -> Void)? = nil,
        onAuthorizationRequired: (@MainActor () async -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.turnPort = turnPort
        self.dictationPort = dictationPort
        self.contextProvider = contextProvider
        self.onNotifyCoach = onNotifyCoach
        self.onSpeakShortReply = onSpeakShortReply
        self.onCancelSpeech = onCancelSpeech
        self.onAuthorizationRequired = onAuthorizationRequired
        self.now = now
    }

    public func refreshDictationAvailability() async {
        guard let dictationPort else {
            dictationAvailability = nil
            return
        }
        dictationAvailability = await dictationPort.availability()
    }

    public func downloadOfflineModel() async {
        guard !isDownloadingModel, let dictationPort else { return }
        isDownloadingModel = true
        modelDownloadProgress = 0
        statusMessage = nil

        do {
            try await dictationPort.downloadModel { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.modelDownloadProgress = min(1.0, max(0.0, progress))
                }
            }
            await refreshDictationAvailability()
            if dictationAvailability?.assetStatus == .installed {
                showsDictationGuide = false
                statusMessage = nil
            }
        } catch is CancellationError {
            // Preserve current availability cleanly on cancellation.
        } catch {
            showsDictationGuide = true
            statusMessage = Self.downloadFailedCopy
            await refreshDictationAvailability()
        }
        isDownloadingModel = false
    }

    public func resetForNewVisit() {
        visitGeneration &+= 1
        listenGeneration &+= 1
        finalSubmittedForListenID = nil
        dictationTask?.cancel()
        dictationTask = nil
        let stoppingSessionID = activeListenSessionID
        activeListenSessionID = nil
        if let dictationPort {
            if let stoppingSessionID {
                Task { await dictationPort.stopListening(sessionID: stoppingSessionID) }
            } else {
                Task { await dictationPort.stopListening() }
            }
        }
        onCancelSpeech?()
        bannerClearTask?.cancel()
        bannerClearTask = nil
        isPanelPresented = false
        isListening = false
        isSubmitting = false
        turnsUsed = 0
        priorSummary = nil
        liveTranscript = ""
        replyBanner = nil
        statusMessage = nil
        showsOpenSettingsAction = false
        showsDictationGuide = false
        refreshBudgetRecoveryIfNewDay()
    }

    public func handleWeeklyCountTapped() async {
        let acceptedVisit = visitGeneration
        let context = contextProvider()
        let copy = QuickInteractionPolicy.localReply(
            for: .weeklyCount,
            weeklyCount: context.weeklyCount,
            isMeasurementWeek: context.isMeasurementWeek
        ) ?? QuickInteractionPolicy.defaultWeeklyCountUnknownCopy
        guard acceptedVisit == visitGeneration else { return }
        showReplyBanner(copy)
        await onSpeakShortReply?(copy, .weeklyCount) { [weak self] in
            guard let self else { return false }
            return acceptedVisit == self.visitGeneration && !self.contextProvider().isSilentMode
        }
    }

    public func handleCallCoachTapped() async {
        let acceptedVisit = visitGeneration
        await onNotifyCoach()
        guard acceptedVisit == visitGeneration else { return }
        showReplyBanner(QuickInteractionPolicy.callCoachCopy)
    }

    public func openAskLumi() {
        refreshBudgetRecoveryIfNewDay()
        guard !contextProvider().isEnrollmentVoiceActive else { return }
        isPanelPresented = true
        statusMessage = isDegradedToLocalOnly
            ? Self.localOnlyNoticeCopy
            : (canStartAnotherTurn ? nil : Self.turnLimitReachedCopy)
    }

    public func closeAskLumi() {
        listenGeneration &+= 1
        finalSubmittedForListenID = nil
        dictationTask?.cancel()
        dictationTask = nil
        let stoppingSessionID = activeListenSessionID
        activeListenSessionID = nil
        if let dictationPort {
            if let stoppingSessionID {
                Task { await dictationPort.stopListening(sessionID: stoppingSessionID) }
            } else {
                Task { await dictationPort.stopListening() }
            }
        }
        isListening = false
        isPanelPresented = false
        liveTranscript = ""
        statusMessage = nil
        showsOpenSettingsAction = false
        showsDictationGuide = false
    }

    public func toggleListening() async {
        refreshBudgetRecoveryIfNewDay()

        if isListening {
            let acceptedVisit = visitGeneration
            let acceptedListen = listenGeneration
            let stoppingSessionID = activeListenSessionID
            activeListenSessionID = nil
            if let stoppingSessionID {
                await dictationPort?.stopListening(sessionID: stoppingSessionID)
            } else {
                await dictationPort?.stopListening()
            }
            let pendingTask = dictationTask
            await pendingTask?.value
            guard acceptedVisit == visitGeneration,
                  acceptedListen == listenGeneration
            else { return }
            dictationTask = nil
            isListening = false
            guard !contextProvider().isEnrollmentVoiceActive else { return }
            if finalSubmittedForListenID != acceptedListen {
                let captured = liveTranscript
                if !captured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    finalSubmittedForListenID = acceptedListen
                    await submitUtterance(captured)
                }
            }
            return
        }

        guard !contextProvider().isEnrollmentVoiceActive else { return }
        guard !isSubmitting else { return }
        guard !isDegradedToLocalOnly else {
            statusMessage = Self.localOnlyNoticeCopy
            return
        }
        guard canStartAnotherTurn else {
            statusMessage = Self.turnLimitReachedCopy
            return
        }
        guard let dictationPort else {
            statusMessage = Self.speechUnavailableCopy
            return
        }

        listenGeneration &+= 1
        let acceptedListen = listenGeneration
        let acceptedVisit = visitGeneration

        liveTranscript = ""
        statusMessage = nil
        showsOpenSettingsAction = false
        showsDictationGuide = false

        let session: (id: UInt64, stream: AsyncStream<SpeechDictationEvent>)
        do {
            session = try await dictationPort.startListeningSession()
        } catch let failure as SpeechDictationFailure {
            guard acceptedListen == listenGeneration, acceptedVisit == visitGeneration else {
                return
            }
            applyDictationFailure(failure)
            await refreshDictationAvailability()
            return
        } catch {
            guard acceptedListen == listenGeneration, acceptedVisit == visitGeneration else {
                return
            }
            applyDictationFailure(.onDeviceUnavailable)
            await refreshDictationAvailability()
            return
        }

        // If the panel was closed or visit changed while startListeningSession() was
        // suspended, stop ONLY this session ID so a newer session is untouched.
        guard acceptedListen == listenGeneration,
              acceptedVisit == visitGeneration,
              isPanelPresented,
              !contextProvider().isEnrollmentVoiceActive
        else {
            await dictationPort.stopListening(sessionID: session.id)
            return
        }

        activeListenSessionID = session.id
        isListening = true
        dictationTask?.cancel()
        dictationTask = Task { [weak self] in
            for await event in session.stream {
                guard let self else { return }
                guard acceptedListen == self.listenGeneration,
                      acceptedVisit == self.visitGeneration
                else {
                    return
                }
                switch event {
                case let .partial(text):
                    self.liveTranscript = text
                case let .final(text):
                    self.liveTranscript = text
                    if self.activeListenSessionID == session.id {
                        self.activeListenSessionID = nil
                    }
                    self.isListening = false
                    guard !self.contextProvider().isEnrollmentVoiceActive else { return }
                    guard self.finalSubmittedForListenID != acceptedListen else { return }
                    self.finalSubmittedForListenID = acceptedListen
                    await self.submitUtterance(text)
                    return
                case let .failed(failure):
                    if self.activeListenSessionID == session.id {
                        self.activeListenSessionID = nil
                    }
                    self.isListening = false
                    self.applyDictationFailure(failure)
                    await self.refreshDictationAvailability()
                    return
                }
            }
            guard let self,
                  acceptedListen == self.listenGeneration,
                  acceptedVisit == self.visitGeneration
            else { return }
            if self.activeListenSessionID == session.id {
                self.activeListenSessionID = nil
            }
            self.isListening = false
        }
    }

    private func applyDictationFailure(_ failure: SpeechDictationFailure) {
        switch failure {
        case .permissionDenied:
            statusMessage = Self.permissionDeniedCopy
            showsOpenSettingsAction = true
            showsDictationGuide = false
        case .onDeviceUnavailable, .failed:
            statusMessage = Self.speechUnavailableCopy
            showsOpenSettingsAction = false
            showsDictationGuide = true
        case .audioUnavailable:
            statusMessage = Self.speechUnavailableCopy
            showsOpenSettingsAction = false
            showsDictationGuide = false
        }
    }

    public func submitUtterance(_ rawText: String) async {
        refreshBudgetRecoveryIfNewDay()

        guard !isSubmitting else { return }
        guard !isDegradedToLocalOnly else {
            statusMessage = Self.localOnlyNoticeCopy
            return
        }
        guard canStartAnotherTurn else {
            statusMessage = Self.turnLimitReachedCopy
            return
        }
        guard let utterance = QuickInteractionPolicy.sanitizeUtterance(rawText) else {
            return
        }
        guard let turnPort else {
            statusMessage = Self.requestFailedCopy
            return
        }

        let acceptedVisit = visitGeneration
        let context = contextProvider()
        let request = QuickTurnRequest(
            utterance: utterance,
            isReturningMember: context.isReturningMember,
            spokenLabel: context.spokenLabel,
            weeklyCount: context.weeklyCount,
            isMeasurementWeek: context.isMeasurementWeek,
            priorSummary: priorSummary
        )

        isSubmitting = true
        statusMessage = nil
        defer {
            if acceptedVisit == visitGeneration {
                isSubmitting = false
            }
        }

        do {
            let response = try await turnPort.submit(request)
            guard acceptedVisit == visitGeneration else { return }
            let responseTaipeiDate = response.taipeiDate ?? Self.taipeiDateKey(for: now())

            turnsUsed += 1

            let finalReply: String
            switch response.intent {
            case .callCoach:
                await onNotifyCoach()
                guard acceptedVisit == visitGeneration else { return }
                finalReply = QuickInteractionPolicy.callCoachCopy
            case .weeklyCount, .measurementWeek, .privacyPolicy, .goodbye:
                finalReply = QuickInteractionPolicy.localReply(
                    for: response.intent,
                    weeklyCount: context.weeklyCount,
                    isMeasurementWeek: context.isMeasurementWeek
                ) ?? response.replyText
            case .generalReply:
                finalReply = QuickInteractionPolicy.truncateReply(response.replyText)
            }

            priorSummary = QuickInteractionPolicy.truncatePriorSummary(
                "\(utterance.prefix(25))→\(finalReply.prefix(25))"
            )
            liveTranscript = ""
            showReplyBanner(finalReply)

            await onSpeakShortReply?(finalReply, response.intent) { [weak self] in
                guard let self else { return false }
                return acceptedVisit == self.visitGeneration && !self.contextProvider().isSilentMode
            }
            guard acceptedVisit == visitGeneration else { return }

            if let remaining = response.remainingDailyTurns, remaining <= 0 {
                markDegradedForToday(onTaipeiDate: responseTaipeiDate)
            } else if !canStartAnotherTurn {
                statusMessage = Self.turnLimitReachedCopy
            }
        } catch QuickTurnError.dailyBudgetReached {
            guard acceptedVisit == visitGeneration else { return }
            markDegradedForToday(onTaipeiDate: Self.taipeiDateKey(for: now()))
        } catch QuickTurnError.authorizationRequired {
            guard acceptedVisit == visitGeneration else { return }
            resetForNewVisit()
            statusMessage = Self.authorizationExpiredCopy
            await onAuthorizationRequired?()
        } catch QuickTurnError.rateLimited {
            guard acceptedVisit == visitGeneration else { return }
            statusMessage = Self.requestFailedCopy
        } catch is CancellationError {
            return
        } catch {
            guard acceptedVisit == visitGeneration else { return }
            statusMessage = Self.requestFailedCopy
        }
    }

    private func markDegradedForToday(onTaipeiDate taipeiDate: String) {
        isDegradedToLocalOnly = true
        degradedOnTaipeiDate = taipeiDate
        statusMessage = Self.localOnlyNoticeCopy
    }

    private func refreshBudgetRecoveryIfNewDay() {
        guard isDegradedToLocalOnly, let degradedDate = degradedOnTaipeiDate else { return }
        if Self.taipeiDateKey(for: now()) != degradedDate {
            isDegradedToLocalOnly = false
            degradedOnTaipeiDate = nil
            if statusMessage == Self.localOnlyNoticeCopy {
                statusMessage = nil
            }
        }
    }

    private static func taipeiDateKey(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Taipei") ?? TimeZone(secondsFromGMT: 8 * 3600)!
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(components.year ?? 0)-\(components.month ?? 0)-\(components.day ?? 0)"
    }

    private func showReplyBanner(_ text: String) {
        replyBanner = text
        bannerClearTask?.cancel()
        let acceptedVisit = visitGeneration
        bannerClearTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(8))
            } catch {
                return
            }
            guard let self, acceptedVisit == self.visitGeneration else { return }
            self.replyBanner = nil
        }
    }
}
