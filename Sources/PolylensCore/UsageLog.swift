import Foundation

public struct UsageEntry: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let totalTokens: Int
    public let inputTokens: Int
    public let outputTokens: Int
    public let model: String
    /// The `TranslationProvider` raw value that produced this entry. Optional so
    /// entries logged before per-model/provider tracking still decode (`nil`).
    public let provider: String?

    public init(
        timestamp: Date = Date(),
        totalTokens: Int,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        model: String,
        provider: String? = nil
    ) {
        self.timestamp = timestamp
        self.totalTokens = totalTokens
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.model = model
        self.provider = provider
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp, totalTokens, inputTokens, outputTokens, model, provider
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        totalTokens = try container.decode(Int.self, forKey: .totalTokens)
        inputTokens = try container.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        outputTokens = try container.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
        model = try container.decode(String.self, forKey: .model)
        provider = try container.decodeIfPresent(String.self, forKey: .provider)
    }
}

/// Per-(provider, model) token totals over the standard usage windows, plus the
/// grand totals. Derived from raw `UsageEntry`s via `modelBreakdown(now:)`.
public struct ModelUsageBreakdown: Equatable, Sendable {
    public struct Row: Equatable, Sendable, Identifiable {
        /// The `TranslationProvider` raw value, or `nil` for legacy entries.
        public let provider: String?
        public let model: String
        public let day: Int
        public let week: Int
        public let month: Int

        public init(provider: String?, model: String, day: Int, week: Int, month: Int) {
            self.provider = provider
            self.model = model
            self.day = day
            self.week = week
            self.month = month
        }

        /// Stable identity for SwiftUI. `|` can't appear in a provider raw value,
        /// matching `SavedModel.id`'s separator.
        public var id: String { "\(provider ?? "")|\(model)" }
    }

    /// Sorted by 30-day tokens descending, then provider, then model.
    public let rows: [Row]
    public let totalDay: Int
    public let totalWeek: Int
    public let totalMonth: Int

    public static let empty = ModelUsageBreakdown(rows: [], totalDay: 0, totalWeek: 0, totalMonth: 0)

    public init(rows: [Row], totalDay: Int, totalWeek: Int, totalMonth: Int) {
        self.rows = rows
        self.totalDay = totalDay
        self.totalWeek = totalWeek
        self.totalMonth = totalMonth
    }
}

public extension Array where Element == UsageEntry {
    /// Buckets entries by `(provider, model)` into 24-hour / 7-day / 30-day token
    /// totals in a single pass. Caller is expected to pass entries already scoped
    /// to (at least) the 30-day window; anything older only inflates the cutoffs'
    /// upper bound harmlessly. Rows are sorted by 30-day tokens descending.
    func modelBreakdown(now: Date = Date()) -> ModelUsageBreakdown {
        let dayCutoff = now.addingTimeInterval(-86_400)
        let weekCutoff = now.addingTimeInterval(-86_400 * 7)
        let monthCutoff = now.addingTimeInterval(-86_400 * 30)

        // Group key keeps provider distinct so the same id under two providers
        // forms two rows; preserve first-seen order for a stable tie-break base.
        var buckets: [String: (day: Int, week: Int, month: Int)] = [:]
        var meta: [String: (provider: String?, model: String)] = [:]
        var totalDay = 0, totalWeek = 0, totalMonth = 0

        for entry in self where entry.timestamp >= monthCutoff {
            let key = "\(entry.provider ?? "")|\(entry.model)"
            var bucket = buckets[key] ?? (day: 0, week: 0, month: 0)
            bucket.month += entry.totalTokens
            totalMonth += entry.totalTokens
            if entry.timestamp >= weekCutoff {
                bucket.week += entry.totalTokens
                totalWeek += entry.totalTokens
            }
            if entry.timestamp >= dayCutoff {
                bucket.day += entry.totalTokens
                totalDay += entry.totalTokens
            }
            buckets[key] = bucket
            meta[key] = (entry.provider, entry.model)
        }

        let rows = buckets.map { key, bucket in
            ModelUsageBreakdown.Row(
                provider: meta[key]?.provider,
                model: meta[key]?.model ?? "",
                day: bucket.day,
                week: bucket.week,
                month: bucket.month
            )
        }.sorted { lhs, rhs in
            if lhs.month != rhs.month { return lhs.month > rhs.month }
            if (lhs.provider ?? "") != (rhs.provider ?? "") { return (lhs.provider ?? "") < (rhs.provider ?? "") }
            return lhs.model.localizedCaseInsensitiveCompare(rhs.model) == .orderedAscending
        }

        return ModelUsageBreakdown(rows: rows, totalDay: totalDay, totalWeek: totalWeek, totalMonth: totalMonth)
    }
}

public protocol UsageLog: Sendable {
    func append(_ entry: UsageEntry)
    func entries(since date: Date) -> [UsageEntry]
}

public final class UserDefaultsUsageLog: UsageLog, @unchecked Sendable {
    public static let defaultRetention: TimeInterval = 31 * 24 * 60 * 60
    public static let defaultMaxEntries = 5_000

    private static let storageKey = "usageLog"

    private let defaults: UserDefaults
    private let retention: TimeInterval
    private let maxEntries: Int
    /// Shared by every instance: Safari creates a handler (and so a log) per
    /// request, and parallel requests would otherwise overwrite each other's entry.
    private static let sharedQueue = DispatchQueue(label: "com.kutomo.polylens.usageLog")
    private var queue: DispatchQueue { Self.sharedQueue }

    public convenience init() {
        let defaults = UserDefaults(suiteName: AppConstants.appGroupIdentifier) ?? .standard
        self.init(defaults: defaults)
    }

    public init(
        defaults: UserDefaults,
        retention: TimeInterval = UserDefaultsUsageLog.defaultRetention,
        maxEntries: Int = UserDefaultsUsageLog.defaultMaxEntries
    ) {
        self.defaults = defaults
        self.retention = retention
        self.maxEntries = maxEntries
    }

    public func append(_ entry: UsageEntry) {
        queue.sync {
            var entries = readEntries()
            entries.append(entry)
            let cutoff = Date().addingTimeInterval(-retention)
            entries.removeAll { $0.timestamp < cutoff }
            if entries.count > maxEntries {
                entries.removeFirst(entries.count - maxEntries)
            }
            writeEntries(entries)
        }
    }

    public func entries(since date: Date) -> [UsageEntry] {
        queue.sync {
            readEntries().filter { $0.timestamp >= date }
        }
    }

    private func readEntries() -> [UsageEntry] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let entries = try? JSONDecoder().decode([UsageEntry].self, from: data) else {
            return []
        }
        return entries
    }

    private func writeEntries(_ entries: [UsageEntry]) {
        guard let data = try? JSONEncoder().encode(entries) else {
            return
        }
        defaults.set(data, forKey: Self.storageKey)
    }
}
