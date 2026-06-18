"use strict";

// ---- State -------------------------------------------------------------
const state = {
  models: [],
  presets: [],
  docId: null,
  modelId: null,
  voices: new Map(), // model id -> { list:[{value,on}] }
  preset: "audiobook",
  speed: 0,
};

const DEFAULT_TEXT =
  "Call me Ishmael. Some years ago—never mind how long precisely—having little or no money in my purse, " +
  "and nothing particular to interest me on shore, I thought I would sail about a little and see the watery part of the world. " +
  "It is a way I have of driving off the spleen and regulating the circulation.";

const $ = (id) => document.getElementById(id);

// ---- Init --------------------------------------------------------------
async function init() {
  $("excerpt").value = DEFAULT_TEXT;
  updateExcerptCount();

  try {
    const cfg = await (await fetch("/api/config")).json();
    state.models = cfg.models;
    state.presets = cfg.presets;
  } catch (e) {
    $("actionNote").textContent = "Could not reach the server — is it running?";
    return;
  }

  renderModels();
  renderPresets();

  // Default to the first available *real* model (so users hear speech, not the debug
  // tone) — fall back to debug only if no real backend is ready.
  const firstReal =
    state.models.find((m) => m.available && m.id !== "debug") ||
    state.models.find((m) => m.available) ||
    state.models[0];
  if (firstReal) selectModel(firstReal.id);

  wireSpeed();
  wireSource();
  wireCustomVoice();
  $("renderBtn").addEventListener("click", renderSamples);
  $("clearBtn").addEventListener("click", () => {
    $("resultGrid").innerHTML = "";
    $("resultsPanel").hidden = true;
  });
  $("excerpt").addEventListener("input", updateExcerptCount);
}

// ---- Models ------------------------------------------------------------
function renderModels() {
  const grid = $("modelGrid");
  grid.innerHTML = "";
  for (const m of state.models) {
    const card = document.createElement("button");
    card.type = "button";
    card.className = "model-card" + (m.available ? "" : " disabled");
    card.dataset.id = m.id;
    card.innerHTML = `
      <div class="mc-top">
        <span class="mc-name">${esc(m.name)}</span>
        <span class="mc-badge ${m.available ? "ok" : "off"}">${m.available ? "Ready" : "Unavailable"}</span>
      </div>
      <div class="mc-blurb">${esc(m.blurb)}</div>
      ${m.available ? "" : `<div class="mc-reason">${esc(m.reason)}</div>`}`;
    if (m.available) card.addEventListener("click", () => selectModel(m.id));
    grid.appendChild(card);
  }
}

function selectModel(id) {
  state.modelId = id;
  document.querySelectorAll(".model-card").forEach((c) => {
    c.classList.toggle("selected", c.dataset.id === id);
  });
  const model = state.models.find((m) => m.id === id);
  // Lazily seed this model's voice list from defaults (first two pre-selected).
  if (!state.voices.has(id)) {
    state.voices.set(id, {
      list: model.voices.map((v, i) => ({ value: v, on: i < 2 })),
    });
  }
  const hints = {
    named: "— short voice ids",
    description: "— describe the narrator in words",
    label: "— debug tones, audio is synthetic",
  };
  $("voiceKindHint").textContent = hints[model.voice_kind] || "";
  renderVoices();
}

// ---- Voices ------------------------------------------------------------
function renderVoices() {
  const wrap = $("voiceChips");
  wrap.innerHTML = "";
  const entry = state.voices.get(state.modelId);
  entry.list.forEach((v, idx) => {
    const chip = document.createElement("div");
    chip.className = "chip" + (v.on ? " on" : "");
    chip.tabIndex = 0;
    chip.innerHTML = `<span class="tick">✓</span><span class="label">${esc(v.value)}</span><span class="rm" title="remove">✕</span>`;
    chip.querySelector(".label").addEventListener("click", () => toggleVoice(idx));
    chip.querySelector(".tick").addEventListener("click", () => toggleVoice(idx));
    chip.addEventListener("keydown", (e) => {
      if (e.key === "Enter" || e.key === " ") { e.preventDefault(); toggleVoice(idx); }
    });
    chip.querySelector(".rm").addEventListener("click", (e) => { e.stopPropagation(); removeVoice(idx); });
    wrap.appendChild(chip);
  });
}

