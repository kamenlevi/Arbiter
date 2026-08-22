// Rulebook ingestion (PDF -> per-page text) and on-device storage.
// Everything stays in the browser: no upload, no server, works offline once
// a game has been added.

import * as pdfjs from "https://cdn.jsdelivr.net/npm/pdfjs-dist@4/build/pdf.min.mjs";

pdfjs.GlobalWorkerOptions.workerSrc =
  "https://cdn.jsdelivr.net/npm/pdfjs-dist@4/build/pdf.worker.min.mjs";

const DB_NAME = "arbiter";
const STORE = "games";

function openDatabase() {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open(DB_NAME, 1);
    request.onupgradeneeded = () => {
      if (!request.result.objectStoreNames.contains(STORE)) {
        request.result.createObjectStore(STORE, { keyPath: "id" });
      }
    };
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
}

async function withStore(mode, run) {
  const db = await openDatabase();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(STORE, mode);
    const result = run(tx.objectStore(STORE));
    tx.oncomplete = () => resolve(result.result ?? result);
    tx.onerror = () => reject(tx.error);
  });
}

export const storage = {
  all: () => withStore("readonly", (store) => store.getAll()),
  get: (id) => withStore("readonly", (store) => store.get(id)),
  put: (game) => withStore("readwrite", (store) => store.put(game)),
  remove: (id) => withStore("readwrite", (store) => store.delete(id)),
};

/** Extracts one text blob per page, preserving reading order and line breaks. */
export async function extractPages(data, onProgress = () => {}) {
  const document = await pdfjs.getDocument({ data }).promise;
  const pages = [];
  for (let number = 1; number <= document.numPages; number++) {
    const page = await document.getPage(number);
    const content = await page.getTextContent();
    let text = "";
    let lastY = null;
    for (const item of content.items) {
      if (!("str" in item)) continue;
      const y = item.transform[5];
      if (lastY !== null && Math.abs(y - lastY) > 2) text += "\n";
      text += item.str;
      if (item.hasEOL) text += "\n";
      lastY = y;
    }
    pages.push({ page: number, doc: "rulebook", text: text.trim() });
    onProgress(number, document.numPages);
  }
  if (!pages.some((page) => page.text.length > 40)) {
    throw new Error("No text found in this PDF. It may be a scan — photos with OCR are not supported in the web version yet.");
  }
  return pages;
}

/** Renders one page to a canvas, for readers who want the real layout. */
export async function renderPage(data, pageNumber, canvas, maxWidth) {
  const document = await pdfjs.getDocument({ data: data.slice(0) }).promise;
  const page = await document.getPage(pageNumber);
  const base = page.getViewport({ scale: 1 });
  const scale = Math.min(3, Math.max(1, maxWidth / base.width)) * (window.devicePixelRatio || 1);
  const viewport = page.getViewport({ scale });
  canvas.width = viewport.width;
  canvas.height = viewport.height;
  canvas.style.width = "100%";
  await page.render({ canvasContext: canvas.getContext("2d"), viewport }).promise;
}

export async function loadCuratedIndex() {
  try {
    const response = await fetch("./data/rulebook-index.json");
    if (!response.ok) return [];
    return (await response.json()).entries ?? [];
  } catch {
    return [];
  }
}

export function suggestGames(query, entries, limit = 6) {
  const trimmed = query.trim().toLowerCase();
  if (trimmed.length < 2) return [];
  const prefix = [];
  const word = [];
  const substring = [];
  for (const entry of entries) {
    const name = entry.name.toLowerCase();
    if (name.startsWith(trimmed)) prefix.push(entry);
    else if (name.split(/\s+/).some((part) => part.startsWith(trimmed))) word.push(entry);
    else if (name.includes(trimmed)) substring.push(entry);
    if (prefix.length >= limit) break;
  }
  return [...prefix, ...word, ...substring].slice(0, limit);
}

/** Reads a response body into bytes, reporting progress when length is known. */
async function readAll(response, onProgress) {
  const total = Number(response.headers.get("content-length") ?? 0);
  if (!response.body || !total) return new Uint8Array(await response.arrayBuffer());
  const reader = response.body.getReader();
  const parts = [];
  let done = 0;
  for (;;) {
    const chunk = await reader.read();
    if (chunk.done) break;
    parts.push(chunk.value);
    done += chunk.value.length;
    onProgress(done, total);
  }
  const bytes = new Uint8Array(done);
  let offset = 0;
  for (const part of parts) { bytes.set(part, offset); offset += part.length; }
  return bytes;
}

async function sha256(bytes) {
  if (!crypto?.subtle) return null;
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/**
 * Gets the official rulebook without the user ever handling a file.
 *
 * Tried in order: the publisher directly (a few do send CORS headers, and that
 * keeps the bytes entirely between the user and the publisher), then the
 * relay. The index ships a sha256, so a file that changed underneath us — or a
 * relay returning something else — is detectable rather than silently trusted.
 */
export async function fetchRulebook(entry, onProgress = () => {}) {
  const attempts = [
    { url: entry.url, init: { mode: "cors" } },
    { url: `./rulebook?bgg=${entry.bggID}`, init: {} },
  ];
  let lastError = new Error("could not reach the rulebook");
  for (const attempt of attempts) {
    try {
      const response = await fetch(attempt.url, attempt.init);
      if (!response.ok) throw new Error(`server returned ${response.status}`);
      const bytes = await readAll(response, onProgress);
      if (bytes.length < 1000 || String.fromCharCode(...bytes.slice(0, 4)) !== "%PDF") {
        throw new Error("that wasn't a PDF");
      }
      const digest = await sha256(bytes);
      return { bytes, changed: Boolean(entry.sha256 && digest && digest !== entry.sha256) };
    } catch (error) {
      lastError = error;
    }
  }
  throw lastError;
}
