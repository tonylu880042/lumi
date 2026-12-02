import Foundation
import Testing
@testable import LumiApp

@MainActor
@Suite("Lumi home overlay")
struct LumiHomeOverlayTests {
    @Test("known visitor copy includes greeting, enrolled count, and recognition result")
    func knownVisitorCopy() {
        let content = LumiHomeStatusPresenter.content(
            for: .known,
            greeting: "Tony，歡迎回來～",
            enrolledMemberCount: 3
        )

        #expect(content.headline == "Tony，歡迎回來～")
        #expect(content.detail == "已建立 3 位訪客 · 已辨識")
    }

    @Test("masked visitor waiting state surfaces gentle unmask hint without starting interaction")
    func maskedVisitorCopy() {
        let content = LumiHomeStatusPresenter.content(
            for: .waiting,
            greeting: nil,
            enrolledMemberCount: 3,
            presenceGuidance: .unmaskToRecognize
        )

        #expect(content.headline == "露出微笑，讓 Lumi 認出妳喔～")
        #expect(content.detail == "已建立 3 位訪客 · 請稍微拉下口罩")
    }

    @Test("unknown and in-progress states never imply a known identity")
    func privacySafeNonKnownCopy() {
        #expect(
            LumiHomeStatusPresenter.content(
                for: .recognizing,
                greeting: nil,
                enrolledMemberCount: 3
            ) == LumiHomeStatusContent(
                headline: "正在辨識訪客",
                detail: "已建立 3 位訪客 · 辨識中"
            )
        )
        #expect(
            LumiHomeStatusPresenter.content(
                for: .unknown,
                greeting: "嗨，歡迎妳！",
                enrolledMemberCount: 3
            ) == LumiHomeStatusContent(
                headline: "嗨，歡迎妳！",
                detail: "已建立 3 位訪客 · 未辨識"
            )
        )
    }

    @Test("settings copy makes display hints and integrated member management explicit")
    func settingsCopy() {
        #expect(LumiHomeViewIntent.settingsTitle == "Lumi 設定")
        #expect(LumiHomeViewIntent.displaySectionTitle == "畫面顯示")
        #expect(LumiHomeViewIntent.hintsToggleTitle == "顯示辨識狀態字幕")
        #expect(
            LumiHomeViewIntent.hintsToggleDescription
                == "在 Lumi 畫面下方顯示辨識結果與已建立的訪客人數。"
        )
        #expect(LumiHomeViewIntent.memberManagementTitle == "管理已登錄會員與來店記錄")
        #expect(LumiHomeViewIntent.diagnosticsSectionTitle == "診斷紀錄")
        #expect(LumiHomeViewIntent.exportDiagnosticsTitle == "匯出診斷紀錄")
        #expect(LumiHomeViewIntent.showsHintsByDefault)
    }

    @Test("native volume control reserves a visible slider width")
    func nativeVolumeSliderWidth() {
        #expect(SystemVolumeControl.viewIntent.sliderWidth == 260)
    }

    @Test("unified settings sheet enforces light mode and integrates member management and device reset")
    func selectedDirectionStructure() throws {
        let contentSource = try source(named: "ContentView.swift")
        let overlaySource = try source(named: "LumiHomeOverlay.swift")
        let volumeSource = try source(named: "SystemVolumeControl.swift")
        let appSource = try source(named: "LumiAppApp.swift")

        #expect(contentSource.contains("LumiHomeOverlay"))
        #expect(contentSource.contains("@AppStorage"))
        #expect(contentSource.contains("resumeContinuousExperienceIfAwake"))
        #expect(overlaySource.contains("Toggle("))
        #expect(overlaySource.contains("MemberMemoryManagementView"))
        #expect(overlaySource.contains("preferredColorScheme(.light)"))
        #expect(overlaySource.contains("export-diagnostic-logs"))
        #expect(overlaySource.contains("device-setup-reset"))
        #expect(appSource.contains("RenameEnrolledMemberUseCase"))
        #expect(appSource.contains("UpdateEnrolledMemberProfileUseCase"))
        #expect(appSource.contains("onSpokenLabelUpdated"))
        #expect(appSource.contains("DeleteEnrolledMemberUseCase"))
        #expect(volumeSource.contains("MPVolumeView"))
    }

    private func source(named fileName: String) throws -> String {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("LumiApp/Sources")
            .appendingPathComponent(fileName)
        return try String(contentsOf: sourceURL, encoding: .utf8)
    }
}
