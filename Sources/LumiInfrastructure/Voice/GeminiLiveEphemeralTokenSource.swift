import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LumiApplication

/// Short-lived single-use Gemini Live ephemeral authentication token.
/// Its raw value is redacted from descriptions and mirrors.
public struct GeminiLiveEphemeralToken:
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    public let value: String
    public let expiresAt: Date

    public init(value: String, expiresAt: Date) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, expiresAt.timeIntervalSinceReferenceDate.isFinite else {
            throw GeminiLiveEphemeralTokenError.invalidPayload
        }
        self.value = trimmed
        self.expiresAt = expiresAt
    }

    public var description: String {
        "GeminiLiveEphemeralToken(redacted)"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["token": "redacted"], displayStyle: .struct)
    }
}

public enum GeminiLiveEphemeralTokenError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case authorizationStorageFailure
    case nonHTTPResponse
    case rateLimited
    case responseFailure
    case invalidPayload
    case expired
    case transportFailure

    public var description: String {
        switch self {
        case .authorizationStorageFailure: "Device authorization storage failed."
        case .nonHTTPResponse: "The broker returned a non-HTTP response."
        case .rateLimited: "The broker rate limit was reached."
        case .responseFailure: "The broker returned an unsuccessful response."
        case .invalidPayload: "The broker returned an invalid Gemini token payload."
        case .expired: "The broker returned an expired Gemini token."
        case .transportFailure: "The Gemini broker request failed."
        }
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["reason": description], displayStyle: .enum)
    }
}

/// Supplies a fresh single-use Gemini Live ephemeral token.
public protocol GeminiLiveEphemeralTokenSource: Sendable {
    func ephemeralToken() async throws -> GeminiLiveEphemeralToken
}

/// Mints a fresh single-use Gemini Live ephemeral token from the Curves Lumi
/// Vercel broker (`/api/gemini/ephemeral-token`) using the device Keychain token.
public actor VercelGeminiEphemeralTokenSource:
    GeminiLiveEphemeralTokenSource,
    Sendable
{
    private let endpointURL: URL
    private let store: any DeviceAuthorizationStore
    private let dataLoader: any VercelOpenAIRealtimeClientSecretDataLoader
    private let clock: @Sendable () -> Date

    /// Derives `/api/gemini/ephemeral-token` on the same HTTPS origin as the
    /// configured Lumi broker endpoint.
    public static func endpointURL(fromBrokerEndpoint brokerURL: URL) -> URL? {
        guard var components = URLComponents(url: brokerURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty
        else { return nil }
        components.path = "/api/gemini/ephemeral-token"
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
            dataLoader: GeminiURLSessionDataLoader(session: session),
            clock: { Date() }
        )
    }

    init(
        endpointURL: URL,
        store: any DeviceAuthorizationStore,
        dataLoader: any VercelOpenAIRealtimeClientSecretDataLoader,
        clock: @escaping @Sendable () -> Date
    ) {
        self.endpointURL = endpointURL
        self.store = store
        self.dataLoader = dataLoader
        self.clock = clock
    }

    /// Always mints a fresh single-use ephemeral token (`uses: 1`).
    public func ephemeralToken() async throws -> GeminiLiveEphemeralToken {
        try Task.checkCancellation()
        let deviceToken: DeviceAuthorizationToken
        do {
            guard let stored = try await store.load() else {
                throw VoiceSessionAuthorizationError.authorizationRequired
            }
            deviceToken = stored
        } catch let error as VoiceSessionAuthorizationError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GeminiLiveEphemeralTokenError.authorizationStorageFailure
        }

        try Task.checkCancellation()
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.setValue(
            "Bearer \(deviceToken.rawValue)",
            forHTTPHeaderField: "Authorization"
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = nil

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await dataLoader.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw GeminiLiveEphemeralTokenError.transportFailure
        }
        try Task.checkCancellation()

        guard let http = response as? HTTPURLResponse else {
            throw GeminiLiveEphemeralTokenError.nonHTTPResponse
        }
        guard http.statusCode == 200 else {
            switch http.statusCode {
            case 401, 403:
                throw VoiceSessionAuthorizationError.authorizationRequired
            case 429:
                throw GeminiLiveEphemeralTokenError.rateLimited
            default:
                throw GeminiLiveEphemeralTokenError.responseFailure
            }
        }

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = root["value"] as? String,
              let expiresNumber = root["expiresAt"] as? NSNumber,
              CFGetTypeID(expiresNumber) != CFBooleanGetTypeID()
        else {
            throw GeminiLiveEphemeralTokenError.invalidPayload
        }

        let expiresSeconds = expiresNumber.doubleValue
        guard expiresSeconds.isFinite else {
            throw GeminiLiveEphemeralTokenError.invalidPayload
        }
        let expiresAt = Date(timeIntervalSince1970: expiresSeconds)
        guard expiresAt > clock() else {
            throw GeminiLiveEphemeralTokenError.expired
        }
        return try GeminiLiveEphemeralToken(value: value, expiresAt: expiresAt)
    }
}

private struct GeminiURLSessionDataLoader:
    VercelOpenAIRealtimeClientSecretDataLoader,
    Sendable
{
    let session: URLSession

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}
