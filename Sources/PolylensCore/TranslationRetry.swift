import Foundation

/// Shared resilience layer that wraps a client's per-batch translate call:
/// splits a batch and retries the halves when the provider rejects it as too
/// large, backs off `max_tokens` when even a single segment won't fit, and
/// retries once on transient failures. Keeps the four clients' `translate(...)`
/// loops identical and is unit-tested in isolation.
public enum TranslationRetry {
    /// Successively smaller `max_tokens` to try when a single, un-splittable
    /// segment is still rejected as too large — the default (floored) reservation
    /// itself exceeds the model/tier's per-request budget (notably Groq, which
    /// counts requested `max_tokens` against its per-minute limit).
    static let maxTokensBackoffSteps = [4096, 2048, 1024, 512]

    /// Delays before each retry of a rate-limited (429) request. An immediate
    /// retry would just trip the same limit, so back off briefly; the limit
    /// usually clears within a second or two (the common case here is the burst
    /// right after the extension reloads). The overall time budget (below)
    /// guarantees the worst case stays under the JS native-message timeout
    /// even if the final attempt is slow.
    static let rateLimitBackoffNanos: [UInt64] = [600_000_000, 1_500_000_000]

    /// Don't bother starting a provider request with less remaining budget than
    /// this — it would almost certainly be killed mid-flight, paying input
    /// tokens for nothing.
    static let minimumUsefulRequestTime: TimeInterval = 5

    /// Wall-clock budget for one `run` call. Retries, backoff sleeps, and
    /// sequential split halves can otherwise stack several ≤60 s provider calls
    /// inside one native message; the JS side gives up at 75 s and discards the
    /// (billed) result, so every attempt must fit inside this budget. Each
    /// attempt's HTTP timeout is clamped to the time remaining, and once the
    /// budget is spent `run` returns whatever was already translated (partial
    /// application + later scroll passes pick up the rest) or, with nothing to
    /// show, the error that exhausted it.
    struct Deadline {
        let expiry: TimeInterval
        let now: () -> TimeInterval

        var remaining: TimeInterval { expiry - now() }
    }

    /// Internal signal that the time budget ran out before another attempt
    /// could be started. Never escapes `run`: it is unwrapped into either a
    /// partial result or `underlying`.
    private struct BudgetExhausted: Error {
        let underlying: PolylensError?
    }

    /// Errors worth a single immediate retry because they're commonly transient
    /// and the failed attempt usually costs nothing: a dropped connection
    /// mid-request or a 5xx/abort from the provider.
    ///
    /// `malformedStructuredOutput` is deliberately *excluded*: the model ran and
    /// was billed, so retrying doubles the token cost. With partial application a
    /// malformed result means zero usable segments came back, which tends to be a
    /// model that won't honor the schema rather than a one-off — so we fail fast
    /// and let the natural scroll re-translation try again later.
    static func isTransient(_ error: PolylensError) -> Bool {
        switch error {
        case .networkFailure:
            return true
        case let .providerError(_, statusCode, _):
            return [408, 409, 425, 500, 502, 503, 504].contains(statusCode)
        case let .openAIError(statusCode, _):
            return [408, 409, 425, 500, 502, 503, 504].contains(statusCode)
        default:
            return false
        }
    }

    static func isRequestTooLarge(_ error: PolylensError) -> Bool {
        if case .requestTooLargeForProvider = error { return true }
        return false
    }

    static func isRateLimited(_ error: PolylensError) -> Bool {
        if case .rateLimited = error { return true }
        return false
    }

    /// Whether a 429 is a hard credit/quota exhaustion (don't retry — it won't
    /// clear) rather than a transient rate limit. Decided from the provider's
    /// message: rate-limit 429s say "rate limit"/"try again in…", whereas quota
    /// exhaustion names the quota/credit/billing explicitly. Ambiguous 429s are
    /// treated as rate limits so a brief spike isn't surfaced as a fatal,
    /// misleading "usage limit reached".
    ///
    /// Match the quota/credit phrases *specifically*, never a bare "billing":
    /// Groq's transient TPM/RPM 429 carries an upgrade upsell ending in the URL
    /// `https://console.groq.com/settings/billing`, so a bare `contains("billing")`
    /// read that link as hard quota exhaustion and surfaced a brief, retryable
    /// rate-limit spike as the fatal "usage limit reached" — the user saw it fail,
    /// then succeed on the next attempt once the per-minute window cleared.
    /// OpenAI's real quota message ("…please check your plan and billing details")
    /// is already covered by the explicit phrases below, so the bare match was
    /// redundant as well as wrong.
    public static func indicatesQuotaExhausted(message: String) -> Bool {
        let m = message.lowercased()
        return m.contains("insufficient_quota")
            || m.contains("exceeded your current quota")
            || m.contains("check your plan and billing")
            || m.contains("out of credits")
            || m.contains("credit balance")
            || m.contains("insufficient funds")
            || m.contains("insufficient_credits")
    }

    /// Whether the provider rejected the request as too large for the model/tier
    /// (so the right response is to split / shrink, not to retry it verbatim).
    /// Groq counts requested `max_tokens` against its per-minute budget, so even
    /// a modest chunk can trip this on a low tier. Note we key on "request too
    /// large" specifically, not a bare "tokens per minute" — the latter also
    /// appears in cumulative rate-limit messages where splitting wouldn't help.
    public static func indicatesRequestTooLarge(statusCode: Int, message: String) -> Bool {
        if statusCode == 413 { return true }
        let m = message.lowercased()
        return m.contains("request too large")
            || m.contains("too large for model")
            || m.contains("context length")
            || m.contains("maximum context")
            || m.contains("context_length_exceeded")
            || m.contains("reduce the length")
    }

