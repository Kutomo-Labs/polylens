import Foundation
import Testing
@testable import PolylensCore

private struct GroqMockTransport: HTTPTransport {
    var statusCode: Int
    var data: Data
    var capturedRequest: (@Sendable (URLRequest) -> Void)?
    var responseData: (@Sendable (URLRequest) -> Data)?

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        capturedRequest?(request)
        let responseData = responseData?(request) ?? data
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/2",
            headerFields: nil
        )!
        return (responseData, response)
    }
}

private struct GroqInputPayload: Decodable {
    var segments: [TranslationSegment]
}

private func chatResponseData(
    content: String,
    promptTokens: Int = 12,
    completionTokens: Int = 4,
    totalTokens: Int = 16
) -> Data {
    let response = GroqChatResponse(
        choices: [GroqChatResponse.Choice(message: GroqChatResponse.Choice.Message(content: content))],
        usage: GroqChatResponse.Usage(
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            totalTokens: totalTokens
        )
    )
    return try! JSONEncoder().encode(response)
}

private func decodedChatRequest(from request: URLRequest) throws -> GroqChatRequest {
    let requestBody = try #require(request.httpBody)
    return try JSONDecoder().decode(GroqChatRequest.self, from: requestBody)
}

private func decodedSegments(from request: GroqChatRequest) throws -> [TranslationSegment] {
    let userMessage = try #require(request.messages.first { $0.role == "user" })
    let payloadData = try #require(userMessage.content.data(using: .utf8))
    return try JSONDecoder().decode(GroqInputPayload.self, from: payloadData).segments
}

private func echoResponseData(for request: URLRequest) -> Data {
    let decoded = try! decodedChatRequest(from: request)
    let segments = try! decodedSegments(from: decoded)
    let translations = segments.map { ["id": $0.id, "text": "x-\($0.id)"] }
    let payload = try! JSONSerialization.data(withJSONObject: ["translations": translations])
    return chatResponseData(content: String(data: payload, encoding: .utf8)!)
}

@Suite("Groq client")
struct GroqClientTests {
    @Test("uses chat completions with bearer auth, system+user messages, and best-effort schema")
    func usesChatCompletionsRequestShape() async throws {
        let body = chatResponseData(content: #"{"translations":[{"id":"seg-1","text":"Hei"}]}"#)

        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: body) { request in
            capturedRequest = request
        })

        let result = try await client.translate(
            segments: [TranslationSegment(id: "seg-1", text: "Hello")],
            targetLanguage: "FI",
            model: "openai/gpt-oss-20b",
            apiKey: "gsk-key"
        )

        let request = try #require(capturedRequest)
        let requestBody = try #require(request.httpBody)
        let decoded = try JSONDecoder().decode(GroqChatRequest.self, from: requestBody)

