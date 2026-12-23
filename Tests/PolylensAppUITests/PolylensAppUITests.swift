import Foundation
import os
import Testing
@testable import PolylensAppUI
import PolylensCore

private final class FakeKeyStore: APIKeyStore, @unchecked Sendable {
    var stored: String?
    var saveError: Error?

    init(stored: String? = nil) { self.stored = stored }

    func readAPIKey() throws -> String? { stored }
    func saveAPIKey(_ key: String) throws {
        if let saveError { throw saveError }
        stored = key
    }
    func deleteAPIKey() throws { stored = nil }
}

private final class FakeSettingsStore: SettingsStore, @unchecked Sendable {
    var settings: PolylensSettings
    let usingSharedStore: Bool
    var saveCount = 0

    init(settings: PolylensSettings = PolylensSettings(), usingSharedStore: Bool = true) {
        self.settings = settings
        self.usingSharedStore = usingSharedStore
    }

    func load() -> PolylensSettings { settings }
    func save(_ settings: PolylensSettings) throws {
        for model in settings.savedModels {
            guard model.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isValidProviderModelIdentifier else {
                throw PolylensError.invalidModel
            }
        }
        self.settings = settings
        saveCount += 1
    }
}

private final class FakeKeyValueStore: KeyValueSyncStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    func data(forKey key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return storage[key]
    }
    func set(_ data: Data?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        storage[key] = data
    }
    func synchronize() -> Bool { true }
}

private final class FakeUsageLog: UsageLog, @unchecked Sendable {
    var stored: [UsageEntry] = []
    func append(_ entry: UsageEntry) { stored.append(entry) }
    func entries(since date: Date) -> [UsageEntry] { stored.filter { $0.timestamp >= date } }
}

private final class FakeTranslationClient: TranslationClient, @unchecked Sendable {
    var verifyError: PolylensError?
    var verifyCallCount = 0
    var modelVerifyError: PolylensError?
    var modelVerifyCallCount = 0
    var capturedModel: String?
    var capturedModelAPIKey: String?
    var catalog: [ModelCatalogEntry] = []
    var listModelsError: PolylensError?
    var listModelsCallCount = 0

    func translate(
        segments: [TranslationSegment],
        configuration: TranslationClientConfiguration
    ) async throws -> TranslationBatchResult {
        TranslationBatchResult(translations: [])
    }

    func verifyAPIKey(_ apiKey: String) async throws {
        verifyCallCount += 1
        if let verifyError { throw verifyError }
    }

    func verifyModel(_ model: String, apiKey: String) async throws {
        modelVerifyCallCount += 1
        capturedModel = model
        capturedModelAPIKey = apiKey
        if let modelVerifyError { throw modelVerifyError }
    }

    func listModels(apiKey: String) async throws -> [ModelCatalogEntry] {
        listModelsCallCount += 1
        if let listModelsError { throw listModelsError }
        return catalog
    }
}

@MainActor
private func waitFor(timeout: Duration, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("Condition not met within \(timeout)")
}

private struct OfflineTransport: HTTPTransport {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw PolylensError.networkFailure("offline")
    }
}

private func makeChatGPTSession(signedIn: Bool = false) -> ChatGPTSession {
    let credentials = #"{"hostID":"urn:uuid:test","clientID":"oaiapp_1","email":"a@example.com","accessToken":"t","refreshToken":"r","expiresAt":9999999999,"planUsageAllowed":true}"#
    return ChatGPTSession(
        store: FakeKeyStore(stored: signedIn ? credentials : nil),
        transport: OfflineTransport(),
        lockURL: FileManager.default.temporaryDirectory.appending(path: "polylens-test-\(UUID().uuidString).lock")
    )
}

@MainActor
private func makeViewModel(
    openAIKeyStore: FakeKeyStore = FakeKeyStore(),
    geminiKeyStore: FakeKeyStore = FakeKeyStore(),
    openRouterKeyStore: FakeKeyStore = FakeKeyStore(),
    groqKeyStore: FakeKeyStore = FakeKeyStore(),
    chatGPTSession: ChatGPTSession = makeChatGPTSession(),
    openAIClient: FakeTranslationClient = FakeTranslationClient(),
    geminiClient: FakeTranslationClient = FakeTranslationClient(),
    openRouterClient: FakeTranslationClient = FakeTranslationClient(),
    groqClient: FakeTranslationClient = FakeTranslationClient(),
    chatGPTClient: FakeTranslationClient = FakeTranslationClient(),
    settingsStore: FakeSettingsStore = FakeSettingsStore(),
    iCloudSync: ICloudSettingsSync? = nil,
    usageLog: FakeUsageLog = FakeUsageLog()
) -> SettingsViewModel {
    SettingsViewModel(
        openAIKeyStore: openAIKeyStore,
        geminiKeyStore: geminiKeyStore,
        openRouterKeyStore: openRouterKeyStore,
        groqKeyStore: groqKeyStore,
        chatGPTSession: chatGPTSession,
        openAIClient: openAIClient,
        geminiClient: geminiClient,
        openRouterClient: openRouterClient,
        groqClient: groqClient,
        chatGPTClient: chatGPTClient,
        settingsStore: settingsStore,
        iCloudSync: iCloudSync,
        usageLog: usageLog
    )
}

