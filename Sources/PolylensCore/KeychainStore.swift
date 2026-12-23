import Foundation
import Security
import os.log

public protocol APIKeyStore: Sendable {
    func readAPIKey() throws -> String?
    func saveAPIKey(_ key: String) throws
    func deleteAPIKey() throws
    /// Set the write mode for *future* saves without touching stored items.
    /// Called on load so a sync-enabled install keeps writing synchronizable
    /// keys. A no-op for stores that don't sync (e.g. test fakes).
    func setSynchronizationMode(_ enabled: Bool)
    /// Set the mode *and* migrate any existing key into it. Called when the
    /// user flips the iCloud toggle, so a key already in the Keychain starts
    /// (or stops) syncing.
    func migrateSynchronization(enabled: Bool) throws
}

public extension APIKeyStore {
    func setSynchronizationMode(_ enabled: Bool) {}
    func migrateSynchronization(enabled: Bool) throws {}
}

public final class KeychainAPIKeyStore: APIKeyStore, @unchecked Sendable {
    private let service: String
    private let accessGroup: String?
    private let account: String
    /// Whether to use the data protection keychain, the one that honors access
    /// groups. Without it, macOS puts device-only items in the login keychain,
    /// where the extension can't read what the app saved until the user types
    /// their password. iOS has no other keychain. Off only in tests: an unsigned
    /// process has no access group.
    private let usesDataProtection: Bool

    // Write mode for saveAPIKey. Reads/deletes are mode-agnostic (they match
    // `kSecAttrSynchronizableAny`), so this only governs newly written items.
    private let lock = NSLock()
    private var _synchronizable: Bool

    /// Which `kSecAttrSynchronizable` value a query targets. `.any` finds both
    /// synced and device-only items — used for every read/delete so an install
    /// keeps working no matter which mode a key was stored in.
    private enum SyncMatch {
        case any, on, off
    }

    public convenience init(
        service: String = AppConstants.keychainService,
        account: String = AppConstants.openAIKeychainAccount
    ) {
        self.init(
            service: service,
            accessGroup: nil,
            account: account
        )
    }

    public convenience init(
        service: String,
        accessGroup: String?,
        account: String = AppConstants.openAIKeychainAccount,
        synchronizable: Bool = false
    ) {
        self.init(
            service: service,
            accessGroup: accessGroup,
            account: account,
            synchronizable: synchronizable,
            usesDataProtection: true
        )
    }

    init(
        service: String,
        accessGroup: String?,
        account: String = AppConstants.openAIKeychainAccount,
        synchronizable: Bool = false,
        usesDataProtection: Bool
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.account = account
        self.usesDataProtection = usesDataProtection
        self._synchronizable = synchronizable
    }

