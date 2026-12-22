import Foundation
import LumiDomain

/// Outcome of resolving active calendar directives for one visitor recognition.
public struct StoreCalendarVisitResolution: Equatable, Sendable {
    public let voiceDirectives: VoiceCalendarDirectives
    public let triggersCelebrationEvent: Bool
    public let showsTrialCoachNotifyButton: Bool
    public let showsMemberCoachReminderCard: Bool
    public let birthdaySubtitle: String?
    public let memberReminderSubtitle: String?
    public let storeBroadcastSubtitle: String?
    public let pendingExecutionKeys: [String]
    public let pendingExecutionKeysByKind: [CalendarDirectivePlaybackKind: String]
    /// Once-per-day celebration/subtitle keys, committed with the completed
    /// greeting regardless of which audio played.
    public let pendingVisualExecutionKeys: [String]

    public static let standard = StoreCalendarVisitResolution(
        voiceDirectives: .none,
        triggersCelebrationEvent: false,
        showsTrialCoachNotifyButton: false,
        showsMemberCoachReminderCard: false,
        birthdaySubtitle: nil,
        memberReminderSubtitle: nil,
        storeBroadcastSubtitle: nil,
        pendingExecutionKeys: [],
        pendingExecutionKeysByKind: [:],
        pendingVisualExecutionKeys: []
    )

    public init(
        voiceDirectives: VoiceCalendarDirectives,
        triggersCelebrationEvent: Bool,
        showsTrialCoachNotifyButton: Bool,
        showsMemberCoachReminderCard: Bool,
        birthdaySubtitle: String?,
        memberReminderSubtitle: String? = nil,
        storeBroadcastSubtitle: String? = nil,
        pendingExecutionKeys: [String] = [],
        pendingExecutionKeysByKind: [CalendarDirectivePlaybackKind: String] = [:],
        pendingVisualExecutionKeys: [String] = []
    ) {
        self.voiceDirectives = voiceDirectives
        self.triggersCelebrationEvent = triggersCelebrationEvent
        self.showsTrialCoachNotifyButton = showsTrialCoachNotifyButton
        self.showsMemberCoachReminderCard = showsMemberCoachReminderCard
        self.birthdaySubtitle = birthdaySubtitle
        self.memberReminderSubtitle = memberReminderSubtitle
        self.storeBroadcastSubtitle = storeBroadcastSubtitle
        self.pendingExecutionKeys = pendingExecutionKeys
        self.pendingExecutionKeysByKind = pendingExecutionKeysByKind
        self.pendingVisualExecutionKeys = pendingVisualExecutionKeys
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
        commitsExecutionImmediately: Bool = true,
        at date: Date? = nil
    ) async -> StoreCalendarVisitResolution {
        let entries = enrolledDirectory.map {
            StoreCalendarMemberEntry(id: $0.id, spokenLabel: $0.spokenLabel, memberNumber: nil)
        }
        return await resolveVisit(
            memberID: memberID,
            visitStage: visitStage,
            memberDirectory: entries,
            commitsExecutionImmediately: commitsExecutionImmediately,
            at: date
        )
    }

