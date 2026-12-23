#if os(macOS)
import AppKit
import SwiftUI
import PolylensCore

// MARK: - Main window

/// Compact single-window home: extension status, setup state, and the two
/// actions that matter (open Safari's extension settings, open app Settings).
public struct PolylensHomeView: View {
    @State private var viewModel: SettingsViewModel
    @State private var extensionStatus = SafariExtensionStatus()
    @Environment(\.scenePhase) private var scenePhase

    public init(viewModel: SettingsViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    public var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)

            Text("Polylens")
                .font(.title.weight(.semibold))

            Text("Translate web pages in Safari with your ChatGPT plan or your own AI provider keys.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 4)

            VStack(alignment: .leading, spacing: 12) {
                extensionRow
                setupRow
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.top, 20)

            if let warning = viewModel.sharedStoreWarning {
                Text(warning)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
            }

            HStack(spacing: 10) {
                SettingsLink {
                    Text("Open Settings…")
                }
                .buttonStyle(.glass)

                Button("Open Safari Extension Settings…") {
                    SafariExtensionStatus.openSafariSettings()
                }
                .buttonStyle(.glassProminent)
            }
            .controlSize(.large)
            .padding(.top, 20)
        }
        .padding(.horizontal, 32)
        .padding(.top, 20)
        .padding(.bottom, 26)
        .frame(width: 460)
        .onAppear {
            viewModel.reload()
            extensionStatus.refresh()
        }
        // scenePhase is unreliable on macOS (it tends to stay .active while a
        // window is open), so app re-activation is the real "user came back
        // from Safari" signal.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            viewModel.reload()
            extensionStatus.refresh()
        }
        .onChange(of: scenePhase) { _, newValue in
            if newValue == .active {
                viewModel.reload()
                extensionStatus.refresh()
            }
        }
    }

    @ViewBuilder
    private var extensionRow: some View {
        switch extensionStatus.state {
        case .enabled:
            StatusRow(
                systemImage: "checkmark.circle.fill",
                tint: .green,
                title: "Extension enabled in Safari",
                detail: nil
            )
        case .disabled:
            StatusRow(
                systemImage: "exclamationmark.circle.fill",
                tint: .orange,
                title: "Extension not enabled",
                detail: "Enable Polylens in Safari's Extensions settings."
            )
        case .unknown:
            StatusRow(
                systemImage: "questionmark.circle.fill",
                tint: .secondary,
                title: "Extension status unknown",
                detail: "Open Safari and check Settings → Extensions."
            )
        }
    }

    @ViewBuilder
    private var setupRow: some View {
        if viewModel.activeKeyRejected, let provider = viewModel.activeProvider {
            StatusRow(
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                title: provider == .chatGPT ? "ChatGPT can't be used" : "API key rejected",
                detail: provider == .chatGPT
                    ? "Check your ChatGPT sign-in in Settings → Providers, or switch models."
                    : "\(provider.displayName) no longer accepts your key. Replace it in Settings → Providers, or switch models."
            )
        } else if let active = viewModel.activeUsableModel {
            StatusRow(
                systemImage: "checkmark.circle.fill",
                tint: .green,
                title: extensionStatus.state == .enabled ? "Ready to translate" : "Your model is set up",
                detail: "Using \(active.modelId) (\(active.provider.displayName))."
            )
        } else if viewModel.hasAnyProviderKey {
            StatusRow(
                systemImage: "exclamationmark.circle.fill",
                tint: .orange,
                title: "No model selected",
                detail: "Choose a model in Settings → Models."
            )
        } else {
            StatusRow(
                systemImage: "key.fill",
                tint: .orange,
                title: "No AI provider yet",
                detail: "Sign in with ChatGPT or add an API key in Settings → Providers."
            )
        }
    }
}

// MARK: - Settings scene content

// (Status rows use the shared cross-platform `StatusRow` in StatusRow.swift.)

/// Standard macOS settings window: toolbar tabs, one pane per concern.
public struct PolylensSettingsTabs: View {
    @State private var viewModel: SettingsViewModel
    @Environment(\.scenePhase) private var scenePhase

