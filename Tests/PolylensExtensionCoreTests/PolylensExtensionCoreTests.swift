import Foundation
import Testing
@testable import PolylensExtensionCore
import PolylensCore

private final class FakeKeyStore: APIKeyStore, @unchecked Sendable {
    var stored: String?

    init(stored: String? = nil) {
        self.stored = stored
    }

    func readAPIKey() throws -> String? { stored }
    func saveAPIKey(_ key: String) throws { stored = key }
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

private final class FakeUsageLog: UsageLog, @unchecked Sendable {
    var entries: [UsageEntry] = []
    func append(_ entry: UsageEntry) { entries.append(entry) }
    func entries(since date: Date) -> [UsageEntry] { entries.filter { $0.timestamp >= date } }
}

private struct FailingTranslationClient: TranslationClient {
    let error: PolylensError

    func translate(
        segments: [TranslationSegment],
        configuration: TranslationClientConfiguration
    ) async throws -> TranslationBatchResult { throw error }
    func verifyAPIKey(_ apiKey: String) async throws {}
    func verifyModel(_ model: String, apiKey: String) async throws {}
    func listModels(apiKey: String) async throws -> [ModelCatalogEntry] { [] }
}

private final class StubTranslationClient: TranslationClient, @unchecked Sendable {
    let result: TranslationBatchResult
    var capturedConfiguration: TranslationClientConfiguration?
    var capturedSegments: [TranslationSegment] = []
    var callCount = 0
    let onTranslate: @Sendable () -> Void

    init(result: TranslationBatchResult, onTranslate: @escaping @Sendable () -> Void = {}) {
        self.result = result
        self.onTranslate = onTranslate
    }

    func translate(
        segments: [TranslationSegment],
        configuration: TranslationClientConfiguration
    ) async throws -> TranslationBatchResult {
        callCount += 1
        onTranslate()
        capturedConfiguration = configuration
        capturedSegments = segments
        guard !configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PolylensError.missingAPIKey
        }
        return result
    }

    func verifyAPIKey(_ apiKey: String) async throws {}
    func verifyModel(_ model: String, apiKey: String) async throws {}
    func listModels(apiKey: String) async throws -> [ModelCatalogEntry] { [] }
}

private let openAIDefaultModelID = SavedModel(provider: .openAI, modelId: AppConstants.defaultOpenAIModel).id
private let geminiDefaultModelID = SavedModel(provider: .gemini, modelId: AppConstants.defaultGeminiModel).id

private func openAISettings(
    targetLanguage: String = "EN-US",
    sessionTokenLimit: Int = AppConstants.defaultSessionTokenLimit
) -> PolylensSettings {
    PolylensSettings(
        targetLanguage: targetLanguage,
        savedModels: [SavedModel(provider: .openAI, modelId: AppConstants.defaultOpenAIModel)],
        activeModelID: openAIDefaultModelID,
        sessionTokenLimit: sessionTokenLimit
    )
}

