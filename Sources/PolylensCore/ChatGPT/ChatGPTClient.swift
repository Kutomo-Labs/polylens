import Foundation
import os.log

/// An error answer from OpenAI. The body is `{"error": {…}}`, `{"error": "code"}`
/// from the token endpoint, or `{"detail": …}` when a request isn't admitted.
struct ChatGPTFailure {
    var statusCode: Int
    var code: String?
    var message: String

    init(statusCode: Int, data: Data) {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = root?["error"] as? [String: Any]
        self.statusCode = statusCode
        code = error?["code"] as? String ?? root?["error"] as? String
        message = error?["message"] as? String
            ?? root?["error_description"] as? String
            ?? root?["detail"] as? String
            ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)
    }

    init(statusCode: Int, code: String?, message: String) {
        self.statusCode = statusCode
        self.code = code
        self.message = message
    }

    /// `statusCode` is 200 when the failure arrived inside a stream, so known
    /// codes are checked first.
    var error: PolylensError {
        switch code {
        case "subscription_sharing_usage_limit_exceeded":
            return .chatGPTUsageLimitReached
        case "subscription_sharing_user_not_eligible":
            return .chatGPTPlanUnavailable
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable", "server_error":
            // Reported as 503 so TranslationRetry tries once more.
            return .providerError(provider: .chatGPT, statusCode: 503, message: message)
        case "rate_limit_exceeded":
            return .rateLimited(provider: .chatGPT)
        default:
            break
        }
        if TranslationRetry.indicatesRequestTooLarge(statusCode: statusCode, message: message) {
            return .requestTooLargeForProvider(provider: .chatGPT)
        }
        switch statusCode {
        case 401: return .chatGPTSignInRequired
        case 429: return .rateLimited(provider: .chatGPT)
        default: return .providerError(provider: .chatGPT, statusCode: statusCode, message: message)
        }
    }
}

/// Translates on the user's ChatGPT plan through the public Responses API.
/// Compared with `OpenAIClient`, this route only streams, rejects
/// `max_output_tokens`, and uses the session's token instead of an API key:
/// https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations
public struct ChatGPTClient: TranslationClient {
    private struct ModelList: Decodable {
        struct Model: Decodable {
            var slug: String
            var visibility: String?
        }

        var models: [Model]
    }

    private let session: ChatGPTSession
    private let transport: any HTTPTransport
    private let batcher: TranslationBatcher
    private let logger = Logger(subsystem: "com.kutomo.polylens", category: "ChatGPTClient")

    public init(
        session: ChatGPTSession,
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        batcher: TranslationBatcher = TranslationBatcher()
    ) {
        self.session = session
        self.transport = transport
        self.batcher = batcher
    }

    /// `configuration.apiKey` is ignored: the token comes from the session.
    public func translate(
        segments: [TranslationSegment],
        configuration: TranslationClientConfiguration
    ) async throws -> TranslationBatchResult {
        let model = configuration.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard model.isValidProviderModelIdentifier else {
            throw PolylensError.invalidModel
        }
        return try await TranslationRetry.run(
            batches: try batcher.batches(for: segments), modelTypeUsed: model
        ) { batch, reducedOutputTokens, requestTimeout in
            // The retry layer is asking for a smaller output cap, which this
            // route doesn't have. Repeating the same request wouldn't help.
            guard reducedOutputTokens == nil else {
                throw PolylensError.requestTooLargeForProvider(provider: .chatGPT)
            }
            return try await translateSingleBatch(
                batch, model: model, configuration: configuration, timeout: requestTimeout
            )
        }
    }

