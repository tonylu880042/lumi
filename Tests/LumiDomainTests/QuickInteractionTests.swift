import LumiDomain
import Testing

@Suite("Quick interaction policy")
struct QuickInteractionTests {
    @Test("allows at most two turns per interaction")
    func enforcesTwoTurnCap() {
        #expect(QuickInteractionPolicy.canStartTurn(turnsUsed: 0))
        #expect(QuickInteractionPolicy.canStartTurn(turnsUsed: 1))
        #expect(!QuickInteractionPolicy.canStartTurn(turnsUsed: 2))
        #expect(!QuickInteractionPolicy.canStartTurn(turnsUsed: 3))
        #expect(!QuickInteractionPolicy.canStartTurn(turnsUsed: -1))
    }

    @Test("sanitizes utterance and truncates reply to 45 characters")
    func sanitizesAndTruncates() {
        #expect(QuickInteractionPolicy.sanitizeUtterance("   ") == nil)
        #expect(QuickInteractionPolicy.sanitizeUtterance("  今天\n很棒  ") == "今天 很棒")
        #expect(QuickInteractionPolicy.sanitizeUtterance(String(repeating: "你", count: 121)) == nil)
        #expect(QuickInteractionPolicy.sanitizeUtterance(String(repeating: "你", count: 120))?.count == 120)

        let longReply = String(repeating: "棒", count: 60)
        #expect(QuickInteractionPolicy.truncateReply(longReply).count == 45)
        #expect(QuickInteractionPolicy.truncatePriorSummary(String(repeating: "摘", count: 80)).count == 60)
    }

    @Test("maps known intents to $0 local copy and leaves generalReply nil")
    func localReplyMapping() {
        #expect(
            QuickInteractionPolicy.localReply(for: .weeklyCount, weeklyCount: 2, isMeasurementWeek: false)?
                .contains("2 次") == true
        )
        #expect(
            QuickInteractionPolicy.localReply(for: .weeklyCount, weeklyCount: 4, isMeasurementWeek: false)?
                .contains("達成每週三次目標") == true
        )
        #expect(
            QuickInteractionPolicy.localReply(for: .weeklyCount, weeklyCount: nil, isMeasurementWeek: false)
                == QuickInteractionPolicy.defaultWeeklyCountUnknownCopy
        )
        #expect(
            QuickInteractionPolicy.localReply(for: .callCoach, weeklyCount: nil, isMeasurementWeek: false)
                == QuickInteractionPolicy.callCoachCopy
        )
        #expect(
            QuickInteractionPolicy.localReply(for: .measurementWeek, weeklyCount: nil, isMeasurementWeek: true)
                == QuickInteractionPolicy.measurementWeekActiveCopy
        )
        #expect(
            QuickInteractionPolicy.localReply(for: .measurementWeek, weeklyCount: nil, isMeasurementWeek: false)
                == QuickInteractionPolicy.measurementWeekInactiveCopy
        )
        #expect(
            QuickInteractionPolicy.localReply(for: .privacyPolicy, weeklyCount: nil, isMeasurementWeek: false)
                == QuickInteractionPolicy.privacyPolicyCopy
        )
        #expect(
            QuickInteractionPolicy.localReply(for: .goodbye, weeklyCount: nil, isMeasurementWeek: false)
                == QuickInteractionPolicy.goodbyeCopy
        )
        #expect(
            QuickInteractionPolicy.localReply(for: .generalReply, weeklyCount: 3, isMeasurementWeek: true)
                == nil
        )
    }
}