private func makeDispatcher(
    openAIKeyStore: APIKeyStore = FakeKeyStore(stored: "sk-test"),
    geminiKeyStore: APIKeyStore = FakeKeyStore(stored: nil),
    openRouterKeyStore: APIKeyStore = FakeKeyStore(stored: nil),
    groqKeyStore: APIKeyStore = FakeKeyStore(stored: nil),
    chatGPTCredentials: String? = nil,
    settingsStore: SettingsStore = FakeSettingsStore(settings: openAISettings()),
    usageLog: UsageLog = FakeUsageLog(),
    openAIClient: TranslationClient = StubTranslationClient(
        result: TranslationBatchResult(translations: [], modelTypeUsed: AppConstants.defaultOpenAIModel)
    ),
    geminiClient: TranslationClient = StubTranslationClient(
        result: TranslationBatchResult(translations: [], modelTypeUsed: AppConstants.defaultGeminiModel)
    ),
    openRouterClient: TranslationClient = StubTranslationClient(
        result: TranslationBatchResult(translations: [], modelTypeUsed: "openai/gpt-4o-mini")
    ),
    groqClient: TranslationClient = StubTranslationClient(
        result: TranslationBatchResult(translations: [], modelTypeUsed: AppConstants.defaultGroqModel)
    ),
    chatGPTClient: TranslationClient? = nil
) -> MessageDispatcher {
    MessageDispatcher(
        openAIKeyStore: openAIKeyStore,
        geminiKeyStore: geminiKeyStore,
        openRouterKeyStore: openRouterKeyStore,
        groqKeyStore: groqKeyStore,
        chatGPTSession: ChatGPTSession(
            store: FakeKeyStore(stored: chatGPTCredentials),
            lockURL: FileManager.default.temporaryDirectory.appending(path: "polylens-test-\(UUID().uuidString).lock")
        ),
        settingsStore: settingsStore,
        usageLog: usageLog,
        openAIClient: openAIClient,
        geminiClient: geminiClient,
        openRouterClient: openRouterClient,
        groqClient: groqClient,
        chatGPTClient: chatGPTClient
    )
}

@Suite("Message dispatcher")
struct MessageDispatcherTests {
    @Test("getSettings reports key presence per provider and the saved models")
    func getSettingsKeyPresence() async throws {
        let dispatcher = makeDispatcher(
            openAIKeyStore: FakeKeyStore(stored: "sk-key"),
            openRouterKeyStore: FakeKeyStore(stored: "or-key")
        )

        let response = await dispatcher.handle(["type": "getSettings"])

        #expect(response["ok"] as? Bool == true)
        let settings = try #require(response["settings"] as? [String: Any])
        #expect(settings["apiKeyPresent"] as? Bool == true)
        #expect(settings["openAIKeyPresent"] as? Bool == true)
        #expect(settings["geminiKeyPresent"] as? Bool == false)
        #expect(settings["openRouterKeyPresent"] as? Bool == true)
        #expect(settings["activeModelID"] as? String == openAIDefaultModelID)
        let savedModels = try #require(settings["savedModels"] as? [[String: Any]])
        #expect(savedModels.contains { $0["id"] as? String == openAIDefaultModelID && $0["ready"] as? Bool == true })
    }

    @Test("a ChatGPT model is ready and used only while signed in")
    func chatGPTModel() async throws {
        let model = SavedModel(provider: .chatGPT, modelId: "gpt-6-luna")
        let settings = PolylensSettings(savedModels: [model], activeModelID: model.id)
        let client = StubTranslationClient(result: TranslationBatchResult(
            translations: [TranslationOutput(id: "a", text: "Hei")]
        ))
        let signedIn = makeDispatcher(
            chatGPTCredentials: #"{"hostID":"h","clientID":"oaiapp_1","accessToken":"t","refreshToken":"r","planUsageAllowed":true}"#,
            settingsStore: FakeSettingsStore(settings: settings),
            chatGPTClient: client
        )
        let ready = try #require(await signedIn.handle(["type": "getSettings"])["settings"] as? [String: Any])
        #expect(ready["chatGPTKeyPresent"] as? Bool == true)
        #expect((ready["savedModels"] as? [[String: Any]])?.first?["ready"] as? Bool == true)
        let translated = await signedIn.handle(["type": "translateBatch", "segments": [["id": "a", "text": "Hi"]]])
        #expect(translated["ok"] as? Bool == true)
        #expect(client.capturedConfiguration?.model == "gpt-6-luna")

        let signedOut = makeDispatcher(settingsStore: FakeSettingsStore(settings: settings))
        let blocked = try #require(await signedOut.handle(["type": "getSettings"])["settings"] as? [String: Any])
        #expect(blocked["chatGPTKeyPresent"] as? Bool == false)
        let failure = await signedOut.handle(["type": "translateBatch", "segments": [["id": "a", "text": "Hi"]]])
        #expect((failure["error"] as? [String: Any])?["code"] as? String == "chatGPTSignInRequired")
    }

