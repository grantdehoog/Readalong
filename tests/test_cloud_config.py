"""Network-free tests for ``readalong.cloud_config`` — credential loading + endpoint URLs.

Focus areas: env-file parsing edge cases, process-env precedence over the file, deriving
the two API bases from a bare host, trailing-slash normalization, and the security
invariant that the API key never leaks into a log-friendly ``repr``/``str`` accidentally
(it is only ever placed in the Authorization header).
"""

from __future__ import annotations

from pathlib import Path

import pytest

from readalong.cloud_config import CloudConfig, _parse_env_file, load_cloud_config


def _write_env(tmp_path: Path, body: str) -> Path:
    p = tmp_path / "dashscope.env"
    p.write_text(body, encoding="utf-8")
    return p


# --- env-file parser ---------------------------------------------------------------


def test_parse_env_file_skips_comments_blanks_and_non_kv(tmp_path: Path) -> None:
    p = _write_env(
        tmp_path,
        "# comment\n"
        "\n"
        "   \n"
        "this line has no equals\n"
        "KEY=value\n"
        "  SPACED  =  trimmed  \n",
    )
    vals = _parse_env_file(p)
    assert vals == {"KEY": "value", "SPACED": "trimmed"}


def test_parse_env_file_strips_one_layer_of_matching_quotes(tmp_path: Path) -> None:
    p = _write_env(tmp_path, "A=\"dq\"\nB='sq'\nC=\"mismatch'\nD====\n")
    vals = _parse_env_file(p)
    assert vals["A"] == "dq"
    assert vals["B"] == "sq"
    assert vals["C"] == "\"mismatch'"   # quotes don't match -> left intact
    # 'D====' -> key 'D', value '===' (partition on first '='); not quote-stripped.
    assert vals["D"] == "==="


def test_parse_env_file_value_with_equals_kept_whole(tmp_path: Path) -> None:
    # Base URLs / tokens can contain '='; only the FIRST '=' splits key from value.
    p = _write_env(tmp_path, "URL=https://h/path?a=1&b=2\n")
    assert _parse_env_file(p)["URL"] == "https://h/path?a=1&b=2"


def test_parse_env_file_missing_returns_empty(tmp_path: Path) -> None:
    assert _parse_env_file(tmp_path / "nope.env") == {}


# --- loader precedence + derivation -----------------------------------------------


