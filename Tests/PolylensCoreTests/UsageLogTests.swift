import Foundation
import Testing
@testable import PolylensCore

@Suite("Usage log")
struct UsageLogTests {
    @Test("appends entries and queries by time window")
    func appendsAndQueries() throws {
        let defaults = UserDefaults(suiteName: "com.kutomo.polylens.tests.\(UUID().uuidString)")!
        let log = UserDefaultsUsageLog(defaults: defaults)
        let now = Date()

        log.append(UsageEntry(timestamp: now.addingTimeInterval(-3_600), totalTokens: 100, model: "gpt-5.4-mini"))
        log.append(UsageEntry(timestamp: now.addingTimeInterval(-86_400 * 2), totalTokens: 200, model: "gpt-5.4-mini"))
        log.append(UsageEntry(timestamp: now.addingTimeInterval(-86_400 * 10), totalTokens: 500, model: "gpt-5.4-mini"))

        let lastDay = log.entries(since: now.addingTimeInterval(-86_400))
        #expect(lastDay.map(\.totalTokens) == [100])

        let lastWeek = log.entries(since: now.addingTimeInterval(-86_400 * 7)).map(\.totalTokens).sorted()
        #expect(lastWeek == [100, 200])

        let lastMonth = log.entries(since: now.addingTimeInterval(-86_400 * 30)).map(\.totalTokens).sorted()
        #expect(lastMonth == [100, 200, 500])
    }

    @Test("separate logs appending at once keep every entry")
    func concurrentLogsKeepEveryEntry() throws {
        let suite = "com.kutomo.polylens.tests.\(UUID().uuidString)"
        let probe = UserDefaults(suiteName: suite)!
        defer { probe.removePersistentDomain(forName: suite) }

        DispatchQueue.concurrentPerform(iterations: 40) { _ in
            UserDefaultsUsageLog(defaults: UserDefaults(suiteName: suite)!)
                .append(UsageEntry(totalTokens: 1, model: "gpt-5.4-mini"))
        }

        let entries = UserDefaultsUsageLog(defaults: probe).entries(since: Date().addingTimeInterval(-60))
        #expect(entries.count == 40)
    }

    @Test("prunes entries older than retention window on append")
    func prunesOnAppend() throws {
        let defaults = UserDefaults(suiteName: "com.kutomo.polylens.tests.\(UUID().uuidString)")!
        let log = UserDefaultsUsageLog(defaults: defaults, retention: 86_400 * 31)
        let now = Date()

        log.append(UsageEntry(timestamp: now.addingTimeInterval(-86_400 * 35), totalTokens: 100, model: "gpt-5.4-mini"))
        log.append(UsageEntry(timestamp: now, totalTokens: 200, model: "gpt-5.4-mini"))

        let all = log.entries(since: Date.distantPast)
        #expect(all.count == 1)
        #expect(all.first?.totalTokens == 200)
    }

    @Test("caps total entries by dropping oldest")
    func capsCount() throws {
        let defaults = UserDefaults(suiteName: "com.kutomo.polylens.tests.\(UUID().uuidString)")!
        let log = UserDefaultsUsageLog(defaults: defaults, maxEntries: 3)
        let now = Date()

        for i in 0..<5 {
            log.append(UsageEntry(
                timestamp: now.addingTimeInterval(Double(i)),
                totalTokens: i,
                model: "test"
            ))
        }

        let all = log.entries(since: Date.distantPast)
        #expect(all.count == 3)
        #expect(all.map(\.totalTokens) == [2, 3, 4])
    }

    @Test("decodes a legacy entry written without a provider field")
    func decodesLegacyEntryWithoutProvider() throws {
        let json = Data("""
        {"timestamp": 0, "totalTokens": 42, "model": "gpt-5.4-mini"}
        """.utf8)

        let entry = try JSONDecoder().decode(UsageEntry.self, from: json)

        #expect(entry.provider == nil)
        #expect(entry.model == "gpt-5.4-mini")
        #expect(entry.totalTokens == 42)
        #expect(entry.inputTokens == 0)
    }

    @Test("modelBreakdown buckets per (provider, model) across windows")
    func modelBreakdownBuckets() {
        let now = Date()
        let entries = [
            UsageEntry(timestamp: now.addingTimeInterval(-3_600), totalTokens: 100, model: "gpt-5.4-mini", provider: "openai"),
            UsageEntry(timestamp: now.addingTimeInterval(-4 * 86_400), totalTokens: 50, model: "gpt-5.4-mini", provider: "openai"),
            UsageEntry(timestamp: now.addingTimeInterval(-20 * 86_400), totalTokens: 25, model: "gpt-5.4-mini", provider: "openai"),
            UsageEntry(timestamp: now.addingTimeInterval(-3_600), totalTokens: 10, model: "gemini-3-flash-preview", provider: "gemini")
        ]

        let breakdown = entries.modelBreakdown(now: now)

        #expect(breakdown.totalDay == 110)
        #expect(breakdown.totalWeek == 160)
        #expect(breakdown.totalMonth == 185)
        #expect(breakdown.rows.count == 2)

        // Sorted by 30-day tokens descending → OpenAI row (175) first.
        let openAI = breakdown.rows[0]
        #expect(openAI.provider == "openai")
        #expect(openAI.model == "gpt-5.4-mini")
        #expect(openAI.day == 100)
        #expect(openAI.week == 150)
        #expect(openAI.month == 175)

        let gemini = breakdown.rows[1]
        #expect(gemini.provider == "gemini")
        #expect(gemini.day == 10)
        #expect(gemini.month == 10)
    }

    @Test("modelBreakdown splits the same model id across providers")
    func modelBreakdownSplitsByProvider() {
        let now = Date()
        let entries = [
            UsageEntry(timestamp: now.addingTimeInterval(-3_600), totalTokens: 30, model: "gpt-4o-mini", provider: "openai"),
            UsageEntry(timestamp: now.addingTimeInterval(-3_600), totalTokens: 70, model: "gpt-4o-mini", provider: "openrouter"),
            UsageEntry(timestamp: now.addingTimeInterval(-3_600), totalTokens: 5, model: "legacy-model", provider: nil)
        ]

        let breakdown = entries.modelBreakdown(now: now)

        #expect(breakdown.rows.count == 3)
        let sameId = breakdown.rows.filter { $0.model == "gpt-4o-mini" }
        #expect(sameId.count == 2)
        #expect(Set(sameId.map(\.provider)) == ["openai", "openrouter"])
        // The provider-less legacy entry forms its own row.
        #expect(breakdown.rows.contains { $0.provider == nil && $0.model == "legacy-model" })
    }

    @Test("modelBreakdown returns empty for no entries")
    func modelBreakdownEmpty() {
        let breakdown = [UsageEntry]().modelBreakdown()
        #expect(breakdown.rows.isEmpty)
        #expect(breakdown.totalMonth == 0)
    }
}
