"""Generation cost estimation for the cloud (DashScope) backend.

Pure, network-free helpers that turn an *input size* (characters for TTS, tokens for the
LLM judge) into a money estimate, and apply Readalong's small fixed markup. The tvOS
"Create" tab and the CLI both show a cost estimate **before** anything is spent; this is
the single source of truth for those numbers so the app, the CLI, and the docs agree.

Readalong's pricing policy (a core value): we never mark generation up to a profit
margin. The estimate is the *provider's* underlying production cost, plus a flat
``MARKUP_PCT`` (default 20%) on top — so a user pays just above what we pay the cloud,
and the surcharge is shown explicitly. Nothing runs on our servers; every character /
token is billed to the user's own DashScope key. These constants are the *provider's*
published rates and can change at any time — treat the result as an estimate, not a quote.

Pricing model (DashScope / Alibaba Cloud Model Studio, pay-as-you-go):
  * TTS  (``qwen3-tts-flash``) is billed per **input character**.
  * LLM  (``qwen-plus``, the judge) is billed per **input token** and per
    **output token**, at different rates.

Rates below are USD on the International (Singapore, ``ap-southeast-1``) endpoint. The
Chinese-mainland endpoint is cheaper; if a user is on that endpoint, override the
constants (they are plain module-level values, and :func:`estimate_book` /
:func:`estimate_llm_cost` accept explicit overrides).
"""

from __future__ import annotations

# --------------------------------------------------------------------------------------
# Provider per-unit rates (USD).  *** Confirm against the provider's live pricing page. ***
# https://www.alibabacloud.com/help/en/model-studio/model-pricing
# --------------------------------------------------------------------------------------

# TTS — qwen3-tts-flash, billed per INPUT CHARACTER.
#
# NEEDS CONFIRMATION: Alibaba's English model-pricing / qwen-tts docs did not list the
# TTS per-character rate at the time of writing; this figure is from secondary sources
# reporting ~$0.013 per 1,000 characters (= $0.13 per 10,000 characters). Verify on the
# provider's billing page for your region before relying on it for real spend.
TTS_USD_PER_1K_CHARS: float = 0.013  # qwen3-tts-flash — PLACEHOLDER, confirm with provider
TTS_USD_PER_CHAR: float = TTS_USD_PER_1K_CHARS / 1_000.0

# LLM judge — qwen-plus, billed per token, input and output priced separately.
#
# SOURCE: Alibaba Cloud Model Studio "Model pricing" page, International (Singapore)
# endpoint, non-thinking mode: input $0.40 / 1M tokens, output $1.20 / 1M tokens (USD).
# https://www.alibabacloud.com/help/en/model-studio/model-pricing  (verified)
LLM_USD_PER_1M_INPUT_TOKENS: float = 0.40   # qwen-plus input  (International endpoint)
LLM_USD_PER_1M_OUTPUT_TOKENS: float = 1.20  # qwen-plus output (International endpoint)
LLM_USD_PER_INPUT_TOKEN: float = LLM_USD_PER_1M_INPUT_TOKENS / 1_000_000.0
LLM_USD_PER_OUTPUT_TOKEN: float = LLM_USD_PER_1M_OUTPUT_TOKENS / 1_000_000.0

# Readalong's flat surcharge on top of the underlying provider cost (a core value: just
# above cost, shown explicitly). 0.20 == +20%.
MARKUP_PCT: float = 0.20

# Heuristic for turning a chunk of book text into the LLM judge's token footprint, used
# only by :func:`estimate_book` so a single ``text`` string yields a full estimate. The
# judge reads the whole text (input) and emits cleaned, chunked, delivery-tagged prose
# of roughly similar length (output), so we approximate both from character count.
#
# ~4 characters per token is the usual English rule of thumb for Qwen/GPT-class BPE
# tokenizers. The judge's output is a touch shorter than its input (it strips page
# furniture), so we scale output down slightly. Both are deliberately rough — the LLM
# cost is a small fraction of the TTS cost for a book, so the estimate is dominated by
# the (exact) character-based TTS figure.
CHARS_PER_TOKEN: float = 4.0
LLM_OUTPUT_TO_INPUT_RATIO: float = 0.85