def test_env_overrides_file_for_all_fields(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    env = _write_env(
        tmp_path,
        "DASHSCOPE_API_KEY=file-key\n"
        "DASHSCOPE_API_HOST=file.host\n"
        "DASHSCOPE_WORKSPACE_ID=file-ws\n",
    )
    monkeypatch.setenv("DASHSCOPE_API_KEY", "env-key")
    monkeypatch.setenv("DASHSCOPE_WORKSPACE_ID", "env-ws")
    monkeypatch.delenv("DASHSCOPE_API_HOST", raising=False)
    cfg = load_cloud_config(env)
    assert cfg.api_key == "env-key"          # env wins
    assert cfg.workspace_id == "env-ws"      # env wins
    assert cfg.host == "file.host"           # falls back to file when env unset


def test_bases_derived_from_host_when_absent(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DASHSCOPE_OPENAI_BASE", raising=False)
    monkeypatch.delenv("DASHSCOPE_BASE", raising=False)
    env = _write_env(tmp_path, "DASHSCOPE_API_KEY=k\nDASHSCOPE_API_HOST=h.example\n")
    cfg = load_cloud_config(env)
    assert cfg.dashscope_base == "https://h.example/api/v1"
    assert cfg.openai_base == "https://h.example/compatible-mode/v1"


def test_explicit_bases_win_over_host_derivation(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DASHSCOPE_OPENAI_BASE", raising=False)
    monkeypatch.delenv("DASHSCOPE_BASE", raising=False)
    env = _write_env(
        tmp_path,
        "DASHSCOPE_API_KEY=k\n"
        "DASHSCOPE_API_HOST=h.example\n"
        "DASHSCOPE_BASE=https://custom/api/v1/\n"          # trailing slash -> trimmed
        "DASHSCOPE_OPENAI_BASE=https://custom/compat/v1/\n",
    )
    cfg = load_cloud_config(env)
    assert cfg.dashscope_base == "https://custom/api/v1"   # not derived from host, and de-slashed
    assert cfg.openai_base == "https://custom/compat/v1"


def test_trailing_slashes_are_stripped(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DASHSCOPE_OPENAI_BASE", raising=False)
    monkeypatch.delenv("DASHSCOPE_BASE", raising=False)
    env = _write_env(
        tmp_path,
        "DASHSCOPE_API_KEY=k\n"
        "DASHSCOPE_BASE=https://h/api/v1///\n"
        "DASHSCOPE_OPENAI_BASE=https://h/compatible-mode/v1/\n",
    )
    cfg = load_cloud_config(env)
    # tts_url must not contain a double slash from a trailing-slashed base.
    assert "//services" not in cfg.tts_url().replace("https://", "")
    assert cfg.tts_url() == "https://h/api/v1/services/aigc/multimodal-generation/generation"


def test_missing_key_raises_clean_and_keyfree(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DASHSCOPE_API_KEY", raising=False)
    env = _write_env(tmp_path, "DASHSCOPE_API_HOST=h\n")
    with pytest.raises(RuntimeError, match="No DashScope API key"):
        load_cloud_config(env)


# --- endpoint URL construction -----------------------------------------------------


def test_endpoint_urls() -> None:
    cfg = CloudConfig(api_key="k", host="h", openai_base="https://h/compat/v1",
                      dashscope_base="https://h/api/v1", workspace_id="")
    assert cfg.tts_url() == "https://h/api/v1/services/aigc/multimodal-generation/generation"
    assert cfg.enrollment_url() == "https://h/api/v1/services/audio/tts/customization"
    assert cfg.chat_url() == "https://h/compat/v1/chat/completions"


# --- security: header building + key never in repr --------------------------------


def test_api_key_never_appears_in_repr_or_str() -> None:
    # Security regression: the module promises "nothing here ever prints the key". The
    # dataclass repr must redact api_key so an incidental print(cfg)/f-string/log/traceback
    # that includes the config can't leak the user's BYO secret. The attribute stays usable.
    cfg = CloudConfig(api_key="sk-SUPER-SECRET-123", host="h", openai_base="o",
                      dashscope_base="d", workspace_id="ws")
    assert "sk-SUPER-SECRET-123" not in repr(cfg)
    assert "sk-SUPER-SECRET-123" not in str(cfg)
    assert "sk-SUPER-SECRET-123" not in f"{cfg}"
    # ...but it is still accessible for the Authorization header.
    assert cfg.api_key == "sk-SUPER-SECRET-123"
    assert cfg.auth_headers()["Authorization"] == "Bearer sk-SUPER-SECRET-123"


def test_loaded_config_repr_is_keyfree(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("DASHSCOPE_API_KEY", "sk-loaded-secret")
    env = _write_env(tmp_path, "DASHSCOPE_API_HOST=h\n")
    cfg = load_cloud_config(env)
    assert "sk-loaded-secret" not in repr(cfg)


def test_auth_headers_variants() -> None:
    cfg = CloudConfig(api_key="sk-secret", host="h", openai_base="o",
                      dashscope_base="d", workspace_id="ws-1")
    plain = cfg.auth_headers()
    assert plain["Authorization"] == "Bearer sk-secret"
    assert plain["Content-Type"] == "application/json"
    assert plain["X-DashScope-WorkSpace"] == "ws-1"
    assert "X-DashScope-SSE" not in plain
    # json=False drops Content-Type; sse=True adds the streaming header.
    sse = cfg.auth_headers(json=False, sse=True)
    assert "Content-Type" not in sse
    assert sse["X-DashScope-SSE"] == "enable"
    # No workspace -> header omitted.
    cfg2 = CloudConfig(api_key="k", host="", openai_base="", dashscope_base="", workspace_id="")
    assert "X-DashScope-WorkSpace" not in cfg2.auth_headers()
