import Foundation
import PolylensCore
import os.log

public final class MessageDispatcher: @unchecked Sendable {
    private let logger: Logger
    private let keyStores: [TranslationProvider: APIKeyStore]
    private let clients: [TranslationProvider: TranslationClient]
    private let settingsStore: SettingsStore
    private let usageLog: UsageLog

    public init(
        openAIKeyStore: APIKeyStore = KeychainAPIKeyStore.openAI(),
        geminiKeyStore: APIKeyStore = KeychainAPIKeyStore.gemini(),
        openRouterKeyStore: APIKeyStore = KeychainAPIKeyStore.openRouter(),
        groqKeyStore: APIKeyStore = KeychainAPIKeyStore.groq(),
        chatGPTSession: ChatGPTSession = ChatGPTSession(),
        settingsStore: SettingsStore = UserDefaultsSettingsStore(),
        usageLog: UsageLog = UserDefaultsUsageLog(),
        openAIClient: TranslationClient = OpenAIClient(),
        geminiClient: TranslationClient = GeminiClient(),
        openRouterClient: TranslationClient = OpenRouterClient(),
        groqClient: TranslationClient = GroqClient(),
        chatGPTClient: TranslationClient? = nil,
        logger: Logger = Logger(subsystem: "com.kutomo.polylens.extension", category: "NativeMessaging")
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
        self.settingsStore = settingsStore
        self.usageLog = usageLog
        self.logger = logger
    }

    private func keyStore(for provider: TranslationProvider) -> APIKeyStore? {
        keyStores[provider]
    }

    private func client(for provider: TranslationProvider) -> TranslationClient? {
        clients[provider]
    }

    public func handle(_ message: Any?) async -> [String: Any] {
        guard let payload = message as? [String: Any],
              let type = payload["type"] as? String else {
            return errorResponse(code: "invalidMessage", message: "The extension sent an invalid message.")
        }

        do {
            switch type {
            case "getSettings":
                return try settingsResponse()
            case "saveSettings":
                return try saveSettings(payload)
            case "translateBatch":
                return try await translateBatch(payload)
            default:
                return errorResponse(code: "unknownMessage", message: "Unknown native message: \(type).")
            }
        } catch let error as PolylensError {
            return errorResponse(code: String(describing: error), message: error.localizedDescription)
        } catch {
            return errorResponse(code: "nativeError", message: error.localizedDescription)
        }
    }

    private func settingsResponse() throws -> [String: Any] {
        let settings = settingsStore.load()
        var response: [String: Any] = [
            "ok": true,
            "settings": settingsDictionary(for: settings, keyPresence: try keyPresence()),
            "native": nativeBuildDictionary()
        ]
        if let hostStamp = HostAppBuildStamp.read() {
            response["hostApp"] = hostStamp.dictionary
            let extensionStamp = HostAppBuildStamp(bundle: .main)
            if extensionStamp.differsFrom(hostStamp) {
                response["staleExtension"] = true
            }
        }
        return response
    }

    private func nativeBuildDictionary() -> [String: Any] {
        HostAppBuildStamp(bundle: .main).dictionary
    }

    private func saveSettings(_ payload: [String: Any]) throws -> [String: Any] {
        guard let incoming = payload["settings"] as? [String: Any] else {
            return try settingsResponse()
        }

        var settings = settingsStore.load()
        if let targetLanguage = incoming["targetLanguage"] as? String, !targetLanguage.isEmpty {
            settings.targetLanguage = targetLanguage
        }
        if let savedModels = parseSavedModels(incoming["savedModels"]) {
            settings.savedModels = savedModels
        }
        if incoming.keys.contains("activeModelID") {
            settings.activeModelID = incoming["activeModelID"] as? String
        }
        if let scrollTranslationEnabled = incoming["scrollTranslationEnabled"] as? Bool {
            settings.scrollTranslationEnabled = scrollTranslationEnabled
        }
        if let articleDetectionEnabled = incoming["articleDetectionEnabled"] as? Bool {
            settings.articleDetectionEnabled = articleDetectionEnabled
        }
        if let sessionTokenLimit = positiveInteger(from: incoming["sessionTokenLimit"]) {
            settings.sessionTokenLimit = sessionTokenLimit
        }

        try settingsStore.save(settings)
        return try settingsResponse()
    }

