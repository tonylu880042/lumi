import Foundation
import LumiApplication
import LumiDomain

/// Controls which visitor classes open a live bidirectional Gemini WebSocket
/// and microphone stream versus playing one-way local pre-recorded clips.
public enum GeminiLiveInteractionPolicy: Equatable, Sendable {
    /// Opens Gemini Live + microphone only for unknown visitors who can enroll.
    /// Returning members and non-enrollment visitors play 0 ms local Leda clips
    /// one-way with zero network, zero microphone, and $0 API cost.
    case enrollmentOnly
    /// Opens Gemini Live + microphone for all sessions.
    case alwaysInteractive
}

/// Provider configuration for one Gemini 3.8 Live session.
public struct GeminiLiveConfiguration: Equatable, Sendable {
    public let model: String
    public let voice: String
    public let instructions: String
    public let usesExternalGreeting: Bool
    public let allowsConversationClosing: Bool
    public let interactionPolicy: GeminiLiveInteractionPolicy
    public let initialSilenceTimeout: Duration
    public let maxLiveConversationDuration: Duration
    public let postEnrollmentClosingTimeout: Duration
    /// Hard cap on per-turn output tokens (audio + thinking tokens).
    /// Non-positive values omit the field from `generationConfig`.
    public let maxOutputTokens: Int

    public init(
        model: String = "models/gemini-3.8-live",
        voice: String = "Leda",
        instructions: String = OpenAIConversationPrompts.basePersona,
        usesExternalGreeting: Bool = true,
        allowsConversationClosing: Bool = true,
        interactionPolicy: GeminiLiveInteractionPolicy = .enrollmentOnly,
        initialSilenceTimeout: Duration = .seconds(10),
        maxLiveConversationDuration: Duration = .seconds(30),
        postEnrollmentClosingTimeout: Duration = .seconds(5),
        maxOutputTokens: Int = 512
    ) {
        self.model = model
        self.voice = voice
        self.instructions = instructions
        self.usesExternalGreeting = usesExternalGreeting
        self.allowsConversationClosing = allowsConversationClosing
        self.interactionPolicy = interactionPolicy
        self.initialSilenceTimeout = initialSilenceTimeout
        self.maxLiveConversationDuration = maxLiveConversationDuration
        self.postEnrollmentClosingTimeout = postEnrollmentClosingTimeout
        self.maxOutputTokens = maxOutputTokens
    }
}

/// Decoded semantic server messages from a Gemini Live WebSocket frame.
enum GeminiLiveServerEvent: Equatable, Sendable {
    case setupComplete
    case audioChunk(Data)
    case interrupted
    case turnComplete
    case toolCall(VoiceToolCall, functionName: String)
    case goAway
}

enum GeminiLiveWireEncoder {
    static func setupMessage(
        configuration: GeminiLiveConfiguration,
        enablesWeeklySummaryTool: Bool,
        enablesVisitorEnrollmentTools: Bool,
        enablesMemberMemoryTool: Bool
    ) throws -> Data {
        var generationConfig: [String: Any] = [
            "responseModalities": ["AUDIO"],
            "speechConfig": [
                "voiceConfig": [
                    "prebuiltVoiceConfig": [
                        "voiceName": configuration.voice,
                    ],
                ],
            ],
        ]
        if configuration.maxOutputTokens > 0 {
            generationConfig["maxOutputTokens"] = configuration.maxOutputTokens
        }
        var setup: [String: Any] = [
            "model": configuration.model,
            "generationConfig": generationConfig,
            "systemInstruction": [
                "parts": [
                    ["text": configuration.instructions],
                ],
            ],
            "realtimeInputConfig": [
                "automaticActivityDetection": [
                    "endOfSpeechSensitivity": "END_SENSITIVITY_HIGH",
                    "silenceDurationMs": 400,
                ],
            ],
        ]

        var declarations: [[String: Any]] = []
        if enablesWeeklySummaryTool {
            declarations.append([
                "name": "get_member_weekly_summary",
                "description": "Return the member's weekly exercise summary.",
                "behavior": "NON_BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [String: Any](),
                ],
            ])
        }
        if enablesMemberMemoryTool {
            declarations.append([
                "name": "record_member_exercise_disclosure",
                "description": "Record the known member's explicit current exercise state.",
                "behavior": "NON_BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "disclosure": [
                            "type": "STRING",
                            "enum": ["preparing", "just_completed", "completed_today"],
                        ],
                    ],
                    "required": ["disclosure"],
                ],
            ])
            declarations.append([
                "name": "correct_member_exercise_disclosure",
                "description": "Correct or retract the known member's current exercise disclosure.",
                "behavior": "NON_BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [String: Any](),
                ],
            ])
        }
        if enablesVisitorEnrollmentTools {
            declarations.append([
                "name": "begin_visitor_enrollment",
                "description": "Capture exactly three face enrollment samples after the visitor clearly consents.",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [String: Any](),
                ],
            ])
            declarations.append([
                "name": "complete_visitor_enrollment",
                "description": "Commit the pending face enrollment after the visitor states how Lumi should address them. Once it succeeds, immediately speak a brief cheerful closing confirmation using spoken_label.",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "spoken_label": [
                            "type": "STRING",
                            "description": "The visitor's spoken preferred name or form of address.",
                        ],
                    ],
                    "required": ["spoken_label"],
                ],
            ])
        }
        if configuration.allowsConversationClosing {
            declarations.append([
                "name": "end_conversation",
                "description": "End the current short conversation after the visitor clearly says goodbye.",
                "behavior": "NON_BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [String: Any](),
                ],
            ])
        }
        if !declarations.isEmpty {
            setup["tools"] = [
                ["functionDeclarations": declarations],
            ]
        }

        return try JSONSerialization.data(withJSONObject: ["setup": setup])
    }

    static func realtimeAudioInput(_ pcm16kData: Data) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcm16kData.base64EncodedString(),
                ],
            ],
        ])
    }

    static func audioStreamEnd() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "realtimeInput": [
                "audioStreamEnd": true,
            ],
        ])
    }

    static func clientContentPrompt(_ text: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": [["text": text]],
                    ],
                ],
                "turnComplete": true,
            ],
        ])
    }

    static func toolResponse(
        for result: VoiceToolResult,
        functionName: String
    ) throws -> Data {
        let parsedPayload: Any
        if let jsonObj = try? JSONSerialization.jsonObject(with: result.jsonData()) {
            parsedPayload = jsonObj
        } else {
            parsedPayload = ["output": String(decoding: result.jsonData(), as: UTF8.self)]
        }
        let responseBody: [String: Any] = if let dict = parsedPayload as? [String: Any] {
            dict
        } else {
            ["result": parsedPayload]
        }
        return try JSONSerialization.data(withJSONObject: [
            "toolResponse": [
                "functionResponses": [
                    [
                        "id": result.callID,
                        "name": functionName,
                        "response": responseBody,
                    ],
                ],
            ],
        ])
    }
}

