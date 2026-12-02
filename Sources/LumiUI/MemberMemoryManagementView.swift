import LumiPresentation
import SwiftUI

/// Operator surface for managing enrolled members, their spoken labels,
/// coach-only store metadata, face-enrollment profiles, and local interaction memory.
public struct MemberMemoryManagementView: View {
    private static let background = Color(
        red: 244.0 / 255.0,
        green: 236.0 / 255.0,
        blue: 250.0 / 255.0
    )

    private static let usageCopy = "管理已登錄的訪客稱呼、會員編號與門市備註、臉部登錄檔案、本週來店計次與運動狀態記憶。"
    private static let retentionCopy = "來店記錄會自動保存（同一天只計一次，保留最近 90 天）；會員編號、本名、生日與備註僅供教練使用，不會給 Lumi 念出。"
    private static let enableConfirmationCopy = "請確認會員已同意保存本人告知的運動狀態；此設定不影響自動來店計次。"

    @Bindable private var model: MemberMemoryManagementModel
    @State private var pendingEnableRowID: String?
    @State private var pendingClearRowID: String?
    @State private var pendingDeleteRow: MemberMemoryManagementRow?
    @State private var pendingRenameRow: MemberMemoryManagementRow?
    @State private var editingProfileRow: MemberMemoryManagementRow?
    @State private var renameInput = ""
    @State private var isEnableConfirmationPresented = false
    @State private var isClearConfirmationPresented = false
    @State private var isDeleteConfirmationPresented = false
    @State private var isRenameAlertPresented = false

    public init(model: MemberMemoryManagementModel) {
        _model = Bindable(model)
    }

