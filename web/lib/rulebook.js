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
