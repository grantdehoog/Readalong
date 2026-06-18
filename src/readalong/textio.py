from __future__ import annotations

import re
import unicodedata
from pathlib import Path


def read_input(path: Path, page_start: int = 0, page_end: int = 0) -> str:
    suffix = path.suffix.lower()
    if suffix == ".pdf":
        return read_pdf(path, page_start=page_start, page_end=page_end)
    return path.read_text(encoding="utf-8", errors="replace")


def read_pdf(path: Path, page_start: int = 0, page_end: int = 0) -> str:
    try:
        from pypdf import PdfReader
    except ImportError as exc:
        raise RuntimeError("PDF input requires pypdf. Install with: python -m pip install pypdf") from exc

    reader = PdfReader(str(path))
    pages = []
    start = max(page_start - 1, 0) if page_start else 0
    end = page_end if page_end else len(reader.pages)
    for page in reader.pages[start:end]:
        pages.append(page.extract_text() or "")
    return "\n\n".join(pages)


def normalize_text(text: str) -> str:
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    text = re.sub(r"([a-z])-\n([a-z])", r"\1\2", text)
    text = re.sub(r"[ \t]+\n", "\n", text)
    text = re.sub(r"\n{3,}", "\n\n", text)
    text = re.sub(r"[ \t]{2,}", " ", text)
    return text.strip()


# Lines that are only whitespace/symbols (no letters or digits). TTS engines often vocalize
# these oddly ("asterisk asterisk asterisk") or insert a long, unscripted pause around them.
_SYMBOL_ONLY_LINE = re.compile(r"^[^\w]*$", re.UNICODE)
_ZERO_WIDTH = re.compile(r"[​‌‍⁠﻿­]")
_LEADING_META = re.compile(
    r"(?i)^\s*(sure|certainly|of course|okay|here(?:'s| is| are)|below is|the following is|"
    r"prepared (?:passage|text|script)|here is the prepared[^\n:]*)\b[^\n:]*:\s*$"
)


def sanitize_for_tts(text: str, ensure_terminal: bool = True, keep_tags: bool = False) -> str:
    """Make LLM/extraction output safe for a plain-prose TTS engine.

    The single biggest source of audible gaps and glitches is the *text* handed to the model:
    leaked markup, symbol-only lines, stacked blank lines, and chunks that trail off without
    end punctuation (which makes autoregressive TTS keep generating dead air until its token
    cap). This collapses those hazards while preserving wording, real punctuation, and
    paragraph structure. It never returns empty text.

    Set ``keep_tags=True`` for a tag-aware backend (e.g. SSML/Higgs); the default strips tags
    because Kokoro and Qwen VoiceDesign read them literally.
    """
    if not text:
        return text

    text = unicodedata.normalize("NFC", text)
    text = _ZERO_WIDTH.sub("", text)
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    if not keep_tags:
        # Drop SSML/XML/model tags but keep any prose between them.
        text = re.sub(r"<[^>\n]+>", " ", text)

    raw_lines = text.split("\n")
    # Strip a single leaked assistant preamble ("Here is the prepared passage:") if present.
    while raw_lines and (not raw_lines[0].strip() or _LEADING_META.match(raw_lines[0])):
        if _LEADING_META.match(raw_lines[0]):
            raw_lines.pop(0)
            break
        raw_lines.pop(0)

    cleaned: list[str] = []
    for line in raw_lines:
        line = line.strip()
        if not line:
            cleaned.append("")
            continue
        if line.startswith("```") or line.startswith("#") or line.startswith(">"):
            line = line.lstrip("#> ").strip()
            if line.startswith("```") or not line:
                continue
        if _SYMBOL_ONLY_LINE.match(line):
            # e.g. "* * *", "---", "<break/>" leftovers — drop entirely.
            continue
        line = re.sub(r"[ \t]{2,}", " ", line)
        cleaned.append(line)

    out = "\n".join(cleaned)
    out = re.sub(r"\.\s*\.\s*\.+", "...", out)      # ". . ." / "...." -> "..."
    out = re.sub(r" +([,.;:!?])", r"\1", out)         # no space before punctuation
    out = re.sub(r"\n{2,}", "\n\n", out)              # at most one blank line between paragraphs
    out = re.sub(r"[ \t]+\n", "\n", out)
    out = out.strip()

    if not out:
        # Sanitizer must never starve the TTS of input; fall back to a flattened original.
        return re.sub(r"\s+", " ", text).strip()

    if ensure_terminal and out[-1].isalnum():
        out += "."
    return out
