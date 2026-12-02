import Foundation
import LumiDomain
import Testing

@Suite("Member profile metadata values")
struct MemberProfileMetadataTests {
    @Test("MemberNumber accepts alphanumeric and hyphens, trims whitespace, normalizes full-width ASCII, and compares case-insensitively")
    func memberNumberAcceptsValidInputs() throws {
        let standard = try MemberNumber(rawValue: "  A-10234  ")
        #expect(standard.rawValue == "A-10234")
        #expect(standard.normalizedKey == "a-10234")

        let fullWidth = try MemberNumber(rawValue: "　Ａ－１０２３４　")
        #expect(fullWidth.rawValue == "A-10234")
        #expect(fullWidth.normalizedKey == standard.normalizedKey)

        let digitsOnly = try MemberNumber(rawValue: "004281")
        #expect(digitsOnly.rawValue == "004281")

        let maxLen = String(repeating: "A", count: MemberNumber.maxLength)
        #expect((try MemberNumber(rawValue: maxLen)).rawValue.count == 32)
    }

    @Test("MemberNumber rejects empty strings, internal spaces, unsupported punctuation, and overly long values")
    func memberNumberRejectsInvalidInputs() {
        let invalidInputs = [
            "",
            "   ",
            "A 10234",
            "A_10234",
            "#A10234",
            "A/10234",
            "A@10234",
            "小美",
            "A-10234小美",
            "王A-1",
            String(repeating: "9", count: MemberNumber.maxLength + 1),
        ]

        for input in invalidInputs {
            #expect(throws: MemberNumberError.invalid) {
                _ = try MemberNumber(rawValue: input)
            }
        }
    }

    @Test("MemberBirthday validates month and day bounds including leap day")
    func memberBirthdayValidation() throws {
        let feb29 = try MemberBirthday(month: 2, day: 29)
        #expect(feb29.month == 2)
        #expect(feb29.day == 29)
        #expect(feb29.formattedMonthDay == "2月29日")

        let dec31 = try MemberBirthday(month: 12, day: 31)
        #expect(dec31.formattedMonthDay == "12月31日")

        let invalidDates: [(Int, Int)] = [
            (0, 1),
            (13, 1),
            (1, 0),
            (2, 30),
            (4, 31),
            (6, 31),
            (9, 31),
            (11, 31),
            (12, 32),
        ]

        for (month, day) in invalidDates {
            #expect(throws: MemberBirthdayError.invalidDate) {
                _ = try MemberBirthday(month: month, day: day)
            }
        }
    }

    @Test("MemberProfileDetails trims optional fields, treats blanks as nil, and enforces bounds")
    func memberProfileDetailsValidation() throws {
        let empty = try MemberProfileDetails.validated(
            memberNumber: "   ",
            realName: "  \n ",
            birthdayMonth: nil,
            birthdayDay: nil,
            coachNotes: ""
        )
        #expect(empty == .empty)

        let populated = try MemberProfileDetails.validated(
            memberNumber: " TW-0099 ",
            realName: " 林小美 ",
            birthdayMonth: 5,
            birthdayDay: 20,
            coachNotes: " 膝蓋曾微不適，建議提醒伸展 "
        )
        #expect(populated.memberNumber?.rawValue == "TW-0099")
        #expect(populated.realName == "林小美")
        #expect(populated.birthday == (try MemberBirthday(month: 5, day: 20)))
        #expect(populated.coachNotes == "膝蓋曾微不適，建議提醒伸展")

        #expect(throws: MemberProfileDetailsError.invalidMemberNumber) {
            _ = try MemberProfileDetails.validated(
                memberNumber: "BAD@ID",
                realName: nil,
                birthdayMonth: nil,
                birthdayDay: nil,
                coachNotes: nil
            )
        }

        #expect(throws: MemberProfileDetailsError.invalidRealName) {
            _ = try MemberProfileDetails.validated(
                memberNumber: nil,
                realName: String(repeating: "名", count: MemberProfileDetails.maxRealNameLength + 1),
                birthdayMonth: nil,
                birthdayDay: nil,
                coachNotes: nil
            )
        }

        #expect(throws: MemberProfileDetailsError.invalidBirthday) {
            _ = try MemberProfileDetails.validated(
                memberNumber: nil,
                realName: nil,
                birthdayMonth: 5,
                birthdayDay: nil,
                coachNotes: nil
            )
        }

        #expect(throws: MemberProfileDetailsError.invalidCoachNotes) {
            _ = try MemberProfileDetails.validated(
                memberNumber: nil,
                realName: nil,
                birthdayMonth: nil,
                birthdayDay: nil,
                coachNotes: String(repeating: "備", count: MemberProfileDetails.maxCoachNotesLength + 1)
            )
        }
    }
}