    private var synchronizable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _synchronizable
    }

    public func setSynchronizationMode(_ enabled: Bool) {
        lock.lock()
        _synchronizable = enabled
        lock.unlock()
    }

    public func readAPIKey() throws -> String? {
        try read(match: .any)
    }

    private func read(match: SyncMatch) throws -> String? {
        var query = baseQuery(match: match)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw PolylensError.networkFailure("Keychain read failed with status \(status).")
        }
        guard let data = result as? Data else {
            throw PolylensError.invalidResponse
        }
        return String(data: data, encoding: .utf8)
    }

    public func saveAPIKey(_ key: String) throws {
        let data = Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        try write(data, synchronizable: synchronizable)
    }

    public func deleteAPIKey() throws {
        // `.any` removes both the synced and device-only variants, so clearing a
        // key never leaves a stale copy behind (and propagates the delete through
        // iCloud when the item was synchronizable).
        let status = SecItemDelete(baseQuery(match: .any) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PolylensError.networkFailure("Keychain delete failed with status \(status).")
        }
        #if os(macOS)
        // Otherwise a copy that couldn't be moved would come back at next launch.
        if usesDataProtection {
            _ = SecItemDelete(loginKeychainQuery() as CFDictionary)
        }
        #endif
    }

    public func migrateSynchronization(enabled: Bool) throws {
        setSynchronizationMode(enabled)
        guard enabled else {
            // Disable is non-destructive by policy: future writes go device-only
            // (mode already set above), but any already-synced key is left in
            // iCloud so other opted-in devices keep it. The app drives disable via
            // `setSynchronizationMode(false)`, so no item is touched here.
            return
        }
        // On enable, iCloud's copy wins. iCloud Keychain delivers a synchronizable
        // key from another device to this one automatically (same account, iCloud
        // Keychain on), so if one is already present, adopt it and drop this
        // device's local-only copy — the user asked for "replace with whatever is
        // in iCloud". Only when iCloud has nothing yet do we promote the local key
        // so it seeds iCloud (otherwise enabling on the first device would wipe the
        // only key).
        if try read(match: .on) != nil {
            _ = SecItemDelete(baseQuery(match: .off) as CFDictionary)
        } else if let local = try read(match: .off) {
            try write(Data(local.utf8), synchronizable: true)
        }
    }

    // MARK: - Static factories

    public static func openAI(accessGroup: String? = nil) -> KeychainAPIKeyStore {
        KeychainAPIKeyStore(
            service: AppConstants.keychainService,
            accessGroup: accessGroup,
            account: AppConstants.openAIKeychainAccount
        )
    }

    public static func gemini(accessGroup: String? = nil) -> KeychainAPIKeyStore {
        KeychainAPIKeyStore(
            service: AppConstants.keychainService,
            accessGroup: accessGroup,
            account: AppConstants.geminiKeychainAccount
        )
    }

    public static func openRouter(accessGroup: String? = nil) -> KeychainAPIKeyStore {
        KeychainAPIKeyStore(
            service: AppConstants.keychainService,
            accessGroup: accessGroup,
            account: AppConstants.openRouterKeychainAccount
        )
    }

    public static func groq(accessGroup: String? = nil) -> KeychainAPIKeyStore {
        KeychainAPIKeyStore(
            service: AppConstants.keychainService,
            accessGroup: accessGroup,
            account: AppConstants.groqKeychainAccount
        )
    }

    // MARK: - Login keychain migration

    #if os(macOS)
    /// Moves items that earlier versions saved in the login keychain to the one
    /// the extension can read. Only the app may call this, before it first reads
    /// a key: it created the items, so it can read them without a password.
    public static func migrateLoginKeychainItems(
        service: String = AppConstants.keychainService,
        accounts: [String] = [
            AppConstants.openAIKeychainAccount,
            AppConstants.geminiKeychainAccount,
            AppConstants.openRouterKeychainAccount,
            AppConstants.groqKeychainAccount,
            AppConstants.chatGPTKeychainAccount
        ]
    ) {
        for account in accounts {
            let store = KeychainAPIKeyStore(service: service, accessGroup: nil, account: account)
            do {
                try store.migrateLoginKeychainItem()
            } catch {
                // The old item is kept, so the next launch tries again.
                Logger(subsystem: "com.kutomo.polylens", category: "Keychain")
                    .error("login keychain migration failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func migrateLoginKeychainItem() throws {
        // Asks for no data, so it never prompts.
        guard SecItemCopyMatching(loginKeychainQuery() as CFDictionary, nil) == errSecSuccess else { return }

        // Anything already in the shared keychain is newer.
        if try readAPIKey() == nil {
            var query = loginKeychainQuery()
            query[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess, let data = result as? Data else {
                throw PolylensError.networkFailure("Keychain read failed with status \(status).")
            }
            try write(data, synchronizable: false)
        }
        _ = SecItemDelete(loginKeychainQuery() as CFDictionary)
    }

    private func loginKeychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: false
        ]
    }
    #endif

    // MARK: - Private

    /// Add-or-update the item in the requested mode, then delete the
    /// opposite-mode variant so a provider never keeps duplicate synced +
    /// device-only copies. A synchronizable item cannot use a `...ThisDeviceOnly`
    /// accessibility class (they are mutually exclusive), so accessibility is
    /// chosen to match the mode.
    private func write(_ data: Data, synchronizable: Bool) throws {
        let query = baseQuery(match: synchronizable ? .on : .off)
        let status = SecItemCopyMatching(query as CFDictionary, nil)

        if status == errSecSuccess {
            let updateStatus = SecItemUpdate(
                query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
            guard updateStatus == errSecSuccess else {
                throw PolylensError.networkFailure("Keychain update failed with status \(updateStatus).")
            }
        } else if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = synchronizable
                ? kSecAttrAccessibleAfterFirstUnlock
                : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw PolylensError.networkFailure("Keychain save failed with status \(addStatus).")
            }
        } else {
            throw PolylensError.networkFailure("Keychain lookup failed with status \(status).")
        }

        // Best-effort removal of the other mode's variant so a provider never
        // keeps duplicate synced + device-only copies. Deliberately non-fatal:
        // reads/deletes use `kSecAttrSynchronizableAny` regardless, and deleting a
        // synchronizable item needs the iCloud-Keychain entitlement (absent in a
        // bare test process, status -34018), which must never fail a real save.
        _ = SecItemDelete(baseQuery(match: synchronizable ? .off : .on) as CFDictionary)
    }

    private func baseQuery(match: SyncMatch) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        if usesDataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }

        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        switch match {
        case .any:
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        case .on:
            query[kSecAttrSynchronizable as String] = true
        case .off:
            query[kSecAttrSynchronizable as String] = false
        }

        return query
    }
}
