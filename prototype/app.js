const MODELS = [
  "Qwen3-TTS 1.7B VoiceDesign",
  "Qwen3-TTS 0.6B Base",
  "Higgs Audio v3 TTS 4B",
  "Kokoro 82M",
  "Qwen3.5 4B MLX",
  "Qwen3.6 27B MLX 8-bit",
  "WhisperX forced alignment",
  "Montreal Forced Aligner",
  "MMS forced aligner ONNX"
];

const CURRENT_BOOK = {
  id: "east-sentence-book",
  title: "East of Eden",
  author: "John Steinbeck",
  model: "Qwen3-TTS 1.7B VoiceDesign",
  coverUrl: "https://commons.wikimedia.org/wiki/Special:FilePath/Albert%20Bierstadt%20-%20California%20Spring%20-%20Google%20Art%20Project.jpg?width=900",
  audioUrl: "../out/east-of-eden/ch1-sentence-sync-qwen17/book.wav",
  syncUrl: "../out/east-of-eden/ch1-sentence-sync-qwen17/sync.json"
};

const SECOND_BOOK = {
  id: "east-paragraph-book",
  title: "East of Eden",
  author: "John Steinbeck",
  model: "Qwen3-TTS paragraph sync",
  coverUrl: "https://commons.wikimedia.org/wiki/Special:FilePath/Albert%20Bierstadt%20-%20Among%20the%20Sierra%20Nevada%2C%20California%20-%20Google%20Art%20Project.jpg?width=900",
  audioUrl: "../out/east-of-eden/ch1-paragraph-sync-qwen17/book.wav",
  syncUrl: "../out/east-of-eden/ch1-paragraph-sync-qwen17/sync.json"
};

const state = {
  books: [],
  activeBook: null,
  sync: null,
  activeIndex: -1,
  userInteractingTimeline: false
};

const els = {
  audio: document.getElementById("audio"),
  lyricsScroll: document.getElementById("lyricsScroll"),
  playButton: document.getElementById("playButton"),
  timeline: document.getElementById("timeline"),
  currentTime: document.getElementById("currentTime"),
  durationTime: document.getElementById("durationTime"),
  rewindButton: document.getElementById("rewindButton"),
  forwardButton: document.getElementById("forwardButton"),
  speedSelect: document.getElementById("speedSelect"),
  recentList: document.getElementById("recentList"),
  modelInput: document.getElementById("modelInput"),
  bookGrid: document.getElementById("bookGrid"),
  importForm: document.getElementById("importForm"),
  titleInput: document.getElementById("titleInput"),
  authorInput: document.getElementById("authorInput"),
  audioInput: document.getElementById("audioInput"),
  syncInput: document.getElementById("syncInput"),
  coverInput: document.getElementById("coverInput"),
  currentButton: document.getElementById("currentButton"),
  topCover: document.getElementById("topCover"),
  bookCover: document.getElementById("bookCover"),
  playerCover: document.getElementById("playerCover"),
  topTitle: document.getElementById("topTitle"),
  topMeta: document.getElementById("topMeta"),
  bookTitle: document.getElementById("bookTitle"),
  bookAuthor: document.getElementById("bookAuthor"),
  bookModel: document.getElementById("bookModel"),
  playerTitle: document.getElementById("playerTitle"),
  playerLine: document.getElementById("playerLine")
};

init();

function init() {
  renderModels();
  setupNavigation();
  setupPlayer();
  setupImport();

  state.books = [CURRENT_BOOK, SECOND_BOOK, makePlaceholderBook()];
  state.recentBookIds = [CURRENT_BOOK.id, SECOND_BOOK.id];
  renderLibrary();
  renderRecent();
  loadBook(CURRENT_BOOK);
}

function renderModels() {
  els.modelInput.innerHTML = "";
  MODELS.forEach((model) => {
    const option = document.createElement("option");
    option.value = model;
    option.textContent = model;
    els.modelInput.appendChild(option);
  });
}

