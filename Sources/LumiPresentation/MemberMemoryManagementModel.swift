import Foundation
import LumiApplication
import LumiDomain
import Observation

/// The lifecycle shown by the Live (`Debug-Live` / `Release-Live`) member-memory management surface.
public enum MemberMemoryManagementState: Equatable, Sendable {
    case idle
    case loading
    case ready
    case error(message: String)
}

/// Presentation-owned row data for the local member-memory management list.
/// The opaque `id` is used only to route an action back through this model; it
/// is never rendered as member-facing copy.
public struct MemberMemoryManagementRow: Equatable, Identifiable, Sendable {
    public let id: String
    public let spokenLabel: String
    public let memberNumber: String?
    public let realName: String?
    public let birthdayMonth: Int?
    public let birthdayDay: Int?
    public let coachNotes: String?
    public let isMemoryEnabled: Bool
    public let weeklyMeetingDayCount: Int

    public var formattedBirthday: String? {
        guard let birthdayMonth, let birthdayDay else { return nil }
        return "\(birthdayMonth)月\(birthdayDay)日"
    }

    public init(
        id: String,
        spokenLabel: String,
        memberNumber: String? = nil,
        realName: String? = nil,
        birthdayMonth: Int? = nil,
        birthdayDay: Int? = nil,
        coachNotes: String? = nil,
        isMemoryEnabled: Bool,
        weeklyMeetingDayCount: Int = 0
    ) {
        self.id = id
        self.spokenLabel = spokenLabel
        self.memberNumber = memberNumber
        self.realName = realName
        self.birthdayMonth = birthdayMonth
        self.birthdayDay = birthdayDay
        self.coachNotes = coachNotes
        self.isMemoryEnabled = isMemoryEnabled
        self.weeklyMeetingDayCount = max(0, weeklyMeetingDayCount)
    }
}

/// Presentation-owned form draft for editing an enrolled member's spoken label
/// and optional coach-only profile fields.
public struct MemberProfileEditDraft: Equatable, Sendable {
    public var spokenLabel: String
    public var memberNumber: String
    public var realName: String
    public var hasBirthday: Bool
    public var birthdayMonth: Int
    public var birthdayDay: Int
    public var coachNotes: String

    public init(
        spokenLabel: String,
        memberNumber: String = "",
        realName: String = "",
        hasBirthday: Bool = false,
        birthdayMonth: Int = 1,
        birthdayDay: Int = 1,
        coachNotes: String = ""
    ) {
        self.spokenLabel = spokenLabel
        self.memberNumber = memberNumber
        self.realName = realName
        self.hasBirthday = hasBirthday
        self.birthdayMonth = birthdayMonth
        self.birthdayDay = birthdayDay
        self.coachNotes = coachNotes
    }

    public init(row: MemberMemoryManagementRow) {
        self.spokenLabel = row.spokenLabel
        self.memberNumber = row.memberNumber ?? ""
        self.realName = row.realName ?? ""
        if let month = row.birthdayMonth, let day = row.birthdayDay {
            self.hasBirthday = true
            self.birthdayMonth = month
            self.birthdayDay = day
        } else {
            self.hasBirthday = false
            self.birthdayMonth = 1
            self.birthdayDay = 1
        }
        self.coachNotes = row.coachNotes ?? ""
    }

    public static func maxDay(forMonth month: Int) -> Int {
        MemberBirthday.maxDay(forMonth: month) ?? 31
    }
}

/// Result of attempting to save an edited member profile from the operator form.
public struct MemberProfileUpdateOutcome: Equatable, Sendable {
    public let succeeded: Bool
    public let errorMessage: String?

    public static let success = MemberProfileUpdateOutcome(succeeded: true, errorMessage: nil)

    public static func failure(_ message: String) -> MemberProfileUpdateOutcome {
        MemberProfileUpdateOutcome(succeeded: false, errorMessage: message)
    }
}

