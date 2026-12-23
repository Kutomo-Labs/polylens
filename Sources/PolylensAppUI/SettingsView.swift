import SwiftUI
import UniformTypeIdentifiers
import PolylensCore

#if os(iOS)
import UIKit
#endif

#if os(macOS)
import AppKit
#endif

public struct SettingsView: View {
    @State private var viewModel: SettingsViewModel

    public init(viewModel: SettingsViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    public var body: some View {
        @Bindable var viewModel = viewModel

        NavigationStack {
            Form {
                Section {
                    ChatGPTAccountRow(viewModel: viewModel)
                } header: {
                    SettingsSectionHeader(title: "ChatGPT Plan", systemImage: "person.crop.circle.fill")
                } footer: {
                    Text("Works with ChatGPT Plus and Pro. Your sign-in stays on this device and doesn't sync with iCloud.")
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
                    SettingsSectionHeader(title: "API Keys", systemImage: "key.fill")
                } footer: {
                    Text(viewModel.keyStorageText)
                }

                Section {
                    ActiveModelRow(activeModel: viewModel.activeUsableModel)

                    NavigationLink {
                        ModelsScreen(viewModel: viewModel)
                    } label: {
                        LabeledContent {
                            CountBadge(count: viewModel.savedModels.count)
                        } label: {
                            Text("All models")
                        }
                    }
                } header: {
                    SettingsSectionHeader(title: "Models", systemImage: "cpu")
                } footer: {
                    if !viewModel.hasAnyProviderKey {
                        Text("Sign in with ChatGPT or add an API key above before adding models.")
                    } else {
                        Text("Choose the model used for translation. The popup lets you switch quickly.")
                    }
                }

                Section {
                    // Target language is edited on Home, the daily surface;
                    // Settings keeps the set-once defaults. Each control carries
                    // its own explanation instead of one shared section footer.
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
                } header: {
                    SettingsSectionHeader(title: "Translation Defaults", systemImage: "character.book.closed.fill")
                }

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
                } header: {
                    SettingsSectionHeader(title: "iCloud", systemImage: "icloud.fill")
                }

                Section {
                    UsageByModelGrid(breakdown: viewModel.usageBreakdown) { row in
                        row.provider.flatMap(TranslationProvider.init(rawValue:))
                            ?? viewModel.provider(forModelId: row.model)
                    }
                } header: {
                    SettingsSectionHeader(title: "Usage", systemImage: "chart.bar.xaxis")
                } footer: {
                    if !viewModel.usageBreakdown.rows.isEmpty {
                        Text("Tokens used per model over each window.")
                    }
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

                Section {
                    BuildInfoRows()
                } header: {
                    SettingsSectionHeader(title: "About", systemImage: "info.circle.fill")
                } footer: {
                    Text("The Safari extension popup shows the same numbers. If they don't match, quit Safari from the app switcher and reopen it.")
                }
            }
            .formStyle(.grouped)
            .adaptiveTabTitle("Settings")
            .readableFormWidth()
        }
        .onAppear {
            viewModel.refreshStatus()
        }
    }
}

// MARK: - Models screen

struct ModelsScreen: View {
    let viewModel: SettingsViewModel

