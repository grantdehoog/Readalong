"""Tests for the Voice Lab sampler backend (sampler/server.py).

The server is stdlib-only, so it imports cleanly here without fastapi/flask.
We exercise the security-relevant pure helpers and the request-handling guards
*without* opening a socket or shelling out: a ``Handler`` is built via
``__new__`` and fed fake ``headers``/``rfile``/``wfile`` objects, and the one
test that touches ``run_sample`` mocks ``subprocess.run``.

Coverage focus (this agent's hardening pass):
  * request-body size cap + malformed Content-Length  (DoS / robustness)
  * path-traversal sanitisation on the audio/vl-audio/static serve routes
  * the do_GET/do_POST guard mapping bad input -> 400, oversize -> 413,
    unexpected -> 500 (no traceback leak)
  * input validation / clamping on excerpt + sample + voice-design params
"""

from __future__ import annotations

import importlib.util
import io
import json
from pathlib import Path

import pytest

# --- import the stdlib-only server module by path -----------------------------

_SERVER_PATH = Path(__file__).resolve().parent.parent / "sampler" / "server.py"
_spec = importlib.util.spec_from_file_location("sampler_server", _SERVER_PATH)
srv = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(srv)  # type: ignore[union-attr]


# --- tiny fakes ---------------------------------------------------------------

class _Headers:
    """Stand-in for http.client.HTTPMessage (only .get is used)."""

    def __init__(self, data: dict[str, str]):
        self._data = data

    def get(self, key, default=None):
        return self._data.get(key, default)


def make_handler(body: bytes = b"", content_length: str | None = None):
    """A Handler wired with fake I/O and a capturing _send_json.

    Returns (handler, sent) where ``sent`` is a dict populated with the last
    ``{"obj", "status"}`` passed to _send_json.
    """
    h = srv.Handler.__new__(srv.Handler)
    h.wfile = io.BytesIO()
    h.rfile = io.BytesIO(body)
    cl = content_length if content_length is not None else str(len(body))
    h.headers = _Headers({"Content-Length": cl})
    sent: dict = {}

    def _send_json(obj, status=200):
        sent["obj"] = obj
        sent["status"] = status

    h._send_json = _send_json  # type: ignore[method-assign]
    return h, sent


# --- request body size cap ----------------------------------------------------

def test_read_body_small_ok():
    h, _ = make_handler(b"hello")
    assert h._read_body() == b"hello"


def test_read_body_empty():
    h, _ = make_handler(b"", content_length="0")
    assert h._read_body() == b""


def test_read_body_malformed_content_length_is_zero():
    # A non-numeric Content-Length must not raise; treat as no body.
    h, _ = make_handler(b"junk", content_length="not-a-number")
    assert h._read_body() == b""


def test_read_body_rejects_oversize():
    too_big = str(srv.MAX_BODY_BYTES + 1)
    h, _ = make_handler(b"", content_length=too_big)
    with pytest.raises(srv.BodyTooLarge):
        h._read_body()


def test_read_body_at_limit_is_allowed():
    # Exactly MAX_BODY_BYTES is fine; only strictly-greater is rejected. We don't
    # allocate that many bytes — declare the length but provide a short rfile;
    # _read_body should attempt to read (and not raise BodyTooLarge).
    h, _ = make_handler(b"abc", content_length=str(srv.MAX_BODY_BYTES))
    # read() returns whatever is available without raising.
    assert h._read_body() == b"abc"


# --- _guard: error -> clean JSON response, no traceback leak -------------------

def test_guard_maps_value_error_to_400():
    h, sent = make_handler()

    def boom():
        int("not-an-int")  # ValueError, like a bad query/JSON numeric param

    h._guard(boom)
    assert sent["status"] == 400
    assert "bad request" in sent["obj"]["error"]


def test_guard_maps_keyerror_to_400():
    h, sent = make_handler()
    h._guard(lambda: {}["missing"])
    assert sent["status"] == 400


