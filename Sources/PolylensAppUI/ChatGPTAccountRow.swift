import SwiftUI
import PolylensCore

#if os(iOS)
import AuthenticationServices
#endif

/// Signing in with ChatGPT, where other providers have a key field. On iOS this
/// is several form rows, so each control gets a full-width tap target.
struct ChatGPTAccountRow: View {
    @Bindable var viewModel: SettingsViewModel
    @State private var confirmingSignOut = false
    #if os(iOS)
    @State private var signInSheet = ChatGPTSignInSheet()
    #endif

    private var signedIn: Bool { viewModel.keyPresent(for: .chatGPT) }

    private var hasModel: Bool { viewModel.savedModels.contains { $0.provider == .chatGPT } }

    private var title: String {
        guard signedIn else { return "Use your ChatGPT plan" }
        return viewModel.activeProvider == .chatGPT ? "Using ChatGPT plan" : "Signed in with ChatGPT"
    }

    private var detail: String {
        if viewModel.chatGPTSignInState == .waitingForBrowser {
            #if os(iOS)
            return "Sign in and allow Polylens to use your plan."
            #else
            return "Finish signing in in your browser, and allow Polylens to use your plan."
            #endif
        }
        guard signedIn else { return "Translate with the usage included in your subscription. No API key needed." }
        let account = viewModel.chatGPTEmail ?? "Signed in"
        #if os(iOS)
        return hasModel ? account : "\(account). Add a ChatGPT model in All models to use it."
        #else
        return hasModel ? account : "\(account). Add a ChatGPT model in the Models tab to use it."
        #endif
    }

    private var problem: String? {
        if case let .failed(message) = viewModel.chatGPTSignInState { return message }
        switch viewModel.keyVerification(for: .chatGPT) {
        case let .invalid(message): return message
        case let .unableToVerify(message): return "Couldn't check your sign-in: \(message)"
        case .idle, .verifying, .valid: return nil
        }
    }

    var body: some View {
        summary
            .onChange(of: viewModel.chatGPTSignInState) { oldValue, _ in
                guard oldValue == .waitingForBrowser else { return }
                #if os(iOS)
                signInSheet.close()
                #else
                // The browser is in front when the sign-in finishes.
                NSApp.activate()
                #endif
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
        #if os(iOS)
        actions
        #endif
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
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
    }

    @ViewBuilder
    private var controls: some View {
        if viewModel.chatGPTSignInState == .waitingForBrowser {
            ProgressView().controlSize(.small)
            Button("Cancel") { viewModel.cancelChatGPTSignIn() }
                #if os(iOS)
                .buttonStyle(.borderless)
                #endif
        } else if viewModel.chatGPTSignInState == .signingOut {
            ProgressView().controlSize(.small)
        } else if signedIn {
            #if os(macOS)
            Link("Manage Usage", destination: AppConstants.chatGPTUsageURL)
            #endif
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
            .platformMenuChrome()
            .fixedSize()
            .accessibilityLabel("ChatGPT options")
        } else {
            #if os(macOS)
            if viewModel.chatGPTAccountKnown {
                Button("Use a Different Account") { signIn(newAccount: true) }
                    .buttonStyle(.link)
            }
            Button("Continue with ChatGPT") { signIn(newAccount: false) }
            #endif
        }
    }

    #if os(iOS)
    @ViewBuilder
    private var actions: some View {
        if signedIn {
            Link("Manage usage", destination: AppConstants.chatGPTUsageURL)
        } else if viewModel.chatGPTSignInState != .waitingForBrowser, viewModel.chatGPTSignInState != .signingOut {
            Button("Continue with ChatGPT") { signIn(newAccount: false) }
            if viewModel.chatGPTAccountKnown {
                Button("Use a different account") { signIn(newAccount: true) }
            }
        }
    }
    #endif

    private func signIn(newAccount: Bool) {
        #if os(iOS)
        let sheet = signInSheet
        let viewModel = viewModel
        viewModel.signInToChatGPT(newAccount: newAccount) { url in
            await sheet.open(url) { viewModel.cancelChatGPTSignIn() }
        }
        #else
        viewModel.signInToChatGPT(newAccount: newAccount) { url in
            await MainActor.run { NSWorkspace.shared.open(url) }
        }
        #endif
    }
}

#if os(iOS)
/// The system's sign-in sheet. It shares Safari's logins, can't be read by the
/// app, and keeps the app in the foreground so the loopback callback can arrive.
@MainActor
final class ChatGPTSignInSheet: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    /// `onDismiss` runs only when the user closes the sheet before it's done.
    func open(_ url: URL, onDismiss: @escaping @MainActor @Sendable () -> Void) -> Bool {
        let scheme = AppConstants.chatGPTSignInCompletionURL.scheme ?? ""
        // @Sendable, so the closure isn't assumed to be called on the main actor.
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) {
            @Sendable [weak self] completionURL, _ in
            let finished = completionURL != nil
            Task { @MainActor in
                guard let self, self.session != nil else { return }
                self.session = nil
                if !finished { onDismiss() }
            }
        }
        session.presentationContextProvider = self
        self.session = session
        guard session.start() else {
            self.session = nil
            return false
        }
        return true
    }

    func close() {
        let session = session
        self.session = nil
        session?.cancel()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow ?? ASPresentationAnchor()
    }
}
#endif
