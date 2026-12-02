import Foundation
import LumiDomain
import Testing

@Suite("Store calendar tag parser and policy")
struct StoreCalendarTaskTests {
    private static let taipei: TimeZone = {
        guard let zone = TimeZone(identifier: "Asia/Taipei") else {
            preconditionFailure("Asia/Taipei timezone must exist")
        }
        return zone
    }()

    private static func taipeiDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 0,
        _ minute: Int = 0,
        _ second: Int = 0
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = taipei
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let date = calendar.date(from: components) else {
            preconditionFailure("Invalid test date")
        }
        return date
    }

    @Test("parses all six supported bracket tags including full-width and Chinese lenticular brackets")
    func parsesAllSupportedTags() {
        let start = Self.taipeiDate(2026, 12, 1, 9, 0)
        let end = Self.taipeiDate(2026, 12, 1, 18, 0)

        let cases: [(String, String?, StoreCalendarTaskTag, String?)] = [
            ("[體驗日] 週六開放參觀", nil, .trialDay, nil),
            ("［量身週］12月量身", nil, .measurementWeek, nil),
            ("[暫停語音] 教練會議中", nil, .silentMode, nil),
            ("[廣播] 整點拉伸", "提醒大家記得補充水分喔！", .broadcast, nil),
            ("[生日祝賀] 小美", "小美生日快樂！祝妳天天健康開心！", .birthdayGreeting, "小美"),
            ("【提醒會員】 Amy ", "是否要參加女神比賽？", .memberReminder, "Amy"),
        ]

        for (index, item) in cases.enumerated() {
            let record = StoreCalendarEventRecord(
                eventIdentifier: "evt-\(index)",
                externalIdentifier: "ext-\(index)",
                title: item.0,
                notes: item.1,
                startDate: start,
                endDate: end,
                isAllDay: false
            )
            let parsed = StoreCalendarTagParser.parse(record)
            #expect(parsed != nil)
            #expect(parsed?.tag == item.2)
            #expect(parsed?.targetNickname == item.3)
        }
    }

    @Test("ignores unrecognized calendar events without a Lumi tag")
    func ignoresRegularCalendarEvents() {
        let record = StoreCalendarEventRecord(
            eventIdentifier: "regular-1",
            externalIdentifier: nil,
            title: "店長例會",
            notes: "討論下月排班",
            startDate: Self.taipeiDate(2026, 12, 1, 10, 0),
            endDate: Self.taipeiDate(2026, 12, 1, 11, 0),
            isAllDay: false
        )
        #expect(StoreCalendarTagParser.parse(record) == nil)
    }

    @Test("strips HTML markup from Google Calendar notes and truncates broadcasts to 60 characters")
    func stripsHTMLAndTruncatesBroadcasts() {
        let longText = "<p>親愛的會員大家好！<br>今天下午三點有免費肌力伸展體驗課，歡迎大家在運動完後到櫃檯報名參加喔，名額有限要搶要快，錯過就要等下個月囉！</p>"
        let record = StoreCalendarEventRecord(
            eventIdentifier: "bcast-1",
            externalIdentifier: "ext-bcast-1",
            title: "[廣播] 體驗課",
            notes: longText,
            startDate: Self.taipeiDate(2026, 12, 1, 14, 0),
            endDate: Self.taipeiDate(2026, 12, 1, 14, 15),
            isAllDay: false
        )

        let parsed = StoreCalendarTagParser.parse(record)
        #expect(parsed != nil)
        let notes = parsed?.sanitizedNotes ?? ""
        #expect(!notes.contains("<p>"))
        #expect(!notes.contains("<br>"))
        #expect(notes.count <= StoreCalendarTagParser.maxSpokenNotesLength)
        #expect(notes.hasPrefix("親愛的會員大家好！"))
    }

    @Test("rejects broadcast events with empty notes and supplies default message for birthday without notes")
    func validatesBroadcastNotesAndBirthdayFallback() {
        let start = Self.taipeiDate(2026, 12, 1, 10, 0)
        let end = Self.taipeiDate(2026, 12, 1, 11, 0)

        let emptyBroadcast = StoreCalendarEventRecord(
            eventIdentifier: "b-empty",
            externalIdentifier: nil,
            title: "[廣播] 空白公告",
            notes: "  <br>  ",
            startDate: start,
            endDate: end,
            isAllDay: false
        )
        #expect(StoreCalendarTagParser.parse(emptyBroadcast) == nil)

        let defaultBirthday = StoreCalendarEventRecord(
            eventIdentifier: "bday-default",
            externalIdentifier: nil,
            title: "[生日祝賀] 小花",
            notes: nil,
            startDate: start,
            endDate: end,
            isAllDay: true
        )
        let parsedBirthday = StoreCalendarTagParser.parse(defaultBirthday)
        #expect(parsedBirthday?.tag == .birthdayGreeting)
        #expect(parsedBirthday?.targetNickname == "小花")
        #expect(parsedBirthday?.sanitizedNotes == StoreCalendarTagParser.defaultBirthdayMessage)
    }

    @Test("sanitizes spoken notes up to 60 chars on member reminder tasks and allows blank fallback")
    func sanitizesSpokenNotesOnMemberReminders() {
        let withNotes = StoreCalendarEventRecord(
            eventIdentifier: "rem-1",
            externalIdentifier: nil,
            title: "[提醒會員] Sherry",
            notes: "<p>是否要參加女神比賽？<br>有興趣的話記得跟我們說喔！</p>",
            startDate: Self.taipeiDate(2026, 12, 1, 9, 0),
            endDate: Self.taipeiDate(2026, 12, 1, 21, 0),
            isAllDay: false
        )
        let parsedWithNotes = StoreCalendarTagParser.parse(withNotes)
        #expect(parsedWithNotes?.tag == .memberReminder)
        #expect(parsedWithNotes?.targetNickname == "Sherry")
        #expect(parsedWithNotes?.sanitizedNotes == "是否要參加女神比賽？ 有興趣的話記得跟我們說喔！")

        let withoutNotes = StoreCalendarEventRecord(
            eventIdentifier: "rem-2",
            externalIdentifier: nil,
            title: "【提醒會員】 小美",
            notes: "   <br>  ",
            startDate: Self.taipeiDate(2026, 12, 1, 9, 0),
            endDate: Self.taipeiDate(2026, 12, 1, 21, 0),
            isAllDay: true
        )
        let parsedWithoutNotes = StoreCalendarTagParser.parse(withoutNotes)
        #expect(parsedWithoutNotes?.tag == .memberReminder)
        #expect(parsedWithoutNotes?.targetNickname == "小美")
        #expect(parsedWithoutNotes?.sanitizedNotes == nil)
    }

    @Test("evaluates all-day events and timed windows in Asia/Taipei timezone")
    func evaluatesActiveWindowsAndBroadcastTriggerWindow() {
        let allDayMeasurement = StoreCalendarTask(
            id: "m-1",
            eventIdentifier: "m-1",
            externalIdentifier: nil,
            tag: .measurementWeek,
            targetNickname: nil,
            sanitizedNotes: nil,
            startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
            endDate: Self.taipeiDate(2026, 12, 10, 23, 59, 59),
            isAllDay: true
        )
        #expect(StoreCalendarPolicy.isTaskActive(allDayMeasurement, at: Self.taipeiDate(2026, 12, 1, 8, 0)))
        #expect(StoreCalendarPolicy.isTaskActive(allDayMeasurement, at: Self.taipeiDate(2026, 12, 10, 21, 30)))
        #expect(!StoreCalendarPolicy.isTaskActive(allDayMeasurement, at: Self.taipeiDate(2026, 12, 11, 0, 0)))
    }

    @Test("enforces strict unique nickname matching and flags duplicate nicknames as ambiguous")
    func detectsUniqueAndAmbiguousNicknameMatches() throws {
        let m1 = try MemberID(rawValue: "m1")
        let m2 = try MemberID(rawValue: "m2")
        let m3 = try MemberID(rawValue: "m3")
        let directory: [(id: MemberID, spokenLabel: String)] = [
            (m1, "小美"),
            (m2, "小美"),
            (m3, "Amy"),
        ]

        #expect(
            StoreCalendarPolicy.resolveMemberNicknameMatch(
                targetNickname: "  ａｍｙ ",
                directory: directory
            ) == .unique(m3)
        )
        #expect(
            StoreCalendarPolicy.resolveMemberNicknameMatch(
                targetNickname: "小美",
                directory: directory
            ) == .ambiguous(count: 2)
        )
        #expect(
            StoreCalendarPolicy.resolveMemberNicknameMatch(
                targetNickname: "不存在",
                directory: directory
            ) == .notFound
        )
    }

    @Test("resolves calendar member targets by unique member number including #number syntax to disambiguate duplicate nicknames")
    func resolvesCalendarTargetsByMemberNumber() throws {
        let m1 = try MemberID(rawValue: "m1")
        let m2 = try MemberID(rawValue: "m2")
        let m3 = try MemberID(rawValue: "m3")
        let directory: [StoreCalendarMemberEntry] = [
            StoreCalendarMemberEntry(
                id: m1,
                spokenLabel: "小美",
                memberNumber: try MemberNumber(rawValue: "A-1001")
            ),
            StoreCalendarMemberEntry(
                id: m2,
                spokenLabel: "小美",
                memberNumber: try MemberNumber(rawValue: "A-1002")
            ),
            StoreCalendarMemberEntry(
                id: m3,
                spokenLabel: "Amy",
                memberNumber: nil
            ),
        ]

        // Direct member number (case & full-width insensitive)
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "ａ－１００１",
                directory: directory
            ) == .unique(m1)
        )

        // Explicit #number with human-readable nickname (with or without spaces)
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "小美 #A-1002",
                directory: directory
            ) == .unique(m2)
        )
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "＃a-1001 小美",
                directory: directory
            ) == .unique(m1)
        )
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "#A-1001小美",
                directory: directory
            ) == .unique(m1)
        )
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "小美#A-1002",
                directory: directory
            ) == .unique(m2)
        )
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "小美 # A-1002",
                directory: directory
            ) == .unique(m2)
        )
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "＃ A-1001 小美",
                directory: directory
            ) == .unique(m1)
        )

        // Explicit #number that does not exist or is blank must fail closed instead of falling back to nickname
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "Amy #NO-SUCH",
                directory: directory
            ) == .notFound
        )
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "Amy #   ",
                directory: directory
            ) == .notFound
        )

        // Fallback to nickname when no #number or direct member number matches
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "Amy",
                directory: directory
            ) == .unique(m3)
        )
        #expect(
            StoreCalendarPolicy.resolveMemberMatch(
                target: "小美",
                directory: directory
            ) == .ambiguous(count: 2)
        )
    }

    @Test("builds stable execution keys per Taipei day independent of EventKit identifier churn for member triggers")
    func buildsDeterministicExecutionKeys() throws {
        let memberID = try MemberID(rawValue: "member-42")
        let now = Self.taipeiDate(2026, 12, 1, 10, 30)

        let bday1 = StoreCalendarTask(
            id: "1",
            eventIdentifier: "ek-old-id",
            externalIdentifier: "ext-1",
            tag: .birthdayGreeting,
            targetNickname: "Amy",
            sanitizedNotes: "生日快樂！",
            startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
            endDate: Self.taipeiDate(2026, 12, 1, 23, 59),
            isAllDay: true
        )
        let bday2 = StoreCalendarTask(
            id: "2",
            eventIdentifier: "ek-regenerated-id",
            externalIdentifier: "ext-2",
            tag: .birthdayGreeting,
            targetNickname: "Amy",
            sanitizedNotes: "生日快樂～",
            startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
            endDate: Self.taipeiDate(2026, 12, 1, 23, 59),
            isAllDay: true
        )

        #expect(
            StoreCalendarPolicy.executionKey(for: bday1, targetMemberID: memberID, at: now)
                == StoreCalendarPolicy.executionKey(for: bday2, targetMemberID: memberID, at: now)
        )
        #expect(
            StoreCalendarPolicy.executionKey(for: bday1, targetMemberID: memberID, at: now)
                == "birthdayGreeting:member-42:2026-12-01"
        )

        let broadcast = StoreCalendarTask(
            id: "bc-1",
            eventIdentifier: "ek-bc",
            externalIdentifier: "ext-bc",
            tag: .broadcast,
            targetNickname: nil,
            sanitizedNotes: "女神比賽報名開始！",
            startDate: Self.taipeiDate(2026, 12, 1, 0, 0),
            endDate: Self.taipeiDate(2026, 12, 7, 23, 59),
            isAllDay: true
        )
        let memberA = try MemberID(rawValue: "member-a")
        let memberB = try MemberID(rawValue: "member-b")
        #expect(
            StoreCalendarPolicy.executionKey(for: broadcast, targetMemberID: memberA, at: now)
                != StoreCalendarPolicy.executionKey(for: broadcast, targetMemberID: memberB, at: now)
        )
    }
}
