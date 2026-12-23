import Foundation
import PolylensCore

@Observable
@MainActor
public final class SettingsViewModel {
    public enum StatusPillState: Equatable {
        case ready
        case noKey
        case unknown
    }

    public enum APIKeyVerificationState: Equatable {
        case idle
        case verifying
        case valid
        /// The provider rejected the key (or saving it failed).
        case invalid(String)
        /// A *stored* key couldn't be checked right now (offline, provider
        /// outage). Says nothing about the key itself, so it isn't an error.
        case unableToVerify(String)
    }

    public enum ModelVerificationState: Equatable {
        case idle
        case checking
        case valid
        case invalid(String)
        case unableToVerify(String)
        /// Added, but the provider catalog suggests it may not be a text model or
        /// may not support structured output. Soft-warned, not blocked.
        case capabilityWarning(String)
    }

    public enum AddModelResult: Equatable {
        case added
        case invalid(String)
    }

    public enum ChatGPTSignInState: Equatable {
        case idle
        case waitingForBrowser
        case signingOut
        case failed(String)
    }

    /// Fetch state of a provider's model catalog (drives the Add-model spinner /
    /// error footnote). Independent of whether cached entries exist: a `.failed`
    /// background refresh can coexist with a still-usable stale catalog.
    public enum CatalogLoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    /// Live, local verdict on a typed model id — drives the badge next to the
    /// Add-model field. Derived from the cached catalog without a network call.
    public enum LiveModelValidation: Equatable {
        case empty
        case invalidFormat
        case inCatalog
        case capabilityWarning(String)
        /// Nothing to assert: no catalog yet (not loaded, loading, or failed), or
        /// the id simply isn't a known entry. Not flagged — `verifyModel` on Add
        /// is the authority, and the suggestion list already shows valid options.
        case unknown
    }

    public var targetLanguage: String = Locale.preferredTargetLanguage() {
        didSet { scheduleSave() }
    }
    public var articleDetectionEnabled: Bool = true {
        didSet { scheduleSave() }
    }
    public var sessionTokenLimit: Int = AppConstants.defaultSessionTokenLimit {
        didSet { scheduleSave() }
    }
    /// Opt-in, per-device (default off). Flipping it migrates keys into/out of
    /// iCloud Keychain and starts/stops the settings mirror; see
    /// `applyICloudSyncToggle`. The `isLoading` guard keeps `load()` from
    /// re-triggering those side effects.
    public var iCloudSyncEnabled: Bool = false {
        didSet {
            guard !isLoading, oldValue != iCloudSyncEnabled else { return }
            applyICloudSyncToggle(enabled: iCloudSyncEnabled)
            scheduleSave()
        }
    }

    public var savedModels: [SavedModel] = []
    public var activeModelID: String?

    public var keyPresent: [TranslationProvider: Bool] = [:]
    /// Last four characters of each stored key, for a visual "is this the key I
    /// expect / are my devices in sync" check. `nil` when absent or too short to
    /// mask meaningfully.
    public var keySuffixes: [TranslationProvider: String] = [:]
    public var keyVerification: [TranslationProvider: APIKeyVerificationState] = [:]
    /// Keyed by `SavedModel.id`.
    public var modelVerification: [String: ModelVerificationState] = [:]

    /// Cached model catalogs for Add-model autocomplete, by provider. The UI
    /// reads these directly; freshness is tracked separately in `catalogFetchedAt`.
    public private(set) var modelCatalogEntries: [TranslationProvider: [ModelCatalogEntry]] = [:]
    public private(set) var catalogLoadState: [TranslationProvider: CatalogLoadState] = [:]

    public private(set) var chatGPTSignInState: ChatGPTSignInState = .idle
    public private(set) var chatGPTEmail: String?
    /// Signed in on this device before, so signing in again reuses that account.
    public private(set) var chatGPTAccountKnown = false
    /// Set after the first sign-in, to explain that requests use the user's plan.
    public var showsChatGPTWelcome = false

    public var lastUsage: TranslationUsage = TranslationUsage()
    public var statusMessage: String = ""
    public var sharedStoreWarning: String?

    /// Per-(provider, model) token totals over 24h / 7d / 30d, plus grand totals.
    public var usageBreakdown: ModelUsageBreakdown = .empty

    public var statusPillState: StatusPillState = .unknown

