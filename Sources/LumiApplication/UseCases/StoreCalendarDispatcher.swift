import Foundation
import LumiDomain

/// Outcome of resolving active calendar directives for one visitor recognition.
public struct StoreCalendarVisitResolution: Equatable, Sendable {
    public let voiceDirectives: VoiceCalendarDirectives
    public let triggersCelebrationEvent: Bool
    public let showsTrialCoachNotifyButton: Bool
    public let showsMemberCoachReminderCard: Bool
    public let birthdaySubtitle: String?

    public static let standard = StoreCalendarVisitResolution(
        voiceDirectives: .none,
        triggersCelebrationEvent: false,
        showsTrialCoachNotifyButton: false,
        showsMemberCoachReminderCard: false,
        birthdaySubtitle: nil
    )

    public init(
        voiceDirectives: VoiceCalendarDirectives,
        triggersCelebrationEvent: Bool,
        showsTrialCoachNotifyButton: Bool,
        showsMemberCoachReminderCard: Bool,
        birthdaySubtitle: String?
    ) {
        self.voiceDirectives = voiceDirectives
        self.triggersCelebrationEvent = triggersCelebrationEvent
        self.showsTrialCoachNotifyButton = showsTrialCoachNotifyButton
        self.showsMemberCoachReminderCard = showsMemberCoachReminderCard
        self.birthdaySubtitle = birthdaySubtitle
    }
}

/// Outcome of dispatching a scheduled `[廣播]` task when idle.
public struct DispatchedStoreBroadcast: Equatable, Sendable {
    public let task: StoreCalendarTask
    public let text: String
    public let playedAudio: Bool

    public init(task: StoreCalendarTask, text: String, playedAudio: Bool) {
        self.task = task
        self.text = text
        self.playedAudio = playedAudio
    }
}

/// Preview entry shown in the "Lumi 設定" calendar automation section.
public struct StoreCalendarTaskPreview: Equatable, Identifiable, Sendable {
    public enum Status: Equatable, Sendable {
        case active
        case upcoming
        case executed
        case duplicateNicknameConflict(count: Int)
        case targetNotFound
    }

    public var id: String { task.id }
    public let task: StoreCalendarTask
    public let status: Status
    public let nicknameConflictCount: Int?

    public init(
        task: StoreCalendarTask,
        status: Status,
        nicknameConflictCount: Int? = nil
    ) {
        self.task = task
        self.status = status
        self.nicknameConflictCount = nicknameConflictCount
    }
}

