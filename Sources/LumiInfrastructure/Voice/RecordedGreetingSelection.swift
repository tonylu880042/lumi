import Foundation
import LumiApplication
import LumiDomain

/// Chooses one of the owner-approved prerecorded clips for a visitor event.
///
/// The selector is stateful only so consecutive clips in the same greeting
/// class differ. The vitality value chooses the preferred variation; the
/// remaining variations are used in order when that preference would repeat.
public struct RecordedGreetingSelector: Sendable {
    private var lastVisitorClip: RecordedVoiceClip?
    private var lastReturningMemberClip: RecordedVoiceClip?
    private var lastGoodbyeClip: RecordedVoiceClip?
    private var lastVisitorVitality: StoreArrivalVitality?
    private var lastReturningMemberVitality: StoreArrivalVitality?
    private var visitorCursor = 0
    private var returningMemberCursor = 0
    private var goodbyeCursor = 0

    public init() {}

    /// Selects a visitor or returning-member welcome for the current vitality.
    public mutating func select(
        context: VoiceContext,
        vitality: StoreArrivalVitality
    ) -> RecordedVoiceClip {
        switch context {
        case .visitor:
            if lastVisitorClip == nil || lastVisitorVitality != vitality {
                visitorCursor = vitality.preferredClipIndex
            }
            let selection = select(
                from: [.welcome01, .welcome02, .welcome03],
                startIndex: visitorCursor,
                lastClip: lastVisitorClip
            )
            lastVisitorClip = selection.clip
            lastVisitorVitality = vitality
            visitorCursor = (selection.index + 1) % 3
            return selection.clip
        case .returningMember:
            if lastReturningMemberClip == nil || lastReturningMemberVitality != vitality {
                returningMemberCursor = vitality.preferredClipIndex
            }
            let selection = select(
                from: [.returning04, .returning05, .returning06],
                startIndex: returningMemberCursor,
                lastClip: lastReturningMemberClip
            )
            lastReturningMemberClip = selection.clip
            lastReturningMemberVitality = vitality
            returningMemberCursor = (selection.index + 1) % 3
            return selection.clip
        }
    }

    /// Selects a goodbye clip for an explicit caller-triggered playback.
    /// There is intentionally no automatic departure trigger here.
    public mutating func selectGoodbye() -> RecordedVoiceClip {
        let selection = select(
            from: [.goodbye07, .goodbye08],
            startIndex: goodbyeCursor,
            lastClip: lastGoodbyeClip
        )
        lastGoodbyeClip = selection.clip
        goodbyeCursor = (selection.index + 1) % 2
        return selection.clip
    }

    private func select(
        from clips: [RecordedVoiceClip],
        startIndex: Int,
        lastClip: RecordedVoiceClip?
    ) -> (clip: RecordedVoiceClip, index: Int) {
        for offset in 0 ..< clips.count {
            let index = (startIndex + offset) % clips.count
            let clip = clips[index]
            guard clip != lastClip else { continue }
            return (clip, index)
        }

        // A non-empty clip class always has a choice. Keeping this fallback
        // makes the invariant explicit if a future class is reduced to one
        // clip while preserving deterministic behavior.
        let index = startIndex % clips.count
        return (clips[index], index)
    }
}

private extension StoreArrivalVitality {
    var preferredClipIndex: Int {
        switch self {
        case .calm: return 0
        case .happy: return 1
        case .excited: return 2
        }
    }
}

/// Selects which pre-recorded opening clip class should be played locally.
public enum RecordedGreetingOpening: Equatable, Sendable {
    case standard(VoiceContext)
    case visitorEnrollInvite
    case weeklyArrival(count: Int)
    case weeklyMidVisitBuffer(count: Int)
    case weeklyDeparture(count: Int)
}

