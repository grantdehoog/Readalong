from __future__ import annotations

import json
import re
from dataclasses import dataclass

from .prompts import (
    CHUNK_DELIMITER,
    JUDGE_SYSTEM_PROMPT,
    JUDGE_USER_PROMPT,
    MARKUP_RULES,
    NARRATION_SYSTEM_PROMPT,
    NARRATION_USER_PROMPT,
    SYSTEM_PROMPT,
    USER_PROMPT,
)


@dataclass(frozen=True)
class LlmConfig:
    backend: str = "none"
    url: str = "http://127.0.0.1:8080/v1/chat/completions"
    model: str = "local"
    temperature: float = 0.2
    timeout: int = 180
    think: bool = False
    max_tokens: int = 2048
    # Optional bearer token for hosted OpenAI-compatible endpoints (e.g. DashScope
    # compatible-mode). Local mlx_lm/ollama servers need no auth, so this stays empty
    # for the local path and only adds an Authorization header when set.
    api_key: str = ""


def _auth_headers(config: LlmConfig) -> dict[str, str] | None:
    """Bearer auth header for hosted LLM endpoints, or None for keyless local servers."""
    return {"Authorization": f"Bearer {config.api_key}"} if config.api_key else None


def _chat_extras(config: LlmConfig) -> dict:
    """Per-request knobs shared by chat-style payloads.

    Reasoning models (e.g. Qwen3.x) otherwise spend the whole token budget on hidden thinking
    and return ``content: null``, which silently yields empty prepared text. Disabling thinking
    is the reliable fix for text-prep, which needs no chain-of-thought.
    """
    extras: dict = {"max_tokens": config.max_tokens}
    if not config.think:
        extras["chat_template_kwargs"] = {"enable_thinking": False}
    return extras


def _strip_think(text: str) -> str:
    import re

    return re.sub(r"(?is)<think>.*?</think>\s*", "", text).strip()


def prepare_text(text: str, style: str, tags_allowed: bool, config: LlmConfig) -> str:
    if config.backend == "none":
        return text
    if config.backend == "openai":
        return _openai_chat(text, style, tags_allowed, config)
    if config.backend == "openai-completions":
        prompt = (
            f"{SYSTEM_PROMPT}\n\n"
            f"{USER_PROMPT.format(style=style, tags_allowed='yes' if tags_allowed else 'no', text=text)}\n\n"
            "Prepared passage:\n"
        )
        return _openai_completion(prompt, config)
    if config.backend == "ollama":
        return _ollama_chat(text, style, tags_allowed, config)
    raise ValueError(f"Unsupported LLM backend: {config.backend}")


def prepare_narration(
    text: str,
    target_tts: str,
    markup_mode: str,
    style: str,
    context: str,
    config: LlmConfig,
) -> str:
    if config.backend == "none":
        return text

    markup_rules = MARKUP_RULES[markup_mode]
    user_prompt = NARRATION_USER_PROMPT.format(
        target_tts=target_tts,
        markup_mode=markup_mode,
        style=style,
        context=context or "None.",
        markup_rules=markup_rules,
        text=text,
    )
    if config.backend == "openai":
        return _openai_messages(
            [
                {"role": "system", "content": NARRATION_SYSTEM_PROMPT},
                {"role": "user", "content": user_prompt},
            ],
            config,
        )
    if config.backend == "openai-completions":
        prompt = f"{NARRATION_SYSTEM_PROMPT}\n\n{user_prompt}\n\nPrepared passage:\n"
        return _openai_completion(prompt, config)
    if config.backend == "ollama":
        return _ollama_messages(
            [
                {"role": "system", "content": NARRATION_SYSTEM_PROMPT},
                {"role": "user", "content": user_prompt},
            ],
            config,
        )
    raise ValueError(f"Unsupported LLM backend: {config.backend}")


def _window_paragraphs(text: str, max_chars: int) -> list[str]:
    """Group paragraphs into <=max_chars windows on blank-line boundaries so the
    judge never has to split a sentence across LLM calls."""
    import re

    paras = [p.strip() for p in re.split(r"\n\s*\n", text) if p.strip()]
    windows: list[str] = []
    cur: list[str] = []
    size = 0
    for para in paras:
        add = len(para) + (2 if cur else 0)
        if cur and size + add > max_chars:
            windows.append("\n\n".join(cur))
            cur, size = [para], len(para)
        else:
            cur.append(para)
            size += add
    if cur:
        windows.append("\n\n".join(cur))
    return windows or [text]


