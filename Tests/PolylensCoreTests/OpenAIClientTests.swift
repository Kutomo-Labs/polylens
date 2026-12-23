import Foundation
import Testing
@testable import PolylensCore

private struct OpenAIMockTransport: HTTPTransport {
    var statusCode: Int
    var data: Data
    var capturedRequest: (@Sendable (URLRequest) -> Void)?

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        capturedRequest?(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/2",
            headerFields: nil
        )!
        return (data, response)
    }
}

// OpenAIClient awaits each batch in turn, so a non-locking mock is safe.
private final class SequencedMockTransport: HTTPTransport, @unchecked Sendable {
    private let responses: [Data]
    private var index = 0
    private(set) var capturedRequests: [URLRequest] = []

    init(responses: [Data]) {
        self.responses = responses
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        capturedRequests.append(request)
        let body = responses[index]
        index += 1
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/2",
            headerFields: nil
        )!
        return (body, response)
    }
}

@Suite("OpenAI client")
struct OpenAIClientTests {
    @Test("uses Responses API bearer auth store false model and strict schema")
    func usesResponsesAPIRequestShape() async throws {
        let body = Data(#"{"output_text":"{\"translations\":[{\"id\":\"seg-1\",\"text\":\"Hei\"}]}","usage":{"input_tokens":12,"output_tokens":4,"total_tokens":16}}"#.utf8)

        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: body) { request in
            capturedRequest = request
        })

        let result = try await client.translate(
            segments: [TranslationSegment(id: "seg-1", text: "Hello")],
            targetLanguage: "FI",
            model: "gpt-5.4-mini",
            apiKey: "openai-key"
        )

        let request = try #require(capturedRequest)
        let requestBody = try #require(request.httpBody)
        let decoded = try JSONDecoder().decode(OpenAIResponsesRequest.self, from: requestBody)

