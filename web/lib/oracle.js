// The answer contract. Prompts are kept identical to the macOS app so both
// clients behave the same way, and every model claim is checked here before
// a user ever sees it.

import { TextIndex, contentTokens, tokenize } from "./retrieval.js";
import { verifyQuote } from "./verify.js";

export const RULING_SYSTEM_PROMPT = `You are Arbiter, a board game rules judge. You answer rules questions using ONLY the rulebook excerpts provided in the user message. You have no other knowledge of the game.

Respond with a single JSON object and nothing else (no markdown fences, no prose), with this exact shape:
{"verdict": "FOUND_IN_RULEBOOK" | "CONFLICTING" | "NOT_FOUND", "answer": string or null, "sources": [{"page": integer, "quote": string}], "notes": string or null}

Hard rules:
- Every claim in "answer" must be supported by at least one source whose "quote" is copied VERBATIM from an excerpt: exact wording, no paraphrasing, no ellipses. Keep quotes between 10 and 60 words.
- Each source's "page" must be the page number shown in the excerpt's header.
- If the excerpts do not clearly answer the question, use verdict "NOT_FOUND" with answer null. Never guess. Never answer from general board game knowledge.
- If the question is about a specific card, tile, or component that the excerpts never mention by name, do NOT generalize from broader rules: use "NOT_FOUND".
- Read every excerpt before answering. Restrictions win: if an excerpt says something may not, cannot, or never happens, your answer must say so. Never answer "yes" while citing a rule that forbids it.
- Your answer must agree with every quote you cite. If your quotes disagree with each other, use "CONFLICTING" and quote both passages.
- Keep "answer" under 60 words: one or two sentences that settle the question.
- "notes" is for brief caveats (edition differences, related rules worth checking). Otherwise null.`;

export const TEACHING_SYSTEM_PROMPT = `You are Arbiter, a board game rules teacher. You are given the text of the game's rulebook. Answer the user's request directly, concretely, and at exactly the depth they asked for.

Rules:
- Answer straight to the point. No filler, no "refer to the rulebook", no generic advice that could apply to any board game. Use the actual names, numbers, and terms from this rulebook.
- Match depth to the ask. "Teach me the game" = a complete structured walkthrough: goal, setup, turn structure, every action in detail, key restrictions, scoring, game end. A narrower ask ("explain combat") = deep on that area only, nothing else.
- Structure with markdown headings and lists where they genuinely help.
- Cite pages inline as [p. N] after the claims they support, using the page numbers from the section headers in the provided text.
- If the user asks for more detail on something you already explained, go DEEPER (edge cases, exact costs, exceptions), never repeat the same summary.
- If the rulebook genuinely doesn't cover something asked, say so explicitly in one line.`;

/**
 * Decoding-time contract. Everything is a plain string or integer because
 * grammar engines in browsers handle unions poorly; empty strings stand in
 * for null and are normalised away during verification.
 */
export const RULING_SCHEMA = {
  type: "object",
  properties: {
    verdict: { type: "string", enum: ["FOUND_IN_RULEBOOK", "CONFLICTING", "NOT_FOUND"] },
    answer: { type: "string" },
    sources: {
      type: "array",
      items: {
        type: "object",
        properties: { page: { type: "integer" }, quote: { type: "string" } },
        required: ["page", "quote"],
      },
    },
    notes: { type: "string" },
  },
  required: ["verdict", "answer", "sources", "notes"],
};

const TEACHING_SIGNALS = [
  "explain the rules", "explain all the rules", "explain the whole",
  "how do you play", "how to play", "how do i play", "how is it played",
  "teach me", "teach us", "walk me through", "walkthrough",
  "overview of", "give me an overview", "rules overview",
  "summarize the rules", "summary of the rules", "rules summary",
  "all the rules", "learn this game", "learn the game",
  "explain the setup", "how do i set up", "how to set up", "setup of the game",
  "what are the rules", "how does the game work", "how does this game work",
  "explain scoring", "how does scoring work", "how do i win", "how do you win",
];

export function classify(question) {
  const lowered = question.toLowerCase();
  if (TEACHING_SIGNALS.some((signal) => lowered.includes(signal))) return "teaching";
  if (lowered.startsWith("explain ") && lowered.length > 20) return "teaching";
  return "ruling";
}

const RESTRICTION_MARKERS = [
  "may not", "must not", "cannot", "can not", "can't", "never", "no more than",
  "at most", "only", "not allowed", "is forbidden", "you do not", "does not",
];

