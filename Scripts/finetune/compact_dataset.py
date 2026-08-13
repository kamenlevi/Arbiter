"""Rebuild the training set so every row fits a short training context.

Attention memory grows with the square of sequence length, so long rows are
what make LoRA training eat a machine. Two transforms keep the task intact
while shrinking rows:

  rulings  - each excerpt is windowed around the verified quote it supports,
             so the evidence the answer cites is still present verbatim.
  teaching - long walkthroughs are split at their "## " headings; each section
             becomes its own row carrying only the pages that section cites.

Usage: compact_dataset.py [src_dir] [out_dir] [max_chars]
"""
import json
import os
import re
import sys

SRC = os.path.expanduser(sys.argv[1] if len(sys.argv) > 1 else "~/.arbiter/dataset")
OUT = os.path.expanduser(sys.argv[2] if len(sys.argv) > 2 else "~/.arbiter/dataset-compact")
MAX_CHARS = int(sys.argv[3]) if len(sys.argv) > 3 else 6400  # ~1850 tokens

QUOTE_WINDOW = 260      # chars of context kept either side of a quote
PLAIN_EXCERPT = 420     # chars kept from excerpts with no quote in them
MAX_EXCERPTS = 6
SECTION_MIN = 250
SECTION_MAX = 2600


def norm(text):
    return " ".join(text.lower().replace("’", "'").replace("“", '"')
                    .replace("”", '"').split())


def window_around(text, quote):
    """Slice `text` down to a window containing `quote`, or None if absent."""
    n_text, n_quote = norm(text), norm(quote)
    if n_quote not in n_text:
        return None
    # Map normalized position back to raw text approximately by word count.
    words = text.split()
    for start in range(len(words)):
        for end in range(start + 1, min(start + 90, len(words)) + 1):
            if norm(" ".join(words[start:end])) == n_quote:
                lo = max(0, len(" ".join(words[:start])) - QUOTE_WINDOW)
                hi = min(len(text), len(" ".join(words[:end])) + QUOTE_WINDOW)
                return text[lo:hi].strip()
    return text[:PLAIN_EXCERPT]


def compact_ruling(row):
    system, user, assistant = (m["content"] for m in row["messages"])
    head, _, body = user.partition("Rulebook excerpts:\n")
    if not body:
        return None
    quotes = [s["quote"] for s in json.loads(assistant).get("sources", [])]

    blocks = re.split(r"(?m)^--- Excerpt \d+ \| ", body)
    kept = []
    for block in blocks:
        if not block.strip():
            continue
        header, _, text = block.partition(" ---\n")
        doc_page = header.strip()
        text = text.strip()
        hit = next((window_around(text, q) for q in quotes
                    if window_around(text, q)), None)
        kept.append((doc_page, hit or text[:PLAIN_EXCERPT], hit is not None))

    kept.sort(key=lambda k: not k[2])          # quote-bearing excerpts first
    kept = kept[:MAX_EXCERPTS]
    if quotes and not any(k[2] for k in kept):
        return None                            # evidence lost: drop the row

    excerpts = "".join(
        f"--- Excerpt {i + 1} | {dp} ---\n{txt}\n\n"
        for i, (dp, txt, _) in enumerate(kept))
    return {"messages": [
        {"role": "system", "content": system},
        {"role": "user", "content": head + "Rulebook excerpts:\n" + excerpts},
        {"role": "assistant", "content": assistant},
    ]}


PAGE_RE = re.compile(r"\[p+\.?\s*(\d{1,3})(?:\s*[-–,]\s*(\d{1,3}))?\]", re.I)
ASKS = ["Explain {}.", "How does {} work?", "Walk me through {}.", "Tell me about {}."]


def compact_teaching(row, counter):
    system, user, answer = (m["content"] for m in row["messages"])
    game_line = user.split("\n", 1)[0]
    pages = {}
    for block in re.split(r"(?m)^=== ", user):
        header, _, text = block.partition(" ===\n")
        match = re.search(r"page (\d+)", header)
        if match:
            pages.setdefault(int(match.group(1)), []).append(
                (header.strip(), text.split("\n\nRequest:")[0].strip()))

    rows = []
    parts = re.split(r"(?m)^##+ ", answer)
    for part in parts:
        if "\n" not in part:
            continue
        heading, _, section = part.partition("\n")
        section = section.strip()
        if not (SECTION_MIN <= len(section) <= SECTION_MAX):
            continue
        cited = {int(g) for m in PAGE_RE.finditer(section) for g in m.groups() if g}
        if not cited:
            continue
        material = ""
        for page in sorted(cited):
            for header, text in pages.get(page, [])[:1]:
                material += f"=== {header} ===\n{text}\n\n"
        if not material:
            continue
        question = ASKS[counter % len(ASKS)].format(heading.strip().rstrip(":").lower())
        counter += 1
        rows.append({"messages": [
            {"role": "system", "content": system},
            {"role": "user", "content":
                f"{game_line}\n\nComplete rulebook text (most relevant sections):\n{material}"
                f"Request: {question}\n\nReminder: answer the request directly at the depth "
                "asked, use this game's actual terms and numbers, and cite pages inline as "
                "[p. N] (the page numbers from the === headers above) after the claims they support."},
            {"role": "assistant", "content": section},
        ]})
    return rows, counter


def main():
    os.makedirs(OUT, exist_ok=True)
    counter = 0
    for split in ("train", "valid"):
        out_rows, dropped = [], 0
        with open(os.path.join(SRC, f"{split}.jsonl")) as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                row = json.loads(line)
                teaching = "rules teacher" in row["messages"][0]["content"]
                produced, counter = (compact_teaching(row, counter) if teaching
                                     else ([compact_ruling(row)], counter))
                for new_row in produced:
                    if new_row is None:
                        dropped += 1
                        continue
                    size = sum(len(m["content"]) for m in new_row["messages"])
                    (out_rows.append(new_row) if size <= MAX_CHARS
                     else dropped.__class__ and None)
                    if size > MAX_CHARS:
                        dropped += 1
        with open(os.path.join(OUT, f"{split}.jsonl"), "w") as handle:
            handle.write("\n".join(json.dumps(r) for r in out_rows) + "\n")
        teach = sum(1 for r in out_rows if "rules teacher" in r["messages"][0]["content"])
        longest = max((sum(len(m["content"]) for m in r["messages"]) for r in out_rows), default=0)
        print(f"{split}: {len(out_rows)} rows ({teach} teaching), {dropped} dropped, "
              f"longest {longest} chars (~{longest // 35 * 10} tokens)")


main()
