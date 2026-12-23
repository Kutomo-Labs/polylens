#if os(iOS)
import SwiftUI
import PolylensCore

// MARK: - Root

/// iPhone root: a Liquid Glass tab bar over a daily-driver Home surface and the
/// full Settings form. Both tabs share one `SettingsViewModel` instance.
///
/// Kept as two composable surfaces so a later iPad pass can re-host them in a
/// `NavigationSplitView` / top tabs without rework (see the design plan).
public struct RootTabView: View {
    enum TabItem: Hashable {
        case home
        case settings
    }

    @State private var viewModel: SettingsViewModel
    @State private var selection: TabItem = .home
    @State private var extensionStatus = SafariExtensionStatus()
    @Environment(\.scenePhase) private var scenePhase

    public init(viewModel: SettingsViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    public var body: some View {
        TabView(selection: $selection) {
            Tab("Home", systemImage: "house.fill", value: TabItem.home) {
                HomeView(viewModel: viewModel, extensionStatus: extensionStatus, selection: $selection)
            }
            Tab("Settings", systemImage: "gearshape.fill", value: TabItem.settings) {
                SettingsView(viewModel: viewModel)
            }
        }
        // Brand identity via a single global accent, not a full-bleed wash.
        .tint(PolylensPalette.iconBlue)
        // Coming back from Safari (popup changed the model or language) or from
        // Settings (extension switched on): re-read instead of showing — and
        // later saving — stale values.
        .onChange(of: scenePhase, initial: true) { _, newValue in
            if newValue == .active {
                viewModel.reload()
                extensionStatus.refresh()
            }
        }
    }
}

// MARK: - Home

/// The daily-driver surface: are you ready to translate, with which model, into
/// what language, and how much you've used. Models are switched here; adding and
/// removing them lives in Settings.
struct HomeView: View {
    let viewModel: SettingsViewModel
    let extensionStatus: SafariExtensionStatus
    @Binding var selection: RootTabView.TabItem

    @State private var showModels = false

    private enum Stage {
        case noKey
        case noModel
        case keyRejected
        case extensionOff
        /// Everything verifiable is done, but this iOS can't report whether the
        /// extension is on (before 26.2).
        case extensionUnknown
        case ready
    }

    private var stage: Stage {
        guard viewModel.hasAnyProviderKey else { return .noKey }
        guard viewModel.activeUsableModel != nil else { return .noModel }
        if viewModel.activeKeyRejected { return .keyRejected }
        switch extensionStatus.state {
        case .disabled: return .extensionOff
        case .unknown: return .extensionUnknown
        case .enabled: return .ready
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    hero
                        .listRowInsets(EdgeInsets(top: 18, leading: 18, bottom: 18, trailing: 18))
                        .listRowBackground(heroBackground)
                }

                Section("Translation") {
                    if !viewModel.usableModels.isEmpty {
                        Picker("Model", selection: Binding(
                            get: { viewModel.activeUsableModel?.id },
                            set: { if let id = $0 { viewModel.setActiveModel(id: id) } }
                        )) {
                            ForEach(viewModel.usableModels) { model in
                                Text(modelLabel(model)).tag(Optional(model.id))
                            }
                        }
                    }

                    Picker("Language", selection: Binding(
                        get: { viewModel.targetLanguage },
                        set: { viewModel.targetLanguage = $0 }
                    )) {
                        ForEach(TargetLanguage.all) { language in
                            Text(language.name).tag(language.code)
                        }
                    }
                }

                Section("Usage today") {
                    LabeledContent("Tokens used") {
                        Text(viewModel.usageBreakdown.totalDay.formatted())
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Section("How it works") {
                    SetupGuidanceRow(
                        title: "Translate a page",
                        systemImage: "safari",
                        message: "In Safari, open the page menu in the address bar, tap Polylens, then Translate Page."
                    )
                    if extensionStatus.state != .enabled {
                        SetupGuidanceRow(
                            title: "Turn on Polylens in Safari",
                            systemImage: "puzzlepiece.extension",
                            message: enableInstructions
                        )
                    }
                    SetupGuidanceRow(
                        title: "Privacy",
                        systemImage: "lock.shield",
                        message: viewModel.privacyText
                    )
                }
            }
            .adaptiveTabTitle("Polylens")
            .readableFormWidth()
            .navigationDestination(isPresented: $showModels) {
                ModelsScreen(viewModel: viewModel)
            }
        }
        .onAppear {
            viewModel.refreshUsage()
            viewModel.refreshStatus()
            extensionStatus.refresh()
        }
    }

