import SwiftUI
import UIKit

/// Keeps Lumi's display awake while its scene remains in the foreground.
///
/// Sources:
/// - https://developer.apple.com/documentation/uikit/uiapplication/isidletimerdisabled
/// - https://developer.apple.com/documentation/swiftui/scenephase
@MainActor
struct AppDisplayWakeController {
    typealias IdleTimerSetter = @MainActor (Bool) -> Void

    private let setIdleTimerDisabled: IdleTimerSetter

    init(setIdleTimerDisabled: @escaping IdleTimerSetter) {
        self.setIdleTimerDisabled = setIdleTimerDisabled
    }

    func scenePhaseChanged(to scenePhase: ScenePhase) {
        setIdleTimerDisabled(scenePhase != .background)
    }

    func rootDisappeared() {
        setIdleTimerDisabled(false)
    }
}

@MainActor
struct AppDisplayWakeModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    private let controller: AppDisplayWakeController

    init() {
        controller = AppDisplayWakeController { isDisabled in
            UIApplication.shared.isIdleTimerDisabled = isDisabled
        }
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                controller.scenePhaseChanged(to: scenePhase)
            }
            .onChange(of: scenePhase) { _, newPhase in
                controller.scenePhaseChanged(to: newPhase)
            }
            .onDisappear {
                controller.rootDisappeared()
            }
    }
}

/// Holds a UIKit background task open while Lumi shuts its session down, so the
/// audio unit and camera really stop before iOS suspends the process.
@MainActor
struct AppBackgroundExecution {
    typealias Begin = @MainActor (
        _ expiration: @escaping @MainActor () -> Void
    ) -> UIBackgroundTaskIdentifier
    typealias End = @MainActor (UIBackgroundTaskIdentifier) -> Void

    private let begin: Begin
    private let end: End

    init(begin: @escaping Begin, end: @escaping End) {
        self.begin = begin
        self.end = end
    }

    static let uiKit = AppBackgroundExecution(
        begin: { expiration in
            UIApplication.shared.beginBackgroundTask(withName: "lumi-session-shutdown") {
                MainActor.assumeIsolated { expiration() }
            }
        },
        end: { UIApplication.shared.endBackgroundTask($0) }
    )

    /// Ends the background task exactly once: after `work`, or on expiration.
    @discardableResult
    func protect(_ work: Task<Void, Never>) -> Task<Void, Never> {
        var identifier = UIBackgroundTaskIdentifier.invalid
        let end = end
        let finish: @MainActor () -> Void = {
            guard identifier != .invalid else { return }
            end(identifier)
            identifier = .invalid
        }
        identifier = begin(finish)
        return Task {
            await work.value
            finish()
        }
    }
}
