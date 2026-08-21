// Arbiter for the browser. The model runs on this device via WebGPU; the
// rulebook never leaves it; and every citation is verified against the book
// before it reaches the screen.

import { TextIndex } from "./lib/retrieval.js";
import { locateQuote } from "./lib/verify.js";
import {
  RULING_SCHEMA, RULING_SYSTEM_PROMPT, TEACHING_SYSTEM_PROMPT, buildRulingMessage,
  buildTeachingMessage, classify, extractCitedPages, materialBudget,
  parseJSONObject, stripThinking, verifyRuling,
} from "./lib/oracle.js";
import {
  extractPages, loadCuratedIndex, renderPage, storage, suggestGames,
} from "./lib/rulebook.js";
import {
  Brain, DEFAULT_MODEL, approximateSizeMB, availableModels, isSecure,
  isSupported, resolveModel,
} from "./lib/llm.js";

const $ = (id) => document.getElementById(id);

function warn(message) {
  const banner = $("warning");
  banner.textContent = message;
  banner.hidden = false;
}
const brain = new Brain();
const state = { games: [], current: null, catalog: [], busy: false };

// ---------------------------------------------------------------- rendering

const escapeHTML = (text) =>
  text.replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);

/** Just enough markdown for teaching answers: headings, lists, bold, code. */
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
  FOUND_IN_RULEBOOK: ["found", "From the rulebook"],
  CONFLICTING: ["conflict", "Conflicting rules"],
  NOT_FOUND: ["none", "Not found"],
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
        <span class="badge ok">verified</span></div>
      <p class="quote">“${escapeHTML(source.quote)}”</p></div>`;
  }
  if (ruling.notes) html += `<p class="notes">${escapeHTML(ruling.notes)}</p>`;
  target.innerHTML = html;
}

function renderTeaching(target, text, { streaming = false } = {}) {
  const cited = extractCitedPages(text).filter((page) =>
    state.current.pages.some((p) => p.page === page));
  const chips = streaming || !cited.length ? "" :
    `<div class="pagechips">${cited.map((page) =>
      `<button class="pagelink" data-page="${page}">p. ${page}</button>`).join("")}</div>`;
  target.innerHTML =
    `<div class="verdict found">${streaming ? "Explaining…" : "From the rulebook"}</div>
     <div class="answer">${renderMarkdown(text)}</div>${chips}`;
}

// ------------------------------------------------------------------- asking

async function ask(question) {
  if (state.busy) return;
  if (!state.current) { openSheet("gamesSheet"); return; }
  if (!brain.ready) { openSheet("modelSheet"); return; }

  state.busy = true;
  $("askButton").disabled = true;
  const view = card(question);

  try {
    const pages = state.current.pages;
    const window = brain.contextWindow;
    if (classify(question) === "teaching") {
      const answerTokens = Math.min(1200, Math.floor(window * 0.32));
      view.say("Reading the rulebook…");
      const { message } = buildTeachingMessage(question, state.current.name, pages,
        materialBudget(window, TEACHING_SYSTEM_PROMPT, answerTokens));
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
        const answerTokens = Math.min(600, Math.floor(window * 0.16));
        const message = buildRulingMessage(question, state.current.name, hits,
          materialBudget(window, RULING_SYSTEM_PROMPT, answerTokens));
        let raw = "";
        try {
          raw = await brain.chat(RULING_SYSTEM_PROMPT, message,
            { maxTokens: answerTokens, schema: RULING_SCHEMA });
        } catch (schemaError) {
          // Older WebLLM builds (or unsupported models) reject response_format.
          console.warn("Constrained decoding unavailable, falling back:", schemaError);
          raw = await brain.chat(RULING_SYSTEM_PROMPT, message, { maxTokens: answerTokens });
        }
        console.debug("[arbiter] raw ruling:", raw);
        renderRuling(view.body, verifyRuling(parseJSONObject(raw), pages));
      }
    }
  } catch (error) {
    view.body.innerHTML = `<div class="verdict none">Something went wrong</div>
      <p class="answer">${escapeHTML(error.message ?? String(error))}</p>`;
  } finally {
    state.busy = false;
    $("askButton").disabled = false;
  }
}

// ------------------------------------------------------------------- pages

async function showPage(pageNumber, quote) {
  const page = state.current.pages.find((p) => p.page === pageNumber);
  if (!page) return;
  $("pageTitle").textContent = `${state.current.name} — page ${pageNumber}`;

  let html = escapeHTML(page.text);
  if (quote) {
    const span = locateQuote(quote, page.text);
    if (span) {
      html = `${escapeHTML(page.text.slice(0, span.start))}<mark>${
        escapeHTML(page.text.slice(span.start, span.end))}</mark>${
        escapeHTML(page.text.slice(span.end))}`;
    }
  }
  $("pageText").innerHTML = html;
  $("pageText").hidden = false;
  $("pageCanvas").hidden = true;
  $("showText").classList.add("active");
  $("showScan").classList.remove("active");
  openSheet("pageSheet");
  $("pageSheet").querySelector("mark")?.scrollIntoView({ block: "center" });
  $("showScan").onclick = async () => {
    $("showScan").classList.add("active");
    $("showText").classList.remove("active");
    $("pageText").hidden = true;
    $("pageCanvas").hidden = false;
    const record = await storage.get(state.current.id);
    if (record?.pdf) await renderPage(record.pdf, pageNumber, $("pageCanvas"), window.innerWidth - 32);
  };
  $("showText").onclick = () => {
    $("showText").classList.add("active");
    $("showScan").classList.remove("active");
    $("pageText").hidden = false;
    $("pageCanvas").hidden = true;
  };
}

document.addEventListener("click", (event) => {
  const link = event.target.closest(".pagelink");
  if (link) showPage(Number(link.dataset.page), link.dataset.quote);
  if (event.target.matches("[data-close]")) event.target.closest("dialog").close();
});

// -------------------------------------------------------------------- games

function selectGame(game) {
  state.current = game;
  localStorage.setItem("arbiter.game", game.id);
  $("currentGame").textContent = game.name;
  $("gamesSheet").close();
}

async function refreshGames() {
  state.games = (await storage.all()).sort((a, b) => b.addedAt - a.addedAt);
  $("gameList").innerHTML = state.games.map((game) =>
    `<li class="row"><button data-game="${game.id}">${escapeHTML(game.name)}
       <span class="sub">${game.pages.length} pages</span></button>
       <button class="trash" data-remove="${game.id}" aria-label="Remove ${escapeHTML(game.name)}">✕</button></li>`).join("")
    || `<li><p class="status">No rulebooks yet. Add a PDF below.</p></li>`;
  for (const button of $("gameList").querySelectorAll("[data-game]")) {
    button.onclick = () => selectGame(state.games.find((g) => g.id === button.dataset.game));
  }
  for (const button of $("gameList").querySelectorAll("[data-remove]")) {
    button.onclick = async () => {
      await storage.remove(button.dataset.remove);
      if (state.current?.id === button.dataset.remove) {
        state.current = null;
        localStorage.removeItem("arbiter.game");
        $("currentGame").textContent = "No game";
      }
      await refreshGames();
    };
  }
  const remembered = state.games.find((g) => g.id === localStorage.getItem("arbiter.game"));
  if (remembered) selectGame(remembered);
  else if (state.current) $("currentGame").textContent = state.current.name;
}

async function addPDF(file, name) {
  const status = $("addStatus");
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
}

$("pdfInput").onchange = async (event) => {
  const file = event.target.files?.[0];
  if (!file) return;
  try {
    await addPDF(file, $("gameSearch").value.trim() || null);
  } catch (error) {
    $("addStatus").textContent = error.message ?? String(error);
  }
  event.target.value = "";
};

$("gameSearch").oninput = () => {
  const matches = suggestGames($("gameSearch").value, state.catalog);
  $("searchResults").innerHTML = matches.map((entry) =>
    `<li><button data-url="${entry.url}" data-name="${escapeHTML(entry.name)}">
      ${escapeHTML(entry.name)}<span class="sub">${entry.yearPublished ?? ""} · open the official PDF, then add it below</span>
    </button></li>`).join("");
  for (const button of $("searchResults").querySelectorAll("[data-url]")) {
    button.onclick = () => {
      $("gameSearch").value = button.dataset.name;
      window.open(button.dataset.url, "_blank", "noopener");
      $("addStatus").textContent = "Save that PDF, then tap “Add rulebook PDF”.";
    };
  }
};

// -------------------------------------------------------------------- model

function paintModelChip() {
  const chip = $("modelButton");
  chip.classList.toggle("ready", brain.ready);
  $("modelState").textContent = brain.ready ? "Ready" : "Model";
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

const openSheet = (id) => { const sheet = $(id); if (!sheet.open) sheet.showModal(); };
$("gamesButton").onclick = () => openSheet("gamesSheet");
$("modelButton").onclick = () => openSheet("modelSheet");
$("startButton")?.addEventListener("click", () => openSheet("gamesSheet"));
$("askForm").onsubmit = (event) => {
  event.preventDefault();
  const question = $("askInput").value.trim();
  if (!question) return;
  $("askInput").value = "";
  ask(question);
};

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