    public var privacyText: String {
        let keys = iCloudSyncEnabled
            ? "Your API keys are stored in your iCloud Keychain, end-to-end encrypted, and are never exposed to web pages."
            : "Your API keys stay on this device in Keychain and are never exposed to web pages."
        return "Polylens sends visible page text directly to your selected AI provider only after you trigger translation in Safari. " + keys
    }

    /// Where keys live, for the footer under the key fields.
    public var keyStorageText: String {
        iCloudSyncEnabled
            ? "Add an API key for each service you want to use. Keys sync between your devices through iCloud Keychain, end-to-end encrypted."
            : "Add an API key for each service you want to use. Keys are stored in Keychain on this device."
    }

    /// Saved models whose provider has a key — the ones worth switching to.
    public var usableModels: [SavedModel] {
        savedModels.filter { keyPresent(for: $0.provider) }
    }

    /// The active model's provider rejected its key, so translating will fail.
    public var activeKeyRejected: Bool {
        guard let activeProvider, keyPresent(for: activeProvider),
              case .invalid = keyVerification(for: activeProvider) else { return false }
        return true
    }

    /// The provider of the currently active model, if any.
    public var activeProvider: TranslationProvider? {
        activeModel?.provider
    }

    /// The active saved model: the pointer if it resolves, else the first saved.
    public var activeModel: SavedModel? {
        if let activeModelID, let match = savedModels.first(where: { $0.id == activeModelID }) {
            return match
        }
        return savedModels.first
    }

    public var apiKeyPresent: Bool {
        activeProvider.map { keyPresent(for: $0) } ?? false
    }

    /// At least one provider has a key — required before any model can be added.
    public var hasAnyProviderKey: Bool {
        TranslationProvider.allCases.contains { keyPresent(for: $0) }
    }

    /// Providers shown in setup UI (key rows, add-model picker). Providers in
    /// `AppConstants.providersHiddenFromSetup` are omitted unless the user
    /// already configured them — a present key or saved models grandfathers a
    /// hidden provider so an existing setup never silently disappears.
    public var visibleProviders: [TranslationProvider] {
        TranslationProvider.allCases.filter { provider in
            guard AppConstants.providersHiddenFromSetup.contains(provider) else { return true }
            return keyPresent(for: provider)
                || savedModels.contains { $0.provider == provider }
        }
    }

    /// The visible providers that are set up with an API key. ChatGPT has a
    /// sign-in row of its own.
    public var visibleKeyProviders: [TranslationProvider] {
        visibleProviders.filter { $0 != .chatGPT }
    }

    /// The active model, but only when its provider is actually usable.
    public var activeUsableModel: SavedModel? {
        guard let active = activeModel, keyPresent(for: active.provider) else { return nil }
        return active
    }

    @ObservationIgnored private let keyStores: [TranslationProvider: APIKeyStore]
    @ObservationIgnored private let clients: [TranslationProvider: TranslationClient]
    @ObservationIgnored private let chatGPTSession: ChatGPTSession
    @ObservationIgnored private var chatGPTSignInTask: Task<Void, Never>?
    @ObservationIgnored private let settingsStore: SettingsStore
    @ObservationIgnored private let iCloudSync: ICloudSettingsSync
    @ObservationIgnored private let usageLog: UsageLog
    @ObservationIgnored private var isLoading = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// The settings as last read from / written to the store. The Safari popup
    /// writes the same store, so saves only push fields that differ from this —
    /// see `mergedSettings()`.
    @ObservationIgnored private var baseline = PolylensSettings()
    @ObservationIgnored private var verifyTasks: [TranslationProvider: Task<Void, Never>] = [:]
    @ObservationIgnored private var modelVerifyTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var catalogTasks: [TranslationProvider: Task<Void, Never>] = [:]
    @ObservationIgnored private var catalogFetchedAt: [TranslationProvider: Date] = [:]

    /// Cached catalogs older than this trigger a background refresh on next access.
    @ObservationIgnored private static let catalogTTL: TimeInterval = 30 * 60
    /// Cap on models listed at once (the list filters as the user types). Sized
    /// for browsing the always-visible list, not just a few type-ahead hits,
    /// while still bounding providers with hundreds of models.
    @ObservationIgnored private static let maxSuggestions = 50