def estimate_tts_cost(num_chars: int, *, usd_per_char: float = TTS_USD_PER_CHAR) -> float:
    """Underlying TTS production cost (USD) for ``num_chars`` input characters.

    This is the provider's cost *before* markup. ``num_chars`` should be the number of
    characters actually sent to TTS (after cleaning), which is what DashScope bills on.
    Negative inputs are clamped to zero so a caller never gets a negative estimate.
    """
    return max(0, int(num_chars)) * usd_per_char


def estimate_llm_cost(
    num_input_tokens: int,
    num_output_tokens: int,
    *,
    usd_per_input_token: float = LLM_USD_PER_INPUT_TOKEN,
    usd_per_output_token: float = LLM_USD_PER_OUTPUT_TOKEN,
) -> float:
    """Underlying LLM-judge production cost (USD), before markup.

    Input and output tokens are priced separately (output is dearer). Negative counts are
    clamped to zero.
    """
    inp = max(0, int(num_input_tokens)) * usd_per_input_token
    out = max(0, int(num_output_tokens)) * usd_per_output_token
    return inp + out


def with_markup(cost: float, pct: float = MARKUP_PCT) -> float:
    """Add Readalong's flat surcharge to an underlying provider ``cost``.

    ``with_markup(1.00)`` -> ``1.20`` at the default 20%. ``pct`` is a fraction
    (``0.20`` == 20%); pass ``0`` for no markup. Negative ``pct`` is treated as no markup
    so the result never dips below cost.
    """
    return cost * (1.0 + max(0.0, pct))


def estimate_tokens_from_chars(num_chars: int, *, chars_per_token: float = CHARS_PER_TOKEN) -> int:
    """Approximate a token count from a character count (English BPE rule of thumb)."""
    if chars_per_token <= 0:
        raise ValueError("chars_per_token must be positive")
    return int(max(0, int(num_chars)) / chars_per_token)


def estimate_book(
    text: str,
    *,
    markup_pct: float = MARKUP_PCT,
    chars_per_token: float = CHARS_PER_TOKEN,
    output_to_input_ratio: float = LLM_OUTPUT_TO_INPUT_RATIO,
) -> dict:
    """Estimate the full generation cost of a book from its raw ``text``.

    Returns a dict with the pieces the UI/CLI display:

        {
          "chars":              <int>   # characters in `text` (the TTS billing basis)
          "est_tts":            <float> # underlying TTS cost, USD
          "est_llm":            <float> # underlying LLM-judge cost, USD
          "subtotal":           <float> # est_tts + est_llm (provider cost, no markup)
          "total_with_markup":  <float> # subtotal * (1 + markup_pct) -> what the user pays
        }

    The TTS figure uses the exact character count (TTS dominates a book's cost and is the
    precise number). The LLM figure is an approximation: the judge reads roughly the whole
    text once (input) and emits cleaned prose of similar length (output), both estimated
    from character count via ``chars_per_token``. All values are USD and *estimates* — the
    provider's live per-unit rates can change.
    """
    chars = len(text or "")
    est_tts = estimate_tts_cost(chars)

    input_tokens = estimate_tokens_from_chars(chars, chars_per_token=chars_per_token)
    output_tokens = int(input_tokens * max(0.0, output_to_input_ratio))
    est_llm = estimate_llm_cost(input_tokens, output_tokens)

    subtotal = est_tts + est_llm
    return {
        "chars": chars,
        "est_tts": est_tts,
        "est_llm": est_llm,
        "subtotal": subtotal,
        "total_with_markup": with_markup(subtotal, markup_pct),
    }
