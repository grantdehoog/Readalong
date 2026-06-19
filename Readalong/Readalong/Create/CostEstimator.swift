import Foundation

/// Generation cost estimation for the DashScope cloud backend.
///
/// A direct Swift port of `src/readalong/pricing.py` so the tvOS Create tab, the CLI, and the
/// docs all quote the *same* numbers. Pure and network-free: it turns an input size
/// (characters for TTS, tokens for the LLM judge) into a money estimate and applies
/// Readalong's flat markup.
///
/// Pricing policy (a core value, mirrored from pricing.py): generation is never marked up to
/// a profit margin — the estimate is the *provider's* underlying cost plus a flat
/// `markupPct` (default 20%), shown explicitly. Every character/token is billed to the user's
/// own DashScope key; nothing runs on Readalong's servers.
///
/// All rate constants live here, clearly labelled, and match pricing.py. Treat results as
/// estimates, not quotes — the provider's live per-unit rates can change.
enum CostEstimator {

    // MARK: - Provider per-unit rates (USD) — confirm against the live pricing page
    // https://www.alibabacloud.com/help/en/model-studio/model-pricing

    /// TTS — `qwen3-tts-flash`, billed per INPUT CHARACTER.
    ///
    /// NEEDS CONFIRMATION (mirrors pricing.py's note): Alibaba's English model-pricing page did
    /// not list the TTS per-character rate at the time of writing; this figure is from secondary
    /// sources reporting ~$0.013 per 1,000 characters. Verify on the provider's billing page for
    /// your region before relying on it for real spend.
    static let ttsUSDPer1KChars: Double = 0.013   // PLACEHOLDER — confirm with provider
    static var ttsUSDPerChar: Double { ttsUSDPer1KChars / 1_000.0 }

    /// LLM judge — `qwen-plus`, billed per token, input and output priced separately.
    /// SOURCE: Alibaba Cloud Model Studio pricing, International (Singapore) endpoint,
    /// non-thinking mode: input $0.40 / 1M tokens, output $1.20 / 1M tokens (verified in pricing.py).
    static let llmUSDPer1MInputTokens: Double = 0.40
    static let llmUSDPer1MOutputTokens: Double = 1.20
    static var llmUSDPerInputToken: Double { llmUSDPer1MInputTokens / 1_000_000.0 }
    static var llmUSDPerOutputToken: Double { llmUSDPer1MOutputTokens / 1_000_000.0 }

    /// Readalong's flat surcharge over provider cost (shown explicitly). 0.20 == +20%.
    static let markupPct: Double = 0.20

    /// Styled synthesis runs on the instruct model (`qwen3-tts-instruct-flash`), which bills more
    /// per character than the flash model. We don't have a confirmed exact rate, so the UI quotes a
    /// conservative +20% over the flash per-character cost for a style preview. 0.20 == +20%.
    /// PLACEHOLDER multiplier — confirm the instruct model's per-character rate with the provider.
    static let instructUpchargePct: Double = 0.20

    /// Heuristics for turning book text into the LLM judge's token footprint (used by
    /// `estimateBook`). ~4 chars/token is the English BPE rule of thumb; the judge's output is a
    /// touch shorter than its input, hence the ratio < 1. Both are deliberately rough — the LLM
    /// cost is a small fraction of TTS for a book, so the estimate is dominated by the exact
    /// character-based TTS figure.
    static let charsPerToken: Double = 4.0
    static let llmOutputToInputRatio: Double = 0.85

    // MARK: - Core estimators (mirror pricing.py functions)

    /// Underlying TTS production cost (USD) for `numChars` input characters, before markup.
    /// Negative inputs clamp to zero.
    static func estimateTTSCost(numChars: Int, usdPerChar: Double = ttsUSDPerChar) -> Double {
        Double(max(0, numChars)) * usdPerChar
    }

    /// Whether a synthesis `model` id is the instruct model (`qwen3-tts-instruct-flash`), which bills
    /// a bit more per character. A nil model (the default flash path) is NOT instruct. Used so a
    /// per-chapter / whole-book estimate reflects the chosen narrator's model. `@MainActor` because it
    /// reads `DashScopeClient`'s actor-isolated model constant (not hardcoded); every caller (the
    /// generator's main-actor cost update + the SwiftUI cost labels) is already on the main actor.
    @MainActor
    static func isInstructModel(_ model: String?) -> Bool {
        model == DashScopeClient.instructTTSModel
    }

