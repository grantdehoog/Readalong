from __future__ import annotations

import re
from dataclasses import dataclass


@dataclass(frozen=True)
class TextPart:
    index: int
    title: str
    text: str


CHAPTER_RE = re.compile(
    r"(?im)^[ \t]*((?:chapter|chap\.?|book|part)[ \t]+[ivxlcdm\d]+\.?(?:[ \t]+[-:.\w,'\" ]*)?)$"
)


def split_text(text: str, mode: str = "chapters", max_chars: int = 4500) -> list[TextPart]:
    if mode == "whole":
        return _split_by_size([("Book", text)], max_chars)
    if mode == "chapters":
        return _split_by_size(_split_by_chapter(text), max_chars)
    return _split_by_size([("Part", text)], max_chars)


def _split_by_chapter(text: str) -> list[tuple[str, str]]:
    matches = list(CHAPTER_RE.finditer(text))
    if not matches:
        return [("Part", text)]

    sections: list[tuple[str, str]] = []
    prologue = text[: matches[0].start()].strip()
    if prologue:
        sections.append(("Front Matter", prologue))

    for i, match in enumerate(matches):
        start = match.start()
        end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
        title = " ".join(match.group(1).split())
        body = text[start:end].strip()
        if body:
            sections.append((title, body))
    return sections


def _split_by_size(sections: list[tuple[str, str]], max_chars: int) -> list[TextPart]:
    parts: list[TextPart] = []
    for title, body in sections:
        chunks = _paragraph_chunks(body, max_chars)
        for chunk_index, chunk in enumerate(chunks, start=1):
            label = title if len(chunks) == 1 else f"{title} ({chunk_index})"
            parts.append(TextPart(index=len(parts) + 1, title=label, text=chunk.strip()))
    return parts


def _paragraph_chunks(text: str, max_chars: int) -> list[str]:
    paragraphs = [p.strip() for p in re.split(r"\n\s*\n", text) if p.strip()]
    chunks: list[str] = []
    current: list[str] = []
    current_len = 0

    for para in paragraphs:
        if len(para) > max_chars:
            if current:
                chunks.append("\n\n".join(current))
                current = []
                current_len = 0
            chunks.extend(_sentence_chunks(para, max_chars))
            continue

        projected = current_len + len(para) + (2 if current else 0)
        if current and projected > max_chars:
            chunks.append("\n\n".join(current))
            current = [para]
            current_len = len(para)
        else:
            current.append(para)
            current_len = projected

    if current:
        chunks.append("\n\n".join(current))
    return chunks or [text]


def _sentence_chunks(text: str, max_chars: int) -> list[str]:
    sentences = re.split(r"(?<=[.!?])\s+", text)
    chunks: list[str] = []
    current = ""
    for sentence in sentences:
        if not sentence:
            continue
        if current and len(current) + len(sentence) + 1 > max_chars:
            chunks.append(current)
            current = sentence
        else:
            current = sentence if not current else f"{current} {sentence}"
    if current:
        chunks.append(current)
    return chunks
