import Foundation
import Testing
@testable import PolylensCore

private final class CallRecorder: @unchecked Sendable {
    var calls = 0
    var requestTimeouts: [TimeInterval] = []
}

/// Manually advanced stand-in for the monotonic clock `run` reads through its
/// `now` parameter — lets the deadline tests spend the budget without sleeping.
private final class FakeClock: @unchecked Sendable {
    var value: TimeInterval = 0
}

private func successResult(for batch: [TranslationSegment]) -> TranslationBatchResult {
    TranslationBatchResult(
        translations: batch.map { TranslationOutput(id: $0.id, text: "x-\($0.id)") },
        usage: TranslationUsage(inputTokens: batch.count, outputTokens: batch.count, totalTokens: batch.count * 2),
        modelTypeUsed: "m"
    )
}

@Suite("Translation retry")
struct TranslationRetryTests {
    @Test("splits the batch and retries the halves when rejected as too large")
    func splitsOnTooLarge() async throws {
        let segments = (1...5).map { TranslationSegment(id: "seg-\($0)", text: "t\($0)") }

        let result = try await TranslationRetry.run(batches: [segments], modelTypeUsed: "m") { batch, _, _ in
            if batch.count > 2 {
                throw PolylensError.requestTooLargeForProvider(provider: .groq)
            }
            return TranslationBatchResult(
                translations: batch.map { TranslationOutput(id: $0.id, text: "x-\($0.id)") },
                usage: TranslationUsage(inputTokens: batch.count, outputTokens: batch.count, totalTokens: batch.count * 2),
                modelTypeUsed: "m"
            )
        }

        #expect(Set(result.translations.map(\.id)) == Set(segments.map(\.id)))
        // Leaf batches partition the 5 segments, so usage sums to the totals.
        #expect(result.usage == TranslationUsage(inputTokens: 5, outputTokens: 5, totalTokens: 10))
    }

