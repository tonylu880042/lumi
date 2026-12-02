import Foundation
import LumiApplication
import LumiDomain
import Observation

/// Presentation-owned calendar authorization status so UI never imports EventKit.
public enum CalendarAuthorizationPresentationStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted

    public var label: String {
        switch self {
        case .notDetermined:
            "尚未授權"
        case .authorized:
            "已授權"
        case .denied:
            "已拒絕（請至系統設定開啟）"
        case .restricted:
            "受裝置限制"
        }
    }

    public var needsSystemSettings: Bool {
        self == .denied || self == .restricted
    }

    init(applicationStatus: StoreCalendarAuthorizationStatus) {
        switch applicationStatus {
        case .notDetermined: self = .notDetermined
        case .authorized: self = .authorized
        case .denied: self = .denied
        case .restricted: self = .restricted
        }
    }
}

public struct CalendarOptionItem: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let sourceTitle: String

    public init(id: String, title: String, sourceTitle: String) {
        self.id = id
        self.title = title
        self.sourceTitle = sourceTitle
    }
}

public struct CalendarActiveModeBadge: Equatable, Identifiable, Sendable {
    public enum Tone: Equatable, Sendable {
        case silent
        case trial
        case measurement
    }

    public let id: String
    public let label: String
    public let symbolName: String
    public let tone: Tone

    public init(id: String, label: String, symbolName: String, tone: Tone) {
        self.id = id
        self.label = label
        self.symbolName = symbolName
        self.tone = tone
    }
}

public struct CalendarTaskPreviewItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let tagLabel: String
    public let detail: String
    public let timeLabel: String
    public let statusLabel: String
    public let isActive: Bool
    public let isWarning: Bool

    public init(
        id: String,
        tagLabel: String,
        detail: String,
        timeLabel: String,
        statusLabel: String,
        isActive: Bool,
        isWarning: Bool
    ) {
        self.id = id
        self.tagLabel = tagLabel
        self.detail = detail
        self.timeLabel = timeLabel
        self.statusLabel = statusLabel
        self.isActive = isActive
        self.isWarning = isWarning
    }
}

/// Presentation-layer state holder for Calendar Automation settings, active
/// mode badges, trial-day coach alert, discreet departure reminder card, and
/// scheduled store broadcast banners.
@MainActor
@Observable
public final class CalendarAutomationModel {
    public static let coachReminderCardCopy =
        "教練有個小提醒想跟妳說，離開前記得找教練喔～"
    public static let trialCoachNotifiedCopy =
        "體驗貴賓到場 · 已通知場內教練，請稍候！"

    public private(set) var authorizationStatus: CalendarAuthorizationPresentationStatus = .notDetermined
    public private(set) var selectedCalendarTitle: String = StoreCalendarPolicy.defaultCalendarTitle
    public private(set) var availableCalendars: [CalendarOptionItem] = []
    public private(set) var activeModeBadges: [CalendarActiveModeBadge] = []
    public private(set) var todayTasks: [CalendarTaskPreviewItem] = []
    public private(set) var activeBroadcastBanner: String?
    public private(set) var coachReminderBanner: String?
    public private(set) var trialDayCoachAlertBanner: String?
    public private(set) var showsTrialCoachNotifyButton = false
    public private(set) var isRefreshing = false
    public private(set) var lastSyncedAt: Date?

    @ObservationIgnored private let dispatcher: StoreCalendarDispatcher
    @ObservationIgnored private let memberEntryDirectoryProvider:
        @Sendable () async -> [StoreCalendarMemberEntry]
    @ObservationIgnored private let isAssistantIdleProvider: @MainActor () -> Bool
    @ObservationIgnored private let tickInterval: Duration
    @ObservationIgnored private let bannerAutoHideDuration: Duration
    @ObservationIgnored private var storeObserverTask: Task<Void, Never>?
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var broadcastBannerDismissTask: Task<Void, Never>?
    @ObservationIgnored private var trialAlertDismissTask: Task<Void, Never>?

