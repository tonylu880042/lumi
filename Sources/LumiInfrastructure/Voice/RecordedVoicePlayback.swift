import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

/// The owner-approved bundled voice clips shipped with Lumi (welcome, generic
/// returning fallback, goodbye, and weekly arrival/departure counts 1..7).
/// Selection and triggering remain outside this boundary.
public enum RecordedVoiceClip: String, CaseIterable, Equatable, Sendable {
    case welcome01 = "01-welcome"
    case welcome02 = "02-welcome"
    case welcome03 = "03-welcome"
    case visitorEnrollInvite = "visitor-enroll-invite"
    case returning04 = "04-returning"
    case returning05 = "05-returning"
    case returning06 = "06-returning"
    case goodbye07 = "07-goodbye"
    case goodbye08 = "08-goodbye"
    case weeklyArrival1 = "weekly-arrival-1"
    case weeklyArrival2 = "weekly-arrival-2"
    case weeklyArrival3 = "weekly-arrival-3"
    case weeklyArrival4 = "weekly-arrival-4"
    case weeklyArrival5 = "weekly-arrival-5"
    case weeklyArrival6 = "weekly-arrival-6"
    case weeklyArrival7 = "weekly-arrival-7"
    case weeklyDeparture1 = "weekly-departure-1"
    case weeklyDeparture2 = "weekly-departure-2"
    case weeklyDeparture3 = "weekly-departure-3"
    case weeklyDeparture4 = "weekly-departure-4"
    case weeklyDeparture5 = "weekly-departure-5"
    case weeklyDeparture6 = "weekly-departure-6"
    case weeklyDeparture7 = "weekly-departure-7"

    public static func weeklyArrival(count: Int) -> RecordedVoiceClip? {
        switch count {
        case 1: .weeklyArrival1
        case 2: .weeklyArrival2
        case 3: .weeklyArrival3
        case 4: .weeklyArrival4
        case 5: .weeklyArrival5
        case 6: .weeklyArrival6
        case 7: .weeklyArrival7
        default: nil
        }
    }

    public static func weeklyDeparture(count: Int) -> RecordedVoiceClip? {
        switch count {
        case 1: .weeklyDeparture1
        case 2: .weeklyDeparture2
        case 3: .weeklyDeparture3
        case 4: .weeklyDeparture4
        case 5: .weeklyDeparture5
        case 6: .weeklyDeparture6
        case 7: .weeklyDeparture7
        default: nil
        }
    }

    public var resource: RecordedVoiceResource {
        RecordedVoiceResource(name: rawValue)
    }
}

/// A bundled clip reference. Raw audio bytes never cross this boundary.
public struct RecordedVoiceResource: Equatable, Sendable {
    public let name: String
    public let fileExtension: String

    public init(name: String, fileExtension: String = "wav") {
        self.name = name
        self.fileExtension = fileExtension
    }

    public var fileName: String { "\(name).\(fileExtension)" }

    public func url() -> URL? {
        url(in: Bundle.module)
    }

    public func url(in bundle: Bundle) -> URL? {
        bundle.url(forResource: name, withExtension: fileExtension)
    }
}

/// Infrastructure adapter for a concrete voiceprocessing or test player.
/// Returning from `play` means playback completed; cancellation is requested
/// through `stop` by `RecordedVoicePlayback`.
public protocol RecordedVoicePlayer: Sendable {
    func play(_ clip: RecordedVoiceClip, resource: RecordedVoiceResource) async throws
    func playSequence(urls: [URL], pauseMilliseconds: Int) async throws
    func stop() async
}

public extension RecordedVoicePlayer {
    func playSequence(urls: [URL], pauseMilliseconds: Int) async throws {
        throw RecordedVoicePlaybackError.playbackFailed
    }
}

public enum RecordedVoicePlaybackError: Error, Equatable, Sendable {
    case alreadyPlaying
    case invalidResource
    case playbackFailed
}

