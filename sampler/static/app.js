"use strict";

// ---- State -------------------------------------------------------------
const state = {
  voicelab: null,      // { available, reason, design_models, base_voice, sample_text }
  voices: [],          // saved library voices
  selected: null,      // currently selected voice for narration { id, name, ... }
};

// Cumulative "Take" counter — climbs across every Generate click this session.
let takeCounter = 0;

const $ = (id) => document.getElementById(id);

// ---- Init --------------------------------------------------------------
async function init() {
  let cfg;
  try {
    cfg = await (await fetch("/api/config")).json();
  } catch (e) {
    $("designNote").textContent = "Could not reach the server — is it running?";
    $("designNote").style.color = "var(--danger)";
    return;
  }
  state.voicelab = cfg.voicelab || null;

  initCreate();
  wireNarrate();
  $("refreshVoices").addEventListener("click", loadVoices);

  await loadVoices();
}

// ---- § 1 — Your voices -------------------------------------------------
async function loadVoices() {
  const grid = $("voiceGrid");
  try {
    const data = await (await fetch("/api/voices")).json();
    state.voices = data.voices || [];
  } catch (e) {
    state.voices = [];
  }
  grid.innerHTML = "";
  $("voicesEmpty").hidden = state.voices.length > 0;

  for (const v of state.voices) grid.appendChild(voiceCard(v));

  // If the selected voice was deleted, clear the narrate selection.
  if (state.selected && !state.voices.some((v) => v.id === state.selected.id)) {
    state.selected = null;
    syncNarrateSelection();
  }
}

function voiceCard(v) {
  const card = document.createElement("div");
  card.className = "voice-card" + (state.selected && state.selected.id === v.id ? " selected" : "");
  card.dataset.id = v.id;

  const badge = v.source === "uploaded"
    ? `<span class="vc-badge upload">🎤 Uploaded</span>`
    : `<span class="vc-badge designed">🎛 Designed</span>`;

  const provenance = v.source === "designed"
    ? `<div class="vc-model">${esc(v.model || "")}</div>
       ${v.prompt ? `<div class="vc-prompt">${esc(v.prompt)}</div>` : ""}`
    : (v.ref_text ? `<div class="vc-prompt">“${esc(v.ref_text)}”</div>` : "");

  card.innerHTML = `
    <div class="vc-head">
      <span class="vc-name">${esc(v.name)}</span>
      ${badge}
    </div>
    ${provenance}
    <audio controls preload="metadata" src="${esc(v.clip_url)}"></audio>
    <div class="vc-actions">
      <button class="primary-btn sm" type="button" data-act="use">Use to narrate</button>
      <button class="ghost-btn" type="button" data-act="rename">Rename</button>
      <button class="ghost-btn" type="button" data-act="delete">Delete</button>
    </div>`;

  card.querySelector('[data-act="use"]').addEventListener("click", () => selectVoice(v));
  card.querySelector('[data-act="rename"]').addEventListener("click", () => renameVoice(v));
  card.querySelector('[data-act="delete"]').addEventListener("click", () => deleteVoice(v));
  return card;
}

function selectVoice(v) {
  state.selected = v;
  syncNarrateSelection();
  document.querySelectorAll("#voiceGrid .voice-card").forEach((el) =>
    el.classList.toggle("selected", el.dataset.id === v.id));
  $("narratePanel").scrollIntoView({ behavior: "smooth", block: "start" });
}

async function renameVoice(v) {
  const name = (prompt("Rename voice", v.name) || "").trim();
  if (!name || name === v.name) return;
  try {
    const res = await fetch("/api/voices/rename", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ id: v.id, name }),
    });
    const data = await res.json();
    if (!data.ok) throw new Error(data.error || "rename failed");
    await loadVoices();
  } catch (e) {
    alert("Could not rename: " + e.message);
  }
}

async function deleteVoice(v) {
  if (!confirm(`Delete “${v.name}”? This can't be undone.`)) return;
  try {
    const res = await fetch("/api/voices/delete", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ id: v.id }),
    });
    const data = await res.json();
    if (!data.ok) throw new Error(data.error || "delete failed");
    await loadVoices();
  } catch (e) {
    alert("Could not delete: " + e.message);
  }
}