function setupNavigation() {
  document.querySelectorAll("[data-view]").forEach((button) => {
    button.addEventListener("click", () => showView(button.dataset.view));
  });
  els.currentButton.addEventListener("click", () => loadBook(state.activeBook || CURRENT_BOOK));
}

function showView(view) {
  document.querySelectorAll(".nav-item").forEach((item) => {
    item.classList.toggle("active", item.dataset.view === view);
  });
  document.querySelectorAll(".view").forEach((panel) => {
    panel.classList.remove("active-view");
  });
  document.getElementById(`${view}View`).classList.add("active-view");
}

function setupPlayer() {
  els.playButton.addEventListener("click", togglePlay);
  els.audio.addEventListener("timeupdate", onTimeUpdate);
  els.audio.addEventListener("loadedmetadata", onLoadedMetadata);
  els.audio.addEventListener("play", () => (els.playButton.textContent = "Ⅱ"));
  els.audio.addEventListener("pause", () => (els.playButton.textContent = "▶"));
  els.audio.addEventListener("ended", () => (els.playButton.textContent = "▶"));

  els.rewindButton.addEventListener("click", () => seekRelative(-15));
  els.forwardButton.addEventListener("click", () => seekRelative(30));
  els.speedSelect.addEventListener("change", () => {
    els.audio.playbackRate = Number(els.speedSelect.value);
  });

  els.timeline.addEventListener("input", () => {
    state.userInteractingTimeline = true;
    els.currentTime.textContent = formatTime(Number(els.timeline.value));
  });
  els.timeline.addEventListener("change", () => {
    els.audio.currentTime = Number(els.timeline.value);
    state.userInteractingTimeline = false;
  });

  window.addEventListener("keydown", (event) => {
    if (event.target.matches("input, select")) return;
    if (event.code === "Space") {
      event.preventDefault();
      togglePlay();
    }
    if (event.key === "ArrowLeft") seekRelative(-15);
    if (event.key === "ArrowRight") seekRelative(30);
  });
}

function setupImport() {
  els.importForm.addEventListener("submit", async (event) => {
    event.preventDefault();
    const audioFile = els.audioInput.files[0];
    const syncFile = els.syncInput.files[0];
    const coverFile = els.coverInput.files[0];
    if (!audioFile || !syncFile) return;

    // Parse + validate the sync file before we mint any object URLs, so a bad
    // upload surfaces a clear error instead of an unhandled promise rejection
    // (which silently does nothing and leaks the audio/cover blob URLs).
    let sync;
    try {
      sync = JSON.parse(await syncFile.text());
      validateSync(sync);
    } catch (err) {
      window.alert("Couldn't import: " + (err && err.message ? err.message : "invalid sync.json"));
      return;
    }

    const book = {
      id: crypto.randomUUID(),
      title: els.titleInput.value.trim() || "Untitled Book",
      author: els.authorInput.value.trim() || "Unknown Author",
      model: els.modelInput.value,
      audioUrl: URL.createObjectURL(audioFile),
      coverUrl: coverFile ? URL.createObjectURL(coverFile) : makeCover("New", "Book"),
      sync
    };
    state.books.unshift(book);
    markRecentlyRead(book.id);
    renderLibrary();
    renderRecent();
    try {
      await loadBook(book);
    } catch (err) {
      window.alert("Imported, but couldn't open it: " + (err && err.message ? err.message : err));
    }
    showView("reader");
    els.importForm.reset();
  });
}

async function loadBook(book) {
  if (book.id === "placeholder-import") {
    showView("import");
    return;
  }
  // Load + validate the sync data BEFORE mutating any state, so a failed fetch
  // or a malformed sync.json leaves the currently-open book untouched instead
  // of half-swapping the reader and throwing an unhandled rejection.
  let sync;
  try {
    sync = book.sync || await fetchJson(book.syncUrl);
    validateSync(sync);
  } catch (err) {
    window.alert("Couldn't open this book: " + (err && err.message ? err.message : err));
    return;
  }

  state.activeBook = book;
  markRecentlyRead(book.id);
  state.activeIndex = -1;
  state.sync = normalizeSync(sync);

  els.audio.pause();
  els.audio.src = book.audioUrl;
  els.audio.currentTime = 0;
  els.audio.playbackRate = Number(els.speedSelect.value);

  updateBookChrome(book);
  renderLyrics();
  renderLibrary();
  renderRecent();
  showView("reader");
}

