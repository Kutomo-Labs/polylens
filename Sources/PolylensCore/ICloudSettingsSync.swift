import Foundation
import os.log

/// The subset of `PolylensSettings` replicated across a user's devices via
/// iCloud. Deliberately excludes `lastUsage` (per-device telemetry) and
/// `iCloudSyncEnabled` (a per-device opt-in). Encoded as one JSON blob under a
/// single, versioned iCloud KVS key — last-writer-wins for the whole subset,
/// which matches how KVS already behaves per key and is fine for settings a user
/// rarely edits on two devices at once.
public struct SyncedSettingsPayload: Codable, Equatable, Sendable {
    public var targetLanguage: String
    public var savedModels: [SavedModel]
    public var activeModelID: String?
    public var scrollTranslationEnabled: Bool
    public var articleDetectionEnabled: Bool
    public var sessionTokenLimit: Int

    public init(from settings: PolylensSettings) {
        targetLanguage = settings.targetLanguage
        // Device-only models would be unusable elsewhere, and an older version
        // that doesn't know their provider couldn't read the payload at all.
        savedModels = settings.savedModels.filter(\.provider.syncsAcrossDevices)
        activeModelID = settings.activeModelID
        scrollTranslationEnabled = settings.scrollTranslationEnabled
        articleDetectionEnabled = settings.articleDetectionEnabled
        sessionTokenLimit = settings.sessionTokenLimit
    }

    /// Overwrite only the synced fields on `settings`, leaving `lastUsage` and
    /// `iCloudSyncEnabled` (the per-device fields) untouched.
    public func apply(to settings: inout PolylensSettings) {
        settings.targetLanguage = targetLanguage
        // This device's own models stay, and so does its choice of one of them.
        let deviceOnlyActive = settings.activeModel.flatMap { $0.provider.syncsAcrossDevices ? nil : $0.id }
        settings.savedModels = savedModels + settings.savedModels.filter { !$0.provider.syncsAcrossDevices }
        settings.activeModelID = deviceOnlyActive ?? activeModelID
        settings.scrollTranslationEnabled = scrollTranslationEnabled
        settings.articleDetectionEnabled = articleDetectionEnabled
        settings.sessionTokenLimit = sessionTokenLimit
    }

    /// Three-way merge: start from `remote` and keep every field this device
    /// changed since `base` (the last payload both sides agreed on).
    static func merge(
        local: SyncedSettingsPayload,
        remote: SyncedSettingsPayload,
        base: SyncedSettingsPayload
    ) -> SyncedSettingsPayload {
        var merged = remote
        func keepLocalChange<Value: Equatable>(_ field: WritableKeyPath<SyncedSettingsPayload, Value>) {
            if local[keyPath: field] != base[keyPath: field] {
                merged[keyPath: field] = local[keyPath: field]
            }
        }
        keepLocalChange(\.targetLanguage)
        keepLocalChange(\.savedModels)
        keepLocalChange(\.activeModelID)
        keepLocalChange(\.scrollTranslationEnabled)
        keepLocalChange(\.articleDetectionEnabled)
        keepLocalChange(\.sessionTokenLimit)
        return merged
    }
}

/// Minimal seam over `NSUbiquitousKeyValueStore` so the mirroring logic is
/// unit-testable with a fake — the real KVS needs a signed build + iCloud and
/// can't run under `swift test`.
public protocol KeyValueSyncStore: AnyObject, Sendable {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

public final class UbiquitousKeyValueSyncStore: KeyValueSyncStore, @unchecked Sendable {
    private let store: NSUbiquitousKeyValueStore

    public init(store: NSUbiquitousKeyValueStore = .default) {
        self.store = store
    }

    public func data(forKey key: String) -> Data? {
        store.data(forKey: key)
    }

    public func set(_ data: Data?, forKey key: String) {
        if let data {
            store.set(data, forKey: key)
        } else {
            store.removeObject(forKey: key)
        }
    }

    @discardableResult
    public func synchronize() -> Bool {
        store.synchronize()
    }
}

/// Coordinates the iCloud KVS <-> local app-group settings mirror. The app is the
/// sync coordinator: `push` on local change, `pull` on launch/foreground and on
/// the external-change notification. The Safari extension keeps reading the same
/// app-group store — it never talks to KVS directly.
public final class ICloudSettingsSync: @unchecked Sendable {
    /// Versioned so the payload shape can evolve without colliding with an old blob.
    public static let payloadKey = "polylensSyncedSettings.v1"

