// Chunking + BM25, ported from ArbiterKit's TextIndex. No model needed:
// keyword retrieval is what puts the right rulebook passages in front of
// the LLM, and it runs instantly on a phone.

const K1 = 1.4;
const B = 0.75;

/**
 * Conservative suffix stripping so a player's words reach the rulebook's.
 * "technologies" and "Technology", "placing"/"place"/"places" all collapse to
 * one form — the single biggest cause of a rule being present but unfound.
 */
export function stem(token) {
  let t = token;
  if (t.length > 4 && t.endsWith("ies")) t = `${t.slice(0, -3)}y`;
  else if (t.length > 4 && t.endsWith("es")) t = t.slice(0, -1);
  else if (t.length > 3 && t.endsWith("s") && !t.endsWith("ss")) t = t.slice(0, -1);
  if (t.length > 5 && t.endsWith("ing")) t = t.slice(0, -3);
  else if (t.length > 4 && t.endsWith("ed")) t = t.slice(0, -2);
  if (t.length > 4 && (t.endsWith("e") || t.endsWith("y"))) t = t.slice(0, -1);
  return t;
}

/**
 * Words that carry no subject matter. BM25 handles them through idf, but
 * anything counting raw overlap must drop them: "See below for details on the
 * events" matched "unused on place field" purely on the word "on".
 */
export const STOPWORDS = new Set([
  "the", "and", "or", "of", "to", "in", "on", "at", "for", "with", "from", "by", "as",
  "is", "are", "was", "were", "be", "been", "it", "its", "this", "that", "these", "those",
  "you", "your", "we", "they", "he", "she", "if", "then", "than", "but", "not", "no",
  "do", "does", "did", "can", "may", "will", "would", "should", "could", "have", "has",
  "had", "what", "which", "who", "when", "where", "how", "all", "any", "each", "one",
  "some", "such", "only", "own", "same", "so", "up", "out", "about", "into", "over",
  "after", "before", "there", "here", "also", "them", "their", "his", "her", "our",
].map(stem));

/** Stemmed tokens with the empty words removed. */
export function contentTokens(text) {
  return tokenize(text).filter((token) => !STOPWORDS.has(token));
}

export function tokenize(text) {
  return text.toLowerCase().split(/[^a-z0-9]+/i).filter((t) => t.length > 1).map(stem);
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
    this.tokens = this.chunks.map((chunk) => tokenize(chunk.text));
    this.frequencies = this.tokens.map((tokens) => {
      const counts = new Map();
      for (const token of tokens) counts.set(token, (counts.get(token) ?? 0) + 1);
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

  /**
   * How often the query's adjacent word pairs appear adjacent in a chunk.
   *
   * Bag-of-words scoring cannot tell "what are Technology Tiles" from a list
   * that merely mentions technology and tiles separately — a short bankruptcy
   * list outranked the section defining them. Rewarding the intact phrase puts
   * the passage that actually discusses the thing first.
   */
  phraseHits(queryTerms, index) {
    if (queryTerms.length < 2) return 0;
    const tokens = this.tokens[index];
    let hits = 0;
    for (let q = 0; q < queryTerms.length - 1; q++) {
      for (let i = 0; i < tokens.length - 1; i++) {
        if (tokens[i] === queryTerms[q] && tokens[i + 1] === queryTerms[q + 1]) hits++;
      }
    }
    return hits;
  }

  /** BM25 over weighted terms; returns scored chunk indices, best first. */
  rank(weights, phrase = []) {
    const total = this.chunks.length;
    const scores = new Float64Array(total);
    for (const [term, weight] of weights) {
      const df = this.documentFrequency.get(term);
      if (!df) continue;
      const idf = Math.log((total - df + 0.5) / (df + 0.5) + 1);
      for (let i = 0; i < total; i++) {
        const tf = this.frequencies[i].get(term);
        if (!tf) continue;
        const norm = 1 - B + (B * this.lengths[i]) / Math.max(this.averageLength, 1);
        scores[i] += weight * ((idf * (tf * (K1 + 1))) / (tf + K1 * norm));
      }
    }
    if (phrase.length > 1) {
      for (let i = 0; i < total; i++) {
        if (scores[i] > 0) scores[i] += 1.5 * this.phraseHits(phrase, i);
      }
    }
    return [...scores.keys()]
      .filter((i) => scores[i] > 0)
      .sort((a, b) => scores[b] - scores[a]);
  }

  /**
   * Terms worth borrowing from the passages the question already found —
   * the rulebook's own vocabulary for the thing being asked about.
   */
  expansionTerms(seedIndices, exclude, limit = 8) {
    const total = this.chunks.length;
    const candidates = new Map();
    for (const index of seedIndices) {
      for (const [term, tf] of this.frequencies[index]) {
        if (exclude.has(term) || term.length < 3) continue;
        const df = this.documentFrequency.get(term) ?? 1;
        if (df > total * 0.5) continue; // too common to discriminate
        const idf = Math.log((total - df + 0.5) / (df + 0.5) + 1);
        candidates.set(term, (candidates.get(term) ?? 0) + tf * idf);
      }
    }
    return [...candidates.entries()]
      .sort((a, b) => b[1] - a[1])
      .slice(0, limit)
      .map(([term]) => term);
  }

  search(query, topK = 8) {
    return this.searchIndices(query, topK).map((i) => this.chunks[i]);
  }

  /** The same search as chunk indices, so it can be fused with other rankings. */
  searchIndices(query, topK = 8) {
    const terms = tokenize(query);
    if (!terms.length || !this.chunks.length) return [];

    const asked = new Set(terms);
    const weights = new Map([...asked].map((term) => [term, 1]));
    const first = this.rank(weights, terms);
    if (!first.length) return [];

    // Ask again using the rulebook's wording, learned from the best hits.
    for (const term of this.expansionTerms(first.slice(0, 3), asked)) {
      weights.set(term, 0.35);
    }
    const second = this.rank(weights, terms);

    // Keep the literal matches on top; expansion only adds what they missed.
    const ordered = [...new Set([...first.slice(0, 3), ...second])];
    return ordered.slice(0, topK);
  }
}