/// Live (`Debug-Live` / `Release-Live`) operator model for enrolled members and interaction memory.
///
/// This model is the only surface used by `LumiUI`. It maps Application
/// profiles into presentation rows, keeps the opaque member IDs internal, and
/// asks the App composition to invalidate the active session before every
/// consent, rename, profile update, clear, or delete mutation.
@MainActor
@Observable
public final class MemberMemoryManagementModel {
    public static let memberConsentRequiredMessage = "啟用前請先確認已向會員說明並取得同意"
    public static let loadFailureMessage = "會員資料載入失敗，請再試一次"
    public static let operationFailureMessage = "操作失敗，請再試一次"
    public static let invalidSpokenLabelMessage = "稱呼請輸入 1–32 個中文、英文或數字"
    public static let invalidMemberNumberMessage = "會員編號僅可使用 1–32 碼英數字或連字號（-）"
    public static let duplicateMemberNumberMessage = "此會員編號已被其他會員使用，請確認後再儲存"
    public static let invalidRealNameMessage = "會員本名最多 64 字"
    public static let invalidBirthdayMessage = "請選擇有效的生日月／日"
    public static let invalidCoachNotesMessage = "教練內部備註最多 500 字"
    public static let enabledMessage = "運動狀態記憶已啟用"
    public static let disabledMessage = "運動狀態記憶已停用；來店計次仍自動記錄"
    public static let clearedMessage = "來店與運動狀態記錄已清除"
    public static let renamedMessage = "已更新會員稱呼"
    public static let updatedProfileMessage = "已更新會員資料"
    public static let deletedMemberMessage = "已刪除會員登錄資料"

    public private(set) var state: MemberMemoryManagementState = .idle
    public private(set) var rows: [MemberMemoryManagementRow] = []
    public var searchQuery: String = ""
    public private(set) var isOperating = false
    public private(set) var statusMessage: String?

    public var filteredRows: [MemberMemoryManagementRow] {
        let normalized = MemberNumber.normalizeFullWidthASCII(searchQuery)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return rows }
        let numberQuery = normalized.hasPrefix("#")
            ? String(normalized.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            : normalized
        return rows.filter { row in
            if row.spokenLabel.lowercased().contains(normalized) {
                return true
            }
            if !numberQuery.isEmpty,
               let number = row.memberNumber?.lowercased(),
               number.contains(numberQuery)
            {
                return true
            }
            if let realName = row.realName?.lowercased(), realName.contains(normalized) {
                return true
            }
            return false
        }
    }

    public var canEditEnrolledMember: Bool {
        updateProfileUseCase != nil || renameUseCase != nil
    }

    public var canEditFullMemberProfile: Bool {
        updateProfileUseCase != nil
    }

    public var canDeleteEnrolledMember: Bool {
        deleteUseCase != nil
    }

    @ObservationIgnored
    private let managementProfilesUseCase: LoadMemberMemoryManagementProfilesUseCase

    @ObservationIgnored
    private let consentUseCase: SetMemberMemoryConsentUseCase

    @ObservationIgnored
    private let clearUseCase: ClearMemberMemoryUseCase

    @ObservationIgnored
    private let renameUseCase: RenameEnrolledMemberUseCase?

    @ObservationIgnored
    private let updateProfileUseCase: UpdateEnrolledMemberProfileUseCase?

    @ObservationIgnored
    private let deleteUseCase: DeleteEnrolledMemberUseCase?

    @ObservationIgnored
    private let onBeforeMemoryMutation: @MainActor () async -> Bool

    @ObservationIgnored
    private let onAfterMemoryMutation: @MainActor () async -> Void

    @ObservationIgnored
    private let onIdentityGalleryChanged: @MainActor () async -> Void

    @ObservationIgnored
    private let onSpokenLabelUpdated: @MainActor (String) async -> Void

    @ObservationIgnored
    private var memberIDsByRowID: [String: MemberID] = [:]

    @ObservationIgnored
    private var requestGeneration: UInt64 = 0

    public init(
        store: any MemberInteractionMemoryStore,
        directory: any MemberMemoryProfileDirectory,
        consentUseCase: SetMemberMemoryConsentUseCase,
        clearUseCase: ClearMemberMemoryUseCase,
        renameUseCase: RenameEnrolledMemberUseCase? = nil,
        updateProfileUseCase: UpdateEnrolledMemberProfileUseCase? = nil,
        deleteUseCase: DeleteEnrolledMemberUseCase? = nil,
        onBeforeMemoryMutation: @escaping @MainActor () async -> Bool,
        onAfterMemoryMutation: @escaping @MainActor () async -> Void = {},
        onIdentityGalleryChanged: @escaping @MainActor () async -> Void = {},
        onSpokenLabelUpdated: @escaping @MainActor (String) async -> Void = { _ in }
    ) {
        self.managementProfilesUseCase = LoadMemberMemoryManagementProfilesUseCase(
            store: store,
            directory: directory
        )
        self.consentUseCase = consentUseCase
        self.clearUseCase = clearUseCase
        self.renameUseCase = renameUseCase
        self.updateProfileUseCase = updateProfileUseCase
        self.deleteUseCase = deleteUseCase
        self.onBeforeMemoryMutation = onBeforeMemoryMutation
        self.onAfterMemoryMutation = onAfterMemoryMutation
        self.onIdentityGalleryChanged = onIdentityGalleryChanged
        self.onSpokenLabelUpdated = onSpokenLabelUpdated
    }