        #expect(request.url == OpenAIClient.responsesURL)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer openai-key")
        #expect(decoded.model == "gpt-5.4-mini")
        #expect(decoded.store == false)
        #expect(decoded.text.format.strict == true)
        #expect(decoded.text.format.type == "json_schema")
        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
        #expect(result.usage == TranslationUsage(inputTokens: 12, outputTokens: 4, totalTokens: 16))
        #expect(result.modelTypeUsed == "gpt-5.4-mini")
    }

    @Test("maps output ids back to original segment order")
    func mapsOutputIDsToOriginalOrder() async throws {
        let body = Data(#"{"output_text":"{\"translations\":[{\"id\":\"seg-2\",\"text\":\"Toinen\"},{\"id\":\"seg-1\",\"text\":\"Ensimmäinen\"}]}","usage":{"input_tokens":10,"output_tokens":7,"total_tokens":17}}"#.utf8)
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [
                TranslationSegment(id: "seg-1", text: "First"),
                TranslationSegment(id: "seg-2", text: "Second")
            ],
            targetLanguage: "FI",
            model: "gpt-5.4-mini",
            apiKey: "openai-key"
        )

        #expect(result.translations == [
            TranslationOutput(id: "seg-1", text: "Ensimmäinen"),
            TranslationOutput(id: "seg-2", text: "Toinen")
        ])
    }

    @Test("maps known API errors")
    func mapsKnownErrors() {
        let client = OpenAIClient()
        let body = Data(#"{"error":{"message":"bad key"}}"#.utf8)

        #expect(client.mapOpenAIError(statusCode: 401, data: body) == .invalidAPIKey)
        #expect(client.mapOpenAIError(statusCode: 403, data: body) == .invalidAPIKey)
        // A generic 429 is a transient rate limit (retryable), not a hard quota.
        #expect(client.mapOpenAIError(statusCode: 429, data: body) == .rateLimited(provider: .openAI))
        let quotaBody = Data(#"{"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota"}}"#.utf8)
        #expect(client.mapOpenAIError(statusCode: 429, data: quotaBody) == .quotaExceeded)
    }

    @Test("rejects missing API key and invalid model")
    func rejectsMissingKeyAndInvalidModel() async {
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: Data()))

        await #expect(throws: PolylensError.missingAPIKey) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "gpt-5.4-mini",
                apiKey: " "
            )
        }

        await #expect(throws: PolylensError.invalidModel) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "bad model",
                apiKey: "openai-key"
            )
        }
    }

    @Test("reports truncation when the Responses API stops at the output limit")
    func reportsTruncationOnIncompleteStatus() async {
        // status "incomplete" + reason "max_output_tokens" + cut-off JSON: the
        // output was capped, distinct from an off-schema/unreadable response.
        let body = Data(#"{"output_text":"{\"translations\":[{\"id\":","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}"#.utf8)
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.responseTruncated(provider: .openAI)) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "gpt-5.4-mini",
                apiKey: "openai-key"
            )
        }
    }

    @Test("splits oversized input into multiple requests and preserves segment order")
    func multiBatchAggregation() async throws {
        let transport = SequencedMockTransport(responses: [
            Data(#"{"output_text":"{\"translations\":[{\"id\":\"seg-1\",\"text\":\"Yksi\"},{\"id\":\"seg-2\",\"text\":\"Kaksi\"}]}","usage":{"input_tokens":4,"output_tokens":2,"total_tokens":6}}"#.utf8),
            Data(#"{"output_text":"{\"translations\":[{\"id\":\"seg-3\",\"text\":\"Kolme\"},{\"id\":\"seg-4\",\"text\":\"Neljä\"}]}","usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}"#.utf8),
            Data(#"{"output_text":"{\"translations\":[{\"id\":\"seg-5\",\"text\":\"Viisi\"}]}","usage":{"input_tokens":2,"output_tokens":1,"total_tokens":3}}"#.utf8)
        ])
        let client = OpenAIClient(
            transport: transport,
            batcher: TranslationBatcher(maximumTexts: 2)
        )

        let segments = (1...5).map { TranslationSegment(id: "seg-\($0)", text: "Word \($0)") }
        let result = try await client.translate(
            segments: segments,
            targetLanguage: "FI",
            model: "gpt-5.4-mini",
            apiKey: "openai-key"
        )

        #expect(transport.capturedRequests.count == 3)
        #expect(result.translations.map(\.id) == ["seg-1", "seg-2", "seg-3", "seg-4", "seg-5"])
        #expect(result.translations.map(\.text) == ["Yksi", "Kaksi", "Kolme", "Neljä", "Viisi"])
        #expect(result.usage == TranslationUsage(inputTokens: 11, outputTokens: 6, totalTokens: 17))
    }

    @Test("verifyAPIKey hits models endpoint with bearer auth")
    func verifyAPIKeyHitsModelsEndpoint() async throws {
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: Data(#"{"data":[]}"#.utf8)) { request in
            capturedRequest = request
        })

        try await client.verifyAPIKey("sk-test")

        let request = try #require(capturedRequest)
        #expect(request.url == OpenAIClient.modelsURL)
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
    }

    @Test("verifyAPIKey maps 401 to invalidAPIKey")
    func verifyAPIKeyMapsInvalidKey() async {
        let body = Data(#"{"error":{"message":"bad key"}}"#.utf8)
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 401, data: body))

        await #expect(throws: PolylensError.invalidAPIKey) {
            try await client.verifyAPIKey("sk-bad")
        }
    }

    @Test("verifyModel checks listed OpenAI model ids with bearer auth")
    func verifyModelChecksListedModelIDs() async throws {
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let body = Data(#"{"data":[{"id":"gpt-5.4-mini"},{"id":"gpt-5.4"}]}"#.utf8)
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: body) { request in
            capturedRequest = request
        })

        try await client.verifyModel("gpt-5.4-mini", apiKey: "sk-test")

        let request = try #require(capturedRequest)
        #expect(request.url == OpenAIClient.modelsURL)
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
    }

    @Test("verifyModel rejects absent OpenAI model ids")
    func verifyModelRejectsAbsentModelID() async {
        let body = Data(#"{"data":[{"id":"gpt-5.4-mini"}]}"#.utf8)
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.invalidModel) {
            try await client.verifyModel("gpt-missing", apiKey: "sk-test")
        }
    }

    @Test("listModels returns the full catalog of ids with bearer auth")
    func listModelsReturnsAllIDs() async throws {
        let body = Data(#"{"data":[{"id":"gpt-5.4-mini"},{"id":"text-embedding-3-large"},{"id":"whisper-1"}]}"#.utf8)
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: body) { request in
            capturedRequest = request
        })

        let catalog = try await client.listModels(apiKey: "sk-test")

        let request = try #require(capturedRequest)
        #expect(request.url == OpenAIClient.modelsURL)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        // No type metadata on OpenAI, so everything is surfaced as-is.
        #expect(catalog == [
            ModelCatalogEntry(id: "gpt-5.4-mini"),
            ModelCatalogEntry(id: "text-embedding-3-large"),
            ModelCatalogEntry(id: "whisper-1")
        ])
    }

    @Test("listModels maps 401 to invalidAPIKey")
    func listModelsMapsInvalidKey() async {
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 401, data: Data(#"{"error":{"message":"bad"}}"#.utf8)))

        await #expect(throws: PolylensError.invalidAPIKey) {
            _ = try await client.listModels(apiKey: "sk-bad")
        }
    }

    @Test("applies the segments that returned when one is missing (partial)")
    func appliesPartialWhenSegmentDropped() async throws {
        let body = Data(#"{"output_text":"{\"translations\":[{\"id\":\"seg-1\",\"text\":\"Hei\"}]}"}"#.utf8)
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [
                TranslationSegment(id: "seg-1", text: "Hello"),
                TranslationSegment(id: "seg-2", text: "World")
            ],
            targetLanguage: "FI",
            model: "gpt-5.4-mini",
            apiKey: "openai-key"
        )

        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
    }

    @Test("rejects when no requested segment is returned")
    func rejectsWhenNoSegmentMatches() async {
        let body = Data(#"{"output_text":"{\"translations\":[{\"id\":\"other\",\"text\":\"Hei\"}]}"}"#.utf8)
        let client = OpenAIClient(transport: OpenAIMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.invalidResponse) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "gpt-5.4-mini",
                apiKey: "openai-key"
            )
        }
    }
}