    /// Runs each batch through `perform`, aggregating outputs and usage. `perform`
    /// receives an optional `max_tokens` override (nil = the client's default,
    /// scaled to the input) and the HTTP timeout to set on the request (the
    /// per-request cap clamped to the remaining time budget); too-large
    /// rejections split the batch, then back off `max_tokens` for a lone
    /// segment; transient failures get one retry. When the time budget runs out
    /// mid-run, any translations already collected are returned as a partial
    /// result rather than discarded.
    public static func run(
        batches: [[TranslationSegment]],
        modelTypeUsed: String?,
        timeBudget: TimeInterval = AppConstants.translationBatchTimeBudget,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        perform: (_ segments: [TranslationSegment], _ maxOutputTokens: Int?, _ requestTimeout: TimeInterval) async throws -> TranslationBatchResult
    ) async throws -> TranslationBatchResult {
        let deadline = Deadline(expiry: now() + timeBudget, now: now)
        var outputs: [TranslationOutput] = []
        var usage = TranslationUsage(inputTokens: 0, outputTokens: 0, totalTokens: 0)

        do {
            for batch in batches {
                let result = try await runOne(batch, deadline: deadline, perform: perform)
                outputs.append(contentsOf: result.translations)
                usage = usage.adding(result.usage)
            }
        } catch let exhausted as BudgetExhausted {
            // Partial beats discarding work the provider already billed: the
            // content script applies translations by id and re-requests the
            // missing segments on a later pass. With nothing usable, surface
            // the error that ate the budget.
            if outputs.isEmpty {
                throw exhausted.underlying
                    ?? PolylensError.networkFailure("The provider did not finish translating in time.")
            }
        }

        return TranslationBatchResult(translations: outputs, usage: usage, modelTypeUsed: modelTypeUsed)
    }

    private static func runOne(
        _ batch: [TranslationSegment],
        deadline: Deadline,
        perform: (_ segments: [TranslationSegment], _ maxOutputTokens: Int?, _ requestTimeout: TimeInterval) async throws -> TranslationBatchResult
    ) async throws -> TranslationBatchResult {
        do {
            return try await attempt(batch, maxOutputTokens: nil, deadline: deadline, perform: perform)
        } catch let error as PolylensError where isRequestTooLarge(error) {
            if batch.count > 1 {
                // Halve the batch and translate each side; a smaller request also
                // carries a smaller scaled max_tokens, so this shrinks both axes.
                let mid = batch.count / 2
                let left = try await runOne(Array(batch[..<mid]), deadline: deadline, perform: perform)
                do {
                    let right = try await runOne(Array(batch[mid...]), deadline: deadline, perform: perform)
                    return TranslationBatchResult(
                        translations: left.translations + right.translations,
                        usage: left.usage.adding(right.usage),
                        modelTypeUsed: left.modelTypeUsed ?? right.modelTypeUsed
                    )
                } catch let exhausted as BudgetExhausted {
                    // Keep the completed left half; the caller's next deadline
                    // check stops the run, so the exhaustion isn't lost.
                    if left.translations.isEmpty {
                        throw exhausted
                    }
                    return left
                }
            }

            // A single segment can't be split further. The default (floored)
            // max_tokens reservation itself is over the model/tier budget, so try
            // progressively smaller reservations before giving up.
            for reduced in maxTokensBackoffSteps {
                do {
                    return try await attempt(batch, maxOutputTokens: reduced, deadline: deadline, perform: perform)
                } catch let inner as PolylensError where isRequestTooLarge(inner) {
                    continue
                }
            }
            throw error
        }
    }

    private static func attempt(
        _ batch: [TranslationSegment],
        maxOutputTokens: Int?,
        deadline: Deadline,
        perform: (_ segments: [TranslationSegment], _ maxOutputTokens: Int?, _ requestTimeout: TimeInterval) async throws -> TranslationBatchResult
    ) async throws -> TranslationBatchResult {
        do {
            return try await performWithinDeadline(batch, maxOutputTokens: maxOutputTokens, deadline: deadline, replacing: nil, perform: perform)
        } catch let error as PolylensError where isRateLimited(error) {
            for delay in rateLimitBackoffNanos {
                try? await Task.sleep(nanoseconds: delay)
                do {
                    return try await performWithinDeadline(batch, maxOutputTokens: maxOutputTokens, deadline: deadline, replacing: error, perform: perform)
                } catch let retryError as PolylensError where isRateLimited(retryError) {
                    continue
                }
            }
            throw error
        } catch let error as PolylensError where isTransient(error) {
            return try await performWithinDeadline(batch, maxOutputTokens: maxOutputTokens, deadline: deadline, replacing: error, perform: perform)
        }
    }

    /// Starts one provider attempt only if enough budget remains to be worth
    /// it, clamping the request's HTTP timeout to the remainder so an in-budget
    /// attempt can finish but can't overrun. `replacing` is the error this
    /// attempt is retrying — it's what `run` surfaces if the budget is spent
    /// and nothing was translated, since "rate limited" beats a generic
    /// timeout message.
    private static func performWithinDeadline(
        _ batch: [TranslationSegment],
        maxOutputTokens: Int?,
        deadline: Deadline,
        replacing underlying: PolylensError?,
        perform: (_ segments: [TranslationSegment], _ maxOutputTokens: Int?, _ requestTimeout: TimeInterval) async throws -> TranslationBatchResult
    ) async throws -> TranslationBatchResult {
        let remaining = deadline.remaining
        guard remaining >= minimumUsefulRequestTime else {
            throw BudgetExhausted(underlying: underlying)
        }
        return try await perform(batch, maxOutputTokens, min(AppConstants.translationRequestTimeout, remaining))
    }
}