    private func translateBatch(_ payload: [String: Any]) async throws -> [String: Any] {
        let settings = settingsStore.load()
        let targetLanguage = (payload["targetLang"] as? String) ?? settings.targetLanguage
        let sourceLanguage = payload["sourceLang"] as? String
        let cumulativeUsage = usage(from: payload["cumulativeUsage"])

        if sessionLimitReached(usage: cumulativeUsage, settings: settings) {
            return sessionLimitResponse(settings: settings)
        }

        guard let rawSegments = payload["segments"] as? [[String: Any]] else {
            return errorResponse(code: "invalidSegments", message: "No text segments were provided.")
        }

        let segments = rawSegments.compactMap { item -> TranslationSegment? in
            guard let id = item["id"] as? String,
                  let text = item["text"] as? String else {
                return nil
            }
            return TranslationSegment(id: id, text: text)
        }

        guard let activeModel = settings.activeModel else {
            return errorResponse(code: "missingModel", message: "Add a model in the Polylens app.")
        }

        let provider = activeModel.provider
        guard let activeClient = client(for: provider), let activeKeyStore = keyStore(for: provider) else {
            return errorResponse(code: "missingModel", message: "Add a model in the Polylens app.")
        }

        let apiKey = try activeKeyStore.readAPIKey() ?? ""
        let pageContext = (payload["pageContext"] as? [String: Any]).flatMap { raw in
            TranslationPrompt.pageContext(
                title: raw["title"] as? String,
                host: raw["host"] as? String
            )
        }
        let configuration = TranslationClientConfiguration(
            targetLanguage: targetLanguage,
            sourceLanguage: sourceLanguage,
            model: activeModel.modelId,
            apiKey: apiKey,
            pageContext: pageContext
        )
        let result = try await activeClient.translate(
            segments: segments,
            configuration: configuration
        )

        let combinedSessionUsage = combinedUsage(cumulativeUsage, result.usage)
        // Not a full save: `settings` was read before the request, so writing it
        // back would undo anything the user changed while it ran.
        try settingsStore.saveLastUsage(combinedSessionUsage)

        if let totalTokens = result.usage.totalTokens, totalTokens > 0 {
            usageLog.append(UsageEntry(
                totalTokens: totalTokens,
                inputTokens: result.usage.inputTokens ?? 0,
                outputTokens: result.usage.outputTokens ?? 0,
                model: result.modelTypeUsed ?? activeModel.modelId,
                provider: provider.rawValue
            ))
        }

        let limitReached = sessionLimitReached(usage: combinedSessionUsage, settings: settings)
        var response: [String: Any] = [
            "ok": true,
            "translations": result.translations.map { output in
                var dictionary: [String: Any] = [
                    "id": output.id,
                    "text": output.text
                ]
                if let detectedSourceLanguage = output.detectedSourceLanguage {
                    dictionary["detectedSourceLanguage"] = detectedSourceLanguage
                }
                return dictionary
            },
            "usage": usageDictionary(result.usage),
            "sessionLimitReached": limitReached
        ]

        if limitReached {
            response["message"] = sessionLimitMessage(settings: settings)
        }

        if let modelTypeUsed = result.modelTypeUsed {
            response["modelTypeUsed"] = modelTypeUsed
        }

        return response
    }

    private func keyPresence() throws -> [TranslationProvider: Bool] {
        var presence: [TranslationProvider: Bool] = [:]
        for provider in TranslationProvider.allCases {
            presence[provider] = try keyStore(for: provider)?.readAPIKey() != nil
        }
        return presence
    }

