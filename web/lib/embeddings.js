// Meaning-based retrieval in the browser.
//
// BM25 counts words, so a question in the player's language misses a rule in
// the publisher's: "left unused on place field" shares almost nothing with
// "Do not remove Character Tiles from actions you have not used yet". A small
// sentence embedding model puts those near each other because they mean the
// same thing. It is ~25 MB — nothing next to the 1.7 GB language model — and
// like everything else here it runs on the device.

const MODEL = "Xenova/all-MiniLM-L6-v2";

let pipelinePromise = null;

/** Loaded lazily: a rulebook that is never asked about never pays for this. */
async function extractor() {
  if (!pipelinePromise) {
    pipelinePromise = (async () => {
      const { pipeline, env } = await import(
        "https://cdn.jsdelivr.net/npm/@huggingface/transformers@3/dist/transformers.min.js");
      env.allowLocalModels = false;
      return pipeline("feature-extraction", MODEL, { dtype: "q8" });
    })().catch((error) => {
      pipelinePromise = null;
      throw error;
    });
  }
  return pipelinePromise;
}

export async function warmUp() {
  try {
    await extractor();
    return true;
  } catch (error) {
    console.warn("Semantic search unavailable:", error);
    return false;
  }
}

/** Mean-pooled, normalised vectors — cosine similarity becomes a dot product. */
export async function embed(texts, onProgress = () => {}) {
  const model = await extractor();
  const vectors = [];
  const batch = 8;
  for (let start = 0; start < texts.length; start += batch) {
    const slice = texts.slice(start, start + batch);
    const output = await model(slice, { pooling: "mean", normalize: true });
    const width = output.dims[1];
    for (let row = 0; row < slice.length; row++) {
      vectors.push(Float32Array.from(output.data.slice(row * width, (row + 1) * width)));
    }
    onProgress(Math.min(start + batch, texts.length), texts.length);
  }
  return vectors;
}

export function similarity(a, b) {
  let dot = 0;
  for (let i = 0; i < Math.min(a.length, b.length); i++) dot += a[i] * b[i];
  return dot;
}

/** Chunk indices, most similar first. */
export function rankBySimilarity(queryVector, vectors) {
  return vectors
    .map((vector, index) => [index, similarity(queryVector, vector)])
    .sort((a, b) => b[1] - a[1])
    .map(([index]) => index);
}

/**
 * Merges rankings without needing their scores to be comparable.
 *
 * Reciprocal rank fusion: each list contributes 1/(k + rank), so a passage
 * both methods like beats one only a single method loves. Lexical is better at
 * exact terms like "Technology Tile", semantic at paraphrase and typos.
 */
export function fuseRankings(rankings, { k = 60, limit = 8 } = {}) {
  const scores = new Map();
  for (const ranking of rankings) {
    ranking.forEach((index, position) => {
      scores.set(index, (scores.get(index) ?? 0) + 1 / (k + position + 1));
    });
  }
  return [...scores.entries()]
    .sort((a, b) => b[1] - a[1] || a[0] - b[0])
    .slice(0, limit)
    .map(([index]) => index);
}
