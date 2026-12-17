"""Send one prompt to several models in parallel through the local LiteLLM proxy and print every answer."""
import argparse
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load_env(path: Path) -> None:
    if not path.exists():
        return
    for line in path.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            key, _, value = line.partition("=")
            if value.strip():
                os.environ.setdefault(key.strip(), value.strip())


def normalize(model: str) -> str:
    # "ollama/x" is friendlier to type; LiteLLM's chat route is "ollama_chat/x".
    return "ollama_chat/" + model[len("ollama/"):] if model.startswith("ollama/") else model


def start_proxy() -> str:
    """Start the proxy if needed (shared with use-llm-model) and return its URL."""
    run = subprocess.run([str(HERE / "start-proxy")], capture_output=True, text=True)
    if run.returncode != 0:
        sys.exit(run.stderr.strip() or "could not start the proxy")
    return run.stdout.strip().splitlines()[-1]


def ask(url: str, key: str, model: str, prompt: str, system: str | None, timeout: float) -> dict:
    messages = ([{"role": "system", "content": system}] if system else []) + [
        {"role": "user", "content": prompt}
    ]
    req = urllib.request.Request(
        f"{url}/v1/chat/completions",
        data=json.dumps({"model": model, "messages": messages}).encode(),
        headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
    )
    start = time.monotonic()
    elapsed = lambda: round(time.monotonic() - start, 1)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = json.load(resp)
        text = body["choices"][0]["message"].get("content") or ""
        return {"model": model, "ok": True, "answer": text.strip(), "seconds": elapsed()}
    except urllib.error.HTTPError as exc:  # the proxy's error, e.g. a bad provider key
        try:
            detail = json.load(exc).get("error", {}).get("message", "")
        except Exception:
            detail = ""
        msg = " ".join((detail or str(exc)).split())[:300]
        return {"model": model, "ok": False, "error": msg, "seconds": elapsed()}
    except Exception as exc:  # report every model's failure without stopping the others
        return {"model": model, "ok": False, "error": " ".join(str(exc).split())[:300], "seconds": elapsed()}


def main() -> int:
    load_env(HERE / ".env")
    p = argparse.ArgumentParser(description="Ask several models the same question at once, through the proxy.")
    p.add_argument("prompt", nargs="*", help="the question (or pipe it on stdin)")
    p.add_argument("-m", "--model", action="append", help="provider/model; repeat for several (default: ASK_ALL_MODELS in .env)")
    p.add_argument("-s", "--system", help="optional system prompt")
    p.add_argument("-t", "--timeout", type=float, default=180, help="seconds per model (default 180)")
    p.add_argument("--json", action="store_true", help="print JSON instead of Markdown")
    args = p.parse_args()

    prompt = " ".join(args.prompt).strip() or (sys.stdin.read().strip() if not sys.stdin.isatty() else "")
    if not prompt:
        p.error("no question given")

    models = args.model or [m.strip() for m in os.environ.get("ASK_ALL_MODELS", "").split(",") if m.strip()]
    if not models:
        p.error("no models: pass -m provider/model or set ASK_ALL_MODELS in llm-proxy/.env")
    models = [normalize(m) for m in models]

    key = os.environ.get("LITELLM_MASTER_KEY", "")
    url = start_proxy()
    with ThreadPoolExecutor(max_workers=len(models)) as pool:
        results = list(pool.map(lambda m: ask(url, key, m, prompt, args.system, args.timeout), models))

    if args.json:
        print(json.dumps(results, indent=2))
    else:
        for r in results:
            print(f"## {r['model']}  ({r['seconds']}s)\n")
            print(r["answer"] if r["ok"] else f"**Error:** {r['error']}")
            print()
    return 0 if any(r["ok"] for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())