private let openAIDefaultModelID = SavedModel(provider: .openAI, modelId: AppConstants.defaultOpenAIModel).id
private let geminiDefaultModelID = SavedModel(provider: .gemini, modelId: AppConstants.defaultGeminiModel).id

private func openAIModelSettings() -> PolylensSettings {
    PolylensSettings(
        savedModels: [SavedModel(provider: .openAI, modelId: AppConstants.defaultOpenAIModel)],
        activeModelID: openAIDefaultModelID
    )
}

private func twoProviderModelSettings() -> PolylensSettings {
    PolylensSettings(
        savedModels: [
            SavedModel(provider: .openAI, modelId: AppConstants.defaultOpenAIModel),
            SavedModel(provider: .gemini, modelId: AppConstants.defaultGeminiModel)
        ],
        activeModelID: openAIDefaultModelID
    )
}

@MainActor
@Suite("Settings view model")
struct SettingsViewModelTests {
    @Test("load() populates fields from injected stores")
    func loadPopulatesFields() {
        let models = [
            SavedModel(provider: .openAI, modelId: "gpt-5.4-mini"),
            SavedModel(provider: .openRouter, modelId: "anthropic/claude-3.7-sonnet")
        ]
        let store = FakeSettingsStore(settings: PolylensSettings(
            targetLanguage: "DE",
            savedModels: models,
            activeModelID: models[1].id,
            articleDetectionEnabled: false,
            sessionTokenLimit: 12_000,
            lastUsage: TranslationUsage(inputTokens: 5, outputTokens: 2, totalTokens: 7)
        ))
        let viewModel = makeViewModel(
            openRouterKeyStore: FakeKeyStore(stored: "or-x"),
            settingsStore: store
        )

        #expect(viewModel.targetLanguage == "DE")
        #expect(viewModel.savedModels == models)
        #expect(viewModel.activeModel?.modelId == "anthropic/claude-3.7-sonnet")
        #expect(viewModel.articleDetectionEnabled == false)
        #expect(viewModel.sessionTokenLimit == 12_000)
        #expect(viewModel.lastUsage.totalTokens == 7)
        #expect(viewModel.keyPresent(for: .openRouter) == true)
        #expect(viewModel.apiKeyPresent == true)
    }

    @Test("exposes the last four characters of a stored key, masking short keys")
    func keySuffixReflectsStoredKey() {
        let viewModel = makeViewModel(
            openAIKeyStore: FakeKeyStore(stored: "sk-abcdEFGHcPzM"),
            geminiKeyStore: FakeKeyStore(stored: "abc") // too short to reveal safely
        )

        #expect(viewModel.keySuffix(for: .openAI) == "cPzM")
        #expect(viewModel.keySuffix(for: .gemini) == nil)
        #expect(viewModel.keySuffix(for: .groq) == nil) // no key stored
    }

    @Test("keySuffix updates on commit and clears on delete")
    func keySuffixUpdatesOnCommitAndDelete() async throws {
        let viewModel = makeViewModel()
        viewModel.commitAPIKey("sk-live-XXXXwxyz", for: .openAI)
        try await waitFor(timeout: .seconds(1)) { viewModel.keyVerification(for: .openAI) == .valid }

        #expect(viewModel.keySuffix(for: .openAI) == "wxyz")

        viewModel.deleteAPIKey(for: .openAI)
        #expect(viewModel.keySuffix(for: .openAI) == nil)
    }

    @Test("maskedSuffix trims whitespace and requires at least four characters")
    func maskedSuffixRules() {
        #expect(SettingsViewModel.maskedSuffix(of: "  wxyz  ") == "wxyz")
        #expect(SettingsViewModel.maskedSuffix(of: "xyz") == nil)
        #expect(SettingsViewModel.maskedSuffix(of: "") == nil)
        #expect(SettingsViewModel.maskedSuffix(of: nil) == nil)
    }