    @Test("getSettings reports apiKeyPresent=false when active provider has no key")
    func getSettingsKeyMissing() async throws {
        let dispatcher = makeDispatcher(openAIKeyStore: FakeKeyStore(stored: nil))

        let response = await dispatcher.handle(["type": "getSettings"])

        let settings = try #require(response["settings"] as? [String: Any])
        #expect(settings["apiKeyPresent"] as? Bool == false)
        #expect(settings["openAIKeyPresent"] as? Bool == false)
    }

    @Test("saveSettings merges target language and session limit")
    func saveSettingsMerges() async {
        let store = FakeSettingsStore(settings: PolylensSettings(targetLanguage: "EN-US", sessionTokenLimit: 8_000))
        let dispatcher = makeDispatcher(settingsStore: store)

        let response = await dispatcher.handle([
            "type": "saveSettings",
            "settings": [
                "targetLanguage": "FI",
                "sessionTokenLimit": 16_000
            ]
        ])

        #expect(response["ok"] as? Bool == true)
        #expect(store.settings.targetLanguage == "FI")
        #expect(store.settings.sessionTokenLimit == 16_000)
    }

    @Test("saveSettings updates the active model pointer")
    func saveSettingsUpdatesActiveModel() async {
        let store = FakeSettingsStore()
        let dispatcher = makeDispatcher(settingsStore: store)

        let response = await dispatcher.handle([
            "type": "saveSettings",
            "settings": ["activeModelID": geminiDefaultModelID]
        ])

        #expect(response["ok"] as? Bool == true)
        #expect(store.settings.activeModelID == geminiDefaultModelID)
    }

    @Test("saveSettings rejects an invalid saved model id")
    func saveSettingsRejectsBadModel() async throws {
        let dispatcher = makeDispatcher()

        let response = await dispatcher.handle([
            "type": "saveSettings",
            "settings": [
                "savedModels": [["provider": "openai", "modelId": "bad model with spaces"]]
            ]
        ])

        #expect(response["ok"] as? Bool == false)
        let error = try #require(response["error"] as? [String: Any])
        #expect(error["code"] as? String == "invalidModel")
    }

    @Test("a finished translation keeps settings changed while it ran")
    func translateBatchKeepsConcurrentChanges() async throws {
        let store = FakeSettingsStore(settings: openAISettings(targetLanguage: "FI"))
        let client = StubTranslationClient(
            result: TranslationBatchResult(
                translations: [TranslationOutput(id: "seg-1", text: "Hei")],
                usage: TranslationUsage(inputTokens: 10, outputTokens: 4, totalTokens: 14),
                modelTypeUsed: AppConstants.defaultOpenAIModel
            ),
            onTranslate: {
                store.settings.targetLanguage = "SV"
                store.settings.articleDetectionEnabled = false
            }
        )

        let response = await makeDispatcher(settingsStore: store, openAIClient: client).handle([
            "type": "translateBatch",
            "segments": [["id": "seg-1", "text": "Hello"]]
        ])

        #expect(response["ok"] as? Bool == true)
        #expect(store.settings.targetLanguage == "SV")
        #expect(store.settings.articleDetectionEnabled == false)
        #expect(store.settings.lastUsage.totalTokens == 14)
    }

