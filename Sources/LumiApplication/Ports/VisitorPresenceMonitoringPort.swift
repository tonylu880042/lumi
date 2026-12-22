/// Stable failure for the automatic visitor-presence boundary.
///
/// Camera, Vision, timing, and frame diagnostics remain inside Infrastructure.
public enum VisitorPresenceMonitoringError:
    Error,
    Equatable,
    Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible,
    CustomReflectable
{
    case failed
    case stalled
    /// Camera access is denied or restricted; only an operator can fix it.
    case cameraPermissionDenied

    public var description: String {
        "Visitor presence monitoring failed."
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .enum)
    }
}

/// Privacy-safe visual guidance emitted while waiting for an unoccluded visitor.
/// Carries no images, model scores, or identity information.
public enum VisitorPresenceGuidance: Equatable, Sendable {
    case none
    case unmaskToRecognize
}

/// Provider-neutral presence boundary for Lumi's continuous welcome loop.
///
/// `waitForVisitor` completes only after Infrastructure observes one usable
/// face. `waitForDeparture` completes after the configured continuous absence
/// period or, when `allowsPersonChangeDetection` permits it, after
/// Infrastructure confirms a different visitor is present. Neither operation
/// exposes frames, embeddings, scores, or identity.
public protocol VisitorPresenceMonitoringPort: Sendable {
    func waitForVisitor() async throws
    func waitForVisitor(
        onGuidanceChange: @escaping @Sendable (VisitorPresenceGuidance) async -> Void
    ) async throws
    func waitForDeparture() async throws
    func waitForDeparture(
        allowsPersonChangeDetection: @escaping @Sendable () async -> Bool
    ) async throws
    /// `onFramesFlowing` is called once, after the first successful camera
    /// probe of this wait. It is the only proof that a faulted camera works
    /// again while nobody arrives or leaves.
    func waitForVisitor(
        onGuidanceChange: @escaping @Sendable (VisitorPresenceGuidance) async -> Void,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws
    func waitForDeparture(
        allowsPersonChangeDetection: @escaping @Sendable () async -> Bool,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws
    func stop() async
}

public extension VisitorPresenceMonitoringPort {
    func waitForVisitor(
        onGuidanceChange: @escaping @Sendable (VisitorPresenceGuidance) async -> Void
    ) async throws {
        _ = onGuidanceChange
        try await waitForVisitor()
    }

    func waitForDeparture(
        allowsPersonChangeDetection: @escaping @Sendable () async -> Bool
    ) async throws {
        _ = allowsPersonChangeDetection
        try await waitForDeparture()
    }

    func waitForVisitor(
        onGuidanceChange: @escaping @Sendable (VisitorPresenceGuidance) async -> Void,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws {
        _ = onFramesFlowing
        try await waitForVisitor(onGuidanceChange: onGuidanceChange)
    }

    func waitForDeparture(
        allowsPersonChangeDetection: @escaping @Sendable () async -> Bool,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws {
        _ = onFramesFlowing
        try await waitForDeparture(
            allowsPersonChangeDetection: allowsPersonChangeDetection
        )
    }
}