    public init(
        openAIKeyStore: APIKeyStore = KeychainAPIKeyStore.openAI(),
        geminiKeyStore: APIKeyStore = KeychainAPIKeyStore.gemini(),
        openRouterKeyStore: APIKeyStore = KeychainAPIKeyStore.openRouter(),
        groqKeyStore: APIKeyStore = KeychainAPIKeyStore.groq(),
        chatGPTSession: ChatGPTSession = ChatGPTSession(),
        openAIClient: TranslationClient = OpenAIClient(),
        geminiClient: TranslationClient = GeminiClient(),
        openRouterClient: TranslationClient = OpenRouterClient(),
        groqClient: TranslationClient = GroqClient(),
        chatGPTClient: TranslationClient? = nil,
        settingsStore: SettingsStore = UserDefaultsSettingsStore(),
        iCloudSync: ICloudSettingsSync? = nil,
        usageLog: UsageLog = UserDefaultsUsageLog()
    ) {
        self.keyStores = [
            .openAI: openAIKeyStore,
            .gemini: geminiKeyStore,
            .openRouter: openRouterKeyStore,
            .groq: groqKeyStore,
            .chatGPT: ChatGPTAccountStore(session: chatGPTSession)
        ]
        self.clients = [
            .openAI: openAIClient,
            .gemini: geminiClient,
            .openRouter: openRouterClient,
            .groq: groqClient,
            .chatGPT: chatGPTClient ?? ChatGPTClient(session: chatGPTSession)
        ]
        self.chatGPTSession = chatGPTSession
        self.settingsStore = settingsStore
        self.iCloudSync = iCloudSync
            ?? ICloudSettingsSync(settingsStore: settingsStore, baselineDefaults: .standard)
        self.usageLog = usageLog
        if !settingsStore.usingSharedStore {
            sharedStoreWarning = "Polylens couldn't open the shared settings store. The Safari extension won't see settings saved here until the App Group entitlement is restored."
        }
        load()
        // When sync is already enabled from a prior session, adopt any payload
        // another device has published, then keep listening for further changes.
        if iCloudSyncEnabled {
            self.iCloudSync.startObserving { [weak self] in
                Task { @MainActor in self?.load() }
            }
            if self.iCloudSync.pull() != nil {
                load()
            }
        }
        refreshUsage()
    }

    public func load() {
        isLoading = true
        defer { isLoading = false }
        let settings = settingsStore.load()
        targetLanguage = settings.targetLanguage
        articleDetectionEnabled = settings.articleDetectionEnabled
        sessionTokenLimit = settings.sessionTokenLimit
        iCloudSyncEnabled = settings.iCloudSyncEnabled
        savedModels = settings.savedModels
        activeModelID = settings.activeModelID ?? settings.activeModel?.id
        lastUsage = settings.lastUsage
        baseline = currentSettings()
        refreshChatGPTAccount()

        for provider in TranslationProvider.allCases {
            let key = currentKey(for: provider)
            let present = key != nil
            let suffix = Self.maskedSuffix(of: key)
            // The stored key changed or disappeared behind our back (another
            // device, through iCloud Keychain): its old verdict is meaningless.
            let wasPresent = keyPresent(for: provider)
            if wasPresent, !present || keySuffixes[provider] != suffix {
                keyVerification[provider] = .idle
            }
            keyPresent[provider] = present
            keySuffixes[provider] = suffix
            // Keep each store's write mode aligned with the loaded preference so
            // future saves land in the right (synced/device-only) Keychain bucket.
            keyStore(for: provider)?.setSynchronizationMode(iCloudSyncEnabled)
            // Re-verify any stored key whose status we haven't established this
            // session, so each provider reaches a verified state and its saved
            // models get checked.
            if present, needsVerification(keyVerification(for: provider)) {
                reverifyAPIKey(for: provider)
            }
        }
    }

    private func needsVerification(_ state: APIKeyVerificationState) -> Bool {
        switch state {
        case .idle, .unableToVerify: true
        case .verifying, .valid, .invalid: false
        }
    }

    /// Re-reads everything another process may have changed while the app was in
    /// the background: the Safari popup (model, language), usage logged by the
    /// extension, and — with sync on — other devices. Call on foreground.
    public func reload() {
        if saveTask != nil {
            persistSettingsNow()
        }
        if iCloudSyncEnabled {
            iCloudSync.pull()
        }
        load()
        refreshUsage()
        refreshStatus()
    }

    public func refreshUsage() {
        let now = Date()
        // One read of the widest window; the breakdown derives all three buckets.
        let entries = usageLog.entries(since: now.addingTimeInterval(-86_400 * 30))
        usageBreakdown = entries.modelBreakdown(now: now)
    }

