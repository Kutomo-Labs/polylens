import Foundation
import os.log
import Synchronization
#if os(iOS)
import UIKit
#endif

/// The user's ChatGPT sign-in, shared by the app and the Safari extension.
///
/// Every refresh replaces the refresh token and invalidates the previous one,
/// so all changes go through a lock file that both processes honor. For the same
/// reason the sign-in is never synced: two devices sharing one rotating token
/// would sign each other out.
public final class ChatGPTSession: Sendable {
    struct Credentials: Codable, Equatable, Sendable {
        /// Identifies this installation to OpenAI. Kept across sign-outs.
        var hostID: String
        /// This user's registration of Polylens. Kept across sign-outs, so
        /// signing in again doesn't register a new one.
        var clientID: String?
        var subject: String?
        var email: String?
        var accessToken: String?
        var refreshToken: String?
        var expiresAt: Date?
        var planUsageAllowed = false

        mutating func clearTokens() {
            accessToken = nil
            refreshToken = nil
            expiresAt = nil
            planUsageAllowed = false
        }
    }

    private struct TokenResponse: Decodable {
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case idToken = "id_token"
            case expiresIn = "expires_in"
            case scope
        }

        var accessToken: String
        var refreshToken: String?
        var idToken: String?
        var expiresIn: Double
        var scope: String?
    }

    /// Refresh this long before expiry, so a token can't run out mid-request.
    private static let expiryMargin: TimeInterval = 120
    /// Keeps a refresh well inside one translation's time budget.
    private static let requestTimeout: TimeInterval = 15
    private static let signInTimeout: Duration = .seconds(300)

    private let store: APIKeyStore
    private let transport: any HTTPTransport
    private let lock: FileLock
    private let logger = Logger(subsystem: "com.kutomo.polylens", category: "ChatGPTSession")

    public convenience init() {
        let folder = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppConstants.appGroupIdentifier)
            ?? FileManager.default.temporaryDirectory
        self.init(
            store: KeychainAPIKeyStore(account: AppConstants.chatGPTKeychainAccount),
            lockURL: folder.appending(path: "chatgpt-session.lock")
        )
    }

    public init(store: APIKeyStore, transport: any HTTPTransport = URLSessionHTTPTransport(), lockURL: URL) {
        self.store = store
        self.transport = transport
        lock = FileLock(url: lockURL)
    }

    // MARK: - State

    /// Changes when a different registration signs in; nil while signed out.
    public var signedInID: String? {
        get throws {
            guard let credentials = try load(), credentials.refreshToken != nil, credentials.planUsageAllowed
            else { return nil }
            return credentials.clientID
        }
    }

    public var email: String? { (try? load())?.email }

    /// Whether this installation was registered before, signed in or not.
    public var hasRegistration: Bool { (try? load())?.clientID != nil }

    // MARK: - Tokens

    /// A token that is valid for at least a couple of minutes, refreshed if
    /// needed. Pass the token OpenAI just rejected to force a new one.
    func accessToken(replacing rejected: String? = nil) async throws -> String {
        guard let credentials = try load(), credentials.refreshToken != nil else {
            throw PolylensError.chatGPTSignInRequired
        }
        if let token = usableToken(in: credentials, except: rejected) {
            return token
        }
        // Unstructured on purpose: if the caller is cancelled after OpenAI has
        // rotated the token but before it is saved, the user is signed out.
        return try await Task { try await refresh(replacing: rejected) }.value
    }

    private func usableToken(in credentials: Credentials, except rejected: String?) -> String? {
        guard let token = credentials.accessToken, token != rejected,
              let expiresAt = credentials.expiresAt,
              expiresAt > Date().addingTimeInterval(Self.expiryMargin)
        else { return nil }
        return token
    }

    private func refresh(replacing rejected: String?) async throws -> String {
        try await lock.withLock { [self] in
            // The other process may have refreshed while this one waited.
            guard var credentials = try load(),
                  let refreshToken = credentials.refreshToken, let clientID = credentials.clientID
            else { throw PolylensError.chatGPTSignInRequired }
            if let token = usableToken(in: credentials, except: rejected) {
                return token
            }

            let (data, status) = try await post(ChatGPTOAuth.tokenURL, [
                ("grant_type", "refresh_token"),
                ("client_id", clientID),
                ("refresh_token", refreshToken),
                ("resource", ChatGPTOAuth.resource)
            ])
            guard status == 200 else {
                let failure = ChatGPTFailure(statusCode: status, data: data)
                logger.error("refresh failed: status=\(status, privacy: .public), code=\(failure.code ?? "nil", privacy: .public)")
                switch failure.code {
                case "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
                     "refresh_token_invalidated", "refresh_token_reused":
                    credentials.clearTokens()
                case "invalid_client":
                    // OpenAI no longer knows this registration; start over next time.
                    credentials.clearTokens()
                    credentials.clientID = nil
                    credentials.subject = nil
                default:
                    // Probably temporary, so the sign-in is kept.
                    throw PolylensError.networkFailure("Couldn't renew your ChatGPT sign-in. Try again in a moment.")
                }
                try save(credentials)
                throw PolylensError.chatGPTSignInRequired
            }

            let tokens = try decodeTokens(data)
            apply(tokens, to: &credentials)
            try save(credentials)
            return tokens.accessToken
        }
    }

    // MARK: - Sign in and out

    /// Runs the whole browser sign-in. `newAccount` registers another ChatGPT
    /// account instead of reusing the saved registration. On iOS the browser has
    /// to be a sheet inside the app, which would otherwise be suspended before
    /// the callback arrives; it ends at `AppConstants.chatGPTSignInCompletionURL`.
    public func signIn(
        newAccount: Bool = false,
        openBrowser: @Sendable (URL) async -> Bool
    ) async throws {
        // The host id has to be stored before the first sign-in.
        let saved = try await lock.withLock { [self] in
            if let credentials = try load() { return credentials }
            let fresh = Credentials(hostID: "urn:uuid:\(UUID().uuidString.lowercased())")
            try save(fresh)
            return fresh
        }

        #if os(iOS)
        let listener = LoopbackCallbackListener(completionURL: AppConstants.chatGPTSignInCompletionURL)
        #else
        let listener = LoopbackCallbackListener()
        #endif
        defer { listener.cancel() }
        let port = try await listener.start()
        #if os(iOS)
        let foregrounding = Task {
            let returns = NotificationCenter.default
                .notifications(named: UIApplication.willEnterForegroundNotification).map { _ in }
            for await _ in returns { try? await listener.restart() }
        }
        defer { foregrounding.cancel() }
        #endif
        let attempt = ChatGPTAuthorizationAttempt(
            redirectURI: "http://127.0.0.1:\(port)\(ChatGPTOAuth.callbackPath)",
            savedClientID: newAccount ? nil : saved.clientID
        )
        guard await openBrowser(attempt.url(hostID: saved.hostID)) else {
            throw PolylensError.chatGPTSignInFailed("Your browser couldn't be opened.")
        }

        let callback = try await listener.callback(state: attempt.state, timeout: Self.signInTimeout)
        let (code, clientID) = try attempt.validate(callback: callback)
        let (data, status) = try await post(ChatGPTOAuth.tokenURL, [
            ("grant_type", "authorization_code"),
            ("client_id", clientID),
            ("code", code),
            ("code_verifier", attempt.verifier),
            ("redirect_uri", attempt.redirectURI),
            ("resource", ChatGPTOAuth.resource)
        ])
        guard status == 200 else {
            throw PolylensError.chatGPTSignInFailed(ChatGPTFailure(statusCode: status, data: data).message)
        }
        let tokens = try decodeTokens(data)

        let (keyData, keyStatus) = try await send(URLRequest(url: ChatGPTOAuth.keysURL))
        guard keyStatus == 200, let keys = try? JSONDecoder().decode(ChatGPTSigningKeys.self, from: keyData) else {
            throw PolylensError.networkFailure("Couldn't load OpenAI's sign-in keys. Try again.")
        }
        let identity = try ChatGPTIDToken(
            validating: tokens.idToken ?? "", keys: keys, clientID: clientID, nonce: attempt.nonce
        )
        if !newAccount, let subject = saved.subject, subject != identity.subject {
            throw PolylensError.chatGPTSignInFailed(
                "That's a different ChatGPT account from last time. To switch, choose “Use a Different Account”."
            )
        }

        var credentials = Credentials(hostID: saved.hostID)
        credentials.clientID = clientID
        credentials.subject = identity.subject
        credentials.email = identity.email
        apply(tokens, to: &credentials)
        let allowed = credentials.planUsageAllowed
        if !allowed { credentials.clearTokens() }
        try await lock.withLock { [self, credentials] in try save(credentials) }
        guard allowed else {
            throw PolylensError.chatGPTSignInFailed(
                "Polylens needs permission to use your ChatGPT plan. Sign in again and allow it."
            )
        }
    }

    /// Signs out on this device. Returns false when OpenAI couldn't confirm that
    /// the session was revoked on its side too.
    public func signOut() async throws -> Bool {
        try await Task {
            try await lock.withLock { [self] in
                guard var credentials = try load() else { return true }
                var revoked = true
                if let refreshToken = credentials.refreshToken, let clientID = credentials.clientID {
                    let result = try? await post(ChatGPTOAuth.revokeURL, [
                        ("token", refreshToken),
                        ("token_type_hint", "refresh_token"),
                        ("client_id", clientID)
                    ])
                    revoked = result?.status == 200
                }
                credentials.clearTokens()
                try save(credentials)
                return revoked
            }
        }.value
    }

    // MARK: - Helpers

    private func apply(_ tokens: TokenResponse, to credentials: inout Credentials) {
        credentials.accessToken = tokens.accessToken
        credentials.refreshToken = tokens.refreshToken ?? credentials.refreshToken
        credentials.expiresAt = Date().addingTimeInterval(tokens.expiresIn)
        if let scope = tokens.scope {
            credentials.planUsageAllowed = scope.split(separator: " ").contains { $0 == ChatGPTOAuth.planScope }
        }
    }

    private func decodeTokens(_ data: Data) throws -> TokenResponse {
        do {
            return try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch {
            throw PolylensError.invalidResponse
        }
    }

    private func load() throws -> Credentials? {
        guard let text = try store.readAPIKey() else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: Data(text.utf8))
    }

    private func save(_ credentials: Credentials) throws {
        try store.saveAPIKey(String(decoding: JSONEncoder().encode(credentials), as: UTF8.self))
    }

    private func post(_ url: URL, _ pairs: [(String, String)]) async throws -> (data: Data, status: Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(ChatGPTOAuth.formEncode(pairs).utf8)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
        var request = request
        request.timeoutInterval = Self.requestTimeout
        do {
            let (data, response) = try await transport.data(for: request)
            return (data, response.statusCode)
        } catch let error as PolylensError {
            throw error
        } catch {
            throw PolylensError.networkFailure(error.localizedDescription)
        }
    }
}