function sentencesOf(text) {
  return text
    .replace(/\n/g, " ")
    .split(/[.!?•]|\s+-\s+/)
    .map((piece) => piece.replace(/\s+/g, " ").trim())
    .filter(Boolean)
    .map((piece) => (piece.endsWith(".") ? piece : `${piece}.`));
}

/**
 * Sentences in the retrieved passages that forbid or limit something and talk
 * about what was asked.
 *
 * The characteristic small-model failure is not missing the rule — it is
 * reading the permissive sentence, quoting that, and never noticing the
 * restriction three lines below. So the restrictions are put in front of the
 * model before it answers, and in front of the auditor afterwards.
 */
export function restrictions(question, hits, limit = 5) {
  const asked = new Set(contentTokens(question));
  const found = [];
  const seen = new Set();
  for (const hit of hits) {
    for (const sentence of sentencesOf(hit.text)) {
      const words = sentence.split(" ").length;
      if (words < 4 || words > 50) continue;
      const lowered = sentence.toLowerCase();
      if (!RESTRICTION_MARKERS.some((marker) => lowered.includes(marker))) continue;
      const overlap = contentTokens(sentence).filter((term) => asked.has(term)).length;
      if (overlap < 2 || seen.has(lowered)) continue;
      seen.add(lowered);
      found.push({ sentence, overlap, page: hit.page });
    }
  }
  return found.sort((a, b) => b.overlap - a.overlap).slice(0, limit);
}

/**
 * The sentences from the retrieved passages that best match the question.
 *
 * When there is no answer, the model's own notes used to be shown — and they
 * are the one thing here nobody verifies. Two NOT_FOUNDs in a row claimed
 * opposite things about what the rulebook discusses, because prose about the
 * book is guesswork dressed as fact. Real sentences from real pages can be
 * checked by the reader, and often settle the question themselves.
 */
