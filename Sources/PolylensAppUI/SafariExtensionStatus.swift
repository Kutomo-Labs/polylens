import SafariServices
import PolylensCore

/// Live enabled/disabled state of the Polylens Safari extension, queried via
/// SafariServices so the app shows real status instead of instructions alone.
/// iOS gained both the query and the settings deep link in 26.2; before that the
/// state stays `.unknown` and the UI falls back to written directions.
@MainActor
@Observable
public final class SafariExtensionStatus {
    public enum State: Equatable {
        case unknown
        case enabled
        case disabled
    }

    public private(set) var state: State = .unknown

    public init() {}

    #if os(macOS)
    public func refresh() {
        // Must use the async variant. The completion-handler form is imported
        // with an NS_SWIFT_UI_ACTOR (@MainActor) block, but SafariServices
        // invokes it directly on its NSXPCConnection reply queue, so the Swift 6
        // isolation check traps (_dispatch_assert_queue_fail) the moment the
        // reply arrives. The async thunk resumes a continuation instead of
        // running an isolation-checked closure, which sidesteps the bad
        // annotation entirely.
        Task {
            let state = try? await SFSafariExtensionManager.stateOfSafariExtension(
                withIdentifier: AppConstants.extensionBundleIdentifier
            )
            apply(isEnabled: state?.isEnabled)
        }
    }

    public static func openSafariSettings() {
        SFSafariApplication.showPreferencesForExtension(
            withIdentifier: AppConstants.extensionBundleIdentifier
        )
    }
    #else
    public func refresh() {
        guard #available(iOS 26.2, *) else { return }
        Task {
            let state = try? await SFSafariExtensionManager.stateOfExtension(
                withIdentifier: AppConstants.extensionBundleIdentifier
            )
            apply(isEnabled: state?.isEnabled)
        }
    }

    // Async variant for the same reason as on macOS (see `refresh`).
    public static func openSafariSettings() {
        guard #available(iOS 26.2, *) else { return }
        Task {
            try? await SFSafariSettings.openExtensionsSettings(
                forIdentifiers: [AppConstants.extensionBundleIdentifier]
            )
        }
    }
    #endif

    private func apply(isEnabled: Bool?) {
        switch isEnabled {
        case .some(true): state = .enabled
        case .some(false): state = .disabled
        case .none: state = .unknown
        }
    }
}
