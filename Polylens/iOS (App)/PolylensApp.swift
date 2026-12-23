import SwiftUI
import PolylensAppUI
import PolylensCore

@main
struct PolylensApp: App {
    @State private var viewModel = SettingsViewModel()

    init() {
        HostAppBuildStamp.publish()
    }

    var body: some Scene {
        WindowGroup {
            RootTabView(viewModel: viewModel)
        }
    }
}