    @Test("refreshStatus reflects active provider key presence")
    func refreshStatusReflectsKey() {
        let viewModel = makeViewModel(
            openAIKeyStore: FakeKeyStore(stored: "sk-x"),
            settingsStore: FakeSettingsStore(settings: openAIModelSettings())
        )

        viewModel.refreshStatus()
        #expect(viewModel.statusPillState == .ready)

        viewModel.keyPresent[.openAI] = false
        viewModel.refreshStatus()
        #expect(viewModel.statusPillState == .noKey)
    }

    @Test("signing out of ChatGPT keeps its models and falls back to a usable one")
    func chatGPTSignOut() async throws {
        let plan = SavedModel(provider: .chatGPT, modelId: AppConstants.defaultChatGPTModel)
        let gemini = SavedModel(provider: .gemini, modelId: "gemini-x")
        let viewModel = makeViewModel(
            geminiKeyStore: FakeKeyStore(stored: "key"),
            chatGPTSession: makeChatGPTSession(signedIn: true),
            settingsStore: FakeSettingsStore(settings: PolylensSettings(savedModels: [plan, gemini], activeModelID: plan.id))
        )
        #expect(viewModel.activeUsableModel == plan)
        #expect(viewModel.chatGPTEmail == "a@example.com")
        #expect(!viewModel.visibleKeyProviders.contains(.chatGPT))

        viewModel.signOutOfChatGPT()
        try await waitFor(timeout: .seconds(5)) { !viewModel.keyPresent(for: .chatGPT) }

        #expect(viewModel.savedModels == [plan, gemini])
        #expect(viewModel.activeUsableModel == gemini)
        #expect(viewModel.chatGPTAccountKnown)
        // The transport is offline, so OpenAI never confirmed.
        guard case .failed = viewModel.chatGPTSignInState else {
            Issue.record("An unconfirmed sign-out should be reported")
            return
        }
    }

    @Test("a ChatGPT sign-in that can't open the browser reports why and can be retried")
    func chatGPTSignInFailure() async throws {
        let viewModel = makeViewModel()
        viewModel.signInToChatGPT { _ in false }
        #expect(viewModel.chatGPTSignInState == .waitingForBrowser)
        try await waitFor(timeout: .seconds(5)) { viewModel.chatGPTSignInState != .waitingForBrowser }
        #expect(viewModel.chatGPTSignInState == .failed("Your browser couldn't be opened."))
        #expect(!viewModel.keyPresent(for: .chatGPT))
    }

    @Test("canceling a ChatGPT sign-in returns to the start without an error")
    func chatGPTSignInCancel() async throws {
        let viewModel = makeViewModel()
        let opened = OSAllocatedUnfairLock(initialState: false)
        viewModel.signInToChatGPT { _ in
            opened.withLock { $0 = true }
            return true
        }
        try await waitFor(timeout: .seconds(5)) { opened.withLock { $0 } }
        viewModel.cancelChatGPTSignIn()
        try await waitFor(timeout: .seconds(5)) { viewModel.chatGPTSignInState == .idle }
    }

    @Test("visibleProviders hides setup-hidden providers unless grandfathered")
    func visibleProvidersGrandfathering() {
        // Sanity-check the flag this feature rides on; if the set is emptied
        // to relaunch OpenRouter, this test should be updated or removed.
        #expect(AppConstants.providersHiddenFromSetup == [.openRouter])

        // Fresh install: no key, no saved models → OpenRouter hidden.
        let fresh = makeViewModel()
        #expect(!fresh.visibleProviders.contains(.openRouter))
        #expect(fresh.visibleProviders.contains(.openAI))

        // Existing key grandfathers the provider in.
        let keyed = makeViewModel(openRouterKeyStore: FakeKeyStore(stored: "or-x"))
        #expect(keyed.visibleProviders.contains(.openRouter))

        // Saved models grandfather it in even without a key (key deleted, but
        // the configured models must stay visible and manageable).
        let models = [SavedModel(provider: .openRouter, modelId: "anthropic/claude-3.7-sonnet")]
        let saved = makeViewModel(
            settingsStore: FakeSettingsStore(settings: PolylensSettings(
                savedModels: models,
                activeModelID: models[0].id
            ))
        )
        #expect(saved.visibleProviders.contains(.openRouter))
    }

    @Test("refreshUsage aggregates entries by time window")
    func refreshUsageBuckets() {
        let usageLog = FakeUsageLog()
        let now = Date()
        usageLog.stored = [
            UsageEntry(timestamp: now.addingTimeInterval(-3_600), totalTokens: 100, model: "gpt-5.4-mini", provider: "openai"),
            UsageEntry(timestamp: now.addingTimeInterval(-4 * 86_400), totalTokens: 50, model: "gpt-5.4-mini", provider: "openai"),
            UsageEntry(timestamp: now.addingTimeInterval(-20 * 86_400), totalTokens: 25, model: "gpt-5.4-mini", provider: "openai")
        ]
        let viewModel = makeViewModel(usageLog: usageLog)

        viewModel.refreshUsage()

        #expect(viewModel.usageBreakdown.totalDay == 100)
        #expect(viewModel.usageBreakdown.totalWeek == 150)
        #expect(viewModel.usageBreakdown.totalMonth == 175)

        let rows = viewModel.usageBreakdown.rows
        #expect(rows.count == 1)
        #expect(rows.first?.model == "gpt-5.4-mini")
        #expect(rows.first?.provider == "openai")
        #expect(rows.first?.day == 100)
        #expect(rows.first?.week == 150)
        #expect(rows.first?.month == 175)
    }

