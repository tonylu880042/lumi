import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LumiApplication
import LumiDomain

/// Calls the Curves Lumi Vercel broker (`/api/gemini/turn`) with the device
/// Keychain Bearer token for a single cost-capped L2 Q&A turn.
public actor VercelGeminiTurnClient: QuickTurnPort, Sendable {
    private let endpointURL: URL
    private let store: any DeviceAuthorizationStore
    private let dataLoader: any VercelOpenAIRealtimeClientSecretDataLoader

    public static func endpointURL(fromBrokerEndpoint brokerURL: URL) -> URL? {
        guard var components = URLComponents(url: brokerURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty
        else { return nil }
        components.path = "/api/gemini/turn"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    public init(
        endpointURL: URL,
        store: any DeviceAuthorizationStore,
        session: URLSession = .shared
    ) {
        self.init(
            endpointURL: endpointURL,
            store: store,
            dataLoader: TurnURLSessionDataLoader(session: session)
        )
    }

    init(
        endpointURL: URL,
        store: any DeviceAuthorizationStore,
        dataLoader: any VercelOpenAIRealtimeClientSecretDataLoader
    ) {
        self.endpointURL = endpointURL
        self.store = store
        self.dataLoader = dataLoader
    }

    public func submit(_ request: QuickTurnRequest) async throws -> QuickTurnResponse {
        try Task.checkCancellation()
        guard let sanitizedUtterance = QuickInteractionPolicy.sanitizeUtterance(request.utterance) else {
            throw QuickTurnError.invalidRequest
        }

        let deviceToken: DeviceAuthorizationToken
        do {
            guard let stored = try await store.load() else {
                throw QuickTurnError.authorizationRequired
            }
            deviceToken = stored
        } catch let error as QuickTurnError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw QuickTurnError.unavailable
        }

        var body: [String: Any] = [
            "utterance": sanitizedUtterance,
            "isReturningMember": request.isReturningMember,
        ]
        if let spokenLabel = request.spokenLabel,
           let validated = try? VoiceMemberAddress(spokenLabel: spokenLabel)
        {
            body["spokenLabel"] = validated.spokenLabel
        }
        if let weeklyCount = request.weeklyCount, (1 ... 7).contains(weeklyCount) {
            body["weeklyCount"] = weeklyCount
        }
        if let isMeasurementWeek = request.isMeasurementWeek {
            body["isMeasurementWeek"] = isMeasurementWeek
        }
        if let priorSummary = request.priorSummary {
            let truncated = QuickInteractionPolicy.truncatePriorSummary(priorSummary)
            if !truncated.isEmpty {
                body["priorSummary"] = truncated
            }
        }

        let bodyData: Data
        do {
            bodyData = try JSONSerialization.data(withJSONObject: body)
        } catch {
            throw QuickTurnError.invalidRequest
        }

        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 10
        urlRequest.setValue("Bearer \(deviceToken.rawValue)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = bodyData

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await dataLoader.data(for: urlRequest)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw QuickTurnError.unavailable
        }

        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw QuickTurnError.unavailable
        }

        guard http.statusCode == 200 else {
            switch http.statusCode {
            case 400:
                throw QuickTurnError.invalidRequest
            case 401, 403:
                throw QuickTurnError.authorizationRequired
            case 429:
                if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let err = root["error"] as? [String: Any],
                   err["code"] as? String == "daily_budget_reached"
                {
                    throw QuickTurnError.dailyBudgetReached
                }
                throw QuickTurnError.rateLimited
            default:
                throw QuickTurnError.unavailable
            }
        }

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawIntent = root["intent"] as? String,
              let intent = QuickInteractionIntent(rawValue: rawIntent),
              let rawReply = root["replyText"] as? String
        else {
            throw QuickTurnError.unavailable
        }
        let replyText = QuickInteractionPolicy.truncateReply(rawReply)
        guard !replyText.isEmpty else {
            throw QuickTurnError.unavailable
        }
        let remaining = (root["remainingDailyTurns"] as? NSNumber).flatMap { number -> Int? in
            CFGetTypeID(number) == CFBooleanGetTypeID() ? nil : max(0, number.intValue)
        }
        let taipeiDate = (root["taipeiDate"] as? String)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        return QuickTurnResponse(
            intent: intent,
            replyText: replyText,
            remainingDailyTurns: remaining,
            taipeiDate: taipeiDate
        )
    }
}

private struct TurnURLSessionDataLoader:
    VercelOpenAIRealtimeClientSecretDataLoader,
    Sendable
{
    let session: URLSession

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}