    /// Underlying TTS production cost (USD), before markup, for a synth done on a specific `model`.
    /// The instruct model (`qwen3-tts-instruct-flash`) applies the `instructUpchargePct` over the flash
    /// per-character cost; every other model (flash, cloned `qwen3-tts-vc-*`) bills the plain rate. So a
    /// book narrated by an instruct voice (the Kai preset, or a designed/styled voice) estimates a touch
    /// higher than the same book on a plain flash preset or a cloned voice. nil → plain flash rate. `@MainActor` only
    /// because it consults `isInstructModel` (the model constant lives on the main-actor client).
    @MainActor
    static func estimateTTSCost(numChars: Int, model: String?) -> Double {
        let base = estimateTTSCost(numChars: numChars)
        return isInstructModel(model) ? base * (1.0 + max(0.0, instructUpchargePct)) : base
    }

    /// Underlying LLM-judge production cost (USD), before markup. Input/output priced separately.
    static func estimateLLMCost(inputTokens: Int, outputTokens: Int,
                                usdPerInputToken: Double = llmUSDPerInputToken,
                                usdPerOutputToken: Double = llmUSDPerOutputToken) -> Double {
        let inp = Double(max(0, inputTokens)) * usdPerInputToken
        let out = Double(max(0, outputTokens)) * usdPerOutputToken
        return inp + out
    }

    /// Add Readalong's flat surcharge to a provider `cost`. `withMarkup(1.0)` -> `1.20` at 20%.
    /// A negative `pct` is treated as no markup so the result never dips below cost.
    static func withMarkup(_ cost: Double, pct: Double = markupPct) -> Double {
        cost * (1.0 + max(0.0, pct))
    }

    /// Approximate a token count from a character count (English BPE rule of thumb).
    static func estimateTokens(fromChars numChars: Int, charsPerToken: Double = charsPerToken) -> Int {
        guard charsPerToken > 0 else { return 0 }
        return Int(Double(max(0, numChars)) / charsPerToken)
    }

    /// Full breakdown for a chunk of book text (matches pricing.py `estimate_book`). Phase B uses
    /// this for the whole-book estimate; Phase A uses `ttsEstimateString` for per-synth costs.
    struct BookEstimate {
        let chars: Int
        let estTTS: Double
        let estLLM: Double
        let subtotal: Double
        let totalWithMarkup: Double
    }

    static func estimateBook(text: String, markupPct: Double = markupPct) -> BookEstimate {
        let chars = text.count
        let estTTS = estimateTTSCost(numChars: chars)
        let inputTokens = estimateTokens(fromChars: chars)
        let outputTokens = Int(Double(inputTokens) * max(0.0, llmOutputToInputRatio))
        let estLLM = estimateLLMCost(inputTokens: inputTokens, outputTokens: outputTokens)
        let subtotal = estTTS + estLLM
        return BookEstimate(chars: chars, estTTS: estTTS, estLLM: estLLM,
                            subtotal: subtotal, totalWithMarkup: withMarkup(subtotal, pct: markupPct))
    }

    // MARK: - Formatting helpers for the UI

    /// Format a USD amount for display. Tiny amounts (< $0.01, common for a one-line test synth)
    /// show more precision so the cost never reads as a misleading "$0.00".
    static func formatUSD(_ amount: Double) -> String {
        let a = max(0, amount)
        if a > 0 && a < 0.01 { return String(format: "$%.4f", a) }
        return String(format: "$%.2f", a)
    }

    /// A friendly cost string for a TTS-only action (a test synth of `numChars` characters),
    /// markup included: e.g. "≈ $0.0003 (incl. 20%)". This is what the Voice Lab shows next to
    /// each spending action.
    ///
    /// `model` lets a caller quote the figure for a specific narrator's model: the instruct model
    /// applies its per-character upcharge before the standard markup, so an instruct-preset chapter
    /// reads a touch higher than a flash-model one. nil (the default) keeps the plain flash rate.
    /// `@MainActor` because the model-aware estimate consults the main-actor client's model constant;
    /// the callers (the chapter rows + summary cards) are SwiftUI views, already on the main actor.
    @MainActor
    static func ttsEstimateString(numChars: Int, model: String? = nil) -> String {
        let withMarkupCost = withMarkup(estimateTTSCost(numChars: numChars, model: model))
        let pct = Int((markupPct * 100).rounded())
        return "≈ \(formatUSD(withMarkupCost)) (incl. \(pct)%)"
    }

    /// Cost string for a STYLED (instruct-model) TTS action — like `ttsEstimateString` but with the
    /// instruct model's per-character upcharge applied before the standard markup. Shown next to the
    /// "hear a test line" preview in the Design-a-voice flow, where synth uses the instruct model.
    static func styledTTSEstimateString(numChars: Int) -> String {
        let instructCost = estimateTTSCost(numChars: numChars) * (1.0 + max(0.0, instructUpchargePct))
        let withMarkupCost = withMarkup(instructCost)
        let pct = Int((markupPct * 100).rounded())
        return "≈ \(formatUSD(withMarkupCost)) (incl. \(pct)%)"
    }
}
