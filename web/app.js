// Arbiter for the browser. Same shape as the macOS app — games on the left,
// answers in the middle, the cited rulebook page on the right — except the
// model runs on this device and nothing is ever uploaded.

import { TextIndex } from "./lib/retrieval.js";
import { embed, fuseRankings, rankBySimilarity, warmUp } from "./lib/embeddings.js";
import {
  CHECK_SCHEMA, CHECK_SYSTEM_PROMPT, RULING_SCHEMA, RULING_SYSTEM_PROMPT,
  TEACHING_SYSTEM_PROMPT, applyCheck, buildCheckMessage, buildRulingMessage,
  buildTeachingMessage, buildSecondLookMessage, classify, closestPassages, extractCitedPages, materialBudget,
  restrictions,
  parseJSONObject, stripThinking, verifyRuling,
} from "./lib/oracle.js";
import { extractPages, fetchRulebook, loadCuratedIndex, storage, suggestGames } from "./lib/rulebook.js";
import { RulebookView, quoteLens } from "./lib/pageview.js";
import {
  Brain, DEFAULT_MODEL, approximateSizeMB, availableModels, isCached, isSecure,
  isSupported, looksLikePhone, resolveModel, suggestedModel,
} from "./lib/llm.js";

const $ = (id) => document.getElementById(id);
const brain = new Brain();
const state = {
  games: [], current: null, catalog: [], busy: false,
  pending: null, mode: localStorage.getItem("arbiter.viewMode") ?? "scroll",
  pdf: null, pdfFor: null, vectors: null, vectorsFor: null,
};

const escapeHTML = (text) =>
  String(text).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);

function warn(message) {
  $("warning").textContent = message;
  $("warning").hidden = false;
}

const narrow = () => window.matchMedia("(max-width: 900px)").matches;
const openModal = (id) => { const m = $(id); if (!m.open) m.showModal(); };

// ---------------------------------------------------------------- answers

