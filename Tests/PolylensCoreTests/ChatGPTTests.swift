import Foundation
import os
import Security
import Testing
@testable import PolylensCore

private final class MemoryStore: APIKeyStore, @unchecked Sendable {
    private let value: OSAllocatedUnfairLock<String?>

    init(_ credentials: ChatGPTSession.Credentials? = nil) {
        value = OSAllocatedUnfairLock(initialState: credentials.map {
            String(decoding: try! JSONEncoder().encode($0), as: UTF8.self)
        })
    }

    var credentials: ChatGPTSession.Credentials? {
        value.withLock { $0 }.flatMap { try? JSONDecoder().decode(ChatGPTSession.Credentials.self, from: Data($0.utf8)) }
    }

    func readAPIKey() throws -> String? { value.withLock { $0 } }
    func saveAPIKey(_ key: String) throws { value.withLock { $0 = key } }
    func deleteAPIKey() throws { value.withLock { $0 = nil } }
}

private final class FakeOpenAI: HTTPTransport {
    typealias Answer = (status: Int, body: String)

    let requests = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private let answer: @Sendable (URLRequest) async throws -> Answer

    init(_ answer: @escaping @Sendable (URLRequest) async throws -> Answer) {
        self.answer = answer
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.withLock { $0.append(request) }
        let (status, body) = try await answer(request)
        return (Data(body.utf8), HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
        )!)
    }
}

private func lockURL() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "polylens-test-\(UUID().uuidString).lock")
}

private func credentials(expiresIn: TimeInterval = 3600) -> ChatGPTSession.Credentials {
    .init(
        hostID: "urn:uuid:test", clientID: "oaiapp_1", subject: "user-1", email: "a@example.com",
        accessToken: "old", refreshToken: "refresh-1",
        expiresAt: Date().addingTimeInterval(expiresIn), planUsageAllowed: true
    )
}

private func form(_ request: URLRequest) -> [String: String] {
    let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
    return (URLComponents(string: "?\(body)")?.queryItems ?? []).reduce(into: [:]) { $0[$1.name] = $1.value }
}

private func token(_ request: URLRequest) -> String? {
    request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
}

private let grantedScopes = "openid \(ChatGPTOAuth.planScope) offline_access"