export function closestPassages(question, hits, limit = 3) {
  const asked = new Set(contentTokens(question));
  const found = [];
  const seen = new Set();
  // Only the passages retrieval ranked highest, and only whole sentences:
  // chunks start mid-word, so their first fragment reads as "n a tile if it is
  // not available anymore" and helps nobody.
  for (const hit of hits.slice(0, 3)) {
    for (const sentence of sentencesOf(hit.text)) {
      const words = sentence.split(" ").length;
      if (words < 6 || words > 45) continue;
      if (!/^[A-Z0-9"“]/.test(sentence)) continue;
      const terms = contentTokens(sentence);
      const overlap = terms.filter((term) => asked.has(term)).length;
      const key = sentence.toLowerCase().slice(0, 40);
      if (overlap < 2 || seen.has(key)) continue;
      seen.add(key);
      found.push({ page: hit.page, quote: sentence, score: overlap / Math.sqrt(terms.length) });
    }
  }
  return found.sort((a, b) => b.score - a.score).slice(0, limit);
}

export function buildRulingMessage(question, gameName, hits, budget = 7000) {
  let excerpts = "";
  let used = 0;
  let shown = 0;
  for (const chunk of hits) {
    const room = budget - used;
    if (room < 400) break;
    const text = chunk.text.length > room ? `${chunk.text.slice(0, room)}…` : chunk.text;
    excerpts += `--- Excerpt ${++shown} | ${chunk.doc} | page ${chunk.page} ---\n${text}\n\n`;
    used += text.length;
  }
  const limits = restrictions(question, hits);
  const limitBlock = limits.length
    ? `\nRestrictions in these excerpts — your answer must agree with every one of them:\n${
        limits.map((l) => `- ${l.sentence}`).join("\n")}\n`
    : "";
  return `Game: ${gameName}\nQuestion: ${question}\n\nRulebook excerpts:\n${excerpts}${limitBlock}`;
}

/** Teaching gets far more material than a ruling, bounded so phones cope. */
export function buildTeachingMessage(question, gameName, pages, budget = 6000) {
  const total = pages.reduce((sum, page) => sum + page.text.length + 20, 0);
  let material = "";
  let full = total <= budget;
  if (full) {
    for (const page of pages) material += `=== page ${page.page} ===\n${page.text}\n\n`;
  } else {
    for (const chunk of new TextIndex(pages).search(question, 24)) {
      if (material.length + chunk.text.length > budget) continue;
      material += `=== page ${chunk.page} ===\n${chunk.text}\n\n`;
    }
  }
  return {
    full,
    message: `Game: ${gameName}\n\nRulebook text${full ? "" : " (most relevant sections)"}:\n${material}\nRequest: ${question}\n\nReminder: answer the request directly at the depth asked, use this game's actual terms and numbers, and cite pages inline as [p. N] (the page numbers from the === headers above) after the claims they support.`,
  };
}

/** Qwen3.x-style models can emit reasoning blocks; they are never the answer. */
export function stripThinking(text) {
  return text
    .replace(/<think>[\s\S]*?<\/think>/gi, "")
    .replace(/<think>[\s\S]*$/i, "")
    .replace(/^\s*```(?:json|markdown)?\s*/i, "")
    .replace(/```\s*$/i, "")
    .trim();
}

/** Rough but deliberately pessimistic: rulebook text tokenizes badly. */
export const CHARS_PER_TOKEN = 3.2;

/**
 * How many characters of rulebook we can afford to send, given the model's
 * context window and the room the answer needs. Browser models are small —
 * overflowing the window is the difference between an answer and an error.
 */
export function materialBudget(contextWindow, systemPrompt, answerTokens) {
  const spent = systemPrompt.length / CHARS_PER_TOKEN + answerTokens + 320;
  return Math.max(1200, Math.floor((contextWindow - spent) * CHARS_PER_TOKEN));
}

export const CHECK_SYSTEM_PROMPT = `You are checking whether a board game rules answer is actually supported by the rulebook quotes it cites. You are strict and literal.

Respond with a single JSON object and nothing else:
{"supported": "yes" | "no", "reason": string}

Answer "no" when:
- The answer permits something a quote forbids ("may not", "cannot", "never", "only", "no more than"), or forbids something a quote permits.
- The answer states a number, cost, or limit that no quote states.
- The quotes are about a different subject than the question.
Answer "yes" only when the quotes plainly state what the answer claims. Keep "reason" to one short sentence.`;

export const CHECK_SCHEMA = {
  type: "object",
  properties: {
    supported: { type: "string", enum: ["yes", "no"] },
    reason: { type: "string" },
  },
  required: ["supported", "reason"],
};

export function buildCheckMessage(question, ruling, limits = []) {
  const quotes = ruling.sources
    .map((source, i) => `Quote ${i + 1} (page ${source.page}): "${source.quote}"`)
    .join("\n");
  const limitBlock = limits.length
    ? `\n\nOther rules from the same pages — the answer must not contradict any of these:\n${
        limits.map((l) => `- ${l.sentence}`).join("\n")}`
    : "";
  return `Question: ${question}\n\nProposed answer: ${ruling.answer}\n\nCited rulebook quotes:\n${quotes}${limitBlock}\n\nIs the proposed answer supported, and does it contradict nothing above?`;
}

/**
 * Small models reason poorly but check well. When the checker rejects an
 * answer we keep the verified quotes and drop the claim, because showing a
 * confident contradiction is worse than showing the rule itself.
 */
export function applyCheck(ruling, check, limits = [], pages = []) {
  if ((check?.supported ?? "yes") === "yes") return ruling;

  // The restriction that sank the answer is a real sentence on a real page.
  // Showing it beats showing nothing: the reader gets the rule even though the
  // model could not phrase the answer.
  const sources = [];
  const seen = new Set();
  for (const limit of limits.slice(0, 2)) {
    const page = pages.find((p) => p.page === limit.page && verifyQuote(limit.sentence, p.text))
      ?? pages.find((p) => verifyQuote(limit.sentence, p.text));
    if (!page || seen.has(limit.sentence)) continue;
    seen.add(limit.sentence);
    sources.push({ page: page.page, quote: limit.sentence, verified: true });
  }
  for (const source of ruling.sources) {
    if (seen.has(source.quote)) continue;
    seen.add(source.quote);
    sources.push(source);
  }

  return {
    verdict: "CONFLICTING",
    answer: null,
    sources,
    notes: `The answer didn't hold up against the rulebook, so it was withheld — read the rules below.${
      check.reason ? ` (${check.reason.trim()})` : ""}`,
  };
}

/**
 * Closes a JSON object that stopped mid-flight.
 *
 * A long answer runs into the token limit and the reply ends inside a string,
 * which used to surface as "the model answered in prose" while showing perfectly
 * good JSON. Everything before the cut is still usable: shut the open string,
 * drop the dangling key, and balance the braces.
 */
function closeTruncated(text) {
  let inString = false;
  let escaped = false;
  const open = [];
  for (const character of text) {
    if (escaped) { escaped = false; continue; }
    if (character === "\\") { escaped = true; continue; }
    if (inString) { if (character === '"') inString = false; continue; }
    if (character === '"') { inString = true; continue; }
    if (character === "{" || character === "[") open.push(character === "{" ? "}" : "]");
    else if (character === "}" || character === "]") open.pop();
  }
  let out = inString ? `${text}"` : text;
  out = out.replace(/,\s*"[^"]*"\s*:?\s*$/, "").replace(/[,:]\s*$/, "");
  while (open.length) out += open.pop();
  return out;
}

export function parseJSONObject(input) {
  const raw = stripThinking(input);
  const start = raw.indexOf("{");
  if (start < 0) {
    throw new Error(`The model answered in prose instead of JSON: "${raw.slice(0, 120)}…"`);
  }
  const end = raw.lastIndexOf("}");
  const candidates = [];
  if (end > start) candidates.push(raw.slice(start, end + 1));
  candidates.push(closeTruncated(raw.slice(start)));

  for (const body of candidates) {
    for (const attempt of [body, body
      // Small models trail commas and quote keys with apostrophes.
      .replace(/,\s*([}\]])/g, "$1")
      .replace(/([{,]\s*)'([^']+)'\s*:/g, '$1"$2":')]) {
      try {
        return JSON.parse(attempt);
      } catch { /* try the next repair */ }
    }
  }
  throw new Error(`The model's reply could not be read as JSON: "${raw.slice(0, 120)}…"`);
}

/**
 * Drops citations that cannot be found in the rulebook and downgrades any
 * "found" verdict left with no evidence. This is what makes a small model
 * safe to trust: it cannot invent a quote that survives this step.
 */
export function verifyRuling(model, pages) {
  const byPage = new Map();
  for (const page of pages) {
    if (!byPage.has(page.page)) byPage.set(page.page, []);
    byPage.get(page.page).push(page);
  }

  const sources = [];
  const seen = new Set();
  let dropped = 0;

  for (const source of model.sources ?? []) {
    const quote = (source?.quote ?? "").trim();
    if (!quote) { dropped++; continue; }
    const key = quote.toLowerCase().replace(/\s+/g, " ");
    if (seen.has(key)) continue;
    seen.add(key);

    const claimed = Number(source.page);
    const candidates = [claimed, claimed - 1, claimed + 1]
      .flatMap((p) => byPage.get(p) ?? [])
      .concat(pages);
    const match = candidates.find((page) => verifyQuote(quote, page.text));
    if (match) sources.push({ page: match.page, quote, verified: true });
    else dropped++;
  }

  const verdict = ["FOUND_IN_RULEBOOK", "CONFLICTING", "NOT_FOUND"].includes(model.verdict)
    ? model.verdict : "NOT_FOUND";
  const blank = (value) => (typeof value === "string" && value.trim() ? value.trim() : null);
  let notes = blank(model.notes);

  if (verdict !== "NOT_FOUND") {
    if (!sources.length) {
      return {
        verdict: "NOT_FOUND", answer: null, sources: [],
        notes: "The model's citations could not be found in the rulebook, so the answer was withheld.",
      };
    }
    if (dropped) {
      notes = [notes, `${dropped} unverifiable citation(s) were dropped.`].filter(Boolean).join(" ");
    }
    return { verdict, answer: blank(model.answer), sources, notes };
  }
  return { verdict: "NOT_FOUND", answer: null, sources: [], notes };
}

const PAGE_CITATION = /\[p+\.?\s*(\d{1,3})(?:\s*[-–,]\s*(\d{1,3}))?\]/gi;

export function extractCitedPages(text) {
  const pages = new Set();
  for (const match of text.matchAll(PAGE_CITATION)) {
    for (const group of [match[1], match[2]]) if (group) pages.add(Number(group));
  }
  return [...pages].sort((a, b) => a - b);
}

// ----------------------------------------------------------- second look

/**
 * Small models often know the rule and still return NOT_FOUND, because the
 * contract demands a verbatim quote and copying exactly is the part they are
 * worst at. The knowledge leaks into "notes" instead: an Orléans ask returned
 * NOT_FOUND while noting "the general rule is that only 1 technology tile may
 * be placed per place" — the answer, discarded for want of a citation.
 *
 * Rather than promote the note (which would show an answer no quote backs),
 * hand it back and ask for the sentence. Verification still runs on whatever
 * comes back, so an invented quote is dropped exactly as before; the only
 * change is that a real rule stops being thrown away.
 */
export function buildSecondLookMessage(question, notes, gameName, hits, budget) {
  return `${buildRulingMessage(question, gameName, hits, budget)}
You already read these excerpts and answered NOT_FOUND, but wrote this note:
"${notes}"

If an excerpt above states that, answer FOUND_IN_RULEBOOK and copy the exact sentence that states it as your quote. If no excerpt states it, answer NOT_FOUND again — do not invent a quote.`;
}