    private func settingsDictionary(
        for settings: PolylensSettings,
        keyPresence presence: [TranslationProvider: Bool]
    ) -> [String: Any] {
        let activeProvider = settings.activeModel?.provider
        let activeKeyPresent = activeProvider.map { presence[$0] ?? false } ?? false

        let savedModels = settings.savedModels.map { model -> [String: Any] in
            let ready = (presence[model.provider] ?? false) && model.modelId.isValidProviderModelIdentifier
            return [
                "id": model.id,
                "provider": model.provider.rawValue,
                "providerLabel": model.provider.displayName,
                "modelId": model.modelId,
                "ready": ready
            ]
        }

        var dictionary: [String: Any] = [
            "targetLanguage": settings.targetLanguage,
            "savedModels": savedModels,
            "scrollTranslationEnabled": settings.scrollTranslationEnabled,
            "articleDetectionEnabled": settings.articleDetectionEnabled,
            // The popup reads 0 as "no limit".
            "sessionTokenLimit": settings.sessionTokenLimit >= AppConstants.unlimitedSessionTokenLimit
                ? 0
                : settings.sessionTokenLimit,
            "apiKeyPresent": activeKeyPresent,
            "openAIKeyPresent": presence[.openAI] ?? false,
            "geminiKeyPresent": presence[.gemini] ?? false,
            "openRouterKeyPresent": presence[.openRouter] ?? false,
            "groqKeyPresent": presence[.groq] ?? false,
            "chatGPTKeyPresent": presence[.chatGPT] ?? false,
            "lastUsage": usageDictionary(settings.lastUsage)
        ]

        if let activeModelID = settings.activeModelID {
            dictionary["activeModelID"] = activeModelID
        }

        return dictionary
    }

    private func parseSavedModels(_ value: Any?) -> [SavedModel]? {
        guard let raw = value as? [[String: Any]] else {
            return nil
        }
        return raw.compactMap { item -> SavedModel? in
            guard let providerRaw = item["provider"] as? String,
                  let provider = TranslationProvider(rawValue: providerRaw),
                  let modelId = item["modelId"] as? String else {
                return nil
            }
            return SavedModel(provider: provider, modelId: modelId)
        }
    }

    private func usageDictionary(_ usage: TranslationUsage) -> [String: Any] {
        var dictionary: [String: Any] = [:]
        if let inputTokens = usage.inputTokens {
            dictionary["inputTokens"] = inputTokens
        }
        if let outputTokens = usage.outputTokens {
            dictionary["outputTokens"] = outputTokens
        }
        if let totalTokens = usage.totalTokens {
            dictionary["totalTokens"] = totalTokens
        }
        return dictionary
    }

    private func usage(from value: Any?) -> TranslationUsage {
        guard let dictionary = value as? [String: Any] else {
            return TranslationUsage()
        }
        return TranslationUsage(
            inputTokens: positiveInteger(from: dictionary["inputTokens"]),
            outputTokens: positiveInteger(from: dictionary["outputTokens"]),
            totalTokens: positiveInteger(from: dictionary["totalTokens"])
        )
    }

    private func combinedUsage(_ lhs: TranslationUsage, _ rhs: TranslationUsage) -> TranslationUsage {
        TranslationUsage(
            inputTokens: (lhs.inputTokens ?? 0) + (rhs.inputTokens ?? 0),
            outputTokens: (lhs.outputTokens ?? 0) + (rhs.outputTokens ?? 0),
            totalTokens: (lhs.totalTokens ?? 0) + (rhs.totalTokens ?? 0)
        )
    }

    private func sessionLimitReached(usage: TranslationUsage, settings: PolylensSettings) -> Bool {
        (usage.totalTokens ?? 0) >= settings.sessionTokenLimit
    }

    private func sessionLimitMessage(settings: PolylensSettings) -> String {
        let limit = settings.sessionTokenLimit.formatted()
        return "Paused: this page used its \(limit)-token limit. Resume to continue with another \(limit)."
    }

    private func sessionLimitResponse(settings: PolylensSettings) -> [String: Any] {
        [
            "ok": true,
            "translations": [],
            "usage": usageDictionary(TranslationUsage()),
            "sessionLimitReached": true,
            "message": sessionLimitMessage(settings: settings)
        ]
    }

    private func positiveInteger(from value: Any?) -> Int? {
        if let number = value as? NSNumber {
            let intValue = number.intValue
            return intValue > 0 ? intValue : nil
        }
        if let intValue = value as? Int {
            return intValue > 0 ? intValue : nil
        }
        if let stringValue = value as? String,
           let intValue = Int(stringValue),
           intValue > 0 {
            return intValue
        }
        return nil
    }

    private func errorResponse(code: String, message: String) -> [String: Any] {
        logger.error("\(code, privacy: .public): \(message, privacy: .public)")
        return [
            "ok": false,
            "error": [
                "code": code,
                "message": message
            ]
        ]
    }
}
