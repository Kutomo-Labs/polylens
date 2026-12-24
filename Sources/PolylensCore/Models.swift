import Foundation

public struct TranslationUsage: Codable, Equatable, Sendable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var totalTokens: Int?

    public init(
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        totalTokens: Int? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
    }
}

extension TranslationUsage {
    /// Field-wise sum, treating missing values as zero. Used to aggregate usage
    /// across sub-batches when one translate call fans out into several requests.
    public func adding(_ other: TranslationUsage) -> TranslationUsage {
        TranslationUsage(
            inputTokens: (inputTokens ?? 0) + (other.inputTokens ?? 0),
            outputTokens: (outputTokens ?? 0) + (other.outputTokens ?? 0),
            totalTokens: (totalTokens ?? 0) + (other.totalTokens ?? 0)
        )
    }
}

public enum TranslationProvider: String, Codable, CaseIterable, Sendable {
    case openAI = "openai"
    case gemini = "gemini"
    case openRouter = "openrouter"
    case groq = "groq"
    /// The user's ChatGPT plan, through a sign-in instead of an API key.
    case chatGPT = "chatgpt"

    /// Connection label shown as the badge next to a model id in the UI.
    public var displayName: String {
        switch self {
        case .openAI: "OpenAI"
        case .gemini: "Google"
        case .openRouter: "OpenRouter"
        case .groq: "Groq"
        case .chatGPT: "ChatGPT"
        }
    }

    /// The ChatGPT sign-in belongs to one device, so its models would be
    /// unusable on the others.
    public var syncsAcrossDevices: Bool { self != .chatGPT }
}

/// A curated `(provider, modelId)` pick. The model id is stored in its native
/// form (`gpt-5.4-mini`, `minimax/minimax-m2`); the provider is metadata, not
/// part of the id, so OpenRouter's own `vendor/model` slash never collides with
/// a connection prefix.
public struct SavedModel: Codable, Equatable, Sendable, Identifiable {
    public var provider: TranslationProvider
    public var modelId: String

    public init(provider: TranslationProvider, modelId: String) {
        self.provider = provider
        self.modelId = modelId
    }

    /// Stable selection token used as `activeModelID` and as a popup `<select>`
    /// value. `|` can't appear in a provider raw value or model id, so it never
    /// collides with OpenRouter's `vendor/model` slashes.
    public var id: String { "\(provider.rawValue)|\(modelId)" }
}

public struct PolylensSettings: Codable, Equatable, Sendable {
    public var targetLanguage: String
    public var savedModels: [SavedModel]
    public var activeModelID: String?
    public var scrollTranslationEnabled: Bool
    public var articleDetectionEnabled: Bool
    public var sessionTokenLimit: Int
    /// Whether this device replicates setup + keys through iCloud. Opt-in,
    /// per-device (default off) — deliberately *not* part of the synced payload,
    /// so each device decides independently. See `ICloudSettingsSync`.
    public var iCloudSyncEnabled: Bool
    public var lastUsage: TranslationUsage

    public init(
        targetLanguage: String = Locale.preferredTargetLanguage(),
        savedModels: [SavedModel] = [],
        activeModelID: String? = nil,
        scrollTranslationEnabled: Bool = true,
        articleDetectionEnabled: Bool = true,
        sessionTokenLimit: Int = AppConstants.defaultSessionTokenLimit,
        iCloudSyncEnabled: Bool = false,
        lastUsage: TranslationUsage = TranslationUsage()
    ) {
        self.targetLanguage = targetLanguage
        self.savedModels = savedModels
        self.activeModelID = activeModelID
        self.scrollTranslationEnabled = scrollTranslationEnabled
        self.articleDetectionEnabled = articleDetectionEnabled
        self.sessionTokenLimit = sessionTokenLimit
        self.iCloudSyncEnabled = iCloudSyncEnabled
        self.lastUsage = lastUsage
    }

    /// The saved model translation should use: the active pointer if it still
    /// resolves, otherwise the first saved model. `nil` when the list is empty.
    public var activeModel: SavedModel? {
        if let activeModelID, let match = savedModels.first(where: { $0.id == activeModelID }) {
            return match
        }
        return savedModels.first
    }
}

public struct TranslationSegment: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

public struct TranslationOutput: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var text: String
    public var detectedSourceLanguage: String?

    public init(id: String, text: String, detectedSourceLanguage: String? = nil) {
        self.id = id
        self.text = text
        self.detectedSourceLanguage = detectedSourceLanguage
    }
}

public struct TranslationBatchResult: Codable, Equatable, Sendable {
    public var translations: [TranslationOutput]
    public var usage: TranslationUsage
    public var modelTypeUsed: String?