function toggleVoice(idx) {
  const entry = state.voices.get(state.modelId);
  entry.list[idx].on = !entry.list[idx].on;
  renderVoices();
}
function removeVoice(idx) {
  const entry = state.voices.get(state.modelId);
  entry.list.splice(idx, 1);
  renderVoices();
}
function wireCustomVoice() {
  $("customVoiceForm").addEventListener("submit", (e) => {
    e.preventDefault();
    const input = $("customVoice");
    const val = input.value.trim();
    if (!val) return;
    state.voices.get(state.modelId).list.push({ value: val, on: true });
    input.value = "";
    renderVoices();
  });
}

// ---- Presets / speed ---------------------------------------------------
function renderPresets() {
  const seg = $("presetSeg");
  seg.innerHTML = "";
  for (const p of state.presets) {
    const b = document.createElement("button");
    b.type = "button";
    b.dataset.preset = p.id;
    b.innerHTML = `${esc(p.name)}<span class="sub">${esc(p.blurb)}</span>`;
    b.classList.toggle("on", p.id === state.preset);
    b.addEventListener("click", () => {
      state.preset = p.id;
      seg.querySelectorAll("button").forEach((x) => x.classList.toggle("on", x.dataset.preset === p.id));
    });
    seg.appendChild(b);
  }
}
function wireSpeed() {
  const seg = $("speedSeg");
  seg.querySelectorAll("button").forEach((b) => {
    b.classList.toggle("on", parseFloat(b.dataset.speed) === state.speed);
    b.addEventListener("click", () => {
      state.speed = parseFloat(b.dataset.speed);
      seg.querySelectorAll("button").forEach((x) => x.classList.toggle("on", x === b));
    });
  });
}

// ---- Source / upload ---------------------------------------------------
function wireSource() {
  const dz = $("dropzone");
  const input = $("fileInput");
  input.addEventListener("change", () => { if (input.files[0]) upload(input.files[0]); });
  ["dragenter", "dragover"].forEach((ev) =>
    dz.addEventListener(ev, (e) => { e.preventDefault(); dz.classList.add("drag"); }));
  ["dragleave", "drop"].forEach((ev) =>
    dz.addEventListener(ev, (e) => { e.preventDefault(); dz.classList.remove("drag"); }));
  dz.addEventListener("drop", (e) => {
    const f = e.dataTransfer.files[0];
    if (f) upload(f);
  });
  $("refreshExcerpt").addEventListener("click", refreshExcerpt);
  $("maxChars").addEventListener("input", () => { $("maxCharsVal").textContent = $("maxChars").value; });
}

async function upload(file) {
  $("dzText").innerHTML = `<strong>Uploading…</strong><span>${esc(file.name)}</span>`;
  try {
    const res = await fetch("/api/upload?name=" + encodeURIComponent(file.name), {
      method: "POST",
      body: file,
    });
    const data = await res.json();
    if (data.error) throw new Error(data.error);
    state.docId = data.doc_id;
    $("dzText").innerHTML = `<strong>${esc(data.name)}</strong><span>Replace it anytime</span>`;
    $("docRow").hidden = false;
    $("docName").textContent = data.name;
    $("docStat").textContent = data.pages
      ? `${data.pages} pages · ${data.full_chars.toLocaleString()} chars in range`
      : `${data.full_chars.toLocaleString()} chars`;
    if (data.pages) $("pageEnd").value = Math.min(data.pages, 6);
    $("excerpt").value = data.excerpt;
    updateExcerptCount();
  } catch (e) {
    $("dzText").innerHTML = `<strong>Upload failed</strong><span>${esc(e.message)}</span>`;
  }
}

