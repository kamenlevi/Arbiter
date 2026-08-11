# Arbiter

A board game rules judge that runs on your Mac. Tell it which game you're playing, ask a rules question, and get an answer **cited and verified against the actual rulebook** — or an honest "I couldn't find it."

## Why

Cloud rules assistants exist, but they're all someone else's model behind a subscription. Arbiter is local-first: your rulebooks, your model, your machine. Its core promise is trust — every answer must be backed by a verbatim quote that Arbiter mechanically verifies against the rulebook text before showing it to you. If the model can't produce a real quote, you get `NOT FOUND`, never a confident guess.

## Status

Early, but the core loop works end to end:

```sh
arbiter new wingspan                 # identify the game (BGG) + auto-find the rulebook online
arbiter ask "can I play two birds in one turn?"
```

`new` searches the web for the official rulebook PDF, downloads it, checks it really is that game's rulebook, and indexes it. Use `arbiter fetch` to retry discovery, or `arbiter add-pdf <file>` to attach one manually.

Output is a verdict (`FOUND_IN_RULEBOOK` / `CONFLICTING` / `NOT_FOUND`), the answer, and page-cited quotes, each marked verified.

## Architecture

```
ArbiterKit (engine library)
├── Models/       Answer contract (Ruling, Verdict, RulingSource), Game, GameSession
├── Providers/    LLM abstraction: LM Studio (default, local) + Anthropic API
├── BGG/          BoardGameGeek XML API client (game identification)
├── Rulebooks/    PDF import, per-page text extraction (PDFKit), caching
├── Index/        Chunking + BM25 retrieval
├── Pipeline/     Oracle (retrieve → ask → parse) + QuoteVerifier (the trust core)
├── Sessions/     Per-game sessions with persistent state (~/.arbiter)
├── Discovery/    Rulebook PDF discovery: DuckDuckGo search → scoring → download → verification
└── Forums/       BGG community-answer fallback (thread discovery + geekdo JSON API)

ArbiterCLI → the `arbiter` command (thin client over ArbiterKit)
```

The pipeline is the product: the model's only job is to read retrieved excerpts and compose a ruling in a strict JSON contract. The pipeline then string-matches every quoted citation against the real page text. Unverifiable citations are dropped; a "found" verdict with no surviving citation is downgraded to `NOT_FOUND`. Lying is mechanically impossible, not just discouraged.

## Setup

Requires macOS 14+ and Swift 6.

```sh
swift build -c release
cp .build/release/arbiter /usr/local/bin/   # or add to PATH however you like
```

**Model backend** (pick one):

- **LM Studio (default):** start LM Studio's local server with any decent instruct model loaded. Arbiter talks to `http://127.0.0.1:1234/v1` and auto-detects the loaded model.
- **Anthropic API:** `arbiter config --provider anthropic` and set `ANTHROPIC_API_KEY`.

Config lives at `~/.arbiter/config.json`; sessions and cached rulebooks at `~/.arbiter/`.

## Roadmap

1. ~~Engine + CLI with attached PDFs~~
2. ~~Automatic rulebook discovery (web search + download + verify)~~
3. ~~Forum fallback: when the rulebook doesn't settle it, BGG threads are read and community answers returned with verified quotes and links (`--no-forums` to skip, `--full` for complete posts)~~ — Reddit needs OAuth, maybe later
4. ~~Curated rulebook index (`data/rulebook-index.json`): pre-verified URLs for top BGG games, consulted before live web search, refreshed from GitHub; built with `arbiter index-build`~~
5. macOS app with highlighted-PDF-page previews
6. ~~Photo import of rulebook pages (Apple Vision OCR): drag photos onto the app, File → Attach Photos, Continuity Camera, or `arbiter add-photos`; shots become a searchable, citable rulebook~~
7. Fine-tuned small local model distilled from logged Q&A — ~~logging~~ (every ask now lands in `~/.arbiter/log/asks.jsonl` with retrieved context and raw model output); training phase comes once real usage accumulates
8. Phone access (Mac serves the web UI on LAN, hosted later)
9. ~~Vision: questions about icons, maps, cards, and diagrams get a vision pass — relevant pages are rendered to images and sent to a vision model (auto-detected VLM in LM Studio, or Claude). Text quotes stay mechanically verified; visual claims are page-anchored observations marked "visual — check the page". Runs automatically for visual-looking questions and as a retry when text comes up empty; `--vision` / `--no-vision` to override.~~

## License

MIT