def test_guard_maps_body_too_large_to_413():
    h, sent = make_handler()

    def boom():
        raise srv.BodyTooLarge(123)

    h._guard(boom)
    assert sent["status"] == 413


def test_guard_maps_unexpected_to_500_without_leaking(capsys):
    h, sent = make_handler()

    def boom():
        raise RuntimeError("super secret internal detail")

    h._guard(boom)
    assert sent["status"] == 500
    # The client message must be generic — no internal text.
    assert sent["obj"]["error"] == "internal error"
    assert "secret" not in json.dumps(sent["obj"])


def test_guard_passes_through_success():
    h, sent = make_handler()
    h._guard(lambda: h._send_json({"ok": True}))
    assert sent["status"] == 200
    assert sent["obj"] == {"ok": True}


# --- _handle_audio path sanitisation -----------------------------------------

@pytest.mark.parametrize(
    "job,fname",
    [
        ("", "a.wav"),            # empty job
        ("job", ""),             # empty file
        ("job", "../secret"),    # traversal in file
        ("..", "a.wav"),         # traversal in job
        ("a/b", "a.wav"),        # slash in job
        ("job", "a/b.wav"),      # slash in file
        ("....", "..%2f"),       # junk
        ("job", "..\\evil"),     # backslash-dotdot still contains '..'
    ],
)
def test_handle_audio_rejects_bad_params(job, fname):
    h, sent = make_handler()
    h._handle_audio({"job": [job], "file": [fname]})
    assert sent["status"] == 400, (job, fname, sent)


def test_handle_audio_missing_job_dir_is_404_not_500(tmp_path, monkeypatch):
    # A well-formed but non-existent job resolves under JOBS and is served via
    # _send_file, which 404s for a missing file (no exception / no traceback).
    monkeypatch.setattr(srv, "JOBS", tmp_path)
    h, sent = make_handler()
    h._handle_audio({"job": ["deadbeef"], "file": ["s_0.wav"]})
    assert sent["status"] == 404


# --- _handle_vl_audio path sanitisation --------------------------------------

@pytest.mark.parametrize("rel", ["", "../server.py", "../../etc/passwd", "a/../../x"])
def test_handle_vl_audio_rejects_traversal(rel):
    h, sent = make_handler()
    h._handle_vl_audio({"path": [rel]})
    assert sent["status"] in (400, 403), (rel, sent)


def test_handle_vl_audio_outside_root_is_forbidden(tmp_path, monkeypatch):
    # A path with no ".." but that still escapes VOICELAB (absolute) is caught by
    # the is_relative_to guard, not the substring check.
    monkeypatch.setattr(srv, "VOICELAB", tmp_path / "voicelab")
    (tmp_path / "voicelab").mkdir()
    h, sent = make_handler()
    # Leading slash -> (VOICELAB / "/etc/hosts") resolves to /etc/hosts.
    h._handle_vl_audio({"path": ["/etc/hosts"]})
    assert sent["status"] == 403


def test_handle_vl_audio_serves_in_root(tmp_path, monkeypatch):
    vl = tmp_path / "voicelab"
    (vl / "library").mkdir(parents=True)
    clip = vl / "library" / "abc.wav"
    clip.write_bytes(b"RIFFfake")
    monkeypatch.setattr(srv, "VOICELAB", vl)
    captured = {}

    def _send_file(path, ctype=None):
        captured["path"] = Path(path)
        captured["ctype"] = ctype

    h, sent = make_handler()
    h._send_file = _send_file  # type: ignore[method-assign]
    h._handle_vl_audio({"path": ["library/abc.wav"]})
    assert captured["path"] == clip.resolve()
    assert captured["ctype"] == "audio/wav"


# --- /static/ traversal guard (the route logic in _route_get) -----------------