    /// Best-effort provider for a usage row. Entries logged before provider
    /// tracking carry no provider; recover it by matching the recorded model id
    /// against the current saved models, but only when exactly one provider
    /// claims that id (otherwise it's ambiguous and we stay unattributed).
    public func provider(forModelId modelId: String) -> TranslationProvider? {
        let providers = Set(savedModels.filter { $0.modelId == modelId }.map(\.provider))
        return providers.count == 1 ? providers.first : nil
    }

    public func refreshStatus() {
        statusPillState = apiKeyPresent ? .ready : .noKey
    }

    // MARK: - Accessors

    public func keyPresent(for provider: TranslationProvider) -> Bool {
        keyPresent[provider] ?? false
    }

    public func keyVerification(for provider: TranslationProvider) -> APIKeyVerificationState {
        keyVerification[provider] ?? .idle
    }

    public func modelVerification(for savedModelID: String) -> ModelVerificationState {
        modelVerification[savedModelID] ?? .idle
    }

    public func currentKey(for provider: TranslationProvider) -> String? {
        (try? keyStore(for: provider)?.readAPIKey()) ?? nil
    }

    /// Masked tail of the stored key for `provider` (e.g. `cPzM`), or `nil`.
    public func keySuffix(for provider: TranslationProvider) -> String? {
        keySuffixes[provider]
    }

    /// Last four characters of a key, or `nil` if absent or shorter than four
    /// (too short to reveal without effectively showing the whole secret).
    static func maskedSuffix(of key: String?) -> String? {
        guard let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.count >= 4 else { return nil }
        return String(trimmed.suffix(4))
    }

    // MARK: - API key management

    public func commitAPIKey(_ key: String, for provider: TranslationProvider) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // Never treat an empty field as "remove": deleting is its own, confirmed
        // action, and with iCloud sync it reaches the user's other devices.
        guard !trimmed.isEmpty else { return }

        guard let client = client(for: provider), let store = keyStore(for: provider) else { return }

        statusMessage = ""
        verifyTasks[provider]?.cancel()
        keyVerification[provider] = .verifying