/// Adapter-facing boundary for a selected prerecorded greeting.
///
/// Implementations must preserve cancellation. The required stop hook ends
/// active playback when the Realtime generation is stopped or lost.
public protocol RecordedGreetingPlayer: Sendable {
    func play(context: VoiceContext) async throws
    func play(opening: RecordedGreetingOpening) async throws
    func play(opening: RecordedGreetingOpening, spokenLabel: String?) async throws
    func play(
        opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives: VoiceCalendarDirectives
    ) async throws
    func playReportingCalendarDirectives(
        opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives: VoiceCalendarDirectives
    ) async throws -> Set<CalendarDirectivePlaybackKind>
    /// Plays the generic, provider-independent conversational farewell.
    func playGoodbye() async throws
    func stop() async
}

public extension RecordedGreetingPlayer {
    func play(opening: RecordedGreetingOpening) async throws {
        switch opening {
        case .standard(let context):
            try await play(context: context)
        case .visitorEnrollInvite:
            try await play(context: .visitor)
        case .weeklyArrival, .weeklyMidVisitBuffer, .weeklyDeparture:
            try await play(context: .returningMember)
        }
    }

    func play(opening: RecordedGreetingOpening, spokenLabel: String?) async throws {
        try await play(opening: opening)
    }

    func play(
        opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives _: VoiceCalendarDirectives
    ) async throws {
        try await play(opening: opening, spokenLabel: spokenLabel)
    }

    func playReportingCalendarDirectives(
        opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives: VoiceCalendarDirectives
    ) async throws -> Set<CalendarDirectivePlaybackKind> {
        try await play(
            opening: opening,
            spokenLabel: spokenLabel,
            calendarDirectives: calendarDirectives
        )
        return calendarDirectives.requestedPlaybackKinds
    }

    /// Legacy compositions without a dedicated farewell fail closed. The
    /// natural-closing tool is only advertised when the composition explicitly
    /// enables it with a player that implements this operation.
    func playGoodbye() async throws {
        throw RecordedVoicePlaybackError.playbackFailed
    }
}

