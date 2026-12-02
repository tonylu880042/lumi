import Foundation

/// Supported bracket command tags parsed from a designated store calendar.
public enum StoreCalendarTaskTag: String, CaseIterable, Codable, Hashable, Sendable {
    case silentMode
    case trialDay
    case measurementWeek
    case broadcast
    case birthdayGreeting
    case memberReminder

    /// Priority ordering when displaying active operational mode badges.
    public var modeDisplayPriority: Int {
        switch self {
        case .silentMode: 0
        case .trialDay: 1
        case .measurementWeek: 2
        case .broadcast: 3
        case .birthdayGreeting: 4
        case .memberReminder: 5
        }
    }

    public var isStateOverrideMode: Bool {
        switch self {
        case .silentMode, .trialDay, .measurementWeek:
            true
        case .broadcast, .birthdayGreeting, .memberReminder:
            false
        }
    }
}

/// Provider-neutral snapshot of one calendar event fetched from an external
/// store (e.g., iOS EventKit) or loaded from the local 7-day offline cache.
public struct StoreCalendarEventRecord: Equatable, Hashable, Codable, Sendable {
    public let eventIdentifier: String
    public let externalIdentifier: String?
    public let title: String
    public let notes: String?
    public let startDate: Date
    public let endDate: Date
    public let isAllDay: Bool

    public init(
        eventIdentifier: String,
        externalIdentifier: String? = nil,
        title: String,
        notes: String? = nil,
        startDate: Date,
        endDate: Date,
        isAllDay: Bool
    ) {
        self.eventIdentifier = eventIdentifier
        self.externalIdentifier = externalIdentifier
        self.title = title
        self.notes = notes
        self.startDate = startDate
        self.endDate = endDate
        self.isAllDay = isAllDay
    }
}

/// Validated, privacy-safe Lumi task parsed from a `StoreCalendarEventRecord`.
///
/// Notes for `.memberReminder` are deliberately discarded during parsing so
/// private coach remarks can never be spoken aloud or rendered on the entrance
/// screen.
public struct StoreCalendarTask: Equatable, Hashable, Codable, Sendable, Identifiable {
    public let id: String
    public let eventIdentifier: String
    public let externalIdentifier: String?
    public let tag: StoreCalendarTaskTag
    public let targetNickname: String?
    public let sanitizedNotes: String?
    public let startDate: Date
    public let endDate: Date
    public let isAllDay: Bool

    public init(
        id: String,
        eventIdentifier: String,
        externalIdentifier: String? = nil,
        tag: StoreCalendarTaskTag,
        targetNickname: String? = nil,
        sanitizedNotes: String? = nil,
        startDate: Date,
        endDate: Date,
        isAllDay: Bool
    ) {
        self.id = id
        self.eventIdentifier = eventIdentifier
        self.externalIdentifier = externalIdentifier
        self.tag = tag
        self.targetNickname = targetNickname
        self.sanitizedNotes = sanitizedNotes
        self.startDate = startDate
        self.endDate = endDate
        self.isAllDay = isAllDay
    }
}

/// Deterministic nickname/member-number match outcome against the local enrolled member directory.
public enum StoreCalendarNicknameResolution: Equatable, Sendable {
    case unique(MemberID)
    case ambiguous(count: Int)
    case notFound
}

/// Enrolled member directory entry used by store calendar member matching.
public struct StoreCalendarMemberEntry: Equatable, Hashable, Sendable {
    public let id: MemberID
    public let spokenLabel: String
    public let memberNumber: MemberNumber?

    public init(
        id: MemberID,
        spokenLabel: String,
        memberNumber: MemberNumber? = nil
    ) {
        self.id = id
        self.spokenLabel = spokenLabel
        self.memberNumber = memberNumber
    }
}

/// Active operational mode flags resolved for a point in time.
public struct StoreOperationalModeSnapshot: Equatable, Sendable {
    public let isSilentModeActive: Bool
    public let isTrialDayActive: Bool
    public let isMeasurementWeekActive: Bool
    public let activeModes: [StoreCalendarTaskTag]

    public static let normal = StoreOperationalModeSnapshot(
        isSilentModeActive: false,
        isTrialDayActive: false,
        isMeasurementWeekActive: false,
        activeModes: []
    )

    public init(
        isSilentModeActive: Bool,
        isTrialDayActive: Bool,
        isMeasurementWeekActive: Bool,
        activeModes: [StoreCalendarTaskTag]
    ) {
        self.isSilentModeActive = isSilentModeActive
        self.isTrialDayActive = isTrialDayActive
        self.isMeasurementWeekActive = isMeasurementWeekActive
        self.activeModes = activeModes
    }
}

