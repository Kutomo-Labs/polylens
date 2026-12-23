import Foundation
import Testing
@testable import PolylensCore

@Suite("Settings store")
struct SettingsStoreTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "com.kutomo.polylens.tests.\(UUID().uuidString)")!
    }

    @Test("persists target language, saved models, active pointer, and last usage")
    func persistsSettings() throws {
        let store = UserDefaultsSettingsStore(defaults: makeDefaults())
        let usage = TranslationUsage(inputTokens: 10, outputTokens: 5, totalTokens: 15)
        let models = [
            SavedModel(provider: .openAI, modelId: "gpt-5.4-mini"),
            SavedModel(provider: .openRouter, modelId: "anthropic/claude-3.7-sonnet")
        ]
        let settings = PolylensSettings(
            targetLanguage: "FI",
            savedModels: models,
            activeModelID: models[1].id,
            scrollTranslationEnabled: false,
            articleDetectionEnabled: false,
            sessionTokenLimit: 1234,
            lastUsage: usage
        )

        try store.save(settings)

        #expect(store.load() == settings)
    }

    @Test("loads safe defaults for usage controls")
    func loadsUsageControlDefaults() {
        let store = UserDefaultsSettingsStore(defaults: makeDefaults())
        let settings = store.load()

        #expect(settings.scrollTranslationEnabled)
        #expect(settings.articleDetectionEnabled)
        #expect(settings.sessionTokenLimit == AppConstants.defaultSessionTokenLimit)
    }

    @Test("fresh install starts with no saved models")
    func freshInstallHasNoModels() {
        let store = UserDefaultsSettingsStore(defaults: makeDefaults())
        let settings = store.load()

        #expect(settings.savedModels.isEmpty)
        #expect(settings.activeModel == nil)
    }

    @Test("an explicitly saved empty model list is preserved, not re-migrated")
    func savedEmptyListPreserved() throws {
        let defaults = makeDefaults()
        // Pretend a legacy install exists, but the user has since cleared models.
        defaults.set("gpt-5.4-mini", forKey: "openAIModel")
        let store = UserDefaultsSettingsStore(defaults: defaults)

        try store.save(PolylensSettings(savedModels: [], activeModelID: nil))

        #expect(store.load().savedModels.isEmpty)
    }

    @Test("rejects a saved model with an invalid id")
    func rejectsInvalidModel() {
        let store = UserDefaultsSettingsStore(defaults: makeDefaults())

        #expect(throws: PolylensError.invalidModel) {
            try store.save(PolylensSettings(savedModels: [SavedModel(provider: .openAI, modelId: "bad model")]))
        }
    }

    @Test("migrates legacy per-provider keys into a saved-models list")
    func migratesLegacyKeys() {
        let defaults = makeDefaults()
        defaults.set("gpt-5.4-mini", forKey: "openAIModel")
        defaults.set("gemini-2.5-flash", forKey: "geminiModel")
        defaults.set("gemini", forKey: "translationProvider")
        let store = UserDefaultsSettingsStore(defaults: defaults)

        let settings = store.load()

        #expect(settings.savedModels == [
            SavedModel(provider: .openAI, modelId: "gpt-5.4-mini"),
            SavedModel(provider: .gemini, modelId: "gemini-2.5-flash")
        ])
        // Legacy active provider was gemini, so the gemini model is active.
        #expect(settings.activeModel == SavedModel(provider: .gemini, modelId: "gemini-2.5-flash"))
    }

    @Test("legacy install with only openAIModel migrates safely")
    func legacyOpenAIOnlyMigrates() {
        let defaults = makeDefaults()
        defaults.set("gpt-5.4-mini", forKey: "openAIModel")
        let store = UserDefaultsSettingsStore(defaults: defaults)

        let settings = store.load()

        #expect(settings.savedModels.contains(SavedModel(provider: .openAI, modelId: "gpt-5.4-mini")))
        #expect(settings.activeModel?.provider == .openAI)
    }

    @Test("usingSharedStore flag round-trips through manual init")
    func usingSharedStoreFlagRoundTrips() throws {
        let defaults = makeDefaults()
        let sharedStore = UserDefaultsSettingsStore(defaults: defaults, usingSharedStore: true)
        let fallbackStore = UserDefaultsSettingsStore(defaults: defaults, usingSharedStore: false)

        #expect(sharedStore.usingSharedStore == true)
        #expect(fallbackStore.usingSharedStore == false)

        try fallbackStore.save(PolylensSettings(targetLanguage: "FR"))
        #expect(sharedStore.load().targetLanguage == "FR")
    }

    @Test("the popup's language picker matches TargetLanguage.all")
    func popupLanguagesMatch() throws {
        let html = try String(
            contentsOf: URL(filePath: #filePath).deletingLastPathComponent()
                .appending(path: "../../WebExtension/popup.html"),
            encoding: .utf8
        )
        let options = html.matches(of: /<option value="([^"]+)">([^<]+)<\/option>/)
            .map { TargetLanguage(code: String($0.1), name: String($0.2)) }

        #expect(options == TargetLanguage.all)
        #expect(options.map(\.name) == options.map(\.name).sorted())
    }
}
