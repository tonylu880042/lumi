import Foundation

/// Validation failures for a store-assigned Curves member number.
public enum MemberNumberError: Error, Equatable, Sendable {
    case invalid
}

/// Optional store-assigned member identifier (e.g. `A-10234`).
///
/// Distinct from the internal immutable UUID `MemberID`: this value is
/// editable by store coaches, normalized from full-width ASCII, validated to
/// 1–32 alphanumeric/hyphen characters, and matched case-insensitively.
public struct MemberNumber: Equatable, Hashable, Sendable {
    public static let maxLength = 32

    public let rawValue: String

    /// Lowercased comparison key used for uniqueness enforcement and calendar lookup.
    public var normalizedKey: String {
        rawValue.lowercased()
    }

    public init(rawValue: String) throws(MemberNumberError) {
        let normalized = Self.normalizeFullWidthASCII(rawValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalized.isEmpty,
              normalized.count <= Self.maxLength,
              normalized.allSatisfy({ character in
                  character.isASCII && (character.isLetter || character.isNumber || character == "-")
              })
        else {
            throw .invalid
        }

        self.rawValue = normalized
    }

    public static func normalizeFullWidthASCII(_ input: String) -> String {
        let scalars = input.unicodeScalars.map { scalar -> UnicodeScalar in
            if scalar.value >= 0xFF01, scalar.value <= 0xFF5E,
               let half = UnicodeScalar(scalar.value - 0xFEE0)
            {
                return half
            }
            if scalar.value == 0x3000 {
                return UnicodeScalar(0x20)
            }
            return scalar
        }
        return String(String.UnicodeScalarView(scalars))
    }
}

/// Validation failures for a month/day member birthday.
public enum MemberBirthdayError: Error, Equatable, Sendable {
    case invalidDate
}

/// Month and day of a member's birthday (year is intentionally not stored).
public struct MemberBirthday: Equatable, Hashable, Codable, Sendable {
    public let month: Int
    public let day: Int

    public static func maxDay(forMonth month: Int) -> Int? {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12:
            31
        case 4, 6, 9, 11:
            30
        case 2:
            29
        default:
            nil
        }
    }

    public init(month: Int, day: Int) throws(MemberBirthdayError) {
        guard let maxDay = Self.maxDay(forMonth: month),
              (1 ... maxDay).contains(day)
        else {
            throw .invalidDate
        }
        self.month = month
        self.day = day
    }

    public var formattedMonthDay: String {
        "\(month)月\(day)日"
    }
}

/// Validation failures for coach-managed member profile metadata.
public enum MemberProfileDetailsError: Error, Equatable, Sendable {
    case invalidMemberNumber
    case invalidRealName
    case invalidBirthday
    case invalidCoachNotes
}

/// Optional coach-only metadata attached to an enrolled member profile.
///
/// None of these fields are spoken by Lumi or sent to external voice providers.
public struct MemberProfileDetails: Equatable, Hashable, Sendable {
    public static let maxRealNameLength = 64
    public static let maxCoachNotesLength = 500
    public static let empty = MemberProfileDetails()

    public let memberNumber: MemberNumber?
    public let realName: String?
    public let birthday: MemberBirthday?
    public let coachNotes: String?

    public init(
        memberNumber: MemberNumber? = nil,
        realName: String? = nil,
        birthday: MemberBirthday? = nil,
        coachNotes: String? = nil
    ) {
        self.memberNumber = memberNumber
        self.realName = realName
        self.birthday = birthday
        self.coachNotes = coachNotes
    }

    public static func validated(
        memberNumber rawMemberNumber: String?,
        realName rawRealName: String?,
        birthdayMonth: Int?,
        birthdayDay: Int?,
        coachNotes rawCoachNotes: String?
    ) throws(MemberProfileDetailsError) -> MemberProfileDetails {
        let parsedMemberNumber: MemberNumber?
        if let trimmedNumber = rawMemberNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedNumber.isEmpty
        {
            do {
                parsedMemberNumber = try MemberNumber(rawValue: trimmedNumber)
            } catch {
                throw .invalidMemberNumber
            }
        } else {
            parsedMemberNumber = nil
        }

        let parsedRealName: String?
        if let trimmedRealName = rawRealName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedRealName.isEmpty
        {
            guard trimmedRealName.count <= maxRealNameLength else {
                throw .invalidRealName
            }
            parsedRealName = trimmedRealName
        } else {
            parsedRealName = nil
        }

        let parsedBirthday: MemberBirthday?
        switch (birthdayMonth, birthdayDay) {
        case (nil, nil):
            parsedBirthday = nil
        case let (.some(month), .some(day)):
            do {
                parsedBirthday = try MemberBirthday(month: month, day: day)
            } catch {
                throw .invalidBirthday
            }
        default:
            throw .invalidBirthday
        }

        let parsedCoachNotes: String?
        if let trimmedNotes = rawCoachNotes?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedNotes.isEmpty
        {
            guard trimmedNotes.count <= maxCoachNotesLength else {
                throw .invalidCoachNotes
            }
            parsedCoachNotes = trimmedNotes
        } else {
            parsedCoachNotes = nil
        }

        return MemberProfileDetails(
            memberNumber: parsedMemberNumber,
            realName: parsedRealName,
            birthday: parsedBirthday,
            coachNotes: parsedCoachNotes
        )
    }
}
