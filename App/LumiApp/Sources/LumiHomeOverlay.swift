import LumiApplication
import LumiPresentation
import LumiUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct LumiHomeStatusContent: Equatable, Sendable {
    let headline: String
    let detail: String
}

enum LumiHomeViewIntent {
    static let settingsTitle = "Lumi 設定"
    static let displaySectionTitle = "畫面顯示"
    static let hintsToggleTitle = "顯示辨識狀態字幕"
    static let hintsToggleDescription = "在 Lumi 畫面下方顯示辨識結果與已建立的訪客人數。"
    static let calendarSectionTitle = "行事曆智慧派工"
    static let calendarSectionDescription = "讀取指定行事曆（如 Google 行事曆同步的「Curves_Lumi任務」），支援 [體驗日]、[量身週]、[暫停語音]、[廣播]、[生日祝賀] 與 [提醒會員]（可用稱呼或 #會員編號 指定），並離線快取未來 7 天排程。"
    static let memberSectionTitle = "已登錄會員"
    static let memberManagementTitle = "管理已登錄會員與來店記錄"
    static let memberManagementDescription = "查看本週來店次數、編輯稱呼與會員編號／本名／生日／備註，或永久刪除臉部登錄檔案。"
    static let diagnosticsSectionTitle = "診斷紀錄"
    static let exportDiagnosticsTitle = "匯出診斷紀錄"
    static let exportingDiagnosticsLabel = "正在整理診斷紀錄…"
    static let exportDiagnosticsDescription = "匯出本次開啟後的去識別化系統事件（不含人臉、語音或會員個資），方便排查連線與辨識問題。"
    static let deviceSectionTitle = "裝置授權"
    static let showsHintsByDefault = true
    static let hintsStorageKey = "lumi.home.shows-application-hints"
}

enum LumiHomeStatusPresenter {
    static func content(
        for status: SessionSimulationModel.RecognitionDisplayStatus,
        greeting: String?,
        enrolledMemberCount: Int?,
        presenceGuidance: VisitorPresenceGuidance = .none
    ) -> LumiHomeStatusContent {
        let count = enrolledMemberCount.map { "已建立 \($0) 位訪客" }
            ?? "訪客人數載入中"

        switch status {
        case .waiting:
            if presenceGuidance == .unmaskToRecognize {
                return LumiHomeStatusContent(
                    headline: "露出微笑，讓 Lumi 認出妳喔～",
                    detail: "\(count) · 請稍微拉下口罩"
                )
            }
            return LumiHomeStatusContent(
                headline: "正在等待訪客",
                detail: "\(count) · 等待中"
            )
        case .recognizing:
            return LumiHomeStatusContent(
                headline: "正在辨識訪客",
                detail: "\(count) · 辨識中"
            )
        case .known:
            return LumiHomeStatusContent(
                headline: greeting ?? "歡迎回來～",
                detail: "\(count) · 已辨識"
            )
        case .unknown:
            return LumiHomeStatusContent(
                headline: greeting ?? "嗨，歡迎妳！",
                detail: "\(count) · 未辨識"
            )
        }
    }
}

struct LumiHomeOverlay: View {
    let status: SessionSimulationModel.RecognitionDisplayStatus
    let greeting: String?
    let enrolledMemberCount: Int?
    var presenceGuidance: VisitorPresenceGuidance = .none
    let showsApplicationHints: Bool
    var calendarAutomationModel: CalendarAutomationModel? = nil
    var quickInteractionModel: QuickInteractionModel? = nil
    var isEnrollmentVoiceActive: Bool = false
    let openSettings: () -> Void

    private var showsQuickActions: Bool {
        quickInteractionModel != nil && (status == .known || status == .unknown)
    }

    private var allowsAskLumi: Bool {
        let isTrialDay = calendarAutomationModel?.activeModeBadges.contains(
            where: { $0.tone == .trial }
        ) == true
        let isSilentMode = calendarAutomationModel?.activeModeBadges.contains(
            where: { $0.tone == .silent }
        ) == true
        return !(status == .unknown && isEnrollmentVoiceActive && !isTrialDay && !isSilentMode)
    }

