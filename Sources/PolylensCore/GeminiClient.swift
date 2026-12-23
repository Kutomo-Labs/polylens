import Foundation
import os.log

public struct GeminiRequest: Codable, Equatable, Sendable {
    public struct Content: Codable, Equatable, Sendable {
        public struct Part: Codable, Equatable, Sendable {
            public var text: String
        }
        public var parts: [Part]
        public var role: String?
    }

    public struct GenerationConfig: Codable, Equatable, Sendable {
        enum CodingKeys: String, CodingKey {
            case responseMimeType
            case responseSchema
            case maxOutputTokens
        }
        public var responseMimeType: String
        public var responseSchema: JSONValue
        public var maxOutputTokens: Int?
    }

    public var contents: [Content]
    public var systemInstruction: Content?
    public var generationConfig: GenerationConfig
}

public struct GeminiResponse: Codable, Equatable, Sendable {
    public struct Candidate: Codable, Equatable, Sendable {
        public struct CandidateContent: Codable, Equatable, Sendable {
            public struct Part: Codable, Equatable, Sendable {
                public var text: String?
            }
            public var parts: [Part]?
            public var role: String?
        }
        public var content: CandidateContent?
        public var finishReason: String?
    }

    public struct UsageMetadata: Codable, Equatable, Sendable {
        public var promptTokenCount: Int?
        public var candidatesTokenCount: Int?
        public var thoughtsTokenCount: Int?
        public var totalTokenCount: Int?
    }

    public var candidates: [Candidate]?
    public var usageMetadata: UsageMetadata?
}

public struct GeminiErrorResponse: Codable, Equatable, Sendable {
    public struct APIError: Codable, Equatable, Sendable {
        public var code: Int?
        public var message: String?
        public var status: String?
    }
    public var error: APIError?
}

public struct GeminiModelsResponse: Codable, Equatable, Sendable {
    public struct Model: Codable, Equatable, Sendable {
        public var name: String
        public var baseModelId: String?
        public var supportedGenerationMethods: [String]?
    }

    public var models: [Model]?
    public var nextPageToken: String?
}

public struct GeminiClient: TranslationClient {
    public static let baseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/")!
    public static let modelsBaseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!
    public static let modelsListURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")!

