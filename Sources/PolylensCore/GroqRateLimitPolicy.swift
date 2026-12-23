import Foundation

enum GroqRateLimitPolicy {
    static let defaultTokensPerMinuteLimit = 6_000
    static let minimumMaxOutputTokens = 512
    static let safetyMarginTokens = 256

    private static let estimatedBytesPerToken = 3
    private static let maximumRequestReservationDivisor = 2
    private static let knownTokensPerMinuteLimits: [String: Int] = [
        "allam-2-7b": 6_000,
        "groq/compound": 70_000,
        "groq/compound-mini": 70_000,
        "llama-3.1-8b-instant": 6_000,
        "llama-3.3-70b-versatile": 12_000,
        "meta-llama/llama-4-scout-17b-16e-instruct": 30_000,
        "meta-llama/llama-prompt-guard-2-22m": 15_000,
        "meta-llama/llama-prompt-guard-2-86m": 15_000,
        "openai/gpt-oss-120b": 8_000,
        "openai/gpt-oss-20b": 8_000,
        "openai/gpt-oss-safeguard-20b": 8_000,
        "qwen/qwen3-32b": 6_000
    ]

    static func tokensPerMinuteLimit(for model: String) -> Int {
        knownTokensPerMinuteLimits[model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
            ?? defaultTokensPerMinuteLimit
    }

    static func maxOutputTokens(
        inputPayload: String,
        targetLanguage: String,
        sourceLanguage: String?,
        pageContext: String? = nil,
        model: String,
        preferredMaxOutputTokens: Int
    ) throws -> Int {
        let requestBody = try requestBodyData(
            inputPayload: inputPayload,
            targetLanguage: targetLanguage,
            sourceLanguage: sourceLanguage,
            pageContext: pageContext,
            model: model,
            maxOutputTokens: preferredMaxOutputTokens
        )
        return try maxOutputTokens(
            requestBodyByteCount: requestBody.count,
            model: model,
            preferredMaxOutputTokens: preferredMaxOutputTokens
        )
    }

    static func maxOutputTokens(
        requestBodyByteCount: Int,
        model: String,
        preferredMaxOutputTokens: Int
    ) throws -> Int {
        let promptTokens = estimatedPromptTokens(forRequestBodyByteCount: requestBodyByteCount)
        let budget = maximumRequestReservation(for: model) - promptTokens - safetyMarginTokens
        let capped = min(preferredMaxOutputTokens, budget)
        guard capped >= minimumMaxOutputTokens else {
            throw PolylensError.requestTooLargeForProvider(provider: .groq)
        }
        return capped
    }

    static func maximumRequestReservation(for model: String) -> Int {
        tokensPerMinuteLimit(for: model) / maximumRequestReservationDivisor
    }

    static func reservedTokens(
        requestBodyByteCount: Int,
        maxOutputTokens: Int
    ) -> Int {
        estimatedPromptTokens(forRequestBodyByteCount: requestBodyByteCount)
            + maxOutputTokens
            + safetyMarginTokens
    }

    static func estimatedPromptTokens(forRequestBodyByteCount byteCount: Int) -> Int {
        max(1, (byteCount + estimatedBytesPerToken - 1) / estimatedBytesPerToken)
    }

    static func requestBodyData(
        inputPayload: String,
        targetLanguage: String,
        sourceLanguage: String?,
        pageContext: String? = nil,
        model: String,
        maxOutputTokens: Int
    ) throws -> Data {
        try JSONEncoder().encode(GroqChatRequest.translation(
            model: model,
            targetLanguage: targetLanguage,
            sourceLanguage: sourceLanguage,
            pageContext: pageContext,
            inputPayload: inputPayload,
            maxOutputTokens: maxOutputTokens
        ))
    }
}

extension GroqChatRequest {
    static func translation(
        model: String,
        targetLanguage: String,
        sourceLanguage: String?,
        pageContext: String? = nil,
        inputPayload: String,
        maxOutputTokens: Int
    ) -> GroqChatRequest {
        GroqChatRequest(
            model: model,
            messages: [
                GroqChatRequest.Message(
                    role: "system",
                    content: TranslationPrompt.instructions(targetLanguage: targetLanguage, sourceLanguage: sourceLanguage, pageContext: pageContext)
                ),
                GroqChatRequest.Message(
                    role: "user",
                    content: inputPayload
                )
            ],
            responseFormat: GroqChatRequest.ResponseFormat(
                jsonSchema: GroqChatRequest.ResponseFormat.JSONSchema(
                    name: "translation_batch",
                    strict: false,
                    schema: TranslationPrompt.translationsSchema(includeAdditionalProperties: false)
                )
            ),
            maxTokens: maxOutputTokens
        )
    }
}