    var body: some View {
        Form {
            ModelsListSection(viewModel: viewModel)
        }
        .formStyle(.grouped)
        .readableFormWidth()
        .navigationTitle("Models")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

/// The saved-models list plus the add-model affordance, shared between the
/// iOS push screen and the macOS Settings "Models" tab.
struct ModelsListSection: View {
    let viewModel: SettingsViewModel
    @State private var showingAddModel = false

    private var configuredProviders: [TranslationProvider] {
        TranslationProvider.allCases.filter { viewModel.keyPresent(for: $0) }
    }

    var body: some View {
        Section {
            if viewModel.savedModels.isEmpty {
                Text(configuredProviders.isEmpty
                    ? "Set up a provider first, then add its models."
                    : "No models yet. Add one to start translating.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(viewModel.savedModels) { model in
                    ModelRow(
                        model: model,
                        isActive: viewModel.activeModel?.id == model.id,
                        verification: viewModel.modelVerification(for: model.id),
                        activate: { viewModel.setActiveModel(id: model.id) },
                        remove: { viewModel.removeModel(id: model.id) }
                    )
                }
            }

            Button {
                showingAddModel = true
            } label: {
                Label("Add model", systemImage: "plus.circle.fill")
            }
            .disabled(configuredProviders.isEmpty)
            .sheet(isPresented: $showingAddModel) {
                AddModelSheet(viewModel: viewModel, configuredProviders: configuredProviders)
            }
        } footer: {
            Text("Select a model to make it active. The popup lets you switch quickly.")
        }
    }
}

/// "Currently selected" summary row, shared between the iOS form and the
/// macOS Settings "Models" tab.
struct ActiveModelRow: View {
    let activeModel: SavedModel?

    var body: some View {
        LabeledContent("Currently selected") {
            if let active = activeModel {
                HStack(spacing: 8) {
                    Text(active.modelId)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    ProviderBadge(label: active.provider.displayName)
                }
            } else {
                Text("Not set").foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Provider key row

struct ProviderKeyRow: View {
    let provider: TranslationProvider
    let keyPresent: Bool
    let keySuffix: String?
    let verification: SettingsViewModel.APIKeyVerificationState
    let syncsKeys: Bool
    let commit: (String) -> Void
    let delete: () -> Void
    let validate: () -> Void

    @State private var apiKeyInput: String = ""
    @State private var replacingKey: Bool = false
    @State private var submittedReplacement: Bool = false
    @State private var confirmingRemoval: Bool = false
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var label: String { provider.displayName }

    private var isVerifying: Bool { verification == .verifying }

    private var showField: Bool { !keyPresent || replacingKey }

    private var trimmedInput: String {
        apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showField {
                keyField
            } else {
                configuredKey
            }

            // While a replacement is being typed, the verdict still belongs to
            // the old key, so don't show it under the new one.
            if !replacingKey || submittedReplacement {
                switch verification {
                case let .invalid(reason):
                    verificationNote(reason, color: .red)
                case let .unableToVerify(reason):
                    verificationNote("Couldn't check this key: \(reason)", color: .secondary)
                case .idle, .verifying, .valid:
                    EmptyView()
                }
            }
        }
        .onChange(of: verification) { oldValue, newValue in
            // Collapse the field back once a freshly submitted key verifies.
            if oldValue == .verifying, newValue == .valid {
                resetField()
            }
        }
        .onChange(of: keyPresent) { _, newValue in
            if !newValue {
                resetField()
            }
        }
        .confirmationDialog(
            "Remove the \(label) API key?",
            isPresented: $confirmingRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove Key", role: .destructive, action: delete)
        } message: {
            // Deletion always targets the synced copy too (see
            // `KeychainAPIKeyStore.deleteAPIKey`), even with sync now off.
            Text(syncsKeys
                ? "This also removes it from your other devices through iCloud Keychain."
                : "You'll need to enter it again to use \(label). If it was synced with iCloud earlier, it's removed from your other devices too.")
        }
    }

    private var keyField: some View {
        HStack(spacing: 12) {
            SecureField(keyPresent ? "New \(label) API key" : "\(label) API key", text: $apiKeyInput)
                .focused($focused)
                .onSubmit(commitKey)
                .disabled(isVerifying)
                .interceptPaste { providers in pasteAPIKey(from: providers) }

            #if os(macOS)
            Button {
                pasteAPIKeyFromClipboard()
            } label: {
                Image(systemName: "doc.on.clipboard")
            }
            .buttonStyle(.borderless)
            .help("Paste from clipboard")
            .accessibilityLabel("Paste \(label) API key from clipboard")
            .disabled(isVerifying)
            #endif

            if isVerifying {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Verifying API key")
            } else if !trimmedInput.isEmpty {
                Button("Save", action: commitKey)
                    .buttonStyle(.borderless)
                    .fontWeight(.semibold)
                    .accessibilityLabel("Save and verify \(label) API key")
            } else if !keyPresent {
                Link("Get a Key", destination: provider.apiKeyURL)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Get an API key from \(label)")
            }

            if replacingKey {
                Button("Cancel", action: cancelReplacing)
                    .buttonStyle(.borderless)
            }
        }
    }

    private var configuredKey: some View {
        HStack(spacing: 10) {
            // Side by side, the three texts break mid-word at accessibility
            // sizes; stack them there instead.
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    keyIdentity
                    keyStatus
                }
                Spacer(minLength: 0)
            } else {
                keyIdentity
                Spacer()
                keyStatus
            }
            Menu {
                Button {
                    replacingKey = true
                    focused = true
                } label: {
                    Label("Replace key", systemImage: "pencil")
                }
                Button {
                    validate()
                } label: {
                    Label("Check again", systemImage: "arrow.clockwise")
                }
                Button(role: .destructive) {
                    confirmingRemoval = true
                } label: {
                    Label("Remove key…", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .imageScale(.large)
                    .symbolRenderingMode(.hierarchical)
            }
            .platformMenuChrome()
            .fixedSize()
            .accessibilityLabel("\(label) key options")
            .disabled(isVerifying)
        }
    }

    @ViewBuilder
    private var keyIdentity: some View {
        Text(label)
        if let keySuffix {
            Text("····\(keySuffix)")
                .font(.footnote)
                .monospaced()
                .foregroundStyle(.secondary)
                .accessibilityLabel("Key ending in \(keySuffix)")
        }
    }

    @ViewBuilder
    private var keyStatus: some View {
        switch verification {
        case .verifying:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Verifying API key")
        case .valid:
            Label("Verified", systemImage: "checkmark.seal.fill")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(.secondary)
                .font(.footnote)
        case .invalid:
            Text("Rejected")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.red)
        case .idle, .unableToVerify:
            Text("Not checked")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func verificationNote(_ text: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
    }

    private func commitKey() {
        guard !trimmedInput.isEmpty else { return }
        submittedReplacement = replacingKey
        commit(trimmedInput)
    }

    private func cancelReplacing() {
        resetField()
        // A rejected replacement leaves its verdict on the row; re-check the
        // stored key so the row describes the key that's actually in use.
        if verification != .valid {
            validate()
        }
    }

    private func resetField() {
        apiKeyInput = ""
        replacingKey = false
        submittedReplacement = false
        focused = false
    }

    private func pasteAPIKey(from providers: [NSItemProvider]) {
        for provider in providers where provider.canLoadObject(ofClass: NSString.self) {
            _ = provider.loadObject(ofClass: NSString.self) { value, _ in
                guard let string = value as? String else { return }
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { @MainActor in
                    apiKeyInput = trimmed
                    focused = true
                }
            }
            return
        }
    }

    #if os(macOS)
    private func pasteAPIKeyFromClipboard() {
        guard let string = NSPasteboard.general.string(forType: .string) else { return }
        apiKeyInput = string.trimmingCharacters(in: .whitespacesAndNewlines)
        focused = true
    }
    #endif
}

private extension TranslationProvider {
    /// The provider's own page for creating an API key.
    var apiKeyURL: URL {
        switch self {
        case .openAI: URL(string: "https://platform.openai.com/api-keys")!
        case .gemini: URL(string: "https://aistudio.google.com/apikey")!
        case .openRouter: URL(string: "https://openrouter.ai/settings/keys")!
        case .groq: URL(string: "https://console.groq.com/keys")!
        // Signs in instead; see `ChatGPTAccountRow`.
        case .chatGPT: AppConstants.chatGPTUsageURL
        }
    }
}

// MARK: - Model row

private struct ModelRow: View {
    let model: SavedModel
    let isActive: Bool
    let verification: SettingsViewModel.ModelVerificationState
    let activate: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: activate) {
                HStack(spacing: 12) {
                    Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                        .imageScale(.large)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(isActive ? AnyShapeStyle(PolylensPalette.iconBlue) : AnyShapeStyle(.secondary))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.modelId)
                            .foregroundStyle(Color.primary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Text(model.provider.displayName)
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                        if let message = statusMessage {
                            Text(message.text)
                                .font(.footnote)
                                .foregroundStyle(message.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .multilineTextAlignment(.leading)

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isActive ? .isSelected : [])

            Menu {
                Button(role: .destructive) {
                    remove()
                } label: {
                    Label("Remove", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .imageScale(.large)
                    .symbolRenderingMode(.hierarchical)
            }
            .platformMenuChrome()
            .fixedSize()
            .accessibilityLabel("Options for \(model.modelId)")
        }
        #if os(iOS)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive, action: remove) {
                Label("Remove", systemImage: "trash")
            }
        }
        #endif
    }

    private var statusMessage: (text: String, color: Color)? {
        switch verification {
        case .checking:
            return ("Checking availability…", .secondary)
        case let .invalid(message):
            return (message, .red)
        case let .unableToVerify(message):
            return (message, .secondary)
        case let .capabilityWarning(message):
            return (message, .orange)
        case .idle, .valid:
            return nil
        }
    }
}

struct ProviderBadge: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.secondary.opacity(0.15), in: Capsule())
    }
}

private struct CountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.15), in: Capsule())
    }
}

