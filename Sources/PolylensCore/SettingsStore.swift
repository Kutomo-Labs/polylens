import Foundation
import os.log

public protocol SettingsStore: Sendable {
    func load() -> PolylensSettings
    func save(_ settings: PolylensSettings) throws
    /// Record usage without rewriting the user's choices, which the app or the
    /// popup may have changed while a translation was running.
    func saveLastUsage(_ usage: TranslationUsage) throws
    var usingSharedStore: Bool { get }
}

public extension SettingsStore {
    var usingSharedStore: Bool { true }

    func saveLastUsage(_ usage: TranslationUsage) throws {
        var settings = load()
        settings.lastUsage = usage
        try save(settings)
    }
}

public final class UserDefaultsSettingsStore: SettingsStore, @unchecked Sendable {
    private enum Keys {
        static let targetLanguage = "targetLanguage"
        static let savedModels = "savedModels"
        static let activeModelID = "activeModelID"
        static let scrollTranslationEnabled = "scrollTranslationEnabled"
        static let articleDetectionEnabled = "articleDetectionEnabled"
        // Persisted under the legacy key name so existing installs keep their preference.
        static let sessionTokenLimit = "openAISessionTokenLimit"
        static let iCloudSyncEnabled = "iCloudSyncEnabled"
        static let lastUsage = "lastUsage"

        // Legacy single-model-per-provider keys, read once to migrate into
        // `savedModels`. Never written anymore.
        static let legacyProvider = "translationProvider"
        static let legacyOpenAIModel = "openAIModel"
        static let legacyGeminiModel = "geminiModel"
    }

    private let defaults: UserDefaults
    public let usingSharedStore: Bool

    public convenience init() {
        if let shared = UserDefaults(suiteName: AppConstants.appGroupIdentifier) {
            self.init(defaults: shared, usingSharedStore: true)
        } else {
            Logger(subsystem: "com.kutomo.polylens", category: "Settings").error(
                "Failed to open shared UserDefaults suite '\(AppConstants.appGroupIdentifier, privacy: .public)'. Falling back to .standard. Containing app and Safari extension will see different settings until the App Group entitlement is restored."
            )
            self.init(defaults: .standard, usingSharedStore: false)
        }
    }

    public init(defaults: UserDefaults, usingSharedStore: Bool = true) {
        self.defaults = defaults
        self.usingSharedStore = usingSharedStore
    }

    public func load() -> PolylensSettings {
        let targetLanguage = defaults.string(forKey: Keys.targetLanguage)
            ?? Locale.preferredTargetLanguage()

        let scrollTranslationEnabled = value(
            forBoolKey: Keys.scrollTranslationEnabled,
            defaultValue: true
        )
        let articleDetectionEnabled = value(
            forBoolKey: Keys.articleDetectionEnabled,
            defaultValue: true
        )
        let sessionTokenLimit = positiveInteger(
            forKey: Keys.sessionTokenLimit,
            defaultValue: AppConstants.defaultSessionTokenLimit
        )
        let iCloudSyncEnabled = value(
            forBoolKey: Keys.iCloudSyncEnabled,
            defaultValue: false
        )

        let lastUsage: TranslationUsage
        if let usageData = defaults.data(forKey: Keys.lastUsage),
           let usage = try? JSONDecoder().decode(TranslationUsage.self, from: usageData) {
            lastUsage = usage
        } else {
            lastUsage = TranslationUsage()
        }

        let (savedModels, activeModelID) = loadModels()

        return PolylensSettings(
            targetLanguage: targetLanguage,
            savedModels: savedModels,
            activeModelID: activeModelID,
            scrollTranslationEnabled: scrollTranslationEnabled,
            articleDetectionEnabled: articleDetectionEnabled,
            sessionTokenLimit: sessionTokenLimit,
            iCloudSyncEnabled: iCloudSyncEnabled,
            lastUsage: lastUsage
        )
    }

    public func save(_ settings: PolylensSettings) throws {
        for model in settings.savedModels {
            guard model.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isValidProviderModelIdentifier else {
                throw PolylensError.invalidModel
            }
        }

        defaults.set(settings.targetLanguage, forKey: Keys.targetLanguage)
        defaults.set(try JSONEncoder().encode(settings.savedModels), forKey: Keys.savedModels)
        if let activeModelID = settings.activeModelID {
            defaults.set(activeModelID, forKey: Keys.activeModelID)
        } else {
            defaults.removeObject(forKey: Keys.activeModelID)
        }
        defaults.set(settings.scrollTranslationEnabled, forKey: Keys.scrollTranslationEnabled)
        defaults.set(settings.articleDetectionEnabled, forKey: Keys.articleDetectionEnabled)
        defaults.set(settings.sessionTokenLimit, forKey: Keys.sessionTokenLimit)
        defaults.set(settings.iCloudSyncEnabled, forKey: Keys.iCloudSyncEnabled)
        try saveLastUsage(settings.lastUsage)
    }

    public func saveLastUsage(_ usage: TranslationUsage) throws {
        defaults.set(try JSONEncoder().encode(usage), forKey: Keys.lastUsage)
    }

    /// Returns the persisted saved-models list. Once the new keys exist they win
    /// (an empty list is a valid user choice). Installs predating the list are
    /// migrated from the legacy single-model-per-provider keys; a genuinely
    /// fresh install starts empty so model setup is gated on a provider key. The
    /// migrated value isn't written back here; the next `save` persists it.
    private func loadModels() -> ([SavedModel], String?) {
        if let data = defaults.data(forKey: Keys.savedModels),
           let decoded = try? JSONDecoder().decode([SavedModel].self, from: data) {
            return (decoded, defaults.string(forKey: Keys.activeModelID))
        }
        return migrateLegacyModels()
    }

    private func migrateLegacyModels() -> ([SavedModel], String?) {
        let legacyOpenAI = defaults.string(forKey: Keys.legacyOpenAIModel)
        let legacyGemini = defaults.string(forKey: Keys.legacyGeminiModel)
        let legacyProviderRaw = defaults.string(forKey: Keys.legacyProvider)

        // Fresh install — no legacy keys to migrate.
        guard legacyOpenAI != nil || legacyGemini != nil || legacyProviderRaw != nil else {
            return ([], nil)
        }

        let openAIModel = legacyOpenAI
            .flatMap { $0.isValidProviderModelIdentifier ? $0 : nil }
            ?? AppConstants.defaultOpenAIModel
        let geminiModel = legacyGemini
            .flatMap { $0.isValidProviderModelIdentifier ? $0 : nil }
            ?? AppConstants.defaultGeminiModel
        let legacyProvider = legacyProviderRaw
            .flatMap { TranslationProvider(rawValue: $0) }
            ?? .openAI

        let openAI = SavedModel(provider: .openAI, modelId: openAIModel)
        let gemini = SavedModel(provider: .gemini, modelId: geminiModel)
        let active = legacyProvider == .gemini ? gemini.id : openAI.id
        return ([openAI, gemini], active)
    }

    private func value(forBoolKey key: String, defaultValue: Bool) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultValue
    }

    private func positiveInteger(forKey key: String, defaultValue: Int) -> Int {
        let value = defaults.integer(forKey: key)
        return value > 0 ? value : defaultValue
    }
}