    /// Loads the registered member labels, weekly visit counts, and memory state.
    /// Storage details are intentionally reduced to a short retryable message.
    public func load() async {
        guard !isOperating else { return }

        requestGeneration &+= 1
        let generation = requestGeneration
        state = .loading
        statusMessage = nil

        do {
            let profiles = try await managementProfilesUseCase.execute()
            guard generation == requestGeneration else { return }
            var mappedRows: [MemberMemoryManagementRow] = []
            var mappedIDs: [String: MemberID] = [:]

            for profile in profiles {
                let rowID = profile.memberID.rawValue
                guard mappedIDs[rowID] == nil else { continue }

                mappedIDs[rowID] = profile.memberID
                mappedRows.append(
                    MemberMemoryManagementRow(
                        id: rowID,
                        spokenLabel: profile.spokenLabel,
                        memberNumber: profile.memberNumber?.rawValue,
                        realName: profile.realName,
                        birthdayMonth: profile.birthday?.month,
                        birthdayDay: profile.birthday?.day,
                        coachNotes: profile.coachNotes,
                        isMemoryEnabled: profile.consent.isEnabled,
                        weeklyMeetingDayCount: profile.weeklyMeetingDayCount
                    )
                )
            }

            rows = mappedRows
            memberIDsByRowID = mappedIDs
            state = .ready
        } catch is CancellationError {
            guard generation == requestGeneration else { return }
            rows = []
            memberIDsByRowID = [:]
            state = .error(message: Self.loadFailureMessage)
            statusMessage = Self.loadFailureMessage
        } catch {
            guard generation == requestGeneration else { return }
            rows = []
            memberIDsByRowID = [:]
            state = .error(message: Self.loadFailureMessage)
            statusMessage = Self.loadFailureMessage
        }
    }

    /// Enables or disables memory for a known row. Enabling requires an
    /// explicit operator confirmation that the member was informed and gave
    /// consent; the operator action is not treated as member consent itself.
    public func setMemoryEnabled(
        for rowID: String,
        enabled: Bool,
        managerConfirmedMemberConsent: Bool = false
    ) async {
        guard !isOperating else { return }

        guard let memberID = memberIDsByRowID[rowID] else {
            statusMessage = Self.operationFailureMessage
            return
        }

        guard !enabled || managerConfirmedMemberConsent else {
            statusMessage = Self.memberConsentRequiredMessage
            return
        }

        requestGeneration &+= 1
        isOperating = true
        statusMessage = nil
        defer { isOperating = false }

        guard await onBeforeMemoryMutation() else {
            statusMessage = Self.operationFailureMessage
            return
        }

        do {
            try await consentUseCase.execute(
                for: memberID,
                enabled: enabled,
                at: Date()
            )
            updateRow(rowID: rowID, isMemoryEnabled: enabled)
            state = .ready
            statusMessage = enabled ? Self.enabledMessage : Self.disabledMessage
        } catch is CancellationError {
            state = .ready
            statusMessage = Self.operationFailureMessage
        } catch {
            state = .ready
            statusMessage = Self.operationFailureMessage
        }

        await onAfterMemoryMutation()
    }

    /// Clears only structured interaction-memory data. Identity records remain
    /// outside this use case and are therefore unaffected.
    public func clearMemory(for rowID: String) async {
        guard !isOperating else { return }

        guard let memberID = memberIDsByRowID[rowID] else {
            statusMessage = Self.operationFailureMessage
            return
        }

        requestGeneration &+= 1
        isOperating = true
        statusMessage = nil
        defer { isOperating = false }

        guard await onBeforeMemoryMutation() else {
            statusMessage = Self.operationFailureMessage
            return
        }

        do {
            try await clearUseCase.execute(for: memberID)
            updateRow(rowID: rowID, weeklyMeetingDayCount: 0)
            state = .ready
            statusMessage = Self.clearedMessage
        } catch is CancellationError {
            state = .ready
            statusMessage = Self.operationFailureMessage
        } catch {
            state = .ready
            statusMessage = Self.operationFailureMessage
        }

        await onAfterMemoryMutation()
    }