    @Test("translateBatch happy path returns translations and updates session usage")
    func translateBatchHappyPath() async throws {
        let store = FakeSettingsStore(settings: openAISettings(targetLanguage: "FI", sessionTokenLimit: 8_000))
        let usageLog = FakeUsageLog()
        let client = StubTranslationClient(result: TranslationBatchResult(
            translations: [TranslationOutput(id: "seg-1", text: "Hei")],
            usage: TranslationUsage(inputTokens: 10, outputTokens: 4, totalTokens: 14),
            modelTypeUsed: AppConstants.defaultOpenAIModel
        ))
        let dispatcher = makeDispatcher(settingsStore: store, usageLog: usageLog, openAIClient: client)

        let response = await dispatcher.handle([
            "type": "translateBatch",
            "targetLang": "FI",
            "segments": [["id": "seg-1", "text": "Hello"]]
        ])

        #expect(response["ok"] as? Bool == true)
        #expect(response["sessionLimitReached"] as? Bool == false)
        let translations = try #require(response["translations"] as? [[String: Any]])
        #expect(translations.count == 1)
        #expect(translations[0]["text"] as? String == "Hei")
        #expect(client.callCount == 1)
        #expect(client.capturedConfiguration?.apiKey == "sk-test")
        #expect(client.capturedConfiguration?.model == AppConstants.defaultOpenAIModel)
        #expect(store.settings.lastUsage.totalTokens == 14)
        #expect(usageLog.entries.count == 1)
        #expect(usageLog.entries[0].totalTokens == 14)
        #expect(usageLog.entries[0].model == AppConstants.defaultOpenAIModel)
        #expect(usageLog.entries[0].provider == TranslationProvider.openAI.rawValue)
    }