/// Lets the ChatGPT sign-in stand where other providers have an API key. The
/// "key" only says whether someone is signed in; tokens stay in the session.
public struct ChatGPTAccountStore: APIKeyStore {
    private let session: ChatGPTSession

    public init(session: ChatGPTSession) {
        self.session = session
    }

    public func readAPIKey() throws -> String? { try session.signedInID }

    // Signing in and out needs the network and goes through `ChatGPTSession`.
    public func saveAPIKey(_ key: String) throws { throw PolylensError.chatGPTSignInRequired }
    public func deleteAPIKey() throws { throw PolylensError.chatGPTSignInRequired }
}

/// Advisory lock on a file, honored across processes and between callers in one
/// process. The system releases it if the holder dies.
///
/// iOS kills a process that is suspended while it holds a lock in a shared
/// container, so there the work asks for extra background time, and the lock is
/// given up if that runs out.
struct FileLock: Sendable {
    let url: URL
    var timeout: TimeInterval = 20

    func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        let descriptor = open(url.path(percentEncoded: false), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw PolylensError.networkFailure("Polylens couldn't open its ChatGPT sign-in lock.")
        }
        #if os(iOS)
        let held = HeldLock(descriptor: descriptor)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Renewing the ChatGPT sign-in") { expired in
            // Returning would end the extra time, so this waits for the work.
            if expired { held.expire() } else { held.waitUntilClosed() }
        }
        defer { held.close() }
        #else
        defer { close(descriptor) }
        #endif

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ProcessInfo.processInfo.systemUptime < deadline else {
                throw PolylensError.networkFailure("ChatGPT sign-in is busy. Try again in a moment.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #if os(iOS)
        held.releaseIfExpired()
        #endif
        return try await body()
    }
}

#if os(iOS)
/// The lock's file, which either the finished work or the system's expiration
/// handler may release first.
private final class HeldLock: Sendable {
    private struct State {
        var descriptor: Int32?
        var expired = false
    }

    private let state: Mutex<State>
    private let closed = DispatchSemaphore(value: 0)

    init(descriptor: Int32) {
        state = Mutex(State(descriptor: descriptor))
    }

    func waitUntilClosed() { closed.wait() }

    func expire() {
        state.withLock {
            $0.expired = true
            if let descriptor = $0.descriptor { flock(descriptor, LOCK_UN) }
        }
    }

    /// For when the time ran out while still waiting for the lock.
    func releaseIfExpired() {
        state.withLock {
            if $0.expired, let descriptor = $0.descriptor { flock(descriptor, LOCK_UN) }
        }
    }

    func close() {
        state.withLock {
            if let descriptor = $0.descriptor { Darwin.close(descriptor) }
            $0.descriptor = nil
        }
        closed.signal()
    }
}
#endif
