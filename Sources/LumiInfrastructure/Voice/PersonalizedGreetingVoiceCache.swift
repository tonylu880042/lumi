import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LumiApplication
import LumiDomain
import OSLog

/// Closed template variants synthesized via the Lumi Broker Gemini TTS endpoint
/// (`voice=Leda`, `gemini-3.8-flash-tts`) so personalized greetings match the
/// exact timbre of bundled Leda recordings.
public enum PersonalizedGreetingTTSKind: Equatable, Hashable, Sendable {
    case arrivalPrefix(spokenLabel: String)
    case midVisitPrefix(spokenLabel: String)
    case departurePrefix(spokenLabel: String)
    case arrivalSuffix(count: Int, variant: Int = 0)
    case departureSuffix(count: Int, variant: Int = 0)
    case trialDayWelcome
    case measurementWeekSuffix
    case coachReminderCue
    case calendarAnnouncement(text: String)
}

public enum PersonalizedGreetingTTSError: Error, Equatable, Sendable {
    case authorizationStorageFailure
    case nonHTTPResponse
    case rateLimited
    case responseFailure
    case invalidAudioPayload
    case transportFailure
}

/// Synthesizes one approved Leda TTS clip as raw 24 kHz mono WAV bytes.
public protocol PersonalizedGreetingTTSSource: Sendable {
    func synthesizeWAV(for kind: PersonalizedGreetingTTSKind) async throws -> Data
}

/// Calls the Curves Lumi Vercel broker (`/api/gemini/tts`) with the device
/// Bearer token to synthesize one approved Leda TTS clip.
public actor VercelGeminiTTSSource: PersonalizedGreetingTTSSource, Sendable {
    private let endpointURL: URL
    private let store: any DeviceAuthorizationStore
    private let dataLoader: any VercelOpenAIRealtimeClientSecretDataLoader

    public static func endpointURL(fromBrokerEndpoint brokerURL: URL) -> URL? {
        guard var components = URLComponents(url: brokerURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty
        else { return nil }
        components.path = "/api/gemini/tts"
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
            dataLoader: GeminiTTSURLSessionDataLoader(session: session)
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

    public func synthesizeWAV(for kind: PersonalizedGreetingTTSKind) async throws -> Data {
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
            throw PersonalizedGreetingTTSError.authorizationStorageFailure
        }

        let bodyObject: [String: Any]
        switch kind {
        case let .arrivalPrefix(spokenLabel):
            bodyObject = ["kind": "arrival_prefix", "spokenLabel": spokenLabel]
        case let .midVisitPrefix(spokenLabel):
            bodyObject = ["kind": "mid_visit_prefix", "spokenLabel": spokenLabel]
        case let .departurePrefix(spokenLabel):
            bodyObject = ["kind": "departure_prefix", "spokenLabel": spokenLabel]
        case let .arrivalSuffix(count, variant):
            bodyObject = ["kind": "arrival_suffix", "count": count, "variant": variant]
        case let .departureSuffix(count, variant):
            bodyObject = ["kind": "departure_suffix", "count": count, "variant": variant]
        case .trialDayWelcome:
            bodyObject = ["kind": "trial_day_welcome"]
        case .measurementWeekSuffix:
            bodyObject = ["kind": "measurement_week_suffix"]
        case .coachReminderCue:
            bodyObject = ["kind": "coach_reminder_cue"]
        case let .calendarAnnouncement(text):
            bodyObject = ["kind": "calendar_announcement", "text": text]
        }

        let bodyData: Data
        do {
            bodyData = try JSONSerialization.data(withJSONObject: bodyObject)
        } catch {
            throw PersonalizedGreetingTTSError.transportFailure
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(deviceToken.rawValue)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/wav", forHTTPHeaderField: "Accept")
        request.httpBody = bodyData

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
            throw PersonalizedGreetingTTSError.transportFailure
        }

        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw PersonalizedGreetingTTSError.nonHTTPResponse
        }
        guard http.statusCode == 200 else {
            switch http.statusCode {
            case 401, 403:
                throw VoiceSessionAuthorizationError.authorizationRequired
            case 429:
                throw PersonalizedGreetingTTSError.rateLimited
            default:
                throw PersonalizedGreetingTTSError.responseFailure
            }
        }
        guard data.count >= 44 else {
            throw PersonalizedGreetingTTSError.invalidAudioPayload
        }
        return data
    }
}