// ---- § 2 — Create a voice ----------------------------------------------
function initCreate() {
  const vl = state.voicelab;

  // Segmented Design / Upload toggle.
  const seg = $("createSeg");
  seg.querySelectorAll("button").forEach((b) => {
    b.addEventListener("click", () => {
      seg.querySelectorAll("button").forEach((x) => x.classList.toggle("on", x === b));
      const mode = b.dataset.mode;
      $("designMode").hidden = mode !== "design";
      $("uploadMode").hidden = mode !== "upload";
    });
  });

  // Design mode setup.
  if (!vl || !vl.available) {
    const msg = $("designUnavailable");
    msg.hidden = false;
    msg.textContent = (vl && vl.reason) || "Voice design is unavailable.";
    $("designFields").hidden = true;
  } else {
    const sel = $("designModel");
    sel.innerHTML = "";
    for (const m of vl.design_models || []) {
      const opt = document.createElement("option");
      opt.value = m.id;
      opt.textContent = m.blurb ? `${m.name} — ${m.blurb}` : m.name;
      sel.appendChild(opt);
    }
    $("designPrompt").value = vl.base_voice || "";
    $("designText").value = vl.sample_text || "";
    $("designMode").addEventListener("submit", generateCandidates);

    // Variation slider — keep the readout in sync.
    const temp = $("designTemp");
    const tempOut = $("designTempOut");
    const syncTemp = () => { tempOut.textContent = Number(temp.value).toFixed(2); };
    temp.addEventListener("input", syncTemp);
    syncTemp();

    // Description chips — append the attribute to the prompt on tap.
    $("promptChips").querySelectorAll(".chip").forEach((chip) => {
      chip.addEventListener("click", () => appendPromptWord(chip.dataset.word));
    });
  }

  // Upload mode setup (works even when design models are unavailable).
  $("uploadMode").addEventListener("submit", uploadVoice);
  initRecord();
}

// Append an attribute word to the description, comma-separated, no dupes.
function appendPromptWord(word) {
  const ta = $("designPrompt");
  const cur = ta.value.trim();
  const parts = cur ? cur.split(",").map((p) => p.trim()).filter(Boolean) : [];
  if (parts.some((p) => p.toLowerCase() === word.toLowerCase())) { ta.focus(); return; }
  ta.value = cur ? `${cur.replace(/[,\s]+$/, "")}, ${word}` : word;
  ta.focus();
}

async function generateCandidates(e) {
  e.preventDefault();
  const model = $("designModel").value;
  const prompt = $("designPrompt").value.trim();
  const text = $("designText").value.trim();
  const n = Math.max(1, Math.min(6, parseInt($("designN").value, 10) || 3));
  const temperature = Number($("designTemp").value);
  if (!text) { flashNote("designNote", "Add some sample text first.", "warn"); return; }

  const btn = $("designGenBtn");
  btn.disabled = true;
  btn.textContent = "Generating…";
  const note = $("designNote");
  note.style.color = "";
  note.textContent = `Generating ${n} voice${n > 1 ? "s" : ""}… this can take up to a minute.`;

  try {
    const res = await fetch("/api/voices/generate", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ model, prompt, text, n, temperature }),
    });
    const data = await res.json();
    if (!data.ok) throw new Error(data.error || "generation failed");
    const grid = $("candidateGrid");
    // Climb the cumulative counter so labels never restart at "Take 1", and
    // prepend each card so the highest-numbered take in the batch sits on top.
    for (const c of data.candidates || []) grid.prepend(candidateCard(c, ++takeCounter));
    note.textContent = `Generated ${(data.candidates || []).length} candidate(s) — name and save the ones you like.`;
  } catch (err) {
    note.textContent = "⚠ " + err.message;
    note.style.color = "var(--danger)";
  } finally {
    btn.disabled = false;
    btn.textContent = "Generate candidates";
  }
}

