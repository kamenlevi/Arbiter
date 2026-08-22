#!/usr/bin/env python3
"""Local dev server: static files plus the /rulebook relay.

Mirrors functions/rulebook.js so the automatic rulebook fetch works on
localhost exactly as it does when deployed. Same rule: a BGG id from the
curated index, never an arbitrary URL.

    python3 web/serve.py [port]        # default 8787
"""
import json
import sys
import urllib.request
from functools import lru_cache
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).parent
MAX_BYTES = 96 * 1024 * 1024


@lru_cache(maxsize=1)
def curated() -> dict[int, dict]:
    data = json.loads((ROOT / "data" / "rulebook-index.json").read_text())
    return {entry["bggID"]: entry for entry in data.get("entries", [])}


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def do_GET(self):  # noqa: N802 - stdlib naming
        if urlparse(self.path).path.rstrip("/") == "/rulebook":
            return self.relay()
        return super().do_GET()

    def relay(self):
        raw = parse_qs(urlparse(self.path).query).get("bgg", [""])[0]
        entry = curated().get(int(raw)) if raw.isdigit() else None
        if entry is None:
            return self.send_error(404, "not in the curated index")
        request = urllib.request.Request(
            entry["url"], headers={"User-Agent": "Arbiter/1.0 (+rulebook relay)",
                                   "Accept": "application/pdf,*/*"})
        try:
            with urllib.request.urlopen(request, timeout=75) as upstream:
                body = upstream.read(MAX_BYTES + 1)
        except Exception as error:  # noqa: BLE001 - report whatever upstream did
            return self.send_error(502, f"publisher unreachable: {error}")
        if len(body) > MAX_BYTES:
            return self.send_error(413, "rulebook too large")
        self.send_response(200)
        self.send_header("Content-Type", "application/pdf")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(body)

    def end_headers(self):
        # WebGPU and crypto.subtle need a secure context; localhost counts.
        self.send_header("Cache-Control", "no-store")
        super().end_headers()


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8787
    print(f"Arbiter on http://localhost:{port}  (rulebook relay at /rulebook?bgg=<id>)")
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