    /// Resolves calendar overrides and once-per-day member triggers against
    /// enrolled members (supporting both unique member numbers and nicknames).
    ///
    /// Pass `commitsExecutionImmediately: false` when the caller will commit
    /// `pendingExecutionKeys` via `commitVisitExecution(keys:at:)` only after
    /// playback finishes, so interrupted playback does not consume the member's
    /// once-per-day delivery.
    public func resolveVisit(
        memberID: MemberID?,
        visitStage: MemberVisitGreetingStage,
        memberDirectory: [StoreCalendarMemberEntry],
        commitsExecutionImmediately: Bool = true,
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

        // Known member path: resolve birthday, member reminder, and per-member
        // store broadcast on arrival, plus measurement week on departure (>= 35 min).
        var birthdayMessage: String?
        var triggersCelebration = false
        var appendsMeasurementWeek = false
        var memberReminderMessage: String?
        var storeBroadcastMessage: String?
        var showsCoachReminderCue = false
        var showsMemberReminderCard = false
        var pendingExecutionKeys: [String] = []
        var pendingExecutionKeysByKind: [CalendarDirectivePlaybackKind: String] = [:]
        var pendingVisualExecutionKeys: [String] = []
        var birthdaySubtitle: String?
        var memberReminderSubtitle: String?
        var storeBroadcastSubtitle: String?

        let activeMemberTasks = cachedTasks.filter {
            ($0.tag == .birthdayGreeting || $0.tag == .memberReminder)
                && StoreCalendarPolicy.isTaskActive($0, at: evaluationDate)
        }

        if visitStage == .arrival {
            for task in activeMemberTasks where task.tag == .birthdayGreeting {
                guard let targetNickname = task.targetNickname else { continue }
                let resolution = StoreCalendarPolicy.resolveMemberMatch(
                    target: targetNickname,
                    directory: memberDirectory
                )
                guard resolution == .unique(memberID) else { continue }
                let key = StoreCalendarPolicy.executionKey(
                    for: task,
                    targetMemberID: memberID,
                    at: evaluationDate
                )
                if !(await executionLogStore.hasExecuted(key: key)) {
                    if commitsExecutionImmediately {
                        await executionLogStore.markExecuted(key: key, at: evaluationDate)
                    } else {
                        pendingExecutionKeys.append(key)
                        pendingExecutionKeysByKind[.birthdayGreeting] = key
                    }
                    birthdayMessage = task.sanitizedNotes
                        ?? StoreCalendarTagParser.defaultBirthdayMessage
                    triggersCelebration = await claimVisual(
                        for: key, at: evaluationDate,
                        commitsImmediately: commitsExecutionImmediately, pending: &pendingVisualExecutionKeys
                    )
                    // With audio pending, the subtitle accompanies it; muted, it shows once.
                    if triggersCelebration || !modes.isSilentModeActive {
                        birthdaySubtitle = birthdayMessage
                    }
                    break
                }
            }

            for task in activeMemberTasks where task.tag == .memberReminder {
                guard let targetNickname = task.targetNickname else { continue }
                let resolution = StoreCalendarPolicy.resolveMemberMatch(
                    target: targetNickname,
                    directory: memberDirectory
                )
                guard resolution == .unique(memberID) else { continue }
                let key = StoreCalendarPolicy.executionKey(
                    for: task,
                    targetMemberID: memberID,
                    at: evaluationDate
                )
                if modes.isSilentModeActive,
                   await executionLogStore.hasExecuted(key: key + ":visual")
                {
                    continue
                }
                if !(await executionLogStore.hasExecuted(key: key)) {
                    if commitsExecutionImmediately {
                        await executionLogStore.markExecuted(key: key, at: evaluationDate)
                    } else {
                        pendingExecutionKeys.append(key)
                        pendingExecutionKeysByKind[.memberReminder] = key
                    }
                    if let spokenText = task.sanitizedNotes, !spokenText.isEmpty {
                        memberReminderMessage = spokenText
                    } else {
                        showsCoachReminderCue = true
                    }
                    _ = await claimVisual(
                        for: key, at: evaluationDate,
                        commitsImmediately: commitsExecutionImmediately, pending: &pendingVisualExecutionKeys
                    )
                    showsMemberReminderCard = true
                    memberReminderSubtitle = memberReminderMessage
                    break
                }
            }

            let activeBroadcastTasks = cachedTasks.filter {
                $0.tag == .broadcast
                    && StoreCalendarPolicy.isTaskActive($0, at: evaluationDate)
            }
            for task in activeBroadcastTasks {
                guard let spokenText = task.sanitizedNotes, !spokenText.isEmpty else { continue }
                let key = StoreCalendarPolicy.executionKey(
                    for: task,
                    targetMemberID: memberID,
                    at: evaluationDate
                )
                if modes.isSilentModeActive,
                   await executionLogStore.hasExecuted(key: key + ":visual")
                {
                    continue
                }
                if !(await executionLogStore.hasExecuted(key: key)) {
                    if commitsExecutionImmediately {
                        await executionLogStore.markExecuted(key: key, at: evaluationDate)
                    } else {
                        pendingExecutionKeys.append(key)
                        pendingExecutionKeysByKind[.storeBroadcast] = key
                    }
                    storeBroadcastMessage = spokenText
                    _ = await claimVisual(
                        for: key, at: evaluationDate,
                        commitsImmediately: commitsExecutionImmediately, pending: &pendingVisualExecutionKeys
                    )
                    storeBroadcastSubtitle = spokenText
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
                    if commitsExecutionImmediately {
                        await executionLogStore.markExecuted(key: key, at: evaluationDate)
                    } else {
                        pendingExecutionKeys.append(key)
                        pendingExecutionKeysByKind[.measurementWeek] = key
                    }
                    appendsMeasurementWeek = true
                }
            }
        }

        return StoreCalendarVisitResolution(
            voiceDirectives: VoiceCalendarDirectives(
                isSilentMode: modes.isSilentModeActive,
                isTrialDay: false,
                appendsMeasurementWeekReminder: appendsMeasurementWeek,
                birthdayGreetingMessage: birthdayMessage,
                memberReminderMessage: memberReminderMessage,
                storeBroadcastMessage: storeBroadcastMessage,
                showsCoachReminderCue: showsCoachReminderCue
            ),
            triggersCelebrationEvent: triggersCelebration,
            showsTrialCoachNotifyButton: false,
            showsMemberCoachReminderCard: showsMemberReminderCard,
            birthdaySubtitle: birthdaySubtitle,
            memberReminderSubtitle: memberReminderSubtitle,
            storeBroadcastSubtitle: storeBroadcastSubtitle,
            pendingExecutionKeys: pendingExecutionKeys,
            pendingExecutionKeysByKind: pendingExecutionKeysByKind,
            pendingVisualExecutionKeys: pendingVisualExecutionKeys
        )
    }