// MARK: - Add model sheet

private struct AddModelSheet: View {
    let viewModel: SettingsViewModel
    let configuredProviders: [TranslationProvider]

    @Environment(\.dismiss) private var dismiss
    @State private var provider: TranslationProvider
    @State private var modelId: String = ""
    @State private var checking = false
    @State private var addingId: String?
    /// The last failed add, shown under the row that was tapped.
    @State private var failure: (id: String, message: String)?

    init(viewModel: SettingsViewModel, configuredProviders: [TranslationProvider]) {
        self.viewModel = viewModel
        self.configuredProviders = configuredProviders
        _provider = State(initialValue: configuredProviders.first ?? .openAI)
    }

    private var typedID: String {
        modelId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Offer the typed text itself when the list doesn't contain it: the list
    /// may have failed to load, or not include the model yet.
    private var offersTypedID: Bool {
        typedID.isValidProviderModelIdentifier && !isLoadingCatalog
            && !suggestions.contains { $0.id == typedID }
    }

    // The sheet only opens when at least one provider has a key (the "Add model"
    // button is disabled otherwise), so the picker always offers keyed providers.
    private var providerChoices: [TranslationProvider] {
        configuredProviders
    }

    private var placeholder: String { viewModel.defaultModelID(for: provider) }

    private var suggestions: [ModelCatalogEntry] {
        viewModel.suggestedModels(for: provider, matching: modelId)
    }

    private var isLoadingCatalog: Bool {
        if case .loading = viewModel.catalogLoadState(for: provider) { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Provider", selection: $provider) {
                        ForEach(providerChoices, id: \.self) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                }

                // The native search field (below the title) narrows the
                // provider's catalog; text that matches nothing can be added
                // as a model id directly.
                Section {
                    suggestionRows
                    if offersTypedID {
                        SuggestionRow(
                            title: "Add “\(typedID)”",
                            adding: addingId == typedID,
                            failure: failure?.id == typedID ? failure?.message : nil,
                            select: { commit(id: typedID) }
                        )
                    }
                } header: {
                    suggestionsHeader
                } footer: {
                    if viewModel.suggestionsAreTruncated(for: provider, matching: modelId) {
                        Text("Showing the first \(suggestions.count) models. Search to find others.")
                    }
                }
                .disabled(checking)
            }
            .formStyle(.grouped)
            .searchable(
                text: $modelId,
                placement: searchPlacement,
                prompt: Text("Search \(provider.displayName) models")
            )
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .onChange(of: modelId) { _, _ in failure = nil }
            .navigationTitle("Add Model")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(checking)
                }
            }
            .onAppear {
                viewModel.loadCatalog(for: provider)
            }
            .onChange(of: provider) { _, newValue in
                failure = nil
                viewModel.loadCatalog(for: newValue)
            }
        }
        .platformAddModelSizing()
    }

    // Pin the search field under the title on iOS so the Cancel/Add toolbar
    // stays visible (the default bottom-docked placement hid the confirm
    // button). macOS has no drawer placement, so it uses the automatic slot.
    private var searchPlacement: SearchFieldPlacement {
        #if os(iOS)
        .navigationBarDrawer(displayMode: .always)
        #else
        .automatic
        #endif
    }

    /// A real section header (title + inline refresh) marks the results panel,
    /// so the rows below keep the standard grouped-list background instead of a
    /// custom tint.
    @ViewBuilder
    private var suggestionsHeader: some View {
        HStack {
            Text("Models")
            Spacer()
            if isLoadingCatalog {
                ProgressView().controlSize(.mini)
            } else {
                Button {
                    viewModel.refreshCatalog(for: provider)
                } label: {
                    Image(systemName: "arrow.clockwise").imageScale(.small)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Refresh model list")
            }
        }
    }

    @ViewBuilder
    private var suggestionRows: some View {
        switch viewModel.catalogLoadState(for: provider) {
        case .loading where suggestions.isEmpty:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading models…").foregroundStyle(.secondary)
            }
        case let .failed(message) where suggestions.isEmpty:
            VStack(alignment: .leading, spacing: 4) {
                Text("Couldn't load the model list. Type a model id above to add it directly.")
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        default:
            if suggestions.isEmpty {
                Text(typedID.isEmpty ? "No models listed." : "No matching models.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(suggestions) { entry in
                    SuggestionRow(
                        title: entry.id,
                        warning: entry.unsupportedCapability == nil ? nil : "May not work for translation",
                        isDefault: entry.id == placeholder,
                        adding: addingId == entry.id,
                        failure: failure?.id == entry.id ? failure?.message : nil,
                        select: { commit(id: entry.id) }
                    )
                }
            }
        }
    }

    /// Adds the tapped model (picker-style: tap the row's + = add) and
    /// dismisses on success. `addingId` drives that row's in-flight spinner.
    private func commit(id: String) {
        guard id.isValidProviderModelIdentifier, !checking else { return }
        Task {
            checking = true
            addingId = id
            failure = nil
            let result = await viewModel.addModel(provider: provider, modelId: id)
            checking = false
            addingId = nil
            switch result {
            case .added:
                dismiss()
            case let .invalid(message):
                failure = (id, message)
            }
        }
    }
}

