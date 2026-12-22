import LumiApplication
import Observation
import Testing
@testable import LumiPresentation

@Suite("Device setup model", .serialized)
@MainActor
struct DeviceSetupModelTests {
    private let validToken = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY"
    private let marker = "storage-marker-must-not-escape"

    @Test("first load maps a missing token to setup without displaying a stored value")
    func firstLoadMissingTokenShowsSetup() async throws {
        let store = RecordingDeviceAuthorizationStore()
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))

        #expect(model.state == .loading)
        #expect(model.tokenInput.isEmpty)

        await model.load()

        #expect(model.state == .setup(message: nil))
        #expect(model.tokenInput.isEmpty)
    }

    @Test("first load maps a provisioned token to ready without reading it into the field")
    func firstLoadProvisionedTokenShowsReady() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore(token: token)
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))

        await model.load()

        #expect(model.state == .ready)
        #expect(model.tokenInput.isEmpty)
    }

    @Test("first load auto-provisions default token on empty store and enters ready directly")
    func firstLoadWithDefaultTokenEntersReadyDirectly() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore()
        let model = DeviceSetupModel(
            controller: DeviceAuthorizationController(store: store, defaultToken: token)
        )

        await model.load()

        #expect(model.state == .ready)
        #expect(model.tokenInput.isEmpty)
        #expect(await store.storedToken == token)
    }

    @Test("reset survives relaunch and a manual replacement survives a changed Preview default")
    func resetAndManualReplacementSurviveRelaunch() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let other = try #require(DeviceAuthorizationToken(rawValue: String(repeating: "A", count: 43)))
        let store = RecordingDeviceAuthorizationStore()
        func launch(_ seed: DeviceAuthorizationToken) async -> DeviceSetupModel {
            let model = DeviceSetupModel(controller: .init(store: store, defaultToken: seed))
            await model.load()
            return model
        }
        let first = await launch(token)
        #expect(first.state == .ready)
        _ = await launch(other)
        #expect(await store.storedToken == token)
        first.requestReset()
        await first.confirmReset()
        let second = await launch(token)
        #expect(second.state == .setup(message: nil))
        #expect(await store.storedToken == nil)
        await second.savePastedAuthorization(other.rawValue)
        let third = await launch(token)
        #expect(third.state == .ready)
        #expect(await store.storedToken == other)
        #expect(await store.saveCallCount == 2)
    }

    @Test("a rejected credential stays invalid across relaunch until manually replaced")
    func invalidationSurvivesRelaunch() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore()
        let model = DeviceSetupModel(controller: .init(store: store, defaultToken: token))
        await model.load()
        await model.authorizationInvalidated()
        let reopened = DeviceSetupModel(controller: .init(store: store, defaultToken: token))
        await reopened.load()
        #expect(reopened.state == .setup(message: DeviceSetupModel.authorizationInvalidMessage))
        #expect(await store.storedToken == nil)
        reopened.beginReconfiguration()
        await reopened.savePastedAuthorization(String(repeating: "A", count: 43))
        await reopened.load()
        #expect(reopened.state == .ready)
        #expect(await store.storedToken != token)
    }

    @Test("save transitions through saving, reaches ready, and clears transient input")
    func saveTransitionsAndClearsInput() async throws {
        let store = SuspendingDeviceAuthorizationStore()
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()
        model.tokenInput = validToken

        let operation = Task { @MainActor in
            await model.save()
        }

        await store.waitForSaveEntry()
        #expect(model.state == .saving)

        await store.releaseSave()
        await operation.value

        #expect(model.state == .ready)
        #expect(model.tokenInput.isEmpty)
        #expect(await store.savedTokens.count == 1)
    }

    @Test("pasted authorization saves immediately without manual field editing")
    func pastedAuthorizationSavesImmediately() async throws {
        let store = RecordingDeviceAuthorizationStore()
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()

        await model.savePastedAuthorization("  \n\(validToken)\r\n")

        #expect(model.state == .ready)
        #expect(model.tokenInput.isEmpty)
        #expect(await store.saveCallCount == 1)
        #expect(await store.storedToken?.rawValue == validToken)
    }

    @Test("pasted authorization clears its transient value after storage failure")
    func pastedAuthorizationClearsAfterFailure() async throws {
        let store = RecordingDeviceAuthorizationStore()
        await store.setSaveFailure(TestStorageFailure(marker: marker))
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()

        await model.savePastedAuthorization(validToken)

        #expect(model.state == .failure(message: DeviceSetupModel.retryableFailureMessage))
        #expect(model.tokenInput.isEmpty)
    }

    @Test("empty and invalid input remain in setup with generic validation")
    func invalidInputRemainsInSetup() async throws {
        let store = RecordingDeviceAuthorizationStore()
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()

        await model.save()

        #expect(model.state == .setup(message: DeviceSetupModel.invalidInputMessage))
        #expect(await store.saveCallCount == 0)

        model.tokenInput = "not-a-valid-device-token"
        await model.save()

        #expect(model.state == .setup(message: DeviceSetupModel.invalidInputMessage))
        #expect(await store.saveCallCount == 0)
    }

    @Test("storage failure is generic and leaves input available for a retry")
    func saveStorageFailureIsRetryableAndRedacted() async throws {
        let store = RecordingDeviceAuthorizationStore()
        await store.setSaveFailure(TestStorageFailure(marker: marker))
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()
        model.tokenInput = validToken

        await model.save()

        #expect(model.state == .failure(message: DeviceSetupModel.retryableFailureMessage))
        #expect(model.tokenInput == validToken)
        #expect(String(describing: model.state).contains(marker) == false)
    }

    @Test("save cancellation is generic, retryable, and clears transient input")
    func saveCancellationIsRetryableAndClearsInput() async throws {
        let store = RecordingDeviceAuthorizationStore()
        await store.setSaveCancellation()
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()
        model.tokenInput = validToken

        await model.save()

        #expect(model.state == .failure(message: DeviceSetupModel.retryableFailureMessage))
        #expect(model.tokenInput.isEmpty)
    }

    @Test("reset confirmation can be canceled without removing authorization")
    func resetCancellationDoesNotRemoveToken() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore(token: token)
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()

        model.requestReset()
        #expect(model.isResetConfirmationPresented)

        model.cancelReset()

        #expect(model.isResetConfirmationPresented == false)
        #expect(model.state == .ready)
        #expect(await store.removeCallCount == 0)
        #expect(await store.storedToken == token)
    }

    @Test("the settings sheet confirms reset using its own dialog")
    func settingsResetAfterLocalConfirmation() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore(token: token)
        let model = DeviceSetupModel(controller: .init(store: store, defaultToken: token))
        await model.load()
        #expect(!model.isResetConfirmationPresented)
        await model.confirmReset()
        #expect(await store.removeCallCount == 1)
        await model.load()
        #expect(model.state == .setup(message: nil))
    }

    @Test("confirmed reset removes only the injected environment store and returns setup")
    func confirmedResetUsesOnlyInjectedStore() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let injectedStore = RecordingDeviceAuthorizationStore(token: token)
        let untouchedStore = RecordingDeviceAuthorizationStore(token: token)
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: injectedStore))
        await model.load()
        model.requestReset()

        await model.confirmReset()

        #expect(model.isResetConfirmationPresented == false)
        #expect(model.state == .setup(message: nil))
        #expect(model.tokenInput.isEmpty)
        #expect(await injectedStore.removeCallCount == 1)
        #expect(await injectedStore.storedToken == nil)
        #expect(await untouchedStore.removeCallCount == 0)
        #expect(await untouchedStore.storedToken == token)
    }

    @Test("reset cancellation is generic, retryable, dismisses confirmation, and clears input")
    func resetCancellationIsRetryableAndClearsInput() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore(token: token)
        await store.setRemoveCancellation()
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()
        model.tokenInput = validToken
        model.requestReset()

        await model.confirmReset()

        #expect(model.state == .failure(message: DeviceSetupModel.retryableFailureMessage))
        #expect(model.isResetConfirmationPresented == false)
        #expect(model.tokenInput.isEmpty)
    }

    @Test("reset storage failure is generic and retryable")
    func resetStorageFailureIsRetryableAndRedacted() async throws {
        let store = RecordingDeviceAuthorizationStore()
        await store.setRemoveFailure(TestStorageFailure(marker: marker))
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        // Seed the active environment so reset is available from the ready state.
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        await store.setStoredToken(token)
        await model.load()
        model.requestReset()

        await model.confirmReset()

        #expect(model.state == .failure(message: DeviceSetupModel.retryableFailureMessage))
        #expect(model.isResetConfirmationPresented == false)
        #expect(String(describing: model.state).contains(marker) == false)
    }

    @Test("authorization invalidation routes to setup with the exact approved copy")
    func authorizationInvalidationShowsApprovedCopy() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore(token: token)
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()
        model.tokenInput = validToken
        model.requestReset()

        await model.authorizationInvalidated()

        #expect(model.state == .setup(message: DeviceSetupModel.authorizationInvalidMessage))
        #expect(model.tokenInput.isEmpty)
        #expect(model.isResetConfirmationPresented == false)
    }

    @Test("leaving ready during a broker rejection cannot cancel invalidation persistence")
    func invalidationSurvivesSessionTeardown() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore(token: token)
        let model = DeviceSetupModel(controller: .init(store: store, defaultToken: token))
        await model.load()
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await model.authorizationInvalidated()
        }
        await task.value
        #expect(model.state == .setup(message: DeviceSetupModel.authorizationInvalidMessage))
        #expect(await store.storedToken == nil)
    }

    @Test("failed invalidation never falls back to an automatic replacement")
    func invalidationFailureIsRetryable() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore(token: token)
        await store.setRemoveFailure(TestStorageFailure(marker: marker))
        let model = DeviceSetupModel(controller: .init(store: store, defaultToken: token))
        await model.load()
        await model.authorizationInvalidated()
        #expect(model.state == .failure(message: DeviceSetupModel.retryableFailureMessage))
        #expect(await store.saveCallCount == 0)
    }

    @Test("begin reconfiguration clears invalid setup state without touching authorization storage")
    func beginReconfigurationClearsTransientStateWithoutStoreCalls() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore(token: token)
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()

        await model.authorizationInvalidated()
        model.tokenInput = validToken
        model.requestReset()

        let loadCallsBefore = await store.loadCallCount
        let saveCallsBefore = await store.saveCallCount
        let removeCallsBefore = await store.removeCallCount
        #expect(model.state == .setup(message: DeviceSetupModel.authorizationInvalidMessage))
        #expect(model.isResetConfirmationPresented)

        let stateObserver = ObservationRecorder()
        withObservationTracking {
            _ = model.state
        } onChange: {
            stateObserver.record()
        }
        let inputObserver = ObservationRecorder()
        withObservationTracking {
            _ = model.tokenInput
        } onChange: {
            inputObserver.record()
        }
        let resetObserver = ObservationRecorder()
        withObservationTracking {
            _ = model.isResetConfirmationPresented
        } onChange: {
            resetObserver.record()
        }

        model.beginReconfiguration()

        #expect(model.state == .setup(message: nil))
        #expect(model.tokenInput.isEmpty)
        #expect(model.isResetConfirmationPresented == false)
        #expect(await store.loadCallCount == loadCallsBefore)
        #expect(await store.saveCallCount == saveCallsBefore)
        #expect(await store.removeCallCount == removeCallsBefore)
        #expect(stateObserver.count == 1)
        #expect(inputObserver.count == 1)
        #expect(resetObserver.count == 1)
    }

    @Test("begin reconfiguration is a no-op outside authorization-invalid setup")
    func beginReconfigurationOutsideInvalidSetupIsNoOp() async throws {
        let store = RecordingDeviceAuthorizationStore()
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))

        model.beginReconfiguration()

        #expect(model.state == .loading)
        #expect(model.tokenInput.isEmpty)
        #expect(model.isResetConfirmationPresented == false)
        #expect(await store.loadCallCount == 0)
        #expect(await store.saveCallCount == 0)
        #expect(await store.removeCallCount == 0)
    }

    @Test("state, input, and reset confirmation are observable Presentation properties")
    func observablePropertiesNotifyChanges() async throws {
        let token = try #require(DeviceAuthorizationToken(rawValue: validToken))
        let store = RecordingDeviceAuthorizationStore(token: token)
        let model = DeviceSetupModel(controller: DeviceAuthorizationController(store: store))
        await model.load()

        let stateObserver = ObservationRecorder()
        withObservationTracking {
            _ = model.state
        } onChange: {
            stateObserver.record()
        }
        await model.authorizationInvalidated()

        let inputObserver = ObservationRecorder()
        withObservationTracking {
            _ = model.tokenInput
        } onChange: {
            inputObserver.record()
        }
        model.tokenInput = validToken

        await model.authorizationInvalidated()
        let resetObserver = ObservationRecorder()
        withObservationTracking {
            _ = model.isResetConfirmationPresented
        } onChange: {
            resetObserver.record()
        }
        model.requestReset()

        #expect(stateObserver.count == 1)
        #expect(inputObserver.count == 1)
        #expect(resetObserver.count == 1)
    }
}

