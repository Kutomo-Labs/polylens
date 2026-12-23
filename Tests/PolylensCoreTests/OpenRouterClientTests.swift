import Foundation
import Testing
@testable import PolylensCore

private struct OpenRouterMockTransport: HTTPTransport {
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

private func chatResponseData(
    content: String,
    promptTokens: Int = 12,
    completionTokens: Int = 4,
    totalTokens: Int = 16
) -> Data {
    let response = OpenRouterChatResponse(
        choices: [OpenRouterChatResponse.Choice(message: OpenRouterChatResponse.Choice.Message(content: content))],
        usage: OpenRouterChatResponse.Usage(
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            totalTokens: totalTokens
        )
    )
    return try! JSONEncoder().encode(response)
}

@Suite("OpenRouter client")
struct OpenRouterClientTests {
    @Test("uses chat completions with bearer auth, system+user messages, and strict schema")
    func usesChatCompletionsRequestShape() async throws {
        let body = chatResponseData(content: #"{"translations":[{"id":"seg-1","text":"Hei"}]}"#)

        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body) { request in
            capturedRequest = request
        })

        let result = try await client.translate(
            segments: [TranslationSegment(id: "seg-1", text: "Hello")],
            targetLanguage: "FI",
            model: "openai/gpt-4o-mini",
            apiKey: "or-key"
        )

        let request = try #require(capturedRequest)
        let requestBody = try #require(request.httpBody)
        let decoded = try JSONDecoder().decode(OpenRouterChatRequest.self, from: requestBody)

        #expect(request.url == OpenRouterClient.chatCompletionsURL)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer or-key")
        #expect(decoded.model == "openai/gpt-4o-mini")
        #expect(decoded.messages.count == 2)
        #expect(decoded.messages.first?.role == "system")
        #expect(decoded.messages.last?.role == "user")
        #expect(decoded.responseFormat.type == "json_schema")
        #expect(decoded.responseFormat.jsonSchema.strict == true)
        // A tiny chunk reserves the floor so OpenRouter's credit pre-check sees a
        // small reservation instead of the model's full max output.
        #expect(decoded.maxTokens == AppConstants.translationMaxOutputTokensFloor)
        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
        #expect(result.usage == TranslationUsage(inputTokens: 12, outputTokens: 4, totalTokens: 16))
        #expect(result.modelTypeUsed == "openai/gpt-4o-mini")
    }

    @Test("maps output ids back to original segment order")
    func mapsOutputIDsToOriginalOrder() async throws {
        let body = chatResponseData(
            content: #"{"translations":[{"id":"seg-2","text":"Toinen"},{"id":"seg-1","text":"Ensimmäinen"}]}"#
        )
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [
                TranslationSegment(id: "seg-1", text: "First"),
                TranslationSegment(id: "seg-2", text: "Second")
            ],
            targetLanguage: "FI",
            model: "anthropic/claude-3.7-sonnet",
            apiKey: "or-key"
        )