    /// Updates a member's spoken label after validating it with the shared
    /// VoiceMemberAddress boundary.
    @discardableResult
    public func renameMember(
        for rowID: String,
        to newSpokenLabel: String
    ) async -> Bool {
        guard !isOperating else { return false }

        guard let renameUseCase,
              let memberID = memberIDsByRowID[rowID] else {
            statusMessage = Self.operationFailureMessage
            return false
        }

        let trimmed = newSpokenLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? VoiceMemberAddress(spokenLabel: trimmed)) != nil else {
            statusMessage = Self.invalidSpokenLabelMessage
            return false
        }

        requestGeneration &+= 1
        isOperating = true
        statusMessage = nil
        defer { isOperating = false }

        guard await onBeforeMemoryMutation() else {
            statusMessage = Self.operationFailureMessage
            return false
        }

        let previousSpokenLabel = rows.first(where: { $0.id == rowID })?.spokenLabel
        var succeeded = false
        do {
            try await renameUseCase.execute(for: memberID, spokenLabel: trimmed)
            updateRow(rowID: rowID, spokenLabel: trimmed)
            state = .ready
            statusMessage = Self.renamedMessage
            succeeded = true
            if previousSpokenLabel != trimmed {
                await onSpokenLabelUpdated(trimmed)
            }
        } catch MemberMemoryUseCaseError.invalidSpokenLabel {
            state = .ready
            statusMessage = Self.invalidSpokenLabelMessage
        } catch is CancellationError {
            state = .ready
            statusMessage = Self.operationFailureMessage
        } catch {
            state = .ready
            statusMessage = Self.operationFailureMessage
        }

