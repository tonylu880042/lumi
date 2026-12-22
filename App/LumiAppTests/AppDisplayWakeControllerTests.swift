import SwiftUI
import Testing
import UIKit
@testable import LumiApp

@Suite("App display wake controller")
struct AppDisplayWakeControllerTests {
    @Test("Active scene keeps the display awake")
    @MainActor
    func activeSceneDisablesIdleTimer() {
        let recorder = IdleTimerSettingRecorder()
        let controller = AppDisplayWakeController(
            setIdleTimerDisabled: recorder.record
        )

        controller.scenePhaseChanged(to: .active)

        #expect(recorder.values == [true])
    }

    @Test("Temporarily inactive foreground scene keeps the display awake")
    @MainActor
    func inactiveSceneDisablesIdleTimer() {
        let recorder = IdleTimerSettingRecorder()
        let controller = AppDisplayWakeController(
            setIdleTimerDisabled: recorder.record
        )

        controller.scenePhaseChanged(to: .inactive)

        #expect(recorder.values == [true])
    }

    @Test("Background scene restores the system idle timer")
    @MainActor
    func backgroundSceneEnablesIdleTimer() {
        let recorder = IdleTimerSettingRecorder()
        let controller = AppDisplayWakeController(
            setIdleTimerDisabled: recorder.record
        )

        controller.scenePhaseChanged(to: .background)

        #expect(recorder.values == [false])
    }

    @Test("Removing the App root restores the system idle timer")
    @MainActor
    func rootDisappearanceEnablesIdleTimer() {
        let recorder = IdleTimerSettingRecorder()
        let controller = AppDisplayWakeController(
            setIdleTimerDisabled: recorder.record
        )

        controller.scenePhaseChanged(to: .active)
        controller.rootDisappeared()

        #expect(recorder.values == [true, false])
    }
}

@Suite("App background shutdown protection")
struct AppBackgroundExecutionTests {
    @Test("the background task ends once after the shutdown finishes")
    @MainActor
    func endsAfterWork() async {
        let recorder = BackgroundTaskRecorder()
        await recorder.execution().protect(Task {}).value

        #expect(recorder.begun == 1)
        #expect(recorder.ended == [recorder.identifier])
    }

    @Test("expiration ends the task exactly once even when the work finishes later")
    @MainActor
    func expirationEndsOnce() async {
        let recorder = BackgroundTaskRecorder()
        let gate = AsyncStream<Void>.makeStream()
        let protected = recorder.execution().protect(Task {
            for await _ in gate.stream {}
        })

        recorder.expiration?()
        #expect(recorder.ended == [recorder.identifier])

        gate.continuation.finish()
        await protected.value
        #expect(recorder.ended == [recorder.identifier])
    }
}

@MainActor
private final class BackgroundTaskRecorder {
    let identifier = UIBackgroundTaskIdentifier(rawValue: 7)
    private(set) var begun = 0
    private(set) var ended: [UIBackgroundTaskIdentifier] = []
    private(set) var expiration: (@MainActor () -> Void)?

    func execution() -> AppBackgroundExecution {
        AppBackgroundExecution(
            begin: { [self] expiration in
                begun += 1
                self.expiration = expiration
                return identifier
            },
            end: { [self] in ended.append($0) }
        )
    }
}

@MainActor
private final class IdleTimerSettingRecorder {
    private(set) var values: [Bool] = []

    func record(_ value: Bool) {
        values.append(value)
    }
}