private struct GeminiTTSURLSessionDataLoader:
    VercelOpenAIRealtimeClientSecretDataLoader,
    Sendable
{
    let session: URLSession

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// Local disk cache of loudness-calibrated Leda personalized prefix WAVs and
/// shared weekly suffix WAVs. Lookup is strictly local (0 ms, never blocks on
/// network); misses fall back to bundled full clips and warm in the background.
public actor PersonalizedGreetingVoiceCache: Sendable {
    private static let logger = Logger(
        subsystem: "com.curves.lumi",
        category: "personalized-voice-cache"
    )

    private let directoryURL: URL
    private let ttsSource: any PersonalizedGreetingTTSSource
    private var inFlightTasks: [String: Task<Void, Never>] = [:]
    private var lastSuffixVariantByKey: [String: Int] = [:]
    private var preparedDirectories = false

    public static func variantCount(forWeeklyCount count: Int) -> Int {
        (4 ... 6).contains(count) ? 2 : 1
    }

    public init(
        directoryURL: URL,
        ttsSource: any PersonalizedGreetingTTSSource
    ) {
        self.directoryURL = directoryURL
        self.ttsSource = ttsSource
    }

    public struct CachedGreetingPlaybackPlan: Equatable, Sendable {
        public let urls: [URL]
        public let playedCalendarDirectives: Set<CalendarDirectivePlaybackKind>

        public init(
            urls: [URL],
            playedCalendarDirectives: Set<CalendarDirectivePlaybackKind>
        ) {
            self.urls = urls
            self.playedCalendarDirectives = playedCalendarDirectives
        }
    }

    /// Returns a 0 ms local playback sequence when all required clips are already
    /// cached on disk, or `nil` on cache miss so playback immediately uses the
    /// bundled full clip without waiting on network.
    public func cachedPlaybackSequence(
        for opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives: VoiceCalendarDirectives = .none
    ) -> [URL]? {
        cachedPlaybackPlan(
            for: opening,
            spokenLabel: spokenLabel,
            calendarDirectives: calendarDirectives
        )?.urls
    }

    /// Returns both the 0 ms local playback clip sequence and the exact subset
    /// of calendar directives whose clips were actually found on disk.
    public func cachedPlaybackPlan(
        for opening: RecordedGreetingOpening,
        spokenLabel: String?,
        calendarDirectives: VoiceCalendarDirectives = .none,
        warmMissingVariants: Bool = true
    ) -> CachedGreetingPlaybackPlan? {
        if calendarDirectives.isSilentMode {
            return nil
        }

        if calendarDirectives.isTrialDay {
            let trialURL = fileURL(for: .trialDayWelcome)
            return FileManager.default.fileExists(atPath: trialURL.path)
                ? CachedGreetingPlaybackPlan(urls: [trialURL], playedCalendarDirectives: [])
                : nil
        }

        if let birthdayMessage = calendarDirectives.birthdayGreetingMessage {
            let announcementURL = fileURL(for: .calendarAnnouncement(text: birthdayMessage))
            guard FileManager.default.fileExists(atPath: announcementURL.path) else {
                return nil
            }
            var birthdaySequence: [URL] = []
            var played: Set<CalendarDirectivePlaybackKind> = [.birthdayGreeting]
            if let label = Self.normalizedLabel(spokenLabel) {
                let prefixURL = fileURL(for: .arrivalPrefix(spokenLabel: label))
                if FileManager.default.fileExists(atPath: prefixURL.path) {
                    birthdaySequence.append(prefixURL)
                }
            }
            birthdaySequence.append(announcementURL)
            appendMemberReminderClipIfCached(
                to: &birthdaySequence,
                played: &played,
                calendarDirectives: calendarDirectives
            )
            return CachedGreetingPlaybackPlan(
                urls: birthdaySequence,
                playedCalendarDirectives: played
            )
        }

        var baseSequence: [URL]?
        if let label = Self.normalizedLabel(spokenLabel) {
            switch opening {
            case let .weeklyArrival(count):
                if (1 ... 7).contains(count) {
                    let prefixURL = fileURL(for: .arrivalPrefix(spokenLabel: label))
                    if FileManager.default.fileExists(atPath: prefixURL.path),
                       let suffixSelection = selectCachedSuffixURL(isDeparture: false, count: count)
                    {
                        if warmMissingVariants, suffixSelection.hasMissingVariants {
                            warmInBackground(spokenLabel: label, weeklyCount: count)
                        }
                        baseSequence = [prefixURL, suffixSelection.url]
                    }
                }

            case let .weeklyMidVisitBuffer(count):
                if (1 ... 7).contains(count) {
                    let prefixURL = fileURL(for: .midVisitPrefix(spokenLabel: label))
                    if FileManager.default.fileExists(atPath: prefixURL.path),
                       let suffixSelection = selectCachedSuffixURL(isDeparture: false, count: count)
                    {
                        if warmMissingVariants, suffixSelection.hasMissingVariants {
                            warmInBackground(spokenLabel: label, weeklyCount: count)
                        }
                        baseSequence = [prefixURL, suffixSelection.url]
                    }
                }

            case let .weeklyDeparture(count):
                if (1 ... 7).contains(count) {
                    let prefixURL = fileURL(for: .departurePrefix(spokenLabel: label))
                    if FileManager.default.fileExists(atPath: prefixURL.path),
                       let suffixSelection = selectCachedSuffixURL(isDeparture: true, count: count)
                    {
                        if warmMissingVariants, suffixSelection.hasMissingVariants {
                            warmInBackground(spokenLabel: label, weeklyCount: count)
                        }
                        baseSequence = [prefixURL, suffixSelection.url]
                    }
                }

            case .standard(.returningMember):
                let prefixURL = fileURL(for: .arrivalPrefix(spokenLabel: label))
                if FileManager.default.fileExists(atPath: prefixURL.path) {
                    baseSequence = [prefixURL]
                }

            case .standard(.visitor), .visitorEnrollInvite:
                baseSequence = nil
            }
        }

        guard var sequence = baseSequence else {
            return nil
        }

        var played: Set<CalendarDirectivePlaybackKind> = []
        switch opening {
        case .weeklyArrival, .standard(.returningMember):
            appendMemberReminderClipIfCached(
                to: &sequence,
                played: &played,
                calendarDirectives: calendarDirectives
            )
        case .weeklyDeparture:
            if calendarDirectives.appendsMeasurementWeekReminder {
                let measurementURL = fileURL(for: .measurementWeekSuffix)
                if FileManager.default.fileExists(atPath: measurementURL.path) {
                    sequence.append(measurementURL)
                    played.insert(.measurementWeek)
                }
            }
            appendMemberReminderClipIfCached(
                to: &sequence,
                played: &played,
                calendarDirectives: calendarDirectives
            )
        case .weeklyMidVisitBuffer, .standard(.visitor), .visitorEnrollInvite:
            break
        }

        return CachedGreetingPlaybackPlan(
            urls: sequence,
            playedCalendarDirectives: played
        )
    }

    private func appendMemberReminderClipIfCached(
        to sequence: inout [URL],
        played: inout Set<CalendarDirectivePlaybackKind>,
        calendarDirectives: VoiceCalendarDirectives
    ) {
        if let reminderText = calendarDirectives.memberReminderMessage {
            let reminderURL = fileURL(for: .calendarAnnouncement(text: reminderText))
            if FileManager.default.fileExists(atPath: reminderURL.path) {
                sequence.append(reminderURL)
                played.insert(.memberReminder)
            }
        } else if calendarDirectives.showsCoachReminderCue {
            let reminderURL = fileURL(for: .coachReminderCue)
            if FileManager.default.fileExists(atPath: reminderURL.path) {
                sequence.append(reminderURL)
                played.insert(.memberReminder)
            }
        }

        if let broadcastText = calendarDirectives.storeBroadcastMessage {
            let broadcastURL = fileURL(for: .calendarAnnouncement(text: broadcastText))
            if FileManager.default.fileExists(atPath: broadcastURL.path) {
                sequence.append(broadcastURL)
                played.insert(.storeBroadcast)
            }
        }
    }

    public func cachedURL(for kind: PersonalizedGreetingTTSKind) -> URL? {
        let candidate = fileURL(for: kind)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Returns the cached WAV URL if present, otherwise synthesizes, calibrates,
    /// and caches it locally (used for short dynamic L2 replies).
    public func cachedOrSynthesizedURL(for kind: PersonalizedGreetingTTSKind) async -> URL? {
        prepareDirectoriesIfNeeded()
        if let existing = cachedURL(for: kind) {
            return existing
        }
        await synthesizeAndCacheIfMissing(kind)
        return cachedURL(for: kind)
    }

    /// Stores short dynamic L2 replies separately from calendar announcements
    /// with a 7-day TTL and 100-file cap so disk usage stays bounded.
    public func cachedOrSynthesizedDynamicReplyURL(
        for text: String,
        maxAge: TimeInterval = 7 * 24 * 60 * 60,
        maxFileCount: Int = 100
    ) async -> URL? {
        prepareDirectoriesIfNeeded()
        let dynamicDir = directoryURL.appendingPathComponent("dynamic_replies", isDirectory: true)
        let destination = dynamicDir.appendingPathComponent("reply-\(Self.sha256Hex(text)).wav")
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            let cutoff = Date().addingTimeInterval(-maxAge)
            let modified = (try? destination.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if modified >= cutoff {
                return destination
            }
            try? fm.removeItem(at: destination)
        }

        do {
            let rawWAV = try await ttsSource.synthesizeWAV(for: .calendarAnnouncement(text: text))
            let decoded = try RecordedVoicePCMDecoder.decode(data: rawWAV)
            let trimmed = PersonalizedGreetingAudioProcessor.trimSilence(buffer: decoded)
            let normalized = PersonalizedGreetingAudioProcessor.normalizeLoudness(buffer: trimmed)
            let calibrated = PersonalizedGreetingAudioProcessor.encodeWAV(buffer: normalized)
            try calibrated.write(to: destination, options: .atomic)
            pruneDynamicReplies(in: dynamicDir, maxAge: maxAge, maxFileCount: maxFileCount)
            return destination
        } catch {
            return nil
        }
    }

    private func pruneDynamicReplies(
        in directory: URL,
        maxAge: TimeInterval,
        maxFileCount: Int
    ) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-maxAge)
        var surviving: [(url: URL, modifiedAt: Date)] = []
        for url in urls {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff {
                try? fm.removeItem(at: url)
            } else {
                surviving.append((url, modified))
            }
        }
        guard surviving.count > maxFileCount else { return }
        surviving.sort { $0.modifiedAt < $1.modifiedAt }
        for item in surviving.prefix(surviving.count - maxFileCount) {
            try? fm.removeItem(at: item.url)
        }
    }

    /// Ensures the offline synthesized two-tone chime WAV exists on disk.
    public func ensureCoachNotifyChimeURL() -> URL? {
        prepareDirectoriesIfNeeded()
        let url = directoryURL
            .appendingPathComponent("calendar", isDirectory: true)
            .appendingPathComponent("coach-notify-chime.wav")
        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        let wavData = PersonalizedGreetingAudioProcessor.generateCoachNotifyChimeWAV()
        do {
            try wavData.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Pre-synthesizes Leda audio clips for upcoming 7-day calendar tasks so
    /// broadcasts, birthday greetings, measurement week, trial day, and coach
    /// reminders all play at 0 ms offline.
    public func warmCalendarAudio(tasks: [StoreCalendarTask]) async {
        prepareDirectoriesIfNeeded()
        var targets: [PersonalizedGreetingTTSKind] = []
        var seen = Set<PersonalizedGreetingTTSKind>()

        func enqueue(_ kind: PersonalizedGreetingTTSKind) {
            if seen.insert(kind).inserted {
                targets.append(kind)
            }
        }

        for task in tasks {
            switch task.tag {
            case .trialDay:
                enqueue(.trialDayWelcome)
            case .measurementWeek:
                enqueue(.measurementWeekSuffix)
            case .memberReminder:
                if let text = task.sanitizedNotes, !text.isEmpty {
                    enqueue(.calendarAnnouncement(text: text))
                } else {
                    enqueue(.coachReminderCue)
                }
            case .broadcast, .birthdayGreeting:
                if let text = task.sanitizedNotes, !text.isEmpty {
                    enqueue(.calendarAnnouncement(text: text))
                }
            case .silentMode:
                break
            }
        }

        for kind in targets {
            if Task.isCancelled { return }
            await synthesizeAndCacheIfMissing(kind)
        }
    }

    /// Fire-and-forget background warmup for an enrolled member's personalized
    /// Leda prefixes and optional weekly suffix clips.
    public func warmInBackground(spokenLabel: String, weeklyCount: Int?) {
        Task(priority: .utility) { [weak self] in
            await self?.warm(spokenLabel: spokenLabel, weeklyCount: weeklyCount)
        }
    }

    /// Fire-and-forget background warmup triggered on a returning-member cache miss.
    public func warmInBackground(for opening: RecordedGreetingOpening, spokenLabel: String?) {
        guard let label = Self.normalizedLabel(spokenLabel) else { return }
        let count: Int?
        switch opening {
        case let .weeklyArrival(value),
             let .weeklyMidVisitBuffer(value),
             let .weeklyDeparture(value):
            count = (1 ... 7).contains(value) ? value : nil
        case .standard(.returningMember):
            count = nil
        case .standard(.visitor), .visitorEnrollInvite:
            return
        }
        warmInBackground(spokenLabel: label, weeklyCount: count)
    }

    /// Sequentially synthesizes, trims, loudness-calibrates, and caches any
    /// missing Leda clips for the given spoken label and optional weekly count.
    public func warm(spokenLabel: String, weeklyCount: Int?) async {
        guard let label = Self.normalizedLabel(spokenLabel) else { return }
        prepareDirectoriesIfNeeded()

        var targets: [PersonalizedGreetingTTSKind] = [
            .arrivalPrefix(spokenLabel: label),
            .midVisitPrefix(spokenLabel: label),
            .departurePrefix(spokenLabel: label),
        ]
        if let weeklyCount, (1 ... 7).contains(weeklyCount) {
            let variants = Self.variantCount(forWeeklyCount: weeklyCount)
            for variant in 0 ..< variants {
                targets.append(.arrivalSuffix(count: weeklyCount, variant: variant))
                targets.append(.departureSuffix(count: weeklyCount, variant: variant))
            }
        }

        for kind in targets {
            if Task.isCancelled { return }
            await synthesizeAndCacheIfMissing(kind)
        }
    }

    private func selectCachedSuffixURL(
        isDeparture: Bool,
        count: Int
    ) -> (url: URL, hasMissingVariants: Bool)? {
        let totalVariants = Self.variantCount(forWeeklyCount: count)
        var available: [(variant: Int, url: URL)] = []
        for variant in 0 ..< totalVariants {
            let kind: PersonalizedGreetingTTSKind = isDeparture
                ? .departureSuffix(count: count, variant: variant)
                : .arrivalSuffix(count: count, variant: variant)
            let candidate = fileURL(for: kind)
            if FileManager.default.fileExists(atPath: candidate.path) {
                available.append((variant, candidate))
            }
        }
        guard !available.isEmpty else { return nil }

        let poolKey = "\(isDeparture ? "departure" : "arrival")-\(count)"
        let chosen: (variant: Int, url: URL)
        if available.count > 1, let lastVariant = lastSuffixVariantByKey[poolKey] {
            chosen = available.first(where: { $0.variant != lastVariant }) ?? available[0]
        } else {
            chosen = available[0]
        }
        lastSuffixVariantByKey[poolKey] = chosen.variant
        return (chosen.url, available.count < totalVariants)
    }

    private func synthesizeAndCacheIfMissing(_ kind: PersonalizedGreetingTTSKind) async {
        let destination = fileURL(for: kind)
        if FileManager.default.fileExists(atPath: destination.path) {
            return
        }

        let key = cacheKey(for: kind)
        if let existingTask = inFlightTasks[key] {
            await existingTask.value
            return
        }

        let source = ttsSource
        let task = Task<Void, Never> {
            do {
                let rawWAV = try await source.synthesizeWAV(for: kind)
                let decoded = try RecordedVoicePCMDecoder.decode(data: rawWAV)
                let trimmed = PersonalizedGreetingAudioProcessor.trimSilence(buffer: decoded)
                let normalized = PersonalizedGreetingAudioProcessor.normalizeLoudness(buffer: trimmed)
                let calibratedWAV = PersonalizedGreetingAudioProcessor.encodeWAV(buffer: normalized)
                try calibratedWAV.write(to: destination, options: .atomic)
                Self.logger.notice(
                    "personalized_voice_cached kind=\(Self.diagnosticKindLabel(kind), privacy: .public)"
                )
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error(
                    "personalized_voice_warm_failed kind=\(Self.diagnosticKindLabel(kind), privacy: .public)"
                )
            }
        }
        inFlightTasks[key] = task
        await task.value
        inFlightTasks.removeValue(forKey: key)
    }

    private func prepareDirectoriesIfNeeded() {
        guard !preparedDirectories else { return }
        let fm = FileManager.default
        let prefixesDir = directoryURL.appendingPathComponent("prefixes", isDirectory: true)
        let suffixesDir = directoryURL.appendingPathComponent("suffixes", isDirectory: true)
        let calendarDir = directoryURL.appendingPathComponent("calendar", isDirectory: true)
        let dynamicDir = directoryURL.appendingPathComponent("dynamic_replies", isDirectory: true)
        try? fm.createDirectory(at: prefixesDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: suffixesDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: calendarDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: dynamicDir, withIntermediateDirectories: true)

        var mutableURL = directoryURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
        preparedDirectories = true
    }

    private func fileURL(for kind: PersonalizedGreetingTTSKind) -> URL {
        switch kind {
        case let .arrivalPrefix(label):
            directoryURL
                .appendingPathComponent("prefixes", isDirectory: true)
                .appendingPathComponent("arrival-\(Self.sha256Hex(label)).wav")
        case let .midVisitPrefix(label):
            directoryURL
                .appendingPathComponent("prefixes", isDirectory: true)
                .appendingPathComponent("midvisit-\(Self.sha256Hex(label)).wav")
        case let .departurePrefix(label):
            directoryURL
                .appendingPathComponent("prefixes", isDirectory: true)
                .appendingPathComponent("departure-\(Self.sha256Hex(label)).wav")
        case let .arrivalSuffix(count, variant):
            directoryURL
                .appendingPathComponent("suffixes", isDirectory: true)
                .appendingPathComponent(
                    Self.variantCount(forWeeklyCount: count) > 1
                        ? "weekly-arrival-suffix-\(count)-v2-\(variant).wav"
                        : "weekly-arrival-suffix-\(count).wav"
                )
        case let .departureSuffix(count, variant):
            directoryURL
                .appendingPathComponent("suffixes", isDirectory: true)
                .appendingPathComponent(
                    Self.variantCount(forWeeklyCount: count) > 1
                        ? "weekly-departure-suffix-\(count)-v2-\(variant).wav"
                        : "weekly-departure-suffix-\(count).wav"
                )
        case .trialDayWelcome:
            directoryURL
                .appendingPathComponent("calendar", isDirectory: true)
                .appendingPathComponent("trial-day-welcome.wav")
        case .measurementWeekSuffix:
            directoryURL
                .appendingPathComponent("calendar", isDirectory: true)
                .appendingPathComponent("measurement-week-suffix.wav")
        case .coachReminderCue:
            directoryURL
                .appendingPathComponent("calendar", isDirectory: true)
                .appendingPathComponent("coach-reminder-cue.wav")
        case let .calendarAnnouncement(text):
            directoryURL
                .appendingPathComponent("calendar", isDirectory: true)
                .appendingPathComponent("announcement-\(Self.sha256Hex(text)).wav")
        }
    }

    private func cacheKey(for kind: PersonalizedGreetingTTSKind) -> String {
        switch kind {
        case let .arrivalPrefix(label): "arrival-prefix-\(Self.sha256Hex(label))"
        case let .midVisitPrefix(label): "midvisit-prefix-\(Self.sha256Hex(label))"
        case let .departurePrefix(label): "departure-prefix-\(Self.sha256Hex(label))"
        case let .arrivalSuffix(count, variant): "arrival-suffix-\(count)-v2-\(variant)"
        case let .departureSuffix(count, variant): "departure-suffix-\(count)-v2-\(variant)"
        case .trialDayWelcome: "calendar-trial-day-welcome"
        case .measurementWeekSuffix: "calendar-measurement-week-suffix"
        case .coachReminderCue: "calendar-coach-reminder-cue"
        case let .calendarAnnouncement(text): "calendar-announcement-\(Self.sha256Hex(text))"
        }
    }

    private static func normalizedLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.count <= 24
        else { return nil }
        return trimmed
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func diagnosticKindLabel(_ kind: PersonalizedGreetingTTSKind) -> String {
        switch kind {
        case .arrivalPrefix: "arrival_prefix"
        case .midVisitPrefix: "mid_visit_prefix"
        case .departurePrefix: "departure_prefix"
        case let .arrivalSuffix(count, variant): "arrival_suffix_\(count)_v\(variant)"
        case let .departureSuffix(count, variant): "departure_suffix_\(count)_v\(variant)"
        case .trialDayWelcome: "trial_day_welcome"
        case .measurementWeekSuffix: "measurement_week_suffix"
        case .coachReminderCue: "coach_reminder_cue"
        case .calendarAnnouncement: "calendar_announcement"
        }
    }
}

/// Bridges `StoreCalendarBroadcastPlayer` to the shared `Leda` voice cache and
/// `RecordedVoicePlayback` pipeline for calendar clip pre-warming and offline chimes.
public actor CalendarLedaBroadcastPlayer: StoreCalendarBroadcastPlayer, Sendable {
    private let cache: PersonalizedGreetingVoiceCache
    private let playback: RecordedVoicePlayback

    public init(
        cache: PersonalizedGreetingVoiceCache,
        playback: RecordedVoicePlayback
    ) {
        self.cache = cache
        self.playback = playback
    }

    public func warmCalendarAudio(tasks: [StoreCalendarTask]) async {
        await cache.warmCalendarAudio(tasks: tasks)
    }

    public func playCoachNotifyChime() async {
        guard let url = await cache.ensureCoachNotifyChimeURL() else { return }
        try? await playback.playSequence(urls: [url])
    }
}