function candidateCard(c, takeNo) {
  const el = document.createElement("div");
  el.className = "result-card";
  // Override the server's per-batch label with a session-cumulative take number.
  const label = takeNo ? `Take ${takeNo}` : (c.label || "Candidate");
  el.innerHTML = `
    <div class="rc-head"><span class="rc-model">${esc(label)}</span></div>
    <audio controls preload="metadata" src="${esc(c.url)}"></audio>
    <div class="cand-save">
      <input type="text" class="cand-name" placeholder="Name this voice…" autocomplete="off" />
      <button class="ghost-btn" type="button">Save voice</button>
    </div>
    <div class="rc-err" hidden></div>`;

  const nameInput = el.querySelector(".cand-name");
  const saveBtn = el.querySelector("button");
  const errEl = el.querySelector(".rc-err");

  saveBtn.addEventListener("click", async () => {
    const name = nameInput.value.trim();
    errEl.hidden = true;
    if (!name) { errEl.hidden = false; errEl.textContent = "⚠ Give the voice a name first."; return; }
    saveBtn.disabled = true;
    saveBtn.textContent = "Saving…";
    try {
      const res = await fetch("/api/voices/save", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          name,
          candidate_id: c.candidate_id,
          model: c.model,
          prompt: c.prompt,
          ref_text: c.ref_text,
        }),
      });
      const data = await res.json();
      if (!data.ok) throw new Error(data.error || "save failed");
      // Mark this candidate as saved and refresh the library.
      el.classList.add("saved");
      el.querySelector(".cand-save").innerHTML = `<span class="cand-done">✓ Saved to Your voices</span>`;
      await loadVoices();
    } catch (err) {
      errEl.hidden = false;
      errEl.textContent = "⚠ " + err.message;
      saveBtn.disabled = false;
      saveBtn.textContent = "Save voice";
    }
  });

  return el;
}

async function uploadVoice(e) {
  e.preventDefault();
  const name = $("uploadName").value.trim();
  const refText = $("uploadRefText").value.trim();

  // The clip is either a recorded WAV blob or a chosen file, depending on source.
  let blob, filename;
  if (rec.source === "record") {
    if (!rec.wav) { flashNote("uploadNote", "Record a clip first.", "warn"); return; }
    blob = rec.wav;
    filename = "mic-recording.wav";
  } else {
    const file = $("uploadFile").files[0];
    if (!file) { flashNote("uploadNote", "Choose an audio file first.", "warn"); return; }
    blob = file;
    filename = file.name;
  }
  if (!name) { flashNote("uploadNote", "Give the voice a name.", "warn"); return; }
  if (!refText) { flashNote("uploadNote", "A transcript is required so we can clone the voice.", "warn"); return; }

  const btn = $("uploadBtn");
  btn.disabled = true;
  btn.textContent = "Uploading…";
  const note = $("uploadNote");
  note.style.color = "";
  note.textContent = "Uploading…";

  try {
    const q = new URLSearchParams({ name, ref_text: refText, filename });
    const res = await fetch("/api/voices/upload?" + q.toString(), {
      method: "POST",
      body: blob,
    });
    const data = await res.json();
    if (!data.ok) throw new Error(data.error || "upload failed");
    note.textContent = `Saved “${data.voice.name}” to Your voices.`;
    $("uploadFile").value = "";
    $("uploadName").value = "";
    $("uploadRefText").value = "";
    resetRecording();
    await loadVoices();
  } catch (err) {
    note.textContent = "⚠ " + err.message;
    note.style.color = "var(--danger)";
  } finally {
    btn.disabled = false;
    btn.textContent = "Save voice";
  }
}

// ---- Microphone recording (Upload › Record) ----------------------------
// Capture PCM via the Web Audio API and encode a 16-bit WAV at the
// AudioContext's NATIVE sample rate; the server's cloner resamples.
const rec = {
  source: "record",   // "record" | "file"
  wav: null,          // last recorded WAV Blob
  url: null,          // object URL for the preview <audio>
  stream: null, ctx: null, proc: null, src: null, chunks: null,
  timer: null, startedAt: 0,
};

function initRecord() {
  // Source toggle: Record vs. Choose a file.
  const seg = $("uploadSourceSeg");
  seg.querySelectorAll("button").forEach((b) => {
    b.addEventListener("click", () => {
      seg.querySelectorAll("button").forEach((x) => x.classList.toggle("on", x === b));
      rec.source = b.dataset.source;
      $("recordSource").hidden = rec.source !== "record";
      $("fileSource").hidden = rec.source !== "file";
    });
  });

  $("recordBtn").addEventListener("click", beginRecording);
  $("stopBtn").addEventListener("click", endRecording);
  $("reRecordBtn").addEventListener("click", () => { resetRecording(); beginRecording(); });
}

