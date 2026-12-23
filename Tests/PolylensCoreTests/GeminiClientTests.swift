import Foundation
import Testing
@testable import PolylensCore

private struct GeminiMockTransport: HTTPTransport {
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

private final class GeminiSequencedMockTransport: HTTPTransport, @unchecked Sendable {
    private let responses: [Data]
    private var index = 0
    private(set) var capturedRequests: [URLRequest] = []

    init(responses: [Data]) { self.responses = responses }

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

private let basicGeminiSuccessBody = Data(#"""
{"candidates":[{"content":{"parts":[{"text":"{\"translations\":[{\"id\":\"seg-1\",\"text\":\"Hei\"}]}"}]}}],"usageMetadata":{"promptTokenCount":12,"candidatesTokenCount":4,"totalTokenCount":16}}
"""#.utf8)

@Suite("Gemini client")
struct GeminiClientTests {
    @Test("targets v1beta generateContent endpoint with x-goog-api-key header")
    func endpointAndAuth() async throws {
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = GeminiClient(
            transport: GeminiMockTransport(statusCode: 200, data: basicGeminiSuccessBody) { request in
                capturedRequest = request
            },
            iosBundleIdentifier: "com.kutomo.polylens"
        )

        let result = try await client.translate(
            segments: [TranslationSegment(id: "seg-1", text: "Hello")],
            targetLanguage: "FI",
            model: "gemini-3-flash-preview",
            apiKey: "gemini-key"
        )

        let request = try #require(capturedRequest)
        let url = try #require(request.url?.absoluteString)
        #expect(url == "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-flash-preview:generateContent")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "gemini-key")
        #expect(request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier") == "com.kutomo.polylens")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
        #expect(result.usage == TranslationUsage(inputTokens: 12, outputTokens: 4, totalTokens: 16))
        #expect(result.modelTypeUsed == "gemini-3-flash-preview")
    }

    @Test("request body uses flat generationConfig responseMimeType + responseSchema")
    func requestBodyShape() async throws {
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 200, data: basicGeminiSuccessBody) { request in
            capturedRequest = request
        })

        _ = try await client.translate(
            segments: [TranslationSegment(id: "seg-1", text: "Hello")],
            targetLanguage: "FI",
            model: "gemini-3-flash-preview",
            apiKey: "gemini-key"
        )

        let body = try #require(capturedRequest?.httpBody)
        let decoded = try JSONDecoder().decode(GeminiRequest.self, from: body)
        #expect(decoded.generationConfig.responseMimeType == "application/json")
        #expect(decoded.contents.count == 1)
        #expect(decoded.systemInstruction?.parts.first?.text.contains("FI") == true)
        // Schema must not contain `additionalProperties` (Gemini doesn't accept it).
        if case let .object(root) = decoded.generationConfig.responseSchema {
            #expect(root["additionalProperties"] == nil)
        } else {
            Issue.record("Schema is not an object")
        }

        // Also verify the raw JSON keys are camelCase (what v1beta REST expects).
        let raw = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let generationConfig = try #require(raw["generationConfig"] as? [String: Any])
        #expect(generationConfig["responseMimeType"] as? String == "application/json")
        #expect(generationConfig["responseSchema"] != nil)
    }

    @Test("maps output ids back to original segment order")
    func mapsOutputIDsToOriginalOrder() async throws {
        let body = Data(#"""
        {"candidates":[{"content":{"parts":[{"text":"{\"translations\":[{\"id\":\"seg-2\",\"text\":\"Toinen\"},{\"id\":\"seg-1\",\"text\":\"Ensimmäinen\"}]}"}]}}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":7,"totalTokenCount":17}}
        """#.utf8)
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [
                TranslationSegment(id: "seg-1", text: "First"),
                TranslationSegment(id: "seg-2", text: "Second")
            ],
            targetLanguage: "FI",
            model: "gemini-3-flash-preview",
            apiKey: "gemini-key"
        )

        #expect(result.translations == [
            TranslationOutput(id: "seg-1", text: "Ensimmäinen"),
            TranslationOutput(id: "seg-2", text: "Toinen")
        ])
    }

    @Test("counts Gemini thinking tokens as billable output tokens")
    func countsThinkingTokensAsOutput() async throws {
        let body = Data(#"""
        {"candidates":[{"content":{"parts":[{"text":"{\"translations\":[{\"id\":\"seg-1\",\"text\":\"Hei\"}]}"}]}}],"usageMetadata":{"promptTokenCount":12,"candidatesTokenCount":4,"thoughtsTokenCount":9,"totalTokenCount":25}}
        """#.utf8)
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [TranslationSegment(id: "seg-1", text: "Hello")],
            targetLanguage: "FI",
            model: "gemini-3-flash-preview",
            apiKey: "gemini-key"
        )

        #expect(result.usage == TranslationUsage(inputTokens: 12, outputTokens: 13, totalTokens: 25))
    }

    @Test("reports truncation when finishReason is MAX_TOKENS and JSON is cut off")
    func reportsTruncationOnMaxTokensFinishReason() async {
        let body = Data(#"""
        {"candidates":[{"content":{"parts":[{"text":"{\"translations\":[{\"id\":"}],"role":"model"},"finishReason":"MAX_TOKENS"}]}
        """#.utf8)
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.responseTruncated(provider: .gemini)) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "gemini-3-flash-preview",
                apiKey: "gemini-key"
            )
        }
    }

    @Test("maps known API errors")
    func mapsKnownErrors() {
        let client = GeminiClient()
        let body = Data(#"{"error":{"code":401,"message":"bad key","status":"UNAUTHENTICATED"}}"#.utf8)

        #expect(client.mapGeminiError(statusCode: 401, data: body) == .invalidAPIKey)
        #expect(client.mapGeminiError(statusCode: 403, data: body) == .invalidAPIKey)
        // A generic 429 is a transient rate limit (retryable), not a hard quota.
        #expect(client.mapGeminiError(statusCode: 429, data: body) == .rateLimited(provider: .gemini))
        let quotaBody = Data(#"{"error":{"code":429,"message":"Quota exceeded: out of credits, check your billing.","status":"RESOURCE_EXHAUSTED"}}"#.utf8)
        #expect(client.mapGeminiError(statusCode: 429, data: quotaBody) == .quotaExceeded)
        #expect(client.mapGeminiError(statusCode: 500, data: body) == .providerError(provider: .gemini, statusCode: 500, message: "bad key"))
    }

    @Test("rejects missing API key and invalid model")
    func rejectsMissingKeyAndInvalidModel() async {
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 200, data: Data()))

        await #expect(throws: PolylensError.missingAPIKey) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "gemini-3-flash-preview",
                apiKey: " "
            )
        }

        await #expect(throws: PolylensError.invalidModel) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "bad model",
                apiKey: "gemini-key"
            )
        }
    }

    @Test("splits oversized input into multiple requests and preserves segment order")
    func multiBatchAggregation() async throws {
        let transport = GeminiSequencedMockTransport(responses: [
            Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"translations\":[{\"id\":\"seg-1\",\"text\":\"Yksi\"},{\"id\":\"seg-2\",\"text\":\"Kaksi\"}]}"}]}}],"usageMetadata":{"promptTokenCount":4,"candidatesTokenCount":2,"totalTokenCount":6}}"#.utf8),
            Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"translations\":[{\"id\":\"seg-3\",\"text\":\"Kolme\"},{\"id\":\"seg-4\",\"text\":\"Neljä\"}]}"}]}}],"usageMetadata":{"promptTokenCount":5,"candidatesTokenCount":3,"totalTokenCount":8}}"#.utf8),
            Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"translations\":[{\"id\":\"seg-5\",\"text\":\"Viisi\"}]}"}]}}],"usageMetadata":{"promptTokenCount":2,"candidatesTokenCount":1,"totalTokenCount":3}}"#.utf8)
        ])
        let client = GeminiClient(
            transport: transport,
            batcher: TranslationBatcher(maximumTexts: 2)
        )

        let segments = (1...5).map { TranslationSegment(id: "seg-\($0)", text: "Word \($0)") }
        let result = try await client.translate(
            segments: segments,
            targetLanguage: "FI",
            model: "gemini-3-flash-preview",
            apiKey: "gemini-key"
        )

        #expect(transport.capturedRequests.count == 3)
        #expect(result.translations.map(\.id) == ["seg-1", "seg-2", "seg-3", "seg-4", "seg-5"])
        #expect(result.translations.map(\.text) == ["Yksi", "Kaksi", "Kolme", "Neljä", "Viisi"])
        #expect(result.usage == TranslationUsage(inputTokens: 11, outputTokens: 6, totalTokens: 17))
    }

    @Test("verifyAPIKey hits models list endpoint with x-goog-api-key header")
    func verifyAPIKeyHitsModelsList() async throws {
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let client = GeminiClient(
            transport: GeminiMockTransport(statusCode: 200, data: Data(#"{"models":[]}"#.utf8)) { request in
                capturedRequest = request
            },
            iosBundleIdentifier: "com.kutomo.polylens"
        )

        try await client.verifyAPIKey("ya29-test")

        let request = try #require(capturedRequest)
        let url = try #require(request.url?.absoluteString)
        #expect(url == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "ya29-test")
        #expect(request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier") == "com.kutomo.polylens")
    }

    @Test("verifyAPIKey maps 401 to invalidAPIKey")
    func verifyAPIKeyMapsInvalidKey() async {
        let body = Data(#"{"error":{"code":401,"message":"bad key"}}"#.utf8)
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 401, data: body))

        await #expect(throws: PolylensError.invalidAPIKey) {
            try await client.verifyAPIKey("ya29-bad")
        }
    }

    @Test("verifyModel accepts Gemini model names with generateContent support")
    func verifyModelAcceptsGenerateContentModel() async throws {
        nonisolated(unsafe) var capturedRequest: URLRequest?
        let body = Data(#"""
        {"models":[
          {"name":"models/gemini-embed","baseModelId":"gemini-embed","supportedGenerationMethods":["embedContent"]},
          {"name":"models/gemini-3-flash-preview","baseModelId":"gemini-3-flash-preview","supportedGenerationMethods":["generateContent"]}
        ]}
        """#.utf8)
        let client = GeminiClient(
            transport: GeminiMockTransport(statusCode: 200, data: body) { request in
                capturedRequest = request
            },
            iosBundleIdentifier: "com.kutomo.polylens"
        )

        try await client.verifyModel("models/gemini-3-flash-preview", apiKey: "gemini-key")

        let request = try #require(capturedRequest)
        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "gemini-key")
        #expect(request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier") == "com.kutomo.polylens")
    }

    @Test("verifyModel warns for Gemini models without generateContent support")
    func verifyModelWarnsUnsupportedGeminiModel() async {
        let body = Data(#"""
        {"models":[{"name":"models/gemini-embed","baseModelId":"gemini-embed","supportedGenerationMethods":["embedContent"]}]}
        """#.utf8)
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 200, data: body))

        let expected: PolylensError = .modelCapabilityUnsupported(provider: .gemini, capability: .textGeneration)
        await #expect(throws: expected) {
            try await client.verifyModel("gemini-embed", apiKey: "gemini-key")
        }
    }

    @Test("verifyModel rejects Gemini ids absent from the catalog")
    func verifyModelRejectsAbsentGeminiModel() async {
        let body = Data(#"""
        {"models":[{"name":"models/gemini-3-flash-preview","baseModelId":"gemini-3-flash-preview","supportedGenerationMethods":["generateContent"]}]}
        """#.utf8)
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.invalidModel) {
            try await client.verifyModel("gemini-nonexistent", apiKey: "gemini-key")
        }
    }

    @Test("verifyModel follows Gemini model list pagination")
    func verifyModelFollowsPagination() async throws {
        let transport = GeminiSequencedMockTransport(responses: [
            Data(#"{"models":[],"nextPageToken":"next-page"}"#.utf8),
            Data(#"{"models":[{"name":"models/gemini-3-flash-preview","baseModelId":"gemini-3-flash-preview","supportedGenerationMethods":["generateContent"]}]}"#.utf8)
        ])
        let client = GeminiClient(transport: transport)

        try await client.verifyModel("gemini-3-flash-preview", apiKey: "gemini-key")

        #expect(transport.capturedRequests.count == 2)
        #expect(transport.capturedRequests[0].url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000")
        #expect(transport.capturedRequests[1].url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000&pageToken=next-page")
    }

    @Test("listModels keeps only generateContent models, paginating and deduping")
    func listModelsFiltersAndPaginates() async throws {
        let transport = GeminiSequencedMockTransport(responses: [
            Data(#"""
            {"models":[
              {"name":"models/gemini-embed","baseModelId":"gemini-embed","supportedGenerationMethods":["embedContent"]},
              {"name":"models/gemini-3-flash-preview","baseModelId":"gemini-3-flash-preview","supportedGenerationMethods":["generateContent","countTokens"]}
            ],"nextPageToken":"next-page"}
            """#.utf8),
            Data(#"""
            {"models":[
              {"name":"models/gemini-3-pro","baseModelId":"gemini-3-pro","supportedGenerationMethods":["generateContent"]},
              {"name":"models/gemini-3-flash-preview","baseModelId":"gemini-3-flash-preview","supportedGenerationMethods":["generateContent"]}
            ]}
            """#.utf8)
        ])
        let client = GeminiClient(transport: transport)

        let catalog = try await client.listModels(apiKey: "gemini-key")

        #expect(transport.capturedRequests.count == 2)
        // Embedding model excluded; ids normalized (no `models/` prefix); the
        // duplicate flash-preview across pages appears once.
        #expect(catalog == [
            ModelCatalogEntry(id: "gemini-3-flash-preview"),
            ModelCatalogEntry(id: "gemini-3-pro")
        ])
    }

    @Test("listModels maps 401 to invalidAPIKey")
    func listModelsMapsInvalidKey() async {
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 401, data: Data(#"{"error":{"message":"bad"}}"#.utf8)))

        await #expect(throws: PolylensError.invalidAPIKey) {
            _ = try await client.listModels(apiKey: "gemini-bad")
        }
    }

    @Test("applies the segments that returned when one is missing (partial)")
    func appliesPartialWhenSegmentDropped() async throws {
        let body = Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"translations\":[{\"id\":\"seg-1\",\"text\":\"Hei\"}]}"}]}}]}"#.utf8)
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 200, data: body))

        let result = try await client.translate(
            segments: [
                TranslationSegment(id: "seg-1", text: "Hello"),
                TranslationSegment(id: "seg-2", text: "World")
            ],
            targetLanguage: "FI",
            model: "gemini-3-flash-preview",
            apiKey: "gemini-key"
        )

        #expect(result.translations == [TranslationOutput(id: "seg-1", text: "Hei")])
    }

    @Test("rejects when no requested segment is returned")
    func rejectsWhenNoSegmentMatches() async {
        let body = Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"translations\":[{\"id\":\"other\",\"text\":\"Hei\"}]}"}]}}]}"#.utf8)
        let client = GeminiClient(transport: GeminiMockTransport(statusCode: 200, data: body))

        await #expect(throws: PolylensError.invalidResponse) {
            _ = try await client.translate(
                segments: [TranslationSegment(id: "seg-1", text: "Hello")],
                targetLanguage: "FI",
                model: "gemini-3-flash-preview",
                apiKey: "gemini-key"
            )
        }
    }
}