    @Test("refreshUsage groups separately per provider and model")
    func refreshUsagePerModel() {
        let usageLog = FakeUsageLog()
        let now = Date()
        usageLog.stored = [
            UsageEntry(timestamp: now.addingTimeInterval(-3_600), totalTokens: 300, model: "gpt-5.4-mini", provider: "openai"),
            UsageEntry(timestamp: now.addingTimeInterval(-3_600), totalTokens: 80, model: "gemini-3-flash-preview", provider: "gemini"),
            UsageEntry(timestamp: now.addingTimeInterval(-2 * 86_400), totalTokens: 120, model: "gemini-3-flash-preview", provider: "gemini")
        ]
        let viewModel = makeViewModel(usageLog: usageLog)

        viewModel.refreshUsage()

        let rows = viewModel.usageBreakdown.rows
        #expect(rows.count == 2)
        // Sorted by 30-day tokens descending: gemini (200) before openai (300)? No —
        // openai 300 > gemini 200, so openai is first.
        #expect(rows[0].model == "gpt-5.4-mini")
        #expect(rows[0].month == 300)
        #expect(rows[0].day == 300)
        #expect(rows[1].model == "gemini-3-flash-preview")
        #expect(rows[1].month == 200)
        #expect(rows[1].day == 80)
        #expect(viewModel.usageBreakdown.totalMonth == 500)
    }

    @Test("commitAPIKey saves only after verification succeeds")
    func commitAPIKeySavesAfterVerify() async throws {
        let keyStore = FakeKeyStore()
        let viewModel = makeViewModel(openAIKeyStore: keyStore)

        viewModel.statusMessage = "stale"
        viewModel.commitAPIKey("  sk-fresh  ", for: .openAI)
        try await waitFor(timeout: .seconds(1)) { viewModel.keyVerification(for: .openAI) == .valid }

        #expect(viewModel.keyPresent(for: .openAI) == true)
        #expect(viewModel.statusMessage == "")
        #expect(keyStore.stored == "sk-fresh")
    }

    @Test("commitAPIKey does not save when verification fails")
    func commitAPIKeyHoldsBackOnInvalid() async throws {
        let keyStore = FakeKeyStore()
        let client = FakeTranslationClient()
        client.verifyError = .invalidAPIKey
        let viewModel = makeViewModel(openAIKeyStore: keyStore, openAIClient: client)

        viewModel.commitAPIKey("sk-bad", for: .openAI)
        try await waitFor(timeout: .seconds(1)) {
            if case .invalid = viewModel.keyVerification(for: .openAI) { return true }
            return false
        }

        #expect(viewModel.keyPresent(for: .openAI) == false)
        #expect(keyStore.stored == nil)
    }

    @Test("commitAPIKey ignores whitespace-only input")
    func commitAPIKeyIgnoresBlank() {
        let viewModel = makeViewModel()

        viewModel.commitAPIKey("   ", for: .openAI)

        #expect(viewModel.keyPresent(for: .openAI) == false)
    }

    @Test("commitAPIKey with empty input never removes the stored key")
    func commitAPIKeyEmptyKeepsStoredKey() async throws {
        let keyStore = FakeKeyStore(stored: "sk-existing")
        let client = FakeTranslationClient()
        let viewModel = makeViewModel(openAIKeyStore: keyStore, openAIClient: client)
        try await waitFor(timeout: .seconds(1)) { viewModel.keyVerification(for: .openAI) == .valid }
        let verifyCallsBefore = client.verifyCallCount

        viewModel.commitAPIKey("", for: .openAI)

        #expect(keyStore.stored == "sk-existing")
        #expect(viewModel.keyPresent(for: .openAI) == true)
        #expect(client.verifyCallCount == verifyCallsBefore)
    }