def test_static_guard_blocks_traversal():
    # Mirror the guard used in _route_get for /static/.
    static = srv.STATIC.resolve()
    escaped = (srv.STATIC / "../server.py").resolve()
    assert static not in escaped.parents  # would be rejected (403)
    legit = (srv.STATIC / "app.js").resolve()
    assert static in legit.parents        # allowed


# --- extract_excerpt input clamping ------------------------------------------

def _stub_textio(monkeypatch, text):
    """Make extract_excerpt's lazy `from readalong.textio import ...` return text."""
    import types
    mod = types.ModuleType("readalong.textio")
    mod.normalize_text = lambda s: s
    mod.read_input = lambda *a, **k: text
    monkeypatch.setitem(__import__("sys").modules, "readalong.textio", mod)


def test_extract_excerpt_clamps_negative_max_chars(monkeypatch):
    _stub_textio(monkeypatch, "Sentence one. Sentence two. Sentence three.")
    # A negative max_chars must not blow up the boundary math or yield garbage.
    out = srv.extract_excerpt(Path("x.txt"), 0, 0, -5)
    assert isinstance(out["excerpt"], str)
    assert out["full_chars"] == len("Sentence one. Sentence two. Sentence three.")
    assert len(out["excerpt"]) <= out["full_chars"]


def test_extract_excerpt_huge_max_chars_returns_full_text(monkeypatch):
    text = "Only a little text here."
    _stub_textio(monkeypatch, text)
    out = srv.extract_excerpt(Path("x.txt"), 0, 0, 10_000_000)
    assert out["excerpt"] == text
    assert out["full_chars"] == len(text)


def test_extract_excerpt_truncates_on_sentence_boundary(monkeypatch):
    text = "First sentence here. Second sentence follows. Third one trails off"
    _stub_textio(monkeypatch, text)
    out = srv.extract_excerpt(Path("x.txt"), 0, 0, 40)
    # Should cut back to a sentence end, not mid-word, and stay within text.
    assert out["excerpt"]
    assert out["excerpt"] in text
    assert out["excerpt"].endswith((".", "!", "?")) or len(out["excerpt"]) <= 40


# --- _handle_sample input validation -----------------------------------------

def _post_json(handler_method_name, payload):
    body = json.dumps(payload).encode()
    h, sent = make_handler(body)
    getattr(h, handler_method_name)()
    return sent


def test_handle_sample_unknown_model_is_400():
    sent = _post_json("_handle_sample", {"model": "nope", "voice": "v", "text": "hi"})
    assert sent["status"] == 400
    assert sent["obj"]["error"] == "unknown model"


def test_handle_sample_missing_voice_is_400():
    sent = _post_json("_handle_sample", {"model": "debug", "voice": "", "text": "hi"})
    assert sent["status"] == 400


def test_handle_sample_missing_text_is_400():
    sent = _post_json("_handle_sample", {"model": "debug", "voice": "tone-a", "text": "   "})
    assert sent["status"] == 400


def test_handle_sample_bad_speed_is_guarded(monkeypatch):
    # A non-numeric speed reaches float() and raises ValueError; the do_POST
    # guard turns that into a 400. We invoke through _guard to mirror routing.
    body = json.dumps({"model": "debug", "voice": "tone-a", "text": "hi", "speed": "fast"}).encode()
    h, sent = make_handler(body)
    h._guard(h._handle_sample)
    assert sent["status"] == 400


def test_handle_sample_invalid_json_is_400():
    h, sent = make_handler(b"{not json")
    h._handle_sample()
    assert sent["status"] == 400
    assert sent["obj"]["error"] == "invalid JSON"


def test_handle_sample_calls_run_sample_for_valid_input(monkeypatch):
    called = {}

    def fake_run_sample(model, voice, text, preset, speed):
        called.update(model=model["id"], voice=voice, text=text, preset=preset, speed=speed)
        return {"ok": True, "job": "abc"}

    monkeypatch.setattr(srv, "run_sample", fake_run_sample)
    sent = _post_json("_handle_sample", {
        "model": "debug", "voice": "tone-a", "text": "Hello there.",
        "preset": "calm", "speed": 0.9,
    })
    assert sent["status"] == 200
    assert sent["obj"]["ok"] is True
    assert called["voice"] == "tone-a"
    assert called["preset"] == "calm"