_DELIVERY_RE = re.compile(r"(?im)^\s*@delivery\s*:(.*)$")
_HEADING_ONLY_RE = re.compile(r"(?i)^(chapter|book|part)\s+[\divxlcm]+\.?$|^[\divxlcm]{1,4}$")


def _parse_chunks(raw: str, needs_delivery: bool) -> list[dict]:
    """Parse the judge's output into [{'text', 'delivery'}].

    The protocol is one `@delivery:` marker line per chunk, prose after it, chunks
    separated by blank lines. We split on the markers (robust to the model not
    emitting any other delimiter), strip any leaked markers from the prose, and
    drop pure chapter-heading / section-number chunks.
    """
    raw = re.sub(r"^\s*```[a-zA-Z]*\s*|\s*```\s*$", "", raw.strip())  # strip code fences

    # Split into blocks at each @delivery: marker.
    blocks: list[dict] = []
    cur: dict | None = None
    for line in raw.splitlines():
        m = _DELIVERY_RE.match(line)
        if m:
            if cur is not None:
                blocks.append(cur)
            cur = {"delivery": m.group(1).strip(), "lines": []}
        elif cur is not None:
            cur["lines"].append(line)
        elif line.strip():  # prose before any marker -> its own block
            cur = {"delivery": "", "lines": [line]}
    if cur is not None:
        blocks.append(cur)

    # Fallback: model emitted no markers at all -> treat blank-line paragraphs as chunks.
    if not blocks:
        blocks = [{"delivery": "", "lines": [p]} for p in re.split(r"\n\s*\n", raw) if p.strip()]

    chunks: list[dict] = []
    for b in blocks:
        text = re.sub(r"\s+", " ", " ".join(b["lines"])).strip()
        text = _DELIVERY_RE.sub("", text).strip()  # strip any leaked marker text
        if not text or _HEADING_ONLY_RE.match(text):
            continue
        delivery = b["delivery"] if needs_delivery and b["delivery"] not in ("", "-", "—", "narration") else ""
        chunks.append({"text": text, "delivery": delivery})
    return chunks


def _merge_to_paragraphs(chunks: list[dict], target_min: int = 350,
                         hard_max: int = 950) -> list[dict]:
    """Coalesce the judge's chunks up to paragraph size. The LLM tends to
    over-split into single sentences; merging consecutive small chunks (keeping
    the first one's delivery note) yields smoother, paragraph-by-paragraph audio."""
    merged: list[dict] = []
    buf: dict | None = None
    for c in chunks:
        if buf is None:
            buf = dict(c)
        elif len(buf["text"]) >= target_min or len(buf["text"]) + len(c["text"]) + 1 > hard_max:
            merged.append(buf)
            buf = dict(c)
        else:
            buf["text"] = f"{buf['text']} {c['text']}"
    if buf is not None:
        merged.append(buf)
    return merged


def prepare_chunks(text, profile, style: str, config: LlmConfig,
                   max_window_chars: int = 2800) -> list[dict]:
    """LLM-as-judge: split `text` into clean, model-tagged, paragraph-sized
    narration chunks. Returns [{'text', 'delivery'}]. Requires an LLM backend
    (this stage is mandatory — it owns chunking, cleanup, and tagging)."""
    if config.backend == "none":
        raise ValueError("prepare_chunks requires an LLM backend (--llm), it is mandatory")

    system = JUDGE_SYSTEM_PROMPT.format(llm_format=profile.llm_format)
    out: list[dict] = []
    for window in _window_paragraphs(text, max_window_chars):
        user = JUDGE_USER_PROMPT.format(style=style, text=window)
        messages = [{"role": "system", "content": system}, {"role": "user", "content": user}]
        if config.backend in ("openai", "openai-completions"):
            raw = _openai_messages(messages, config)
        elif config.backend == "ollama":
            raw = _ollama_messages(messages, config)
        else:
            raise ValueError(f"Unsupported LLM backend for judge: {config.backend}")
        out.extend(_parse_chunks(raw, profile.needs_delivery))
    return _merge_to_paragraphs(out)


def _openai_chat(text: str, style: str, tags_allowed: bool, config: LlmConfig) -> str:
    try:
        import requests
    except ImportError as exc:
        raise RuntimeError("OpenAI-compatible LLM backend requires requests") from exc

    payload = {
        "model": config.model,
        "temperature": config.temperature,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {
                "role": "user",
                "content": USER_PROMPT.format(
                    style=style,
                    tags_allowed="yes" if tags_allowed else "no",
                    text=text,
                ),
            },
        ],
        **_chat_extras(config),
    }
    response = requests.post(config.url, json=payload, headers=_auth_headers(config), timeout=config.timeout)
    return _parse_openai_response(response)


