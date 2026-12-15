"""Engine benchmark: the same prompts against any OpenAI-style chat endpoint.

Measures, with one method for every engine (wall clock on a streamed reply):
  - load:   time for the first request (includes loading the model)
  - ttft:   time to first token on a warm model
  - prompt: prompt tokens per second (prompt tokens / ttft)
  - gen:    generated tokens per second after the first token

Usage (standard library only):
  python -I harness/bench.py --url http://127.0.0.1:11435/v1 --model qwen3.5:9b --label llama.cpp
  python -I harness/bench.py --url http://127.0.0.1:11434/v1 --model qwen3.5:9b --label ollama
Results are appended to runtime/bench/results.jsonl and a summary is printed.
"""
import argparse, json, os, statistics, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

SHORT = "Write a GDScript function that returns the distance between two Vector2 points. Code only."
# About 6K tokens of real-looking context, like an agent step that has read a few files.
FILLER = "\n".join(
    f"func step_{i}(delta: float) -> void:\n\tvar v := Vector3({i}, 0, {i % 7})\n\tposition += v * delta * {i % 5 + 1}\n"
    for i in range(400))
LONG = ("Here is a Godot 4 script:\n```gdscript\nextends Node3D\n" + FILLER +
        "\n```\nName the three functions with the largest multiplier and explain in two sentences what the script does.")
PROMPTS = [("short", SHORT, 512), ("long", LONG, 512)]


def stream(url, model, prompt, max_tokens, timeout=600):
    body = {"model": model, "stream": True, "max_tokens": max_tokens, "temperature": 0,
            "stream_options": {"include_usage": True},
            "messages": [{"role": "user", "content": prompt}],
            # Thinking off on both engines, as AWC's agents use them.
            "chat_template_kwargs": {"enable_thinking": False}, "reasoning_effort": "none"}
    req = urllib.request.Request(url + "/chat/completions", json.dumps(body).encode(),
                                 {"Content-Type": "application/json"})
    t0 = time.perf_counter(); first = None; pieces = 0; usage = {}
    with urllib.request.urlopen(req, timeout=timeout) as r:
        for raw in r:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:") or line == "data: [DONE]":
                continue
            ev = json.loads(line[5:])
            if ev.get("usage"):
                usage = ev["usage"]
            for c in ev.get("choices") or []:
                d = c.get("delta") or {}
                if d.get("content") or d.get("reasoning_content") or d.get("reasoning"):
                    pieces += 1
                    if first is None:
                        first = time.perf_counter()
    t1 = time.perf_counter()
    first = first or t1
    out = usage.get("completion_tokens") or pieces
    inp = usage.get("prompt_tokens") or 0
    return {"total": t1 - t0, "ttft": first - t0, "prompt_tokens": inp, "completion_tokens": out,
            "prompt_tps": inp / (first - t0) if inp else None,
            "gen_tps": (out - 1) / (t1 - first) if out > 1 and t1 > first else None}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True); ap.add_argument("--model", required=True)
    ap.add_argument("--label", required=True); ap.add_argument("--runs", type=int, default=3)
    a = ap.parse_args()
    os.makedirs(os.path.join(ROOT, "runtime", "bench"), exist_ok=True)
    log = os.path.join(ROOT, "runtime", "bench", "results.jsonl")
    load = stream(a.url, a.model, "Say OK.", 8)
    print(f"{a.label}: first request (load) {load['total']:.1f} s")
    rows = []
    for name, prompt, n in PROMPTS:
        for i in range(a.runs):
            r = stream(a.url, a.model, prompt, n)
            r.update(label=a.label, prompt=name, run=i + 1, at=time.strftime("%Y-%m-%dT%H:%M:%S"))
            rows.append(r)
            with open(log, "a", encoding="utf-8") as f:
                f.write(json.dumps(r) + "\n")
            print(f"  {name} #{i+1}: ttft {r['ttft']:.2f} s, prompt {r['prompt_tps'] or 0:.0f} tok/s, "
                  f"gen {r['gen_tps'] or 0:.1f} tok/s ({r['prompt_tokens']} in, {r['completion_tokens']} out)")
    for name, _, _ in PROMPTS:
        sel = [r for r in rows if r["prompt"] == name]
        med = lambda k: statistics.median([r[k] for r in sel if r[k]]) if any(r[k] for r in sel) else 0
        print(f"{a.label} {name}: median prompt {med('prompt_tps'):.0f} tok/s, gen {med('gen_tps'):.1f} tok/s, ttft {med('ttft'):.2f} s")


if __name__ == "__main__":
    main()
