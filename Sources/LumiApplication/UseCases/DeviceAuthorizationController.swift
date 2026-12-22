/// The current provisioning state for the active device authorization store.
public enum DeviceAuthorizationStatus: Equatable, Sendable {
    case missing
    case provisioned
    case invalidated
}

/// Fixed, provider-neutral failures for device authorization operations.
public enum DeviceAuthorizationControllerError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case invalidToken
    case storageFailure

    public var description: String {
        switch self {
        case .invalidToken:
            "invalidToken"
        case .storageFailure:
            "storageFailure"
        }
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, unlabeledChildren: [], displayStyle: .enum)
    }
}

/// Application use case for provisioning and resetting device authorization.
public struct DeviceAuthorizationController: Sendable {
    private let store: any DeviceAuthorizationSetupStore
    private let defaultToken: DeviceAuthorizationToken?

    public init(
        store: any DeviceAuthorizationSetupStore,
        defaultToken: DeviceAuthorizationToken? = nil
    ) {
        self.store = store
        self.defaultToken = defaultToken
    }

    /// Read-only even when the build has a Preview default.
    public func authorizationStatus() async throws -> DeviceAuthorizationStatus {
        try await status(initialToken: nil)
    }

    public func prepareForLaunch() async throws -> DeviceAuthorizationStatus {
        try await status(initialToken: defaultToken)
    }

    private func status(initialToken: DeviceAuthorizationToken?) async throws -> DeviceAuthorizationStatus {
        try await withStore {
            var state = try await store.setupState()
            if state == .unconfigured, let initialToken {
                try Task.checkCancellation()
                if try await store.insertDefaultIfAbsent(initialToken) {
                    return .provisioned
                }
                // A concurrent setup or reset won the insert.
                state = try await store.setupState()
            }
            switch state {
            case .unconfigured, .cleared(.reset): return .missing
            case .cleared(.invalidated): return .invalidated
            case .automatic, .manual: return .provisioned
            }
        }
    }

    public func save(rawValue: String) async throws {
        try Task.checkCancellation()
        guard let token = DeviceAuthorizationToken(rawValue: rawValue) else {
            throw DeviceAuthorizationControllerError.invalidToken
        }
        try await withStore { try await store.save(token) }
    }

    public func reset() async throws {
        try await withStore { try await store.clearAuthorization(.reset) }
    }

    public func invalidate() async throws {
        try await withStore { try await store.clearAuthorization(.invalidated) }
    }

    private func withStore<T>(_ operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        do {
            let result = try await operation()
            try Task.checkCancellation()
            return result
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw DeviceAuthorizationControllerError.storageFailure
        }
    }
}
