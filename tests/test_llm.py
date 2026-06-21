"""Network-free tests for ``readalong.llm`` response parsing + chunk assembly.

These pin the pure, testable parts of the LLM path: parsing the OpenAI/Ollama chat
responses out of arbitrary JSON (including malformed shapes that must raise a *clean*
error, not an opaque ``AttributeError``), the judge's ``@delivery:`` chunk protocol, and
the paragraph-merge step. No HTTP is made — fake response objects stand in for ``requests``.
"""

from __future__ import annotations

import pytest

from readalong.llm import (
    LlmConfig,
    _auth_headers,
    _merge_to_paragraphs,
    _parse_chunks,
    _parse_ollama_response,
    _parse_openai_response,
    _strip_think,
    _window_paragraphs,
)


class _FakeResp:
    """Minimal stand-in for a ``requests.Response`` with a canned JSON body."""

    def __init__(self, payload, status: int = 200):
        self._payload = payload
        self.status_code = status

    def raise_for_status(self) -> None:
        if self.status_code >= 400:
            raise RuntimeError(f"HTTP {self.status_code}")

    def json(self):
        return self._payload


# --- OpenAI-compatible response parsing -------------------------------------------


def test_parse_openai_response_happy_path() -> None:
    resp = _FakeResp({"choices": [{"message": {"content": "Hello world."}}]})
    assert _parse_openai_response(resp) == "Hello world."


def test_parse_openai_response_strips_think_block() -> None:
    resp = _FakeResp(
        {"choices": [{"message": {"content": "<think>plan</think>Final text."}}]}
    )
    assert _parse_openai_response(resp) == "Final text."


def test_parse_openai_response_empty_content_raises() -> None:
    resp = _FakeResp({"choices": [{"message": {"content": ""}}]})
    with pytest.raises(RuntimeError, match="empty content"):
        _parse_openai_response(resp)


def test_parse_openai_response_reasoning_only_raises_actionable() -> None:
    # content=null but a reasoning field present -> thinking-model guidance, not a generic error.
    resp = _FakeResp({"choices": [{"message": {"content": None, "reasoning": "..."}}]})
    with pytest.raises(RuntimeError, match="only reasoning"):
        _parse_openai_response(resp)


def test_parse_openai_response_missing_choices_raises_clean() -> None:
    with pytest.raises(RuntimeError, match="Unexpected LLM response"):
        _parse_openai_response(_FakeResp({"not_choices": []}))
    with pytest.raises(RuntimeError, match="Unexpected LLM response"):
        _parse_openai_response(_FakeResp({"choices": []}))  # empty list -> IndexError


def test_parse_openai_response_nondict_message_raises_clean_not_attributeerror() -> None:
    # Regression: a "message" that is a bare string used to leak
    # "'str' object has no attribute 'get'" from message.get(...). It must surface as a
    # clean RuntimeError instead.
    resp = _FakeResp({"choices": [{"message": "a bare string"}]})
    with pytest.raises(RuntimeError, match="Unexpected LLM response"):
        _parse_openai_response(resp)


# --- Ollama response parsing -------------------------------------------------------


def test_parse_ollama_response_happy_path() -> None:
    assert _parse_ollama_response(_FakeResp({"message": {"content": "ok text"}})) == "ok text"


def test_parse_ollama_response_missing_message_raises_clean() -> None:
    with pytest.raises(RuntimeError, match="Unexpected Ollama response"):
        _parse_ollama_response(_FakeResp({"no_message": 1}))


def test_parse_ollama_response_nondict_message_raises_clean_not_attributeerror() -> None:
    # Regression: a string "message" must not leak an AttributeError from .get().
    with pytest.raises(RuntimeError, match="Unexpected Ollama response"):
        _parse_ollama_response(_FakeResp({"message": "a bare string"}))


def test_parse_ollama_response_empty_content_raises_thinking_hint() -> None:
    with pytest.raises(RuntimeError, match="empty content"):
        _parse_ollama_response(_FakeResp({"message": {"content": ""}}))


# --- strip_think -------------------------------------------------------------------


def test_strip_think_removes_block_case_insensitive_multiline() -> None:
    assert _strip_think("<THINK>\nfoo\nbar\n</THINK>  Done.") == "Done."
    assert _strip_think("no think here") == "no think here"


# --- judge chunk parsing -----------------------------------------------------------


def test_parse_chunks_delivery_markers() -> None:
    raw = "@delivery: warm\nThe quick brown fox.\n\n@delivery: tense\nHe ran."
    chunks = _parse_chunks(raw, needs_delivery=True)
    assert chunks == [
        {"text": "The quick brown fox.", "delivery": "warm"},
        {"text": "He ran.", "delivery": "tense"},
    ]