/// Application coordinator that syncs, caches, parses, deduplicates, and
/// dispatches store calendar tasks without touching EventKit directly.
public actor StoreCalendarDispatcher: Sendable {
    private let source: any StoreCalendarSourcePort
    private let cacheStore: any StoreCalendarCacheStore
    private let executionLogStore: any StoreCalendarExecutionLogStore
    private let broadcastPlayer: (any StoreCalendarBroadcastPlayer)?
    private let now: @Sendable () -> Date

    private var cachedTasks: [StoreCalendarTask] = []
    private var selectedCalendarTitle: String = StoreCalendarPolicy.defaultCalendarTitle
    private var lastSyncedAt: Date?
    private var hasLoadedCache = false

    public init(
        source: any StoreCalendarSourcePort,
        cacheStore: any StoreCalendarCacheStore,
        executionLogStore: any StoreCalendarExecutionLogStore,
        broadcastPlayer: (any StoreCalendarBroadcastPlayer)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.source = source
        self.cacheStore = cacheStore
        self.executionLogStore = executionLogStore
        self.broadcastPlayer = broadcastPlayer
        self.now = now
    }

    public func authorizationStatus() async -> StoreCalendarAuthorizationStatus {
        await source.authorizationStatus()
    }

    public func requestFullAccess() async -> StoreCalendarAuthorizationStatus {
        let status = await source.requestFullAccess()
        if status == .authorized {
            await refresh(forceSourceRefresh: true)
        }
        return status
    }

    public func availableCalendars() async -> [StoreCalendarDescriptor] {
        await source.availableCalendars()
    }

    public func currentSelectedCalendarTitle() async -> String {
        await loadInitialCacheIfNeeded()
        return selectedCalendarTitle
    }

    public func selectCalendar(title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        selectedCalendarTitle = trimmed
        await cacheStore.saveSelectedCalendarTitle(trimmed)
        await refresh(forceSourceRefresh: true)
    }

    public func lastSyncTimestamp() -> Date? {
        lastSyncedAt
    }

    public func storeChangeNotifications() async -> AsyncStream<Void> {
        await source.storeChangeNotifications()
    }

    /// Fetches the next 7 days from EventKit when authorized, updates the
    /// offline cache, and warms Leda audio clips in the background. Falls back
    /// cleanly to cached events whenever live fetch fails or is unavailable.
    public func refresh(forceSourceRefresh: Bool = false) async {
        await loadInitialCacheIfNeeded()
        let referenceNow = now()
        await executionLogStore.pruneOldEntries(keepingDays: 14, relativeTo: referenceNow)

        let calendar = StoreCalendarPolicy.taipeiCalendar()
        let startOfToday = calendar.startOfDay(for: referenceNow)
        let endOfWindow = calendar.date(
            byAdding: .day,
            value: StoreCalendarPolicy.offlineCacheHorizonDays,
            to: startOfToday
        ) ?? referenceNow.addingTimeInterval(TimeInterval(StoreCalendarPolicy.offlineCacheHorizonDays * 86_400))

        let status = await source.authorizationStatus()
        var effectiveRecords: [StoreCalendarEventRecord]

        if status == .authorized {
            if forceSourceRefresh {
                await source.refreshSourcesIfNecessary()
            }
            do {
                let fetched = try await source.fetchEvents(
                    calendarTitle: selectedCalendarTitle,
                    from: startOfToday,
                    to: endOfWindow
                )
                effectiveRecords = fetched
                await cacheStore.saveCachedEvents(fetched)
                lastSyncedAt = referenceNow
            } catch {
                effectiveRecords = await cacheStore.loadCachedEvents()
            }
        } else {
            effectiveRecords = await cacheStore.loadCachedEvents()
        }

        let parsed = effectiveRecords
            .compactMap(StoreCalendarTagParser.parse)
            .sorted { lhs, rhs in
                if lhs.startDate != rhs.startDate {
                    return lhs.startDate < rhs.startDate
                }
                return lhs.tag.modeDisplayPriority < rhs.tag.modeDisplayPriority
            }
        cachedTasks = parsed

        if let broadcastPlayer, !parsed.isEmpty {
            await broadcastPlayer.warmCalendarAudio(tasks: parsed)
        }
    }

    public func activeModes(at date: Date? = nil) async -> StoreOperationalModeSnapshot {
        await loadInitialCacheIfNeeded()
        return StoreCalendarPolicy.activeModes(from: cachedTasks, at: date ?? now())
    }

    /// Resolves calendar overrides and once-per-day member triggers for a
    /// visitor interaction without ever exposing private coach notes.
    public func resolveVisit(
        memberID: MemberID?,
        visitStage: MemberVisitGreetingStage,
        enrolledDirectory: [(id: MemberID, spokenLabel: String)],
        at date: Date? = nil
    ) async -> StoreCalendarVisitResolution {
        await loadInitialCacheIfNeeded()
        let evaluationDate = date ?? now()
        let modes = StoreCalendarPolicy.activeModes(from: cachedTasks, at: evaluationDate)

        // Unknown visitor path
        guard let memberID else {
            return StoreCalendarVisitResolution(
                voiceDirectives: VoiceCalendarDirectives(
                    isSilentMode: modes.isSilentModeActive,
                    isTrialDay: modes.isTrialDayActive
                ),
                triggersCelebrationEvent: false,
                showsTrialCoachNotifyButton: modes.isTrialDayActive,
                showsMemberCoachReminderCard: false,
                birthdaySubtitle: nil
            )
        }

        // Known member path: resolve birthday (arrival), measurement week (departure),
        // and discreet coach reminder (departure >= 35 min).
        var birthdayMessage: String?
        var triggersCelebration = false
        var appendsMeasurementWeek = false
        var showsCoachReminder = false

        let activeMemberTasks = cachedTasks.filter {
            ($0.tag == .birthdayGreeting || $0.tag == .memberReminder)
                && StoreCalendarPolicy.isTaskActive($0, at: evaluationDate)
        }

        if visitStage == .arrival {
            for task in activeMemberTasks where task.tag == .birthdayGreeting {
                guard let targetNickname = task.targetNickname else { continue }
                let resolution = StoreCalendarPolicy.resolveMemberNicknameMatch(
                    targetNickname: targetNickname,
                    directory: enrolledDirectory
                )
                guard resolution == .unique(memberID) else { continue }
                let key = StoreCalendarPolicy.executionKey(
                    for: task,
                    targetMemberID: memberID,
                    at: evaluationDate
                )
                if !(await executionLogStore.hasExecuted(key: key)) {
                    await executionLogStore.markExecuted(key: key, at: evaluationDate)
                    birthdayMessage = task.sanitizedNotes
                        ?? StoreCalendarTagParser.defaultBirthdayMessage
                    triggersCelebration = true
                    break
                }
            }
        }

        if visitStage == .departure {
            if modes.isMeasurementWeekActive,
               let measurementTask = cachedTasks.first(where: {
                   $0.tag == .measurementWeek
                       && StoreCalendarPolicy.isTaskActive($0, at: evaluationDate)
               })
            {
                let key = StoreCalendarPolicy.executionKey(
                    for: measurementTask,
                    targetMemberID: memberID,
                    at: evaluationDate
                )
                if !(await executionLogStore.hasExecuted(key: key)) {
                    await executionLogStore.markExecuted(key: key, at: evaluationDate)
                    appendsMeasurementWeek = true
                }
            }

            for task in activeMemberTasks where task.tag == .memberReminder {
                guard let targetNickname = task.targetNickname else { continue }
                let resolution = StoreCalendarPolicy.resolveMemberNicknameMatch(
                    targetNickname: targetNickname,
                    directory: enrolledDirectory
                )
                guard resolution == .unique(memberID) else { continue }
                let key = StoreCalendarPolicy.executionKey(
                    for: task,
                    targetMemberID: memberID,
                    at: evaluationDate
                )
                if !(await executionLogStore.hasExecuted(key: key)) {
                    await executionLogStore.markExecuted(key: key, at: evaluationDate)
                    showsCoachReminder = true
                    break
                }
            }
        }

        return StoreCalendarVisitResolution(
            voiceDirectives: VoiceCalendarDirectives(
                isSilentMode: modes.isSilentModeActive,
                isTrialDay: false,
                appendsMeasurementWeekReminder: appendsMeasurementWeek,
                birthdayGreetingMessage: birthdayMessage,
                showsCoachReminderCue: showsCoachReminder
            ),
            triggersCelebrationEvent: triggersCelebration,
            showsTrialCoachNotifyButton: false,
            showsMemberCoachReminderCard: showsCoachReminder,
            birthdaySubtitle: birthdayMessage
        )
    }

    /// Dispatches the next due `[廣播]` task when Lumi is `.idle` and not in
    /// `[暫停語音]` mode. Defers cleanly while busy so visitor sessions are
    /// never interrupted.
    public func dispatchDueBroadcastIfIdle(
        isAssistantIdle: Bool,
        at date: Date? = nil
    ) async -> DispatchedStoreBroadcast? {
        await loadInitialCacheIfNeeded()
        guard isAssistantIdle else { return nil }
        let evaluationDate = date ?? now()
        let modes = StoreCalendarPolicy.activeModes(from: cachedTasks, at: evaluationDate)
        guard !modes.isSilentModeActive else { return nil }

        for task in cachedTasks where StoreCalendarPolicy.isBroadcastDue(task, at: evaluationDate) {
            guard let text = task.sanitizedNotes else { continue }
            let key = StoreCalendarPolicy.executionKey(for: task, at: evaluationDate)
            if await executionLogStore.hasExecuted(key: key) {
                continue
            }
            await executionLogStore.markExecuted(key: key, at: evaluationDate)
            let playedAudio: Bool
            if let broadcastPlayer {
                playedAudio = await broadcastPlayer.playBroadcast(text: text)
            } else {
                playedAudio = false
            }
            return DispatchedStoreBroadcast(
                task: task,
                text: text,
                playedAudio: playedAudio
            )
        }
        return nil
    }

    public func playCoachNotifyChime() async {
        let modes = await activeModes()
        guard !modes.isSilentModeActive else { return }
        await broadcastPlayer?.playCoachNotifyChime()
    }

    public func todayTaskPreviews(
        enrolledDirectory: [(id: MemberID, spokenLabel: String)],
        at date: Date? = nil
    ) async -> [StoreCalendarTaskPreview] {
        await loadInitialCacheIfNeeded()
        let evaluationDate = date ?? now()
        let todayTasks = cachedTasks.filter {
            StoreCalendarPolicy.isTaskOnTaipeiDate($0, date: evaluationDate)
        }

        var previews: [StoreCalendarTaskPreview] = []
        for task in todayTasks {
            if let targetNickname = task.targetNickname {
                let match = StoreCalendarPolicy.resolveMemberNicknameMatch(
                    targetNickname: targetNickname,
                    directory: enrolledDirectory
                )
                switch match {
                case let .ambiguous(count):
                    previews.append(
                        StoreCalendarTaskPreview(
                            task: task,
                            status: .duplicateNicknameConflict(count: count),
                            nicknameConflictCount: count
                        )
                    )
                    continue
                case .notFound:
                    previews.append(
                        StoreCalendarTaskPreview(
                            task: task,
                            status: .targetNotFound
                        )
                    )
                    continue
                case let .unique(memberID):
                    let key = StoreCalendarPolicy.executionKey(
                        for: task,
                        targetMemberID: memberID,
                        at: evaluationDate
                    )
                    if await executionLogStore.hasExecuted(key: key) {
                        previews.append(StoreCalendarTaskPreview(task: task, status: .executed))
                        continue
                    }
                }
            } else if task.tag == .broadcast {
                let key = StoreCalendarPolicy.executionKey(for: task, at: evaluationDate)
                if await executionLogStore.hasExecuted(key: key) {
                    previews.append(StoreCalendarTaskPreview(task: task, status: .executed))
                    continue
                }
            }

            let isActive = StoreCalendarPolicy.isTaskActive(task, at: evaluationDate)
                || StoreCalendarPolicy.isBroadcastDue(task, at: evaluationDate)
            previews.append(
                StoreCalendarTaskPreview(
                    task: task,
                    status: isActive ? .active : .upcoming
                )
            )
        }
        return previews
    }

    private func loadInitialCacheIfNeeded() async {
        guard !hasLoadedCache else { return }
        hasLoadedCache = true
        selectedCalendarTitle = await cacheStore.loadSelectedCalendarTitle()
        let cachedRecords = await cacheStore.loadCachedEvents()
        cachedTasks = cachedRecords
            .compactMap(StoreCalendarTagParser.parse)
            .sorted { $0.startDate < $1.startDate }
    }
}