async function refreshExcerpt() {
  if (!state.docId) return;
  const q = new URLSearchParams({
    doc_id: state.docId,
    page_start: $("pageStart").value || "0",
    page_end: $("pageEnd").value || "0",
    max_chars: $("maxChars").value || "700",
  });
  const btn = $("refreshExcerpt");
  btn.textContent = "Extracting…";
  try {
    const data = await (await fetch("/api/excerpt?" + q)).json();
    if (data.error) throw new Error(data.error);
    $("excerpt").value = data.excerpt;
    $("docStat").textContent = $("docStat").textContent.replace(/[\d,]+ chars.*/, "") +
      `${data.full_chars.toLocaleString()} chars in range`;
    updateExcerptCount();
  } catch (e) {
    alert("Could not extract: " + e.message);
  } finally {
    btn.textContent = "Refresh excerpt";
  }
}

function updateExcerptCount() {
  $("excerptCount").textContent = $("excerpt").value.length.toLocaleString();
}

// ---- Render ------------------------------------------------------------
async function renderSamples() {
  const model = state.models.find((m) => m.id === state.modelId);
  const text = $("excerpt").value.trim();
  const entry = state.voices.get(state.modelId);
  const chosen = entry.list.filter((v) => v.on).map((v) => v.value);

  if (!model) return;
  if (!text) { flashNote("Add some source text first."); return; }
  if (!chosen.length) { flashNote("Select at least one voice."); return; }

  $("resultsPanel").hidden = false;
  const grid = $("resultGrid");
  const btn = $("renderBtn");
  btn.disabled = true;
  btn.textContent = "Rendering…";

  // Render sequentially so heavy local models don't run in parallel.
  for (const voice of chosen) {
    const card = makeCard(model, voice);
    grid.prepend(card.el);
    try {
      const res = await fetch("/api/sample", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          model: model.id, voice, text, preset: state.preset, speed: state.speed,
        }),
      });
      const data = await res.json();
      card.fill(data);
    } catch (e) {
      card.fill({ ok: false, error: e.message });
    }
  }

  btn.disabled = false;
  btn.textContent = "Render samples";
}

function makeCard(model, voice) {
  const el = document.createElement("div");
  el.className = "result-card";
  const speedLabel = state.speed ? state.speed + "×" : "preset speed";
  el.innerHTML = `
    <div class="rc-head">
      <span class="rc-model">${esc(model.name)}</span>
      <div class="rc-tags"><span class="tag">${esc(state.preset)}</span><span class="tag">${esc(speedLabel)}</span></div>
    </div>
    <div class="rc-voice">${esc(voice)}</div>
    <div class="rc-body"><div class="rc-pending"><span class="spinner"></span> rendering…</div></div>`;

  function fill(data) {
    const body = el.querySelector(".rc-body");
    if (!data.ok) {
      body.innerHTML = `<div class="rc-err">⚠ ${esc(data.error || "render failed")}</div>`;
      return;
    }
    const dur = data.duration != null ? `${data.duration.toFixed(1)}s` : "";
    const silent = data.silent_ratio != null ? `${Math.round(data.silent_ratio * 100)}% silent` : "";
    const warns = (data.warnings || []).map((w) => `<div class="rc-warn">⚠ ${esc(w)}</div>`).join("");
    body.innerHTML = `
      <audio controls preload="metadata" src="${esc(data.audio_url)}"></audio>
      <div class="rc-meta"><span>${dur}</span><span>${silent}</span></div>
      ${warns}`;
  }

  return { el, fill };
}

function flashNote(msg) {
  const note = $("actionNote");
  const prev = note.textContent;
  note.textContent = msg;
  note.style.color = "var(--warn)";
  setTimeout(() => { note.textContent = prev; note.style.color = ""; }, 2600);
}

// ---- utils -------------------------------------------------------------
function esc(s) {
  return String(s).replace(/[&<>"']/g, (c) =>
    ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

init();