    @Test("propagates too-large when a single segment won't fit even at the smallest max_tokens")
    func propagatesTooLargeForSingleSegment() async {
        await #expect(throws: PolylensError.requestTooLargeForProvider(provider: .groq)) {
            _ = try await TranslationRetry.run(
                batches: [[TranslationSegment(id: "a", text: "x")]],
                modelTypeUsed: "m"
            ) { _, _, _ in
                throw PolylensError.requestTooLargeForProvider(provider: .groq)
            }
        }
    }

    @Test("backs off max_tokens for a single segment that won't fit at the default")
    func backsOffMaxTokensForSingleSegment() async throws {
        let result = try await TranslationRetry.run(
            batches: [[TranslationSegment(id: "a", text: "x")]],
            modelTypeUsed: "m"
        ) { batch, maxTokens, _ in
            // The default (nil) and large reservations are rejected; only a small
            // max_tokens fits the tier — the backoff must find it.
            guard let mt = maxTokens, mt <= 2048 else {
                throw PolylensError.requestTooLargeForProvider(provider: .groq)
            }
            return TranslationBatchResult(
                translations: batch.map { TranslationOutput(id: $0.id, text: "ok") },
                usage: TranslationUsage(inputTokens: 1, outputTokens: 1, totalTokens: 2),
                modelTypeUsed: "m"
            )
        }

        #expect(result.translations == [TranslationOutput(id: "a", text: "ok")])
    }

    @Test("retries once on a transient failure, then succeeds")
    func retriesTransient() async throws {
        let recorder = CallRecorder()

        let result = try await TranslationRetry.run(
            batches: [[TranslationSegment(id: "a", text: "x")]],
            modelTypeUsed: "m"
        ) { batch, _, _ in
            recorder.calls += 1
            if recorder.calls == 1 {
                throw PolylensError.networkFailure("dropped connection")
            }
            return TranslationBatchResult(
                translations: batch.map { TranslationOutput(id: $0.id, text: "y") },
                usage: TranslationUsage(inputTokens: 1, outputTokens: 1, totalTokens: 2),
                modelTypeUsed: "m"
            )
        }

        #expect(recorder.calls == 2)
        #expect(result.translations == [TranslationOutput(id: "a", text: "y")])
    }

    @Test("does not retry a non-transient error")
    func doesNotRetryNonTransient() async {
        let recorder = CallRecorder()

        await #expect(throws: PolylensError.invalidAPIKey) {
            _ = try await TranslationRetry.run(
                batches: [[TranslationSegment(id: "a", text: "x")]],
                modelTypeUsed: "m"
            ) { _, _, _ in
                recorder.calls += 1
                throw PolylensError.invalidAPIKey
            }
        }

        #expect(recorder.calls == 1)
    }

    @Test("does not retry an off-schema response (avoids double-billing the model)")
    func doesNotRetryMalformed() async {
        let recorder = CallRecorder()

        await #expect(throws: PolylensError.malformedStructuredOutput(provider: .openRouter)) {
            _ = try await TranslationRetry.run(
                batches: [[TranslationSegment(id: "a", text: "x")]],
                modelTypeUsed: "m"
            ) { _, _, _ in
                recorder.calls += 1
                throw PolylensError.malformedStructuredOutput(provider: .openRouter)
            }
        }

        #expect(recorder.calls == 1)
    }

    @Test("retries a rate-limited (429) request with backoff, then succeeds")
    func retriesRateLimited() async throws {
        let recorder = CallRecorder()

        let result = try await TranslationRetry.run(
            batches: [[TranslationSegment(id: "a", text: "x")]],
            modelTypeUsed: "m"
        ) { batch, _, _ in
            recorder.calls += 1
            if recorder.calls == 1 {
                throw PolylensError.rateLimited(provider: .openAI)
            }
            return TranslationBatchResult(
                translations: batch.map { TranslationOutput(id: $0.id, text: "y") },
                usage: TranslationUsage(inputTokens: 1, outputTokens: 1, totalTokens: 2),
                modelTypeUsed: "m"
            )
        }

        #expect(recorder.calls == 2)
        #expect(result.translations == [TranslationOutput(id: "a", text: "y")])
    }

    @Test("gives up with the rate-limit error after exhausting backoff retries")
    func exhaustsRateLimitRetries() async {
        let recorder = CallRecorder()

        await #expect(throws: PolylensError.rateLimited(provider: .groq)) {
            _ = try await TranslationRetry.run(
                batches: [[TranslationSegment(id: "a", text: "x")]],
                modelTypeUsed: "m"
            ) { _, _, _ in
                recorder.calls += 1
                throw PolylensError.rateLimited(provider: .groq)
            }
        }

        // Initial attempt + one retry per backoff step.
        #expect(recorder.calls == 1 + TranslationRetry.rateLimitBackoffNanos.count)
    }

    @Test("does not retry a hard quota exhaustion")
    func doesNotRetryQuota() async {
        let recorder = CallRecorder()

        await #expect(throws: PolylensError.quotaExceeded) {
            _ = try await TranslationRetry.run(
                batches: [[TranslationSegment(id: "a", text: "x")]],
                modelTypeUsed: "m"
            ) { _, _, _ in
                recorder.calls += 1
                throw PolylensError.quotaExceeded
            }
        }

        #expect(recorder.calls == 1)
    }

    @Test("clamps each attempt's HTTP timeout to the remaining time budget")
    func clampsRequestTimeoutToRemainingBudget() async throws {
        let clock = FakeClock()
        let recorder = CallRecorder()

        let result = try await TranslationRetry.run(
            batches: [[TranslationSegment(id: "a", text: "x")]],
            modelTypeUsed: "m",
            timeBudget: 70,
            now: { clock.value }
        ) { batch, _, requestTimeout in
            recorder.requestTimeouts.append(requestTimeout)
            if recorder.requestTimeouts.count == 1 {
                // A slow connection drop: 35 s of the budget are gone when the
                // transient retry starts, so it must not get the full 60 s.
                clock.value = 35
                throw PolylensError.networkFailure("dropped connection")
            }
            return successResult(for: batch)
        }

        #expect(recorder.requestTimeouts == [60, 35])
        #expect(result.translations.count == 1)
    }

    @Test("skips the transient retry and surfaces the original error once the budget is spent")
    func skipsRetryWhenBudgetSpent() async {
        let clock = FakeClock()
        let recorder = CallRecorder()

        await #expect(throws: PolylensError.networkFailure("dropped connection")) {
            _ = try await TranslationRetry.run(
                batches: [[TranslationSegment(id: "a", text: "x")]],
                modelTypeUsed: "m",
                timeBudget: 70,
                now: { clock.value }
            ) { _, _, _ in
                recorder.calls += 1
                // The first attempt itself consumes almost the whole budget, so
                // a retry would just be killed mid-flight and billed for nothing.
                clock.value = 68
                throw PolylensError.networkFailure("dropped connection")
            }
        }

        #expect(recorder.calls == 1)
    }

    @Test("returns the completed half as a partial result when the budget runs out mid-split")
    func returnsPartialWhenBudgetRunsOutMidSplit() async throws {
        let clock = FakeClock()
        let segments = [
            TranslationSegment(id: "a", text: "x"),
            TranslationSegment(id: "b", text: "y")
        ]

        let result = try await TranslationRetry.run(
            batches: [segments],
            modelTypeUsed: "m",
            timeBudget: 70,
            now: { clock.value }
        ) { batch, _, _ in
            if batch.count > 1 {
                throw PolylensError.requestTooLargeForProvider(provider: .groq)
            }
            // The left half succeeds but eats the rest of the budget; the right
            // half must be skipped and the left's result returned, not discarded.
            clock.value = 69
            #expect(batch.map(\.id) == ["a"])
            return successResult(for: batch)
        }

        #expect(result.translations.map(\.id) == ["a"])
    }

    @Test("surfaces the rate-limit error when backoff outlives the budget, without another billed attempt")
    func surfacesRateLimitWhenBudgetSpentDuringBackoff() async {
        let clock = FakeClock()
        let recorder = CallRecorder()

        await #expect(throws: PolylensError.rateLimited(provider: .groq)) {
            _ = try await TranslationRetry.run(
                batches: [[TranslationSegment(id: "a", text: "x")]],
                modelTypeUsed: "m",
                timeBudget: 70,
                now: { clock.value }
            ) { _, _, _ in
                recorder.calls += 1
                clock.value = 68
                throw PolylensError.rateLimited(provider: .groq)
            }
        }

        #expect(recorder.calls == 1)
    }

    @Test("indicatesQuotaExhausted separates hard quota/credit messages from rate limits")
    func detectsQuotaExhaustion() {
        #expect(TranslationRetry.indicatesQuotaExhausted(message: "You exceeded your current quota, please check your plan and billing details."))
        #expect(TranslationRetry.indicatesQuotaExhausted(message: "Your credit balance is too low to run this request."))
        #expect(TranslationRetry.indicatesQuotaExhausted(message: "insufficient_quota"))
        // A transient rate limit must NOT be read as quota exhaustion.
        #expect(!TranslationRetry.indicatesQuotaExhausted(message: "Rate limit reached for requests. Please try again in 1.2s."))
        #expect(!TranslationRetry.indicatesQuotaExhausted(message: "Too many requests"))
        // Groq's transient TPM 429 ends in an upgrade link to .../settings/billing;
        // the "billing" URL must not be read as hard quota exhaustion.
        #expect(!TranslationRetry.indicatesQuotaExhausted(message: "Rate limit reached for model `llama-3.3-70b-versatile` in organization `org_x` service tier `on_demand` on tokens per minute (TPM): Limit 6000, Used 5000, Requested 2000. Please try again in 8.5s. Need more tokens? Upgrade to Dev Tier today at https://console.groq.com/settings/billing"))
    }

    @Test("indicatesRequestTooLarge matches 413 and size phrases but not bare rate limits")
    func detectsTooLarge() {
        #expect(TranslationRetry.indicatesRequestTooLarge(statusCode: 413, message: ""))
        #expect(TranslationRetry.indicatesRequestTooLarge(statusCode: 400, message: "Request too large for model X"))
        #expect(TranslationRetry.indicatesRequestTooLarge(statusCode: 400, message: "context_length_exceeded"))
        // A cumulative rate limit mentions TPM but splitting wouldn't help, so it must not match.
        #expect(!TranslationRetry.indicatesRequestTooLarge(statusCode: 429, message: "Rate limit reached for model X on tokens per minute"))
    }
}
