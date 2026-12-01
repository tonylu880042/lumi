import SwiftUI
import LumiPresentation

/// The App-visible destination derived from Presentation setup state.
enum AppRootDestination: Equatable {
    case loading
    case setup(message: String?)
    case saving
    case ready
    case failure(message: String)
}

/// Pure App routing and view-intent metadata.
enum AppRootRouting {
    static func destination(for state: DeviceSetupState) -> AppRootDestination {
        switch state {
        case .loading:
            .loading
        case let .setup(message):
            .setup(message: message)
        case .saving:
            .saving
        case .ready:
            .ready
        case let .failure(message):
            .failure(message: message)
        }
    }
}

/// Reserves separate screen corners for controls over the ready Avatar.
enum AppOverlayCorner: Equatable {
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing

    var alignment: Alignment {
        switch self {
        case .topLeading:
            .topLeading
        case .topTrailing:
            .topTrailing
        case .bottomLeading:
            .bottomLeading
        case .bottomTrailing:
            .bottomTrailing
        }
    }
}

enum AppOverlayLayout {
    static let deviceSetupControl: AppOverlayCorner = .topLeading
    static let sessionControls: AppOverlayCorner = .topTrailing
    static let identityCalibrationControl: AppOverlayCorner = .bottomLeading
    static let memberMemoryControl: AppOverlayCorner = .bottomTrailing
}

/// Chooses setup/loading/failure or the already-composed session content.
///
/// The same Presentation model is retained across route changes so a semantic
/// authorization invalidation can return to setup without replacing the
/// Application controller or selecting a Mock voice implementation.
@MainActor
struct AppRootView<ReadyContent: View>: View {
    @Bindable private var setupModel: DeviceSetupModel
    private let showsFloatingResetButton: Bool
    private let readyContent: ReadyContent

    init(
        setupModel: DeviceSetupModel,
        showsFloatingResetButton: Bool = true,
        @ViewBuilder content: () -> ReadyContent
    ) {
        _setupModel = Bindable(setupModel)
        self.showsFloatingResetButton = showsFloatingResetButton
        readyContent = content()
    }

    var body: some View {
        switch AppRootRouting.destination(for: setupModel.state) {
        case .loading:
            AppRootLoadingView()
        case .setup, .saving, .failure:
            DeviceSetupView(model: setupModel)
        case .ready:
            readyDestination
        }
    }

    private var readyDestination: some View {
        ZStack(alignment: AppOverlayLayout.deviceSetupControl.alignment) {
            readyContent

#if DEBUG
            if showsFloatingResetButton {
                Button {
                    setupModel.requestReset()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .padding(16)
                .accessibilityLabel(DeviceSetupView.viewIntent.resetLabel)
                .accessibilityIdentifier("device-setup-reset")
            }
#endif
        }
#if DEBUG
        .confirmationDialog(
            DeviceSetupView.viewIntent.resetConfirmationTitle,
            isPresented: resetConfirmationBinding,
            titleVisibility: .visible
        ) {
            Button(DeviceSetupView.viewIntent.resetLabel, role: .destructive) {
                Task { await setupModel.confirmReset() }
            }
            Button(DeviceSetupView.viewIntent.cancelLabel, role: .cancel) {
                setupModel.cancelReset()
            }
        } message: {
            Text(DeviceSetupView.viewIntent.resetConfirmationMessage)
        }
#endif
    }

#if DEBUG
    private var resetConfirmationBinding: Binding<Bool> {
        Binding(
            get: { setupModel.isResetConfirmationPresented },
            set: { isPresented in
                guard !isPresented else { return }
                setupModel.cancelReset()
            }
        )
    }
#endif
}

private struct AppRootLoadingView: View {
    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
            ProgressView("正在載入裝置設定")
                .accessibilityLabel(Text("正在載入裝置設定"))
        }
        .preferredColorScheme(.light)
    }
}
