import Foundation
import os.log

public struct OpenRouterChatRequest: Codable, Equatable, Sendable {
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

public struct OpenRouterChatResponse: Codable, Equatable, Sendable {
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

public struct OpenRouterErrorResponse: Codable, Equatable, Sendable {
    public struct APIError: Codable, Equatable, Sendable {
        public var message: String?
    }

    public var error: APIError?
}

public struct OpenRouterModelsResponse: Codable, Equatable, Sendable {
    public struct Model: Codable, Equatable, Sendable {
        public struct Architecture: Codable, Equatable, Sendable {
            enum CodingKeys: String, CodingKey {
                case inputModalities = "input_modalities"
                case outputModalities = "output_modalities"
            }

            public var inputModalities: [String]?
            public var outputModalities: [String]?
        }

        enum CodingKeys: String, CodingKey {
            case id
            case architecture
            case supportedParameters = "supported_parameters"
        }

        public var id: String
        public var architecture: Architecture?
        public var supportedParameters: [String]?

        /// Catalog-derived capability gap, if the metadata is present and clearly
        /// excludes a capability Polylens needs. Returns `nil` when the relevant
        /// field is absent (we stay conservative and don't warn on missing data).
        public var unsupportedCapability: ModelCapability? {
            if let outputs = architecture?.outputModalities, !outputs.contains("text") {
                return .textGeneration
            }
            if let params = supportedParameters,
               !params.contains("structured_outputs"),
               !params.contains("response_format") {
                return .structuredOutput
            }
            return nil
        }
    }

    public var data: [Model]
}

/// OpenRouter exposes an OpenAI-compatible Chat Completions API in front of
/// many providers' models (`vendor/model` ids). We request strict JSON-schema
/// structured output for the models that honor it, but parse defensively so
/// weaker models that wrap their JSON in prose or code fences still work.
public struct OpenRouterClient: TranslationClient {
    public static let chatCompletionsURL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    public static let authKeyURL = URL(string: "https://openrouter.ai/api/v1/auth/key")!
    public static let modelsURL = URL(string: "https://openrouter.ai/api/v1/models")!

    private let transport: any HTTPTransport
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()
    private let batcher: TranslationBatcher
    private let logger = Logger(subsystem: "com.kutomo.polylens", category: "OpenRouterClient")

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
    ) async throws -> (translations: [TranslationOutput], usage: OpenRouterChatResponse.Usage) {
        var request = URLRequest(url: Self.chatCompletionsURL)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        applyHeaders(to: &request, apiKey: apiKey, contentType: "application/json")
        let inputPayload = try TranslationPrompt.inputPayload(for: segments)
        request.httpBody = try jsonEncoder.encode(OpenRouterChatRequest(
            model: model,
            messages: [
                OpenRouterChatRequest.Message(
                    role: "system",
                    content: TranslationPrompt.instructions(targetLanguage: targetLanguage, sourceLanguage: sourceLanguage, pageContext: pageContext)
                ),
                OpenRouterChatRequest.Message(
                    role: "user",
                    content: inputPayload
                )
            ],
            responseFormat: OpenRouterChatRequest.ResponseFormat(
                jsonSchema: OpenRouterChatRequest.ResponseFormat.JSONSchema(
                    name: "translation_batch",
                    strict: true,
                    schema: TranslationPrompt.translationsSchema(includeAdditionalProperties: false)
                )
            ),
            maxTokens: maxOutputTokensOverride ?? TranslationPrompt.recommendedMaxOutputTokens(forInputByteCount: inputPayload.utf8.count)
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
            throw mapOpenRouterError(statusCode: response.statusCode, data: data)
        }

        let decoded: OpenRouterChatResponse
        do {
            decoded = try jsonDecoder.decode(OpenRouterChatResponse.self, from: data)
        } catch {
            // The HTTP envelope itself was unreadable — a transport/provider fault,
            // not the model ignoring our schema.
            throw PolylensError.invalidResponse
        }

        // From here on, any failure means the model returned content that doesn't
        // match the requested structured-output schema. OpenRouter fronts many
        // models that advertise structured-output support but don't reliably
        // honor it, so point the user at switching models rather than reporting a
        // generic provider error.
        // `finish_reason == "length"` means the model hit its output-token limit
        // and the JSON is cut off — a distinct, actionable failure from a model
        // that simply ignores the schema, so report it as such.
        let finishReason = decoded.choices?.first?.finishReason
        let truncated = finishReason?.lowercased() == "length"

        let content: String
        do {
            content = try extractContent(from: decoded)
        } catch {
            logger.error("translate failed: empty/missing content (model=\(model, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .openRouter) : PolylensError.malformedStructuredOutput(provider: .openRouter)
        }

        let json = Self.extractJSONObject(from: content)
        guard
            let payload = try? jsonDecoder.decode(OpenAITranslationPayload.self, from: Data(json.utf8))
        else {
            logger.error("translate failed: JSON parse (model=\(model, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public), contentLength=\(content.count, privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .openRouter) : PolylensError.malformedStructuredOutput(provider: .openRouter)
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
            throw truncated ? PolylensError.responseTruncated(provider: .openRouter) : PolylensError.malformedStructuredOutput(provider: .openRouter)
        }
        if translations.count < segments.count {
            // The model dropped or merged some segments but returned valid items
            // for the rest. Apply what came back rather than failing the whole
            // chunk; the missing segments get retried on later scroll passes.
            logger.notice("translate partial: applied \(translations.count, privacy: .public) of \(segments.count, privacy: .public) (model=\(model, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public))")
        }

        return (translations, decoded.usage ?? OpenRouterChatResponse.Usage())
    }

    public func verifyAPIKey(_ apiKey: String) async throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PolylensError.missingAPIKey }

        var request = URLRequest(url: Self.authKeyURL)
        request.httpMethod = "GET"
        applyHeaders(to: &request, apiKey: trimmed)

        let (data, response) = try await send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw mapOpenRouterError(statusCode: response.statusCode, data: data)
        }
    }