    public init(
        dispatcher: StoreCalendarDispatcher,
        memberEntryDirectoryProvider: @escaping @Sendable () async -> [StoreCalendarMemberEntry],
        isAssistantIdleProvider: @escaping @MainActor () -> Bool = { true },
        tickInterval: Duration = .seconds(60),
        bannerAutoHideDuration: Duration = .seconds(8)
    ) {
        self.dispatcher = dispatcher
        self.memberEntryDirectoryProvider = memberEntryDirectoryProvider
        self.isAssistantIdleProvider = isAssistantIdleProvider
        self.tickInterval = tickInterval
        self.bannerAutoHideDuration = bannerAutoHideDuration
    }

    public convenience init(
        dispatcher: StoreCalendarDispatcher,
        memberDirectoryProvider: @escaping @Sendable () async -> [(id: MemberID, spokenLabel: String)] = { [] },
        isAssistantIdleProvider: @escaping @MainActor () -> Bool = { true },
        tickInterval: Duration = .seconds(60),
        bannerAutoHideDuration: Duration = .seconds(8)
    ) {
        self.init(
            dispatcher: dispatcher,
            memberEntryDirectoryProvider: {
                let raw = await memberDirectoryProvider()
                return raw.map { StoreCalendarMemberEntry(id: $0.id, spokenLabel: $0.spokenLabel, memberNumber: nil) }
            },
            isAssistantIdleProvider: isAssistantIdleProvider,
            tickInterval: tickInterval,
            bannerAutoHideDuration: bannerAutoHideDuration
        )
    }

