import Foundation
import os.log

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PolylensError.invalidResponse
        }
        return (data, httpResponse)
    }
}

public struct OpenAIResponsesRequest: Codable, Equatable, Sendable {
    public struct TextConfiguration: Codable, Equatable, Sendable {
        public var format: ResponseFormat
    }

    public struct ResponseFormat: Codable, Equatable, Sendable {
        enum CodingKeys: String, CodingKey {
            case type
            case name
            case strict
            case schema
        }

        public var type = "json_schema"
        public var name = "translation_batch"
        public var strict = true
        public var schema: JSONValue
    }

    enum CodingKeys: String, CodingKey {
        case model
        case store
        case instructions
        case input
        case text
        case maxOutputTokens = "max_output_tokens"
    }

    public var model: String
    public var store: Bool
    public var instructions: String
    public var input: String
    public var text: TextConfiguration
    public var maxOutputTokens: Int?
}

public enum JSONValue: Codable, Equatable, Sendable {
    case string(String)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value):
            try container.encode(value)
        case let .bool(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        }
    }
}

public struct OpenAIResponsesResponse: Codable, Equatable, Sendable {
    public struct Usage: Codable, Equatable, Sendable {
        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case totalTokens = "total_tokens"
        }

        public var inputTokens: Int?
        public var outputTokens: Int?
        public var totalTokens: Int?

        public init(inputTokens: Int? = nil, outputTokens: Int? = nil, totalTokens: Int? = nil) {
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.totalTokens = totalTokens
        }
    }

    public struct OutputItem: Codable, Equatable, Sendable {
        public struct ContentItem: Codable, Equatable, Sendable {
            public var type: String?
            public var text: String?
            public var refusal: String?
        }

        public var type: String?
        public var role: String?
        public var content: [ContentItem]?
    }

    public struct IncompleteDetails: Codable, Equatable, Sendable {
        public var reason: String?
    }

    public var output: [OutputItem]?
    public var outputText: String?
    public var usage: Usage?
    public var status: String?
    public var incompleteDetails: IncompleteDetails?

    enum CodingKeys: String, CodingKey {
        case output
        case outputText = "output_text"
        case usage
        case status
        case incompleteDetails = "incomplete_details"
    }
}

public struct OpenAITranslationPayload: Codable, Equatable, Sendable {
    public struct Translation: Codable, Equatable, Sendable {
        public var id: String
        public var text: String
    }

    public var translations: [Translation]
}

public struct OpenAIErrorResponse: Codable, Equatable, Sendable {
    public struct APIError: Codable, Equatable, Sendable {
        public var message: String?
        public var type: String?
        public var code: String?
    }

    public var error: APIError?
}

public struct OpenAIModelsResponse: Codable, Equatable, Sendable {
    public struct Model: Codable, Equatable, Sendable {
        public var id: String
    }

    public var data: [Model]
}

public struct OpenAIClient: TranslationClient {
    public static let responsesURL = URL(string: "https://api.openai.com/v1/responses")!
    public static let modelsURL = URL(string: "https://api.openai.com/v1/models")!