    @Test("a stored key the provider rejects reads as invalid; an outage does not")
    func storedKeyVerdicts() async throws {
        let rejecting = FakeTranslationClient()
        rejecting.verifyError = .invalidAPIKey
        let offline = FakeTranslationClient()
        offline.verifyError = .networkFailure("offline")
        let viewModel = makeViewModel(
            openAIKeyStore: FakeKeyStore(stored: "sk-revoked"),
            groqKeyStore: FakeKeyStore(stored: "gsk-fine"),
            openAIClient: rejecting,
            groqClient: offline,
            settingsStore: FakeSettingsStore(settings: PolylensSettings(
                savedModels: [SavedModel(provider: .openAI, modelId: "m")]
            ))
        )
        try await waitFor(timeout: .seconds(1)) {
            if case .invalid = viewModel.keyVerification(for: .openAI),
               case .unableToVerify = viewModel.keyVerification(for: .groq) { return true }
            return false
        }
        #expect(viewModel.activeKeyRejected)
    }

    @Test("reload picks up changes the Safari popup made")
    func reloadReadsPopupChanges() {
        let store = FakeSettingsStore(settings: PolylensSettings(targetLanguage: "EN-US"))
        let viewModel = makeViewModel(settingsStore: store)

        store.settings.targetLanguage = "FI"
        viewModel.reload()

        #expect(viewModel.targetLanguage == "FI")
    }

    @Test("saving an app edit keeps fields the popup changed meanwhile")
    func savePreservesPopupChanges() {
        let models = [SavedModel(provider: .openAI, modelId: "a"), SavedModel(provider: .openAI, modelId: "b")]
        let store = FakeSettingsStore(settings: PolylensSettings(
            targetLanguage: "EN-US", savedModels: models, activeModelID: models[0].id
        ))
        let viewModel = makeViewModel(settingsStore: store)

        store.settings.targetLanguage = "FI"
        store.settings.lastUsage = TranslationUsage(totalTokens: 7)
        viewModel.setActiveModel(id: models[1].id)

        #expect(store.settings.activeModelID == models[1].id)
        #expect(store.settings.targetLanguage == "FI")
        #expect(store.settings.lastUsage.totalTokens == 7)
        #expect(viewModel.targetLanguage == "FI")
    }

    @Test("reload with sync on publishes a popup change instead of reverting it")
    func reloadSyncsPopupChange() {
        let store = FakeSettingsStore(settings: PolylensSettings(
            targetLanguage: "EN-US", savedModels: [SavedModel(provider: .openAI, modelId: "a")]
        ))
        let sync = ICloudSettingsSync(store: FakeKeyValueStore(), settingsStore: store)
        let viewModel = makeViewModel(settingsStore: store, iCloudSync: sync)
        viewModel.iCloudSyncEnabled = true

        store.settings.targetLanguage = "FI"
        viewModel.reload()

        #expect(viewModel.targetLanguage == "FI")
        #expect(sync.remotePayload()?.targetLanguage == "FI")
    }

    @Test("deleteAPIKey clears key state")
    func deleteAPIKeyClears() {
        let viewModel = makeViewModel(openAIKeyStore: FakeKeyStore(stored: "sk-x"))

        #expect(viewModel.keyPresent(for: .openAI) == true)

        viewModel.deleteAPIKey(for: .openAI)

        #expect(viewModel.keyPresent(for: .openAI) == false)
    }

    @Test("deleteAPIKey moves the active model to a provider that still has a key")
    func deleteAPIKeyReassignsActive() {
        let viewModel = makeViewModel(
            openAIKeyStore: FakeKeyStore(stored: "sk-openai"),
            geminiKeyStore: FakeKeyStore(stored: "sk-gemini"),
            settingsStore: FakeSettingsStore(settings: twoProviderModelSettings())
        )
        viewModel.setActiveModel(id: openAIDefaultModelID)

        viewModel.deleteAPIKey(for: .openAI)

        #expect(viewModel.activeModel?.provider == .gemini)
    }

    @Test("addModel verifies, adds, and activates a valid model")
    func addModelAddsActivatesVerifies() async {
        let client = FakeTranslationClient()
        let store = FakeSettingsStore()
        let viewModel = makeViewModel(
            openRouterKeyStore: FakeKeyStore(stored: "or-key"),
            openRouterClient: client,
            settingsStore: store
        )

        let result = await viewModel.addModel(provider: .openRouter, modelId: "  anthropic/claude-3.7-sonnet  ")
        let newID = SavedModel(provider: .openRouter, modelId: "anthropic/claude-3.7-sonnet").id

        #expect(result == .added)
        #expect(viewModel.savedModels.contains { $0.id == newID })
        #expect(viewModel.activeModel?.id == newID)
        #expect(store.settings.savedModels.contains { $0.id == newID })
        #expect(viewModel.modelVerification(for: newID) == .valid)
        #expect(client.capturedModel == "anthropic/claude-3.7-sonnet")
        #expect(client.capturedModelAPIKey == "or-key")
    }