        #expect(result.translations == [
            TranslationOutput(id: "seg-1", text: "Ensimmäinen"),
            TranslationOutput(id: "seg-2", text: "Toinen")
        ])
    }

    @Test("parses JSON wrapped in a code fence")
    func parsesFencedJSON() async throws {
        let fenced = "```json\n" + #"{"translations":[{"id":"seg-1","text":"Hei"}]}"# + "\n```"
        let body = chatResponseData(content: fenced)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [TranslationSegment(id: "seg-1", text: "Hello")],
            targetLanguage: "FI",
            model: "minimax/minimax-m2",
            apiKey: "or-key"
        )

        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
    }

    @Test("extractJSONObject strips fences and surrounding prose")
    func extractJSONObjectVariants() {
        #expect(OpenRouterClient.extractJSONObject(from: "```json\n{\"a\":1}\n```") == "{\"a\":1}")
        #expect(OpenRouterClient.extractJSONObject(from: "Sure! {\"a\":1} done") == "{\"a\":1}")
        #expect(OpenRouterClient.extractJSONObject(from: "{\"a\":1}") == "{\"a\":1}")
    }

    @Test("maps known API errors")
    func mapsKnownErrors() {
        let client = OpenRouterClient()
        let body = Data(#"{"error":{"message":"bad key"}}"#.utf8)

        #expect(client.mapOpenRouterError(statusCode: 401, data: body) == .invalidAPIKey)
        #expect(client.mapOpenRouterError(statusCode: 403, data: body) == .invalidAPIKey)
        // A generic 429 is a transient rate limit (retryable), not a hard quota.
        #expect(client.mapOpenRouterError(statusCode: 429, data: body) == .rateLimited(provider: .openRouter))
        let quotaBody = Data(#"{"error":{"message":"This request requires more credits. Your credit balance is too low."}}"#.utf8)
        #expect(client.mapOpenRouterError(statusCode: 429, data: quotaBody) == .quotaExceeded)
        #expect(
            client.mapOpenRouterError(statusCode: 500, data: body)
                == .providerError(provider: .openRouter, statusCode: 500, message: "bad key")
        )
    }

    @Test("rejects missing API key and invalid model")
    func rejectsMissingKeyAndInvalidModel() async {
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: Data()))

        await #expect(throws: PolylensError.missingAPIKey) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "openai/gpt-4o-mini",
                apiKey: " "
            )
        }

        await #expect(throws: PolylensError.invalidModel) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "bad model",
                apiKey: "or-key"
            )
        }
    }

    @Test("verifyAPIKey hits the auth/key endpoint with bearer auth")
    func verifyAPIKeyHitsAuthEndpoint() async throws {
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: Data(#"{"data":{}}"#.utf8)) { request in
            capturedRequest = request
        })

        try await client.verifyAPIKey("or-test")

        let request = try #require(capturedRequest)
        #expect(request.url == OpenRouterClient.authKeyURL)
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer or-test")
    }

    @Test("verifyAPIKey maps 401 to invalidAPIKey")
    func verifyAPIKeyMapsInvalidKey() async {
        let body = Data(#"{"error":{"message":"bad key"}}"#.utf8)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 401, data: body))

        await #expect(throws: PolylensError.invalidAPIKey) {
            try await client.verifyAPIKey("or-bad")
        }
    }

    @Test("verifyModel checks listed model ids")
    func verifyModelChecksListedModelIDs() async throws {
        let body = Data(#"{"data":[{"id":"openai/gpt-4o-mini"},{"id":"anthropic/claude-3.7-sonnet"}]}"#.utf8)
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body) { request in
            capturedRequest = request
        })

        try await client.verifyModel("openai/gpt-4o-mini", apiKey: "or-test")

        let request = try #require(capturedRequest)
        #expect(request.url == OpenRouterClient.modelsURL)
    }

    @Test("verifyModel rejects absent model ids")
    func verifyModelRejectsAbsentModelID() async {
        let body = Data(#"{"data":[{"id":"openai/gpt-4o-mini"}]}"#.utf8)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.invalidModel) {
            try await client.verifyModel("vendor/missing", apiKey: "or-test")
        }
    }

    @Test("verifyModel accepts a text model that supports structured output")
    func verifyModelAcceptsCapableModel() async throws {
        let body = Data(#"""
        {"data":[{"id":"openai/gpt-4o-mini","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"supported_parameters":["response_format","structured_outputs"]}]}
        """#.utf8)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        try await client.verifyModel("openai/gpt-4o-mini", apiKey: "or-test")
    }

    @Test("verifyModel warns when the model is not a text model")
    func verifyModelWarnsNonTextModel() async {
        let body = Data(#"""
        {"data":[{"id":"openai/dall-e-3","architecture":{"input_modalities":["text"],"output_modalities":["image"]},"supported_parameters":["response_format"]}]}
        """#.utf8)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        let expected: PolylensError = .modelCapabilityUnsupported(provider: .openRouter, capability: .textGeneration)
        await #expect(throws: expected) {
            try await client.verifyModel("openai/dall-e-3", apiKey: "or-test")
        }
    }

    @Test("verifyModel warns when the model lacks structured output")
    func verifyModelWarnsNoStructuredOutput() async {
        let body = Data(#"""
        {"data":[{"id":"vendor/plain","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"supported_parameters":["tools","temperature"]}]}
        """#.utf8)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        let expected: PolylensError = .modelCapabilityUnsupported(provider: .openRouter, capability: .structuredOutput)
        await #expect(throws: expected) {
            try await client.verifyModel("vendor/plain", apiKey: "or-test")
        }
    }

    @Test("verifyModel stays silent when capability metadata is absent")
    func verifyModelConservativeWithoutMetadata() async throws {
        let body = Data(#"{"data":[{"id":"vendor/sparse"}]}"#.utf8)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        try await client.verifyModel("vendor/sparse", apiKey: "or-test")
    }

    @Test("listModels drops non-text models and flags structured-output gaps")
    func listModelsFiltersByModality() async throws {
        let body = Data(#"""
        {"data":[
          {"id":"openai/gpt-4o-mini","architecture":{"output_modalities":["text"]},"supported_parameters":["response_format","structured_outputs"]},
          {"id":"openai/dall-e-3","architecture":{"output_modalities":["image"]},"supported_parameters":["response_format"]},
          {"id":"vendor/plain","architecture":{"output_modalities":["text"]},"supported_parameters":["temperature"]},
          {"id":"vendor/sparse"}
        ]}
        """#.utf8)
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body) { request in
            capturedRequest = request
        })

        let catalog = try await client.listModels(apiKey: "or-test")

        let request = try #require(capturedRequest)
        #expect(request.url == OpenRouterClient.modelsURL)
        // dall-e (image-only output) is dropped; the rest stay, with the
        // structured-output gap flagged but not hidden.
        #expect(catalog == [
            ModelCatalogEntry(id: "openai/gpt-4o-mini", unsupportedCapability: nil),
            ModelCatalogEntry(id: "vendor/plain", unsupportedCapability: .structuredOutput),
            ModelCatalogEntry(id: "vendor/sparse", unsupportedCapability: nil)
        ])
    }

    @Test("listModels maps 401 to invalidAPIKey")
    func listModelsMapsInvalidKey() async {
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 401, data: Data(#"{"error":{"message":"bad"}}"#.utf8)))

        await #expect(throws: PolylensError.invalidAPIKey) {
            _ = try await client.listModels(apiKey: "or-bad")
        }
    }

    @Test("applies the segments that returned when the model drops one (partial)")
    func appliesPartialWhenSegmentDropped() async throws {
        // A flaky model returns 1 of 2 requested segments. Apply the one that came
        // back rather than failing the whole chunk; the missing one retries later.
        let body = chatResponseData(content: #"{"translations":[{"id":"seg-1","text":"Hei"}]}"#)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [
                TranslationSegment(id: "seg-1", text: "Hello"),
                TranslationSegment(id: "seg-2", text: "World")
            ],
            targetLanguage: "FI",
            model: "openai/gpt-4o-mini",
            apiKey: "or-key"
        )

        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
    }

    @Test("reports malformed structured output when no requested segment is returned")
    func rejectsWhenNoSegmentMatches() async {
        // Valid JSON shape but every id is wrong → nothing usable → still a hard fail.
        let body = chatResponseData(content: #"{"translations":[{"id":"other","text":"Hei"}]}"#)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.malformedStructuredOutput(provider: .openRouter)) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "openai/gpt-4o-mini",
                apiKey: "or-key"
            )
        }
    }

    @Test("reports truncation when finish_reason is length and JSON is cut off")
    func reportsTruncationOnLengthFinishReason() async {
        // finish_reason "length" + cut-off JSON means the model ran out of output
        // budget — a distinct, actionable failure from ignoring the schema.
        let body = Data(#"{"choices":[{"message":{"content":"{\"translations\":[{\"id\":\"seg-1\","},"finish_reason":"length"}]}"#.utf8)
        let client = OpenRouterClient(transport: OpenRouterMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.responseTruncated(provider: .openRouter)) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "openai/gpt-4o-mini",
                apiKey: "or-key"
            )
        }
    }

    @Test("reports malformed structured output when the model ignores the schema")
    func rejectsOffSchemaShapes() async {
        // Models that don't honor the strict json_schema return their own shapes —
        // a bare array, an id→text map, or empty content. None should masquerade
        // as a generic provider error; all point the user at switching models.
        let offSchema = [
            #"[{"id":"seg-1","text":"Hei"}]"#,
            #"{"seg-1":"Hei"}"#,
            ""
        ]
        for content in offSchema {
            let client = OpenRouterClient(
                transport: OpenRouterMockTransport(statusCode: 200, data: chatResponseData(content: content))
            )
            await #expect(throws: PolylensError.malformedStructuredOutput(provider: .openRouter)) {
                _ = try await client.translate(
                    segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                    targetLanguage: "FI",
                    model: "deepseek/deepseek-v4-flash",
                    apiKey: "or-key"
                )
            }
        }
    }
}
