from __future__ import annotations

import re
from pathlib import Path

from .chunking import TextPart


def subdivide_parts(parts: list[TextPart], unit: str) -> list[TextPart]:
    if unit == "part":
        return parts

    subdivided: list[TextPart] = []
    for part in parts:
        chunks = _paragraphs(part.text) if unit == "paragraph" else _sentences(part.text)
        chunks = _merge_short_leaders(chunks)
        for index, text in enumerate(chunks, start=1):
            title = f"{part.title} {unit} {index}"
            subdivided.append(TextPart(index=len(subdivided) + 1, title=title, text=text))
    return subdivided


def build_sync(manifest: list[dict[str, object]]) -> dict[str, object]:
    current = 0.0
    segments = []
    for item in manifest:
        duration = float(item["duration_seconds"])
        start = current
        end = start + duration
        text_path = Path(str(item["text"]))
        text = text_path.read_text(encoding="utf-8") if text_path.exists() else ""
        segments.append(
            {
                "index": item["index"],
                "title": item["title"],
                "start": round(start, 3),
                "end": round(end, 3),
                "duration": round(duration, 3),
                "text": item["text"],
                "audio": item["wav"],
                "display_text": text,
            }
        )
        current = end
    return {"version": 1, "duration": round(current, 3), "segments": segments}


def _paragraphs(text: str) -> list[str]:
    return [part.strip() for part in re.split(r"\n\s*\n", text) if part.strip()]


def _sentences(text: str) -> list[str]:
    paragraphs = _paragraphs(text)
    chunks: list[str] = []
    for paragraph in paragraphs:
        sentences = re.split(r"(?<=[.!?])\s+", paragraph)
        chunks.extend(sentence.strip() for sentence in sentences if sentence.strip())
    return chunks


def _merge_short_leaders(chunks: list[str], min_chars: int = 48) -> list[str]:
    if len(chunks) < 2:
        return chunks
    merged: list[str] = []
    pending = ""
    for chunk in chunks:
        if pending:
            chunk = f"{pending}\n\n{chunk}"
            pending = ""
        if len(chunk.strip()) < min_chars:
            pending = chunk.strip()
        else:
            merged.append(chunk)
    if pending:
        if merged:
            merged[-1] = f"{merged[-1]}\n\n{pending}"
        else:
            merged.append(pending)
    return merged
