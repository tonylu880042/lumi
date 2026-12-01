import Foundation
import LumiApplication
import LumiDomain
import Testing

@Suite("Member departure voice context")
struct MemberDepartureEncouragementTests {
    private let first = Date(timeIntervalSince1970: 1_790_902_800) // 2026-10-02 09:00 Taipei

    @Test("maps 3-stage windows: <20m arrival, 20-35m mid-visit buffer, >=35m departure")
    func mapsEligibleSnapshot() {
        let event = MemberMemoryEvent(
            eventID: "first", interactionID: "first", kind: .meeting,
            source: .lumiObserved, recordedAt: first, exerciseDisclosure: nil
        )
        let policy = MemberInteractionMemoryPolicy()
        let early = VoiceMemberMemoryContext(snapshot: policy.snapshot(
            from: [event], at: first.addingTimeInterval(1199)
        ))
        let bufferStart = VoiceMemberMemoryContext(snapshot: policy.snapshot(
            from: [event], at: first.addingTimeInterval(1200)
        ))
        let bufferEnd = VoiceMemberMemoryContext(snapshot: policy.snapshot(
            from: [event], at: first.addingTimeInterval(2099)
        ))
        let departure = VoiceMemberMemoryContext(snapshot: policy.snapshot(
            from: [event], at: first.addingTimeInterval(2100)
        ))
        #expect(early.midVisitBufferWeeklyMeetingDayCount == nil)
        #expect(early.departureWeeklyMeetingDayCount == nil)
        #expect(bufferStart.midVisitBufferWeeklyMeetingDayCount == 1)
        #expect(bufferStart.departureWeeklyMeetingDayCount == nil)
        #expect(bufferEnd.midVisitBufferWeeklyMeetingDayCount == 1)
        #expect(bufferEnd.departureWeeklyMeetingDayCount == nil)
        #expect(departure.midVisitBufferWeeklyMeetingDayCount == nil)
        #expect(departure.departureWeeklyMeetingDayCount == 1)
    }

    @Test("mid-visit buffer and departure expire at Taipei date boundary and on clock rollback")
    func expiresDepartureContext() {
        let departureContext = VoiceMemberMemoryContext(
            highlight: .seenToday, departureWeeklyMeetingDayCount: 3,
            departureFirstMeetingAt: first
        )
        #expect(departureContext.effective(at: first.addingTimeInterval(2100))
            .departureWeeklyMeetingDayCount == 3)
        #expect(departureContext.effective(at: first.addingTimeInterval(2099))
            .departureWeeklyMeetingDayCount == nil)
        #expect(departureContext.effective(at: first.addingTimeInterval(86400))
            .departureWeeklyMeetingDayCount == nil)

        let bufferContext = VoiceMemberMemoryContext(
            highlight: .seenToday,
            departureFirstMeetingAt: first,
            midVisitBufferWeeklyMeetingDayCount: 3
        )
        #expect(bufferContext.effective(at: first.addingTimeInterval(1200))
            .midVisitBufferWeeklyMeetingDayCount == 3)
        #expect(bufferContext.effective(at: first.addingTimeInterval(1199))
            .midVisitBufferWeeklyMeetingDayCount == nil)
        #expect(bufferContext.effective(at: first.addingTimeInterval(2100))
            .midVisitBufferWeeklyMeetingDayCount == nil)
    }

    @Test("exercise updates and expiry preserve valid departure context")
    func exerciseChangesPreserveDeparture() {
        let context = VoiceMemberMemoryContext(
            highlight: .seenToday, departureWeeklyMeetingDayCount: 3,
            departureFirstMeetingAt: first
        )
        let updated = context.updatingExerciseDisclosure(.completedToday, recordedAt: nil)
        let effective = updated.effective(at: first.addingTimeInterval(2100))
        #expect(effective.currentExerciseDisclosure == nil)
        #expect(effective.departureWeeklyMeetingDayCount == 3)
    }
}
