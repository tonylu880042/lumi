import Foundation
import LumiDomain

/// Minimal, privacy-safe payload allowed to leave the device for one L2
/// turn-based Q&A request. Never carries `MemberID`, `realName`,
/// `memberNumber`, `birthday`, `coachNotes`, raw audio, or photos.
public struct QuickTurnRequest: Equatable, Sendable {
    public let utterance: String
    public let isReturningMember: Bool
    public let spokenLabel: String?
    public let weeklyCount: Int?
    public let isMeasurementWeek: Bool?
    public let priorSummary: String?

    public init(
        utterance: String,
        isReturningMember: Bool,
        spokenLabel: String? = nil,
        weeklyCount: Int? = nil,
        isMeasurementWeek: Bool? = nil,
        priorSummary: String? = nil
    ) {
        self.utterance = utterance
        self.isReturningMember = isReturningMember
        self.spokenLabel = spokenLabel
        self.weeklyCount = weeklyCount.flatMap { (1 ... 7).contains($0) ? $0 : nil }
        self.isMeasurementWeek = isMeasurementWeek
        self.priorSummary = priorSummary
            .map { QuickInteractionPolicy.truncatePriorSummary($0) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }
}

public struct QuickTurnResponse: Equatable, Sendable {
    public let intent: QuickInteractionIntent
    public let replyText: String
    public let remainingDailyTurns: Int?

    public init(
        intent: QuickInteractionIntent,
        replyText: String,
        remainingDailyTurns: Int? = nil
    ) {
        self.intent = intent
        self.replyText = QuickInteractionPolicy.truncateReply(replyText)
        self.remainingDailyTurns = remainingDailyTurns
    }
}

public enum QuickTurnError: Error, Equatable, Sendable {
    case authorizationRequired
    case dailyBudgetReached
    case rateLimited
    case invalidRequest
    case unavailable
}

/// Application outbound port for a single cost-capped L2 Q&A turn.
public protocol QuickTurnPort: Sendable {
    func submit(_ request: QuickTurnRequest) async throws -> QuickTurnResponse
}

public enum SpeechDictationFailure: Error, Equatable, Sendable {
    case permissionDenied
    case onDeviceUnavailable
    case audioUnavailable
    case failed
}

public enum SpeechDictationEvent: Equatable, Sendable {
    case partial(String)
    case final(String)
    case failed(SpeechDictationFailure)
}

/// On-device speech-to-text port so Presentation/UI never import `Speech` or
/// `AVFoundation` and no raw audio is uploaded to the cloud.
public protocol SpeechDictationPort: Sendable {
    func startListening() async throws -> AsyncStream<SpeechDictationEvent>
    func stopListening() async
}