    public func verifyModel(_ model: String, apiKey: String) async throws {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedModel.isValidProviderModelIdentifier else { throw PolylensError.invalidModel }

        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAPIKey.isEmpty else { throw PolylensError.missingAPIKey }

        let models = try await fetchModels(apiKey: trimmedAPIKey)
        guard let match = models.first(where: { $0.id == trimmedModel }) else {
            throw PolylensError.invalidModel
        }
        if let gap = match.unsupportedCapability {
            throw PolylensError.modelCapabilityUnsupported(provider: .openRouter, capability: gap)
        }
    }

    /// OpenRouter exposes reliable modality metadata, so models that can't emit
    /// text at all are dropped from the catalog. A model that merely lacks a
    /// declared structured-output parameter stays in the list, flagged so the UI
    /// can soft-warn rather than hide it.
    public func listModels(apiKey: String) async throws -> [ModelCatalogEntry] {
        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAPIKey.isEmpty else { throw PolylensError.missingAPIKey }

        let models = try await fetchModels(apiKey: trimmedAPIKey)
        return models.compactMap { model in
            let gap = model.unsupportedCapability
            if gap == .textGeneration { return nil }
            return ModelCatalogEntry(id: model.id, unsupportedCapability: gap)
        }
    }

    private func fetchModels(apiKey: String) async throws -> [OpenRouterModelsResponse.Model] {
        var request = URLRequest(url: Self.modelsURL)
        request.httpMethod = "GET"
        applyHeaders(to: &request, apiKey: apiKey)

        let (data, response) = try await send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw mapOpenRouterError(statusCode: response.statusCode, data: data)
        }

        do {
            return try jsonDecoder.decode(OpenRouterModelsResponse.self, from: data).data
        } catch {
            throw PolylensError.invalidResponse
        }
    }

    public func mapOpenRouterError(statusCode: Int, data: Data) -> PolylensError {
        let decoded = try? jsonDecoder.decode(OpenRouterErrorResponse.self, from: data)
        let message = decoded?.error?.message ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)

        if TranslationRetry.indicatesRequestTooLarge(statusCode: statusCode, message: message) {
            return .requestTooLargeForProvider(provider: .openRouter)
        }

        switch statusCode {
        case 401, 403:
            return .invalidAPIKey
        case 429:
            return TranslationRetry.indicatesQuotaExhausted(message: message)
                ? .quotaExceeded
                : .rateLimited(provider: .openRouter)
        default:
            return .providerError(provider: .openRouter, statusCode: statusCode, message: message)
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
        // Optional OpenRouter app-attribution headers used for their rankings.
        request.addValue("https://polylens.app", forHTTPHeaderField: "HTTP-Referer")
        request.addValue("Polylens", forHTTPHeaderField: "X-Title")
        request.addValue("Polylens/0.1.0", forHTTPHeaderField: "User-Agent")
    }

    private func extractContent(from response: OpenRouterChatResponse) throws -> String {
        guard let content = response.choices?
            .compactMap({ $0.message?.content })
            .first(where: { !$0.isEmpty }) else {
            throw PolylensError.malformedStructuredOutput(provider: .openRouter)
        }
        return content
    }

    /// Models that don't fully honor `response_format` sometimes wrap the JSON
    /// in a ```json fence or surround it with prose. Strip fences, then fall
    /// back to the outermost `{ ... }` span.
    static func extractJSONObject(from raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if text.hasPrefix("```") {
            // Drop the opening fence line (``` or ```json) and the closing fence.
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if let fenceClose = text.range(of: "```", options: .backwards) {
                text = String(text[..<fenceClose.lowerBound])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if text.hasPrefix("{"), text.hasSuffix("}") {
            return text
        }

        if let open = text.firstIndex(of: "{"),
           let close = text.lastIndex(of: "}"),
           open < close {
            return String(text[open...close])
        }

        return text
    }
}
