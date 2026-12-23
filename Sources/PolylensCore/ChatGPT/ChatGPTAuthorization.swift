import CryptoKit
import Foundation
import Security

/// Sign in with ChatGPT, open-source flow. The app registers itself on the
/// user's account during the first sign-in, so there is no client secret:
/// https://developers.openai.com/siwc/token-sharing-open-source/sign-in
enum ChatGPTOAuth {
    static let issuer = "https://auth.openai.com"
    static let authorizeURL = "https://auth.openai.com/api/accounts/authorize"
    static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let revokeURL = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
    static let keysURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
    static let resource = "https://api.openai.com/v1"
    static let callbackPath = "/auth/callback"
    /// Entry point for a first registration. The callback returns the client id
    /// that is saved and used from then on; this one never is.
    static let registrationClientID = "dynamic_agent_client"
    static let agentName = "Polylens"
    static let planScope = "chatgpt.tokens.use.direct"
    static let scopes = "openid profile email offline_access resource.invoke \(planScope)"

    static func formEncode(_ pairs: [(String, String)]) -> String {
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        return pairs.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")"
        }.joined(separator: "&")
    }
}

extension Data {
    var base64URLEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded text: String) {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }
}

/// One sign-in attempt with its own state, nonce and PKCE verifier.
struct ChatGPTAuthorizationAttempt: Sendable {
    let state = Self.randomToken()
    let nonce = Self.randomToken()
    let verifier = Self.randomToken()
    let redirectURI: String
    /// Set when signing in again with an existing registration.
    let savedClientID: String?

    private static func randomToken() -> String {
        // SymmetricKey is filled from the system's secure random source.
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64URLEncoded }
    }

    static func challenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded
    }

    func url(hostID: String) -> URL {
        var pairs = [
            ("client_id", savedClientID ?? ChatGPTOAuth.registrationClientID),
            ("ext_agent_host_id", hostID),
            ("response_type", "code"),
            ("redirect_uri", redirectURI),
            ("scope", ChatGPTOAuth.scopes),
            ("resource", ChatGPTOAuth.resource),
            ("state", state),
            ("nonce", nonce),
            ("code_challenge_method", "S256"),
            ("code_challenge", Self.challenge(for: verifier))
        ]
        if savedClientID == nil {
            pairs.append(("agent_name_hint", ChatGPTOAuth.agentName))
        }
        return URL(string: "\(ChatGPTOAuth.authorizeURL)?\(ChatGPTOAuth.formEncode(pairs))")!
    }

    /// Checks the browser's callback; returns the code and the client id it
    /// must be exchanged with.
    func validate(callback: [String: String]) throws -> (code: String, clientID: String) {
        guard callback["state"] == state else {
            throw PolylensError.chatGPTSignInFailed("The browser's answer didn't match this sign-in. Try again.")
        }
        if let error = callback["error"] {
            throw PolylensError.chatGPTSignInFailed(error == "access_denied"
                ? "Sign-in was canceled in the browser."
                : "ChatGPT returned an error: \(callback["error_description"] ?? error)")
        }
        guard let code = callback["code"], !code.isEmpty else {
            throw PolylensError.chatGPTSignInFailed("ChatGPT returned an incomplete answer. Try again.")
        }
        let returned = callback["client_id"]
        if let savedClientID {
            guard returned == nil || returned == savedClientID else {
                throw PolylensError.chatGPTSignInFailed("ChatGPT answered for a different registration. Try again.")
            }
            return (code, savedClientID)
        }
        guard let returned, !returned.isEmpty, returned != ChatGPTOAuth.registrationClientID else {
            throw PolylensError.chatGPTSignInFailed("ChatGPT didn't finish registering Polylens. Try again.")
        }
        return (code, returned)
    }
}

/// OpenAI's published signing keys.
struct ChatGPTSigningKeys: Codable, Sendable {
    struct Key: Codable, Sendable {
        var kty: String
        var kid: String?
        var n: String?
        var e: String?
    }

    var keys: [Key]
}

struct ChatGPTIDToken: Equatable, Sendable {
    var subject: String
    var email: String?

    /// Verifies signature, issuer, audience, expiry and nonce.
    init(
        validating token: String,
        keys: ChatGPTSigningKeys,
        clientID: String,
        nonce: String,
        now: Date = Date()
    ) throws {
        let invalid = PolylensError.chatGPTSignInFailed("ChatGPT's sign-in token couldn't be verified. Try again.")
        func object(_ part: String) -> [String: Any]? {
            Data(base64URLEncoded: part)
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }

        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let header = object(parts[0]),
              let claims = object(parts[1]),
              let signature = Data(base64URLEncoded: parts[2]),
              header["alg"] as? String == "RS256",
              let keyID = header["kid"] as? String,
              let jwk = keys.keys.first(where: { $0.kid == keyID && $0.kty == "RSA" }),
              let modulus = jwk.n.flatMap({ Data(base64URLEncoded: $0) }),
              let exponent = jwk.e.flatMap({ Data(base64URLEncoded: $0) }),
              let key = Self.publicKey(modulus: modulus, exponent: exponent),
              SecKeyVerifySignature(
                  key,
                  .rsaSignatureMessagePKCS1v15SHA256,
                  Data("\(parts[0]).\(parts[1])".utf8) as CFData,
                  signature as CFData,
                  nil
              )
        else { throw invalid }

        let audience = claims["aud"] as? [String] ?? (claims["aud"] as? String).map { [$0] } ?? []
        guard claims["iss"] as? String == ChatGPTOAuth.issuer,
              audience.contains(clientID),
              claims["nonce"] as? String == nonce,
              let expiry = claims["exp"] as? Double,
              // Tolerate a slightly fast device clock.
              expiry > now.timeIntervalSince1970 - 60,
              let subject = claims["sub"] as? String, !subject.isEmpty
        else { throw invalid }

        self.subject = subject
        email = claims["email"] as? String
    }

    /// Wraps a JWK's modulus and exponent in the PKCS#1 DER form Security expects.
    private static func publicKey(modulus: Data, exponent: Data) -> SecKey? {
        func element(_ tag: UInt8, _ body: Data) -> Data {
            var length = Data()
            if body.count < 128 {
                length.append(UInt8(body.count))
            } else {
                let bytes = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0.drop { $0 == 0 }) }
                length.append(0x80 | UInt8(bytes.count))
                length.append(bytes)
            }
            return Data([tag]) + length + body
        }
        func integer(_ value: Data) -> Data {
            let digits = Data(value.drop { $0 == 0 })
            // A leading zero keeps the number positive.
            return element(0x02, (digits.first ?? 0) >= 0x80 ? Data([0]) + digits : digits)
        }
        return SecKeyCreateWithData(
            element(0x30, integer(modulus) + integer(exponent)) as CFData,
            [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary,
            nil
        )
    }
}
