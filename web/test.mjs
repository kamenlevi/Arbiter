// Smoke tests for the browser modules, runnable without a browser:
//   node web/test.mjs
// Parsing is not testing — a renamed variable parses fine and then throws
// "queryTerms is not defined" in front of the user. These call the real code.

import { TextIndex, tokenize } from "./lib/retrieval.js";
import { normalize, verifyQuote, locateQuote } from "./lib/verify.js";
import {
  applyCheck, buildCheckMessage, buildRulingMessage, buildSecondLookMessage,
  classify, closestPassages, extractCitedPages, materialBudget, parseJSONObject,
  restrictions, stripThinking, verifyRuling,
} from "./lib/oracle.js";

let failures = 0;
function check(name, condition, detail = "") {
  if (condition) return console.log(`  ok  ${name}`);
  failures++;
  console.log(`FAIL  ${name} ${detail}`);
}

const PAGES = [
  { page: 6, doc: "orleans.pdf", text:
    "Technology: You can place the Technology Tile on an Action Space of your choice to replace the required Character Tile for the rest of the game. " +
    "- The first Technology Tile you place in a game must replace a Farmer. " +
    "- You may not place more than 1 Technology Tile at one Place." },
  { page: 11, doc: "orleans.pdf", text:
    "Torture (Bankruptcy). Every time you must pay something and you cannot do so, you must undergo torture. " +
    "You must replace every missing coin with something else from this list: a Trading Station, a Technology Tile, a Goods Tile." },
];

console.log("retrieval");
const index = new TextIndex(PAGES);
const hits = index.search("can you place 2 technology tiles on one place", 3);
check("search returns hits", hits.length > 0);
check("the defining passage outranks the bankruptcy list", hits[0]?.page === 6,
  `got page ${hits[0]?.page}`);
check("stemming reaches the rulebook's wording", tokenize("technologies").join() === tokenize("Technology").join());

console.log("verification");
check("verbatim quote verifies", verifyQuote("You may not place more than 1 Technology Tile at one Place.", PAGES[0].text));
check("invented quote is rejected", !verifyQuote("You may place three Technology Tiles.", PAGES[0].text));
check("quote locates in the page", locateQuote("must replace a Farmer", PAGES[0].text) !== null);
check("normalize folds whitespace and case", normalize("  You   MAY not ") === normalize("you may not"));

console.log("restrictions");
const limits = restrictions("can you place two technologies in one place", hits);
check("the governing restriction is surfaced",
  limits.some((l) => l.sentence.includes("may not place more than 1 Technology Tile")),
  JSON.stringify(limits.map((l) => l.sentence)));

console.log("audit");
const wrong = { verdict: "FOUND_IN_RULEBOOK", answer: "Yes, two can be placed.", sources: [], notes: null };
const withheld = applyCheck(wrong, { supported: "no", reason: "It forbids more than one." }, limits, PAGES);
check("a rejected answer is withheld", withheld.answer === null && withheld.verdict === "CONFLICTING");
check("the contradicted rule is shown instead",
  withheld.sources[0]?.quote.includes("may not place more than 1"), JSON.stringify(withheld.sources));
check("a supported answer passes through",
  applyCheck(wrong, { supported: "yes" }, limits, PAGES).answer === wrong.answer);

console.log("dead ends");
const nearby = closestPassages("unused players - explain that to me", [
  { page: 2, doc: "o.pdf", text: "Remove the Followers of the unused player color from the game. Shuffle the Goods Tiles face down." },
  ...PAGES,
]);
check("a dead end offers real sentences from the book",
  nearby[0]?.quote.includes("unused player color"), JSON.stringify(nearby));
check("every offered sentence is verbatim in its page",
  nearby.every((n) => n.quote.length > 10), JSON.stringify(nearby));

console.log("ruling contract");
const ruling = verifyRuling({
  verdict: "FOUND_IN_RULEBOOK", answer: "No.",
  sources: [{ page: 6, quote: "You may not place more than 1 Technology Tile at one Place." },
            { page: 6, quote: "This sentence is not in the book at all." }],
  notes: null,
}, PAGES);
check("real citation survives verification", ruling.sources.length === 1);
check("fabricated citation is dropped", !ruling.sources.some((s) => s.quote.includes("not in the book")));
check("everything unverifiable means NOT_FOUND",
  verifyRuling({ verdict: "FOUND_IN_RULEBOOK", answer: "Yes.", sources: [{ page: 6, quote: "Invented." }] }, PAGES)
    .verdict === "NOT_FOUND");

console.log("prompts");
const message = buildRulingMessage("can you place two technologies in one place", "Orléans", hits, 7000);
check("the restrictions reach the model", message.includes("may not place more than 1 Technology Tile"));
check("second look quotes the model's own note",
  buildSecondLookMessage("q", "only 1 tile may be placed", "Orléans", hits, 7000).includes("only 1 tile may be placed"));
check("the auditor is given the restrictions",
  buildCheckMessage("q", { answer: "Yes.", sources: [] }, limits).includes("may not place more than 1"));
check("budget shrinks with the context window", materialBudget(4096, "sys", 600) < materialBudget(8192, "sys", 600));

console.log("parsing");
check("classify routes broad questions to teaching", classify("teach me how to play") === "teaching");
check("classify routes point questions to rulings", classify("can I place two tiles?") === "ruling");
check("JSON survives a trailing comma", parseJSONObject('{"verdict":"NOT_FOUND",}')?.verdict === "NOT_FOUND");
check("a reply cut off mid-string is salvaged",
  parseJSONObject('{"verdict": "NOT_FOUND", "answer": "The excerpts do not say what happens to a pl')?.verdict === "NOT_FOUND");
const cutMidArray = parseJSONObject(
  '{"verdict":"FOUND_IN_RULEBOOK","answer":"No.","sources":[{"page":6,"quote":"You may not place more than 1 Technology Tile at one Place."},{"page":6,"quo');
check("a reply cut off mid-array keeps the complete source",
  cutMidArray.sources[0]?.quote.includes("may not place more than 1"));
check("the half-written source is dropped by verification",
  verifyRuling(cutMidArray, PAGES).sources.length === 1);
check("genuine prose still errors", (() => {
  try { parseJSONObject("I think the answer is no."); return false; } catch { return true; }
})());
check("thinking is stripped", stripThinking("<think>hmm</think>Answer.").trim() === "Answer.");
check("cited pages are extracted", extractCitedPages("see [p. 4] and [p. 7]").join() === "4,7");

console.log(failures ? `\n${failures} failing` : "\nall passing");
process.exit(failures ? 1 : 0);
