# Arbiter on the web

Arbiter running entirely in the browser: the model is downloaded once and runs
on the device through WebGPU, rulebooks are parsed and stored locally, and
nothing is ever uploaded. Static files plus one stateless byte relay — no
API keys, no database, no per-user cost, so it scales by being hosted anywhere.

## Run it

```sh
python3 web/serve.py 8787
```

`serve.py` is the plain static server plus the `/rulebook` relay, so the
automatic rulebook download works locally exactly as it does deployed.

Open <http://localhost:8787>. On a phone, use the Mac's LAN address
(`http://<mac-ip>:8787`) while both are on the same network — or deploy the
folder to any static host (GitHub Pages, Netlify, Cloudflare Pages).

Requires WebGPU: Chrome/Edge on desktop and Android, Safari on iOS 18+.

## Using it

The layout mirrors the macOS app: games on the left, answers in the middle, the
cited rulebook page on the right.

1. **Load model** (top right) → pick one → load. The weights download once and
   stay cached; later visits start instantly.
2. Type a game in the sidebar's *New game…* box and pick it from the curated
   index of 480+ titles. The official rulebook is fetched, parsed and opened in
   place — no downloading, no file picking. If a publisher can't be reached at
   all, the manual path appears as a fallback. Local PDFs work at any time via
   the **+** button.
3. Ask. Point questions get a quote-verified ruling; broad ones ("teach me the
   game") get a structured explanation with page citations. Answers jump the
   right-hand pane to the cited page with the passage highlighted on it.

## Swapping the model

`lib/llm.js` exports `DEFAULT_MODEL`. Any id from WebLLM's prebuilt list works,
and the in-app picker overrides it (stored in `localStorage`). If the configured
id is missing from the installed WebLLM build, the closest small Qwen is used
and the UI says so.

## How honesty is enforced

The verification pipeline is ported from ArbiterKit, so a small stock model is
still held to the same contract:

* `lib/retrieval.js` — chunking and BM25, so the model only ever sees real
  rulebook passages.
* `lib/verify.js` — normalized verbatim matching; the source of truth for
  whether a quote exists.
* `lib/oracle.js` — the prompts and `verifyRuling()`, which drops citations that
  cannot be found and downgrades any "found" verdict left without evidence.

## Why rulebooks are added by hand

Publishers serve their PDFs without cross-origin headers (measured: 0 of 10
hosts in the curated index allow it), so a static page cannot download them on
the user's behalf. The app still tries every time — if a host ever permits it,
the add is one tap. Routing downloads through a CORS proxy would make it
automatic at the cost of a third-party service seeing every request, which is
at odds with the on-device promise.

## Not here yet

Photo/OCR import and the BGG forum fallback are macOS-only; the forum path
needs a proxy for the same reason.

## How a question finds its rule

Two searches, fused. **Word matching** (BM25 with stemming, phrase bonuses and
pseudo-relevance feedback) is precise about terms like "Technology Tile".
**Meaning matching** (a ~25 MB MiniLM embedding model, cached like the language
model, vectors stored per rulebook in IndexedDB) handles the way people
actually ask — "left unused on place field" against "Do not remove Character
Tiles from actions you have not used yet", which share almost no words.

The two rankings are merged by reciprocal rank fusion, so a passage both
methods like beats one that only a single method loves. If the embedding model
cannot load, word matching carries on alone and nothing breaks.

## Tests

```sh
node web/test.mjs
```

Runs the browser modules under Node — retrieval, quote verification, the
audit, prompt assembly. `node --check` only parses; a renamed variable parses
fine and then throws in front of the user, which is exactly how a broken
release shipped once.

## The rulebook relay

Publishers serve their rulebooks without `Access-Control-Allow-Origin`, so a
static page cannot read the bytes even though the file is public and free.
`functions/rulebook.js` (a Cloudflare Pages Function) refetches it and adds the
header. It is deliberately thin:

- **It takes a BGG id, never a URL.** Accepting a URL would make it an open
  proxy for the whole internet; taking an id means the only reachable addresses
  are the ones already in `data/rulebook-index.json`.
- It stores nothing, logs nothing, and never sees a question — inference stays
  on the device. It is a byte pipe, not a backend.
- The client verifies the `sha256` from the index, so a file that changed
  underneath us is surfaced rather than silently trusted.
- The client tries the publisher directly first, which succeeds for the few
  hosts that do send CORS headers and keeps those downloads between the user
  and the publisher.

Deploying to Cloudflare Pages picks the function up automatically (build
command: none, output directory: `web`). On any host without functions the app
still works — every catalog pick falls back to the manual path.
