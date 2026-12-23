import Foundation

public struct HostAppBuildStamp: Sendable, Equatable {
    public let shortVersion: String?
    public let bundleVersion: String?
    public let sha: String?
    public let time: String?

    public init(shortVersion: String?, bundleVersion: String?, sha: String?, time: String?) {
        self.shortVersion = shortVersion
        self.bundleVersion = bundleVersion
        self.sha = sha
        self.time = time
    }

    public init(bundle: Bundle) {
        // object(forInfoDictionaryKey:) reads the live plist; the
        // `infoDictionary` snapshot sometimes drops custom keys on iOS, which
        // makes PolylensBuildSHA / PolylensBuildTime read back as nil even
        // when they are present in the built bundle.
        func value(_ key: String) -> String? {
            bundle.object(forInfoDictionaryKey: key) as? String
        }
        self.shortVersion = value("CFBundleShortVersionString")
        self.bundleVersion = value("CFBundleVersion")
        self.sha = value("PolylensBuildSHA")
        self.time = value("PolylensBuildTime")
    }

    private static let storageKey = "hostAppBuildStamp.v1"

    public static func publish(_ stamp: HostAppBuildStamp = HostAppBuildStamp(bundle: .main)) {
        guard let defaults = UserDefaults(suiteName: AppConstants.appGroupIdentifier) else { return }
        defaults.set(stamp.dictionary, forKey: storageKey)
    }

    public static func read() -> HostAppBuildStamp? {
        guard let defaults = UserDefaults(suiteName: AppConstants.appGroupIdentifier),
              let raw = defaults.dictionary(forKey: storageKey) else { return nil }
        return HostAppBuildStamp(dictionary: raw)
    }

    public var dictionary: [String: String] {
        var out: [String: String] = [:]
        if let v = shortVersion { out["shortVersion"] = v }
        if let v = bundleVersion { out["bundleVersion"] = v }
        if let v = sha { out["sha"] = v }
        if let v = time { out["time"] = v }
        return out
    }

    public init(dictionary: [String: Any]) {
        self.shortVersion = dictionary["shortVersion"] as? String
        self.bundleVersion = dictionary["bundleVersion"] as? String
        self.sha = dictionary["sha"] as? String
        self.time = dictionary["time"] as? String
    }

    /// True when `other` looks like it came from a different build than self —
    /// any version-like field (sha, bundleVersion, shortVersion) disagrees in a
    /// non-empty way. Missing-vs-missing is treated as "no information", not as
    /// a mismatch, so an unstamped dev build doesn't trigger false warnings.
    public func differsFrom(_ other: HostAppBuildStamp) -> Bool {
        func disagree(_ a: String?, _ b: String?) -> Bool {
            guard let a, let b, !a.isEmpty, !b.isEmpty else { return false }
            return a != b
        }
        return disagree(sha, other.sha)
            || disagree(bundleVersion, other.bundleVersion)
            || disagree(shortVersion, other.shortVersion)
    }
}