    /// Names the provider only when two of them offer the same model id.
    private func modelLabel(_ model: SavedModel) -> String {
        let sameName = viewModel.usableModels.filter { $0.modelId == model.modelId }
        return sameName.count > 1 ? "\(model.modelId) (\(model.provider.displayName))" : model.modelId
    }

    // MARK: Hero

    @ViewBuilder
    private var hero: some View {
        switch stage {
        case .ready:
            StatusRow(systemImage: "checkmark.circle.fill", tint: .green, title: "Ready to translate")
                .font(.headline)
        case .extensionUnknown:
            StatusRow(
                systemImage: "checkmark.circle.fill",
                tint: .green,
                title: "Your model is set up",
                detail: "Make sure Polylens is also turned on in Safari. " + enableInstructions
            )
        case .keyRejected:
            VStack(alignment: .leading, spacing: 14) {
                StatusRow(
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange,
                    title: viewModel.activeProvider == .chatGPT ? "ChatGPT can't be used" : "API key rejected",
                    detail: viewModel.activeProvider == .chatGPT
                        ? "Check your ChatGPT sign-in in Settings, or switch models."
                        : "\(viewModel.activeProvider?.displayName ?? "Your provider") no longer accepts your key, so pages can't be translated. Replace the key or switch models."
                )
                heroButton("Open Settings", systemImage: "gearshape.fill") { selection = .settings }
            }
        case .noKey, .noModel, .extensionOff:
            VStack(alignment: .leading, spacing: 14) {
                Text("Finish setup")
                    .font(.headline)
                    .foregroundStyle(PolylensPalette.iconInk)

                VStack(alignment: .leading, spacing: 10) {
                    ChecklistRow(done: viewModel.hasAnyProviderKey, text: "Sign in with ChatGPT or add an API key")
                    ChecklistRow(done: viewModel.activeUsableModel != nil, text: "Add a translation model")
                    ChecklistRow(done: extensionStatus.state == .enabled, text: "Turn on Polylens in Safari")
                }

                setupAction
            }
        }
    }

    @ViewBuilder
    private var setupAction: some View {
        switch stage {
        case .noKey:
            heroButton("Set up a provider", systemImage: "gearshape.fill") { selection = .settings }
        case .noModel:
            heroButton("Add a model", systemImage: "plus.circle.fill") { showModels = true }
        case .extensionOff:
            heroButton("Open Safari Extension Settings", systemImage: "safari") {
                SafariExtensionStatus.openSafariSettings()
            }
        case .keyRejected, .extensionUnknown, .ready:
            EmptyView()
        }
    }

    private func heroButton(
        _ title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                Text(title)
            } icon: {
                // Inside a List, a Label's icon takes the accent color — blue on
                // the blue button — unless it's set explicitly.
                Image(systemName: systemImage).foregroundStyle(.white)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .tint(PolylensPalette.buttonBlue)
        .controlSize(.large)
    }

    private var heroBackground: some View {
        LinearGradient(
            colors: [
                PolylensPalette.panelBlue,
                PolylensPalette.panelBlue.opacity(0.55)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var enableInstructions: String {
        "Open Settings, tap Apps, then Safari, then Extensions, and turn on Polylens."
    }
}

/// A setup-checklist line: filled check when done, hollow circle when pending.
private struct ChecklistRow: View {
    let done: Bool
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(done ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .accessibilityLabel(done ? "Done" : "To do")
            Text(text)
                .foregroundStyle(done ? .secondary : .primary)
                .strikethrough(done, color: .secondary)
            Spacer(minLength: 0)
        }
    }
}
#endif
