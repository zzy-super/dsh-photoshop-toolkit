#!/usr/bin/env python3
"""llm-small.py - the mechanical tier: a 1B/0.5B on the CPU, zero VRAM.

The 16 GB card belongs to the editor. There is no room for a second model next
to it, so the cheap jobs run on the CPU instead: measured on this machine,
`llama3.2:1b` does ~56 tok/s and `qwen2.5:0.5b` ~145 tok/s with `num_gpu: 0`,
leaving `nvidia-smi` at its idle baseline.

What this tier is honestly good for (measured, not assumed):

    errors    extracting failure lines from a log - NOT the model's job.
              qwen2.5:0.5b answered "none" on a log with two FAIL lines, and
              llama3.2:1b derailed on table-shaped text. So `--style errors`
              is a regex, costs ~100 ms on a 419 KB log, and never guesses.
    summary   prose compression of a clean, line-oriented text - 1B does this
              acceptably.
    changes   compressing a verdict - crude; the 0.5B/1B will paraphrase the
              exit code loosely. Keep the original next to it.

The rule stays: this tier only *compresses*, it never decides. It cannot veto a
verdict and cannot invent one.

Usage:
    python llm-small.py list
    python llm-small.py digest --file out.txt --style errors      (no model)
    python llm-small.py digest --file out.txt --style summary --stats
    echo "long text" | python llm-small.py ask --prompt "用一行说结论"

Exit codes: 0 ok, 2 no model service, 3 model failed / bad style.
"""
import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

BASE = os.environ.get("OLLAMA_HOST", "http://127.0.0.1:11434")
if not BASE.startswith("http"):
    BASE = "http://" + BASE
DEFAULT_MODEL = os.environ.get("DSH_SMALL_MODEL", "llama3.2:1b")

# Each style is a compression instruction, not a judgement one. Keep them short:
# a 1B follows three clauses, not ten.
STYLES = {
    "errors": None,   # deterministic, see grep_fails()
    "changes": ("下面是一次场景改动的判决输出。用最多 3 行说明：变了什么、属于哪一类、"
                "是否需要人看。只写原文里有的事实，不要推测。"),
    "summary": ("用最多 4 行中文概括下面这段输出，保留数字、名字和路径，不要推测，不要评论。"),
}

# A failure line is one of: a bracketed doctor row, an explicit error word, or a
# summary count that is not zero. "OK 4 / WARN 5 / FAIL 0" must NOT match - the
# first version of this regex returned that line as "the error" and hid a clean
# report behind it.
FAIL_RX = (r"(\[\s*FAIL\s*\]|✗|×|\bERROR\b|\bFATAL\b|Exception|Traceback"
           r"|not listening|unreachable|\bFAIL(?:ED|S|URE)?\b(?!\s*[:=]?\s*0\b))")
MAX_INPUT = 8000          # characters; beyond this a small model loses the thread


def grep_fails(text, limit=12):
    """-> (failure lines, total count). No model involved."""
    rx = re.compile(FAIL_RX, re.IGNORECASE)
    hits = [ln.strip() for ln in text.splitlines() if rx.search(ln)]
    return hits[:limit], len(hits)


