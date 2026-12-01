import Foundation
import LumiApplication
import LumiDomain

/// File-backed 7-day offline calendar event cache and selected calendar name
/// store. Stored under an app-private backup-excluded directory so Lumi keeps
/// operating smoothly whenever store Wi-Fi drops.
public actor FileStoreCalendarCacheStore: StoreCalendarCacheStore, Sendable {
    private struct PersistedState: Codable {
        var selectedCalendarTitle: String
        var events: [StoreCalendarEventRecord]
    }

    private let fileURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var preparedDirectory = false

    public init(directoryURL: URL) {
        self.fileURL = directoryURL.appendingPathComponent("events-cache.json")
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public func loadCachedEvents() async -> [StoreCalendarEventRecord] {
        readState()?.events ?? []
    }

    public func saveCachedEvents(_ events: [StoreCalendarEventRecord]) async {
        var state = readState() ?? PersistedState(
            selectedCalendarTitle: StoreCalendarPolicy.defaultCalendarTitle,
            events: []
        )
        state.events = events
        writeState(state)
    }

    public func loadSelectedCalendarTitle() async -> String {
        readState()?.selectedCalendarTitle ?? StoreCalendarPolicy.defaultCalendarTitle
    }

    public func saveSelectedCalendarTitle(_ title: String) async {
        var state = readState() ?? PersistedState(
            selectedCalendarTitle: StoreCalendarPolicy.defaultCalendarTitle,
            events: []
        )
        state.selectedCalendarTitle = title
        writeState(state)
    }

    private func readState() -> PersistedState? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? decoder.decode(PersistedState.self, from: data)
    }

    private func writeState(_ state: PersistedState) {
        prepareDirectoryIfNeeded()
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func prepareDirectoryIfNeeded() {
        guard !preparedDirectory else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        var mutableDir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableDir.setResourceValues(values)
        preparedDirectory = true
    }
}

/// File-backed daily idempotency log so `[廣播]`, `[生日祝賀]`, `[量身週]`,
/// and `[提醒會員]` execute at most once per target per Taipei day.
public actor FileStoreCalendarExecutionLogStore: StoreCalendarExecutionLogStore, Sendable {
    private let fileURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var entries: [String: Date] = [:]
    private var hasLoaded = false
    private var preparedDirectory = false

    public init(directoryURL: URL) {
        self.fileURL = directoryURL.appendingPathComponent("execution-log.json")
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public func hasExecuted(key: String) async -> Bool {
        loadIfNeeded()
        return entries[key] != nil
    }

    public func markExecuted(key: String, at date: Date) async {
        loadIfNeeded()
        entries[key] = date
        persist()
    }

    public func pruneOldEntries(keepingDays: Int, relativeTo now: Date) async {
        loadIfNeeded()
        let cutoff = now.addingTimeInterval(-TimeInterval(max(1, keepingDays) * 86_400))
        let originalCount = entries.count
        entries = entries.filter { $0.value >= cutoff }
        if entries.count != originalCount {
            persist()
        }
    }

    private func loadIfNeeded() {
        guard !hasLoaded else { return }
        hasLoaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? decoder.decode([String: Date].self, from: data)
        else {
            return
        }
        entries = decoded
    }

    private func persist() {
        prepareDirectoryIfNeeded()
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func prepareDirectoryIfNeeded() {
        guard !preparedDirectory else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        var mutableDir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableDir.setResourceValues(values)
        preparedDirectory = true
    }
}