def _openai_messages(messages: list[dict[str, str]], config: LlmConfig) -> str:
    try:
        import requests
    except ImportError as exc:
        raise RuntimeError("OpenAI-compatible LLM backend requires requests") from exc

    payload = {
        "model": config.model,
        "temperature": config.temperature,
        "messages": messages,
        **_chat_extras(config),
    }
    response = requests.post(config.url, json=payload, headers=_auth_headers(config), timeout=config.timeout)
    return _parse_openai_response(response)


def _openai_completion(prompt: str, config: LlmConfig) -> str:
    try:
        import requests
    except ImportError as exc:
        raise RuntimeError("OpenAI-compatible completions backend requires requests") from exc

    payload = {
        "model": config.model,
        "temperature": config.temperature,
        "prompt": prompt,
        "max_tokens": config.max_tokens,
    }
    response = requests.post(config.url, json=payload, headers=_auth_headers(config), timeout=config.timeout)
    response.raise_for_status()
    data = response.json()
    try:
        return _strip_think(data["choices"][0]["text"])
    except (KeyError, IndexError, TypeError) as exc:
        raise RuntimeError(f"Unexpected completion response: {json.dumps(data)[:500]}") from exc


def _parse_openai_response(response) -> str:
    response.raise_for_status()
    data = response.json()
    try:
        message = data["choices"][0]["message"]
        content = message.get("content")
    except (KeyError, IndexError, TypeError, AttributeError) as exc:
        # AttributeError guards the case where "message" is present but not a dict (e.g. a
        # bare string), so .get() doesn't leak a raw "'str' object has no attribute 'get'".
        raise RuntimeError(f"Unexpected LLM response: {json.dumps(data)[:500]}") from exc
    if not content:
        # Reasoning models return content=null while "thinking"; surface an actionable error
        # instead of writing an empty prepared file.
        if message.get("reasoning") or message.get("reasoning_content"):
            raise RuntimeError(
                "LLM returned only reasoning and no content. The model is a thinking model; "
                "thinking is disabled by default (chat_template_kwargs.enable_thinking=false). "
                "If your server ignores that flag, raise --llm-max-tokens or use a non-reasoning model."
            )
        raise RuntimeError(f"LLM returned empty content: {json.dumps(data)[:500]}")
    return _strip_think(content)


def _ollama_chat(text: str, style: str, tags_allowed: bool, config: LlmConfig) -> str:
    try:
        import requests
    except ImportError as exc:
        raise RuntimeError("Ollama LLM backend requires requests") from exc

    payload = {
        "model": config.model,
        "stream": False,
        "think": config.think,
        "options": {"temperature": config.temperature, "num_predict": config.max_tokens},
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {
                "role": "user",
                "content": USER_PROMPT.format(
                    style=style,
                    tags_allowed="yes" if tags_allowed else "no",
                    text=text,
                ),
            },
        ],
    }
    response = requests.post(config.url, json=payload, timeout=config.timeout)
    return _parse_ollama_response(response)


def _ollama_messages(messages: list[dict[str, str]], config: LlmConfig) -> str:
    try:
        import requests
    except ImportError as exc:
        raise RuntimeError("Ollama LLM backend requires requests") from exc

    payload = {
        "model": config.model,
        "stream": False,
        "think": config.think,
        "options": {"temperature": config.temperature, "num_predict": config.max_tokens},
        "messages": messages,
    }
    response = requests.post(config.url, json=payload, timeout=config.timeout)
    return _parse_ollama_response(response)


def _parse_ollama_response(response) -> str:
    response.raise_for_status()
    data = response.json()
    try:
        content = data["message"].get("content") or ""
    except (KeyError, TypeError, AttributeError) as exc:
        # AttributeError guards a non-dict "message" (e.g. a bare string), so .get() yields a
        # clean error rather than a raw "'str' object has no attribute 'get'".
        raise RuntimeError(f"Unexpected Ollama response: {json.dumps(data)[:500]}") from exc
    content = _strip_think(content)
    if not content:
        raise RuntimeError(
            "Ollama returned empty content (likely a thinking model). Thinking is disabled by "
            f"default; raise --llm-max-tokens or use a non-reasoning model. Raw: {json.dumps(data)[:300]}"
        )
    return content
