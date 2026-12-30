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
    public let taipeiDate: String?

    public init(
        intent: QuickInteractionIntent,
        replyText: String,
        remainingDailyTurns: Int? = nil,
        taipeiDate: String? = nil
    ) {
        self.intent = intent
        self.replyText = QuickInteractionPolicy.truncateReply(replyText)
        self.remainingDailyTurns = remainingDailyTurns
        self.taipeiDate = taipeiDate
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

public enum SpeechPermissionStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted

    public var label: String {
        switch self {
        case .notDetermined: "尚未授權"
        case .authorized: "已授權"
        case .denied: "已拒絕"
        case .restricted: "受裝置限制"
        }
    }
}

public enum MicrophonePermissionStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied

    public var label: String {
        switch self {
        case .notDetermined: "尚未授權"
        case .authorized: "已授權"
        case .denied: "已拒絕"
        }
    }
}

public enum SpeechAssetStatus: Equatable, Sendable {
    case unsupported
    case notInstalled
    case downloading
    case installed

    public var label: String {
        switch self {
        case .unsupported: "裝置不支援"
        case .notInstalled: "尚未下載"
        case .downloading: "下載中…"
        case .installed: "已安裝"
        }
    }
}

/// Snapshot of on-device speech recognition readiness without exposing
/// `Speech` or `AVFoundation` types to Presentation or UI.
public struct SpeechDictationAvailability: Equatable, Sendable {
    public let speechPermission: SpeechPermissionStatus
    public let microphonePermission: MicrophonePermissionStatus
    public let supportsOnDeviceRecognition: Bool
    public let assetStatus: SpeechAssetStatus

    public init(
        speechPermission: SpeechPermissionStatus,
        microphonePermission: MicrophonePermissionStatus,
        supportsOnDeviceRecognition: Bool,
        assetStatus: SpeechAssetStatus = .unsupported
    ) {
        self.speechPermission = speechPermission
        self.microphonePermission = microphonePermission
        self.supportsOnDeviceRecognition = supportsOnDeviceRecognition
        self.assetStatus = assetStatus
    }

    public var needsPermissionSettings: Bool {
        speechPermission == .denied
            || speechPermission == .restricted
            || microphonePermission == .denied
    }

    public var canDownloadAsset: Bool {
        assetStatus == .notInstalled
    }

    public var isReady: Bool {
        speechPermission == .authorized
            && microphonePermission == .authorized
            && (assetStatus == .installed || supportsOnDeviceRecognition)
    }
}

/// On-device speech-to-text port so Presentation/UI never import `Speech` or
/// `AVFoundation` and no raw audio is uploaded to the cloud.
public protocol SpeechDictationPort: Sendable {
    func availability() async -> SpeechDictationAvailability
    func downloadModel(onProgress: @escaping @Sendable (Double) -> Void) async throws
    func startListening() async throws -> AsyncStream<SpeechDictationEvent>
    func startListeningSession() async throws -> (id: UInt64, stream: AsyncStream<SpeechDictationEvent>)
    func stopListening() async
    func stopListening(sessionID: UInt64) async
}

public extension SpeechDictationPort {
    func availability() async -> SpeechDictationAvailability {
        SpeechDictationAvailability(
            speechPermission: .notDetermined,
            microphonePermission: .notDetermined,
            supportsOnDeviceRecognition: false,
            assetStatus: .unsupported
        )
    }

    func downloadModel(onProgress: @escaping @Sendable (Double) -> Void) async throws {}

    func startListeningSession() async throws -> (id: UInt64, stream: AsyncStream<SpeechDictationEvent>) {
        (0, try await startListening())
    }

    func stopListening(sessionID: UInt64) async {
        await stopListening()
    }
}