        #expect(request.url == GroqClient.chatCompletionsURL)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer gsk-key")
        #expect(decoded.model == "openai/gpt-oss-20b")
        #expect(decoded.messages.count == 2)
        #expect(decoded.messages.first?.role == "system")
        #expect(decoded.messages.last?.role == "user")
        #expect(decoded.responseFormat.type == "json_schema")
        // Groq constrained decoding (strict) is gpt-oss-only; we request
        // best-effort so a wider range of models accept the request.
        #expect(decoded.responseFormat.jsonSchema.strict == false)
        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
        #expect(result.usage == TranslationUsage(inputTokens: 12, outputTokens: 4, totalTokens: 16))
        #expect(result.modelTypeUsed == "openai/gpt-oss-20b")
    }

    @Test("caps the first gpt-oss request under Groq's 8K TPM budget")
    func capsFirstGPTOSSRequestUnderTPMBudget() async throws {
        let segments = (1...25).map {
            TranslationSegment(id: "seg-\($0)", text: "This is a representative browser paragraph segment \($0).")
        }

        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = GroqClient(transport: GroqMockTransport(
            statusCode: 200,
            data: Data(),
            capturedRequest: { capturedRequest = $0 },
            responseData: echoResponseData
        ))

        let result = try await client.translate(
            segments: segments,
            targetLanguage: "FI",
            model: "openai/gpt-oss-120b",
            apiKey: "gsk-key"
        )

        let request = try #require(capturedRequest)
        let decoded = try decodedChatRequest(from: request)
        let maxTokens = try #require(decoded.maxTokens)
        let bodySize = try #require(request.httpBody?.count)
        let reservedTokens = GroqRateLimitPolicy.reservedTokens(
            requestBodyByteCount: bodySize,
            maxOutputTokens: maxTokens
        )

        #expect(maxTokens < AppConstants.translationMaxOutputTokensFloor)
        #expect(reservedTokens <= GroqRateLimitPolicy.maximumRequestReservation(for: "openai/gpt-oss-120b"))
        #expect(result.translations.count == segments.count)
    }

    @Test("uses conservative 6K TPM fallback for unknown Groq models")
    func usesConservativeFallbackForUnknownModels() async throws {
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = GroqClient(transport: GroqMockTransport(
            statusCode: 200,
            data: Data(),
            capturedRequest: { capturedRequest = $0 },
            responseData: echoResponseData
        ))

        _ = try await client.translate(
            segments: [TranslationSegment(id: "seg-1", text: "Hello")],
            targetLanguage: "FI",
            model: "vendor/new-model",
            apiKey: "gsk-key"
        )

        let request = try #require(capturedRequest)
        let decoded = try decodedChatRequest(from: request)
        let maxTokens = try #require(decoded.maxTokens)
        let bodySize = try #require(request.httpBody?.count)
        let reservedTokens = GroqRateLimitPolicy.reservedTokens(
            requestBodyByteCount: bodySize,
            maxOutputTokens: maxTokens
        )

        #expect(GroqRateLimitPolicy.tokensPerMinuteLimit(for: "vendor/new-model") == 6_000)
        #expect(reservedTokens <= GroqRateLimitPolicy.maximumRequestReservation(for: "vendor/new-model"))
    }

    @Test("splits large Groq batches locally before transport")
    func splitsLargeBatchesBeforeTransport() async throws {
        let segments = (1...8).map {
            TranslationSegment(id: "seg-\($0)", text: String(repeating: "x", count: 3_000))
        }
        nonisolated(unsafe) var requestSegmentCounts: [Int] = []
        let client = GroqClient(transport: GroqMockTransport(
            statusCode: 200,
            data: Data(),
            capturedRequest: { request in
                let decoded = try! decodedChatRequest(from: request)
                requestSegmentCounts.append(try! decodedSegments(from: decoded).count)
            },
            responseData: echoResponseData
        ))

        let result = try await client.translate(
            segments: segments,
            targetLanguage: "FI",
            model: "vendor/new-model",
            apiKey: "gsk-key"
        )

        #expect(!requestSegmentCounts.isEmpty)
        #expect(requestSegmentCounts.allSatisfy { $0 < segments.count })
        #expect(result.translations.count == segments.count)
    }

    @Test("rejects an oversized single Groq segment before transport")
    func rejectsOversizedSingleSegmentBeforeTransport() async {
        nonisolated(unsafe) var transportCalls = 0
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: Data()) { _ in
            transportCalls += 1
        })

        await #expect(throws: PolylensError.requestTooLargeForProvider(provider: .groq)) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: String(repeating: "x", count: 20_000))],
                targetLanguage: "FI",
                model: "vendor/new-model",
                apiKey: "gsk-key"
            )
        }

        #expect(transportCalls == 0)
    }

    @Test("maps output ids back to original segment order")
    func mapsOutputIDsToOriginalOrder() async throws {
        let body = chatResponseData(
            content: #"{"translations":[{"id":"seg-2","text":"Toinen"},{"id":"seg-1","text":"Ensimmäinen"}]}"#
        )
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [
                TranslationSegment(id: "seg-1", text: "First"),
                TranslationSegment(id: "seg-2", text: "Second")
            ],
            targetLanguage: "FI",
            model: "llama-3.3-70b-versatile",
            apiKey: "gsk-key"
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
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [TranslationSegment(id: "seg-1", text: "Hello")],
            targetLanguage: "FI",
            model: "moonshotai/kimi-k2-instruct",
            apiKey: "gsk-key"
        )

        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
    }

    @Test("maps known API errors")
    func mapsKnownErrors() {
        let client = GroqClient()
        let body = Data(#"{"error":{"message":"bad key"}}"#.utf8)

        #expect(client.mapGroqError(statusCode: 401, data: body) == .invalidAPIKey)
        #expect(client.mapGroqError(statusCode: 403, data: body) == .invalidAPIKey)
        // A generic 429 is a transient rate limit (retryable), not a hard quota.
        #expect(client.mapGroqError(statusCode: 429, data: body) == .rateLimited(provider: .groq))
        // Groq's real transient TPM 429 ends in an upgrade link to .../settings/billing;
        // the "billing" URL must not flip it to the fatal, non-retried quotaExceeded.
        let tpmBody = Data(#"{"error":{"message":"Rate limit reached for model `llama-3.3-70b-versatile` on tokens per minute (TPM): Limit 6000, Used 5000, Requested 2000. Please try again in 8.5s. Upgrade to Dev Tier today at https://console.groq.com/settings/billing","type":"tokens","code":"rate_limit_exceeded"}}"#.utf8)
        #expect(client.mapGroqError(statusCode: 429, data: tpmBody) == .rateLimited(provider: .groq))
        let quotaBody = Data(#"{"error":{"message":"Rate limit reached: insufficient_quota for this organization."}}"#.utf8)
        #expect(client.mapGroqError(statusCode: 429, data: quotaBody) == .quotaExceeded)
        #expect(
            client.mapGroqError(statusCode: 500, data: body)
                == .providerError(provider: .groq, statusCode: 500, message: "bad key")
        )
    }

    @Test("rejects missing API key and invalid model")
    func rejectsMissingKeyAndInvalidModel() async {
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: Data()))

        await #expect(throws: PolylensError.missingAPIKey) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "openai/gpt-oss-20b",
                apiKey: " "
            )
        }

        await #expect(throws: PolylensError.invalidModel) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "bad model",
                apiKey: "gsk-key"
            )
        }
    }

    @Test("verifyAPIKey hits the models endpoint with bearer auth")
    func verifyAPIKeyHitsModelsEndpoint() async throws {
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: Data(#"{"data":[]}"#.utf8)) { request in
            capturedRequest = request
        })

        try await client.verifyAPIKey("gsk-test")

        let request = try #require(capturedRequest)
        #expect(request.url == GroqClient.modelsURL)
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer gsk-test")
    }

    @Test("verifyAPIKey maps 401 to invalidAPIKey")
    func verifyAPIKeyMapsInvalidKey() async {
        let body = Data(#"{"error":{"message":"bad key"}}"#.utf8)
        let client = GroqClient(transport: GroqMockTransport(statusCode: 401, data: body))

        await #expect(throws: PolylensError.invalidAPIKey) {
            try await client.verifyAPIKey("gsk-bad")
        }
    }

    @Test("verifyModel checks listed model ids")
    func verifyModelChecksListedModelIDs() async throws {
        let body = Data(#"{"data":[{"id":"openai/gpt-oss-20b"},{"id":"llama-3.3-70b-versatile"}]}"#.utf8)
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: body) { request in
            capturedRequest = request
        })

        try await client.verifyModel("openai/gpt-oss-20b", apiKey: "gsk-test")

        let request = try #require(capturedRequest)
        #expect(request.url == GroqClient.modelsURL)
    }

    @Test("verifyModel rejects absent model ids")
    func verifyModelRejectsAbsentModelID() async {
        let body = Data(#"{"data":[{"id":"openai/gpt-oss-20b"}]}"#.utf8)
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.invalidModel) {
            try await client.verifyModel("missing-model", apiKey: "gsk-test")
        }
    }

    @Test("listModels returns the full catalog of ids")
    func listModelsReturnsAllIDs() async throws {
        let body = Data(#"{"data":[{"id":"openai/gpt-oss-20b"},{"id":"whisper-large-v3"}]}"#.utf8)
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: body) { request in
            capturedRequest = request
        })

        let catalog = try await client.listModels(apiKey: "gsk-test")

        let request = try #require(capturedRequest)
        #expect(request.url == GroqClient.modelsURL)
        // No reliable type metadata on Groq, so everything is surfaced as-is.
        #expect(catalog == [
            ModelCatalogEntry(id: "openai/gpt-oss-20b"),
            ModelCatalogEntry(id: "whisper-large-v3")
        ])
    }

    @Test("listModels maps 401 to invalidAPIKey")
    func listModelsMapsInvalidKey() async {
        let client = GroqClient(transport: GroqMockTransport(statusCode: 401, data: Data(#"{"error":{"message":"bad"}}"#.utf8)))

        await #expect(throws: PolylensError.invalidAPIKey) {
            _ = try await client.listModels(apiKey: "gsk-bad")
        }
    }

    @Test("applies the segments that returned when the model drops one (partial)")
    func appliesPartialWhenSegmentDropped() async throws {
        let body = chatResponseData(content: #"{"translations":[{"id":"seg-1","text":"Hei"}]}"#)
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [
                TranslationSegment(id: "seg-1", text: "Hello"),
                TranslationSegment(id: "seg-2", text: "World")
            ],
            targetLanguage: "FI",
            model: "openai/gpt-oss-20b",
            apiKey: "gsk-key"
        )

        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
    }

    @Test("reports truncation when finish_reason is length and JSON is cut off")
    func reportsTruncationOnLengthFinishReason() async {
        let body = Data(#"{"choices":[{"message":{"content":"{\"translations\":[{\"id\":\"seg-1\","},"finish_reason":"length"}]}"#.utf8)
        let client = GroqClient(transport: GroqMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.responseTruncated(provider: .groq)) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "openai/gpt-oss-20b",
                apiKey: "gsk-key"
            )
        }
    }

    @Test("reports malformed structured output when the model ignores the schema")
    func rejectsOffSchemaShapes() async {
        // Groq fronts many open models that don't all honor json_schema; an
        // off-schema shape (bare array, id→text map, empty content) should point
        // the user at switching models, not surface as a generic provider error.
        let offSchema = [
            #"[{"id":"seg-1","text":"Hei"}]"#,
            #"{"seg-1":"Hei"}"#,
            ""
        ]
        for content in offSchema {
            let client = GroqClient(
                transport: GroqMockTransport(statusCode: 200, data: chatResponseData(content: content))
            )
            await #expect(throws: PolylensError.malformedStructuredOutput(provider: .groq)) {
                _ = try await client.translate(
                    segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                    targetLanguage: "FI",
                    model: "llama-3.3-70b-versatile",
                    apiKey: "gsk-key"
                )
            }
        }
    }
}
