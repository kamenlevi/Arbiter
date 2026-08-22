// The rulebook viewer: the real pages, with the cited passage highlighted on
// them. Two modes, because they answer different needs — continuous scrolling
// to read the book, single page to study the one page an answer came from.

import * as pdfjs from "https://cdn.jsdelivr.net/npm/pdfjs-dist@4/build/pdf.min.mjs";
import { normalize } from "./verify.js";

const documents = new WeakMap();

async function documentFor(data) {
  if (!documents.has(data)) {
    documents.set(data, pdfjs.getDocument({ data: data.slice(0) }).promise);
  }
  return documents.get(data);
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

async function paint(page, canvas, viewport) {
  const ratio = window.devicePixelRatio || 1;
  canvas.width = Math.floor(viewport.width * ratio);
  canvas.height = Math.floor(viewport.height * ratio);
  canvas.style.width = `${Math.floor(viewport.width)}px`;
  canvas.style.height = `${Math.floor(viewport.height)}px`;
  const context = canvas.getContext("2d");
  context.setTransform(ratio, 0, 0, ratio, 0, 0);
  await page.render({ canvasContext: context, viewport }).promise;
}

/**
 * A cropped, zoomed image of just the cited passage — the PyCharm hover
 * preview applied to a rulebook: the few lines that answer the question,
 * large enough to read without leaving the answer.
 */
export async function quoteLens({ data, pageNumber, quote, width = 460, pad = 10 }) {
  const document_ = await documentFor(data);
  const page = await document_.getPage(Math.min(Math.max(pageNumber, 1), document_.numPages));
  const probe = page.getViewport({ scale: 1 });
  const boxes = highlightBoxes(await page.getTextContent(), quote, probe);
  if (!boxes.length) return null;

  const left = Math.max(0, Math.min(...boxes.map((b) => b.left)) - pad);
  const right = Math.min(probe.width, Math.max(...boxes.map((b) => b.left + b.width)) + pad);
  const top = Math.max(0, Math.min(...boxes.map((b) => b.top)) - pad);
  const bottom = Math.min(probe.height, Math.max(...boxes.map((b) => b.top + b.height)) + pad);
  const cropWidth = Math.max(right - left, 40);
  const cropHeight = Math.max(bottom - top, 12);

  // Zoom so the passage fills the lens, but never blow it up past legibility.
  const scale = Math.min(3, Math.max(1, width / cropWidth));
  const viewport = page.getViewport({ scale });
  const full = window.document.createElement("canvas");
  await paint(page, full, viewport);

  const ratio = window.devicePixelRatio || 1;
  const lens = window.document.createElement("canvas");
  lens.width = Math.floor(cropWidth * scale * ratio);
  lens.height = Math.floor(cropHeight * scale * ratio);
  lens.style.width = `${Math.floor(cropWidth * scale)}px`;
  lens.style.height = `${Math.floor(cropHeight * scale)}px`;
  const context = lens.getContext("2d");
  context.drawImage(full,
    left * scale * ratio, top * scale * ratio,
    cropWidth * scale * ratio, cropHeight * scale * ratio,
    0, 0, lens.width, lens.height);

  // Mark the exact words, the way the big pane does.
  context.fillStyle = "rgba(255, 214, 10, 0.30)";
  for (const box of highlightBoxes(await page.getTextContent(), quote, viewport)) {
    context.fillRect(
      (box.left - left * scale) * ratio, (box.top - top * scale) * ratio,
      box.width * ratio, box.height * ratio);
  }
  return lens;
}

/**
 * Manages the page pane. In "scroll" mode every page is stacked and rendered
 * as it comes into view; in "page" mode only the current one exists.
 */
export class RulebookView {
  constructor({ scroll, stage }) {
    this.scroll = scroll;
    this.stage = stage;
    this.mode = "scroll";
    this.zoom = 1;
    this.data = null;
    this.document = null;
    this.current = 1;
    this.quote = null;
    this.observer = null;
  }

  get pageCount() {
    return this.document?.numPages ?? 1;
  }

  async open(data, { mode = this.mode, page = 1, quote = null } = {}) {
    this.data = data;
    this.document = await documentFor(data);
    this.mode = mode;
    this.current = Math.min(Math.max(page, 1), this.pageCount);
    this.quote = quote;
    await this.build();
  }

  async setMode(mode) {
    if (mode === this.mode || !this.document) return;
    this.mode = mode;
    await this.build();
    await this.show(this.current, this.quote);
  }

  async setZoom(zoom) {
    this.zoom = Math.min(4, Math.max(0.4, zoom));
    if (!this.document) return;
    await this.build();
    await this.show(this.current, this.quote, { keepScroll: true });
  }

  /** Lays out empty, correctly-sized slots; pixels arrive when they're needed. */
  async build() {
    this.observer?.disconnect();
    this.stage.innerHTML = "";
    if (!this.document) return;

    const width = Math.max(240, (this.scroll.clientWidth || 520) - 28) * this.zoom;
    const first = await this.document.getPage(1);
    const shape = first.getViewport({ scale: 1 });
    const numbers = this.mode === "scroll"
      ? Array.from({ length: this.pageCount }, (_, i) => i + 1)
      : [this.current];

    for (const number of numbers) {
      const wrap = window.document.createElement("div");
      wrap.className = "pagewrap";
      wrap.dataset.page = String(number);
      wrap.style.width = `${Math.floor(width)}px`;
      wrap.style.height = `${Math.floor((width / shape.width) * shape.height)}px`;
      wrap.innerHTML = `<canvas></canvas><div class="overlay"></div>`;
      this.stage.append(wrap);
    }

    this.observer = new IntersectionObserver((entries) => {
      for (const entry of entries) {
        if (entry.isIntersecting) this.render(entry.target);
      }
    }, { root: this.scroll, rootMargin: "300px 0px" });
    for (const wrap of this.stage.children) this.observer.observe(wrap);
  }

  async render(wrap) {
    if (wrap.dataset.rendered === String(this.zoom)) return;
    wrap.dataset.rendered = String(this.zoom);
    const number = Number(wrap.dataset.page);
    const page = await this.document.getPage(number);
    const width = Number.parseFloat(wrap.style.width);
    const viewport = page.getViewport({ scale: width / page.getViewport({ scale: 1 }).width });
    const canvas = wrap.querySelector("canvas");
    await paint(page, canvas, viewport);
    wrap.style.height = canvas.style.height;
    if (number === this.current && this.quote) await this.mark(wrap, page, viewport);
  }

  async mark(wrap, page, viewport) {
    const overlay = wrap.querySelector(".overlay");
    overlay.innerHTML = "";
    const boxes = highlightBoxes(await page.getTextContent(), this.quote, viewport);
    for (const box of boxes) {
      const mark = window.document.createElement("div");
      mark.className = "hl";
      mark.style.cssText =
        `left:${box.left}px;top:${box.top}px;width:${box.width}px;height:${box.height}px`;
      overlay.append(mark);
    }
    return boxes;
  }

  /** Brings a page into view and highlights the quote on it. */
  async show(pageNumber, quote = null, { keepScroll = false } = {}) {
    if (!this.document) return;
    this.current = Math.min(Math.max(pageNumber, 1), this.pageCount);
    this.quote = quote;
    for (const wrap of this.stage.children) wrap.querySelector(".overlay").innerHTML = "";

    if (this.mode === "page") await this.build();
    const wrap = this.stage.querySelector(`[data-page="${this.current}"]`);
    if (!wrap) return;
    await this.render(wrap);

    const page = await this.document.getPage(this.current);
    const width = Number.parseFloat(wrap.style.width);
    const viewport = page.getViewport({ scale: width / page.getViewport({ scale: 1 }).width });
    const boxes = quote ? await this.mark(wrap, page, viewport) : [];
    if (keepScroll) return;

    // Land on the quote itself when there is one, otherwise the page top.
    const offset = boxes.length ? Math.min(...boxes.map((b) => b.top)) - 100 : 0;
    this.scroll.scrollTop = Math.max(0, wrap.offsetTop - this.stage.offsetTop + offset);
  }
}
