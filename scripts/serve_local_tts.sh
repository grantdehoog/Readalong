#!/usr/bin/env bash
#
# Start the local MLX TTS server for the Readalong Apple TV app.
#
# Serves the "good" Qwen3-TTS models on this Mac over the LAN, so the app generates audiobooks for
# free (no DashScope credits). The app defaults to this Mac; just keep this running while you generate.
#
#   - binds 0.0.0.0 so the Apple TV (same Wi-Fi) can reach it
#   - preloads CustomVoice (US presets: serena/aiden) + VoiceDesign (UK presets, designed voices)
#     + the small text-clean LLM (Qwen3.5-4B-4bit) that powers POST /v1/clean
#   - `caffeinate` keeps the Mac awake while it serves (sleep would stall a render)
#
# Usage:  scripts/serve_local_tts.sh [port]    (default port 8123)
set -euo pipefail

PORT="${1:-8123}"
cd "$(dirname "$0")/.."

# Prefer the project's MLX venv; fall back to `uv run` if it isn't there.
if [ -x ".venv314/bin/python" ]; then
  PY=(.venv314/bin/python)
else
  PY=(uv run python)
fi

IP="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo '<your-mac-ip>')"
echo "────────────────────────────────────────────────────────────"
echo "Readalong local TTS server"
echo "  In the app → Create → Generation backend → This Mac, set:"
echo "      http://${IP}:${PORT}"
echo "  (the app already defaults to http://192.168.4.216:${PORT})"
echo "  Keep this window open while you generate. Ctrl-C to stop."
echo "────────────────────────────────────────────────────────────"

# caffeinate -s: prevent system sleep while the server runs (only on AC; harmless otherwise).
exec caffeinate -s "${PY[@]}" scripts/tts_server.py \
  --host 0.0.0.0 --port "${PORT}" --preload customvoice voicedesign llm
