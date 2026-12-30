import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("Vercel Gemini turn client")
struct VercelGeminiTurnClientTests {
    private actor StubAuthStore: DeviceAuthorizationStore {
        let token: DeviceAuthorizationToken?
        init(token: DeviceAuthorizationToken?) { self.token = token }
        func load() async throws -> DeviceAuthorizationToken? { token }
        func save(_ token: DeviceAuthorizationToken) async throws {}
        func remove() async throws {}
    }

    private struct StubLoader: VercelOpenAIRealtimeClientSecretDataLoader {
        let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            try await handler(request)
        }
    }

    private let validToken = DeviceAuthorizationToken(
        rawValue: Data(repeating: 0x31, count: 32)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    )!

    @Test("derives /api/gemini/turn URL from HTTPS broker endpoint")
    func derivesEndpointURL() {
        let url = VercelGeminiTurnClient.endpointURL(
            fromBrokerEndpoint: URL(string: "https://broker.example.test/api/realtime/client-secret")!
        )
        #expect(url?.absoluteString == "https://broker.example.test/api/gemini/turn")
        #expect(
            VercelGeminiTurnClient.endpointURL(
                fromBrokerEndpoint: URL(string: "http://broker.example.test/api/realtime/client-secret")!
            ) == nil
        )
    }

    @Test("sends minimal privacy-safe JSON and truncates replyText to 45 chars")
    func sendsMinimalPayloadAndTruncatesReply() async throws {
        let endpoint = URL(string: "https://broker.example.test/api/gemini/turn")!
        let captured = OSAllocatedBox<Data?>(nil)
        let longReply = String(repeating: "棒", count: 60)

        let client = VercelGeminiTurnClient(
            endpointURL: endpoint,
            store: StubAuthStore(token: validToken),
            dataLoader: StubLoader { request in
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(validToken.rawValue)")
                captured.set(request.httpBody)
                let body = try JSONSerialization.data(withJSONObject: [
                    "intent": "general_reply",
                    "replyText": longReply,
                    "remainingDailyTurns": 18,
                ])
                let response = HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (body, response)
            }
        )

        let response = try await client.submit(
            QuickTurnRequest(
                utterance: "今天很累",
                isReturningMember: true,
                spokenLabel: "小美",
                weeklyCount: 3,
                isMeasurementWeek: true,
                priorSummary: "前一輪摘要"
            )
        )

        #expect(response.intent == .generalReply)
        #expect(response.replyText.count == 45)
        #expect(response.remainingDailyTurns == 18)

        let sentData = try #require(captured.get())
        let sentJSON = try #require(JSONSerialization.jsonObject(with: sentData) as? [String: Any])
        #expect(Set(sentJSON.keys) == [
            "utterance",
            "isReturningMember",
            "spokenLabel",
            "weeklyCount",
            "isMeasurementWeek",
            "priorSummary",
        ])
    }

    @Test("maps 429 daily_budget_reached and 401 to typed QuickTurnError")
    func mapsErrorStatuses() async throws {
        let endpoint = URL(string: "https://broker.example.test/api/gemini/turn")!

        let budgetClient = VercelGeminiTurnClient(
            endpointURL: endpoint,
            store: StubAuthStore(token: validToken),
            dataLoader: StubLoader { _ in
                let data = Data(#"{"error":{"code":"daily_budget_reached"}}"#.utf8)
                let response = HTTPURLResponse(url: endpoint, statusCode: 429, httpVersion: nil, headerFields: nil)!
                return (data, response)
            }
        )
        await #expect(throws: QuickTurnError.dailyBudgetReached) {
            try await budgetClient.submit(QuickTurnRequest(utterance: "你好", isReturningMember: true))
        }

        let authClient = VercelGeminiTurnClient(
            endpointURL: endpoint,
            store: StubAuthStore(token: validToken),
            dataLoader: StubLoader { _ in
                let data = Data(#"{"error":{"code":"unauthorized"}}"#.utf8)
                let response = HTTPURLResponse(url: endpoint, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (data, response)
            }
        )
        await #expect(throws: QuickTurnError.authorizationRequired) {
            try await authClient.submit(QuickTurnRequest(utterance: "你好", isReturningMember: true))
        }
    }
}

private final class OSAllocatedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}
