// Renders a rulebook page the way the macOS app does: the real page, with the
// cited passage highlighted on top of it.

import * as pdfjs from "https://cdn.jsdelivr.net/npm/pdfjs-dist@4/build/pdf.min.mjs";
import { normalize } from "./verify.js";

const documents = new WeakMap();

async function documentFor(data) {
  if (!documents.has(data)) {
    documents.set(data, pdfjs.getDocument({ data: data.slice(0) }).promise);
  }
  return documents.get(data);
}

/**
 * Draws `pageNumber` into `canvas` and positions highlight boxes over the
 * words of `quote`. Returns the highlight rectangles so callers can scroll to
 * the first one.
 */
export async function renderPageWithHighlight({ data, pageNumber, quote, canvas, overlay, width, zoom = 1 }) {
  const document = await documentFor(data);
  const page = await document.getPage(Math.min(Math.max(pageNumber, 1), document.numPages));

  const unscaled = page.getViewport({ scale: 1 });
  const fit = width / unscaled.width;
  const ratio = window.devicePixelRatio || 1;
  const viewport = page.getViewport({ scale: fit * zoom });

  canvas.width = Math.floor(viewport.width * ratio);
  canvas.height = Math.floor(viewport.height * ratio);
  canvas.style.width = `${Math.floor(viewport.width)}px`;
  canvas.style.height = `${Math.floor(viewport.height)}px`;
  const context = canvas.getContext("2d");
  context.setTransform(ratio, 0, 0, ratio, 0, 0);
  await page.render({ canvasContext: context, viewport }).promise;

  overlay.style.width = canvas.style.width;
  overlay.style.height = canvas.style.height;
  overlay.innerHTML = "";
  if (!quote) return [];

  const boxes = highlightBoxes(await page.getTextContent(), quote, viewport);
  for (const box of boxes) {
    const mark = document_createMark(box);
    overlay.append(mark);
  }
  return boxes;
}

function document_createMark(box) {
  const mark = window.document.createElement("div");
  mark.className = "hl";
  mark.style.left = `${box.left}px`;
  mark.style.top = `${box.top}px`;
  mark.style.width = `${box.width}px`;
  mark.style.height = `${box.height}px`;
  return mark;
}

/** Finds which text runs make up the quote, then converts them to page boxes. */
function highlightBoxes(content, quote, viewport) {
  const items = content.items.filter((item) => "str" in item && item.str.trim());
  let normalized = "";
  const spans = [];
  for (const [index, item] of items.entries()) {
    const piece = normalize(item.str);
    if (!piece) continue;
    if (normalized) normalized += " ";
    spans.push({ index, start: normalized.length, end: normalized.length + piece.length });
    normalized += piece;
  }

  const needle = normalize(quote);
  let at = normalized.indexOf(needle);
  if (at < 0) {
    // PDFs break lines mid-sentence; settling for the opening words still lands
    // the reader on the right paragraph.
    const words = needle.split(" ");
    for (let take = Math.min(12, words.length); take >= 4 && at < 0; take -= 2) {
      at = normalized.indexOf(words.slice(0, take).join(" "));
    }
    if (at < 0) return [];
  }
  const until = at + needle.length;

  return spans
    .filter((span) => span.end > at && span.start < until)
    .map(({ index }) => {
      const item = items[index];
      const [, , , , x, y] = item.transform;
      const [left, bottom] = viewport.convertToViewportPoint(x, y);
      const height = Math.abs(item.transform[3]) * viewport.scale || 12;
      return {
        left, top: bottom - height,
        width: (item.width ?? 0) * viewport.scale, height: height * 1.15,
      };
    })
    .filter((box) => box.width > 1);
}

export async function pageCount(data) {
  return (await documentFor(data)).numPages;
}