    private var content: LumiHomeStatusContent {
        LumiHomeStatusPresenter.content(
            for: status,
            greeting: greeting,
            enrolledMemberCount: enrolledMemberCount,
            presenceGuidance: presenceGuidance
        )
    }

    private var shouldShowStatusCaption: Bool {
        showsApplicationHints || (status == .waiting && presenceGuidance == .unmaskToRecognize)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let calendarModel = calendarAutomationModel,
                   !calendarModel.activeModeBadges.isEmpty
                {
                    HStack(spacing: 8) {
                        ForEach(calendarModel.activeModeBadges) { badge in
                            CalendarModeBadgePill(badge: badge)
                        }
                    }
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: .topLeading
                    )
                    .padding(.top, 14)
                    .padding(.leading, 16)
                }

                if let banner = activeBanner(from: calendarAutomationModel) {
                    CalendarFloatingBanner(
                        symbolName: banner.symbolName,
                        message: banner.message,
                        accentColor: banner.accentColor
                    )
                    .padding(.horizontal, 24)
                    .padding(.top, 60)
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: .top
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                } else if quickInteractionModel?.isPanelPresented != true,
                          let reply = quickInteractionModel?.replyBanner {
                    CalendarFloatingBanner(
                        symbolName: "bubble.left.fill",
                        message: reply,
                        accentColor: AvatarTokens.irisMid
                    )
                    .padding(.horizontal, 24)
                    .padding(.top, 60)
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: .top
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if shouldShowStatusCaption {
                    VStack(spacing: 7) {
                        Text(content.headline)
                            .font(.system(.title3, design: .rounded, weight: .semibold))
                            .foregroundStyle(AvatarTokens.lash)

                        Text(content.detail)
                            .font(.system(.footnote, design: .rounded, weight: .medium))
                            .foregroundStyle(AvatarTokens.lash.opacity(0.58))
                    }
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .position(
                        x: geometry.size.width / 2,
                        y: min(geometry.size.height * 0.70, geometry.size.height - 150)
                    )
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(content.headline)，\(content.detail)")
                }

                if showsQuickActions, let quickModel = quickInteractionModel {
                    if quickModel.isPanelPresented && allowsAskLumi {
                        QuickAskLumiCard(model: quickModel)
                            .padding(.horizontal, 24)
                            .position(
                                x: geometry.size.width / 2,
                                y: min(geometry.size.height * 0.79, geometry.size.height - 134)
                            )
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    } else {
                        QuickActionCapsuleBar(
                            model: quickModel,
                            showsAskLumiButton: allowsAskLumi
                        )
                            .position(
                                x: geometry.size.width / 2,
                                y: min(geometry.size.height * 0.80, geometry.size.height - 96)
                            )
                            .transition(.opacity)
                    }
                } else if let calendarModel = calendarAutomationModel,
                          calendarModel.showsTrialCoachNotifyButton
                {
                    Button {
                        Task {
                            await calendarModel.notifyCoachButtonTapped()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bell.badge.fill")
                            Text("通知場內教練")
                                .font(.system(.headline, design: .rounded, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .background(
                            Capsule()
                                .fill(AvatarTokens.irisMid)
                                .shadow(color: AvatarTokens.irisMid.opacity(0.35), radius: 10, y: 4)
                        )
                    }
                    .buttonStyle(.plain)
                    .position(
                        x: geometry.size.width / 2,
                        y: min(geometry.size.height * 0.80, geometry.size.height - 96)
                    )
                    .accessibilityIdentifier("trial-day-notify-coach")
                }

                Button(action: openSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(AvatarTokens.lash.opacity(0.72))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity,
                    alignment: .topTrailing
                )
                .padding(.top, 8)
                .padding(.trailing, 10)
                .accessibilityLabel(LumiHomeViewIntent.settingsTitle)

                SystemVolumeControlPanel()
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: .bottom
                    )
            }
            .animation(
                .easeInOut(duration: 0.25),
                value: activeBanner(from: calendarAutomationModel)?.message
            )
            .animation(
                .easeInOut(duration: 0.22),
                value: quickInteractionModel?.replyBanner
            )
            .animation(
                .easeInOut(duration: 0.22),
                value: quickInteractionModel?.isPanelPresented
            )
        }
    }