function markRecentlyRead(bookId) {
  const current = state.recentBookIds || [];
  state.recentBookIds = [bookId, ...current.filter((id) => id !== bookId)].slice(0, 8);
}

function normalizeSync(sync) {
  return {
    ...sync,
    segments: sync.segments.map((segment, index) => ({
      index,
      start: Number(segment.start),
      end: Number(segment.end),
      text: segment.display_text || segment.text || "",
      title: segment.title || `Segment ${index + 1}`,
      audio: segment.audio || ""
    }))
  };
}

function validateSync(sync) {
  if (!sync || !Array.isArray(sync.segments)) {
    throw new Error("sync.json must contain a segments array");
  }
  sync.segments.forEach((segment, index) => {
    if (!Number.isFinite(Number(segment.start)) || !Number.isFinite(Number(segment.end))) {
      throw new Error(`Segment ${index + 1} is missing numeric start/end values`);
    }
  });
}

function updateBookChrome(book) {
  [els.topCover, els.bookCover, els.playerCover].forEach((img) => {
    img.src = book.coverUrl;
  });
  els.topTitle.textContent = book.title;
  els.topMeta.textContent = book.model;
  els.bookTitle.textContent = book.title;
  els.bookAuthor.textContent = book.author;
  els.bookModel.textContent = book.model;
  els.playerTitle.textContent = book.title;
  els.playerLine.textContent = "Ready";
}

function renderLyrics() {
  els.lyricsScroll.innerHTML = "";
  state.sync.segments.forEach((segment, index) => {
    const line = document.createElement("button");
    line.type = "button";
    line.className = "lyric-line";
    line.dataset.index = String(index);
    line.textContent = displayText(segment.text);
    line.addEventListener("click", () => {
      els.audio.currentTime = segment.start;
      updateActiveSegment(index, true);
      els.audio.play();
    });
    els.lyricsScroll.appendChild(line);
  });
}

function renderLibrary() {
  els.bookGrid.innerHTML = "";
  state.books.forEach((book) => {
    const card = document.createElement("button");
    card.className = "book-card";
    card.type = "button";
    card.innerHTML = `
      <img alt="" src="${escapeHtml(book.coverUrl)}">
      <div class="book-card-content">
        <div class="book-card-title">${escapeHtml(book.title)}</div>
        <div class="book-card-meta">${escapeHtml(book.author)}</div>
        <div class="book-card-meta">${escapeHtml(book.model)}</div>
      </div>
    `;
    card.addEventListener("click", () => {
      if (book.id === "placeholder-import") {
        showView("import");
      } else {
        loadBook(book);
      }
    });
    els.bookGrid.appendChild(card);
  });
}

function renderRecent() {
  els.recentList.innerHTML = "";
  const recentBooks = (state.recentBookIds || [])
    .map((id) => state.books.find((book) => book.id === id))
    .filter(Boolean);

  if (!recentBooks.length) {
    const empty = document.createElement("div");
    empty.className = "recent-meta";
    empty.textContent = "No recent books yet";
    els.recentList.appendChild(empty);
    return;
  }

  recentBooks.forEach((book) => {
    const item = document.createElement("button");
    item.type = "button";
    item.className = `recent-item ${state.activeBook?.id === book.id ? "active" : ""}`;
    item.innerHTML = `
      <img alt="" src="${escapeHtml(book.coverUrl)}">
      <div>
        <div class="recent-title">${escapeHtml(book.title)}</div>
        <div class="recent-meta">${escapeHtml(book.author)}</div>
      </div>
    `;
    item.addEventListener("click", () => loadBook(book));
    els.recentList.appendChild(item);
  });
}