    @Test("translateBatch threads sanitized page context into the client configuration")
    func translateBatchPageContext() async throws {
        let client = StubTranslationClient(result: TranslationBatchResult(translations: []))
        let dispatcher = makeDispatcher(openAIClient: client)

        let response = await dispatcher.handle([
            "type": "translateBatch",
            "targetLang": "FI",
            "segments": [["id": "seg-1", "text": "Hello"]],
            "pageContext": ["title": "  Iso uutinen ", "host": "yle.fi"]
        ])

        #expect(response["ok"] as? Bool == true)
        #expect(client.capturedConfiguration?.pageContext
                == "page titled \u{201C}Iso uutinen\u{201D} on yle.fi")
    }

    @Test("translateBatch omits page context when the payload has none")
    func translateBatchNoPageContext() async throws {
        let client = StubTranslationClient(result: TranslationBatchResult(translations: []))
        let dispatcher = makeDispatcher(openAIClient: client)

        _ = await dispatcher.handle([
            "type": "translateBatch",
            "targetLang": "FI",
            "segments": [["id": "seg-1", "text": "Hello"]]
        ])

        #expect(client.capturedConfiguration?.pageContext == nil)
    }

    @Test("translateBatch routes to the active model's provider client and key store")
    func translateBatchRoutesByActiveModel() async throws {
        let store = FakeSettingsStore(settings: PolylensSettings(
            targetLanguage: "FI",
            savedModels: [SavedModel(provider: .openRouter, modelId: "anthropic/claude-3.7-sonnet")],
            activeModelID: SavedModel(provider: .openRouter, modelId: "anthropic/claude-3.7-sonnet").id
        ))
        let openAIClient = StubTranslationClient(result: TranslationBatchResult(translations: []))
        let openRouterClient = StubTranslationClient(result: TranslationBatchResult(
            translations: [TranslationOutput(id: "seg-1", text: "Hei")],
            usage: TranslationUsage(inputTokens: 8, outputTokens: 3, totalTokens: 11),
            modelTypeUsed: "anthropic/claude-3.7-sonnet"
        ))
        let dispatcher = makeDispatcher(
            openAIKeyStore: FakeKeyStore(stored: "sk-openai"),
            openRouterKeyStore: FakeKeyStore(stored: "or-key"),
            settingsStore: store,
            openAIClient: openAIClient,
            openRouterClient: openRouterClient
        )

        let response = await dispatcher.handle([
            "type": "translateBatch",
            "targetLang": "FI",
            "segments": [["id": "seg-1", "text": "Hello"]]
        ])

        #expect(response["ok"] as? Bool == true)
        #expect(openAIClient.callCount == 0)
        #expect(openRouterClient.callCount == 1)
        #expect(openRouterClient.capturedConfiguration?.apiKey == "or-key")
        #expect(openRouterClient.capturedConfiguration?.model == "anthropic/claude-3.7-sonnet")
    }

    @Test("getSettings reports an unlimited session as 0")
    func unlimitedSessionReportsZero() async {
        let store = FakeSettingsStore(settings: PolylensSettings(
            sessionTokenLimit: AppConstants.unlimitedSessionTokenLimit
        ))
        let response = await makeDispatcher(settingsStore: store).handle(["type": "getSettings"])
        let settings = response["settings"] as? [String: Any]
        #expect(settings?["sessionTokenLimit"] as? Int == 0)
    }

    @Test("translateBatch short-circuits when cumulative usage already at session limit")
    func translateBatchSessionLimit() async throws {
        let client = StubTranslationClient(result: TranslationBatchResult(translations: []))
        let dispatcher = makeDispatcher(openAIClient: client)

        let response = await dispatcher.handle([
            "type": "translateBatch",
            "targetLang": "FI",
            "cumulativeUsage": ["totalTokens": AppConstants.defaultSessionTokenLimit + 1],
            "segments": [["id": "seg-1", "text": "Hello"]]
        ])

        #expect(response["ok"] as? Bool == true)
        #expect(response["sessionLimitReached"] as? Bool == true)
        let translations = try #require(response["translations"] as? [[String: Any]])
        #expect(translations.isEmpty)
        #expect(client.callCount == 0)
    }

    @Test("translateBatch surfaces missingAPIKey when keychain returns nil")
    func translateBatchMissingKey() async throws {
        let dispatcher = makeDispatcher(
            openAIKeyStore: FakeKeyStore(stored: nil),
            openAIClient: StubTranslationClient(result: TranslationBatchResult(translations: []))
        )

        let response = await dispatcher.handle([
            "type": "translateBatch",
            "targetLang": "FI",
            "segments": [["id": "seg-1", "text": "Hello"]]
        ])

        #expect(response["ok"] as? Bool == false)
        let error = try #require(response["error"] as? [String: Any])
        #expect(error["code"] as? String == "missingAPIKey")
    }

    @Test("error codes are stable and separate transient failures from lasting ones", arguments: [
        (PolylensError.malformedStructuredOutput(provider: .groq), "malformedStructuredOutput"),
        (.rateLimited(provider: .groq), "rateLimited"),
        (.networkFailure("The connection was lost."), "networkFailure"),
        (.providerError(provider: .groq, statusCode: 503, message: "Overloaded"), "providerUnavailable"),
        (.openAIError(statusCode: 500, message: "Server error"), "providerUnavailable"),
        (.providerError(provider: .openRouter, statusCode: 402, message: "Add credits"), "providerError")
    ])
    func errorCodes(error: PolylensError, code: String) async throws {
        let dispatcher = makeDispatcher(openAIClient: FailingTranslationClient(error: error))

        let response = await dispatcher.handle([
            "type": "translateBatch",
            "segments": [["id": "seg-1", "text": "Hello"]]
        ])

        let failure = try #require(response["error"] as? [String: Any])
        #expect(failure["code"] as? String == code)
        #expect(failure["message"] as? String == error.localizedDescription)
    }

    @Test("unknown message type returns structured error")
    func unknownMessageType() async throws {
        let dispatcher = makeDispatcher()

        let response = await dispatcher.handle(["type": "blast-off"])

        #expect(response["ok"] as? Bool == false)
        let error = try #require(response["error"] as? [String: Any])
        #expect(error["code"] as? String == "unknownMessage")
    }

    @Test("nil message returns invalidMessage error")
    func nilMessage() async throws {
        let dispatcher = makeDispatcher()

        let response = await dispatcher.handle(nil)

        #expect(response["ok"] as? Bool == false)
        let error = try #require(response["error"] as? [String: Any])
        #expect(error["code"] as? String == "invalidMessage")
    }
}
