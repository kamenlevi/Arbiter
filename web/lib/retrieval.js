// Chunking + BM25, ported from ArbiterKit's TextIndex. No model needed:
// keyword retrieval is what puts the right rulebook passages in front of
// the LLM, and it runs instantly on a phone.

const K1 = 1.4;
const B = 0.75;

export function tokenize(text) {
  return text.toLowerCase().split(/[^a-z0-9]+/i).filter((t) => t.length > 1);
}

export function splitIntoChunks(text, chunkSize = 1200, overlap = 200) {
  const trimmed = text.trim();
  if (!trimmed) return [];
  if (trimmed.length <= chunkSize) return [trimmed];
  const pieces = [];
  let start = 0;
  while (start < trimmed.length) {
    const end = Math.min(start + chunkSize, trimmed.length);
    pieces.push(trimmed.slice(start, end));
    if (end === trimmed.length) break;
    start = Math.max(0, end - overlap);
  }
  return pieces;
}

export class TextIndex {
  /** pages: [{ page: number, text: string, doc?: string }] */
  constructor(pages, chunkSize = 1200, overlap = 200) {
    this.chunks = [];
    for (const page of pages) {
      for (const piece of splitIntoChunks(page.text, chunkSize, overlap)) {
        this.chunks.push({ page: page.page, doc: page.doc ?? "rulebook", text: piece });
      }
    }
    this.frequencies = this.chunks.map((chunk) => {
      const counts = new Map();
      for (const token of tokenize(chunk.text)) counts.set(token, (counts.get(token) ?? 0) + 1);
      return counts;
    });
    this.lengths = this.frequencies.map((f) => [...f.values()].reduce((a, b) => a + b, 0));
    this.averageLength = this.lengths.length
      ? this.lengths.reduce((a, b) => a + b, 0) / this.lengths.length : 0;
    this.documentFrequency = new Map();
    for (const counts of this.frequencies) {
      for (const term of counts.keys()) {
        this.documentFrequency.set(term, (this.documentFrequency.get(term) ?? 0) + 1);
      }
    }
  }

  search(query, topK = 8) {
    const terms = tokenize(query);
    if (!terms.length || !this.chunks.length) return [];
    const total = this.chunks.length;
    const scores = new Float64Array(total);

    for (const term of new Set(terms)) {
      const df = this.documentFrequency.get(term);
      if (!df) continue;
      const idf = Math.log((total - df + 0.5) / (df + 0.5) + 1);
      for (let i = 0; i < total; i++) {
        const tf = this.frequencies[i].get(term);
        if (!tf) continue;
        const norm = 1 - B + (B * this.lengths[i]) / Math.max(this.averageLength, 1);
        scores[i] += (idf * (tf * (K1 + 1))) / (tf + K1 * norm);
      }
    }

    return [...scores.keys()]
      .filter((i) => scores[i] > 0)
      .sort((a, b) => scores[b] - scores[a])
      .slice(0, topK)
      .map((i) => this.chunks[i]);
  }
}