function onLoadedMetadata() {
  const duration = Number.isFinite(els.audio.duration) ? els.audio.duration : state.sync?.duration || 0;
  els.timeline.max = String(duration);
  els.durationTime.textContent = formatTime(duration);
}

function onTimeUpdate() {
  const time = els.audio.currentTime;
  if (!state.userInteractingTimeline) els.timeline.value = String(time);
  els.currentTime.textContent = formatTime(time);

  const index = findSegmentIndex(time);
  if (index !== state.activeIndex) updateActiveSegment(index, true);
}

function findSegmentIndex(time) {
  if (!state.sync) return -1;
  const segments = state.sync.segments;
  let low = 0;
  let high = segments.length - 1;
  while (low <= high) {
    const mid = Math.floor((low + high) / 2);
    const segment = segments[mid];
    if (time < segment.start) high = mid - 1;
    else if (time >= segment.end) low = mid + 1;
    else return mid;
  }
  return Math.max(0, Math.min(segments.length - 1, low - 1));
}

function updateActiveSegment(index, scroll) {
  state.activeIndex = index;
  const lines = [...document.querySelectorAll(".lyric-line")];
  lines.forEach((line, lineIndex) => {
    line.classList.toggle("active", lineIndex === index);
    line.classList.toggle("near", Math.abs(lineIndex - index) === 1);
  });
  const active = lines[index];
  if (active) {
    els.playerLine.textContent = active.textContent;
    if (scroll) active.scrollIntoView({ block: "center", behavior: "smooth" });
  }
}

function togglePlay() {
  if (els.audio.paused) {
    els.audio.play();
  } else {
    els.audio.pause();
  }
}

function seekRelative(seconds) {
  els.audio.currentTime = Math.max(0, Math.min(els.audio.duration || 0, els.audio.currentTime + seconds));
}

async function fetchJson(url) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`Could not load ${url}`);
  return response.json();
}

function compactText(value) {
  return String(value).replace(/\s+/g, " ").trim();
}

function displayText(value) {
  return compactText(value)
    .replace(/^Chapter\s+(\d+)\s+\1\s+/i, "Chapter $1 · ")
    .replace(/^Chapter\s+(\d+)\s+\d+\s+/i, "Chapter $1 · ");
}

function escapeHtml(value) {
  return String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#039;");
}

function formatTime(seconds) {
  const safe = Math.max(0, Number(seconds) || 0);
  const minutes = Math.floor(safe / 60);
  const secs = Math.floor(safe % 60);
  return `${minutes}:${String(secs).padStart(2, "0")}`;
}

function makeCover(top, bottom) {
  const svg = `
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 840">
      <defs>
        <linearGradient id="g" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0" stop-color="#65d1ff"/>
          <stop offset="0.5" stop-color="#1b2430"/>
          <stop offset="1" stop-color="#b6f09c"/>
        </linearGradient>
      </defs>
      <rect width="600" height="840" fill="url(#g)"/>
      <rect x="46" y="52" width="508" height="736" rx="34" fill="rgba(0,0,0,.28)" stroke="rgba(255,255,255,.32)" stroke-width="3"/>
      <text x="74" y="360" fill="#fff" font-family="system-ui,-apple-system,sans-serif" font-size="92" font-weight="800">${top}</text>
      <text x="74" y="458" fill="#fff" font-family="system-ui,-apple-system,sans-serif" font-size="92" font-weight="800">${bottom}</text>
      <text x="74" y="704" fill="rgba(255,255,255,.72)" font-family="system-ui,-apple-system,sans-serif" font-size="32" font-weight="700">Readalong Edition</text>
    </svg>
  `;
  return `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`;
}

function makePlaceholderBook() {
  return {
    id: "placeholder-import",
    title: "Add a Book",
    author: "Upload audio + sync",
    model: "Local import",
    coverUrl: makeCover("Add", "Book"),
    audioUrl: CURRENT_BOOK.audioUrl,
    syncUrl: CURRENT_BOOK.syncUrl
  };
}