    private let store: KeyValueSyncStore
    private let settingsStore: SettingsStore
    private let log = Logger(subsystem: "com.kutomo.polylens", category: "ICloudSync")
    private var observer: NSObjectProtocol?

    // The last payload this device and iCloud agreed on. The Safari extension
    // writes the app-group store but never talks to KVS, so without this a pull
    // can't tell "the popup changed the language" from "this device is behind"
    // and would revert the popup's change. Persisted (when a defaults store is
    // given) so changes made while the app wasn't running are recognized too.
    private static let baselineKey = "iCloudSyncBaseline.v1"
    private let baselineDefaults: UserDefaults?
    private var memoryBaseline: SyncedSettingsPayload?
    private var baseline: SyncedSettingsPayload? {
        get {
            guard let baselineDefaults else { return memoryBaseline }
            return baselineDefaults.data(forKey: Self.baselineKey)
                .flatMap { try? JSONDecoder().decode(SyncedSettingsPayload.self, from: $0) }
        }
        set {
            guard let baselineDefaults else {
                memoryBaseline = newValue
                return
            }
            baselineDefaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.baselineKey)
        }
    }

    public init(
        store: KeyValueSyncStore = UbiquitousKeyValueSyncStore(),
        settingsStore: SettingsStore = UserDefaultsSettingsStore(),
        baselineDefaults: UserDefaults? = nil
    ) {
        self.store = store
        self.settingsStore = settingsStore
        self.baselineDefaults = baselineDefaults
    }

    /// Publish the synced subset of `settings` to iCloud.
    public func push(_ settings: PolylensSettings) {
        let payload = localPayload(from: settings)
        guard let data = try? JSONEncoder().encode(payload) else {
            log.error("Failed to encode synced settings payload.")
            return
        }
        store.set(data, forKey: Self.payloadKey)
        store.synchronize()
        baseline = payload
    }

    /// While a device-only model is active here, the other devices keep the active
    /// model they already agreed on; this device has no say in it.
    private func localPayload(from settings: PolylensSettings) -> SyncedSettingsPayload {
        var payload = SyncedSettingsPayload(from: settings)
        if settings.activeModel?.provider.syncsAcrossDevices == false {
            payload.activeModelID = (baseline ?? remotePayload())?.activeModelID
        }
        return payload
    }

    /// The raw synced payload currently in iCloud, if any — without touching the
    /// local store. Used at enable time to *join* an existing synced set (merge)
    /// rather than overwrite it.
    public func remotePayload() -> SyncedSettingsPayload? {
        guard let data = store.data(forKey: Self.payloadKey) else { return nil }
        return try? JSONDecoder().decode(SyncedSettingsPayload.self, from: data)
    }

    /// Merge the synced payload (if any) into the local settings store, preserving
    /// the per-device fields and any change made here since the last sync (which
    /// is then published). Returns the merged settings when an update was
    /// applied, else `nil` (no payload yet, or decode/save failed).
    @discardableResult
    public func pull() -> PolylensSettings? {
        guard let data = store.data(forKey: Self.payloadKey) else { return nil }
        guard let payload = try? JSONDecoder().decode(SyncedSettingsPayload.self, from: data) else {
            log.error("Failed to decode synced settings payload from iCloud.")
            return nil
        }
        var merged = settingsStore.load()
        let resolved = baseline.map {
            SyncedSettingsPayload.merge(local: localPayload(from: merged), remote: payload, base: $0)
        } ?? payload
        resolved.apply(to: &merged)
        do {
            try settingsStore.save(merged)
        } catch {
            log.error("Failed to persist merged iCloud settings: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        if resolved == payload {
            baseline = payload
        } else {
            push(merged)
        }
        return merged
    }

    /// Start observing external (other-device) KVS changes. `onExternalChange`
    /// runs on the main queue after the incoming payload has been merged locally,
    /// so the caller can reload its UI. Idempotent.
    public func startObserving(_ onExternalChange: @escaping @Sendable () -> Void) {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.pull() != nil {
                onExternalChange()
            }
        }
        // Pull down whatever is already in iCloud so a freshly enabled device
        // adopts an existing setup without waiting for the next remote change.
        store.synchronize()
    }

    /// Drop the merge baseline when the user turns sync off, so local edits made
    /// while it's off aren't mistaken for pending changes on a later re-enable.
    public func forgetBaseline() {
        baseline = nil
    }

    public func stopObserving() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
    }

    deinit {
        stopObserving()
    }
}
