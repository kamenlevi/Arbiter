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

1. **Model** → pick a model → *Load model*. First load downloads weights
   (~1–2 GB) and caches them in the browser; later visits are instant.
2. **Games** → add a rulebook PDF. Searching the box looks the game up in the
   curated index of 480+ games and opens the publisher's PDF, which you then
   add. Parsing happens on-device.
3. Ask. Point questions get a quote-verified ruling; broad ones ("teach me the
   game") get a structured explanation with page citations. Tap any citation to
   read that page with the quote highlighted, or view the rendered page image.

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

## Not here yet

Photo/OCR import and the BGG forum fallback are macOS-only for now; the forum
path needs a CORS proxy, which conflicts with the no-server goal.
