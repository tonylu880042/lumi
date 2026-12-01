import LumiPresentation
import SwiftUI

/// Operator surface for managing enrolled members, their spoken labels,
/// face-enrollment profiles, and local interaction memory.
public struct MemberMemoryManagementView: View {
    private static let background = Color(
        red: 244.0 / 255.0,
        green: 236.0 / 255.0,
        blue: 250.0 / 255.0
    )

    private static let usageCopy = "管理已登錄的訪客稱呼、臉部登錄檔案、本週來店計次與運動狀態記憶。"
    private static let retentionCopy = "來店記錄會自動保存（同一天只計一次，保留最近 90 天）；不保存錄音逐字稿，也不是正式運動紀錄。"
    private static let enableConfirmationCopy = "請確認會員已同意保存本人告知的運動狀態；此設定不影響自動來店計次。"

    @Bindable private var model: MemberMemoryManagementModel
    @State private var pendingEnableRowID: String?
    @State private var pendingClearRowID: String?
    @State private var pendingDeleteRow: MemberMemoryManagementRow?
    @State private var pendingRenameRow: MemberMemoryManagementRow?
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
                Text("將永久刪除「\(row.spokenLabel)」的臉部登錄檔案、稱呼、來店記憶與 iCloud 備份，Lumi 將不再辨識此位會員。")
            } else {
                Text("將永久刪除該會員的臉部登錄檔案、稱呼、來店記憶與 iCloud 備份。")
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
                Text("完成語音臉部登錄後，會員會顯示在這裡，可修改稱呼、管理來店記憶或刪除登錄檔案。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text("已登錄會員（\(model.rows.count) 位）")
                    .font(.headline)
                    .foregroundStyle(.primary)

                ForEach(model.rows) { row in
                    memberRow(row)
                }
            }
        }
    }

    private func memberRow(_ row: MemberMemoryManagementRow) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(row.spokenLabel)
                    .font(.headline)
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                Text("本週來店 \(row.weeklyMeetingDayCount) 次")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AvatarTokens.irisMid)
            }

            Text(
                row.isMemoryEnabled
                    ? "運動狀態記憶：已啟用"
                    : "運動狀態記憶：已停用（來店計次仍自動記錄）"
            )
            .font(.footnote)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                if model.canEditEnrolledMember {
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

private struct InlineNavigationTitleModifier: ViewModifier {
    func body(content: Content) -> some View {
#if os(iOS)
        content.navigationBarTitleDisplayMode(.inline)
#else
        content
#endif
    }
}