def test_parse_chunks_strips_code_fences() -> None:
    raw = "```text\n@delivery: -\nHello there.\n```"
    chunks = _parse_chunks(raw, needs_delivery=True)
    assert len(chunks) == 1
    assert chunks[0]["text"] == "Hello there."
    # '-' delivery is treated as "no note".
    assert chunks[0]["delivery"] == ""


def test_parse_chunks_drops_heading_only_blocks() -> None:
    raw = "@delivery: -\nChapter IV\n\n@delivery: warm\nReal prose follows here."
    chunks = _parse_chunks(raw, needs_delivery=True)
    assert [c["text"] for c in chunks] == ["Real prose follows here."]


def test_parse_chunks_no_markers_collapses_prose_into_one_block() -> None:
    # With no @delivery: markers, prose lines before any marker are gathered into a single
    # block (whitespace-normalized); the size-based _merge_to_paragraphs step splits later.
    raw = "First paragraph of text.\n\nSecond paragraph of text."
    chunks = _parse_chunks(raw, needs_delivery=False)
    assert chunks == [
        {"text": "First paragraph of text. Second paragraph of text.", "delivery": ""}
    ]


def test_parse_chunks_blank_only_yields_nothing() -> None:
    # Pure whitespace -> no blocks survive the heading/empty filter.
    assert _parse_chunks("\n\n   \n\n", needs_delivery=True) == []


def test_parse_chunks_delivery_suppressed_when_not_needed() -> None:
    raw = "@delivery: warm\nSome prose."
    chunks = _parse_chunks(raw, needs_delivery=False)
    assert chunks == [{"text": "Some prose.", "delivery": ""}]


def test_parse_chunks_strips_leaked_marker_in_prose() -> None:
    # A @delivery line that leaks into the prose body is scrubbed from the text.
    raw = "@delivery: calm\nLine one.\n@delivery: ignored leak\nLine two."
    chunks = _parse_chunks(raw, needs_delivery=True)
    # Two markers -> two blocks; neither retains a literal "@delivery:" in its text.
    assert all("@delivery" not in c["text"] for c in chunks)


# --- paragraph merge ---------------------------------------------------------------


def test_merge_to_paragraphs_coalesces_small_chunks() -> None:
    chunks = [
        {"text": "A short bit.", "delivery": "warm"},
        {"text": "Another short bit.", "delivery": "tense"},
    ]
    merged = _merge_to_paragraphs(chunks, target_min=350, hard_max=950)
    # Two small chunks merge into one; the FIRST chunk's delivery is kept.
    assert len(merged) == 1
    assert merged[0]["text"] == "A short bit. Another short bit."
    assert merged[0]["delivery"] == "warm"


def test_merge_to_paragraphs_respects_hard_max() -> None:
    big = {"text": "x" * 900, "delivery": ""}
    small = {"text": "y" * 100, "delivery": ""}
    merged = _merge_to_paragraphs([big, small], target_min=350, hard_max=950)
    # 900 + 100 + 1 > 950 -> they stay separate.
    assert len(merged) == 2


def test_merge_to_paragraphs_empty() -> None:
    assert _merge_to_paragraphs([]) == []


# --- windowing ---------------------------------------------------------------------


def test_window_paragraphs_groups_under_limit() -> None:
    text = "para one\n\npara two\n\npara three"
    # Generous limit -> all in one window.
    assert _window_paragraphs(text, 1000) == ["para one\n\npara two\n\npara three"]


def test_window_paragraphs_splits_on_blank_lines() -> None:
    text = "a" * 30 + "\n\n" + "b" * 30 + "\n\n" + "c" * 30
    windows = _window_paragraphs(text, 50)  # each para ~30 -> 1 para per window-ish
    # No window exceeds the limit by more than one paragraph, and content is preserved.
    assert "".join(w.replace("\n", "") for w in windows) == "a" * 30 + "b" * 30 + "c" * 30
    assert len(windows) >= 2


def test_window_paragraphs_empty_falls_back_to_text() -> None:
    assert _window_paragraphs("", 100) == [""]


# --- auth header (kept here too for the llm module's own surface) ------------------


def test_auth_headers_present_only_with_key() -> None:
    assert _auth_headers(LlmConfig()) is None
    assert _auth_headers(LlmConfig(api_key="sk-abc")) == {"Authorization": "Bearer sk-abc"}
