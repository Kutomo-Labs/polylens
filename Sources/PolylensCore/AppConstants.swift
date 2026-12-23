import Foundation

public enum AppConstants {
    public static let appGroupIdentifier = "group.com.kutomo.polylens"
    // Must match the Safari extension targets' PRODUCT_BUNDLE_IDENTIFIER; the
    // macOS app uses it with SFSafariExtensionManager/SFSafariApplication.
    public static let extensionBundleIdentifier = "com.kutomo.polylens.Extension"
    public static let keychainAccessGroup = "com.kutomo.polylens"
    public static let keychainService = "com.kutomo.polylens.translation"
    public static let openAIKeychainAccount = "openai-api-key"
    public static let geminiKeychainAccount = "gemini-api-key"
    public static let openRouterKeychainAccount = "openrouter-api-key"
    public static let groqKeychainAccount = "groq-api-key"
    // Holds the ChatGPT sign-in (JSON), not an API key. Never synchronized.
    public static let chatGPTKeychainAccount = "chatgpt-session"
    public static let defaultOpenAIModel = "gpt-5.4-mini"
    public static let defaultGeminiModel = "gemini-3-flash-preview"
    // Placeholder/example only for the Add-model flow; not auto-seeded.
    // OpenRouter ids are `vendor/model`; this routes an OpenAI model that
    // supports strict JSON-schema output.
    public static let defaultOpenRouterModel = "openai/gpt-5.4-mini"
    // Placeholder/example only for the Add-model flow; not auto-seeded.
    // gpt-oss is one of the Groq models that fully honors JSON-schema output.
    public static let defaultGroqModel = "openai/gpt-oss-20b"
    // Fastest of the plan models tried in December 2026 (2.4 s for a first
    // chunk, against 3.8 s for gpt-6.3-astra).
    public static let defaultChatGPTModel = "gpt-6-luna"
    /// Where users see and limit what Polylens uses of their ChatGPT plan.
    public static let chatGPTUsageURL = URL(string: "https://chatgpt.com/settings/usage")!
    // Cumulative input+output tokens per page session. Sized as a runaway
    // circuit breaker (whole-page re-translation, SPA mutation loops), not a
    // per-article cap: ~50k covers ~12k–15k source words, so legitimate
    // longform articles translate fully while genuine leakage still trips it.
    public static let defaultSessionTokenLimit = 50_000
    // "No limit" is stored as a number no page can reach rather than 0 or nil,
    // so every reader — including an older build receiving it through iCloud —
    // keeps working with a plain `total >= limit` comparison.
    public static let unlimitedSessionTokenLimit = 1_000_000_000

    // Providers hidden from new setup (key entry + add-model picker) while
    // their clients, Keychain accounts, and dispatch paths stay fully live.
    // Users who already configured a hidden provider (key present or saved
    // models) are grandfathered: it keeps appearing for them and keeps
    // translating. Empty the set to relaunch a provider in a later release.
    // OpenRouter is parked here because its model variance caused more
    // structured-output failures than user benefit (June 2026).
    // ChatGPT is macOS-only for now: its sign-in returns to 127.0.0.1, which is
    // untested on iOS.
    #if os(iOS)
    public static let providersHiddenFromSetup: Set<TranslationProvider> = [.openRouter, .chatGPT]
    #else
    public static let providersHiddenFromSetup: Set<TranslationProvider> = [.openRouter]
    #endif

    // Per-request HTTP timeout for a single provider translate call. content.js
    // pre-chunks to the TranslationBatcher limits (25 segments / 64 KiB) so one
    // translateBatch maps to exactly one HTTP request — keep this coordinated
    // with NATIVE_MESSAGE_TIMEOUT_MS in background.js, which must exceed it plus
    // native/IPC overhead.
    public static let translationRequestTimeout: TimeInterval = 60

    // Total wall-clock budget for the native side of one translateBatch. The
    // JS side gives up at NATIVE_MESSAGE_TIMEOUT_MS (75 s) and *discards*
    // whatever the native call eventually returns — billed but unusable, and
    // the dropped segments get re-requested (billed again) on a later pass.
    // TranslationRetry's retries, backoff sleeps, and sequential split halves
    // must therefore all land inside this budget: each attempt's HTTP timeout
    // is clamped to the remaining budget, and follow-up attempts are skipped
    // once it runs out (returning any partial result instead). Keep this below
    // the JS timeout minus IPC overhead, and at or above
    // translationRequestTimeout so a single full-length request still fits.
    public static let translationBatchTimeBudget: TimeInterval = 70

    // Output-token reservation per translate request, scaled to the chunk's input
    // size (see TranslationPrompt.recommendedMaxOutputTokens) and clamped to this
    // range. OpenRouter reserves the model's *full* max output and gates it on the
    // account's credit balance when max_tokens is unset, so an explicit,
    // right-sized cap keeps low-balance accounts working and bounds per-request
    // cost. Groq additionally applies a lower provider-specific preflight cap so
    // its requested prompt+max_tokens reservation stays within model TPM limits.
    // A genuine overflow surfaces as PolylensError.responseTruncated.
    //
    // The floor is deliberately generous: reasoning/thinking tokens (the default
    // gpt-5.4-mini and gemini-3-flash are reasoning models) count against this
    // budget, so a tiny floor would let reasoning consume the whole allowance and
    // truncate the actual translation on small chunks.
    public static let translationMaxOutputTokensFloor = 8_192
    public static let translationMaxOutputTokensCeiling = 32_768
}