    private let transport: any HTTPTransport
    private let iosBundleIdentifier: String?
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()
    private let batcher: TranslationBatcher
    private let logger = Logger(subsystem: "com.kutomo.polylens", category: "GeminiClient")

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        batcher: TranslationBatcher = TranslationBatcher()
    ) {
        self.init(
            transport: transport,
            batcher: batcher,
            iosBundleIdentifier: GeminiClient.defaultIosBundleIdentifier
        )
    }

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        batcher: TranslationBatcher = TranslationBatcher(),
        iosBundleIdentifier: String?
    ) {
        self.transport = transport
        let trimmedBundleIdentifier = iosBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.iosBundleIdentifier = trimmedBundleIdentifier?.isEmpty == false ? trimmedBundleIdentifier : nil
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
        guard trimmedModel.isValidGeminiModelIdentifier else {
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
            let batchInputTokens = response.usage.promptTokenCount ?? 0
            let batchOutputTokens = (response.usage.candidatesTokenCount ?? 0) + (response.usage.thoughtsTokenCount ?? 0)
            let batchTotalTokens = response.usage.totalTokenCount ?? (batchInputTokens + batchOutputTokens)
            return TranslationBatchResult(
                translations: response.translations,
                usage: TranslationUsage(
                    inputTokens: batchInputTokens,
                    outputTokens: batchOutputTokens,
                    totalTokens: max(batchTotalTokens, batchInputTokens + batchOutputTokens)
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
    ) async throws -> (translations: [TranslationOutput], usage: GeminiResponse.UsageMetadata) {
        let url = try endpointURL(for: model)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        applyHeaders(to: &request, apiKey: apiKey, contentType: "application/json")

        let inputPayload = try TranslationPrompt.inputPayload(for: segments)
        let body = GeminiRequest(
            contents: [
                GeminiRequest.Content(
                    parts: [GeminiRequest.Content.Part(text: inputPayload)],
                    role: "user"
                )
            ],
            systemInstruction: GeminiRequest.Content(
                parts: [GeminiRequest.Content.Part(text: TranslationPrompt.instructions(targetLanguage: targetLanguage, sourceLanguage: sourceLanguage, pageContext: pageContext))],
                role: nil
            ),
            generationConfig: GeminiRequest.GenerationConfig(
                responseMimeType: "application/json",
                responseSchema: TranslationPrompt.translationsSchema(includeAdditionalProperties: false),
                maxOutputTokens: maxOutputTokensOverride ?? TranslationPrompt.recommendedMaxOutputTokens(forInputByteCount: inputPayload.utf8.count)
            )
        )
        request.httpBody = try jsonEncoder.encode(body)

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.data(for: request)
        } catch let error as PolylensError {
            throw error
        } catch {
            throw PolylensError.networkFailure(error.localizedDescription)
        }

        guard (200..<300).contains(response.statusCode) else {
            throw mapGeminiError(statusCode: response.statusCode, data: data)
        }

        let decoded: GeminiResponse
        do {
            decoded = try jsonDecoder.decode(GeminiResponse.self, from: data)
        } catch {
            throw PolylensError.invalidResponse
        }

        // `finishReason == "MAX_TOKENS"` means generation hit the output limit and
        // the JSON is truncated — distinct from an off-schema response.
        let finishReason = decoded.candidates?.first?.finishReason
        let truncated = finishReason == "MAX_TOKENS"

        let outputText: String
        do {
            outputText = try extractOutputText(from: decoded)
        } catch {
            logger.error("translate failed: empty/missing output (model=\(model, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .gemini) : PolylensError.invalidResponse
        }

        guard
            let payload = try? jsonDecoder.decode(OpenAITranslationPayload.self, from: Data(outputText.utf8))
        else {
            logger.error("translate failed: JSON parse (model=\(model, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public), outputLength=\(outputText.count, privacy: .public))")
            throw truncated ? PolylensError.responseTruncated(provider: .gemini) : PolylensError.invalidResponse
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
            throw truncated ? PolylensError.responseTruncated(provider: .gemini) : PolylensError.invalidResponse
        }
        if translations.count < segments.count {
            // The model dropped or merged some segments but returned valid items
            // for the rest. Apply what came back rather than failing the whole
            // chunk; the missing segments get retried on later scroll passes.
            logger.notice("translate partial: applied \(translations.count, privacy: .public) of \(segments.count, privacy: .public) (model=\(model, privacy: .public), finishReason=\(finishReason ?? "nil", privacy: .public))")
        }

        return (translations, decoded.usageMetadata ?? GeminiResponse.UsageMetadata())
    }

    private func endpointURL(for model: String) throws -> URL {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/:")
        guard let escaped = Self.normalizedModelID(model).addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: Self.baseURL.absoluteString + escaped + ":generateContent") else {
            throw PolylensError.invalidModel
        }
        return url
    }

    public func verifyAPIKey(_ apiKey: String) async throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PolylensError.missingAPIKey }

        var request = URLRequest(url: Self.modelsListURL)
        request.httpMethod = "GET"
        applyHeaders(to: &request, apiKey: trimmed)

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.data(for: request)
        } catch let error as PolylensError {
            throw error
        } catch {
            throw PolylensError.networkFailure(error.localizedDescription)
        }

        guard (200..<300).contains(response.statusCode) else {
            throw mapGeminiError(statusCode: response.statusCode, data: data)
        }
    }

    public func verifyModel(_ model: String, apiKey: String) async throws {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedModel.isValidGeminiModelIdentifier else { throw PolylensError.invalidModel }

        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAPIKey.isEmpty else { throw PolylensError.missingAPIKey }

        let wantedModelID = Self.normalizedModelID(trimmedModel)
        var nextPageToken: String?

        repeat {
            let decoded = try await fetchModelsPage(pageToken: nextPageToken, apiKey: trimmedAPIKey)
            if let match = decoded.models?.first(where: { Self.model($0, matches: wantedModelID) }) {
                guard match.supportedGenerationMethods?.contains("generateContent") == true else {
                    throw PolylensError.modelCapabilityUnsupported(provider: .gemini, capability: .textGeneration)
                }
                return
            }
            nextPageToken = decoded.nextPageToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        } while nextPageToken?.isEmpty == false

        throw PolylensError.invalidModel
    }

    /// Gemini exposes per-model `supportedGenerationMethods`, so the catalog is
    /// reliably narrowed to models that support `generateContent` (excluding
    /// embedding/prediction models). Paginates the full list and dedupes by id.
    public func listModels(apiKey: String) async throws -> [ModelCatalogEntry] {
        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAPIKey.isEmpty else { throw PolylensError.missingAPIKey }

        let models = try await fetchAllModels(apiKey: trimmedAPIKey)
        var seen = Set<String>()
        var entries: [ModelCatalogEntry] = []
        for model in models {
            guard model.supportedGenerationMethods?.contains("generateContent") == true else { continue }
            let id = Self.normalizedModelID(model.name)
            if seen.insert(id).inserted {
                entries.append(ModelCatalogEntry(id: id))
            }
        }
        return entries
    }

    private func fetchAllModels(apiKey: String) async throws -> [GeminiModelsResponse.Model] {
        var all: [GeminiModelsResponse.Model] = []
        var nextPageToken: String?
        repeat {
            let decoded = try await fetchModelsPage(pageToken: nextPageToken, apiKey: apiKey)
            all.append(contentsOf: decoded.models ?? [])
            nextPageToken = decoded.nextPageToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        } while nextPageToken?.isEmpty == false
        return all
    }

    private func fetchModelsPage(pageToken: String?, apiKey: String) async throws -> GeminiModelsResponse {
        let url = try Self.modelsListURL(pageSize: 1_000, pageToken: pageToken)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyHeaders(to: &request, apiKey: apiKey)

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.data(for: request)
        } catch let error as PolylensError {
            throw error
        } catch {
            throw PolylensError.networkFailure(error.localizedDescription)
        }

        guard (200..<300).contains(response.statusCode) else {
            throw mapGeminiError(statusCode: response.statusCode, data: data)
        }

        do {
            return try jsonDecoder.decode(GeminiModelsResponse.self, from: data)
        } catch {
            throw PolylensError.invalidResponse
        }
    }

    public func mapGeminiError(statusCode: Int, data: Data) -> PolylensError {
        let decoded = try? jsonDecoder.decode(GeminiErrorResponse.self, from: data)
        let message = decoded?.error?.message ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)

        if TranslationRetry.indicatesRequestTooLarge(statusCode: statusCode, message: message) {
            return .requestTooLargeForProvider(provider: .gemini)
        }

        switch statusCode {
        case 401, 403:
            return .invalidAPIKey
        case 429:
            return TranslationRetry.indicatesQuotaExhausted(message: message)
                ? .quotaExceeded
                : .rateLimited(provider: .gemini)
        default:
            return .providerError(provider: .gemini, statusCode: statusCode, message: message)
        }
    }

    private func applyHeaders(to request: inout URLRequest, apiKey: String, contentType: String? = nil) {
        request.addValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        if let contentType {
            request.addValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let iosBundleIdentifier {
            request.addValue(iosBundleIdentifier, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
        }
        request.addValue("Polylens/0.1.0", forHTTPHeaderField: "User-Agent")
    }

    private static func modelsListURL(pageSize: Int, pageToken: String?) throws -> URL {
        guard var components = URLComponents(url: modelsBaseURL, resolvingAgainstBaseURL: false) else {
            throw PolylensError.invalidResponse
        }
        var items = [URLQueryItem(name: "pageSize", value: "\(pageSize)")]
        if let pageToken, !pageToken.isEmpty {
            items.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw PolylensError.invalidResponse
        }
        return url
    }

    /// Matches a catalog entry to the wanted id. Capability (the `generateContent`
    /// method) is checked separately in `verifyModel` so an id that exists but is the
    /// wrong *type* reports a capability gap rather than masquerading as "not found".
    private static func model(_ model: GeminiModelsResponse.Model, matches wantedModelID: String) -> Bool {
        let identifiers = [
            normalizedModelID(model.name),
            model.baseModelId.map(normalizedModelID)
        ].compactMap { $0 }
        return identifiers.contains(wantedModelID)
    }

    private static func normalizedModelID(_ model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("models/")
            ? String(trimmed.dropFirst("models/".count))
            : trimmed
    }

    private static var defaultIosBundleIdentifier: String? {
        #if os(iOS)
        Bundle.main.bundleIdentifier
        #else
        nil
        #endif
    }

    private func extractOutputText(from response: GeminiResponse) throws -> String {
        let textItems = response.candidates?
            .compactMap(\.content)
            .flatMap { $0.parts ?? [] }
            .compactMap(\.text)
            .filter { !$0.isEmpty } ?? []

        guard let first = textItems.first else {
            throw PolylensError.invalidResponse
        }
        return first
    }
}