def test_handle_sample_truncates_long_text(monkeypatch):
    captured = {}

    def fake_run_sample(model, voice, text, preset, speed):
        captured["len"] = len(text)
        return {"ok": True}

    monkeypatch.setattr(srv, "run_sample", fake_run_sample)
    _post_json("_handle_sample", {
        "model": "debug", "voice": "tone-a", "text": "x" * 9000,
    })
    assert captured["len"] == 4000  # clamped to the argv-safe cap


# --- _handle_voices_generate input validation --------------------------------

def test_voices_generate_requires_text():
    sent = _post_json("_handle_voices_generate", {"prompt": "warm narrator", "text": ""})
    assert sent["status"] == 400
    assert sent["obj"]["error"] == "sample text required"


def test_voices_generate_clamps_n_and_temp(monkeypatch):
    # With valid text we must NOT actually start the inference server. Stub it to
    # fail fast (503) *after* the int/float clamping has happened without raising.
    monkeypatch.setattr(srv, "ensure_inference_server", lambda *a, **k: False)
    # Out-of-range / garbage-but-coercible values must clamp, not raise.
    sent = _post_json("_handle_voices_generate", {
        "text": "Say this please.", "n": 999, "temperature": 5.0,
    })
    # Got past validation/clamping to the (stubbed-down) server start -> 503.
    assert sent["status"] == 503


def test_voices_generate_bad_n_is_guarded():
    # n="abc" -> int() raises; the routing guard maps it to 400.
    body = json.dumps({"text": "hi", "n": "abc"}).encode()
    h, sent = make_handler(body)
    h._guard(h._handle_voices_generate)
    assert sent["status"] == 400


# --- run_sample: unavailable model short-circuits before any subprocess -------

def test_run_sample_unavailable_model_no_subprocess(monkeypatch):
    monkeypatch.setattr(srv, "model_availability",
                        lambda m: {"available": False, "reason": "not installed"})

    def explode(*a, **k):  # must never be called
        raise AssertionError("subprocess.run must not run for an unavailable model")

    monkeypatch.setattr(srv.subprocess, "run", explode)
    out = srv.run_sample(srv.MODELS[1], "Chelsie", "hi", "audiobook", 0.0)
    assert out == {"ok": False, "error": "not installed"}


def test_run_sample_reports_nonzero_exit(monkeypatch, tmp_path):
    monkeypatch.setattr(srv, "model_availability", lambda m: {"available": True, "reason": ""})
    monkeypatch.setattr(srv, "JOBS", tmp_path)

    class _Proc:
        returncode = 1
        stdout = ""
        stderr = "boom: model failed\nsecond line"

    monkeypatch.setattr(srv.subprocess, "run", lambda *a, **k: _Proc())
    out = srv.run_sample(srv.MODELS[0], "tone-a", "hi", "audiobook", 0.0)
    assert out["ok"] is False
    assert "boom: model failed" in out["error"]


# --- voice library: atomic write + concurrency (Pass2 deep) ------------------

def _use_tmp_library(monkeypatch, tmp_path):
    """Point the voice library at a fresh tmp dir and return (VL_INDEX, VL_LIB)."""
    lib = tmp_path / "library"
    lib.mkdir(parents=True)
    monkeypatch.setattr(srv, "VOICELAB", tmp_path)
    monkeypatch.setattr(srv, "VL_LIB", lib)
    monkeypatch.setattr(srv, "VL_INDEX", lib / "voices.json")
    return lib / "voices.json", lib


