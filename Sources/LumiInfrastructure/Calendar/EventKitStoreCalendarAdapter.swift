import Foundation
import LumiApplication
import LumiDomain
#if canImport(EventKit)
@preconcurrency import EventKit
#endif

/// EventKit-backed implementation of `StoreCalendarSourcePort` that reads a
/// designated calendar (e.g. `"Curves_Lumi任務"`, synced from Google Calendar
/// through iOS System Settings) and streams `.EKEventStoreChanged` updates.
public actor EventKitStoreCalendarAdapter: StoreCalendarSourcePort, Sendable {
#if canImport(EventKit)
    private let eventStore: EKEventStore
#endif

    public init() {
#if canImport(EventKit)
        self.eventStore = EKEventStore()
#endif
    }

    public func authorizationStatus() async -> StoreCalendarAuthorizationStatus {
#if canImport(EventKit)
        Self.mapStatus(EKEventStore.authorizationStatus(for: .event))
#else
        .denied
#endif
    }

    public func requestFullAccess() async -> StoreCalendarAuthorizationStatus {
#if canImport(EventKit)
        do {
            let granted = try await eventStore.requestFullAccessToEvents()
            if granted {
                return .authorized
            }
            return Self.mapStatus(EKEventStore.authorizationStatus(for: .event))
        } catch {
            return Self.mapStatus(EKEventStore.authorizationStatus(for: .event))
        }
#else
        .denied
#endif
    }

    public func availableCalendars() async -> [StoreCalendarDescriptor] {
#if canImport(EventKit)
        guard Self.mapStatus(EKEventStore.authorizationStatus(for: .event)) == .authorized else {
            return []
        }
        return eventStore.calendars(for: .event)
            .map { calendar in
                StoreCalendarDescriptor(
                    id: calendar.calendarIdentifier,
                    title: calendar.title,
                    sourceTitle: calendar.source?.title ?? "本機"
                )
            }
            .sorted { lhs, rhs in
                if lhs.title == StoreCalendarPolicy.defaultCalendarTitle { return true }
                if rhs.title == StoreCalendarPolicy.defaultCalendarTitle { return false }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
#else
        []
#endif
    }

    public func fetchEvents(
        calendarTitle: String,
        from startDate: Date,
        to endDate: Date
    ) async throws -> [StoreCalendarEventRecord] {
#if canImport(EventKit)
        guard Self.mapStatus(EKEventStore.authorizationStatus(for: .event)) == .authorized else {
            return []
        }
        let targetTitle = calendarTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetTitle.isEmpty else { return [] }

        let matchingCalendars = eventStore.calendars(for: .event).filter { calendar in
            calendar.title.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(targetTitle) == .orderedSame
        }
        guard !matchingCalendars.isEmpty else { return [] }

        let predicate = eventStore.predicateForEvents(
            withStart: startDate,
            end: endDate,
            calendars: matchingCalendars
        )
        return eventStore.events(matching: predicate).compactMap { event in
            guard let start = event.startDate, let end = event.endDate else {
                return nil
            }
            let identifier = event.eventIdentifier ?? UUID().uuidString
            return StoreCalendarEventRecord(
                eventIdentifier: identifier,
                externalIdentifier: event.calendarItemExternalIdentifier,
                title: event.title ?? "",
                notes: event.notes,
                startDate: start,
                endDate: end,
                isAllDay: event.isAllDay
            )
        }
#else
        return []
#endif
    }

    public func refreshSourcesIfNecessary() async {
#if canImport(EventKit)
        eventStore.refreshSourcesIfNecessary()
#endif
    }

    public func storeChangeNotifications() async -> AsyncStream<Void> {
#if canImport(EventKit)
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            for await _ in NotificationCenter.default.notifications(
                named: .EKEventStoreChanged
            ) {
                pair.continuation.yield(())
            }
            pair.continuation.finish()
        }
        pair.continuation.onTermination = { _ in
            task.cancel()
        }
        return pair.stream
#else
        AsyncStream { $0.finish() }
#endif
    }

#if canImport(EventKit)
    private static func mapStatus(
        _ status: EKAuthorizationStatus
    ) -> StoreCalendarAuthorizationStatus {
        switch status {
        case .fullAccess:
            .authorized
        case .notDetermined:
            .notDetermined
        case .restricted:
            .restricted
        case .denied, .writeOnly:
            .denied
        @unknown default:
            .denied
        }
    }
#endif
}