function renderMarkdown(text) {
  const lines = escapeHTML(text).split("\n");
  let html = "";
  let inList = false;
  for (const line of lines) {
    const heading = line.match(/^(#{2,4})\s+(.*)$/);
    const bullet = line.match(/^\s*[-*]\s+(.*)$/);
    if (bullet) {
      if (!inList) { html += "<ul>"; inList = true; }
      html += `<li>${bullet[1]}</li>`;
      continue;
    }
    if (inList) { html += "</ul>"; inList = false; }
    if (heading) html += `<h3>${heading[2]}</h3>`;
    else if (line.trim()) html += `<p>${line}</p>`;
  }
  if (inList) html += "</ul>";
  return html
    .replace(/\*\*(.+?)\*\*/g, "<strong>$1</strong>")
    .replace(/`(.+?)`/g, "<code>$1</code>")
    .replace(/\[p+\.?\s*(\d{1,3})\]/gi,
      (whole, page) => `<button class="pagelink inline" data-page="${page}">${whole}</button>`);
}

const VERDICTS = {
  FOUND_IN_RULEBOOK: ["found", "✓ From the rulebook"],
  CONFLICTING: ["conflict", "⚠ Answer withheld — read the rule"],
  NOT_FOUND: ["none", "✕ Not found"],
};

function card(question) {
  $("emptyState")?.remove();
  const element = document.createElement("article");
  element.className = "card";
  element.innerHTML = `<p class="question"></p><div class="body">
    <p class="thinking"><span class="spinner"></span><span class="what">Reading the rulebook…</span></p></div>`;
  element.querySelector(".question").textContent = question;
  $("feed").append(element);
  element.scrollIntoView({ behavior: "smooth", block: "start" });
  return {
    say: (message) => { const w = element.querySelector(".what"); if (w) w.textContent = message; },
    body: element.querySelector(".body"),
  };
}

function renderRuling(target, ruling) {
  const [cls, label] = VERDICTS[ruling.verdict] ?? VERDICTS.NOT_FOUND;
  let html = `<div class="verdict ${cls}">${label}</div>`;
  if (ruling.answer) html += `<p class="answer">${escapeHTML(ruling.answer)}</p>`;
  else if (ruling.verdict === "NOT_FOUND") {
    html += `<p class="answer">I couldn't find a verified answer in this rulebook. Don't take my word for it — check the book or ask the table.</p>`;
  }
  if (ruling.nearby?.length) {
    html += `<p class="nearlabel">Closest passages in the book — judge for yourself:</p>`;
  }
  for (const source of [...ruling.sources, ...(ruling.nearby ?? [])]) {
    html += `<div class="source"><div class="meta">
        <button class="pagelink" data-page="${source.page}" data-quote="${escapeHTML(source.quote)}">Page ${source.page}</button>
        ${source.verified === false ? "" : `<span class="badge">verified</span>`}</div>
      <p class="quote">“${escapeHTML(source.quote)}”</p></div>`;
  }
  if (ruling.notes && ruling.sources.length) {
    html += `<p class="notes">${escapeHTML(ruling.notes)}</p>`;
  }
  target.innerHTML = html;
  attachLenses(target, ruling);
  const first = ruling.sources[0];
  if (first) showPage(first.page, first.quote, { quiet: true });
}

/**
 * Shows the passage as it appears in the book: a zoomed crop of the real page
 * with the words highlighted, like an editor's hover preview. Seeing the rule
 * printed in the rulebook is worth more than being told it was verified — and
 * clicking it opens that page in the pane.
 */
async function attachLenses(target, ruling) {
  if (!state.current || !ruling.sources.length) return;
  const bytes = await rulebookBytes(state.current);
  if (!bytes) return;
  const holders = target.querySelectorAll(".source");
  for (const [index, source] of ruling.sources.entries()) {
    const holder = holders[index];
    if (!holder) continue;
    try {
      const lens = await quoteLens({
        data: bytes, pageNumber: source.page, quote: source.quote,
        width: Math.max(240, holder.clientWidth || 420),
      });
      if (!lens) continue;
      const frame = document.createElement("button");
      frame.className = "lens";
      frame.type = "button";
      frame.title = "Open this page in the rulebook";
      frame.append(lens);
      frame.onclick = () => showPage(source.page, source.quote);
      holder.append(frame);
      // The crop shows the same words, in context and highlighted.
      holder.querySelector(".quote")?.classList.add("replaced");
    } catch (error) {
      console.debug("lens unavailable", error);
    }
  }
}

function renderTeaching(target, text, { streaming = false } = {}) {
  const cited = extractCitedPages(text)
    .filter((page) => state.current.pages.some((p) => p.page === page));
  const chips = streaming || !cited.length ? "" :
    `<div class="pagechips">${cited.map((page) =>
      `<button class="pagelink" data-page="${page}">p. ${page}</button>`).join("")}</div>`;
  target.innerHTML =
    `<div class="verdict found">${streaming ? "Explaining…" : "✓ From the rulebook"}</div>
     <div class="answer">${renderMarkdown(text)}</div>${chips}`;
}

// --------------------------------------------------------------- retrieval

/**
 * Word matching and meaning matching, fused.
 *
 * Either alone leaves a class of question unanswerable: exact terms like
 * "Technology Tile" need the lexical side, a player's own phrasing needs the
 * semantic one. If the embedding model can't load, the lexical half still
 * works and nobody sees an error.
 */
async function hybridSearch(index, question, say = () => {}) {
  const lexical = index.searchIndices(question, 16);
  try {
    const vectors = await chunkVectors(index.chunks, say);
    const [asked] = await embed([question]);
    const meaning = rankBySimilarity(asked, vectors).slice(0, 16);
    const fused = fuseRankings([lexical, meaning], { limit: 8 });
    return fused.map((i) => index.chunks[i]);
  } catch (error) {
    console.warn("Semantic search unavailable, using word matching only:", error);
    return lexical.slice(0, 8).map((i) => index.chunks[i]);
  }
}

/**
 * Vectors for a rulebook, computed once and kept. Chunking is deterministic,
 * so a stored set with the right count is the right set.
 */
async function chunkVectors(chunks, say) {
  if (state.vectorsFor === state.current.id && state.vectors?.length === chunks.length) {
    return state.vectors;
  }
  const record = await storage.get(state.current.id);
  if (record?.vectorData && record.vectorCount === chunks.length) {
    const width = record.vectorWidth;
    const stored = new Float32Array(record.vectorData);
    const vectors = chunks.map((_, i) => stored.subarray(i * width, (i + 1) * width));
    state.vectors = vectors;
    state.vectorsFor = state.current.id;
    return vectors;
  }

  say("Reading the rulebook for meaning (first time only)…");
  const vectors = await embed(chunks.map((chunk) => chunk.text), (done, total) => {
    say(`Reading the rulebook for meaning… ${Math.round((done / total) * 100)}%`);
  });
  const width = vectors[0]?.length ?? 0;
  const flat = new Float32Array(vectors.length * width);
  vectors.forEach((vector, i) => flat.set(vector, i * width));
  if (record) {
    await storage.put({ ...record, vectorData: flat.buffer, vectorWidth: width, vectorCount: vectors.length });
  }
  state.vectors = vectors;
  state.vectorsFor = state.current.id;
  return vectors;
}

// ------------------------------------------------------------------ asking

async function ask(question) {
  if (state.busy) return;
  if (!state.current) { toggleSidebar(true); return; }
  if (!brain.ready) { openModal("modelSheet"); return; }

  state.busy = true;
  $("askButton").disabled = true;
  const view = card(question);

  try {
    const pages = state.current.pages;
    const window_ = brain.contextWindow;
    if (classify(question) === "teaching") {
      const answerTokens = Math.min(1200, Math.floor(window_ * 0.32));
      view.say("Reading the rulebook…");
      const { message } = buildTeachingMessage(question, state.current.name, pages,
        materialBudget(window_, TEACHING_SYSTEM_PROMPT, answerTokens));
      let painted = 0;
      const answer = await brain.chat(TEACHING_SYSTEM_PROMPT, message, {
        maxTokens: answerTokens, temperature: 0.3,
        onToken: (partial) => {
          const now = performance.now();
          if (now - painted < 120) return;
          painted = now;
          renderTeaching(view.body, stripThinking(partial), { streaming: true });
        },
      });
      renderTeaching(view.body, stripThinking(answer));
    } else {
      const index = new TextIndex(pages);
      const hits = await hybridSearch(index, question, view.say);
      if (!hits.length) {
        renderRuling(view.body, {
          verdict: "NOT_FOUND", answer: null, sources: [],
          notes: "Nothing in this rulebook matched the question.",
        });
      } else {
        view.say("Checking the rules…");
        const answerTokens = Math.min(600, Math.floor(window_ * 0.16));
        const message = buildRulingMessage(question, state.current.name, hits,
          materialBudget(window_, RULING_SYSTEM_PROMPT, answerTokens));
        let raw = "";
        try {
          raw = await brain.chat(RULING_SYSTEM_PROMPT, message,
            { maxTokens: answerTokens, schema: RULING_SCHEMA });
        } catch (schemaError) {
          console.warn("Constrained decoding unavailable, falling back:", schemaError);
          raw = await brain.chat(RULING_SYSTEM_PROMPT, message, { maxTokens: answerTokens });
        }
        console.debug("[arbiter] raw ruling:", raw);
        let ruling = verifyRuling(parseJSONObject(raw), pages);

        // A NOT_FOUND whose notes state the rule means the model knew the
        // answer and could not cite it. Ask again, pointing at its own note.
        if (!ruling.answer && ruling.notes && !ruling.sources.length) {
          view.say("The rule may be in there — looking again…");
          try {
            // Search again with the note's own words: it carries the
            // rulebook's vocabulary for the thing the question missed.
            const focused = await hybridSearch(index, `${question} ${ruling.notes}`, view.say);
            const second = await brain.chat(RULING_SYSTEM_PROMPT,
              buildSecondLookMessage(question, ruling.notes, state.current.name,
                focused.length ? focused : hits,
                materialBudget(window_, RULING_SYSTEM_PROMPT, answerTokens)),
              { maxTokens: answerTokens, schema: RULING_SCHEMA });
            const retried = verifyRuling(parseJSONObject(second), pages);
            if (retried.answer && retried.sources.length) {
              console.debug("[arbiter] second look recovered the citation");
              ruling = retried;
            }
          } catch (retryError) {
            console.warn("Second look skipped:", retryError);
          }
        }

        // Second pass: does the answer survive its own evidence?
        if (ruling.answer && ruling.sources.length) {
          view.say("Checking the answer against the rules…");
          const limits = restrictions(question, hits);
          try {
            const audit = await brain.chat(CHECK_SYSTEM_PROMPT,
              buildCheckMessage(question, ruling, limits),
              { maxTokens: 160, schema: CHECK_SCHEMA });
            console.debug("[arbiter] audit:", audit);
            ruling = applyCheck(ruling, parseJSONObject(audit), limits, pages);
          } catch (auditError) {
            console.warn("Answer check skipped:", auditError);
          }
        }
        // Nothing verified: show the closest real sentences instead of the
        // model's unchecked prose about what the book does or doesn't say.
        if (!ruling.sources.length && ruling.verdict === "NOT_FOUND") {
          ruling.nearby = closestPassages(question, hits).map((passage) => ({
            page: passage.page, quote: passage.quote, verified: false,
          }));
        }
        renderRuling(view.body, ruling);
      }
    }
  } catch (error) {
    view.body.innerHTML = `<div class="verdict none">Something went wrong</div>
      <p class="answer">${escapeHTML(error.message ?? error)}</p>`;
  } finally {
    state.busy = false;
    $("askButton").disabled = false;
  }
}

// ------------------------------------------------------------- page pane

const viewer = new RulebookView({ scroll: $("pageScroll"), stage: $("pageStage") });

/**
 * The rulebook bytes for a game, held across calls: IndexedDB hands back a new
 * ArrayBuffer every read, and re-parsing a 12 MB PDF on every citation click is
 * a visible stall.
 */
async function rulebookBytes(game) {
  if (state.pdfFor !== game.id) {
    const record = await storage.get(game.id);
    state.pdf = record?.pdf ?? null;
    state.pdfFor = record?.pdf ? game.id : null;
  }
  return state.pdf;
}

/** Opens the game's rulebook in the pane, at a page, optionally on a quote. */
async function openRulebook(game, { page = 1, quote = null, reveal = false } = {}) {
  const bytes = await rulebookBytes(game);
  if (!bytes) {
    $("paneHint").hidden = false;
    $("paneHint").textContent =
      "This game was added before rulebooks were stored — remove and re-add it to see its pages.";
    return;
  }
  $("paneHint").hidden = true;
  try {
    if (viewer.data !== bytes) {
      await viewer.open(bytes, { mode: state.mode, page, quote });
    }
    await viewer.show(page, quote);
    paintPaneBar();
  } catch (error) {
    console.warn("page render failed", error);
    $("paneHint").hidden = false;
    $("paneHint").textContent = "This rulebook could not be rendered.";
  }
  if (reveal && narrow()) $("pagePane").classList.add("open");
}

function paintPaneBar() {
  $("pageLabel").textContent = `${state.current?.name ?? "Rulebook"} — page ${viewer.current} of ${viewer.pageCount}`;
  $("pagePrev").disabled = viewer.current <= 1;
  $("pageNext").disabled = viewer.current >= viewer.pageCount;
  $("viewMode").textContent = state.mode === "scroll" ? "▤" : "❐";
  $("viewMode").title = state.mode === "scroll" ? "Scrolling — click for single page" : "Single page — click for scrolling";
}

/** Jumps to a citation: the page, zoomed to the passage, highlighted. */
async function showPage(pageNumber, quote, { quiet = false } = {}) {
  if (!state.current) return;
  await openRulebook(state.current, { page: pageNumber, quote, reveal: !quiet });
}

const zoomBy = async (factor) => {
  await viewer.setZoom(viewer.zoom * factor);
  paintPaneBar();
};
$("pagePrev").onclick = () => stepPage(-1);
$("pageNext").onclick = () => stepPage(1);
$("zoomIn").onclick = () => zoomBy(1.25);
$("zoomOut").onclick = () => zoomBy(0.8);
$("zoomFit").onclick = async () => { await viewer.setZoom(1); paintPaneBar(); };
$("viewMode").onclick = async () => {
  state.mode = state.mode === "scroll" ? "page" : "scroll";
  localStorage.setItem("arbiter.viewMode", state.mode);
  await viewer.setMode(state.mode);
  paintPaneBar();
};
$("closePane").onclick = () => $("pagePane").classList.remove("open");

document.addEventListener("click", (event) => {
  const link = event.target.closest(".pagelink");
  if (link) showPage(Number(link.dataset.page), link.dataset.quote);
  if (event.target.matches("[data-close]")) event.target.closest("dialog").close();
});

// -------------------------------------------------------------------- games

function toggleSidebar(force) {
  const open = force ?? !$("sidebar").classList.contains("open");
  $("sidebar").classList.toggle("open", open);
}

function selectGame(game) {
  state.current = game;
  localStorage.setItem("arbiter.game", game.id);
  $("currentGame").textContent = game.name;
  for (const item of $("gameList").children) {
    item.classList.toggle("on", item.dataset.id === game.id);
  }
  if (narrow()) toggleSidebar(false);
  openRulebook(game, { page: 1 });
}

function stepPage(delta) {
  const next = Math.min(viewer.pageCount, Math.max(1, viewer.current + delta));
  if (next !== viewer.current) showPage(next, null, { quiet: true });
}

async function refreshGames() {
  state.games = (await storage.all()).sort((a, b) => b.addedAt - a.addedAt);
  $("gameList").innerHTML = state.games.map((game) => `
    <li data-id="${game.id}">
      <button data-game="${game.id}">${escapeHTML(game.name)}
        <span class="sub">rulebook ready</span></button>
      <button class="trash" data-remove="${game.id}" aria-label="Remove">✕</button>
    </li>`).join("");
  for (const button of $("gameList").querySelectorAll("[data-game]")) {
    button.onclick = () => selectGame(state.games.find((g) => g.id === button.dataset.game));
  }
  for (const button of $("gameList").querySelectorAll("[data-remove]")) {
    button.onclick = async () => {
      await storage.remove(button.dataset.remove);
      if (state.current?.id === button.dataset.remove) {
        state.current = null;
        localStorage.removeItem("arbiter.game");
        $("currentGame").textContent = "No game selected";
      }
      await refreshGames();
    };
  }
  const remembered = state.games.find((g) => g.id === localStorage.getItem("arbiter.game"));
  if (remembered) selectGame(remembered);
}

async function addPDF(file, name, status = $("addStatus")) {
  status.textContent = "Reading PDF…";
  const bytes = await file.arrayBuffer();
  const pages = await extractPages(bytes.slice(0), (done, total) => {
    status.textContent = `Reading page ${done} of ${total}…`;
  });
  const game = {
    id: crypto.randomUUID?.() ?? `game-${Date.now()}-${Math.random().toString(36).slice(2)}`,
    name: name || file.name.replace(/\.pdf$/i, "").replace(/[-_]+/g, " "),
    pages, pdf: bytes, addedAt: Date.now(),
  };
  await storage.put(game);
  await refreshGames();
  selectGame(game);
  status.textContent = "";
  $("addSheet").close();
  $("gameSearch").value = "";
  $("searchResults").innerHTML = "";
}

/**
 * Adds a game from the catalog with no file handling: the rulebook is fetched,
 * parsed and shown in place. The manual path only appears if that fails, since
 * a few publishers are unreachable even through the relay.
 */
async function addFromCatalog(entry) {
  state.pending = entry;
  const status = $("addStatus");
  try {
    status.textContent = `Fetching ${entry.name}…`;
    const { bytes, changed } = await fetchRulebook(entry, (done, total) => {
      status.textContent = `Downloading ${entry.name}… ${Math.round((done / total) * 100)}%`;
    });
    await addPDF(new File([bytes], `${entry.name}.pdf`, { type: "application/pdf" }), entry.name);
    state.pending = null;
    if (changed) {
      warn(`${entry.name}: the publisher's PDF differs from the indexed version — probably a newer printing.`);
    }
  } catch (error) {
    console.warn("rulebook fetch failed:", error);
    status.textContent = "";
    $("addTitle").textContent = entry.name;
    $("addExplain").textContent =
      "This publisher can't be reached automatically, so the file has to come from you: open it, save it, then choose it here. It is parsed on this device and kept offline afterwards.";
    $("addOpen").href = entry.url;
    $("addStatus2").textContent = "";
    openModal("addSheet");
  }
}

for (const input of [$("pdfInput"), $("pdfInput2")]) {
  input.onchange = async (event) => {
    const file = event.target.files?.[0];
    if (!file) return;
    const status = input.id === "pdfInput2" ? $("addStatus2") : $("addStatus");
    try {
      await addPDF(file, state.pending?.name ?? $("gameSearch").value.trim() ?? null, status);
      state.pending = null;
    } catch (error) {
      status.textContent = error.message ?? String(error);
    }
    event.target.value = "";
  };
}

$("gameSearch").oninput = () => {
  const matches = suggestGames($("gameSearch").value, state.catalog);
  $("searchResults").innerHTML = matches.map((entry, index) => `
    <li><button data-index="${index}">${escapeHTML(entry.name)}
      <span class="sub">${entry.yearPublished ?? ""}</span></button></li>`).join("");
  for (const button of $("searchResults").querySelectorAll("[data-index]")) {
    button.onclick = () => addFromCatalog(matches[Number(button.dataset.index)]);
  }
};

// -------------------------------------------------------------------- model

function paintModelChip() {
  $("modelButton").classList.toggle("ready", brain.ready);
  $("modelState").textContent = brain.ready ? "Model ready" : "Load model";
}

function fillModelPicker() {
  const models = availableModels();
  const preferred = localStorage.getItem("arbiter.model") ?? suggestedModel();
  const chosen = resolveModel(preferred);
  // Smallest first: on a phone the size is the deciding fact, and a model that
  // does not fit fails to load rather than running slowly.
  const ordered = (models.length ? [...models] : [chosen])
    .sort((a, b) => (approximateSizeMB(a) || 1e6) - (approximateSizeMB(b) || 1e6));
  $("modelSelect").innerHTML = ordered
    .map((id) => {
      const size = approximateSizeMB(id);
      const label = size ? `${id} · ${(size / 1024).toFixed(1)} GB` : id;
      return `<option value="${id}"${id === chosen ? " selected" : ""}>${label}</option>`;
    }).join("");
  if (models.length && !models.includes(preferred)) {
    $("modelInfo").textContent =
      `${preferred} isn't in this build of WebLLM, so ${chosen} is selected instead. Any model here works.`;
  } else if (looksLikePhone()) {
    $("modelInfo").textContent =
      "Runs entirely in this browser, downloaded once. On a phone, stay under about 2 GB — a model that doesn't fit in GPU memory fails to load rather than running slowly.";
  }
}

$("loadModelButton").onclick = async () => {
  const modelId = $("modelSelect").value;
  $("loadModelButton").disabled = true;
  $("modelProgress").hidden = false;
  try {
    await brain.load(modelId, (text, progress) => {
      $("modelStatus").textContent = text;
      $("modelProgress").value = progress;
    });
    localStorage.setItem("arbiter.model", modelId);
    $("modelStatus").textContent = "Ready. It stays cached for next time.";
    $("modelSheet").close();
  } catch (error) {
    $("modelStatus").textContent = error.message ?? String(error);
  } finally {
    $("loadModelButton").disabled = false;
    $("modelProgress").hidden = true;
    paintModelChip();
  }
};

// --------------------------------------------------------------------- boot

$("sidebarToggle").onclick = () => toggleSidebar();
$("modelButton").onclick = () => openModal("modelSheet");
$("askForm").onsubmit = (event) => {
  event.preventDefault();
  const question = $("askInput").value.trim();
  if (!question) return;
  $("askInput").value = "";
  ask(question);
};
window.addEventListener("resize", () => { if (state.current) viewer.setZoom(viewer.zoom); });

(async function boot() {
  fillModelPicker();
  paintModelChip();
  if (!isSecure()) {
    warn("Open this page over https:// or on localhost — browsers only expose WebGPU on secure origins, so the model cannot load from a plain http:// address.");
  } else if (!isSupported()) {
    warn("This browser has no WebGPU, so the model cannot run here. Try Chrome or Edge on desktop or Android, or Safari on iOS 18+.");
  }
  state.catalog = await loadCuratedIndex();
  await refreshGames();
  await autoLoadModel();
  warmUp();
})();

/**
 * A model already in the browser's cache costs nothing to start, so waiting
 * for the user to press a button just makes the first question fail.
 */
async function autoLoadModel() {
  if (brain.ready || !isSupported() || !isSecure()) return;
  const modelId = resolveModel(localStorage.getItem("arbiter.model") ?? suggestedModel());
  if (!(await isCached(modelId))) return;
  $("modelState").textContent = "Starting model…";
  try {
    await brain.load(modelId, (text, progress) => {
      $("modelState").textContent = progress > 0 && progress < 1
        ? `Starting model… ${Math.round(progress * 100)}%` : "Starting model…";
      $("modelStatus").textContent = text;
    });
    localStorage.setItem("arbiter.model", modelId);
  } catch (error) {
    console.warn("Auto-load failed:", error);
  } finally {
    paintModelChip();
  }
}
