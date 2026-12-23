import Foundation
import os.log

public struct GroqChatRequest: Codable, Equatable, Sendable {
    public struct Message: Codable, Equatable, Sendable {
        public var role: String
        public var content: String
    }

    public struct ResponseFormat: Codable, Equatable, Sendable {
        public struct JSONSchema: Codable, Equatable, Sendable {
            public var name: String
            public var strict: Bool
            public var schema: JSONValue
        }

        enum CodingKeys: String, CodingKey {
            case type
            case jsonSchema = "json_schema"
        }

        public var type = "json_schema"
        public var jsonSchema: JSONSchema
    }

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case responseFormat = "response_format"
        case maxTokens = "max_tokens"
    }

    public var model: String
    public var messages: [Message]
    public var responseFormat: ResponseFormat
    public var maxTokens: Int?
}

public struct GroqChatResponse: Codable, Equatable, Sendable {
    public struct Choice: Codable, Equatable, Sendable {
        public struct Message: Codable, Equatable, Sendable {
            public var content: String?
        }

        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }

        public var message: Message?
        public var finishReason: String?
    }

    public struct Usage: Codable, Equatable, Sendable {
        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens"
            case completionTokens = "completion_tokens"
            case totalTokens = "total_tokens"
        }

        public var promptTokens: Int?
        public var completionTokens: Int?
        public var totalTokens: Int?
    }

    public var choices: [Choice]?
    public var usage: Usage?
}

public struct GroqErrorResponse: Codable, Equatable, Sendable {
    public struct APIError: Codable, Equatable, Sendable {
        public var message: String?
    }

    public var error: APIError?
}

public struct GroqModelsResponse: Codable, Equatable, Sendable {
    public struct Model: Codable, Equatable, Sendable {
        public var id: String
    }

    public var data: [Model]
}

/// Groq exposes an OpenAI-compatible Chat Completions API
/// (`https://api.groq.com/openai/v1`) in front of many open models. We request
/// JSON-schema structured output, but with `strict: false` because Groq's
/// constrained-decoding (`strict: true`) is limited to a few models while
/// best-effort json_schema is honored much more widely. Parsing is defensive
/// (shared with `OpenRouterClient.extractJSONObject`) so models that wrap their
/// JSON in prose or code fences still work. Unlike OpenRouter there is no
/// dedicated auth endpoint, so key verification hits the models list.
public struct GroqClient: TranslationClient {
    public static let chatCompletionsURL = URL(string: "https://api.groq.com/openai/v1/chat/completions")!
    public static let modelsURL = URL(string: "https://api.groq.com/openai/v1/models")!

    private let transport: any HTTPTransport
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()
    private let batcher: TranslationBatcher
    private let logger = Logger(subsystem: "com.kutomo.polylens", category: "GroqClient")

    public init(transport: any HTTPTransport = URLSessionHTTPTransport(), batcher: TranslationBatcher = TranslationBatcher()) {
        self.transport = transport
        self.batcher = batcher
    }

    public func translate(
        segments: [TranslationSegment],
        configuration: TranslationClientConfiguration
    ) async throws -> TranslationBatchResult {
        try await translate(
            segments: segments,
            targetLanguage: configuration.targetLanguage,
            sourceLanguage: configuration.sourceLanguage,
            model: configuration.model,
            apiKey: configuration.apiKey,
            pageContext: configuration.pageContext
        )
    }