private actor RecordingDeviceAuthorizationStore: DeviceAuthorizationSetupStore {
    private(set) var storedToken: DeviceAuthorizationToken?
    private(set) var loadCallCount = 0
    private(set) var saveCallCount = 0
    private(set) var removeCallCount = 0

    private var saveFailure: TestStorageFailure?
    private var removeFailure: TestStorageFailure?
    private var saveCancellation = false
    private var removeCancellation = false

    init(token: DeviceAuthorizationToken? = nil) {
        storedToken = token
    }

    private var cleared: DeviceAuthorizationClearReason?

    func setupState() async throws -> DeviceAuthorizationSetupState {
        loadCallCount += 1
        if storedToken != nil { return .manual }
        return cleared.map(DeviceAuthorizationSetupState.cleared) ?? .unconfigured
    }

    func insertDefaultIfAbsent(_ token: DeviceAuthorizationToken) async throws -> Bool {
        guard storedToken == nil, cleared == nil else { return false }
        try await save(token)
        return true
    }

    func save(_ token: DeviceAuthorizationToken) async throws {
        saveCallCount += 1
        if saveCancellation { throw CancellationError() }
        if let saveFailure { throw saveFailure }
        storedToken = token
    }

    func clearAuthorization(_ reason: DeviceAuthorizationClearReason) async throws {
        removeCallCount += 1
        if removeCancellation { throw CancellationError() }
        if let removeFailure { throw removeFailure }
        storedToken = nil
        cleared = reason
    }

    func setSaveFailure(_ failure: TestStorageFailure) {
        saveFailure = failure
    }

    func setSaveCancellation() {
        saveCancellation = true
    }

    func setRemoveFailure(_ failure: TestStorageFailure) {
        removeFailure = failure
    }

    func setRemoveCancellation() {
        removeCancellation = true
    }

    func setStoredToken(_ token: DeviceAuthorizationToken?) {
        storedToken = token
    }
}

