// The trust core, ported from ArbiterKit's QuoteVerifier/QuoteLocator.
// A quote only counts as evidence if it actually appears in the rulebook,
// modulo the noise PDF text extraction introduces.

const SUBSTITUTIONS = new Map([
  ["’", "'"], ["‘", "'"], ["“", '"'], ["”", '"'],
  ["­", ""], ["ﬁ", "fi"], ["ﬂ", "fl"],
]);

export function normalize(text) {
  let out = "";
  for (const ch of text) {
    const sub = SUBSTITUTIONS.get(ch);
    out += sub === undefined ? ch.toLowerCase() : sub;
  }
  return out.split(/\s+/).filter(Boolean).join(" ");
}

/** True when `quote` appears verbatim in `source` (whitespace/case tolerant). */
export function verifyQuote(quote, source) {
  const needle = normalize(quote);
  if (needle.length < 10) return false;
  return normalize(source).includes(needle);
}

/**
 * Character range of `quote` inside the raw `pageText`, or null.
 * Walks a normalized copy while remembering where each character came from,
 * so highlights land on the original text rather than a cleaned-up copy.
 */
export function locateQuote(quote, pageText) {
  const needle = normalize(quote);
  if (needle.length < 10) return null;

  let normalized = "";
  const map = [];
  let pendingSpace = false;
  let index = 0;

  for (const ch of pageText) {
    const sub = SUBSTITUTIONS.get(ch);
    const replaced = sub === undefined ? ch.toLowerCase() : sub;
    if (replaced === "") { index += ch.length; continue; }
    if (/^\s+$/.test(replaced)) { pendingSpace = true; index += ch.length; continue; }
    if (pendingSpace) {
      if (normalized.length) { normalized += " "; map.push(index); }
      pendingSpace = false;
    }
    for (const piece of replaced) { normalized += piece; map.push(index); }
    index += ch.length;
  }

  const at = normalized.indexOf(needle);
  if (at < 0) return null;
  const start = map[at];
  const lastIndex = map[at + needle.length - 1];
  return { start, end: Math.min(pageText.length, lastIndex + 1) };
}
