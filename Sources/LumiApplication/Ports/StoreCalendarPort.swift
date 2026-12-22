import Foundation
import LumiDomain

/// Permission state for reading the designated store automation calendar.
public enum StoreCalendarAuthorizationStatus: String, Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted
}

/// Presentation-friendly calendar descriptor returned by the calendar port.
public struct StoreCalendarDescriptor: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let sourceTitle: String

    public init(id: String, title: String, sourceTitle: String) {
        self.id = id
        self.title = title
        self.sourceTitle = sourceTitle
    }
}

/// Application port abstracting EventKit calendar access so Application and
/// Domain remain completely independent of Apple UI/Calendar frameworks.
public protocol StoreCalendarSourcePort: Sendable {
    func authorizationStatus() async -> StoreCalendarAuthorizationStatus
    func requestFullAccess() async -> StoreCalendarAuthorizationStatus
    func availableCalendars() async -> [StoreCalendarDescriptor]
    func fetchEvents(
        calendarTitle: String,
        from startDate: Date,
        to endDate: Date
    ) async throws -> [StoreCalendarEventRecord]
    func refreshSourcesIfNecessary() async
    func storeChangeNotifications() async -> AsyncStream<Void>
}

/// Persists the 7-day offline event cache and the selected store calendar name.
public protocol StoreCalendarCacheStore: Sendable {
    func loadCachedEvents() async -> [StoreCalendarEventRecord]
    func saveCachedEvents(_ events: [StoreCalendarEventRecord]) async
    func loadSelectedCalendarTitle() async -> String
    func saveSelectedCalendarTitle(_ title: String) async
}

/// Persists once-per-day idempotency records so broadcasts and member-specific
/// triggers never repeat when a member passes the camera multiple times.
public protocol StoreCalendarExecutionLogStore: Sendable {
    func hasExecuted(key: String) async -> Bool
    func markExecuted(key: String, at date: Date) async
    func pruneOldEntries(keepingDays: Int, relativeTo now: Date) async
}

/// Audio/TTS port for pre-warming calendar Leda clips and sounding the offline
/// coach-notification chime on trial days.
public protocol StoreCalendarBroadcastPlayer: Sendable {
    func warmCalendarAudio(tasks: [StoreCalendarTask]) async
    func playCoachNotifyChime() async
}

/// Calendar voice directive kinds whose audio playback can be confirmed
/// individually so uncached or failed announcements are never marked executed.
public enum CalendarDirectivePlaybackKind: String, Hashable, Sendable {
    case birthdayGreeting
    case memberReminder
    case storeBroadcast
    case measurementWeek
}

/// Bounded calendar-derived voice directives attached to a single visit session.
/// Carries no raw `EKEvent` or member ID.
public struct VoiceCalendarDirectives: Equatable, Sendable {
    public let isSilentMode: Bool
    public let isTrialDay: Bool
    public let appendsMeasurementWeekReminder: Bool
    public let birthdayGreetingMessage: String?
    public let memberReminderMessage: String?
    public let storeBroadcastMessage: String?
    public let showsCoachReminderCue: Bool

    public static let none = VoiceCalendarDirectives()

    public init(
        isSilentMode: Bool = false,
        isTrialDay: Bool = false,
        appendsMeasurementWeekReminder: Bool = false,
        birthdayGreetingMessage: String? = nil,
        memberReminderMessage: String? = nil,
        storeBroadcastMessage: String? = nil,
        showsCoachReminderCue: Bool = false
    ) {
        self.isSilentMode = isSilentMode
        self.isTrialDay = isTrialDay
        self.appendsMeasurementWeekReminder = appendsMeasurementWeekReminder
        self.birthdayGreetingMessage = birthdayGreetingMessage
        self.memberReminderMessage = memberReminderMessage
        self.storeBroadcastMessage = storeBroadcastMessage
        self.showsCoachReminderCue = showsCoachReminderCue
    }

    public var hasAnyOverride: Bool {
        isSilentMode
            || isTrialDay
            || appendsMeasurementWeekReminder
            || birthdayGreetingMessage != nil
            || memberReminderMessage != nil
            || storeBroadcastMessage != nil
            || showsCoachReminderCue
    }

    public var requestedPlaybackKinds: Set<CalendarDirectivePlaybackKind> {
        var kinds: Set<CalendarDirectivePlaybackKind> = []
        if birthdayGreetingMessage != nil {
            kinds.insert(.birthdayGreeting)
        }
        if memberReminderMessage != nil || showsCoachReminderCue {
            kinds.insert(.memberReminder)
        }
        if storeBroadcastMessage != nil {
            kinds.insert(.storeBroadcast)
        }
        if appendsMeasurementWeekReminder {
            kinds.insert(.measurementWeek)
        }
        return kinds
    }

    public var hasTrackableMemberDirectives: Bool {
        !requestedPlaybackKinds.isEmpty
    }
}