    private let transport: any HTTPTransport
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()
    private let batcher: TranslationBatcher
    private let logger = Logger(subsystem: "com.kutomo.polylens", category: "OpenAIClient")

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
        guard trimmedModel.isValidOpenAIModelIdentifier else {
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
            return TranslationBatchResult(
                translations: response.translations,
                usage: TranslationUsage(
                    inputTokens: response.usage.inputTokens ?? 0,
                    outputTokens: response.usage.outputTokens ?? 0,
                    totalTokens: response.usage.totalTokens ?? 0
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
    ) async throws -> (translations: [TranslationOutput], usage: OpenAIResponsesResponse.Usage) {
        var request = URLRequest(url: Self.responsesURL)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("Polylens/0.1.0", forHTTPHeaderField: "User-Agent")
        let inputPayload = try TranslationPrompt.inputPayload(for: segments)
        request.httpBody = try jsonEncoder.encode(OpenAIResponsesRequest(
            model: model,
            store: false,
            instructions: TranslationPrompt.instructions(targetLanguage: targetLanguage, sourceLanguage: sourceLanguage, pageContext: pageContext),
            input: inputPayload,
            text: OpenAIResponsesRequest.TextConfiguration(format: OpenAIResponsesRequest.ResponseFormat(schema: Self.schema)),
            maxOutputTokens: maxOutputTokensOverride ?? TranslationPrompt.recommendedMaxOutputTokens(forInputByteCount: inputPayload.utf8.count)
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
            throw mapOpenAIError(statusCode: response.statusCode, data: data)
        }

        let decoded: OpenAIResponsesResponse
        do {
            decoded = try jsonDecoder.decode(OpenAIResponsesResponse.self, from: data)
        } catch {
            throw PolylensError.invalidResponse
        }

        // A `status` of "incomplete" with reason "max_output_tokens" means the
        // Responses API cut generation off at the output limit — the JSON is
        // truncated, distinct from a model returning an off-schema shape.
        let incompleteReason = decoded.incompleteDetails?.reason
        let truncated = decoded.status == "incomplete" && incompleteReason == "max_output_tokens"

        let outputText: String
        do {
            outputText = try extractOutputText(from: decoded)
        } catch {
            logger.error("translate failed: empty/missing output (model=\(model, privacy: .public), status=\(decoded.status ?? "nil", privacy: .public), incompleteReason=\(incompleteReason ?? "nil", privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .openAI) : PolylensError.invalidResponse
        }

        guard
            let payload = try? jsonDecoder.decode(OpenAITranslationPayload.self, from: Data(outputText.utf8))
        else {
            logger.error("translate failed: JSON parse (model=\(model, privacy: .public), status=\(decoded.status ?? "nil", privacy: .public), incompleteReason=\(incompleteReason ?? "nil", privacy: .public), outputLength=\(outputText.count, privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .openAI) : PolylensError.invalidResponse
        }
        let translationsByID = payload.translations.reduce(into: [String: String]()) { result, translation in
            result[translation.id] = translation.text
        }
        let translations = segments.compactMap { segment -> TranslationOutput? in
            guard let text = translationsByID[segment.id] else {
                return nil
            }
            return TranslationOutput(id: segment.id, text: text)
        }

        guard !translations.isEmpty else {
            logger.error("translate failed: no usable translations (model=\(model, privacy: .public), expected=\(segments.count, privacy: .public), status=\(decoded.status ?? "nil", privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .openAI) : PolylensError.invalidResponse
        }
        if translations.count < segments.count {
            // The model dropped or merged some segments but returned valid items
            // for the rest. Apply what came back rather than failing the whole
            // chunk; the missing segments get retried on later scroll passes.
            logger.notice("translate partial: applied \(translations.count, privacy: .public) of \(segments.count, privacy: .public) (model=\(model, privacy: .public), status=\(decoded.status ?? "nil", privacy: .public))")
        }

        return (
            translations,
            decoded.usage ?? OpenAIResponsesResponse.Usage(inputTokens: nil, outputTokens: nil, totalTokens: nil)
        )
    }

    public func verifyAPIKey(_ apiKey: String) async throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PolylensError.missingAPIKey }

        let (data, response) = try await modelsResponse(apiKey: trimmed)

        guard (200..<300).contains(response.statusCode) else {
            throw mapOpenAIError(statusCode: response.statusCode, data: data)
        }
    }

    public func verifyModel(_ model: String, apiKey: String) async throws {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedModel.isValidOpenAIModelIdentifier else { throw PolylensError.invalidModel }

        let catalog = try await listModels(apiKey: apiKey)
        guard catalog.contains(where: { $0.id == trimmedModel }) else {
            throw PolylensError.invalidModel
        }
    }

    /// OpenAI's `/v1/models` returns only ids (no type metadata), so the full
    /// catalog is surfaced as-is — the Add-model UI shows everything.
    public func listModels(apiKey: String) async throws -> [ModelCatalogEntry] {
        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAPIKey.isEmpty else { throw PolylensError.missingAPIKey }

        let (data, response) = try await modelsResponse(apiKey: trimmedAPIKey)
        guard (200..<300).contains(response.statusCode) else {
            throw mapOpenAIError(statusCode: response.statusCode, data: data)
        }

        do {
            let decoded = try jsonDecoder.decode(OpenAIModelsResponse.self, from: data)
            return decoded.data.map { ModelCatalogEntry(id: $0.id) }
        } catch {
            throw PolylensError.invalidResponse
        }
    }

    private func modelsResponse(apiKey: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: Self.modelsURL)
        request.httpMethod = "GET"
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.addValue("Polylens/0.1.0", forHTTPHeaderField: "User-Agent")

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.data(for: request)
        } catch let error as PolylensError {
            throw error
        } catch {
            throw PolylensError.networkFailure(error.localizedDescription)
        }
        return (data, response)
    }

    public func mapOpenAIError(statusCode: Int, data: Data) -> PolylensError {
        let decoded = try? jsonDecoder.decode(OpenAIErrorResponse.self, from: data)
        let message = decoded?.error?.message ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)

        if TranslationRetry.indicatesRequestTooLarge(statusCode: statusCode, message: message) {
            return .requestTooLargeForProvider(provider: .openAI)
        }

        switch statusCode {
        case 401, 403:
            return .invalidAPIKey
        case 429:
            return TranslationRetry.indicatesQuotaExhausted(message: message)
                ? .quotaExceeded
                : .rateLimited(provider: .openAI)
        default:
            return .openAIError(statusCode: statusCode, message: message)
        }
    }

    private func extractOutputText(from response: OpenAIResponsesResponse) throws -> String {
        if let outputText = response.outputText, !outputText.isEmpty {
            return outputText
        }

        let textItems = response.output?
            .flatMap { $0.content ?? [] }
            .compactMap { item -> String? in
                if item.type == "refusal" {
                    return nil
                }
                return item.text
            } ?? []

        guard let joined = textItems.first(where: { !$0.isEmpty }) else {
            throw PolylensError.invalidResponse
        }
        return joined
    }

    private static let schema: JSONValue = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "required": .array([.string("translations")]),
        "properties": .object([
            "translations": .object([
                "type": .string("array"),
                "items": .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("id"), .string("text")]),
                    "properties": .object([
                        "id": .object(["type": .string("string")]),
                        "text": .object(["type": .string("string")])
                    ])
                ])
            ])
        ])
    ])
}