/// Provider-neutral completion and cancellation boundary for one clip.
public actor RecordedVoicePlayback: Sendable {
    private let player: any RecordedVoicePlayer
    private var activeGeneration: UInt64?
    private var stoppingGeneration: UInt64?
    private var stopTask: Task<Void, Never>?
    private var nextGeneration: UInt64 = 0

    public init(player: any RecordedVoicePlayer) {
        self.player = player
    }

    public func play(_ clip: RecordedVoiceClip) async throws {
        try Task.checkCancellation()
        guard activeGeneration == nil, stoppingGeneration == nil else {
            throw RecordedVoicePlaybackError.alreadyPlaying
        }
        nextGeneration &+= 1
        let generation = nextGeneration
        activeGeneration = generation
        let resource = clip.resource
        let cancellationStop = RecordedVoiceCancellationTask()
        defer {
            if activeGeneration == generation { activeGeneration = nil }
        }
        do {
            try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                try await player.play(clip, resource: resource)
                try Task.checkCancellation()
            }, onCancel: {
                let stopTask = Task { [weak self] in
                    guard let self else { return }
                    await self.cancel(generation: generation)
                }
                Task { await cancellationStop.install(stopTask) }
            })
        } catch is CancellationError {
            if Task.isCancelled { await cancellationStop.wait() }
            throw CancellationError()
        }
    }

    public func playSequence(
        urls: [URL],
        pauseMilliseconds: Int = 180
    ) async throws {
        try Task.checkCancellation()
        guard !urls.isEmpty else {
            throw RecordedVoicePlaybackError.invalidResource
        }
        guard activeGeneration == nil, stoppingGeneration == nil else {
            throw RecordedVoicePlaybackError.alreadyPlaying
        }
        nextGeneration &+= 1
        let generation = nextGeneration
        activeGeneration = generation
        let cancellationStop = RecordedVoiceCancellationTask()
        defer {
            if activeGeneration == generation { activeGeneration = nil }
        }
        do {
            try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                try await player.playSequence(urls: urls, pauseMilliseconds: pauseMilliseconds)
                try Task.checkCancellation()
            }, onCancel: {
                let stopTask = Task { [weak self] in
                    guard let self else { return }
                    await self.cancel(generation: generation)
                }
                Task { await cancellationStop.install(stopTask) }
            })
        } catch is CancellationError {
            if Task.isCancelled { await cancellationStop.wait() }
            throw CancellationError()
        }
    }

    public func cancel() async {
        if let generation = activeGeneration {
            await cancel(generation: generation)
        } else if let stopTask {
            await stopTask.value
        }
    }

    private func cancel(generation: UInt64) async {
        guard activeGeneration == generation else { return }
        if let stopTask, stoppingGeneration == generation {
            await stopTask.value
            return
        }

        stoppingGeneration = generation
        let player = player
        let stopTask = Task { await player.stop() }
        self.stopTask = stopTask
        await stopTask.value
        if stoppingGeneration == generation {
            stoppingGeneration = nil
            self.stopTask = nil
        }
    }
}

