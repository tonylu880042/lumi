import Foundation

/// Structured intent returned by L2 turn-based Q&A so common queries stay on
/// $0 local copy/audio instead of generating paid TTS.
public enum QuickInteractionIntent: String, CaseIterable, Equatable, Sendable {
    case weeklyCount = "weekly_count"
    case callCoach = "call_coach"
    case measurementWeek = "measurement_week"
    case privacyPolicy = "privacy_policy"
    case goodbye = "goodbye"
    case generalReply = "general_reply"
}

/// Pure Domain policy governing L1 quick actions and L2 cost-capped Q&A.
public enum QuickInteractionPolicy {
    public static let maxTurnsPerSession = 2
    public static let maxUtteranceLength = 120
    public static let maxReplyLength = 45
    public static let maxPriorSummaryLength = 60

    public static let defaultWeeklyCountUnknownCopy =
        "本週次數目前還沒同步到，可以問教練幫妳確認喔！"
    public static let callCoachCopy =
        "沒問題，已通知場內教練，請稍候一下喔！"
    public static let measurementWeekActiveCopy =
        "這個月是量身週喔，記得找教練幫妳記錄最新成果！"
    public static let measurementWeekInactiveCopy =
        "目前還不是量身週，有需要量身隨時找教練喔！"
    public static let privacyPolicyCopy =
        "我只記住臉部特徵方便認出妳，不會保存照片或影片喔！"
    public static let goodbyeCopy =
        "好喔，先掰掰囉，祝妳今天運動愉快！"

    public static func canStartTurn(turnsUsed: Int) -> Bool {
        turnsUsed >= 0 && turnsUsed < maxTurnsPerSession
    }

    public static func sanitizeUtterance(_ raw: String) -> String? {
        let trimmed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxUtteranceLength else {
            return nil
        }
        return trimmed
    }

    public static func truncateReply(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > maxReplyLength else {
            return cleaned
        }
        return String(cleaned.prefix(maxReplyLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func truncatePriorSummary(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > maxPriorSummaryLength else {
            return cleaned
        }
        return String(cleaned.prefix(maxPriorSummaryLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns $0 canned Traditional Chinese copy for known intents, or `nil`
    /// when the turn requires the short dynamic reply from the model.
    public static func localReply(
        for intent: QuickInteractionIntent,
        weeklyCount: Int?,
        isMeasurementWeek: Bool
    ) -> String? {
        switch intent {
        case .weeklyCount:
            if let weeklyCount, (1 ... 7).contains(weeklyCount) {
                if weeklyCount >= 3 {
                    return "這週已經來 \(weeklyCount) 次囉，達成每週三次目標了，超棒的！"
                }
                return "這週已經來 \(weeklyCount) 次囉，繼續加油喔！"
            }
            return defaultWeeklyCountUnknownCopy
        case .callCoach:
            return callCoachCopy
        case .measurementWeek:
            return isMeasurementWeek ? measurementWeekActiveCopy : measurementWeekInactiveCopy
        case .privacyPolicy:
            return privacyPolicyCopy
        case .goodbye:
            return goodbyeCopy
        case .generalReply:
            return nil
        }
    }
}
