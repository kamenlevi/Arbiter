/**
 * Rulebook relay — a Cloudflare Pages Function.
 *
 * Publishers serve their rulebooks without CORS headers, so a static page
 * cannot read the bytes even though the file is public and free. This relays
 * the fetch and adds the header. It holds nothing, logs nothing, and never
 * sees a question: the model still runs entirely on the user's device.
 *
 * It takes a BGG id, never a URL. Accepting a URL would make this an open
 * proxy for anyone on the internet; taking an id means the only fetchable
 * addresses are the ones already in the curated index.
 */

const MAX_BYTES = 96 * 1024 * 1024;

async function curatedIndex(request, env) {
  const url = new URL("/data/rulebook-index.json", request.url);
  const response = env?.ASSETS ? await env.ASSETS.fetch(url) : await fetch(url);
  if (!response.ok) throw new Error("index unavailable");
  return (await response.json()).entries ?? [];
}

export async function onRequestGet({ request, env }) {
  const id = Number(new URL(request.url).searchParams.get("bgg"));
  if (!Number.isInteger(id)) return new Response("bgg id required", { status: 400 });

  let entry;
  try {
    entry = (await curatedIndex(request, env)).find((game) => game.bggID === id);
  } catch {
    return new Response("index unavailable", { status: 503 });
  }
  if (!entry) return new Response("not in the curated index", { status: 404 });

  const upstream = await fetch(entry.url, {
    headers: { accept: "application/pdf,*/*", "user-agent": "Arbiter/1.0 (+rulebook relay)" },
    redirect: "follow",
    cf: { cacheEverything: true, cacheTtl: 86400 },
  });
  if (!upstream.ok) return new Response(`publisher returned ${upstream.status}`, { status: 502 });

  const length = Number(upstream.headers.get("content-length") ?? 0);
  if (length > MAX_BYTES) return new Response("rulebook too large", { status: 413 });

  const headers = new Headers({
    "content-type": "application/pdf",
    "content-disposition": `inline; filename="${encodeURIComponent(entry.name)}.pdf"`,
    "cache-control": "public, max-age=86400, immutable",
    "access-control-allow-origin": "*",
  });
  if (length) headers.set("content-length", String(length));
  return new Response(upstream.body, { headers });
}