/// A tappable model. Tap = add it (picker-style), so the trailing affordance is an
/// "add" glyph — or a spinner while this row's add is in flight — rather than a
/// selection checkmark, which read as "selected but not confirmed". A failed add
/// is explained right here, not in a footer below the (long) list.
private struct SuggestionRow: View {
    let title: String
    var warning: String?
    var isDefault = false
    let adding: Bool
    let failure: String?
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if let failure {
                        note(failure, color: .red)
                    } else if let warning {
                        note(warning, color: .secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if isDefault {
                    Text("Recommended")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if adding {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "plus.circle")
                        .imageScale(.medium)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Adds this model")
    }

    private func note(_ text: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill")
                .imageScale(.small)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
    }
}

/// How many tokens one page may use before translation pauses. Presets rather
/// than a stepper: the useful range spans two orders of magnitude.
struct PageLimitPicker: View {
    @Binding var limit: Int

    private static let presets = [25_000, 50_000, 100_000, 250_000]

    /// The presets plus the current value, when it's a custom one from the old
    /// stepper — a Picker without a matching tag would render blank.
    private var options: [Int] {
        let isPreset = Self.presets.contains(limit) || limit == AppConstants.unlimitedSessionTokenLimit
        return (isPreset ? Self.presets : Self.presets + [limit]).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Picker("Limit per page", selection: $limit) {
                ForEach(options, id: \.self) { option in
                    Text("\(option.formatted()) tokens").tag(option)
                }
                Divider()
                Text("No limit").tag(AppConstants.unlimitedSessionTokenLimit)
            }
            Text("Pauses translation once a page has used this many tokens, the units your AI provider bills. Each page starts from zero, and you can resume a paused page.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Shared chrome

private struct SettingsSectionHeader: View {
    let title: String
    let systemImage: String

    var body: some View {
        #if os(iOS)
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .symbolRenderingMode(.hierarchical)
        }
        .foregroundStyle(PolylensPalette.iconBlue)
        #else
        Text(title)
        #endif
    }
}

struct SetupGuidanceRow: View {
    let title: String
    let systemImage: String
    let message: String

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: iconFrameWidth)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private var iconSize: CGFloat {
        #if os(iOS)
        21
        #else
        17
        #endif
    }

    private var iconFrameWidth: CGFloat {
        #if os(iOS)
        30
        #else
        25
        #endif
    }
}

extension View {
    @ViewBuilder
    func interceptPaste(_ handler: @escaping ([NSItemProvider]) -> Void) -> some View {
        #if os(macOS)
        self.onPasteCommand(of: [.utf8PlainText, .plainText], perform: handler)
        #else
        self
        #endif
    }

    @ViewBuilder
    func platformAddModelSizing() -> some View {
        #if os(macOS)
        self.frame(minWidth: 420, idealWidth: 460, minHeight: 240)
        #else
        self
        #endif
    }

    @ViewBuilder
    func platformMenuChrome() -> some View {
        #if os(macOS)
        // .borderlessButton is deprecated; a borderless button-style menu with
        // a hidden indicator keeps the compact icon-only affordance.
        self.menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
        #else
        self
        #endif
    }
}

struct UsageByModelGrid: View {
    let breakdown: ModelUsageBreakdown
    /// Resolves the provider for a row, falling back from the recorded value to
    /// a saved-models lookup for entries that predate provider tracking.
    let resolveProvider: (ModelUsageBreakdown.Row) -> TranslationProvider?

    var body: some View {
        if breakdown.rows.isEmpty {
            Text("No translations yet.")
                .foregroundStyle(.secondary)
        } else {
            Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("Model")
                        .gridColumnAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("24h").gridColumnAlignment(.trailing)
                    Text("7d").gridColumnAlignment(.trailing)
                    Text("30d").gridColumnAlignment(.trailing)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

                Divider().gridCellColumns(4)

                ForEach(breakdown.rows) { row in
                    GridRow {
                        ModelUsageLabel(provider: resolveProvider(row), model: row.model)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        TokenCell(row.day)
                        TokenCell(row.week)
                        TokenCell(row.month)
                    }
                }

                Divider().gridCellColumns(4)

                GridRow {
                    Text("Total")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    TokenCell(breakdown.totalDay, emphasized: true)
                    TokenCell(breakdown.totalWeek, emphasized: true)
                    TokenCell(breakdown.totalMonth, emphasized: true)
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Model id with the provider name as a caption beneath. The caption drops when
/// the provider can't be determined (a removed model on a legacy entry).
private struct ModelUsageLabel: View {
    let provider: TranslationProvider?
    let model: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(model)
                .lineLimit(1)
                .truncationMode(.middle)
            if let label = provider?.displayName {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct TokenCell: View {
    let value: Int
    let emphasized: Bool

    init(_ value: Int, emphasized: Bool = false) {
        self.value = value
        self.emphasized = emphasized
    }

    var body: some View {
        Text(value.compactTokens)
            .monospacedDigit()
            .fontWeight(emphasized ? .semibold : .regular)
            .foregroundStyle(value == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
    }
}

private extension Int {
    /// Compact token count, e.g. 430 → "430", 1_234 → "1.2K", 31_000 → "31K".
    var compactTokens: String {
        formatted(.number.notation(.compactName))
    }
}

struct BuildInfoRows: View {
    var body: some View {
        let shortVersion = infoString("CFBundleShortVersionString") ?? "?"
        let bundleVersion = infoString("CFBundleVersion") ?? "?"
        let sha = infoString("PolylensBuildSHA") ?? "—"

        Group {
            LabeledContent("Version", value: "\(shortVersion) (\(bundleVersion))")
            LabeledContent("Build", value: sha)
        }
        .font(.callout.monospacedDigit())
        .textSelection(.enabled)
    }

    private func infoString(_ key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }
}

#Preview {
    SettingsView(viewModel: SettingsViewModel())
}