/// Signs ID tokens the way OpenAI does.
private struct Signer: @unchecked Sendable {
    let key = SecKeyCreateRandomKey(
        [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil
    )!

    var keys: ChatGPTSigningKeys {
        // PKCS#1 for a 2048-bit key: the modulus is at 9..<265, the exponent after a two-byte header.
        let der = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data
        return ChatGPTSigningKeys(keys: [.init(
            kty: "RSA", kid: "k", n: Data(der[9..<265]).base64URLEncoded, e: Data(der[267...]).base64URLEncoded
        )])
    }

    func token(
        subject: String = "user-1", nonce: String, audience: String = "oaiapp_1",
        issuer: String = ChatGPTOAuth.issuer, expiresIn: TimeInterval = 600
    ) -> String {
        let claims: [String: Any] = [
            "iss": issuer, "aud": audience, "sub": subject, "nonce": nonce,
            "email": "a@example.com", "exp": Date().timeIntervalSince1970 + expiresIn
        ]
        let signed = [["alg": "RS256", "kid": "k"] as [String: Any], claims]
            .map { try! JSONSerialization.data(withJSONObject: $0).base64URLEncoded }
            .joined(separator: ".")
        let signature = SecKeyCreateSignature(
            key, .rsaSignatureMessagePKCS1v15SHA256, Data(signed.utf8) as CFData, nil
        )! as Data
        return "\(signed).\(signature.base64URLEncoded)"
    }
}

@Suite("ChatGPT session")
struct ChatGPTSessionTests {
    /// Plays OpenAI and the browser: "approves" the sign-in by calling the app back.
    private func signIn(
        store: MemoryStore, newAccount: Bool = false, subject: String = "user-1", scopes: String = grantedScopes
    ) async throws -> [String: String] {
        let signer = Signer()
        let nonce = OSAllocatedUnfairLock(initialState: "")
        let opened = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        let server = FakeOpenAI { request in
            if request.url == ChatGPTOAuth.keysURL {
                return (200, String(decoding: try JSONEncoder().encode(signer.keys), as: UTF8.self))
            }
            #expect(form(request)["code"] == "a/b+c")
            let idToken = signer.token(
                subject: subject, nonce: nonce.withLock { $0 }, audience: form(request)["client_id"] ?? ""
            )
            return (200, #"{"access_token":"new","refresh_token":"refresh-new","id_token":"\#(idToken)","expires_in":3600,"scope":"\#(scopes)"}"#)
        }
        try await ChatGPTSession(store: store, transport: server, lockURL: lockURL())
            .signIn(newAccount: newAccount) { url in
                let query = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                    .reduce(into: [String: String]()) { $0[$1.name] = $1.value }
                nonce.withLock { $0 = query["nonce"]! }
                opened.withLock { $0 = query }
                let registering = query["client_id"] == ChatGPTOAuth.registrationClientID
                Task {
                    let callback = query["redirect_uri"]!
                    // Neither a stray request nor a forged callback may end the attempt.
                    _ = try await URLSession.shared.data(from: URL(string: callback + "/other")!)
                    _ = try await URLSession.shared.data(from: URL(string: callback + "?state=forged&code=evil")!)
                    _ = try await URLSession.shared.data(from: URL(string: callback
                        + "?state=\(query["state"]!)&code=a%2Fb%2Bc" + (registering ? "&client_id=oaiapp_new" : ""))!)
                }
                return true
            }
        return opened.withLock { $0 }
    }

    @Test("the first sign-in registers Polylens and stores the session")
    func firstSignIn() async throws {
        let store = MemoryStore()
        let query = try await signIn(store: store)
        #expect(query["client_id"] == "dynamic_agent_client")
        #expect(query["agent_name_hint"] == "Polylens")
        let saved = try #require(store.credentials)
        #expect(query["ext_agent_host_id"] == saved.hostID && saved.hostID.hasPrefix("urn:uuid:"))
        #expect(saved.clientID == "oaiapp_new" && saved.subject == "user-1" && saved.email == "a@example.com")
        #expect(saved.accessToken == "new" && saved.refreshToken == "refresh-new" && saved.planUsageAllowed)
    }

    @Test("signing in again reuses the registration")
    func signInAgain() async throws {
        var signedOut = credentials()
        signedOut.clearTokens()
        let store = MemoryStore(signedOut)
        let query = try await signIn(store: store)
        #expect(query["client_id"] == "oaiapp_1" && query["agent_name_hint"] == nil)
        #expect(query["ext_agent_host_id"] == "urn:uuid:test")
        #expect(store.credentials?.clientID == "oaiapp_1")
    }

    @Test("another account is refused unless the user asked to switch")
    func differentAccount() async throws {
        let store = MemoryStore(credentials())
        await #expect(throws: PolylensError.self) { _ = try await signIn(store: store, subject: "user-2") }
        #expect(store.credentials?.subject == "user-1" && store.credentials?.accessToken == "old")

        _ = try await signIn(store: store, newAccount: true, subject: "user-2")
        #expect(store.credentials?.subject == "user-2" && store.credentials?.clientID == "oaiapp_new")
    }

    @Test("declining plan usage doesn't count as signed in")
    func planDeclined() async throws {
        let store = MemoryStore()
        await #expect(throws: PolylensError.self) { _ = try await signIn(store: store, scopes: "openid email") }
        #expect(store.credentials?.accessToken == nil && store.credentials?.clientID == "oaiapp_new")
    }

    @Test("ID tokens with a wrong claim or signature are rejected")
    func idTokenValidation() throws {
        let signer = Signer()
        func validate(_ token: String, keys: ChatGPTSigningKeys? = nil) throws {
            _ = try ChatGPTIDToken(validating: token, keys: keys ?? signer.keys, clientID: "oaiapp_1", nonce: "n")
        }
        try validate(signer.token(nonce: "n"))
        #expect(throws: PolylensError.self) { try validate(signer.token(nonce: "other")) }
        #expect(throws: PolylensError.self) { try validate(signer.token(nonce: "n", audience: "other")) }
        #expect(throws: PolylensError.self) { try validate(signer.token(nonce: "n", issuer: "https://evil")) }
        #expect(throws: PolylensError.self) { try validate(signer.token(nonce: "n", expiresIn: -600)) }
        #expect(throws: PolylensError.self) { try validate(signer.token(nonce: "n"), keys: Signer().keys) }
        var parts = signer.token(nonce: "n").split(separator: ".").map(String.init)
        parts[1] = String(signer.token(subject: "attacker", nonce: "n").split(separator: ".")[1])
        #expect(throws: PolylensError.self) { try validate(parts.joined(separator: ".")) }
    }

    @Test("PKCE matches the RFC 7636 example")
    func pkce() {
        #expect(ChatGPTAuthorizationAttempt.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
            == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test("app and extension refreshing at once use the rotating token only once")
    func concurrentRefresh() async throws {
        let store = MemoryStore(credentials(expiresIn: 30))
        let server = FakeOpenAI { request in
            #expect(form(request)["refresh_token"] == "refresh-1")
            try await Task.sleep(for: .milliseconds(100))
            return (200, #"{"access_token":"new","refresh_token":"refresh-2","expires_in":3600}"#)
        }
        // Separate sessions sharing a lock file, like the two processes.
        let url = lockURL()
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await ChatGPTSession(store: store, transport: server, lockURL: url).accessToken()
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(tokens == Array(repeating: "new", count: 6))
        #expect(server.requests.withLock { $0.count } == 1)
        #expect(store.credentials?.refreshToken == "refresh-2" && store.credentials?.planUsageAllowed == true)
    }

    @Test("a cancelled caller doesn't lose the rotated token")
    func cancelledRefresh() async throws {
        let store = MemoryStore(credentials(expiresIn: 30))
        let started = OSAllocatedUnfairLock(initialState: false)
        let server = FakeOpenAI { _ in
            started.withLock { $0 = true }
            try await Task.sleep(for: .milliseconds(150))
            return (200, #"{"access_token":"new","refresh_token":"refresh-2","expires_in":3600}"#)
        }
        let session = ChatGPTSession(store: store, transport: server, lockURL: lockURL())
        let caller = Task { try await session.accessToken() }
        while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        caller.cancel()
        _ = await caller.result
        #expect(store.credentials?.refreshToken == "refresh-2")
    }

    @Test("only a dead refresh token signs the user out")
    func refreshErrors() async throws {
        let store = MemoryStore(credentials(expiresIn: 30))
        let outage = ChatGPTSession(store: store, transport: FakeOpenAI { _ in (503, "") }, lockURL: lockURL())
        await #expect(throws: PolylensError.self) { try await outage.accessToken() }
        #expect(try outage.signedInID == "oaiapp_1")

        let revoked = ChatGPTSession(
            store: store, transport: FakeOpenAI { _ in (400, #"{"error":"invalid_grant"}"#) }, lockURL: lockURL()
        )
        await #expect(throws: PolylensError.chatGPTSignInRequired) { try await revoked.accessToken() }
        #expect(try revoked.signedInID == nil)
        #expect(revoked.hasRegistration)
    }

    @Test("signing out revokes the session and keeps the registration")
    func signOut() async throws {
        let store = MemoryStore(credentials())
        let server = FakeOpenAI { _ in (200, "") }
        let session = ChatGPTSession(store: store, transport: server, lockURL: lockURL())
        #expect(try await session.signOut())
        let request = try #require(server.requests.withLock { $0.first })
        #expect(request.url == ChatGPTOAuth.revokeURL && form(request)["token"] == "refresh-1")
        #expect(store.credentials?.refreshToken == nil && store.credentials?.clientID == "oaiapp_1")
    }
}

@Suite("ChatGPT client")
struct ChatGPTClientTests {
    private let configuration = TranslationClientConfiguration(targetLanguage: "FI", model: "gpt-6-luna", apiKey: "")

    private func client(_ server: FakeOpenAI, store: MemoryStore = MemoryStore(credentials())) -> ChatGPTClient {
        ChatGPTClient(session: ChatGPTSession(store: store, transport: server, lockURL: lockURL()), transport: server)
    }

    private func stream(_ text: String, ending: String = #"{"type":"response.completed","response":{"usage":{"input_tokens":3,"output_tokens":4,"total_tokens":7}}}"#) -> String {
        let half = text.index(text.startIndex, offsetBy: text.count / 2)
        return [String(text[..<half]), String(text[half...])].map { part in
            let delta = String(decoding: try! JSONEncoder().encode(part), as: UTF8.self)
            return "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\(delta)}\n\n"
        }.joined() + "data: \(ending)\r\n\r\n"
    }

    @Test("sends only what the plan route accepts and reads the stream")
    func translates() async throws {
        // U+2028 is legal in JSON and must not be treated as the end of an event.
        let body = stream("{\"translations\":[{\"id\":\"b\",\"text\":\"Kaksi\u{2028}riviä\"},{\"id\":\"a\",\"text\":\"Hei\"}]}")
        let server = FakeOpenAI { _ in (200, body) }
        let result = try await client(server).translate(
            segments: [.init(id: "a", text: "Hi"), .init(id: "b", text: "Two lines")], configuration: configuration
        )
        #expect(result.translations.map(\.text) == ["Hei", "Kaksi\u{2028}riviä"])
        #expect(result.usage.totalTokens == 7)

        let request = try #require(server.requests.withLock { $0.first })
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses" && token(request) == "old")
        let json = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        #expect(Set(json.keys) == ["model", "store", "stream", "instructions", "input", "text"])
        #expect(json["stream"] as? Bool == true && json["store"] as? Bool == false && json["input"] is [Any])
    }

    @Test("a rejected token is renewed once and the request repeated")
    func renewsRejectedToken() async throws {
        let body = stream(#"{"translations":[{"id":"a","text":"Hei"}]}"#)
        let server = FakeOpenAI { request in
            if request.url == ChatGPTOAuth.tokenURL {
                return (200, #"{"access_token":"new","refresh_token":"refresh-2","expires_in":3600}"#)
            }
            return token(request) == "new" ? (200, body) : (401, #"{"detail":"expired"}"#)
        }
        let result = try await client(server).translate(segments: [.init(id: "a", text: "Hi")], configuration: configuration)
        #expect(result.translations.count == 1)
        #expect(server.requests.withLock { $0.count } == 3)
    }

    @Test("plan errors are named and not retried", arguments: [
        (429, #"{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"m"}}"#, PolylensError.chatGPTUsageLimitReached),
        (200, #"data: {"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#, .chatGPTUsageLimitReached),
        (403, #"{"error":{"code":"subscription_sharing_user_not_eligible","message":"m"}}"#, .chatGPTPlanUnavailable),
        (400, #"{"error":{"code":"subscription_sharing_unsupported_capability","message":"no"}}"#, .providerError(provider: .chatGPT, statusCode: 400, message: "no")),
        (403, #"{"detail":"Unsupported region"}"#, .providerError(provider: .chatGPT, statusCode: 403, message: "Unsupported region")),
        (200, #"data: {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#, .responseTruncated(provider: .chatGPT))
    ])
    func planErrors(status: Int, body: String, expected: PolylensError) async throws {
        let server = FakeOpenAI { _ in (status, body) }
        await #expect(throws: expected) {
            _ = try await client(server).translate(segments: [.init(id: "a", text: "Hi")], configuration: configuration)
        }
        #expect(server.requests.withLock { $0.count } == 1)
    }

    @Test("a stream that just stops is retried once as a dropped connection")
    func unfinishedStream() async throws {
        let body = #"data: {"type":"response.output_text.delta","delta":"{\"transl"}"#
        let server = FakeOpenAI { _ in (200, body) }
        await #expect(throws: PolylensError.networkFailure("ChatGPT ended the response before it finished.")) {
            _ = try await client(server).translate(segments: [.init(id: "a", text: "Hi")], configuration: configuration)
        }
        #expect(server.requests.withLock { $0.count } == 2)
    }

    @Test("lists only the models meant for display")
    func listsModels() async throws {
        let server = FakeOpenAI { _ in
            (200, #"{"models":[{"slug":"gpt-6-luna","visibility":"list"},{"slug":"internal","visibility":"hide"}]}"#)
        }
        let client = client(server)
        #expect(try await client.listModels(apiKey: "").map(\.id) == ["gpt-6-luna"])
        await #expect(throws: PolylensError.invalidModel) { try await client.verifyModel("internal", apiKey: "") }
    }

    @Test("signed out asks for a sign-in without contacting OpenAI")
    func signedOut() async throws {
        let server = FakeOpenAI { _ in (500, "") }
        await #expect(throws: PolylensError.chatGPTSignInRequired) {
            _ = try await client(server, store: MemoryStore()).translate(
                segments: [.init(id: "a", text: "Hi")], configuration: configuration
            )
        }
        #expect(server.requests.withLock { $0.isEmpty })
    }
}

@Suite("ChatGPT sign-in callback", .timeLimit(.minutes(1)))
struct LoopbackCallbackListenerTests {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }

    private func get(_ path: String, port: UInt16) async throws -> HTTPURLResponse {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
        let (_, response) = try await session.data(from: url, delegate: NoRedirect())
        return try #require(response as? HTTPURLResponse)
    }

    @Test("sends a sign-in sheet to its completion URL, without the code")
    func redirectsToCompletionURL() async throws {
        let listener = LoopbackCallbackListener(completionURL: AppConstants.chatGPTSignInCompletionURL)
        defer { listener.cancel() }
        let port = try await listener.start()

        let stray = try await get("/favicon.ico", port: port)
        #expect(stray.statusCode == 404)
        #expect(stray.value(forHTTPHeaderField: "Location") == nil)

        let response = try await get("/auth/callback?code=secret&state=s", port: port)
        #expect(response.statusCode == 302)
        #expect(response.value(forHTTPHeaderField: "Location")
            == AppConstants.chatGPTSignInCompletionURL.absoluteString)
        #expect(try await listener.callback(state: "s", timeout: .seconds(5))["code"] == "secret")
    }

    @Test("still gets the callback on the same port after a restart")
    func restartKeepsPort() async throws {
        let listener = LoopbackCallbackListener()
        defer { listener.cancel() }
        let port = try await listener.start()
        #expect(try await get("/", port: port).statusCode == 404)

        try await listener.restart()
        try await listener.restart()

        #expect(try await get("/auth/callback?code=c&state=s", port: port).statusCode == 200)
        #expect(try await listener.callback(state: "s", timeout: .seconds(5))["code"] == "c")
    }

    @Test("a restart doesn't revive a canceled listener")
    func restartAfterCancel() async throws {
        let listener = LoopbackCallbackListener()
        let port = try await listener.start()
        listener.cancel()
        try await listener.restart()
        await #expect(throws: (any Error).self) { try await get("/", port: port) }
    }
}