enum GeminiLiveWireDecoder {
    private static let supportedTools: Set<String> = [
        "get_member_weekly_summary",
        "record_member_exercise_disclosure",
        "correct_member_exercise_disclosure",
        "begin_visitor_enrollment",
        "complete_visitor_enrollment",
        "end_conversation",
    ]

    static func decode(_ data: Data) -> [GeminiLiveServerEvent] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var events: [GeminiLiveServerEvent] = []

        if root["setupComplete"] != nil {
            events.append(.setupComplete)
        }

        if let serverContent = root["serverContent"] as? [String: Any] {
            if let modelTurn = serverContent["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]]
            {
                for part in parts {
                    if let inlineData = part["inlineData"] as? [String: Any],
                       let mimeType = inlineData["mimeType"] as? String,
                       mimeType.lowercased().hasPrefix("audio/"),
                       let base64 = inlineData["data"] as? String,
                       let pcmData = Data(base64Encoded: base64),
                       !pcmData.isEmpty
                    {
                        events.append(.audioChunk(pcmData))
                    }
                }
            }
            if serverContent["interrupted"] as? Bool == true {
                events.append(.interrupted)
            }
            if serverContent["turnComplete"] as? Bool == true {
                events.append(.turnComplete)
            }
        }

        if let toolCall = root["toolCall"] as? [String: Any],
           let functionCalls = toolCall["functionCalls"] as? [[String: Any]]
        {
            for call in functionCalls {
                if let event = decodeFunctionCall(call) {
                    events.append(event)
                }
            }
        }

        if root["goAway"] != nil {
            events.append(.goAway)
        }

        return events
    }

    private static func decodeFunctionCall(
        _ object: [String: Any]
    ) -> GeminiLiveServerEvent? {
        guard let callID = object["id"] as? String,
              !callID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }

        guard let name = object["name"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .toolCall(
                VoiceToolCall(callID: callID, kind: .invalidArguments),
                functionName: ""
            )
        }

        guard supportedTools.contains(name) else {
            return .toolCall(
                VoiceToolCall(callID: callID, kind: .unsupported),
                functionName: name
            )
        }

        let args = (object["args"] as? [String: Any]) ?? [:]
        let kind: VoiceToolCallKind
        switch name {
        case "get_member_weekly_summary":
            kind = args.isEmpty ? .getMemberWeeklySummary : .invalidArguments
        case "record_member_exercise_disclosure":
            if Set(args.keys) == ["disclosure"],
               let raw = args["disclosure"] as? String,
               let disclosure = exerciseDisclosure(for: raw)
            {
                kind = .recordExerciseDisclosure(disclosure)
            } else {
                kind = .invalidArguments
            }
        case "correct_member_exercise_disclosure":
            kind = args.isEmpty ? .correctMemberExerciseDisclosure : .invalidArguments
        case "begin_visitor_enrollment":
            kind = args.isEmpty ? .beginVisitorEnrollment : .invalidArguments
        case "complete_visitor_enrollment":
            if Set(args.keys) == ["spoken_label"],
               let label = args["spoken_label"] as? String,
               let address = try? VoiceMemberAddress(spokenLabel: label)
            {
                kind = .completeVisitorEnrollment(address)
            } else {
                kind = .invalidArguments
            }
        case "end_conversation":
            kind = args.isEmpty ? .endConversation : .invalidArguments
        default:
            kind = .unsupported
        }
        return .toolCall(VoiceToolCall(callID: callID, kind: kind), functionName: name)
    }

    private static func exerciseDisclosure(
        for raw: String
    ) -> MemberExerciseDisclosure? {
        switch raw {
        case "preparing": .preparing
        case "just_completed": .justCompleted
        case "completed_today": .completedToday
        default: nil
        }
    }
}