    public init(viewModel: SettingsViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    public var body: some View {
        TabView {
            Tab("Providers", systemImage: "key.fill") {
                ProvidersPane(viewModel: viewModel)
                    .frame(width: 600, height: 440)
            }
            Tab("Models", systemImage: "cpu") {
                ModelsPane(viewModel: viewModel)
                    .frame(width: 600, height: 440)
            }
            Tab("Translation", systemImage: "character.book.closed.fill") {
                TranslationPane(viewModel: viewModel)
                    .frame(width: 600, height: 280)
            }
            Tab("Sync", systemImage: "icloud") {
                SyncPane(viewModel: viewModel)
                    .frame(width: 600, height: 280)
            }
            Tab("Usage", systemImage: "chart.bar.xaxis") {
                UsagePane(viewModel: viewModel)
                    .frame(width: 600, height: 400)
            }
            Tab("About", systemImage: "info.circle") {
                AboutPane(viewModel: viewModel)
                    .frame(width: 600, height: 300)
            }
        }
        .onAppear {
            viewModel.refreshStatus()
            // macOS picks first responder after .onAppear; clear it on the
            // next runloop turn so a key TextField doesn't grab focus.
            DispatchQueue.main.async {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
        // Same scenePhase caveat as PolylensHomeView: refresh on app
        // re-activation, since scenePhase rarely transitions on macOS.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            viewModel.reload()
        }
        .onChange(of: scenePhase) { _, newValue in
            if newValue == .active {
                viewModel.reload()
            }
        }
    }
}

private struct ProvidersPane: View {
    let viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                ChatGPTAccountRow(viewModel: viewModel)
            } header: {
                Text("ChatGPT plan")
            } footer: {
                Text("Works with ChatGPT Plus and Pro. Your sign-in stays on this Mac and doesn't sync with iCloud.")
            }

            Section {
                ForEach(viewModel.visibleKeyProviders, id: \.self) { provider in
                    ProviderKeyRow(
                        provider: provider,
                        keyPresent: viewModel.keyPresent(for: provider),
                        keySuffix: viewModel.keySuffix(for: provider),
                        verification: viewModel.keyVerification(for: provider),
                        syncsKeys: viewModel.iCloudSyncEnabled,
                        commit: { viewModel.commitAPIKey($0, for: provider) },
                        delete: { viewModel.deleteAPIKey(for: provider) },
                        validate: { viewModel.validateProviderConfig(for: provider) }
                    )
                    .id(provider)
                }
            } header: {
                Text("API keys")
            } footer: {
                Text(viewModel.keyStorageText)
            }

            if let warning = viewModel.sharedStoreWarning {
                Section {
                    Text(warning)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if !viewModel.statusMessage.isEmpty {
                Section {
                    Text(viewModel.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Signing in with ChatGPT, where other providers have a key field.
private struct ChatGPTAccountRow: View {
    @Bindable var viewModel: SettingsViewModel
    @State private var confirmingSignOut = false

    private var signedIn: Bool { viewModel.keyPresent(for: .chatGPT) }

    private var hasModel: Bool { viewModel.savedModels.contains { $0.provider == .chatGPT } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                controls
            }
            if let problem {
                Label {
                    Text(problem).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.footnote)
            }
        }
        .onChange(of: viewModel.chatGPTSignInState) { oldValue, _ in
            // The browser is in front when the sign-in finishes.
            if oldValue == .waitingForBrowser { NSApp.activate() }
        }
        .alert("You're using your ChatGPT plan", isPresented: $viewModel.showsChatGPTWelcome) {
            Button("Got It") {}
        } message: {
            Text("Translations with a ChatGPT model count toward your plan's usage. You can review it and set a limit for Polylens in ChatGPT's settings.")
        }
        .confirmationDialog(
            "Sign out of ChatGPT?", isPresented: $confirmingSignOut, titleVisibility: .visible
        ) {
            Button("Sign Out", role: .destructive) { viewModel.signOutOfChatGPT() }
        } message: {
            Text("Your ChatGPT models stay in the list but can't translate until you sign in again.")
        }
    }

    private var title: String {
        guard signedIn else { return "Use your ChatGPT plan" }
        return viewModel.activeProvider == .chatGPT ? "Using ChatGPT plan" : "Signed in with ChatGPT"
    }

    private var detail: String {
        if viewModel.chatGPTSignInState == .waitingForBrowser {
            return "Finish signing in in your browser, and allow Polylens to use your plan."
        }
        guard signedIn else { return "Translate with the usage included in your subscription. No API key needed." }
        let account = viewModel.chatGPTEmail ?? "Signed in"
        return hasModel ? account : "\(account). Add a ChatGPT model in the Models tab to use it."
    }

    private var problem: String? {
        if case let .failed(message) = viewModel.chatGPTSignInState { return message }
        switch viewModel.keyVerification(for: .chatGPT) {
        case let .invalid(message): return message
        case let .unableToVerify(message): return "Couldn't check your sign-in: \(message)"
        case .idle, .verifying, .valid: return nil
        }
    }

    @ViewBuilder
    private var controls: some View {
        if viewModel.chatGPTSignInState == .waitingForBrowser {
            ProgressView().controlSize(.small)
            Button("Cancel") { viewModel.cancelChatGPTSignIn() }
        } else if viewModel.chatGPTSignInState == .signingOut {
            ProgressView().controlSize(.small)
        } else if signedIn {
            Link("Manage Usage", destination: AppConstants.chatGPTUsageURL)
            Menu {
                Button("Check Again", systemImage: "arrow.clockwise") {
                    viewModel.validateProviderConfig(for: .chatGPT)
                }
                Button("Sign Out…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                    confirmingSignOut = true
                }
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .imageScale(.large)
                    .symbolRenderingMode(.hierarchical)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("ChatGPT options")
        } else {
            if viewModel.chatGPTAccountKnown {
                Button("Use a Different Account") { signIn(newAccount: true) }
                    .buttonStyle(.link)
            }
            Button("Continue with ChatGPT") { signIn(newAccount: false) }
        }
    }

    private func signIn(newAccount: Bool) {
        viewModel.signInToChatGPT(newAccount: newAccount) { url in
            await MainActor.run { NSWorkspace.shared.open(url) }
        }
    }
}

private struct ModelsPane: View {
    let viewModel: SettingsViewModel

    var body: some View {
        Form {
            ModelsListSection(viewModel: viewModel)
        }
        .formStyle(.grouped)
    }
}

private struct TranslationPane: View {
    @State private var viewModel: SettingsViewModel

    init(viewModel: SettingsViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    var body: some View {
        @Bindable var viewModel = viewModel

        Form {
            Picker("Target language", selection: $viewModel.targetLanguage) {
                ForEach(TargetLanguage.all) { language in
                    Text(language.name).tag(language.code)
                }
            }

            Toggle(isOn: $viewModel.articleDetectionEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Translate article only")
                    Text("Translates a page’s main article and skips menus, sidebars, and comments. Turn off to translate all visible text.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            PageLimitPicker(limit: $viewModel.sessionTokenLimit)
        }
        .formStyle(.grouped)
    }
}

private struct SyncPane: View {
    @State private var viewModel: SettingsViewModel

    init(viewModel: SettingsViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    var body: some View {
        @Bindable var viewModel = viewModel

        Form {
            Section {
                Toggle(isOn: $viewModel.iCloudSyncEnabled) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Sync with iCloud")
                        Text("Keeps your models, translation defaults, and API keys in sync across your devices through your iCloud account. Keys are stored in iCloud Keychain (end-to-end encrypted) and never sent to Polylens. Turn on after you’ve set things up on one device to carry them to the rest.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } footer: {
                Text("Requires iCloud and iCloud Keychain to be enabled in System Settings. Each device keeps its own copy until you turn this on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct UsagePane: View {
    let viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                UsageByModelGrid(breakdown: viewModel.usageBreakdown) { row in
                    row.provider.flatMap(TranslationProvider.init(rawValue:))
                        ?? viewModel.provider(forModelId: row.model)
                }
            } footer: {
                if !viewModel.usageBreakdown.rows.isEmpty {
                    Text("Tokens used per model over each window.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { viewModel.refreshUsage() }
    }
}

private struct AboutPane: View {
    let viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                BuildInfoRows()
            } footer: {
                Text("The Safari extension popup shows the same numbers. If they don't match, quit Safari and reopen it.")
            }

            Section {
                SetupGuidanceRow(
                    title: "Privacy",
                    systemImage: "lock.shield",
                    message: viewModel.privacyText
                )
            }
        }
        .formStyle(.grouped)
    }
}

#Preview("Home") {
    PolylensHomeView(viewModel: SettingsViewModel())
}

#Preview("Settings") {
    PolylensSettingsTabs(viewModel: SettingsViewModel())
}
#endif
