"""Network-free tests for the generation cost estimator (``readalong.pricing``).

Pure arithmetic — no HTTP, no provider calls. These pin the cost-estimate contract the
tvOS "Create" tab and the CLI rely on (estimate + explicit 20% markup), and guard against
silent drift in the per-unit rate constants.
"""

from __future__ import annotations

import math

import pytest

from readalong import pricing
from readalong.pricing import (
    LLM_USD_PER_INPUT_TOKEN,
    LLM_USD_PER_OUTPUT_TOKEN,
    MARKUP_PCT,
    TTS_USD_PER_CHAR,
    estimate_book,
    estimate_llm_cost,
    estimate_tokens_from_chars,
    estimate_tts_cost,
    with_markup,
)


def _close(a: float, b: float, rel: float = 1e-9) -> bool:
    return math.isclose(a, b, rel_tol=rel, abs_tol=1e-12)


# --- TTS ---------------------------------------------------------------------------


def test_estimate_tts_cost_basic() -> None:
    # 10,000 chars at the per-char rate equals 10 * the per-1k-char rate.
    assert _close(estimate_tts_cost(10_000), 10_000 * TTS_USD_PER_CHAR)
    assert _close(estimate_tts_cost(10_000), pricing.TTS_USD_PER_1K_CHARS * 10)


def test_estimate_tts_cost_zero_and_negative_clamped() -> None:
    assert estimate_tts_cost(0) == 0.0
    assert estimate_tts_cost(-500) == 0.0  # never negative


def test_estimate_tts_cost_scales_linearly() -> None:
    assert _close(estimate_tts_cost(600), 600 * TTS_USD_PER_CHAR)
    assert _close(estimate_tts_cost(2 * 600), 2 * estimate_tts_cost(600))


def test_estimate_tts_cost_override_rate() -> None:
    assert _close(estimate_tts_cost(1_000, usd_per_char=0.001), 1.0)


# --- LLM ---------------------------------------------------------------------------


def test_estimate_llm_cost_input_and_output_priced_separately() -> None:
    cost = estimate_llm_cost(1_000_000, 1_000_000)
    expected = 1_000_000 * LLM_USD_PER_INPUT_TOKEN + 1_000_000 * LLM_USD_PER_OUTPUT_TOKEN
    assert _close(cost, expected)
    # Output is dearer than input, so output-heavy costs more than input-heavy.
    assert estimate_llm_cost(0, 1000) > estimate_llm_cost(1000, 0)


def test_estimate_llm_cost_zero_and_negative_clamped() -> None:
    assert estimate_llm_cost(0, 0) == 0.0
    assert estimate_llm_cost(-10, -10) == 0.0


def test_estimate_llm_cost_matches_published_per_million_rates() -> None:
    # Guard the headline constants: qwen-plus International endpoint.
    assert _close(LLM_USD_PER_INPUT_TOKEN * 1_000_000, pricing.LLM_USD_PER_1M_INPUT_TOKENS)
    assert _close(LLM_USD_PER_OUTPUT_TOKEN * 1_000_000, pricing.LLM_USD_PER_1M_OUTPUT_TOKENS)
    assert pricing.LLM_USD_PER_1M_INPUT_TOKENS == 0.40
    assert pricing.LLM_USD_PER_1M_OUTPUT_TOKENS == 1.20


# --- markup ------------------------------------------------------------------------


def test_with_markup_default_is_20_percent() -> None:
    assert MARKUP_PCT == 0.20
    assert _close(with_markup(1.00), 1.20)
    assert _close(with_markup(50.0), 60.0)


def test_with_markup_custom_and_zero() -> None:
    assert _close(with_markup(100.0, 0.10), 110.0)
    assert _close(with_markup(100.0, 0.0), 100.0)
    # Negative pct is floored to no-markup; result never dips below cost.
    assert _close(with_markup(100.0, -0.5), 100.0)


# --- token heuristic ---------------------------------------------------------------