    private func activeBanner(
        from model: CalendarAutomationModel?
    ) -> (symbolName: String, message: String, accentColor: Color)? {
        guard let model else { return nil }
        if let alert = model.trialDayCoachAlertBanner {
            return ("bell.badge.fill", alert, AvatarTokens.irisMid)
        }
        if let reminder = model.coachReminderBanner,
           let broadcast = model.activeBroadcastBanner
        {
            return ("person.wave.2.fill", "\(reminder)\n\(broadcast)", Color.orange)
        }
        if let reminder = model.coachReminderBanner {
            return ("person.wave.2.fill", reminder, Color.orange)
        }
        if let broadcast = model.activeBroadcastBanner {
            return ("megaphone.fill", broadcast, AvatarTokens.irisMid)
        }
        return nil
    }
}

private struct CalendarModeBadgePill: View {
    let badge: CalendarActiveModeBadge

    private var tintColor: Color {
        switch badge.tone {
        case .silent: Color.gray
        case .trial: AvatarTokens.irisMid
        case .measurement: Color.teal
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: badge.symbolName)
                .font(.system(size: 11, weight: .semibold))
            Text(badge.label)
                .font(.system(.caption, design: .rounded, weight: .semibold))
        }
        .foregroundStyle(tintColor)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay(
                    Capsule()
                        .stroke(tintColor.opacity(0.35), lineWidth: 1)
                )
        )
    }
}

private struct CalendarFloatingBanner: View {
    let symbolName: String
    let message: String
    let accentColor: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbolName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(accentColor)
            Text(message)
                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                .foregroundStyle(AvatarTokens.lash)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(accentColor.opacity(0.3), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        )
    }
}