    private func translateSingleBatch(
        _ segments: [TranslationSegment],
        model: String,
        configuration: TranslationClientConfiguration,
        timeout: TimeInterval
    ) async throws -> TranslationBatchResult {
        var request = URLRequest(url: OpenAIClient.responsesURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(JSONValue.object([
            "model": .string(model),
            "store": .bool(false),
            "stream": .bool(true),
            "instructions": .string(TranslationPrompt.instructions(
                targetLanguage: configuration.targetLanguage,
                sourceLanguage: configuration.sourceLanguage,
                pageContext: configuration.pageContext
            )),
            "input": .array([.object([
                "role": .string("user"),
                "content": .string(try TranslationPrompt.inputPayload(for: segments))
            ])]),
            "text": .object(["format": .object([
                "type": .string("json_schema"),
                "name": .string("translation_batch"),
                "strict": .bool(true),
                "schema": TranslationPrompt.translationsSchema(includeAdditionalProperties: true)
            ])])
        ]))

        let stream = ChatGPTResponseStream(data: try await authorizedData(for: request, timeout: timeout))
        switch stream.outcome {
        case .completed:
            break
        case let .failed(failure):
            logger.error("translate failed: stream error (model=\(model, privacy: .public), code=\(failure.code ?? "nil", privacy: .public))")
            throw failure.error
        case let .incomplete(reason):
            logger.error("translate failed: incomplete (model=\(model, privacy: .public), reason=\(reason ?? "nil", privacy: .public))")
            throw reason == "max_output_tokens"
                ? PolylensError.responseTruncated(provider: .chatGPT)
                : PolylensError.invalidResponse
        case nil:
            logger.error("translate failed: stream ended early (model=\(model, privacy: .public))")
            throw PolylensError.networkFailure("ChatGPT ended the response before it finished.")
        }

        let payload = try? JSONDecoder().decode(OpenAITranslationPayload.self, from: Data(stream.text.utf8))
        let textByID = (payload?.translations ?? []).reduce(into: [:]) { $0[$1.id] = $1.text }
        let translations = segments.compactMap { segment in
            textByID[segment.id].map { TranslationOutput(id: segment.id, text: $0) }
        }
        // As in the other clients, a partial answer is applied; the missing
        // segments are requested again on a later pass.
        guard !translations.isEmpty else {
            logger.error("translate failed: no usable translations (model=\(model, privacy: .public), expected=\(segments.count, privacy: .public), parsed=\(payload != nil, privacy: .public), outputLength=\(stream.text.count, privacy: .public))")
            throw PolylensError.malformedStructuredOutput(provider: .chatGPT)
        }
        return TranslationBatchResult(translations: translations, usage: stream.usage, modelTypeUsed: model)
    }

    // MARK: - Models

    public func verifyAPIKey(_ apiKey: String) async throws {
        _ = try await listModels(apiKey: apiKey)
    }

    public func verifyModel(_ model: String, apiKey: String) async throws {
        guard try await listModels(apiKey: apiKey).contains(where: { $0.id == model }) else {
            throw PolylensError.invalidModel
        }
    }

    /// The models this account's plan includes.
    public func listModels(apiKey: String) async throws -> [ModelCatalogEntry] {
        let data = try await authorizedData(
            for: URLRequest(url: OpenAIClient.modelsURL), timeout: AppConstants.translationRequestTimeout
        )
        guard let list = try? JSONDecoder().decode(ModelList.self, from: data) else {
            throw PolylensError.invalidResponse
        }
        return list.models.filter { $0.visibility == "list" }.map { ModelCatalogEntry(id: $0.slug) }
    }

    // MARK: - Transport

    /// Sends with the session's token. A rejected token is replaced once.
    private func authorizedData(for request: URLRequest, timeout: TimeInterval) async throws -> Data {
        // Renewing the token counts against the same budget as the request.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var token = try await session.accessToken()
        var (data, status) = try await send(request, token: token, deadline: deadline)
        if status == 401 {
            token = try await session.accessToken(replacing: token)
            (data, status) = try await send(request, token: token, deadline: deadline)
        }
        guard (200..<300).contains(status) else {
            throw ChatGPTFailure(statusCode: status, data: data).error
        }
        return data
    }

    private func send(_ request: URLRequest, token: String, deadline: TimeInterval) async throws -> (Data, Int) {
        let remaining = max(1, deadline - ProcessInfo.processInfo.systemUptime)
        var request = request
        request.timeoutInterval = remaining
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("Polylens/0.1.0", forHTTPHeaderField: "User-Agent")

        // `timeoutInterval` restarts with every chunk of a streamed response, so
        // the overall limit needs its own timer.
        return try await withThrowingTaskGroup(of: (Data, Int).self) { [request] group in
            group.addTask {
                do {
                    let (data, response) = try await transport.data(for: request)
                    return (data, response.statusCode)
                } catch let error as PolylensError {
                    throw error
                } catch {
                    throw PolylensError.networkFailure(error.localizedDescription)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(remaining))
                throw PolylensError.networkFailure("ChatGPT did not finish in time.")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }
}

/// The result of a complete server-sent event stream from the Responses API.
struct ChatGPTResponseStream {
    enum Outcome {
        case completed
        case incomplete(reason: String?)
        case failed(ChatGPTFailure)
    }

    private(set) var text = ""
    private(set) var usage = TranslationUsage()
    /// Nil when the stream ended without saying how it went.
    private(set) var outcome: Outcome?

    init(data: Data) {
        // Split on bytes: Swift also counts U+2028 as a line break, and that
        // may appear inside translated text.
        for line in data.split(separator: UInt8(ascii: "\n")) where line.starts(with: Data("data:".utf8)) {
            // Each event is one JSON object that names its own type.
            if let event = (try? JSONSerialization.jsonObject(with: line.dropFirst(5))) as? [String: Any] {
                consume(event)
            }
        }
    }

    private mutating func consume(_ event: [String: Any]) {
        let response = event["response"] as? [String: Any]
        switch event["type"] as? String {
        case "response.output_text.delta":
            text += event["delta"] as? String ?? ""
        case "response.completed":
            outcome = .completed
        case "response.incomplete":
            let details = response?["incomplete_details"] as? [String: Any]
            outcome = .incomplete(reason: details?["reason"] as? String)
        case "response.failed":
            outcome = .failed(Self.failure(response?["error"] as? [String: Any]))
        case "error":
            outcome = .failed(Self.failure(event["error"] as? [String: Any] ?? event))
        default:
            break
        }
        if let counts = response?["usage"] as? [String: Any] {
            usage = TranslationUsage(
                inputTokens: counts["input_tokens"] as? Int,
                outputTokens: counts["output_tokens"] as? Int,
                totalTokens: counts["total_tokens"] as? Int
            )
        }
    }

    private static func failure(_ error: [String: Any]?) -> ChatGPTFailure {
        ChatGPTFailure(
            statusCode: 200,
            code: error?["code"] as? String,
            message: error?["message"] as? String ?? "ChatGPT couldn't complete the request."
        )
    }
}
