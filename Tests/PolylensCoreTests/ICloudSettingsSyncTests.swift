import Foundation
import Testing
@testable import PolylensCore

/// In-memory stand-in for `NSUbiquitousKeyValueStore` — the real KVS needs a
/// signed build + iCloud and can't run under `swift test`.
private final class FakeKeyValueStore: KeyValueSyncStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    func data(forKey key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return storage[key]
    }

    func set(_ data: Data?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        storage[key] = data
    }

    func synchronize() -> Bool { true }
}

@Suite("iCloud settings sync")
struct ICloudSettingsSyncTests {
    private func makeSettingsStore() -> UserDefaultsSettingsStore {
        UserDefaultsSettingsStore(
            defaults: UserDefaults(suiteName: "com.kutomo.polylens.tests.\(UUID().uuidString)")!
        )
    }

    @Test("iCloudSyncEnabled round-trips through the settings store")
    func toggleRoundTrips() throws {
        let store = makeSettingsStore()
        #expect(store.load().iCloudSyncEnabled == false) // default off

        try store.save(PolylensSettings(iCloudSyncEnabled: true))
        #expect(store.load().iCloudSyncEnabled == true)
    }

    @Test("push then pull replicates the synced subset onto another device")
    func pushPullReplicatesSubset() throws {
        let kv = FakeKeyValueStore()
        let models = [
            SavedModel(provider: .openAI, modelId: "gpt-5.4-mini"),
            SavedModel(provider: .groq, modelId: "openai/gpt-oss-20b")
        ]

        // Device A publishes its setup.
        let storeA = makeSettingsStore()
        let settingsA = PolylensSettings(
            targetLanguage: "FI",
            savedModels: models,
            activeModelID: models[1].id,
            scrollTranslationEnabled: false,
            articleDetectionEnabled: false,
            sessionTokenLimit: 4321,
            iCloudSyncEnabled: true,
            lastUsage: TranslationUsage(inputTokens: 9, outputTokens: 9, totalTokens: 18)
        )
        ICloudSettingsSync(store: kv, settingsStore: storeA).push(settingsA)

        // Device B starts with its own local, per-device state.
        let storeB = makeSettingsStore()
        let localB = PolylensSettings(
            targetLanguage: "EN",
            iCloudSyncEnabled: false,
            lastUsage: TranslationUsage(inputTokens: 100, outputTokens: 50, totalTokens: 150)
        )
        try storeB.save(localB)

        let merged = ICloudSettingsSync(store: kv, settingsStore: storeB).pull()

        let unwrapped = try #require(merged)
        // Synced fields adopt device A's values.
        #expect(unwrapped.targetLanguage == "FI")
        #expect(unwrapped.savedModels == models)
        #expect(unwrapped.activeModelID == models[1].id)
        #expect(unwrapped.scrollTranslationEnabled == false)
        #expect(unwrapped.articleDetectionEnabled == false)
        #expect(unwrapped.sessionTokenLimit == 4321)
        // Per-device fields stay local — sync toggle and usage never travel.
        #expect(unwrapped.iCloudSyncEnabled == false)
        #expect(unwrapped.lastUsage == localB.lastUsage)
        // And the merge is persisted to B's store.
        #expect(storeB.load().savedModels == models)
        #expect(storeB.load().lastUsage == localB.lastUsage)
    }

    @Test("pull merges a local change with a newer remote change to another field")
    func pullMergesBothSides() throws {
        let kv = FakeKeyValueStore()
        let storeA = makeSettingsStore(), storeB = makeSettingsStore()
        let a = ICloudSettingsSync(store: kv, settingsStore: storeA)
        let b = ICloudSettingsSync(store: kv, settingsStore: storeB)
        a.push(PolylensSettings(targetLanguage: "EN-US", sessionTokenLimit: 50_000))
        b.pull()

        // B's popup picks a language; A raises the limit.
        var local = storeB.load()
        local.targetLanguage = "FI"
        try storeB.save(local)
        a.push(PolylensSettings(targetLanguage: "EN-US", sessionTokenLimit: 100_000))
        b.pull()

        #expect(storeB.load().targetLanguage == "FI")
        #expect(storeB.load().sessionTokenLimit == 100_000)
        #expect(b.remotePayload()?.targetLanguage == "FI")
        // A sees both once it pulls.
        a.pull()
        #expect(storeA.load().targetLanguage == "FI")
    }

    @Test("ChatGPT models and an active ChatGPT model stay on their device")
    func chatGPTStaysLocal() throws {
        let kv = FakeKeyValueStore()
        let macStore = makeSettingsStore(), phoneStore = makeSettingsStore()
        let mac = ICloudSettingsSync(store: kv, settingsStore: macStore)
        let phone = ICloudSettingsSync(store: kv, settingsStore: phoneStore)
        let gemini = SavedModel(provider: .gemini, modelId: "g")
        let plan = SavedModel(provider: .chatGPT, modelId: "gpt-6-luna")

        // Both agree on Gemini, then the Mac switches to ChatGPT.
        let shared = PolylensSettings(targetLanguage: "FI", savedModels: [gemini], activeModelID: gemini.id)
        try macStore.save(shared)
        mac.push(shared)
        phone.pull()
        var macSettings = macStore.load()
        macSettings.savedModels.append(plan)
        macSettings.activeModelID = plan.id
        try macStore.save(macSettings)
        mac.push(macSettings)

        #expect(phone.remotePayload()?.savedModels == [gemini])
        phone.pull()
        #expect(phoneStore.load().savedModels == [gemini])
        #expect(phoneStore.load().activeModelID == gemini.id)

        // A change from the phone reaches the Mac without touching its choice.
        var phoneSettings = phoneStore.load()
        phoneSettings.targetLanguage = "SV"
        try phoneStore.save(phoneSettings)
        phone.push(phoneSettings)
        mac.pull()
        #expect(macStore.load().targetLanguage == "SV")
        #expect(macStore.load().savedModels == [gemini, plan])
        #expect(macStore.load().activeModelID == plan.id)

        // And repeated pulls settle instead of echoing changes back and forth.
        let settled = kv.data(forKey: ICloudSettingsSync.payloadKey)
        phone.pull(); mac.pull(); phone.pull()
        #expect(kv.data(forKey: ICloudSettingsSync.payloadKey) == settled)
    }

    @Test("pull with no published payload is a no-op")
    func pullWithoutPayloadReturnsNil() throws {
        let kv = FakeKeyValueStore()
        let store = makeSettingsStore()
        try store.save(PolylensSettings(targetLanguage: "DE"))

        let sync = ICloudSettingsSync(store: kv, settingsStore: store)
        #expect(sync.pull() == nil)
        #expect(store.load().targetLanguage == "DE") // untouched
    }
}