/// Infrastructure composition of vitality selection and the validated WAV
/// playback adapter. It has no arrival or departure trigger of its own.
public actor RecordedGreetingCoordinator: RecordedGreetingPlayer {
    private let playback: RecordedVoicePlayback
    private let vitalityProvider: @Sendable () async -> StoreArrivalVitality
    private let personalizedVoiceCache: PersonalizedGreetingVoiceCache?
    private var selector = RecordedGreetingSelector()

    public init(
        playback: RecordedVoicePlayback,
        vitalityProvider: @escaping @Sendable () async -> StoreArrivalVitality,
        personalizedVoiceCache: PersonalizedGreetingVoiceCache? = nil
    ) {
        self.playback = playback
        self.vitalityProvider = vitalityProvider
        self.personalizedVoiceCache = personalizedVoiceCache
    }

    public func play(context: VoiceContext) async throws {
        let vitality = await vitalityProvider()
        let clip = selector.select(context: context, vitality: vitality)
        try await playback.play(clip)
    }

    public func play(opening: RecordedGreetingOpening) async throws {
        let clip = await resolveBundledClip(for: opening)
        try await playback.play(clip)
    }

    private func resolveBundledClip(for opening: RecordedGreetingOpening) async -> RecordedVoiceClip {
        switch opening {
        case .standard(let context):
            let vitality = await vitalityProvider()
            return selector.select(context: context, vitality: vitality)
        case .visitorEnrollInvite:
            if RecordedVoiceClip.visitorEnrollInvite.resource.url() != nil {
                return .visitorEnrollInvite
            }
            let vitality = await vitalityProvider()
            return selector.select(context: .visitor, vitality: vitality)
        case .weeklyArrival(let count), .weeklyMidVisitBuffer(let count):
            if let clip = RecordedVoiceClip.weeklyArrival(count: count) {
                return clip
            }
            let vitality = await vitalityProvider()
            return selector.select(context: .returningMember, vitality: vitality)
        case .weeklyDeparture(let count):
            if let clip = RecordedVoiceClip.weeklyDeparture(count: count) {
                return clip
            }
            let vitality = await vitalityProvider()
            return selector.select(context: .returningMember, vitality: vitality)
        }
    }

    public func play(opening: RecordedGreetingOpening, spokenLabel: String?) async throws {
        try await play(
            opening: opening,
            spokenLabel: spokenLabel,
            calendarDirectives: .none
        )
    }

    public func play(
        opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives: VoiceCalendarDirectives
    ) async throws {
        _ = try await playReportingCalendarDirectives(
            opening: opening,
            spokenLabel: spokenLabel,
            calendarDirectives: calendarDirectives
        )
    }

    public func playReportingCalendarDirectives(
        opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives: VoiceCalendarDirectives
    ) async throws -> Set<CalendarDirectivePlaybackKind> {
        try await playReportingCalendarDirectives(
            opening: opening,
            spokenLabel: spokenLabel,
            calendarDirectives: calendarDirectives,
            warmOnMiss: true
        )
    }

    public func playReportingCalendarDirectives(
        opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives: VoiceCalendarDirectives,
        warmOnMiss: Bool
    ) async throws -> Set<CalendarDirectivePlaybackKind> {
        if calendarDirectives.isSilentMode {
            return []
        }

        if let personalizedVoiceCache,
           let plan = await personalizedVoiceCache.cachedPlaybackPlan(
               for: opening,
               spokenLabel: spokenLabel,
               calendarDirectives: calendarDirectives,
               warmMissingVariants: warmOnMiss
           )
        {
            do {
                try await playback.playSequence(urls: plan.urls)
                return plan.playedCalendarDirectives
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back seamlessly to bundled full clip if a cached file is unreadable.
            }
        }

        if warmOnMiss, let personalizedVoiceCache {
            await personalizedVoiceCache.warmInBackground(for: opening, spokenLabel: spokenLabel)
        }
        if calendarDirectives.isTrialDay {
            try await play(context: .visitor)
            return []
        }

        let openingClip = await resolveBundledClip(for: opening)
        var followUpURLs: [URL] = []
        var followUpPlayed: Set<CalendarDirectivePlaybackKind> = []
        if let personalizedVoiceCache {
            if case .weeklyDeparture = opening,
               calendarDirectives.appendsMeasurementWeekReminder,
               let measurementURL = await personalizedVoiceCache.cachedURL(for: .measurementWeekSuffix)
            {
                followUpURLs.append(measurementURL)
                followUpPlayed.insert(.measurementWeek)
            }
            if let reminderText = calendarDirectives.memberReminderMessage,
               let reminderURL = await personalizedVoiceCache.cachedURL(
                   for: .calendarAnnouncement(text: reminderText)
               )
            {
                followUpURLs.append(reminderURL)
                followUpPlayed.insert(.memberReminder)
            } else if calendarDirectives.showsCoachReminderCue,
                      let cueURL = await personalizedVoiceCache.cachedURL(for: .coachReminderCue)
            {
                followUpURLs.append(cueURL)
                followUpPlayed.insert(.memberReminder)
            }
            if let broadcastText = calendarDirectives.storeBroadcastMessage,
               let broadcastURL = await personalizedVoiceCache.cachedURL(
                   for: .calendarAnnouncement(text: broadcastText)
               )
            {
                followUpURLs.append(broadcastURL)
                followUpPlayed.insert(.storeBroadcast)
            }
        }

        if !followUpURLs.isEmpty, let openingURL = openingClip.resource.url() {
            do {
                try await playback.playSequence(urls: [openingURL] + followUpURLs)
                return followUpPlayed
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to the bundled opening clip if a cached follow-up file is unreadable.
            }
        }

        try await playback.play(openingClip)
        return []
    }

    /// Ends a conversation without assuming the visitor is leaving the store.
    public func playGoodbye() async throws {
        try await playback.play(.goodbye07)
    }

    public func stop() async {
        await playback.cancel()
    }
}