    public init(
        translations: [TranslationOutput],
        usage: TranslationUsage = TranslationUsage(),
        modelTypeUsed: String? = nil
    ) {
        self.translations = translations
        self.usage = usage
        self.modelTypeUsed = modelTypeUsed
    }
}

public struct TranslationClientConfiguration: Equatable, Sendable {
    public var targetLanguage: String
    public var sourceLanguage: String?
    public var model: String
    public var apiKey: String
    /// Pre-formatted page context fragment (see `TranslationPrompt.pageContext`)
    /// embedded in the prompt to help the model disambiguate. Optional and
    /// advisory only.
    public var pageContext: String?

    public init(
        targetLanguage: String,
        sourceLanguage: String? = nil,
        model: String,
        apiKey: String,
        pageContext: String? = nil
    ) {
        self.targetLanguage = targetLanguage
        self.sourceLanguage = sourceLanguage
        self.model = model
        self.apiKey = apiKey
        self.pageContext = pageContext
    }
}

public protocol TranslationClient: Sendable {
    func translate(
        segments: [TranslationSegment],
        configuration: TranslationClientConfiguration
    ) async throws -> TranslationBatchResult

    /// Performs an inexpensive authenticated round-trip to confirm the API
    /// key works. Throws PolylensError on failure (`.invalidAPIKey`,
    /// `.networkFailure`, etc).
    func verifyAPIKey(_ apiKey: String) async throws

    /// Performs an authenticated provider model-list lookup to confirm the
    /// model is available to the configured API key.
    func verifyModel(_ model: String, apiKey: String) async throws

    /// Fetches the provider's catalog of selectable models for autocomplete.
    /// Providers with reliable type metadata (Gemini, OpenRouter) pre-filter to
    /// text-capable models; the rest return their full list. Throws PolylensError
    /// on failure (`.invalidAPIKey`, `.networkFailure`, etc).
    func listModels(apiKey: String) async throws -> [ModelCatalogEntry]
}

/// One selectable model in a provider's catalog, used to drive the Add-model
/// autocomplete. `unsupportedCapability` is non-nil only when the catalog
/// metadata clearly shows a gap Polylens cares about (e.g. an OpenRouter model
/// that advertises no structured-output support); it stays in the list but is
/// flagged so the UI can soft-warn.
public struct ModelCatalogEntry: Sendable, Equatable, Identifiable {
    public var id: String
    public var unsupportedCapability: ModelCapability?

    public init(id: String, unsupportedCapability: ModelCapability? = nil) {
        self.id = id
        self.unsupportedCapability = unsupportedCapability
    }
}

/// A provider-model capability that Polylens depends on. Surfaced when a model's
/// catalog metadata indicates it can't fulfill the translation contract.
public enum ModelCapability: Sendable, Equatable {
    /// The model produces text output (i.e. not an image/audio/embedding model).
    case textGeneration
    /// The model honors a JSON-schema structured-output request.
    case structuredOutput
}

public enum PolylensError: Error, Equatable, LocalizedError, Sendable {
    case missingAPIKey
    case invalidAPIKey
    case quotaExceeded
    case openAIError(statusCode: Int, message: String)
    case providerError(provider: TranslationProvider, statusCode: Int, message: String)
    case networkFailure(String)
    case invalidResponse
    case malformedStructuredOutput(provider: TranslationProvider)
    case invalidModel
    case modelCapabilityUnsupported(provider: TranslationProvider, capability: ModelCapability)
    case requestTooLarge
    case sessionUsageLimitReached
    // Keep new cases appended at the end: this enum isn't resilient, so
    // inserting mid-list shifts later cases' discriminants and can desync
    // stale incremental-build artifacts across modules.
    case responseTruncated(provider: TranslationProvider)
    case requestTooLargeForProvider(provider: TranslationProvider)
    /// A transient 429 rate limit (distinct from `quotaExceeded`, which is a hard
    /// credit/quota exhaustion). Retried with backoff by `TranslationRetry`.
    case rateLimited(provider: TranslationProvider)
    case chatGPTSignInRequired
    case chatGPTSignInFailed(String)
    /// The user's plan limit, or the limit they set for Polylens.
    case chatGPTUsageLimitReached
    case chatGPTPlanUnavailable