    @Test("addModel rejects a syntactically invalid id without adding it")
    func addModelRejectsInvalid() async {
        let viewModel = makeViewModel(openRouterKeyStore: FakeKeyStore(stored: "or-key"))

        let result = await viewModel.addModel(provider: .openRouter, modelId: "bad model")

        if case .invalid = result {} else { Issue.record("Expected .invalid result") }
        #expect(viewModel.savedModels.contains { $0.provider == .openRouter } == false)
    }

    @Test("addModel rejects a model the provider reports unavailable")
    func addModelRejectsUnavailable() async {
        let client = FakeTranslationClient()
        client.modelVerifyError = .invalidModel
        let viewModel = makeViewModel(
            openRouterKeyStore: FakeKeyStore(stored: "or-key"),
            openRouterClient: client
        )

        let result = await viewModel.addModel(provider: .openRouter, modelId: "vendor/missing")
        let newID = SavedModel(provider: .openRouter, modelId: "vendor/missing").id

        if case .invalid = result {} else { Issue.record("Expected .invalid result") }
        #expect(viewModel.savedModels.contains { $0.id == newID } == false)
        #expect(viewModel.activeModel?.id != newID)
    }

    @Test("addModel soft-warns a model the provider flags as capability-limited")
    func addModelSoftWarnsCapabilityGap() async {
        let client = FakeTranslationClient()
        client.modelVerifyError = .modelCapabilityUnsupported(provider: .openRouter, capability: .structuredOutput)
        let viewModel = makeViewModel(
            openRouterKeyStore: FakeKeyStore(stored: "or-key"),
            openRouterClient: client
        )

        let result = await viewModel.addModel(provider: .openRouter, modelId: "vendor/plain")
        let newID = SavedModel(provider: .openRouter, modelId: "vendor/plain").id

        #expect(result == .added)
        #expect(viewModel.savedModels.contains { $0.id == newID })
        #expect(viewModel.activeModel?.id == newID)
        if case .capabilityWarning = viewModel.modelVerification(for: newID) {
            // Expected.
        } else {
            Issue.record("Expected capabilityWarning model state")
        }
    }

    @Test("addModel without a key still adds with an unable-to-verify note")
    func addModelWithoutKey() async {
        let client = FakeTranslationClient()
        let viewModel = makeViewModel(openRouterClient: client)

        let result = await viewModel.addModel(provider: .openRouter, modelId: "anthropic/claude-3.7-sonnet")
        let newID = SavedModel(provider: .openRouter, modelId: "anthropic/claude-3.7-sonnet").id

        #expect(result == .added)
        #expect(viewModel.savedModels.contains { $0.id == newID })
        #expect(client.modelVerifyCallCount == 0)
        if case .unableToVerify = viewModel.modelVerification(for: newID) {
            // Expected.
        } else {
            Issue.record("Expected unableToVerify model state")
        }
    }

    @Test("removeModel removes it and reassigns the active pointer")
    func removeModelReassignsActive() {
        let viewModel = makeViewModel(
            openAIKeyStore: FakeKeyStore(stored: "sk-openai"),
            geminiKeyStore: FakeKeyStore(stored: "sk-gemini"),
            settingsStore: FakeSettingsStore(settings: twoProviderModelSettings())
        )
        viewModel.setActiveModel(id: openAIDefaultModelID)

        viewModel.removeModel(id: openAIDefaultModelID)

        #expect(viewModel.savedModels.contains { $0.id == openAIDefaultModelID } == false)
        #expect(viewModel.activeModel?.provider == .gemini)
    }

    @Test("setActiveModel updates the pointer and persists")
    func setActiveModelPersists() {
        let store = FakeSettingsStore(settings: twoProviderModelSettings())
        let viewModel = makeViewModel(settingsStore: store)

        viewModel.setActiveModel(id: geminiDefaultModelID)

        #expect(viewModel.activeModelID == geminiDefaultModelID)
        #expect(store.settings.activeModelID == geminiDefaultModelID)
    }

    @Test("commitAPIKey success chains into stored model verification")
    func commitAPIKeyChainsModelVerification() async throws {
        let client = FakeTranslationClient()
        let viewModel = makeViewModel(
            openAIClient: client,
            settingsStore: FakeSettingsStore(settings: openAIModelSettings())
        )

        viewModel.commitAPIKey("sk-fresh", for: .openAI)
        try await waitFor(timeout: .seconds(1)) { viewModel.modelVerification(for: openAIDefaultModelID) == .valid }

        #expect(client.verifyCallCount == 1)
        #expect(client.modelVerifyCallCount == 1)
        #expect(client.capturedModel == AppConstants.defaultOpenAIModel)
        #expect(client.capturedModelAPIKey == "sk-fresh")
    }

