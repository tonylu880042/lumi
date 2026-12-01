import Foundation
import LumiApplication
@testable import LumiInfrastructure
import Testing

@Suite("Member arrival and short revisit prompts")
struct MemberArrivalPromptTests {
    @Test("mandatory encounter counts do not advertise optional exercise-memory tools")
    func automaticCountDoesNotEnableExerciseTools() {
        let context = VoiceMemberMemoryContext(
            highlight: nil, exerciseMemoryEnabled: false,
            arrivalWeeklyMeetingDayCount: 1,
            arrivalEncounterAt: Date(timeIntervalSince1970: 1_790_902_800)
        )
        let prompt = makePrompt(address: nil, context: context)
        #expect(prompt.contains("這週已經來 1 次"))
        #expect(!prompt.contains("record_member_exercise_disclosure"))
        #expect(!context.effective(at: Date(timeIntervalSince1970: 1_790_902_801))
            .exerciseMemoryEnabled)
    }
    @Test("first daily arrival announces the weekly ordinal with matching encouragement",
          arguments: [1, 2, 3, 4, 7])
    func weeklyArrivalOpening(count: Int) throws {
        let context = VoiceMemberMemoryContext(
            highlight: .longAbsent, arrivalWeeklyMeetingDayCount: count,
            arrivalEncounterAt: Date(timeIntervalSince1970: 1_790_902_800)
        )
        for address in [nil, try VoiceMemberAddress(spokenLabel: "Angela")] {
            let prompt = makePrompt(address: address, context: context)
            #expect(prompt.contains("這週已經來 \(count) 次"))
            #expect(prompt.contains("必須報出"))
            #expect(prompt.contains("這次開場改為本週見面鼓勵"))
            #expect(prompt.contains("包含今天"))
            #expect(prompt.contains("不是正式完成運動紀錄"))
            #expect(prompt.contains("不要求會員回應"))
            #expect(!prompt.contains("溫柔問候近況"))
            #expect(!prompt.contains("1790902800"))
        }
    }

    @Test("short revisits announce the same count rather than suppressing it")
    func shortRevisitOpening() throws {
        let context = VoiceMemberMemoryContext(
            highlight: .seenToday, arrivalWeeklyMeetingDayCount: 2,
            arrivalEncounterAt: Date(timeIntervalSince1970: 1_790_902_800)
        )
        for address in [nil, try VoiceMemberAddress(spokenLabel: "Angela")] {
            let prompt = makePrompt(address: address, context: context)
            #expect(prompt.contains("這週已經來 2 次"))
            #expect(!prompt.contains("不重報本週次數"))
            #expect(prompt.contains("這次開場改為本週見面鼓勵"))
            #expect(!prompt.contains("這次開場改為離店鼓勵"))
        }
    }

    private func makePrompt(address: VoiceMemberAddress?, context: VoiceMemberMemoryContext) -> String {
        if let address {
            return OpenAIConversationPrompts.returningMember(
                address: address, memoryContext: context, includesWeeklySummaryTool: false
            )
        }
        return OpenAIConversationPrompts.anonymousReturningMemberPrompt(
            memoryContext: context, includesWeeklySummaryTool: false
        )
    }
}