struct LumiHomeSettingsView: View {
    @Binding var showsApplicationHints: Bool
    let enrolledMemberCount: Int?
    let memberMemoryManagementModel: MemberMemoryManagementModel?
    let calendarAutomationModel: CalendarAutomationModel?
    let diagnosticLogExportModel: DiagnosticLogExportModel?
    let quickInteractionModel: QuickInteractionModel?
    let onConfirmDeviceReset: (@MainActor () async -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var isResetConfirmationPresented = false
    @State private var shareItem: DiagnosticLogShareItem?

    init(
        showsApplicationHints: Binding<Bool>,
        enrolledMemberCount: Int? = nil,
        memberMemoryManagementModel: MemberMemoryManagementModel? = nil,
        calendarAutomationModel: CalendarAutomationModel? = nil,
        diagnosticLogExportModel: DiagnosticLogExportModel? = nil,
        quickInteractionModel: QuickInteractionModel? = nil,
        onConfirmDeviceReset: (@MainActor () async -> Void)? = nil
    ) {
        _showsApplicationHints = showsApplicationHints
        self.enrolledMemberCount = enrolledMemberCount
        self.memberMemoryManagementModel = memberMemoryManagementModel
        self.calendarAutomationModel = calendarAutomationModel
        self.diagnosticLogExportModel = diagnosticLogExportModel
        self.quickInteractionModel = quickInteractionModel
        self.onConfirmDeviceReset = onConfirmDeviceReset
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(
                        LumiHomeViewIntent.hintsToggleTitle,
                        isOn: $showsApplicationHints
                    )
                    .tint(AvatarTokens.irisMid)
                } header: {
                    Text(LumiHomeViewIntent.displaySectionTitle)
                } footer: {
                    Text(LumiHomeViewIntent.hintsToggleDescription)
                }

                if let calendarAutomationModel {
                    CalendarAutomationSettingsSection(model: calendarAutomationModel)
                }

                if let quickInteractionModel {
                    SpeechDictationSettingsSection(model: quickInteractionModel)
                }

                if let memberMemoryManagementModel {
                    Section {
                        NavigationLink {
                            MemberMemoryManagementView(model: memberMemoryManagementModel)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.crop.circle.badge.clock")
                                    .foregroundStyle(AvatarTokens.irisMid)
                                Text(LumiHomeViewIntent.memberManagementTitle)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                if let enrolledMemberCount {
                                    Text("\(enrolledMemberCount) 位")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityIdentifier("member-memory-management-entry")
                    } header: {
                        Text(LumiHomeViewIntent.memberSectionTitle)
                    } footer: {
                        Text(LumiHomeViewIntent.memberManagementDescription)
                    }
                }

                if let diagnosticLogExportModel {
                    Section {
                        Button {
                            Task {
                                await diagnosticLogExportModel.exportLogs()
                                if case let .ready(fileURL, _) = diagnosticLogExportModel.state {
                                    shareItem = DiagnosticLogShareItem(url: fileURL)
                                }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "doc.text.magnifyingglass")
                                    .foregroundStyle(AvatarTokens.irisMid)
                                Text(
                                    diagnosticLogExportModel.state == .exporting
                                        ? LumiHomeViewIntent.exportingDiagnosticsLabel
                                        : LumiHomeViewIntent.exportDiagnosticsTitle
                                )
                                .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                if diagnosticLogExportModel.state == .exporting {
                                    ProgressView()
                                } else {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(diagnosticLogExportModel.state == .exporting)
                        .accessibilityIdentifier("export-diagnostic-logs")

                        if case let .failed(message) = diagnosticLogExportModel.state {
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    } header: {
                        Text(LumiHomeViewIntent.diagnosticsSectionTitle)
                    } footer: {
                        Text(LumiHomeViewIntent.exportDiagnosticsDescription)
                    }
                }

                if let onConfirmDeviceReset {
                    Section {
                        Button(role: .destructive) {
                            isResetConfirmationPresented = true
                        } label: {
                            Label(
                                DeviceSetupView.viewIntent.resetLabel,
                                systemImage: "key.slash"
                            )
                        }
                        .accessibilityIdentifier("device-setup-reset")
                    } header: {
                        Text(LumiHomeViewIntent.deviceSectionTitle)
                    } footer: {
                        Text(DeviceSetupView.viewIntent.resetConfirmationMessage)
                    }
                    .confirmationDialog(
                        DeviceSetupView.viewIntent.resetConfirmationTitle,
                        isPresented: $isResetConfirmationPresented,
                        titleVisibility: .visible
                    ) {
                        Button(DeviceSetupView.viewIntent.resetLabel, role: .destructive) {
                            Task {
                                dismiss()
                                await onConfirmDeviceReset()
                            }
                        }
                        Button(DeviceSetupView.viewIntent.cancelLabel, role: .cancel) {}
                    } message: {
                        Text(DeviceSetupView.viewIntent.resetConfirmationMessage)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AvatarTokens.background)
            .navigationTitle(LumiHomeViewIntent.settingsTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .sheet(
            item: $shareItem,
            onDismiss: {
                diagnosticLogExportModel?.finishSharing()
            }
        ) { item in
            DiagnosticLogShareSheet(fileURL: item.url)
        }
        .preferredColorScheme(.light)
    }
}

private struct CalendarAutomationSettingsSection: View {
    let model: CalendarAutomationModel

    private var pickerSelection: Binding<String> {
        Binding(
            get: { model.selectedCalendarTitle },
            set: { newTitle in
                Task {
                    await model.selectCalendar(title: newTitle)
                }
            }
        )
    }

    private var pickerOptions: [CalendarOptionItem] {
        var options = model.availableCalendars
        if !options.contains(where: { $0.title == model.selectedCalendarTitle }) {
            options.insert(
                CalendarOptionItem(
                    id: "selected-\(model.selectedCalendarTitle)",
                    title: model.selectedCalendarTitle,
                    sourceTitle: "預設"
                ),
                at: 0
            )
        }
        return options
    }

    var body: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "calendar.badge.clock")
                    .foregroundStyle(AvatarTokens.irisMid)
                Text("行事曆權限")
                Spacer()
                Text(model.authorizationStatus.label)
                    .font(.subheadline)
                    .foregroundStyle(
                        model.authorizationStatus == .authorized ? Color.secondary : Color.orange
                    )
            }

            if model.authorizationStatus == .notDetermined {
                Button {
                    Task {
                        await model.requestCalendarAccess()
                    }
                } label: {
                    Label("授權 Lumi 讀取行事曆", systemImage: "checkmark.shield")
                        .foregroundStyle(AvatarTokens.irisMid)
                }
            } else if model.authorizationStatus.needsSystemSettings {
                Button {
#if canImport(UIKit)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
#endif
                } label: {
                    Label("前往系統設定開啟權限", systemImage: "arrow.up.forward.app")
                        .foregroundStyle(.orange)
                }
            }

            if model.authorizationStatus == .authorized {
                Picker("指定任務行事曆", selection: pickerSelection) {
                    ForEach(pickerOptions) { option in
                        Text("\(option.title)（\(option.sourceTitle)）")
                            .tag(option.title)
                    }
                }

                Button {
                    Task {
                        await model.refresh(forceSourceRefresh: true)
                    }
                } label: {
                    HStack {
                        Label("立即重新整理行事曆", systemImage: "arrow.clockwise")
                            .foregroundStyle(AvatarTokens.irisMid)
                        Spacer()
                        if model.isRefreshing {
                            ProgressView()
                        } else if let syncedAt = model.lastSyncedAt {
                            Text(syncedAt, style: .time)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(model.isRefreshing)

                if model.todayTasks.isEmpty {
                    Text("今日無已排定的 Lumi 行事曆任務")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.todayTasks) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("[\(item.tagLabel)]")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(item.isWarning ? .orange : AvatarTokens.irisMid)
                                Text(item.timeLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(item.statusLabel)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule().fill(
                                            item.isWarning
                                                ? Color.orange.opacity(0.16)
                                                : (item.isActive
                                                    ? AvatarTokens.irisMid.opacity(0.15)
                                                    : Color.secondary.opacity(0.12))
                                        )
                                    )
                                    .foregroundStyle(
                                        item.isWarning
                                            ? Color.orange
                                            : (item.isActive ? AvatarTokens.irisMid : Color.secondary)
                                    )
                            }
                            Text(item.detail)
                                .font(.footnote)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        } header: {
            Text(LumiHomeViewIntent.calendarSectionTitle)
        } footer: {
            Text(LumiHomeViewIntent.calendarSectionDescription)
        }
        .task {
            await model.refresh(forceSourceRefresh: false)
        }
    }
}

private struct DiagnosticLogShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct DiagnosticLogShareSheet: View {
    let fileURL: URL

    var body: some View {
#if canImport(UIKit)
        ActivityViewControllerRepresentable(activityItems: [fileURL])
            .ignoresSafeArea()
#else
        ShareLink(item: fileURL)
            .padding(24)
#endif
    }
}

#if canImport(UIKit)
private struct ActivityViewControllerRepresentable: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context
    ) {}
}
#endif

private struct QuickActionCapsuleBar: View {
    let model: QuickInteractionModel
    let showsAskLumiButton: Bool

    var body: some View {
        HStack(spacing: 10) {
            actionButton(
                title: "本週來幾次",
                systemImage: "calendar",
                isPrimary: false,
                identifier: "quick-action-weekly-count"
            ) {
                Task { await model.handleWeeklyCountTapped() }
            }

            actionButton(
                title: "叫教練",
                systemImage: "bell.badge.fill",
                isPrimary: false,
                identifier: "quick-action-call-coach"
            ) {
                Task { await model.handleCallCoachTapped() }
            }

            if showsAskLumiButton {
                actionButton(
                    title: "問 Lumi",
                    systemImage: "mic.fill",
                    isPrimary: true,
                    identifier: "quick-action-ask-lumi"
                ) {
                    model.openAskLumi()
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private func actionButton(
        title: String,
        systemImage: String,
        isPrimary: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(.subheadline, design: .rounded, weight: .semibold))
            }
            .foregroundStyle(isPrimary ? Color.white : AvatarTokens.lash)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(
                Capsule()
                    .fill(isPrimary ? AvatarTokens.irisMid : Color.white.opacity(0.92))
                    .shadow(color: AvatarTokens.irisMid.opacity(isPrimary ? 0.30 : 0.12), radius: 8, y: 3)
            )
            .overlay(
                Capsule()
                    .stroke(AvatarTokens.irisMid.opacity(isPrimary ? 0 : 0.22), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}

private struct QuickAskLumiCard: View {
    let model: QuickInteractionModel

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("問 Lumi")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(AvatarTokens.lash)

                Text("剩餘 \(model.remainingTurns) / \(model.maxTurnsPerSession) 次")
                    .font(.system(.caption2, design: .rounded, weight: .semibold))
                    .foregroundStyle(AvatarTokens.irisMid)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(AvatarTokens.irisMid.opacity(0.12)))

                Spacer()

                Button {
                    model.closeAskLumi()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(AvatarTokens.lash.opacity(0.45))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("關閉問 Lumi")
            }

            if let reply = model.replyBanner {
                Text(reply)
                    .font(.system(.footnote, design: .rounded, weight: .semibold))
                    .foregroundStyle(AvatarTokens.lash)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(AvatarTokens.irisMid.opacity(0.08))
                    )
            }

            if model.isDownloadingModel {
                VStack(spacing: 4) {
                    ProgressView(value: model.modelDownloadProgress)
                        .tint(AvatarTokens.irisMid)
                        .padding(.horizontal, 12)
                    Text("正在下載繁中離線模型… \(Int((model.modelDownloadProgress * 100).rounded()))%")
                        .font(.system(.caption2, design: .rounded))
                        .foregroundStyle(AvatarTokens.lash.opacity(0.65))
                }
            } else if model.dictationAvailability?.canDownloadAsset == true {
                Button {
                    Task { await model.downloadOfflineModel() }
                } label: {
                    Label("一鍵下載繁中離線模型", systemImage: "arrow.down.circle.fill")
                        .font(.system(.caption, design: .rounded, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(AvatarTokens.irisMid))
                }
                .buttonStyle(.plain)
            }

            if let status = model.statusMessage {
                VStack(spacing: 6) {
                    Text(status)
                        .font(.system(.footnote, design: .rounded, weight: .medium))
                        .foregroundStyle(AvatarTokens.lash.opacity(0.75))
                        .multilineTextAlignment(.center)

                    if model.showsDictationGuide {
                        Text(QuickInteractionModel.dictationGuideCopy)
                            .font(.system(.caption2, design: .rounded))
                            .foregroundStyle(AvatarTokens.lash.opacity(0.60))
                            .multilineTextAlignment(.center)
                    }

                    if model.showsOpenSettingsAction {
                        #if canImport(UIKit)
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("前往系統設定", systemImage: "gearshape")
                                .font(.system(.caption, design: .rounded, weight: .semibold))
                                .foregroundStyle(AvatarTokens.irisMid)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule().fill(AvatarTokens.irisMid.opacity(0.12))
                                )
                        }
                        .buttonStyle(.plain)
                        #endif
                    }
                }
            } else if !model.liveTranscript.isEmpty {
                Text(model.liveTranscript)
                    .font(.system(.footnote, design: .rounded, weight: .semibold))
                    .foregroundStyle(AvatarTokens.lash)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            } else if model.replyBanner == nil && !model.isDownloadingModel {
                Text("點一下麥克風開始說話（全程本機離線辨識）")
                    .font(.system(.caption, design: .rounded))
                    .foregroundStyle(AvatarTokens.lash.opacity(0.55))
            }

            Button {
                Task { await model.toggleListening() }
            } label: {
                HStack(spacing: 8) {
                    if model.isSubmitting {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.85)
                        Text("思考中…")
                    } else if model.isListening {
                        Image(systemName: "stop.fill")
                        Text("說完了，送出")
                    } else {
                        Image(systemName: "mic.fill")
                        Text("點一下說話")
                    }
                }
                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .padding(.vertical, 10)
                .background(
                    Capsule()
                        .fill(model.isListening ? Color.pink : AvatarTokens.irisMid)
                )
            }
            .buttonStyle(.plain)
            .disabled(model.isSubmitting || (!model.isListening && !model.canStartAnotherTurn))
            .opacity((!model.isListening && !model.canStartAnotherTurn) ? 0.45 : 1.0)
            .accessibilityIdentifier("quick-ask-lumi-mic")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: 420)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.white.opacity(0.95))
                .shadow(color: AvatarTokens.irisMid.opacity(0.18), radius: 14, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(AvatarTokens.irisMid.opacity(0.18), lineWidth: 1)
        )
    }
}

private struct SpeechDictationSettingsSection: View {
    let model: QuickInteractionModel

    var body: some View {
        Section {
            if let availability = model.dictationAvailability {
                HStack(spacing: 12) {
                    Image(systemName: "waveform")
                        .foregroundStyle(AvatarTokens.irisMid)
                    Text("語音辨識權限")
                    Spacer()
                    Text(availability.speechPermission.label)
                        .font(.subheadline)
                        .foregroundStyle(
                            availability.speechPermission == .authorized ? Color.secondary : Color.orange
                        )
                }

                HStack(spacing: 12) {
                    Image(systemName: "mic")
                        .foregroundStyle(AvatarTokens.irisMid)
                    Text("麥克風權限")
                    Spacer()
                    Text(availability.microphonePermission.label)
                        .font(.subheadline)
                        .foregroundStyle(
                            availability.microphonePermission == .authorized ? Color.secondary : Color.orange
                        )
                }

                HStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(AvatarTokens.irisMid)
                    Text("繁中離線模型")
                    Spacer()
                    Text(availability.assetStatus.label)
                        .font(.subheadline)
                        .foregroundStyle(
                            availability.assetStatus == .installed ? Color.secondary : Color.orange
                        )
                }

                if model.isDownloadingModel {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: model.modelDownloadProgress)
                            .tint(AvatarTokens.irisMid)
                        Text("正在下載繁體中文離線語音模型… \(Int((model.modelDownloadProgress * 100).rounded()))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if availability.canDownloadAsset {
                    Button {
                        Task { await model.downloadOfflineModel() }
                    } label: {
                        Label("下載繁體中文離線模型", systemImage: "arrow.down.circle.fill")
                            .foregroundStyle(AvatarTokens.irisMid)
                    }
                }
            } else {
                Text("正在檢查離線語音辨識狀態…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            #if canImport(UIKit)
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Label("開啟 Lumi 系統設定", systemImage: "gearshape")
            }
            #endif
        } header: {
            Text("離線語音辨識（問 Lumi）")
        } footer: {
            Text("Lumi 使用 iOS 26+ SpeechAnalyzer 與 AssetInventory，可直接在 App 內下載並離線辨識繁體中文（原始錄音絕不上傳雲端）。")
        }
        .task {
            await model.refreshDictationAvailability()
        }
    }
}