    /// Stable identifier for the extension's JavaScript, without associated
    /// values. `content.js` lists the codes it may retry automatically
    /// (`TRANSIENT_ERROR_CODES`), so rename them in both places.
    nonisolated public var code: String {
        switch self {
        case .missingAPIKey: "missingAPIKey"
        case .invalidAPIKey: "invalidAPIKey"
        case .quotaExceeded: "quotaExceeded"
        case .openAIError, .providerError:
            TranslationRetry.isTransient(self) ? "providerUnavailable" : "providerError"
        case .networkFailure: "networkFailure"
        case .invalidResponse: "invalidResponse"
        case .malformedStructuredOutput: "malformedStructuredOutput"
        case .invalidModel: "invalidModel"
        case .modelCapabilityUnsupported: "modelCapabilityUnsupported"
        case .requestTooLarge: "requestTooLarge"
        case .sessionUsageLimitReached: "sessionUsageLimitReached"
        case .responseTruncated: "responseTruncated"
        case .requestTooLargeForProvider: "requestTooLargeForProvider"
        case .rateLimited: "rateLimited"
        case .chatGPTSignInRequired: "chatGPTSignInRequired"
        case .chatGPTSignInFailed: "chatGPTSignInFailed"
        case .chatGPTUsageLimitReached: "chatGPTUsageLimitReached"
        case .chatGPTPlanUnavailable: "chatGPTPlanUnavailable"
        }
    }

    nonisolated public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            "Add your API key in the Polylens app."
        case .invalidAPIKey:
            "This API key was rejected — check it and try again."
        case .quotaExceeded:
            "The provider reported that your usage limit has been reached."
        case let .rateLimited(provider):
            "\(provider.displayName) is rate-limiting requests right now. Polylens retried automatically — wait a moment and try again, or translate a smaller selection."
        case let .openAIError(_, message):
            message
        case let .providerError(_, _, message):
            message
        case let .networkFailure(message):
            message
        case .invalidResponse:
            "The provider returned an unreadable response."
        case let .malformedStructuredOutput(provider):
            "\(provider.displayName) didn't return valid structured output for this model. Some models don't reliably support it — try a different model."
        case let .responseTruncated(provider):
            "\(provider.displayName) cut the response off before it finished (output-length limit). Try again, translate a smaller selection, or pick a model with a larger output limit."
        case let .requestTooLargeForProvider(provider):
            "\(provider.displayName) rejected the request as too large for this model or tier, even after splitting it. Pick a model with higher limits or raise your service tier."
        case .invalidModel:
            "Enter a valid model id."
        case let .modelCapabilityUnsupported(provider, capability):
            switch capability {
            case .textGeneration:
                "This doesn't look like a text model on \(provider.displayName). It was added, but it may not translate."
            case .structuredOutput:
                "This \(provider.displayName) model may not support structured JSON output, which Polylens needs. It was added, but translations could fail."
            }
        case .requestTooLarge:
            "The translation request is too large."
        case .sessionUsageLimitReached:
            "Translation paused because this page reached the session usage limit."
        case .chatGPTSignInRequired:
            "Sign in with ChatGPT again in the Polylens app."
        case let .chatGPTSignInFailed(message):
            message
        case .chatGPTUsageLimitReached:
            "You've reached a ChatGPT usage limit. Check your plan and the limit for Polylens at chatgpt.com/settings/usage, or switch models."
        case .chatGPTPlanUnavailable:
            "This ChatGPT account can't be used for translation. A Plus or Pro plan is needed, and a workspace may block it."
        }
    }
}

public extension String {
    nonisolated var isValidOpenAIModelIdentifier: Bool {
        isValidProviderModelIdentifier
    }

    nonisolated var isValidGeminiModelIdentifier: Bool {
        isValidProviderModelIdentifier
    }

    nonisolated var isValidProviderModelIdentifier: Bool {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else {
            return false
        }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar) &&
            !CharacterSet.controlCharacters.contains(scalar)
        }
    }
}

public extension Locale {
    nonisolated static func preferredTargetLanguage() -> String {
        let language = Locale.preferredLanguages.first ?? "en-US"
        let locale = Locale(identifier: language)
        let languageCode = locale.language.languageCode?.identifier.uppercased() ?? "EN"
        let regionCode = locale.region?.identifier.uppercased()

        let code = switch (languageCode, regionCode) {
        case ("EN", "GB"): "EN-GB"
        case ("EN", _): "EN-US"
        case ("PT", "BR"): "PT-BR"
        case ("PT", _): "PT-PT"
        case ("ZH", "TW"), ("ZH", "HK"), ("ZH", "MO"): "ZH-HANT"
        case ("ZH", _): "ZH-HANS"
        case ("NO", _): "NB"
        default: languageCode
        }
        // A device language we don't offer would leave the pickers blank.
        return TargetLanguage.all.contains { $0.code == code } ? code : "EN-US"
    }
}