    public var body: some View {
        ZStack {
            Self.background.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if !model.rows.isEmpty {
                        searchBar
                    }
                    status
                    memberList
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                await model.load()
            }
        }
        .navigationTitle("已登錄會員管理")
        .modifier(InlineNavigationTitleModifier())
        .confirmationDialog(
            "啟用運動狀態記憶",
            isPresented: $isEnableConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("管理者已確認會員同意") {
                guard let rowID = pendingEnableRowID else { return }
                pendingEnableRowID = nil
                Task {
                    await model.setMemoryEnabled(
                        for: rowID,
                        enabled: true,
                        managerConfirmedMemberConsent: true
                    )
                }
            }
            Button("取消", role: .cancel) {
                pendingEnableRowID = nil
            }
        } message: {
            Text(Self.enableConfirmationCopy)
        }
        .confirmationDialog(
            "清除來店與運動記憶？",
            isPresented: $isClearConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("清除記憶", role: .destructive) {
                guard let rowID = pendingClearRowID else { return }
                pendingClearRowID = nil
                Task {
                    await model.clearMemory(for: rowID)
                }
            }
            Button("取消", role: .cancel) {
                pendingClearRowID = nil
            }
        } message: {
            Text("只會清除來店次數與運動狀態記錄，保留臉部登錄檔案與稱呼。")
        }
        .confirmationDialog(
            "刪除會員登錄資料？",
            isPresented: $isDeleteConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("永久刪除登錄檔案", role: .destructive) {
                guard let row = pendingDeleteRow else { return }
                pendingDeleteRow = nil
                Task {
                    await model.deleteEnrolledMember(for: row.id)
                }
            }
            Button("取消", role: .cancel) {
                pendingDeleteRow = nil
            }
        } message: {
            if let row = pendingDeleteRow {
                Text("將永久刪除「\(row.spokenLabel)」的臉部登錄檔案、稱呼、門市資料、來店記憶與 iCloud 備份，Lumi 將不再辨識此位會員。")
            } else {
                Text("將永久刪除該會員的臉部登錄檔案、稱呼、門市資料、來店記憶與 iCloud 備份。")
            }
        }
        .alert("修改會員稱呼", isPresented: $isRenameAlertPresented) {
            TextField("請輸入稱呼（1–32 字）", text: $renameInput)
                .autocorrectionDisabled()
            Button("儲存") {
                guard let row = pendingRenameRow else { return }
                let updatedLabel = renameInput
                pendingRenameRow = nil
                Task {
                    await model.renameMember(for: row.id, to: updatedLabel)
                }
            }
            Button("取消", role: .cancel) {
                pendingRenameRow = nil
            }
        } message: {
            Text("僅可使用中文、英文或數字，最多 32 字。")
        }
        .sheet(item: $editingProfileRow) { row in
            MemberProfileEditorSheet(
                row: row,
                isSaving: model.isOperating,
                onSave: { draft in
                    await model.updateMemberProfile(for: row.id, draft: draft)
                }
            )
            .preferredColorScheme(.light)
        }
        .task {
            await model.load()
        }
        .preferredColorScheme(.light)
        .accessibilityIdentifier("member-memory-management")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Self.usageCopy)
                .font(.subheadline)
                .foregroundStyle(.primary)

            Text(Self.retentionCopy)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("搜尋稱呼、會員編號或本名", text: $model.searchQuery)
                .autocorrectionDisabled()
                .accessibilityIdentifier("member-management-search")

            if !model.searchQuery.isEmpty {
                Button {
                    model.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜尋")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var status: some View {
        switch model.state {
        case .loading:
            ProgressView("正在載入會員資料")
                .accessibilityLabel(Text("正在載入會員資料"))
        case .idle, .ready:
            EmptyView()
        case let .error(message):
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
                .accessibilityLabel(Text(message))
        }

        if let statusMessage = model.statusMessage {
            Text(statusMessage)
                .font(.callout.weight(.medium))
                .foregroundStyle(AvatarTokens.irisMid)
                .accessibilityLabel(Text(statusMessage))
        }
    }

    @ViewBuilder
    private var memberList: some View {
        if model.state == .ready, model.rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("目前沒有已登錄會員")
                    .font(.headline)
                Text("完成語音臉部登錄後，會員會顯示在這裡，可編輯稱呼、會員編號與備註、管理來店記憶或刪除登錄檔案。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
        } else if model.state == .ready, model.filteredRows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("找不到符合條件的會員")
                    .font(.headline)
                Text("請試試其他稱呼、會員編號或本名關鍵字。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
        } else {
            VStack(alignment: .leading, spacing: 12) {
                let displayedRows = model.filteredRows
                Text(
                    model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "已登錄會員（\(model.rows.count) 位）"
                        : "搜尋結果（\(displayedRows.count) / \(model.rows.count) 位）"
                )
                .font(.headline)
                .foregroundStyle(.primary)

                ForEach(displayedRows) { row in
                    memberRow(row)
                }
            }
        }
    }

    private func memberRow(_ row: MemberMemoryManagementRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.spokenLabel)
                    .font(.headline)
                    .foregroundStyle(.primary)

                if let memberNumber = row.memberNumber {
                    Text("#\(memberNumber)")
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(AvatarTokens.irisMid)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            AvatarTokens.irisMid.opacity(0.12),
                            in: Capsule()
                        )
                }

                Spacer(minLength: 8)

                Text("本週來店 \(row.weeklyMeetingDayCount) 次")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AvatarTokens.irisMid)
            }

            if row.realName != nil || row.formattedBirthday != nil {
                HStack(spacing: 12) {
                    if let realName = row.realName {
                        Label(realName, systemImage: "person.text.rectangle")
                    }
                    if let birthday = row.formattedBirthday {
                        Label(birthday, systemImage: "gift")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }

            if let coachNotes = row.coachNotes {
                VStack(alignment: .leading, spacing: 2) {
                    Text("教練備註")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(coachNotes)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Self.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
            }

            Text(
                row.isMemoryEnabled
                    ? "運動狀態記憶：已啟用"
                    : "運動狀態記憶：已停用（來店計次仍自動記錄）"
            )
            .font(.footnote)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                if model.canEditFullMemberProfile {
                    Button("編輯資料") {
                        editingProfileRow = row
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(model.isOperating || model.state == .loading)
                    .accessibilityIdentifier("member-edit-profile-\(row.spokenLabel)")
                } else if model.canEditEnrolledMember {
                    Button("修改稱呼") {
                        pendingRenameRow = row
                        renameInput = row.spokenLabel
                        isRenameAlertPresented = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(model.isOperating || model.state == .loading)
                    .accessibilityIdentifier("member-rename-\(row.spokenLabel)")
                }

                Button(row.isMemoryEnabled ? "停用運動記憶" : "啟用運動記憶") {
                    if row.isMemoryEnabled {
                        Task {
                            await model.setMemoryEnabled(
                                for: row.id,
                                enabled: false
                            )
                        }
                    } else {
                        pendingEnableRowID = row.id
                        isEnableConfirmationPresented = true
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AvatarTokens.irisMid)
                .controlSize(.regular)
                .disabled(model.isOperating || model.state == .loading)
                .accessibilityIdentifier("member-memory-toggle-\(row.spokenLabel)")
            }

            HStack(spacing: 10) {
                Button("清除來店記錄", role: .destructive) {
                    pendingClearRowID = row.id
                    isClearConfirmationPresented = true
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(model.isOperating || model.state == .loading)
                .accessibilityIdentifier("member-memory-clear-\(row.spokenLabel)")

                if model.canDeleteEnrolledMember {
                    Button("刪除登錄檔案", role: .destructive) {
                        pendingDeleteRow = row
                        isDeleteConfirmationPresented = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.regular)
                    .disabled(model.isOperating || model.state == .loading)
                    .accessibilityIdentifier("member-delete-enrollment-\(row.spokenLabel)")
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
    }
}

private struct MemberProfileEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: MemberProfileEditDraft
    @State private var errorMessage: String?
    @State private var isSubmitting = false

    private let isSaving: Bool
    private let onSave: @MainActor (MemberProfileEditDraft) async -> MemberProfileUpdateOutcome

    init(
        row: MemberMemoryManagementRow,
        isSaving: Bool,
        onSave: @escaping @MainActor (MemberProfileEditDraft) async -> MemberProfileUpdateOutcome
    ) {
        _draft = State(initialValue: MemberProfileEditDraft(row: row))
        self.isSaving = isSaving
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    TextField("請輸入稱呼（1–32 字）", text: $draft.spokenLabel)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("member-editor-spoken-label")
                } header: {
                    Text("Lumi 語音稱呼")
                } footer: {
                    Text("僅可使用中文、英文或數字，最多 32 字。修改後會自動在背景預合成新語音。")
                }

                Section {
                    TextField("會員編號（選填，例：A-10234）", text: $draft.memberNumber)
                        .autocorrectionDisabled()
                        .modifier(UppercaseAutocapitalizationModifier())
                        .accessibilityIdentifier("member-editor-member-number")

                    TextField("會員本名（選填）", text: $draft.realName)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("member-editor-real-name")

                    Toggle("記錄生日（月／日）", isOn: $draft.hasBirthday)
                        .tint(AvatarTokens.irisMid)
                        .accessibilityIdentifier("member-editor-birthday-toggle")

                    if draft.hasBirthday {
                        Picker("月份", selection: $draft.birthdayMonth) {
                            ForEach(1 ... 12, id: \.self) { month in
                                Text("\(month) 月").tag(month)
                            }
                        }

                        Picker("日期", selection: $draft.birthdayDay) {
                            ForEach(
                                1 ... MemberProfileEditDraft.maxDay(forMonth: draft.birthdayMonth),
                                id: \.self
                            ) { day in
                                Text("\(day) 日").tag(day)
                            }
                        }
                    }
                } header: {
                    Text("門市會員資料（僅教練可見）")
                } footer: {
                    Text("會員編號限 1–32 碼英數字或連字號（-）且不可重複，可用於行事曆「#編號」精準指定。以上資料不會給 Lumi 念出。")
                }

                Section {
                    TextField(
                        "輸入教練備註（例如運動注意事項、偏好時段）",
                        text: $draft.coachNotes,
                        axis: .vertical
                    )
                    .lineLimit(3 ... 6)
                    .accessibilityIdentifier("member-editor-coach-notes")
                } header: {
                    Text("教練內部備註（選填）")
                } footer: {
                    Text("最多 500 字，僅供門市教練查閱，不會公開顯示於門口畫面。")
                }
            }
            .navigationTitle("編輯會員資料")
            .modifier(InlineNavigationTitleModifier())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .disabled(isSubmitting || isSaving)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        Task {
                            isSubmitting = true
                            errorMessage = nil
                            let outcome = await onSave(draft)
                            isSubmitting = false
                            if outcome.succeeded {
                                dismiss()
                            } else {
                                errorMessage = outcome.errorMessage
                            }
                        }
                    }
                    .disabled(isSubmitting || isSaving)
                    .accessibilityIdentifier("member-editor-save")
                }
            }
            .onChange(of: draft.birthdayMonth) { _, newMonth in
                let maxDay = MemberProfileEditDraft.maxDay(forMonth: newMonth)
                if draft.birthdayDay > maxDay {
                    draft.birthdayDay = maxDay
                }
            }
        }
    }
}

private struct UppercaseAutocapitalizationModifier: ViewModifier {
    func body(content: Content) -> some View {
#if os(iOS)
        content.textInputAutocapitalization(.characters)
#else
        content
#endif
    }
}

private struct InlineNavigationTitleModifier: ViewModifier {
    func body(content: Content) -> some View {
#if os(iOS)
        content.navigationBarTitleDisplayMode(.inline)
#else
        content
#endif
    }
}