    public func startMonitoring() {
        guard storeObserverTask == nil, timerTask == nil else { return }

        storeObserverTask = Task { [weak self] in
            guard let self else { return }
            await self.refresh(forceSourceRefresh: false)
            let stream = await self.dispatcher.storeChangeNotifications()
            for await _ in stream {
                if Task.isCancelled { break }
                await self.refresh(forceSourceRefresh: false)
            }
        }

        timerTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: self.tickInterval)
                if Task.isCancelled { break }
                await self.evaluateTick()
            }
        }
    }

    public func stopMonitoring() {
        storeObserverTask?.cancel()
        storeObserverTask = nil
        timerTask?.cancel()
        timerTask = nil
    }

    public func requestCalendarAccess() async {
        let status = await dispatcher.requestFullAccess()
        authorizationStatus = CalendarAuthorizationPresentationStatus(applicationStatus: status)
        await reloadPresentationSnapshot()
    }

    public func selectCalendar(title: String) async {
        await dispatcher.selectCalendar(title: title)
        await reloadPresentationSnapshot()
    }

    public func refresh(forceSourceRefresh: Bool = true) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        await dispatcher.refresh(forceSourceRefresh: forceSourceRefresh)
        await reloadPresentationSnapshot()
        await checkScheduledBroadcastIfIdle()
    }

    public func evaluateTick() async {
        await reloadPresentationSnapshot()
        await checkScheduledBroadcastIfIdle()
    }

    public func applyVisitResolution(_ resolution: StoreCalendarVisitResolution) {
        showsTrialCoachNotifyButton = resolution.showsTrialCoachNotifyButton
        if resolution.showsMemberCoachReminderCard {
            coachReminderBanner = resolution.memberReminderSubtitle ?? Self.coachReminderCardCopy
        } else {
            coachReminderBanner = nil
        }
        activeBroadcastBanner = resolution.storeBroadcastSubtitle
    }

    public func clearVisitBanners() {
        showsTrialCoachNotifyButton = false
        coachReminderBanner = nil
        activeBroadcastBanner = nil
    }

    public func notifyCoachButtonTapped() async {
        trialDayCoachAlertBanner = Self.trialCoachNotifiedCopy
        await dispatcher.playCoachNotifyChime()

        trialAlertDismissTask?.cancel()
        let duration = bannerAutoHideDuration
        trialAlertDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.trialDayCoachAlertBanner = nil
        }
    }

    private func reloadPresentationSnapshot() async {
        let status = await dispatcher.authorizationStatus()
        authorizationStatus = CalendarAuthorizationPresentationStatus(applicationStatus: status)
        selectedCalendarTitle = await dispatcher.currentSelectedCalendarTitle()
        lastSyncedAt = await dispatcher.lastSyncTimestamp()

        let calendars = await dispatcher.availableCalendars()
        availableCalendars = calendars.map {
            CalendarOptionItem(id: $0.id, title: $0.title, sourceTitle: $0.sourceTitle)
        }

        let modes = await dispatcher.activeModes()
        activeModeBadges = Self.mapModeBadges(modes)

        let directory = await memberEntryDirectoryProvider()
        let previews = await dispatcher.todayTaskPreviews(memberDirectory: directory)
        todayTasks = previews.map(Self.mapPreview)
    }

    private func checkScheduledBroadcastIfIdle() async {
        let idle = isAssistantIdleProvider()
        guard let dispatched = await dispatcher.dispatchDueBroadcastIfIdle(
            isAssistantIdle: idle
        ) else {
            return
        }
        activeBroadcastBanner = dispatched.text
        broadcastBannerDismissTask?.cancel()
        let duration = bannerAutoHideDuration
        broadcastBannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.activeBroadcastBanner = nil
        }
        await reloadPresentationSnapshot()
    }

    private static func mapModeBadges(
        _ snapshot: StoreOperationalModeSnapshot
    ) -> [CalendarActiveModeBadge] {
        snapshot.activeModes.compactMap { tag in
            switch tag {
            case .silentMode:
                CalendarActiveModeBadge(
                    id: tag.rawValue,
                    label: "靜音字幕模式",
                    symbolName: "speaker.slash.fill",
                    tone: .silent
                )
            case .trialDay:
                CalendarActiveModeBadge(
                    id: tag.rawValue,
                    label: "體驗日模式",
                    symbolName: "sparkles",
                    tone: .trial
                )
            case .measurementWeek:
                CalendarActiveModeBadge(
                    id: tag.rawValue,
                    label: "量身週",
                    symbolName: "ruler",
                    tone: .measurement
                )
            case .broadcast, .birthdayGreeting, .memberReminder:
                nil
            }
        }
    }

    private static func mapPreview(_ preview: StoreCalendarTaskPreview) -> CalendarTaskPreviewItem {
        let task = preview.task
        let tagLabel: String
        let detail: String
        switch task.tag {
        case .silentMode:
            tagLabel = "暫停語音"
            detail = "僅顯示畫面字幕，靜音不播放語音"
        case .trialDay:
            tagLabel = "體驗日"
            detail = "新訪客改播體驗日歡迎並顯示通知教練按鈕"
        case .measurementWeek:
            tagLabel = "量身週"
            detail = "離店鼓勵附加量身提醒（每人每日 1 次）"
        case .broadcast:
            tagLabel = "門市廣播"
            detail = "進店宣導：\(task.sanitizedNotes ?? "門市廣播")"
        case .birthdayGreeting:
            tagLabel = "生日祝賀"
            detail = "對象：\(task.targetNickname ?? "未指定")"
        case .memberReminder:
            tagLabel = "提醒會員"
            let target = task.targetNickname ?? "未指定"
            if let text = task.sanitizedNotes, !text.isEmpty {
                detail = "對象：\(target) · 進店語音提醒：\(text)"
            } else {
                detail = "對象：\(target)（進店時顯示通用提示卡）"
            }
        }

        let timeLabel: String
        if task.isAllDay {
            timeLabel = "全天"
        } else {
            let formatter = DateFormatter()
            formatter.timeZone = StoreCalendarPolicy.taipeiTimeZone
            formatter.dateFormat = "HH:mm"
            timeLabel = "\(formatter.string(from: task.startDate))–\(formatter.string(from: task.endDate))"
        }

        let statusLabel: String
        var isActive = false
        var isWarning = false
        switch preview.status {
        case .active:
            statusLabel = "進行中"
            isActive = true
        case .upcoming:
            statusLabel = "即將開始"
        case .executed:
            statusLabel = "今日已完成"
        case let .duplicateNicknameConflict(count):
            statusLabel = "同名衝突（\(count) 位同名，已略過）"
            isWarning = true
        case .targetNotFound:
            statusLabel = "尚未找到此稱呼或會員編號"
            isWarning = true
        }

        return CalendarTaskPreviewItem(
            id: preview.id,
            tagLabel: tagLabel,
            detail: detail,
            timeLabel: timeLabel,
            statusLabel: statusLabel,
            isActive: isActive,
            isWarning: isWarning
        )
    }
}