        await onAfterMemoryMutation()
        return succeeded
    }

    /// Validates and updates an enrolled member's spoken label and optional
    /// coach-only fields (member number, real name, birthday, notes).
    @discardableResult
    public func updateMemberProfile(
        for rowID: String,
        draft: MemberProfileEditDraft
    ) async -> MemberProfileUpdateOutcome {
        guard !isOperating else { return .failure(Self.operationFailureMessage) }

        guard let updateProfileUseCase,
              let memberID = memberIDsByRowID[rowID] else {
            statusMessage = Self.operationFailureMessage
            return .failure(Self.operationFailureMessage)
        }

        let trimmedLabel = draft.spokenLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? VoiceMemberAddress(spokenLabel: trimmedLabel)) != nil else {
            statusMessage = Self.invalidSpokenLabelMessage
            return .failure(Self.invalidSpokenLabelMessage)
        }

        let birthdayMonth: Int? = draft.hasBirthday ? draft.birthdayMonth : nil
        let birthdayDay: Int? = draft.hasBirthday ? draft.birthdayDay : nil

        do {
            _ = try MemberProfileDetails.validated(
                memberNumber: draft.memberNumber,
                realName: draft.realName,
                birthdayMonth: birthdayMonth,
                birthdayDay: birthdayDay,
                coachNotes: draft.coachNotes
            )
        } catch let error {
            let message = Self.validationMessage(for: error)
            statusMessage = message
            return .failure(message)
        }

        requestGeneration &+= 1
        isOperating = true
        statusMessage = nil
        defer { isOperating = false }

        guard await onBeforeMemoryMutation() else {
            statusMessage = Self.operationFailureMessage
            return .failure(Self.operationFailureMessage)
        }

        let previousSpokenLabel = rows.first(where: { $0.id == rowID })?.spokenLabel
        let outcome: MemberProfileUpdateOutcome
        do {
            let updated = try await updateProfileUseCase.execute(
                for: memberID,
                spokenLabel: trimmedLabel,
                memberNumber: draft.memberNumber,
                realName: draft.realName,
                birthdayMonth: birthdayMonth,
                birthdayDay: birthdayDay,
                coachNotes: draft.coachNotes
            )
            updateRowProfile(
                rowID: rowID,
                spokenLabel: updated.spokenLabel,
                memberNumber: updated.details.memberNumber?.rawValue,
                realName: updated.details.realName,
                birthdayMonth: updated.details.birthday?.month,
                birthdayDay: updated.details.birthday?.day,
                coachNotes: updated.details.coachNotes
            )
            state = .ready
            statusMessage = Self.updatedProfileMessage
            if previousSpokenLabel != updated.spokenLabel {
                await onSpokenLabelUpdated(updated.spokenLabel)
            }
            outcome = .success
        } catch let error as MemberMemoryUseCaseError {
            let message = Self.useCaseErrorMessage(for: error)
            state = .ready
            statusMessage = message
            outcome = .failure(message)
        } catch is CancellationError {
            state = .ready
            statusMessage = Self.operationFailureMessage
            outcome = .failure(Self.operationFailureMessage)
        } catch {
            state = .ready
            statusMessage = Self.operationFailureMessage
            outcome = .failure(Self.operationFailureMessage)
        }

        await onAfterMemoryMutation()
        return outcome
    }

    /// Permanently removes a member's enrolled face identity, spoken label,
    /// and local interaction memory.
    public func deleteEnrolledMember(for rowID: String) async {
        guard !isOperating else { return }

        guard let deleteUseCase,
              let memberID = memberIDsByRowID[rowID] else {
            statusMessage = Self.operationFailureMessage
            return
        }

        requestGeneration &+= 1
        isOperating = true
        statusMessage = nil
        defer { isOperating = false }

        guard await onBeforeMemoryMutation() else {
            statusMessage = Self.operationFailureMessage
            return
        }

        do {
            try await deleteUseCase.execute(for: memberID)
            rows.removeAll { $0.id == rowID }
            memberIDsByRowID.removeValue(forKey: rowID)
            state = .ready
            statusMessage = Self.deletedMemberMessage
            await onIdentityGalleryChanged()
        } catch is CancellationError {
            state = .ready
            statusMessage = Self.operationFailureMessage
        } catch {
            state = .ready
            statusMessage = Self.operationFailureMessage
        }

        await onAfterMemoryMutation()
    }

    private func updateRow(
        rowID: String,
        spokenLabel: String? = nil,
        isMemoryEnabled: Bool? = nil,
        weeklyMeetingDayCount: Int? = nil
    ) {
        guard let index = rows.firstIndex(where: { $0.id == rowID }) else { return }
        let row = rows[index]
        rows[index] = MemberMemoryManagementRow(
            id: row.id,
            spokenLabel: spokenLabel ?? row.spokenLabel,
            memberNumber: row.memberNumber,
            realName: row.realName,
            birthdayMonth: row.birthdayMonth,
            birthdayDay: row.birthdayDay,
            coachNotes: row.coachNotes,
            isMemoryEnabled: isMemoryEnabled ?? row.isMemoryEnabled,
            weeklyMeetingDayCount: weeklyMeetingDayCount ?? row.weeklyMeetingDayCount
        )
    }

    private func updateRowProfile(
        rowID: String,
        spokenLabel: String,
        memberNumber: String?,
        realName: String?,
        birthdayMonth: Int?,
        birthdayDay: Int?,
        coachNotes: String?
    ) {
        guard let index = rows.firstIndex(where: { $0.id == rowID }) else { return }
        let row = rows[index]
        rows[index] = MemberMemoryManagementRow(
            id: row.id,
            spokenLabel: spokenLabel,
            memberNumber: memberNumber,
            realName: realName,
            birthdayMonth: birthdayMonth,
            birthdayDay: birthdayDay,
            coachNotes: coachNotes,
            isMemoryEnabled: row.isMemoryEnabled,
            weeklyMeetingDayCount: row.weeklyMeetingDayCount
        )
    }

    private static func validationMessage(for error: MemberProfileDetailsError) -> String {
        switch error {
        case .invalidMemberNumber:
            invalidMemberNumberMessage
        case .invalidRealName:
            invalidRealNameMessage
        case .invalidBirthday:
            invalidBirthdayMessage
        case .invalidCoachNotes:
            invalidCoachNotesMessage
        }
    }

    private static func useCaseErrorMessage(for error: MemberMemoryUseCaseError) -> String {
        switch error {
        case .invalidSpokenLabel:
            invalidSpokenLabelMessage
        case .invalidMemberNumber:
            invalidMemberNumberMessage
        case .duplicateMemberNumber:
            duplicateMemberNumberMessage
        case .invalidRealName:
            invalidRealNameMessage
        case .invalidBirthday:
            invalidBirthdayMessage
        case .invalidCoachNotes:
            invalidCoachNotesMessage
        case .invalidSessionID, .invalidInteractionID, .invalidDate:
            operationFailureMessage
        }
    }
}

private extension MemberMemoryConsentStatus {
    var isEnabled: Bool {
        if case .enabled = self { return true }
        return false
    }
}