def test_write_voices_is_atomic_no_partial_file(monkeypatch, tmp_path):
    # os.replace must swap the index in one step and leave no .tmp behind.
    index, lib = _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"id": "a", "name": "One"}])
    assert json.loads(index.read_text()) == [{"id": "a", "name": "One"}]
    # No stray temp file left in the library dir.
    assert not list(lib.glob("*.tmp"))


def test_write_voices_overwrite_round_trips(monkeypatch, tmp_path):
    index, _ = _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"id": "a"}])
    srv.write_voices([{"id": "a"}, {"id": "b"}])
    assert [v["id"] for v in srv.load_voices()] == ["a", "b"]


def test_load_voices_tolerates_corrupt_index(monkeypatch, tmp_path):
    index, _ = _use_tmp_library(monkeypatch, tmp_path)
    index.write_text("{ this is not valid json")
    assert srv.load_voices() == []


def test_concurrent_saves_do_not_lose_updates(monkeypatch, tmp_path):
    """Many threads each append one voice; the lock must serialize the
    read-modify-write so every voice survives (no lost updates)."""
    import threading as _t

    _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([])

    def add(i):
        with srv._VOICES_LOCK:
            voices = srv.load_voices()
            voices.append({"id": f"v{i}", "name": f"n{i}"})
            srv.write_voices(voices)

    threads = [_t.Thread(target=add, args=(i,)) for i in range(50)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    ids = {v["id"] for v in srv.load_voices()}
    assert ids == {f"v{i}" for i in range(50)}


def test_voices_lock_is_reentrant():
    # An RLock lets the same thread re-acquire (handlers may nest helpers).
    assert srv._VOICES_LOCK.acquire(blocking=False)
    try:
        assert srv._VOICES_LOCK.acquire(blocking=False)
        srv._VOICES_LOCK.release()
    finally:
        srv._VOICES_LOCK.release()


# --- _handle_voices_delete: robustness + safe unlink -------------------------

def test_delete_missing_voice_is_404(monkeypatch, tmp_path):
    _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"id": "keep", "clip": "keep.wav"}])
    sent = _post_json("_handle_voices_delete", {"id": "ghost"})
    assert sent["status"] == 404


def test_delete_removes_voice_and_clip(monkeypatch, tmp_path):
    _index, lib = _use_tmp_library(monkeypatch, tmp_path)
    (lib / "abc.wav").write_bytes(b"RIFFfake")
    srv.write_voices([{"id": "abc", "name": "X", "clip": "abc.wav"}])
    sent = _post_json("_handle_voices_delete", {"id": "abc"})
    assert sent["status"] == 200 and sent["obj"]["ok"] is True
    assert not (lib / "abc.wav").exists()
    assert srv.load_voices() == []


def test_delete_tolerates_entry_without_clip(monkeypatch, tmp_path):
    # A malformed index entry missing "clip" must not raise (was v["clip"]).
    _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"id": "noclip", "name": "X"}])
    sent = _post_json("_handle_voices_delete", {"id": "noclip"})
    assert sent["status"] == 200
    assert srv.load_voices() == []


def test_delete_tolerates_sibling_entry_without_id(monkeypatch, tmp_path):
    # A sibling entry without "id" must not raise a KeyError during lookup.
    _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"name": "broken"}, {"id": "good", "clip": "g.wav"}])
    sent = _post_json("_handle_voices_delete", {"id": "good"})
    assert sent["status"] == 200
    assert [v.get("id") for v in srv.load_voices()] == [None]


def test_delete_will_not_unlink_outside_library(monkeypatch, tmp_path):
    # A hand-edited/malicious clip path must not delete files outside VL_LIB.
    _index, lib = _use_tmp_library(monkeypatch, tmp_path)
    victim = tmp_path / "victim.wav"
    victim.write_bytes(b"important")
    srv.write_voices([{"id": "evil", "name": "X", "clip": "../victim.wav"}])
    sent = _post_json("_handle_voices_delete", {"id": "evil"})
    assert sent["status"] == 200
    assert victim.exists()  # the traversal was refused; file survives
    assert srv.load_voices() == []