    public func translate(
        segments: [TranslationSegment],
        targetLanguage: String,
        sourceLanguage: String? = nil,
        model: String,
        apiKey: String,
        pageContext: String? = nil
    ) async throws -> TranslationBatchResult {
        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAPIKey.isEmpty else {
            throw PolylensError.missingAPIKey
        }

        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedModel.isValidProviderModelIdentifier else {
            throw PolylensError.invalidModel
        }

        let batches = try batcher.batches(for: segments)

        return try await TranslationRetry.run(batches: batches, modelTypeUsed: trimmedModel) { batch, maxOutputTokens, requestTimeout in
            let response = try await translateSingleBatch(
                segments: batch,
                targetLanguage: targetLanguage,
                sourceLanguage: sourceLanguage,
                model: trimmedModel,
                apiKey: trimmedAPIKey,
                pageContext: pageContext,
                maxOutputTokensOverride: maxOutputTokens,
                requestTimeout: requestTimeout
            )
            let batchInput = response.usage.promptTokens ?? 0
            let batchOutput = response.usage.completionTokens ?? 0
            return TranslationBatchResult(
                translations: response.translations,
                usage: TranslationUsage(
                    inputTokens: batchInput,
                    outputTokens: batchOutput,
                    totalTokens: response.usage.totalTokens ?? (batchInput + batchOutput)
                ),
                modelTypeUsed: trimmedModel
            )
        }
    }

    private func translateSingleBatch(
        segments: [TranslationSegment],
        targetLanguage: String,
        sourceLanguage: String?,
        model: String,
        apiKey: String,
        pageContext: String?,
        maxOutputTokensOverride: Int?,
        requestTimeout: TimeInterval
    ) async throws -> (translations: [TranslationOutput], usage: GroqChatResponse.Usage) {
        var request = URLRequest(url: Self.chatCompletionsURL)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        applyHeaders(to: &request, apiKey: apiKey, contentType: "application/json")
        let inputPayload = try TranslationPrompt.inputPayload(for: segments)
        let preferredMaxOutputTokens = maxOutputTokensOverride
            ?? TranslationPrompt.recommendedMaxOutputTokens(forInputByteCount: inputPayload.utf8.count)
        let maxOutputTokens = try GroqRateLimitPolicy.maxOutputTokens(
            inputPayload: inputPayload,
            targetLanguage: targetLanguage,
            sourceLanguage: sourceLanguage,
            pageContext: pageContext,
            model: model,
            preferredMaxOutputTokens: preferredMaxOutputTokens
        )
        request.httpBody = try jsonEncoder.encode(GroqChatRequest.translation(
            model: model,
            targetLanguage: targetLanguage,
            sourceLanguage: sourceLanguage,
            pageContext: pageContext,
            inputPayload: inputPayload,
            maxOutputTokens: maxOutputTokens
        ))

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.data(for: request)
        } catch let error as PolylensError {
            throw error
        } catch {
            throw PolylensError.networkFailure(error.localizedDescription)
        }

        guard (200..<300).contains(response.statusCode) else {
            throw mapGroqError(statusCode: response.statusCode, data: data)
        }

        let decoded: GroqChatResponse
        do {
            decoded = try jsonDecoder.decode(GroqChatResponse.self, from: data)
        } catch {
            // The HTTP envelope itself was unreadable — a transport/provider fault,
            // not the model ignoring our schema.
            throw PolylensError.invalidResponse
        }

        // From here on, any failure means the model returned content that doesn't
        // match the requested structured-output schema. Groq fronts many open
        // models that don't all reliably honor json_schema, so point the user at
        // switching models rather than reporting a generic provider error.
        // `finish_reason == "length"` means the model hit its output-token limit
        // and the JSON is cut off — distinct from a model that ignores the schema.
        let finishReason = decoded.choices?.first?.finishReason
        let truncated = finishReason?.lowercased() == "length"