    /// Commits deferred execution keys once the member's greeting/reminder
    /// playback has completed cleanly without interruption.
    public func commitVisitExecution(
        keys: [String],
        at date: Date? = nil
    ) async {
        guard !keys.isEmpty else { return }
        await loadInitialCacheIfNeeded()
        let timestamp = date ?? now()
        for key in keys {
            await executionLogStore.markExecuted(key: key, at: timestamp)
        }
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
        let entries = enrolledDirectory.map {
            StoreCalendarMemberEntry(id: $0.id, spokenLabel: $0.spokenLabel, memberNumber: nil)
        }
        return await todayTaskPreviews(memberDirectory: entries, at: date)
    }

    public func todayTaskPreviews(
        memberDirectory: [StoreCalendarMemberEntry],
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
                let match = StoreCalendarPolicy.resolveMemberMatch(
                    target: targetNickname,
                    directory: memberDirectory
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
            }

            let isActive = StoreCalendarPolicy.isTaskActive(task, at: evaluationDate)
            previews.append(
                StoreCalendarTaskPreview(
                    task: task,
                    status: isActive ? .active : .upcoming
                )
            )
        }
        return previews
    }

    /// Returns whether this delivery's visuals are still unseen today.
    private func claimVisual(
        for voiceKey: String,
        at date: Date,
        commitsImmediately: Bool,
        pending: inout [String]
    ) async -> Bool {
        let key = voiceKey + ":visual"
        guard !(await executionLogStore.hasExecuted(key: key)) else { return false }
        if commitsImmediately {
            await executionLogStore.markExecuted(key: key, at: date)
        } else {
            pending.append(key)
        }
        return true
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