// Idempotently release everything a recording session can hold open: the
// elapsed timer, the captured object URL, and any still-live mic stream /
// AudioContext graph. Safe to call when nothing is active.
function teardownRecording() {
  if (rec.timer) { clearInterval(rec.timer); rec.timer = null; }
  if (rec.url) { URL.revokeObjectURL(rec.url); rec.url = null; }
  if (rec.proc) { try { rec.proc.disconnect(); } catch {} }
  if (rec.src) { try { rec.src.disconnect(); } catch {} }
  if (rec.stream) rec.stream.getTracks().forEach((t) => t.stop());
  if (rec.ctx && rec.ctx.state !== "closed") { try { rec.ctx.close(); } catch {} }
  rec.ctx = rec.proc = rec.src = rec.stream = null;
}

async function beginRecording() {
  const status = $("recordStatus");
  status.style.color = "";
  // Tear down anything still live from a prior take before starting fresh.
  // The "● Record again" button re-runs beginRecording directly (it doesn't go
  // through resetRecording), so without this the previous object URL, mic
  // stream, AudioContext and timer would all leak on a second recording.
  teardownRecording();
  try {
    rec.stream = await navigator.mediaDevices.getUserMedia({ audio: true });
  } catch (err) {
    const denied = err && (err.name === "NotAllowedError" || err.name === "SecurityError");
    status.textContent = denied
      ? "⚠ Microphone access was blocked. Allow mic access in your browser, then try again — or use “Choose a file”."
      : "⚠ Couldn't start recording: " + (err && err.message ? err.message : "no microphone found");
    status.style.color = "var(--danger)";
    return;
  }

  rec.ctx = new AudioContext();
  rec.src = rec.ctx.createMediaStreamSource(rec.stream);
  rec.proc = rec.ctx.createScriptProcessor(4096, 1, 1);
  rec.chunks = [];
  rec.proc.onaudioprocess = (e) => rec.chunks.push(new Float32Array(e.inputBuffer.getChannelData(0)));
  rec.src.connect(rec.proc);
  rec.proc.connect(rec.ctx.destination);

  // UI: hide Record, show Stop + a live elapsed timer.
  $("recordBtn").hidden = true;
  $("stopBtn").hidden = false;
  $("recordPreview").hidden = true;
  $("recordBox").classList.add("recording");
  rec.startedAt = Date.now();
  const tick = () => {
    const s = (Date.now() - rec.startedAt) / 1000;
    status.textContent = `● Recording… ${s.toFixed(1)}s  (aim for 5–15s)`;
  };
  tick();
  rec.timer = setInterval(tick, 100);
}

function endRecording() {
  if (rec.timer) { clearInterval(rec.timer); rec.timer = null; }

  // Stop the graph and the mic, then flatten the captured PCM into one buffer.
  if (rec.proc) rec.proc.disconnect();
  if (rec.src) rec.src.disconnect();
  if (rec.stream) rec.stream.getTracks().forEach((t) => t.stop());

  const sr = rec.ctx ? rec.ctx.sampleRate : 44100;
  const len = rec.chunks.reduce((a, c) => a + c.length, 0);
  const pcm = new Float32Array(len);
  let o = 0;
  for (const c of rec.chunks) { pcm.set(c, o); o += c.length; }
  if (rec.ctx) rec.ctx.close();
  rec.ctx = rec.proc = rec.src = rec.stream = null;

  rec.wav = encodeWav(pcm, sr);
  if (rec.url) URL.revokeObjectURL(rec.url);
  rec.url = URL.createObjectURL(rec.wav);

  // UI: show the preview + Re-record, reset the Record button.
  $("recordAudio").src = rec.url;
  $("recordPreview").hidden = false;
  $("recordBtn").hidden = false;
  $("recordBtn").textContent = "● Record again";
  $("stopBtn").hidden = true;
  $("recordBox").classList.remove("recording");
  const status = $("recordStatus");
  status.style.color = "";
  status.textContent = `Recorded ${(len / sr).toFixed(1)}s — keep it, or re-record.`;
}

function resetRecording() {
  teardownRecording();   // clears timer + object URL, and any live mic/graph
  rec.wav = null;
  rec.chunks = null;
  $("recordAudio").removeAttribute("src");
  $("recordPreview").hidden = true;
  $("recordBtn").hidden = false;
  $("recordBtn").textContent = "● Record";
  $("stopBtn").hidden = true;
  $("recordBox").classList.remove("recording");
  const status = $("recordStatus");
  status.style.color = "";
  status.textContent = "Aim for a clear 5–15s clip in a quiet room.";
}

