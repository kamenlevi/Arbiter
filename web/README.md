# Arbiter on the web

Arbiter running entirely in the browser: the model is downloaded once and runs
on the device through WebGPU, rulebooks are parsed and stored locally, and
nothing is ever uploaded. Static files only — no server, no API keys, no
per-user cost, so it scales by being hosted anywhere.

## Run it

```sh
cd web && python3 -m http.server 8787
```

Open <http://localhost:8787>. On a phone, use the Mac's LAN address
(`http://<mac-ip>:8787`) while both are on the same network — or deploy the
folder to any static host (GitHub Pages, Netlify, Cloudflare Pages).

Requires WebGPU: Chrome/Edge on desktop and Android, Safari on iOS 18+.

## Using it

The layout mirrors the macOS app: games on the left, answers in the middle, the
cited rulebook page on the right.

1. **Load model** (top right) → pick one → load. The weights download once and
   stay cached; later visits start instantly.
2. Type a game in the sidebar's *Add a game…* box and pick it from the curated
   index of 480+ titles. Arbiter tries to download the official PDF directly;
   publishers almost always block cross-origin downloads, so it then opens the
   file for you to save and hand back. Local PDFs can be chosen at any time.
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
