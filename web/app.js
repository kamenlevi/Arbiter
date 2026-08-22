// Arbiter for the browser. Same shape as the macOS app — games on the left,
// answers in the middle, the cited rulebook page on the right — except the
// model runs on this device and nothing is ever uploaded.

import { TextIndex } from "./lib/retrieval.js";
import {
  CHECK_SCHEMA, CHECK_SYSTEM_PROMPT, RULING_SCHEMA, RULING_SYSTEM_PROMPT,
  TEACHING_SYSTEM_PROMPT, applyCheck, buildCheckMessage, buildRulingMessage,
  buildTeachingMessage, classify, extractCitedPages, materialBudget,
  parseJSONObject, stripThinking, verifyRuling,
} from "./lib/oracle.js";
import { extractPages, fetchRulebook, loadCuratedIndex, storage, suggestGames } from "./lib/rulebook.js";
import { renderPageWithHighlight } from "./lib/pageview.js";
import {
  Brain, DEFAULT_MODEL, approximateSizeMB, availableModels, isSecure,
  isSupported, resolveModel,
} from "./lib/llm.js";

const $ = (id) => document.getElementById(id);
const brain = new Brain();
const state = {
  games: [], current: null, catalog: [], busy: false,
  page: { number: null, quote: null, zoom: 1 }, pending: null,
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
  CONFLICTING: ["conflict", "⚠ Conflicting rules found"],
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
  for (const source of ruling.sources) {
    html += `<div class="source"><div class="meta">
        <button class="pagelink" data-page="${source.page}" data-quote="${escapeHTML(source.quote)}">Page ${source.page}</button>
        <span class="badge">verified</span></div>
      <p class="quote">“${escapeHTML(source.quote)}”</p></div>`;
  }
  if (ruling.notes) html += `<p class="notes">${escapeHTML(ruling.notes)}</p>`;
  target.innerHTML = html;
  const first = ruling.sources[0];
  if (first) showPage(first.page, first.quote, { quiet: true });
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
        maxTokens: answerTokens,
        onToken: (partial) => {
          const now = performance.now();
          if (now - painted < 120) return;
          painted = now;
          renderTeaching(view.body, stripThinking(partial), { streaming: true });
        },
      });
      renderTeaching(view.body, stripThinking(answer));
    } else {
      const hits = new TextIndex(pages).search(question, 8);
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

        // Second pass: does the answer survive its own evidence?
        if (ruling.answer && ruling.sources.length) {
          view.say("Checking the answer against the rule…");
          try {
            const audit = await brain.chat(CHECK_SYSTEM_PROMPT,
              buildCheckMessage(question, ruling),
              { maxTokens: 160, schema: CHECK_SCHEMA });
            console.debug("[arbiter] audit:", audit);
            ruling = applyCheck(ruling, parseJSONObject(audit));
          } catch (auditError) {
            console.warn("Answer check skipped:", auditError);
          }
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

async function showPage(pageNumber, quote, { quiet = false } = {}) {
  if (!state.current) return;
  state.page = { number: pageNumber, quote, zoom: state.page.zoom };
  if (!quiet || !narrow()) await paintPage();
  if (!quiet && narrow()) $("pagePane").classList.add("open");
}

async function paintPage() {
  const { number, quote, zoom } = state.page;
  if (!number) return;
  const record = await storage.get(state.current.id);
  if (!record?.pdf) {
    $("paneHint").hidden = false;
    $("paneHint").textContent = "This game was added before rulebooks were stored — remove and re-add it to see its pages.";
    return;
  }

  $("paneHint").hidden = true;
  $("pageLabel").textContent = `${state.current.name} — page ${number} of ${pageCount()}`;
  $("pagePrev").disabled = number <= 1;
  $("pageNext").disabled = number >= pageCount();
  const available = ($("pageScroll").clientWidth || 520) - 28;
  try {
    const boxes = await renderPageWithHighlight({
      data: record.pdf, pageNumber: number, quote,
      canvas: $("pageCanvas"), overlay: $("pageOverlay"), width: available, zoom,
    });
    if (boxes.length) {
      const top = Math.min(...boxes.map((b) => b.top));
      $("pageScroll").scrollTop = Math.max(0, top - 120);
    }
  } catch (error) {
    console.warn("page render failed", error);
    $("paneHint").textContent = "This page could not be rendered.";
    $("paneHint").hidden = false;
  }
}

const zoomBy = (factor) => {
  state.page.zoom = Math.min(4, Math.max(0.5, state.page.zoom * factor));
  paintPage();
};
$("pagePrev").onclick = () => stepPage(-1);
$("pageNext").onclick = () => stepPage(1);
$("zoomIn").onclick = () => zoomBy(1.25);
$("zoomOut").onclick = () => zoomBy(0.8);
$("zoomFit").onclick = () => { state.page.zoom = 1; paintPage(); };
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
  state.page = { number: null, quote: null, zoom: 1 };
  $("pageOverlay").innerHTML = "";
  showPage(1, null, { quiet: true });
}

/** Page 1 is 1; the last page is whatever the parse produced. */
const pageCount = () => state.current?.pages?.length ?? 1;

function stepPage(delta) {
  const next = Math.min(pageCount(), Math.max(1, (state.page.number ?? 1) + delta));
  if (next !== state.page.number) showPage(next, null);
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
  const preferred = localStorage.getItem("arbiter.model") ?? DEFAULT_MODEL;
  const chosen = resolveModel(preferred);
  $("modelSelect").innerHTML = (models.length ? models : [chosen])
    .map((id) => {
      const size = approximateSizeMB(id);
      const label = size ? `${id} · ${(size / 1024).toFixed(1)} GB` : id;
      return `<option value="${id}"${id === chosen ? " selected" : ""}>${label}</option>`;
    }).join("");
  if (models.length && !models.includes(preferred)) {
    $("modelInfo").textContent =
      `${preferred} isn't in this build of WebLLM, so ${chosen} is selected instead. Any model here works.`;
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
window.addEventListener("resize", () => { if (state.page.number) paintPage(); });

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
})();