def _post(path, payload, timeout=120):
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(BASE.rstrip("/") + path, data=data,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", "replace"))


def models():
    try:
        with urllib.request.urlopen(BASE.rstrip("/") + "/api/tags", timeout=5) as resp:
            return json.loads(resp.read().decode("utf-8", "replace")).get("models", [])
    except (urllib.error.URLError, OSError, json.JSONDecodeError):
        return None


def generate(model, prompt, num_predict=160, num_gpu=0, temperature=0.2, timeout=180):
    """-> (text, stats). Raises on transport errors."""
    payload = {
        "model": model,
        "prompt": prompt,
        "stream": False,
        "options": {"num_gpu": num_gpu, "num_predict": num_predict,
                    "temperature": temperature},
    }
    t0 = time.perf_counter()
    doc = _post("/api/generate", payload, timeout=timeout)
    wall = time.perf_counter() - t0
    text = (doc.get("response") or "").strip()
    ev = doc.get("eval_count") or 0
    ev_ns = doc.get("eval_duration") or 0
    stats = {"model": model, "wall": round(wall, 2),
             "load": round((doc.get("load_duration") or 0) / 1e9, 2),
             "eval_count": ev,
             "tok_s": round(ev / (ev_ns / 1e9), 1) if ev and ev_ns else 0.0}
    return text, stats


def cmd_list(a):
    ms = models()
    if ms is None:
        print(f"no model service at {BASE}", file=sys.stderr)
        return 2
    if not ms:
        print(f"{BASE} has no models")
        return 3
    print(f"{'model':<22}{'size':>8}  modified")
    print("-" * 52)
    for m in sorted(ms, key=lambda x: x.get("size") or 0):
        size = (m.get("size") or 0) / 1e9
        print(f"{m.get('name', '?'):<22}{size:>7.2f}G  {m.get('modified_at', '')[:19]}")
    print("-" * 52)
    print(f"service: {BASE}   (mechanical tier runs with num_gpu=0: no VRAM)")
    return 0


def cmd_digest(a):
    if a.file:
        with open(a.file, encoding="utf-8-sig", errors="replace") as fh:
            text = fh.read()
    else:
        text = sys.stdin.read()
    text = text.strip()
    if not text:
        print("(empty)")
        return 0
    if a.style not in STYLES:
        print(f"unknown style {a.style!r}; pick one of {', '.join(sorted(STYLES))}",
              file=sys.stderr)
        return 3

    # Extraction stays deterministic: a model that answers "none" on a log with
    # two FAIL lines is worse than grep, and hundreds of times slower.
    if STYLES[a.style] is None:
        hits, total = grep_fails(text)
        if not hits:
            print(f"none ({len(text.splitlines())} lines scanned, no failure line)")
        else:
            print("\n".join(hits))
            if total > len(hits):
                print(f"... [{total - len(hits)} more failure lines]")
            print(f"[grep, {total} failure line(s), no model]", file=sys.stderr)
        return 0

    if len(text) > MAX_INPUT:
        text = text[:MAX_INPUT] + "\n... [truncated]"
    prompt = f"{STYLES[a.style]}\n\n---\n{text}\n---\n"
    try:
        out, stats = generate(a.model, prompt, num_predict=a.max_tokens)
    except (urllib.error.URLError, OSError) as exc:
        print(f"model call failed: {exc}", file=sys.stderr)
        return 2
    if a.json:
        print(json.dumps({"digest": out, "stats": stats, "style": a.style},
                         ensure_ascii=False, indent=2))
    else:
        print(out)
        if a.stats:
            print(f"\n[{stats['model']} cpu-only {stats['tok_s']} tok/s, "
                  f"{stats['eval_count']} tok, {stats['wall']}s]", file=sys.stderr)
    return 0


def cmd_ask(a):
    text = sys.stdin.read().strip()
    prompt = a.prompt + ("\n\n---\n" + text + "\n---\n" if text else "\n")
    try:
        out, stats = generate(a.model, prompt, num_predict=a.max_tokens)
    except (urllib.error.URLError, OSError) as exc:
        print(f"model call failed: {exc}", file=sys.stderr)
        return 2
    print(out)
    if a.stats:
        print(f"\n[{stats['model']} cpu-only {stats['tok_s']} tok/s]", file=sys.stderr)
    return 0


def main():
    global BASE
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--base", default=BASE)
    common.add_argument("--model", default=DEFAULT_MODEL)
    common.add_argument("--max-tokens", type=int, default=160, dest="max_tokens")
    common.add_argument("--stats", action="store_true")
    common.add_argument("--json", action="store_true")

    ap = argparse.ArgumentParser(description="CPU mechanical tier (no VRAM)")
    sub = ap.add_subparsers(dest="cmd")

    p = sub.add_parser("list", parents=[common])
    p.set_defaults(func=cmd_list)

    p = sub.add_parser("digest", parents=[common])
    p.add_argument("--file", default=None)
    p.add_argument("--style", default="summary", choices=sorted(STYLES))
    p.set_defaults(func=cmd_digest)

    p = sub.add_parser("ask", parents=[common])
    p.add_argument("--prompt", required=True)
    p.set_defaults(func=cmd_ask)

    a = ap.parse_args()
    BASE = a.base
    if not getattr(a, "func", None):
        ap.print_help()
        return 2
    return a.func(a)


if __name__ == "__main__":
    sys.exit(main())