private actor RecordedVoiceCancellationTask {
    private var task: Task<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func install(_ task: Task<Void, Never>) {
        self.task = task
        let pendingWaiters = waiters
        waiters.removeAll()
        for waiter in pendingWaiters {
            waiter.resume()
        }
    }

    func wait() async {
        if let task {
            await task.value
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
        if let task {
            await task.value
        }
    }
}

/// A small MainActor-owned playback seam. Concrete drivers report lifecycle
/// completion; session category and route remain owned by the realtime
/// audio-session composition.
enum RecordedVoicePlayerDriverCompletion: Sendable {
    case finished
    case completionFailed
    case decodeFailed
}

@MainActor
protocol RecordedVoicePlayerDriver: AnyObject {
    func start(
        url: URL,
        completion: @escaping (RecordedVoicePlayerDriverCompletion) -> Void
    ) throws
    func startSequence(
        urls: [URL],
        pauseMilliseconds: Int,
        completion: @escaping (RecordedVoicePlayerDriverCompletion) -> Void
    ) throws
    func stop()
}

extension RecordedVoicePlayerDriver {
    func startSequence(
        urls: [URL],
        pauseMilliseconds: Int,
        completion: @escaping (RecordedVoicePlayerDriverCompletion) -> Void
    ) throws {
        guard let first = urls.first else {
            throw RecordedVoicePlaybackError.invalidResource
        }
        try start(url: first, completion: completion)
    }
}

/// Adapter for one bundled clip rendered through the unified
/// `VoiceProcessingAudioPipeline` (or an injected test driver). All mutable
/// playback state is serialized on MainActor; no audio session is changed.
@MainActor
public final class AVFoundationRecordedVoicePlayer: NSObject, RecordedVoicePlayer {
    private let driver: any RecordedVoicePlayerDriver
    private var activeGeneration: UInt64?
    private var nextGeneration: UInt64 = 0
    private var completion: CheckedContinuation<Void, any Error>?

    public convenience override init() {
        self.init(pipeline: VoiceProcessingAudioPipeline())
    }

    public convenience init(pipeline: VoiceProcessingAudioPipeline) {
        self.init(driver: VoiceProcessingRecordedVoiceDriver(pipeline: pipeline))
    }

    init(driver: any RecordedVoicePlayerDriver) {
        self.driver = driver
        super.init()
    }

    public func play(_ clip: RecordedVoiceClip, resource: RecordedVoiceResource) async throws {
        try await play(clip, resource: resource, bundleURLOverride: nil)
    }

    public func playSequence(urls: [URL], pauseMilliseconds: Int) async throws {
        try Task.checkCancellation()
        guard !urls.isEmpty else {
            throw RecordedVoicePlaybackError.invalidResource
        }
        guard activeGeneration == nil else {
            throw RecordedVoicePlaybackError.alreadyPlaying
        }

        nextGeneration &+= 1
        let generation = nextGeneration
        activeGeneration = generation
        defer {
            if activeGeneration == generation {
                activeGeneration = nil
                completion = nil
            }
        }

        do {
            try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    guard activeGeneration == generation, !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    completion = continuation
                    do {
                        try driver.startSequence(
                            urls: urls,
                            pauseMilliseconds: pauseMilliseconds
                        ) { [weak self] result in
                            self?.complete(generation: generation, result: result)
                        }
                    } catch {
                        finish(generation: generation, error: RecordedVoicePlaybackError.playbackFailed)
                    }
                }
                try Task.checkCancellation()
            }, onCancel: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.stop(generation: generation)
                }
            })
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RecordedVoicePlaybackError {
            throw error
        } catch {
            throw RecordedVoicePlaybackError.playbackFailed
        }
    }

    func play(
        _ clip: RecordedVoiceClip,
        resource: RecordedVoiceResource,
        bundleURLOverride: URL?
    ) async throws {
        try Task.checkCancellation()
        guard let url = bundleURLOverride ?? resource.url() else {
            throw RecordedVoicePlaybackError.invalidResource
        }
        guard activeGeneration == nil else {
            throw RecordedVoicePlaybackError.alreadyPlaying
        }

        nextGeneration &+= 1
        let generation = nextGeneration
        activeGeneration = generation
        defer {
            if activeGeneration == generation {
                activeGeneration = nil
                completion = nil
            }
        }

        do {
            try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    guard activeGeneration == generation, !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    completion = continuation
                    do {
                        try driver.start(url: url) { [weak self] result in
                            self?.complete(generation: generation, result: result)
                        }
                    } catch {
                        finish(generation: generation, error: RecordedVoicePlaybackError.playbackFailed)
                    }
                }
                try Task.checkCancellation()
            }, onCancel: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.stop(generation: generation)
                }
            })
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RecordedVoicePlaybackError {
            throw error
        } catch {
            throw RecordedVoicePlaybackError.playbackFailed
        }
    }

    public func stop() async {
        guard let generation = activeGeneration else { return }
        stop(generation: generation)
    }

    private func stop(generation: UInt64) {
        finish(generation: generation, error: CancellationError())
    }

    private func complete(
        generation: UInt64,
        result: RecordedVoicePlayerDriverCompletion
    ) {
        switch result {
        case .finished:
            finish(generation: generation, error: nil)
        case .completionFailed, .decodeFailed:
            finish(generation: generation, error: RecordedVoicePlaybackError.playbackFailed)
        }
    }

    private func finish(generation: UInt64, error: (any Error)?) {
        guard activeGeneration == generation else { return }
        activeGeneration = nil
        let pending = completion
        completion = nil
        if error != nil {
            driver.stop()
        }
        if let error {
            pending?.resume(throwing: error)
        } else {
            pending?.resume(returning: ())
        }
    }
}