    @Test("debounced save persists target language change")
    func debouncedSavePersistsLanguage() async {
        let store = FakeSettingsStore(settings: PolylensSettings(targetLanguage: "EN-US"))
        let viewModel = makeViewModel(settingsStore: store)
        let initialSaveCount = store.saveCount

        viewModel.targetLanguage = "JA"
        try? await Task.sleep(for: .milliseconds(350))

        #expect(store.settings.targetLanguage == "JA")
        #expect(store.saveCount > initialSaveCount)
    }

    @Test("shared-store warning appears when settings store reports unshared")
    func sharedStoreWarning() {
        let viewModel = makeViewModel(settingsStore: FakeSettingsStore(usingSharedStore: false))

        #expect(viewModel.sharedStoreWarning != nil)
    }

    @Test("loadCatalog fetches entries and suggestedModels ranks the default first")
    func loadCatalogPopulatesSuggestions() async throws {
        let client = FakeTranslationClient()
        client.catalog = [
            ModelCatalogEntry(id: "zeta-model"),
            ModelCatalogEntry(id: AppConstants.defaultOpenAIModel),
            ModelCatalogEntry(id: "alpha-model")
        ]
        let viewModel = makeViewModel(openAIKeyStore: FakeKeyStore(stored: "sk-x"), openAIClient: client)

        viewModel.loadCatalog(for: .openAI)
        try await waitFor(timeout: .seconds(1)) { viewModel.catalogLoadState(for: .openAI) == .loaded }

        let suggestions = viewModel.suggestedModels(for: .openAI, matching: "")
        #expect(suggestions.map(\.id) == [AppConstants.defaultOpenAIModel, "alpha-model", "zeta-model"])
        #expect(viewModel.suggestedModels(for: .openAI, matching: "alph").map(\.id) == ["alpha-model"])
    }

    @Test("suggestedModels caps the list so huge catalogs stay bounded")
    func suggestedModelsCapsList() async throws {
        let client = FakeTranslationClient()
        client.catalog = (0..<200).map { ModelCatalogEntry(id: String(format: "model-%03d", $0)) }
        let viewModel = makeViewModel(openAIKeyStore: FakeKeyStore(stored: "sk-x"), openAIClient: client)

        viewModel.loadCatalog(for: .openAI)
        try await waitFor(timeout: .seconds(1)) { viewModel.catalogLoadState(for: .openAI) == .loaded }

        // Empty query browses the whole catalog, but the result is capped.
        let all = viewModel.suggestedModels(for: .openAI, matching: "")
        #expect(all.count == 50)
        // A narrowing query still filters within the full catalog before capping.
        #expect(viewModel.suggestedModels(for: .openAI, matching: "model-1").count == 50)
        #expect(viewModel.suggestedModels(for: .openAI, matching: "model-199") == [ModelCatalogEntry(id: "model-199")])
    }

    @Test("loadCatalog serves the cache within the TTL; refresh forces a refetch")
    func loadCatalogCachesWithinTTL() async throws {
        let client = FakeTranslationClient()
        client.catalog = [ModelCatalogEntry(id: "m1")]
        let viewModel = makeViewModel(openAIKeyStore: FakeKeyStore(stored: "sk-x"), openAIClient: client)

        viewModel.loadCatalog(for: .openAI)
        try await waitFor(timeout: .seconds(1)) { viewModel.catalogLoadState(for: .openAI) == .loaded }
        let firstCount = client.listModelsCallCount
        #expect(firstCount == 1)

        viewModel.loadCatalog(for: .openAI) // fresh enough — no fetch
        #expect(client.listModelsCallCount == firstCount)

        viewModel.refreshCatalog(for: .openAI) // force
        try await waitFor(timeout: .seconds(1)) { client.listModelsCallCount == firstCount + 1 }
    }

    @Test("loadCatalog without a key does nothing")
    func loadCatalogNoKey() {
        let client = FakeTranslationClient()
        let viewModel = makeViewModel(openAIClient: client)

        viewModel.loadCatalog(for: .openAI)

        #expect(client.listModelsCallCount == 0)
        #expect(viewModel.catalogLoadState(for: .openAI) == .idle)
    }