/// Pure parser turning calendar event records into validated Lumi tasks.
public enum StoreCalendarTagParser {
    public static let maxSpokenNotesLength = 60
    public static let defaultBirthdayMessage =
        "祝妳生日快樂！願妳今年健康又閃亮，今天也開心運動喔！"

    private static let tagKeywordMap: [String: StoreCalendarTaskTag] = [
        "體驗日": .trialDay,
        "量身週": .measurementWeek,
        "暫停語音": .silentMode,
        "廣播": .broadcast,
        "生日祝賀": .birthdayGreeting,
        "提醒會員": .memberReminder,
    ]

    public static func parse(_ record: StoreCalendarEventRecord) -> StoreCalendarTask? {
        guard record.startDate.timeIntervalSince1970.isFinite,
              record.endDate.timeIntervalSince1970.isFinite
        else {
            return nil
        }

        let trimmedTitle = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let extracted = extractLeadingTag(from: trimmedTitle),
              let tag = tagKeywordMap[extracted.keyword]
        else {
            return nil
        }

        let remainder = extracted.remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        let stableID = "\(record.externalIdentifier ?? record.eventIdentifier)#\(Int(record.startDate.timeIntervalSince1970))"

        switch tag {
        case .trialDay, .measurementWeek, .silentMode:
            return StoreCalendarTask(
                id: stableID,
                eventIdentifier: record.eventIdentifier,
                externalIdentifier: record.externalIdentifier,
                tag: tag,
                targetNickname: nil,
                sanitizedNotes: nil,
                startDate: record.startDate,
                endDate: record.endDate,
                isAllDay: record.isAllDay
            )

        case .broadcast:
            guard let spokenText = sanitizeSpokenNotes(
                record.notes,
                maxLength: maxSpokenNotesLength
            ) else {
                return nil
            }
            return StoreCalendarTask(
                id: stableID,
                eventIdentifier: record.eventIdentifier,
                externalIdentifier: record.externalIdentifier,
                tag: .broadcast,
                targetNickname: nil,
                sanitizedNotes: spokenText,
                startDate: record.startDate,
                endDate: record.endDate,
                isAllDay: record.isAllDay
            )

        case .birthdayGreeting:
            let nickname = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !nickname.isEmpty else { return nil }
            let message = sanitizeSpokenNotes(
                record.notes,
                maxLength: maxSpokenNotesLength
            ) ?? defaultBirthdayMessage
            return StoreCalendarTask(
                id: stableID,
                eventIdentifier: record.eventIdentifier,
                externalIdentifier: record.externalIdentifier,
                tag: .birthdayGreeting,
                targetNickname: nickname,
                sanitizedNotes: message,
                startDate: record.startDate,
                endDate: record.endDate,
                isAllDay: record.isAllDay
            )

        case .memberReminder:
            let nickname = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !nickname.isEmpty else { return nil }
            let spokenMessage = sanitizeSpokenNotes(
                record.notes,
                maxLength: maxSpokenNotesLength
            )
            return StoreCalendarTask(
                id: stableID,
                eventIdentifier: record.eventIdentifier,
                externalIdentifier: record.externalIdentifier,
                tag: .memberReminder,
                targetNickname: nickname,
                sanitizedNotes: spokenMessage,
                startDate: record.startDate,
                endDate: record.endDate,
                isAllDay: record.isAllDay
            )
        }
    }

    public static func sanitizeSpokenNotes(
        _ rawNotes: String?,
        maxLength: Int = maxSpokenNotesLength
    ) -> String? {
        guard let rawNotes else { return nil }
        var text = rawNotes

        // Replace common HTML block/line break tags with spaces, then strip tags.
        let breakTags = ["<br>", "<br/>", "<br />", "</p>", "</div>", "</li>"]
        for tag in breakTags {
            text = text.replacingOccurrences(
                of: tag,
                with: " ",
                options: .caseInsensitive
            )
        }
        text = stripHTMLTags(from: text)

        let entities: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }

        // Remove control characters and collapse runs of whitespace.
        let filteredScalars = text.unicodeScalars.map { scalar -> UnicodeScalar in
            if CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.newlines.contains(scalar)
            {
                return UnicodeScalar(32)
            }
            return scalar
        }
        let collapsed = String(String.UnicodeScalarView(filteredScalars))
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > maxLength else { return collapsed }

