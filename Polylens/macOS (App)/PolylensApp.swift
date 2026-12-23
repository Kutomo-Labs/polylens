import SwiftUI
import PolylensAppUI
import PolylensCore

@main
struct PolylensApp: App {
    @State private var viewModel: SettingsViewModel

    init() {
        HostAppBuildStamp.publish()
        // Before the view model, which reads the keys as it loads.
        KeychainAPIKeyStore.migrateLoginKeychainItems()
        _viewModel = State(initialValue: SettingsViewModel())
    }

    var body: some Scene {
        Window("Polylens", id: "main") {
            PolylensHomeView(viewModel: viewModel)
        }
        // Onboarding-card look: the in-content icon + app name are the header,
        // so the chrome title is redundant.
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .commands {
            CommandGroup(after: .appSettings) {
                Button("Open Safari Extension Settings…") {
                    SafariExtensionStatus.openSafariSettings()
                }
            }
        }

        Settings {
            PolylensSettingsTabs(viewModel: viewModel)
        }
    }
}