        verifyTasks[provider] = Task { [weak self] in
            do {
                try await client.verifyAPIKey(trimmed)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    do {
                        try store.saveAPIKey(trimmed)
                        self.keyPresent[provider] = true
                        self.keySuffixes[provider] = Self.maskedSuffix(of: trimmed)
                        self.keyVerification[provider] = .valid
                        self.invalidateCatalog(for: provider)
                        self.verifyModels(for: provider, using: trimmed)
                    } catch {
                        self.keyVerification[provider] = .invalid(error.localizedDescription)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? PolylensError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    self?.keyVerification[provider] = .invalid(message)
                    self?.resetModelVerification(for: provider)
                }
            }
        }
    }

    public func deleteAPIKey(for provider: TranslationProvider) {
        guard let store = keyStore(for: provider) else { return }
        do {
            try store.deleteAPIKey()
            providerWasRemoved(provider)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func providerWasRemoved(_ provider: TranslationProvider) {
        keyPresent[provider] = false
        keySuffixes[provider] = nil
        keyVerification[provider] = .idle
        verifyTasks[provider]?.cancel()
        verifyTasks[provider] = nil
        invalidateCatalog(for: provider)
        resetModelVerification(for: provider)
        // No confirmation message: the row visibly reverts to its empty
        // key field, which already communicates the removal.
        statusMessage = ""

        // If the active model can no longer run, move to the first model
        // whose provider still has a key.
        if activeProvider == provider,
           let fallback = savedModels.first(where: { keyPresent(for: $0.provider) }) {
            activeModelID = fallback.id
            persistSettingsNow()
        }
        refreshStatus()
    }

    // MARK: - ChatGPT account

    /// Signs in through the browser. When nothing else can translate yet, a
    /// recommended model is added so the user is ready to go.
    public func signInToChatGPT(
        newAccount: Bool = false,
        openBrowser: @escaping @Sendable (URL) async -> Bool
    ) {
        guard chatGPTSignInTask == nil else { return }
        let isFirstSignIn = !chatGPTSession.hasRegistration
        chatGPTSignInState = .waitingForBrowser
        keyVerification[.chatGPT] = .idle
        chatGPTSignInTask = Task {
            defer {
                chatGPTSignInTask = nil
                refreshChatGPTAccount()
            }
            do {
                try await chatGPTSession.signIn(newAccount: newAccount, openBrowser: openBrowser)
            } catch {
                chatGPTSignInState = Task.isCancelled ? .idle : .failed(error.localizedDescription)
                return
            }
            chatGPTSignInState = .idle
            keyPresent[.chatGPT] = true
            showsChatGPTWelcome = isFirstSignIn
            invalidateCatalog(for: .chatGPT)
            refreshStatus()
            if activeUsableModel == nil {
                await addRecommendedChatGPTModel()
            }
            reverifyAPIKey(for: .chatGPT)
        }
    }

    public func cancelChatGPTSignIn() {
        chatGPTSignInTask?.cancel()
    }

    public func signOutOfChatGPT() {
        guard chatGPTSignInTask == nil else { return }
        chatGPTSignInState = .signingOut
        chatGPTSignInTask = Task {
            defer {
                chatGPTSignInTask = nil
                refreshChatGPTAccount()
            }
            do {
                let revoked = try await chatGPTSession.signOut()
                providerWasRemoved(.chatGPT)
                chatGPTSignInState = revoked ? .idle : .failed(
                    "Signed out on this device, but ChatGPT couldn't confirm it. You can also disconnect Polylens in ChatGPT's settings."
                )
            } catch {
                chatGPTSignInState = .failed(error.localizedDescription)
            }
        }
    }

    private func addRecommendedChatGPTModel() async {
        guard let client = client(for: .chatGPT) else { return }
        // Plans differ and models get retired, so check what the account has. If
        // the list can't be loaded, the user can still add a model by hand.
        let available = (try? await client.listModels(apiKey: currentKey(for: .chatGPT) ?? "")) ?? []
        let recommended = defaultModelID(for: .chatGPT)
        guard let model = available.first(where: { $0.id == recommended }) ?? available.first else { return }
        await addModel(provider: .chatGPT, modelId: model.id)
    }

    private func refreshChatGPTAccount() {
        chatGPTEmail = chatGPTSession.email
        chatGPTAccountKnown = chatGPTSession.hasRegistration
    }

    /// Re-verifies the stored key for a provider. No-op if no key is configured.
    public func reverifyAPIKey(for provider: TranslationProvider) {
        guard let key = currentKey(for: provider),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let client = client(for: provider) else {
            return
        }
        verifyTasks[provider]?.cancel()
        keyVerification[provider] = .verifying
        verifyTasks[provider] = Task { [weak self] in
            do {
                try await client.verifyAPIKey(key)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    self.keyVerification[provider] = .valid
                    self.verifyModels(for: provider, using: key)
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? PolylensError)?.errorDescription ?? error.localizedDescription
                let rejected = switch error as? PolylensError {
                case .invalidAPIKey, .chatGPTSignInRequired, .chatGPTPlanUnavailable: true
                default: false
                }
                await MainActor.run {
                    guard let self else { return }
                    self.keyVerification[provider] = rejected ? .invalid(message) : .unableToVerify(message)
                    // An expired ChatGPT sign-in removes itself.
                    self.keyPresent[provider] = self.currentKey(for: provider) != nil
                    self.resetModelVerification(for: provider)
                    self.refreshStatus()
                }
            }
        }
    }

    /// Re-runs key + saved-model verification for a configured provider.
    public func validateProviderConfig(for provider: TranslationProvider) {
        guard let key = currentKey(for: provider),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusMessage = "Add a \(provider.displayName) API key to validate."
            return
        }
        statusMessage = ""
        reverifyAPIKey(for: provider)
    }

    // MARK: - Saved model management

    /// Verifies a model's availability *before* committing it, so a typo'd or
    /// nonexistent id is rejected rather than added and made active. A model the
    /// provider can't confirm (offline, or no key yet) is still added, flagged
    /// with a warning.
    @discardableResult
    public func addModel(provider: TranslationProvider, modelId: String) async -> AddModelResult {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isValidProviderModelIdentifier else {
            return .invalid("Enter a valid model id.")
        }

        let model = SavedModel(provider: provider, modelId: trimmed)
        let key = currentKey(for: provider)?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let key, !key.isEmpty, let client = client(for: provider) else {
            insertModel(model, verification: .unableToVerify("Add a verified \(provider.displayName) API key to check this model."))
            return .added
        }

        do {
            try await client.verifyModel(trimmed, apiKey: key)
        } catch PolylensError.invalidModel {
            return .invalid("\(trimmed) isn't available for \(provider.displayName).")
        } catch let error as PolylensError {
            if case .modelCapabilityUnsupported = error {
                insertModel(model, verification: .capabilityWarning(error.errorDescription ?? "This model may not work."))
                return .added
            }
            insertModel(model, verification: .unableToVerify("Added, but availability couldn't be checked: \(error.errorDescription ?? "")"))
            return .added
        } catch {
            insertModel(model, verification: .unableToVerify("Added, but availability couldn't be checked: \(error.localizedDescription)"))
            return .added
        }

        insertModel(model, verification: .valid)
        return .added
    }

    private func insertModel(_ model: SavedModel, verification: ModelVerificationState) {
        modelVerifyTasks[model.id]?.cancel()
        modelVerifyTasks[model.id] = nil
        if !savedModels.contains(where: { $0.id == model.id }) {
            savedModels.append(model)
        }
        activeModelID = model.id
        modelVerification[model.id] = verification
        statusMessage = ""
        persistSettingsNow()
        refreshStatus()
    }

    public func removeModel(id: String) {
        modelVerifyTasks[id]?.cancel()
        modelVerifyTasks[id] = nil
        modelVerification[id] = nil
        savedModels.removeAll { $0.id == id }

        if activeModelID == id {
            activeModelID = savedModels.first(where: { keyPresent(for: $0.provider) })?.id
                ?? savedModels.first?.id
        }
        persistSettingsNow()
        refreshStatus()
    }

    public func setActiveModel(id: String) {
        guard savedModels.contains(where: { $0.id == id }) else { return }
        activeModelID = id
        persistSettingsNow()
        refreshStatus()
    }

    // MARK: - Model catalog (Add-model autocomplete)

    public func catalogLoadState(for provider: TranslationProvider) -> CatalogLoadState {
        catalogLoadState[provider] ?? .idle
    }

    /// The provider's default/example model id, surfaced first in suggestions.
    public func defaultModelID(for provider: TranslationProvider) -> String {
        switch provider {
        case .openAI: AppConstants.defaultOpenAIModel
        case .gemini: AppConstants.defaultGeminiModel
        case .openRouter: AppConstants.defaultOpenRouterModel
        case .groq: AppConstants.defaultGroqModel
        case .chatGPT: AppConstants.defaultChatGPTModel
        }
    }

    /// Stale-while-revalidate catalog load. Serves the cache instantly; only
    /// fetches when there's nothing cached, the cache is older than the TTL, or
    /// `force` is set. A background refresh keeps showing the stale list (no
    /// spinner) and replaces it in place when it lands.
    public func loadCatalog(for provider: TranslationProvider, force: Bool = false) {
        guard let key = currentKey(for: provider)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty, let client = client(for: provider) else {
            return
        }

        let hasEntries = !(modelCatalogEntries[provider]?.isEmpty ?? true)
        if !force, hasEntries, let fetchedAt = catalogFetchedAt[provider],
           Date().timeIntervalSince(fetchedAt) < Self.catalogTTL {
            return
        }

        catalogTasks[provider]?.cancel()
        // Spinner only when there's nothing to show; background refreshes are silent.
        if !hasEntries {
            catalogLoadState[provider] = .loading
        }

        catalogTasks[provider] = Task { [weak self] in
            do {
                let entries = try await client.listModels(apiKey: key)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    self.modelCatalogEntries[provider] = entries
                    self.catalogFetchedAt[provider] = Date()
                    self.catalogLoadState[provider] = .loaded
                    self.catalogTasks[provider] = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? PolylensError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    guard let self else { return }
                    // Keep any stale entries usable; just record the failure.
                    self.catalogLoadState[provider] = .failed(message)
                    self.catalogTasks[provider] = nil
                }
            }
        }
    }

    public func refreshCatalog(for provider: TranslationProvider) {
        loadCatalog(for: provider, force: true)
    }

    /// Whether `suggestedModels` had to cut the list for this query.
    public func suggestionsAreTruncated(for provider: TranslationProvider, matching query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let entries = modelCatalogEntries[provider] ?? []
        let count = needle.isEmpty ? entries.count : entries.count { $0.id.lowercased().contains(needle) }
        return count > Self.maxSuggestions
    }

    /// Filtered, ranked suggestions for the typed query. Empty query → the whole
    /// (capped) catalog. The provider default sorts first, then alphabetical.
    public func suggestedModels(for provider: TranslationProvider, matching query: String) -> [ModelCatalogEntry] {
        let entries = modelCatalogEntries[provider] ?? []
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = needle.isEmpty ? entries : entries.filter { $0.id.lowercased().contains(needle) }

        let preferred = defaultModelID(for: provider)
        let ranked = matched.sorted { lhs, rhs in
            if lhs.id == preferred { return rhs.id != preferred }
            if rhs.id == preferred { return false }
            return lhs.id.localizedCaseInsensitiveCompare(rhs.id) == .orderedAscending
        }
        return Array(ranked.prefix(Self.maxSuggestions))
    }

    /// Local verdict on a typed id, derived from the cached catalog (no network).
    public func liveValidation(provider: TranslationProvider, modelId: String) -> LiveModelValidation {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard trimmed.isValidProviderModelIdentifier else { return .invalidFormat }
        guard let entries = modelCatalogEntries[provider], !entries.isEmpty else { return .unknown }

        guard let match = entries.first(where: { $0.id == trimmed }) else { return .unknown }
        if let gap = match.unsupportedCapability {
            let message = PolylensError.modelCapabilityUnsupported(provider: provider, capability: gap)
                .errorDescription ?? "This model may not work."
            return .capabilityWarning(message)
        }
        return .inCatalog
    }

    private func invalidateCatalog(for provider: TranslationProvider) {
        catalogTasks[provider]?.cancel()
        catalogTasks[provider] = nil
        modelCatalogEntries[provider] = nil
        catalogFetchedAt[provider] = nil
        catalogLoadState[provider] = .idle
    }

    // MARK: - Model verification

    private func verifyModels(for provider: TranslationProvider, using key: String) {
        for model in savedModels where model.provider == provider {
            verifyModel(model, using: key)
        }
    }

    private func verifyModel(_ model: SavedModel, using key: String) {
        let savedModelID = model.id
        modelVerifyTasks[savedModelID]?.cancel()

        guard model.modelId.isValidProviderModelIdentifier else {
            modelVerification[savedModelID] = .invalid("Enter a valid model id.")
            return
        }

        guard let client = client(for: model.provider) else { return }
        modelVerification[savedModelID] = .checking

        modelVerifyTasks[savedModelID] = Task { [weak self] in
            do {
                try await client.verifyModel(model.modelId, apiKey: key)
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.modelVerification[savedModelID] = .valid }
            } catch PolylensError.invalidModel {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.modelVerification[savedModelID] =
                        .invalid("\(model.modelId) isn't available for \(model.provider.displayName).")
                }
            } catch let PolylensError.modelCapabilityUnsupported(provider, capability) {
                guard !Task.isCancelled else { return }
                let message = PolylensError.modelCapabilityUnsupported(provider: provider, capability: capability)
                    .errorDescription ?? "This model may not work."
                await MainActor.run {
                    self?.modelVerification[savedModelID] = .capabilityWarning(message)
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? PolylensError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    self?.modelVerification[savedModelID] = .unableToVerify("Couldn't verify model: \(message)")
                }
            }
        }
    }

    private func resetModelVerification(for provider: TranslationProvider) {
        for model in savedModels where model.provider == provider {
            modelVerifyTasks[model.id]?.cancel()
            modelVerifyTasks[model.id] = nil
            modelVerification[model.id] = .idle
        }
    }

    // MARK: - Persistence

    private func scheduleSave() {
        guard !isLoading else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            self?.saveTask = nil
            self?.persistSettings()
        }
    }

    private func persistSettingsNow() {
        saveTask?.cancel()
        saveTask = nil
        persistSettings()
    }

    private func persistSettings() {
        for model in savedModels {
            guard model.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isValidProviderModelIdentifier else {
                statusMessage = "A saved model id is invalid."
                return
            }
        }

        let settings = mergedSettings()
        do {
            try settingsStore.save(settings)
        } catch {
            statusMessage = error.localizedDescription
            return
        }
        adopt(settings)
        // Mirror the change to the user's other devices when sync is on.
        if iCloudSyncEnabled {
            iCloudSync.push(settings)
        }
    }

    private func currentSettings() -> PolylensSettings {
        PolylensSettings(
            targetLanguage: targetLanguage,
            savedModels: savedModels,
            activeModelID: activeModelID,
            scrollTranslationEnabled: true,
            articleDetectionEnabled: articleDetectionEnabled,
            sessionTokenLimit: sessionTokenLimit,
            iCloudSyncEnabled: iCloudSyncEnabled,
            lastUsage: lastUsage
        )
    }

    /// What to write: the store's current contents plus only the fields changed
    /// in this app since `baseline`. Saving the whole in-memory snapshot would
    /// revert a language or model picked in the Safari popup in the meantime.
    private func mergedSettings() -> PolylensSettings {
        let current = currentSettings()
        var merged = settingsStore.load()
        func keepLocalChange<Value: Equatable>(_ field: WritableKeyPath<PolylensSettings, Value>) {
            if current[keyPath: field] != baseline[keyPath: field] {
                merged[keyPath: field] = current[keyPath: field]
            }
        }
        keepLocalChange(\.targetLanguage)
        keepLocalChange(\.savedModels)
        keepLocalChange(\.activeModelID)
        keepLocalChange(\.articleDetectionEnabled)
        keepLocalChange(\.sessionTokenLimit)
        keepLocalChange(\.iCloudSyncEnabled)
        return merged
    }

    /// Reflect just-saved settings in the published state without re-saving.
    private func adopt(_ settings: PolylensSettings) {
        let wasLoading = isLoading
        isLoading = true
        defer { isLoading = wasLoading }
        targetLanguage = settings.targetLanguage
        articleDetectionEnabled = settings.articleDetectionEnabled
        sessionTokenLimit = settings.sessionTokenLimit
        savedModels = settings.savedModels
        activeModelID = settings.activeModelID ?? settings.activeModel?.id
        lastUsage = settings.lastUsage
        baseline = currentSettings()
    }

    /// React to the user flipping the iCloud toggle. Enabling migrates present
    /// keys into iCloud Keychain, starts the settings mirror, then *joins* any
    /// existing synced setup (see `adoptOrSeedOnSyncEnable`). Disabling is
    /// intentionally non-destructive: it stops observing and points future key
    /// writes back at device-only storage, but leaves already-synced keys in
    /// iCloud so another opted-in device doesn't suddenly lose them.
    private func applyICloudSyncToggle(enabled: Bool) {
        if enabled {
            // Adopt iCloud's key per provider (replacing this device's local-only
            // copy) before touching settings, so the reload below reflects the
            // synced keys.
            for provider in TranslationProvider.allCases {
                try? keyStore(for: provider)?.migrateSynchronization(enabled: true)
            }
            iCloudSync.startObserving { [weak self] in
                Task { @MainActor in self?.load() }
            }
            adoptOrSeedOnSyncEnable()
            // Reflect the adopted keys + merged models (and the now-persisted
            // enabled flag) in the published state.
            load()
        } else {
            for provider in TranslationProvider.allCases {
                keyStore(for: provider)?.setSynchronizationMode(false)
            }
            iCloudSync.stopObserving()
            iCloudSync.forgetBaseline()
        }
    }

    /// Called when the user turns sync on. If another device has already
    /// published a setup, adopt it — unioning in this device's own models so
    /// nothing local is discarded — and publish the merged result so both
    /// devices converge. Only when there is *no* remote payload do we seed the
    /// cloud, and only if this device actually has models to contribute; a device
    /// with nothing to share stays a pure receiver so it never clobbers an
    /// established setup (e.g. a fresh second device that enables sync before
    /// iCloud has finished delivering the first device's payload). Every branch
    /// persists the enabled flag locally so the subsequent `load()` doesn't revert
    /// the toggle.
    private func adoptOrSeedOnSyncEnable() {
        var settings = mergedSettings()
        if let remote = iCloudSync.remotePayload() {
            let localModels = settings.savedModels
            remote.apply(to: &settings)
            settings.savedModels = SettingsViewModel.union(preferred: remote.savedModels, extras: localModels)
            try? settingsStore.save(settings)
            iCloudSync.push(settings)
        } else {
            try? settingsStore.save(settings)
            if settings.savedModels.contains(where: \.provider.syncsAcrossDevices) {
                iCloudSync.push(settings)
            }
        }
    }

    /// Ordered union of two saved-model lists by `SavedModel.id`: `preferred`
    /// first (the established/cloud order wins), then any `extras` not already
    /// present.
    static func union(preferred: [SavedModel], extras: [SavedModel]) -> [SavedModel] {
        var result = preferred
        let seen = Set(preferred.map(\.id))
        for model in extras where !seen.contains(model.id) {
            result.append(model)
        }
        return result
    }

    private func keyStore(for provider: TranslationProvider) -> APIKeyStore? {
        keyStores[provider]
    }

    private func client(for provider: TranslationProvider) -> TranslationClient? {
        clients[provider]
    }
}