function encodeWav(samples, sr) {
  const buf = new ArrayBuffer(44 + samples.length * 2), v = new DataView(buf);
  const w = (off, s) => { for (let i = 0; i < s.length; i++) v.setUint8(off + i, s.charCodeAt(i)); };
  w(0, "RIFF"); v.setUint32(4, 36 + samples.length * 2, true); w(8, "WAVE"); w(12, "fmt ");
  v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 1, true);
  v.setUint32(24, sr, true); v.setUint32(28, sr * 2, true); v.setUint16(32, 2, true); v.setUint16(34, 16, true);
  w(36, "data"); v.setUint32(40, samples.length * 2, true);
  let off = 44; for (let i = 0; i < samples.length; i++) { let s = Math.max(-1, Math.min(1, samples[i])); v.setInt16(off, s < 0 ? s * 0x8000 : s * 0x7fff, true); off += 2; }
  return new Blob([v], { type: "audio/wav" });
}

// ---- § 3 — Narrate -----------------------------------------------------
function wireNarrate() {
  const vl = state.voicelab;
  if (vl && vl.sample_text) $("narrateText").value = vl.sample_text;
  $("narrateBtn").addEventListener("click", narrate);

  // Narration needs the inference models; disable when unavailable.
  if (!vl || !vl.available) {
    $("narrateBtn").disabled = true;
    $("narrateNote").textContent = (vl && vl.reason) || "Narration is unavailable — the voice models aren't loaded.";
  }
  syncNarrateSelection();
}

function syncNarrateSelection() {
  const vl = state.voicelab;
  const sel = state.selected;
  const labelEl = $("narrateSelected");
  const btn = $("narrateBtn");
  const note = $("narrateNote");

  if (sel) {
    labelEl.innerHTML = `Narrating in <strong>${esc(sel.name)}</strong>`;
    labelEl.classList.add("active");
  } else {
    labelEl.innerHTML = `No voice selected — pick one from <strong>Your voices</strong> above.`;
    labelEl.classList.remove("active");
  }

  // Button enabled only when a voice is picked AND the models are available.
  if (!vl || !vl.available) {
    btn.disabled = true;
    return;
  }
  btn.disabled = !sel;
  note.textContent = sel ? `Take added below each time you narrate.` : "Select a voice above first.";
}

async function narrate() {
  const sel = state.selected;
  if (!sel) { flashNote("narrateNote", "Select a voice above first.", "warn"); return; }
  const text = $("narrateText").value.trim();
  if (!text) { flashNote("narrateNote", "Add some text to narrate.", "warn"); return; }

  const btn = $("narrateBtn");
  btn.disabled = true;
  btn.textContent = "Narrating…";

  const card = makeTakeCard(sel.name);
  $("narrateTakes").prepend(card.el);
  try {
    const res = await fetch("/api/narrate", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ voice_id: sel.id, text }),
    });
    const data = await res.json();
    card.fill(data);
  } catch (err) {
    card.fill({ error: err.message });
  } finally {
    btn.disabled = false;
    btn.textContent = "Narrate in this voice";
  }
}

function makeTakeCard(voiceName) {
  const el = document.createElement("div");
  el.className = "result-card";
  el.innerHTML = `
    <div class="rc-head"><span class="rc-model">${esc(voiceName)}</span></div>
    <div class="rc-body"><div class="rc-pending"><span class="spinner"></span> narrating…</div></div>`;

  function fill(data) {
    const body = el.querySelector(".rc-body");
    if (!data || !data.ok) {
      body.innerHTML = `<div class="rc-err">⚠ ${esc((data && data.error) || "narration failed")}</div>`;
      return;
    }
    body.innerHTML = `<audio controls preload="metadata" src="${esc(data.url)}"></audio>`;
  }
  return { el, fill };
}

// ---- utils -------------------------------------------------------------
function flashNote(id, msg, kind) {
  const note = $(id);
  const prev = note.textContent;
  const prevColor = note.style.color;
  note.textContent = msg;
  note.style.color = kind === "danger" ? "var(--danger)" : "var(--warn)";
  setTimeout(() => { note.textContent = prev; note.style.color = prevColor; }, 2600);
}

function esc(s) {
  return String(s).replace(/[&<>"']/g, (c) =>
    ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

// Surface any unexpected init failure instead of letting it become a silent
// unhandled promise rejection (e.g. a later setup step throwing).
init().catch((e) => {
  const note = $("designNote");
  if (note) {
    note.textContent = "⚠ Voice Lab failed to start: " + (e && e.message ? e.message : e);
    note.style.color = "var(--danger)";
  }
});