        let limitIndex = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        let prefix = String(collapsed[..<limitIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? nil : prefix
    }

    public static func normalizedNickname(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedScalars = trimmed.unicodeScalars.map { scalar -> UnicodeScalar in
            // Convert full-width ASCII (U+FF01...U+FF5E) to half-width ASCII (U+0021...U+007E)
            if scalar.value >= 0xFF01, scalar.value <= 0xFF5E,
               let half = UnicodeScalar(scalar.value - 0xFEE0)
            {
                return half
            }
            // Convert ideographic space (U+3000) to regular space
            if scalar.value == 0x3000 {
                return UnicodeScalar(0x20)
            }
            return scalar
        }
        return String(String.UnicodeScalarView(normalizedScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func extractLeadingTag(
        from title: String
    ) -> (keyword: String, remainder: String)? {
        guard let first = title.first else { return nil }
        let closingBracket: Character
        switch first {
        case "[":
            closingBracket = "]"
        case "［":
            closingBracket = "］"
        case "【":
            closingBracket = "】"
        default:
            return nil
        }

        let afterOpen = title.index(after: title.startIndex)
        guard let closeIndex = title[afterOpen...].firstIndex(of: closingBracket) else {
            return nil
        }
        let keyword = title[afterOpen ..< closeIndex]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let afterClose = title.index(after: closeIndex)
        let remainder = String(title[afterClose...])
        return (keyword, remainder)
    }

    private static func stripHTMLTags(from input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        var insideTag = false
        for character in input {
            if character == "<" {
                insideTag = true
                continue
            }
            if character == ">", insideTag {
                insideTag = false
                continue
            }
            if !insideTag {
                result.append(character)
            }
        }
        return result
    }
}

/// Deterministic store calendar window, priority, and deduplication policy
/// operating in `Asia/Taipei` time.
public enum StoreCalendarPolicy {
    public static let defaultCalendarTitle = "Curves_Lumi任務"
    public static let broadcastTriggerWindowSeconds: TimeInterval = 180
    public static let offlineCacheHorizonDays = 7

    public static let taipeiTimeZone: TimeZone = {
        guard let zone = TimeZone(identifier: "Asia/Taipei") else {
            preconditionFailure("Asia/Taipei timezone must be available")
        }
        return zone
    }()

    public static func taipeiCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = taipeiTimeZone
        return calendar
    }

    public static func taipeiDateKey(for date: Date) -> String {
        let calendar = taipeiCalendar()
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func isTaskActive(_ task: StoreCalendarTask, at now: Date) -> Bool {
        guard now.timeIntervalSince1970.isFinite else { return false }
        if task.isAllDay {
            let calendar = taipeiCalendar()
            let startDay = calendar.startOfDay(for: task.startDate)
            let endAnchor = max(task.startDate, task.endDate)
            let endDayStart = calendar.startOfDay(for: endAnchor)
            let exclusiveEnd = calendar.date(byAdding: .day, value: 1, to: endDayStart) ?? endAnchor
            return now >= startDay && now < exclusiveEnd
        }
        return now >= task.startDate && now < task.endDate
    }

    public static func isTaskOnTaipeiDate(_ task: StoreCalendarTask, date: Date) -> Bool {
        let calendar = taipeiCalendar()
        let dayStart = calendar.startOfDay(for: date)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
            return false
        }
        if task.isAllDay {
            let taskStart = calendar.startOfDay(for: task.startDate)
            let endAnchor = max(task.startDate, task.endDate)
            let taskEndExclusive = calendar.date(
                byAdding: .day,
                value: 1,
                to: calendar.startOfDay(for: endAnchor)
            ) ?? dayEnd
            return taskStart < dayEnd && taskEndExclusive > dayStart
        }
        let effectiveEnd = max(task.endDate, task.startDate.addingTimeInterval(1))
        return task.startDate < dayEnd && effectiveEnd > dayStart
    }

    public static func isBroadcastDue(_ task: StoreCalendarTask, at now: Date) -> Bool {
        guard task.tag == .broadcast,
              task.sanitizedNotes != nil,
              now.timeIntervalSince1970.isFinite
        else {
            return false
        }
        let elapsed = now.timeIntervalSince(task.startDate)
        return elapsed >= 0 && elapsed <= broadcastTriggerWindowSeconds
    }

    public static func activeModes(
        from tasks: [StoreCalendarTask],
        at now: Date
    ) -> StoreOperationalModeSnapshot {
        var silent = false
        var trial = false
        var measurement = false

        for task in tasks where task.tag.isStateOverrideMode && isTaskActive(task, at: now) {
            switch task.tag {
            case .silentMode:
                silent = true
            case .trialDay:
                trial = true
            case .measurementWeek:
                measurement = true
            default:
                break
            }
        }

        var modes: [StoreCalendarTaskTag] = []
        if silent { modes.append(.silentMode) }
        if trial { modes.append(.trialDay) }
        if measurement { modes.append(.measurementWeek) }

        return StoreOperationalModeSnapshot(
            isSilentModeActive: silent,
            isTrialDayActive: trial,
            isMeasurementWeekActive: measurement,
            activeModes: modes
        )
    }

    public static func resolveMemberNicknameMatch(
        targetNickname: String,
        directory: [(id: MemberID, spokenLabel: String)]
    ) -> StoreCalendarNicknameResolution {
        let entries = directory.map {
            StoreCalendarMemberEntry(id: $0.id, spokenLabel: $0.spokenLabel, memberNumber: nil)
        }
        return resolveMemberMatch(target: targetNickname, directory: entries)
    }

    /// Resolves a calendar member target against enrolled members.
    ///
    /// Priority:
    /// 1. Explicit `#<memberNumber>` (or full-width `＃<memberNumber>`) token anywhere
    ///    in the target string matches strictly by `memberNumber` (fails closed to
    ///    `.notFound` if no member owns that number).
    /// 2. Direct normalized `memberNumber` match across the entire target string.
    /// 3. Fallback to strict unique `spokenLabel` match.
    public static func resolveMemberMatch(
        target: String,
        directory: [StoreCalendarMemberEntry]
    ) -> StoreCalendarNicknameResolution {
        let normalizedTarget = StoreCalendarTagParser.normalizedNickname(target)
        guard !normalizedTarget.isEmpty else { return .notFound }

        if let explicitNumberKey = extractExplicitMemberNumberKey(from: normalizedTarget) {
            return matchByMemberNumber(key: explicitNumberKey, in: directory)
        }

        let directNumberMatch = matchByMemberNumber(key: normalizedTarget, in: directory)
        if directNumberMatch != .notFound {
            return directNumberMatch
        }

        let nicknameMatches = directory.filter {
            StoreCalendarTagParser.normalizedNickname($0.spokenLabel) == normalizedTarget
        }
        if nicknameMatches.isEmpty {
            return .notFound
        }
        if nicknameMatches.count == 1 {
            return .unique(nicknameMatches[0].id)
        }
        return .ambiguous(count: nicknameMatches.count)
    }

    private static func matchByMemberNumber(
        key: String,
        in directory: [StoreCalendarMemberEntry]
    ) -> StoreCalendarNicknameResolution {
        guard !key.isEmpty else { return .notFound }
        let matches = directory.filter { $0.memberNumber?.normalizedKey == key }
        if matches.isEmpty {
            return .notFound
        }
        if matches.count == 1 {
            return .unique(matches[0].id)
        }
        return .ambiguous(count: matches.count)
    }

    private static func extractExplicitMemberNumberKey(from normalizedTarget: String) -> String? {
        guard let hashIndex = normalizedTarget.firstIndex(of: "#") else {
            return nil
        }
        let afterHash = normalizedTarget.index(after: hashIndex)
        let suffix = normalizedTarget[afterHash...]
        let token = suffix.prefix { character in
            character.isLetter || character.isNumber || character == "-"
        }
        return token.isEmpty ? "" : String(token)
    }

    public static func executionKey(
        for task: StoreCalendarTask,
        targetMemberID: MemberID? = nil,
        at now: Date
    ) -> String {
        let dayKey = taipeiDateKey(for: now)
        switch task.tag {
        case .birthdayGreeting, .memberReminder, .measurementWeek:
            let memberScope = targetMemberID?.rawValue ?? "store"
            return "\(task.tag.rawValue):\(memberScope):\(dayKey)"
        case .broadcast:
            let stableEventKey = task.externalIdentifier ?? task.eventIdentifier
            let startBucket = Int(task.startDate.timeIntervalSince1970)
            let memberScope = targetMemberID?.rawValue ?? "store"
            return "broadcast:\(stableEventKey):\(startBucket):\(memberScope):\(dayKey)"
        case .trialDay, .silentMode:
            return "\(task.tag.rawValue):\(dayKey)"
        }
    }
}