        let content: String
        do {
            content = try extractContent(from: decoded)
        } catch {
            logger.error("translate failed: empty/missing content (model=\(model, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .groq) : PolylensError.malformedStructuredOutput(provider: .groq)
        }

        let json = OpenRouterClient.extractJSONObject(from: content)
        guard
            let payload = try? jsonDecoder.decode(OpenAITranslationPayload.self, from: Data(json.utf8))
        else {
            logger.error("translate failed: JSON parse (model=\(model, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public), contentLength=\(content.count, privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .groq) : PolylensError.malformedStructuredOutput(provider: .groq)
        }
        let translationsByID = payload.translations.reduce(into: [String: String]()) { result, translation in
            result[translation.id] = translation.text
        }
        let translations = segments.compactMap { segment -> TranslationOutput? in
            guard let text = translationsByID[segment.id] else { return nil }
            return TranslationOutput(id: segment.id, text: text)
        }

        guard !translations.isEmpty else {
            logger.error("translate failed: no usable translations (model=\(model, privacy: .public), expected=\(segments.count, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .groq) : PolylensError.malformedStructuredOutput(provider: .groq)
        }
        if translations.count < segments.count {
            // The model dropped or merged some segments but returned valid items
            // for the rest. Apply what came back rather than failing the whole
            // chunk; the missing segments get retried on later scroll passes.
            logger.notice("translate partial: applied \(translations.count, privacy: .public) of \(segments.count, privacy: .public) (model=\(model, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public))")
        }

        return (translations, decoded.usage ?? GroqChatResponse.Usage())
    }

    public func verifyAPIKey(_ apiKey: String) async throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PolylensError.missingAPIKey }

        var request = URLRequest(url: Self.modelsURL)
        request.httpMethod = "GET"
        applyHeaders(to: &request, apiKey: trimmed)

        let (data, response) = try await send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw mapGroqError(statusCode: response.statusCode, data: data)
        }
    }

    public func verifyModel(_ model: String, apiKey: String) async throws {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedModel.isValidProviderModelIdentifier else { throw PolylensError.invalidModel }

        let catalog = try await listModels(apiKey: apiKey)
        guard catalog.contains(where: { $0.id == trimmedModel }) else {
            throw PolylensError.invalidModel
        }
    }

    /// Groq's OpenAI-compatible model list carries no reliable type metadata, so
    /// the full catalog is surfaced as-is — the Add-model UI shows everything.
    public func listModels(apiKey: String) async throws -> [ModelCatalogEntry] {
        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAPIKey.isEmpty else { throw PolylensError.missingAPIKey }

        var request = URLRequest(url: Self.modelsURL)
        request.httpMethod = "GET"
        applyHeaders(to: &request, apiKey: trimmedAPIKey)

        let (data, response) = try await send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw mapGroqError(statusCode: response.statusCode, data: data)
        }

        do {
            let decoded = try jsonDecoder.decode(GroqModelsResponse.self, from: data)
            return decoded.data.map { ModelCatalogEntry(id: $0.id) }
        } catch {
            throw PolylensError.invalidResponse
        }
    }

    public func mapGroqError(statusCode: Int, data: Data) -> PolylensError {
        let decoded = try? jsonDecoder.decode(GroqErrorResponse.self, from: data)
        let message = decoded?.error?.message ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)

        if TranslationRetry.indicatesRequestTooLarge(statusCode: statusCode, message: message) {
            return .requestTooLargeForProvider(provider: .groq)
        }

        switch statusCode {
        case 401, 403:
            return .invalidAPIKey
        case 429:
            return TranslationRetry.indicatesQuotaExhausted(message: message)
                ? .quotaExceeded
                : .rateLimited(provider: .groq)
        default:
            return .providerError(provider: .groq, statusCode: statusCode, message: message)
        }
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.data(for: request)
        } catch let error as PolylensError {
            throw error
        } catch {
            throw PolylensError.networkFailure(error.localizedDescription)
        }
    }

    private func applyHeaders(to request: inout URLRequest, apiKey: String, contentType: String? = nil) {
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let contentType {
            request.addValue(contentType, forHTTPHeaderField: "Content-Type")
        }
    }

    private func extractContent(from response: GroqChatResponse) throws -> String {
        guard let content = response.choices?
            .compactMap({ $0.message?.content })
            .first(where: { !$0.isEmpty }) else {
            throw PolylensError.malformedStructuredOutput(provider: .groq)
        }
        return content
    }
}