private actor SuspendingDeviceAuthorizationStore: DeviceAuthorizationSetupStore {
    private(set) var savedTokens: [DeviceAuthorizationToken] = []
    private let saveEntryStream: AsyncStream<Void>
    private let saveEntryContinuation: AsyncStream<Void>.Continuation
    private let saveReleaseStream: AsyncStream<Void>
    private let saveReleaseContinuation: AsyncStream<Void>.Continuation
    private var savePending = false

    init() {
        let entry = AsyncStream<Void>.makeStream(
            of: Void.self,
            bufferingPolicy: .unbounded
        )
        saveEntryStream = entry.stream
        saveEntryContinuation = entry.continuation

        let release = AsyncStream<Void>.makeStream(
            of: Void.self,
            bufferingPolicy: .unbounded
        )
        saveReleaseStream = release.stream
        saveReleaseContinuation = release.continuation
    }

    func setupState() async throws -> DeviceAuthorizationSetupState { .unconfigured }
    func insertDefaultIfAbsent(_: DeviceAuthorizationToken) async throws -> Bool { false }

    func save(_ token: DeviceAuthorizationToken) async throws {
        savePending = true
        saveEntryContinuation.yield(())
        defer { savePending = false }

        var releaseIterator = saveReleaseStream.makeAsyncIterator()
        guard await releaseIterator.next() != nil else {
            throw CancellationError()
        }
        savedTokens.append(token)
    }

    func clearAuthorization(_: DeviceAuthorizationClearReason) async throws {}

    func waitForSaveEntry() async {
        if savePending { return }
        var entryIterator = saveEntryStream.makeAsyncIterator()
        _ = await entryIterator.next()
    }

    func releaseSave() {
        saveReleaseContinuation.yield(())
    }
}

private struct TestStorageFailure: Error, Sendable {
    let marker: String
}

private final class ObservationRecorder: @unchecked Sendable {
    private(set) var count = 0

    func record() {
        count += 1
    }
}