    @Test("liveValidation reflects format, catalog membership, and capability gaps")
    func liveValidationStates() async throws {
        let client = FakeTranslationClient()
        client.catalog = [
            ModelCatalogEntry(id: "good-model"),
            ModelCatalogEntry(id: "weak-model", unsupportedCapability: .structuredOutput)
        ]
        let viewModel = makeViewModel(openRouterKeyStore: FakeKeyStore(stored: "or-x"), openRouterClient: client)

        // Before the catalog loads we can still judge format, but not membership.
        #expect(viewModel.liveValidation(provider: .openRouter, modelId: "") == .empty)
        #expect(viewModel.liveValidation(provider: .openRouter, modelId: "bad model") == .invalidFormat)
        #expect(viewModel.liveValidation(provider: .openRouter, modelId: "good-model") == .unknown)

        viewModel.loadCatalog(for: .openRouter)
        try await waitFor(timeout: .seconds(1)) { viewModel.catalogLoadState(for: .openRouter) == .loaded }

        #expect(viewModel.liveValidation(provider: .openRouter, modelId: "good-model") == .inCatalog)
        // An id that's loaded-but-absent is neutral (.unknown), not flagged —
        // verifyModel on Add is the authority.
        #expect(viewModel.liveValidation(provider: .openRouter, modelId: "missing/model") == .unknown)
        if case .capabilityWarning = viewModel.liveValidation(provider: .openRouter, modelId: "weak-model") {
            // Expected.
        } else {
            Issue.record("Expected capabilityWarning")
        }
    }

    @Test("deleting a key clears its cached catalog")
    func deleteKeyInvalidatesCatalog() async throws {
        let client = FakeTranslationClient()
        client.catalog = [ModelCatalogEntry(id: "m1")]
        let viewModel = makeViewModel(openAIKeyStore: FakeKeyStore(stored: "sk-x"), openAIClient: client)

        viewModel.loadCatalog(for: .openAI)
        try await waitFor(timeout: .seconds(1)) { viewModel.catalogLoadState(for: .openAI) == .loaded }
        #expect(viewModel.suggestedModels(for: .openAI, matching: "").isEmpty == false)

        viewModel.deleteAPIKey(for: .openAI)

        #expect(viewModel.suggestedModels(for: .openAI, matching: "").isEmpty)
        #expect(viewModel.catalogLoadState(for: .openAI) == .idle)
    }

    @Test("enabling sync adopts an existing cloud setup instead of overwriting it")
    func enableSyncAdoptsRemoteSetup() {
        let kv = FakeKeyValueStore()
        let remoteModels = [
            SavedModel(provider: .openAI, modelId: AppConstants.defaultOpenAIModel),
            SavedModel(provider: .gemini, modelId: AppConstants.defaultGeminiModel)
        ]
        // Device A has already published its setup.
        ICloudSettingsSync(store: kv, settingsStore: FakeSettingsStore()).push(
            PolylensSettings(
                targetLanguage: "FI",
                savedModels: remoteModels,
                activeModelID: remoteModels[1].id
            )
        )

        // Device B: no local models yet, then the user turns sync on.
        let bStore = FakeSettingsStore()
        let sync = ICloudSettingsSync(store: kv, settingsStore: bStore)
        let viewModel = makeViewModel(settingsStore: bStore, iCloudSync: sync)

        viewModel.iCloudSyncEnabled = true

        // B adopts A's models rather than clobbering the cloud with an empty list.
        #expect(viewModel.savedModels == remoteModels)
        #expect(viewModel.targetLanguage == "FI")
        #expect(sync.remotePayload()?.savedModels == remoteModels)
    }

    @Test("enabling sync with nothing to share does not publish an empty setup")
    func enableSyncEmptyDoesNotSeed() {
        let kv = FakeKeyValueStore()
        let sync = ICloudSettingsSync(store: kv, settingsStore: FakeSettingsStore())
        let viewModel = makeViewModel(settingsStore: FakeSettingsStore(), iCloudSync: sync)

        viewModel.iCloudSyncEnabled = true

        // A fresh receiver must not overwrite an (as-yet-undelivered) cloud payload.
        #expect(sync.remotePayload() == nil)
    }

    @Test("enabling sync unions local models with the cloud setup")
    func enableSyncUnionsModels() {
        let kv = FakeKeyValueStore()
        let remoteModel = SavedModel(provider: .openAI, modelId: AppConstants.defaultOpenAIModel)
        ICloudSettingsSync(store: kv, settingsStore: FakeSettingsStore()).push(
            PolylensSettings(savedModels: [remoteModel], activeModelID: remoteModel.id)
        )

        let localModel = SavedModel(provider: .groq, modelId: AppConstants.defaultGroqModel)
        let bStore = FakeSettingsStore(settings: PolylensSettings(savedModels: [localModel]))
        let sync = ICloudSettingsSync(store: kv, settingsStore: bStore)
        let viewModel = makeViewModel(settingsStore: bStore, iCloudSync: sync)

        viewModel.iCloudSyncEnabled = true

        #expect(viewModel.savedModels == [remoteModel, localModel])
        #expect(sync.remotePayload()?.savedModels == [remoteModel, localModel])
    }
}