def test_estimate_tokens_from_chars() -> None:
    assert estimate_tokens_from_chars(4_000) == 1_000  # 4 chars/token default
    assert estimate_tokens_from_chars(0) == 0


def test_estimate_tokens_from_chars_rejects_bad_divisor() -> None:
    with pytest.raises(ValueError):
        estimate_tokens_from_chars(100, chars_per_token=0)


# --- estimate_book (the convenience the UI/CLI call) -------------------------------


def test_estimate_book_shape_and_keys() -> None:
    est = estimate_book("x" * 1_000)
    assert set(est) == {"chars", "est_tts", "est_llm", "subtotal", "total_with_markup"}
    assert est["chars"] == 1_000
    assert est["subtotal"] == est["est_tts"] + est["est_llm"]
    assert _close(est["total_with_markup"], est["subtotal"] * (1 + MARKUP_PCT))


def test_estimate_book_empty_text_is_all_zero() -> None:
    est = estimate_book("")
    assert est == {
        "chars": 0,
        "est_tts": 0.0,
        "est_llm": 0.0,
        "subtotal": 0.0,
        "total_with_markup": 0.0,
    }


def test_estimate_book_total_is_above_cost() -> None:
    est = estimate_book("Some book text. " * 500)
    assert est["total_with_markup"] > est["subtotal"] > 0  # markup puts it just above cost


def test_estimate_book_tts_dominates_for_a_long_book() -> None:
    # For book-length input the (exact) TTS character cost should dominate the (approx) LLM cost.
    est = estimate_book("word " * 60_000)  # ~300k chars, a typical novel
    assert est["est_tts"] > est["est_llm"]


def test_estimate_book_worked_example_300k_chars() -> None:
    # Documented worked example: a ~300,000-character book.
    chars = 300_000
    est = estimate_book("a" * chars)
    assert est["chars"] == chars
    # TTS piece is exact: 300k * per-char rate.
    assert _close(est["est_tts"], chars * TTS_USD_PER_CHAR)
    # Total equals subtotal plus 20%.
    assert _close(est["total_with_markup"], est["subtotal"] * 1.20)
    # Sanity: with the placeholder TTS rate ($0.013/1k), TTS alone is ~$3.90.
    assert _close(est["est_tts"], 3.90)


def test_markup_pct_argument_threads_through_estimate_book() -> None:
    base = estimate_book("hello world " * 100, markup_pct=0.0)
    assert _close(base["total_with_markup"], base["subtotal"])
    marked = estimate_book("hello world " * 100, markup_pct=0.20)
    assert _close(marked["total_with_markup"], marked["subtotal"] * 1.20)


# --- return types + edge robustness ------------------------------------------------


def test_cost_helpers_always_return_float() -> None:
    # Even the zero case must be a float (callers format with money precision / sum floats).
    assert isinstance(estimate_tts_cost(0), float)
    assert isinstance(estimate_tts_cost(1000), float)
    assert isinstance(estimate_llm_cost(0, 0), float)
    assert isinstance(with_markup(0.0), float)


def test_estimate_book_subtotal_excludes_markup_total_includes_once() -> None:
    # The subtotal is the bare provider cost (no markup); total adds the markup exactly once.
    est = estimate_book("z" * 10_000)
    assert _close(est["subtotal"], est["est_tts"] + est["est_llm"])
    assert _close(est["total_with_markup"], (est["est_tts"] + est["est_llm"]) * (1 + MARKUP_PCT))
    assert est["total_with_markup"] > est["subtotal"]


def test_estimate_tokens_from_chars_floors_not_rounds() -> None:
    # 3999 chars / 4 = 999.75 -> floor to 999 (never over-estimate the token footprint).
    assert estimate_tokens_from_chars(3_999) == 999
    assert estimate_tokens_from_chars(3) == 0  # below one token's worth


def test_with_markup_is_idempotent_relationship() -> None:
    # Applying 20% to a known cost matches the documented worked figure exactly.
    assert _close(with_markup(3.90), 4.68)