# --- _handle_voices_rename: robustness ---------------------------------------

def test_rename_updates_name(monkeypatch, tmp_path):
    _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"id": "a", "name": "Old", "clip": "a.wav"}])
    sent = _post_json("_handle_voices_rename", {"id": "a", "name": "  New  "})
    assert sent["status"] == 200
    assert sent["obj"]["voice"]["name"] == "New"
    assert srv.load_voices()[0]["name"] == "New"


def test_rename_empty_name_is_400(monkeypatch, tmp_path):
    _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"id": "a", "name": "Old", "clip": "a.wav"}])
    sent = _post_json("_handle_voices_rename", {"id": "a", "name": "   "})
    assert sent["status"] == 400
    assert srv.load_voices()[0]["name"] == "Old"


def test_rename_tolerates_sibling_without_id(monkeypatch, tmp_path):
    _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"name": "broken"}, {"id": "a", "name": "Old", "clip": "a.wav"}])
    sent = _post_json("_handle_voices_rename", {"id": "a", "name": "New"})
    assert sent["status"] == 200


# --- _handle_narrate: robust voice lookup ------------------------------------

def test_narrate_unknown_voice_is_404_with_broken_sibling(monkeypatch, tmp_path):
    # Lookup uses .get("id"); a sibling entry without "id" must not raise.
    _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"name": "broken"}])
    sent = _post_json("_handle_narrate", {"voice_id": "missing", "text": "hi"})
    assert sent["status"] == 404


def test_narrate_voice_without_clip_is_rejected(monkeypatch, tmp_path):
    # A voice missing its clip must be rejected cleanly, not raise on v["clip"].
    _use_tmp_library(monkeypatch, tmp_path)
    srv.write_voices([{"id": "a", "name": "X", "ref_text": "hello"}])  # no clip
    sent = _post_json("_handle_narrate", {"voice_id": "a", "text": "hi"})
    assert sent["status"] == 400


# --- spawn_inference_server: serialized, no duplicate spawn -------------------

def test_spawn_inference_noop_when_already_up(monkeypatch):
    monkeypatch.setattr(srv, "_infer_up", lambda: True)

    def explode(*a, **k):
        raise AssertionError("must not Popen when the server is already up")

    monkeypatch.setattr(srv.subprocess, "Popen", explode)
    srv.spawn_inference_server()  # returns without spawning


def test_concurrent_spawn_starts_inference_server_once(monkeypatch, tmp_path):
    """When the server is down, concurrent callers must fork exactly one
    process — the lock + poll() check serialize the spawn."""
    import threading as _t

    # spawn opens VOICELAB/_infer_server.log; keep that write inside tmp.
    monkeypatch.setattr(srv, "VOICELAB", tmp_path)
    monkeypatch.setattr(srv, "_infer_proc", None)
    # First call sees it down; once a (fake) proc exists and is alive, _infer_up
    # reports True so later callers short-circuit.
    spawned = []

    class _FakeProc:
        def poll(self):
            return None  # still running

    def fake_up():
        return bool(spawned)

    def fake_popen(*a, **k):
        proc = _FakeProc()
        spawned.append(proc)
        return proc

    monkeypatch.setattr(srv, "_infer_up", fake_up)
    monkeypatch.setattr(srv.subprocess, "Popen", fake_popen)

    barrier = _t.Barrier(10)

    def go():
        barrier.wait()
        srv.spawn_inference_server()

    threads = [_t.Thread(target=go) for _ in range(10)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    assert len(spawned) == 1, f"expected one spawn, got {len(spawned)}"
    # Don't leave the fake proc in module state (the atexit terminate() hook
    # would choke on it); monkeypatch restores the real None after the test.
    monkeypatch.setattr(srv, "_infer_proc", None)
