import Foundation
import Testing
@testable import PolylensCore

@Suite("Keychain API key store", .serialized)
struct KeychainStoreTests {
    @Test("saves reads and deletes the OpenAI API key")
    func savesReadsDeletesAPIKey() throws {
        // The test process is unsigned, so it only has the login keychain.
        let store = KeychainAPIKeyStore(
            service: "com.kutomo.polylens.tests.\(UUID().uuidString)",
            accessGroup: nil,
            usesDataProtection: false
        )

        try store.deleteAPIKey()
        #expect(try store.readAPIKey() == nil)

        try store.saveAPIKey("openai-key")
        #expect(try store.readAPIKey() == "openai-key")

        try store.saveAPIKey("replacement-key")
        #expect(try store.readAPIKey() == "replacement-key")

        try store.deleteAPIKey()
        #expect(try store.readAPIKey() == nil)
    }
}
