"""Network-free tests for the `scripts/` entry points.

The scripts live outside the `readalong` package, so we load each by file path (the same
trick `test_cloud.py` uses) and exercise only their *pure* helpers — no servers, no real
HTTP, no DashScope calls, no API keys. Coverage focuses on the hardening done in pass 2:

  * cloud_tts_server._header_safe  — CRLF/header-injection + non-latin-1 safety
  * cloud_tts_server._resolve_request_voice — malformed clone entry must not KeyError
  * render_book.parse_range — robust argv parsing (no bare ValueError traceback)
  * render_book.fmt — duration formatting
"""

from __future__ import annotations

import importlib.util
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parent.parent / "scripts"


def _load(name: str):
    """Import scripts/<name>.py as a module (it only needs the package on sys.path,
    which pyproject's pytest pythonpath already arranges)."""
    path = SCRIPTS / f"{name}.py"
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# --- cloud_tts_server._header_safe (pass-1 suspected item #2) ----------------------


def test_header_safe_strips_crlf_injection() -> None:
    mod = _load("cloud_tts_server")
    # A voice value carrying CRLF must not be able to inject a second header / split the
    # response — the CR and LF are removed, collapsing it to one safe line.
    out = mod._header_safe("narrator\r\nX-Injected: pwned")
    assert "\r" not in out and "\n" not in out
    assert out == "narratorX-Injected: pwned"


def test_header_safe_strips_lone_cr_and_lf_and_controls() -> None:
    mod = _load("cloud_tts_server")
    assert "\n" not in mod._header_safe("a\nb")
    assert "\r" not in mod._header_safe("a\rb")
    # other C0 controls (NUL, tab, vertical tab) are dropped too
    assert mod._header_safe("a\x00\t\x0bb") == "ab"
    assert mod._header_safe("a\x7fb") == "ab"  # DEL


def test_header_safe_coerces_non_latin1_without_raising() -> None:
    mod = _load("cloud_tts_server")
    # send_header encodes latin-1; a Chinese voice id would otherwise raise UnicodeEncodeError.
    out = mod._header_safe("中文声音")
    out.encode("latin-1", "strict")  # must not raise
    assert out  # replaced, not empty


def test_header_safe_accepts_plain_values_unchanged() -> None:
    mod = _load("cloud_tts_server")
    assert mod._header_safe("Cherry") == "Cherry"
    assert mod._header_safe(1.25) == "1.25"  # numeric speed coerced to str


# --- cloud_tts_server._resolve_request_voice --------------------------------------


def test_resolve_request_voice_clone_wins() -> None:
    mod = _load("cloud_tts_server")
    mod._CLONE_VOICES = {"grant": {"voice_id": "vc-9", "model": "qwen3-tts-vc-x"}}
    assert mod._resolve_request_voice("grant") == ("vc-9", "qwen3-tts-vc-x")


def test_resolve_request_voice_unknown_passes_through() -> None:
    mod = _load("cloud_tts_server")
    mod._CLONE_VOICES = {}
    assert mod._resolve_request_voice("Cherry") == ("Cherry", None)


def test_resolve_request_voice_none_yields_default() -> None:
    mod = _load("cloud_tts_server")
    mod._CLONE_VOICES = {}
    vid, model = mod._resolve_request_voice(None)
    assert model is None and vid == mod.DEFAULT_VOICE


def test_resolve_request_voice_malformed_entry_does_not_keyerror() -> None:
    # A hand-edited registry entry missing voice_id must fall through, not raise KeyError.
    mod = _load("cloud_tts_server")
    mod._CLONE_VOICES = {"broken": {"model": "m"}}  # no voice_id
    assert mod._resolve_request_voice("broken") == ("broken", None)


# --- render_book pure helpers ------------------------------------------------------


def test_parse_range_defaults() -> None:
    rb = _load("render_book")
    assert rb.parse_range(["prog"]) == (1, 5)


def test_parse_range_explicit() -> None:
    rb = _load("render_book")
    assert rb.parse_range(["prog", "3", "8"]) == (3, 8)
    assert rb.parse_range(["prog", "4"]) == (4, 5)  # end falls back to default


def test_parse_range_non_integer_exits_cleanly() -> None:
    rb = _load("render_book")
    with pytest.raises(SystemExit) as exc:
        rb.parse_range(["prog", "abc"])
    assert "integers" in str(exc.value)


def test_parse_range_inverted_exits_cleanly() -> None:
    rb = _load("render_book")
    with pytest.raises(SystemExit) as exc:
        rb.parse_range(["prog", "9", "2"])
    assert "<=" in str(exc.value)


def test_render_book_fmt_formats_durations() -> None:
    rb = _load("render_book")
    assert rb.fmt(0) == "0m00s"
    assert rb.fmt(65) == "1m05s"
    assert rb.fmt(3661) == "1h01m"
    assert rb.fmt(-5) == "0m00s"  # negative clamped


# --- import smoke: every script module loads without a server / key ----------------


@pytest.mark.parametrize(
    "name",
    ["cloud_render", "cloud_tts_server", "cloud_enroll", "cloud_verify",
     "render_book", "tts_server", "download_models"],
)
def test_script_imports(name: str) -> None:
    # Importing must not require network, servers, or a configured API key (config is
    # only touched inside main()/command functions, which we never invoke here).
    mod = _load(name)
    assert hasattr(mod, "main")
