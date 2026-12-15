"""AWC reliability harness: run Godot tasks many times against a model and count what happens.

Every model gets exactly the same rules (harness/rules.md), the same tools, the same step and time
limits and the same automatic grading, so a local model and a cloud model are measured the same way.
Model-written code only ever runs inside the awc-harness-godot container, with no network.

  python -I harness/run.py --runs 20                                   # every task, local engine
  python -I harness/run.py --task fix-health --runs 5                  # one task
  python -I harness/run.py --url https://api.example.com/v1 --model NAME --key-env HARNESS_API_KEY --label cloud

Each run is graded by a hidden Godot test (tests/grade.gd in the task, never shown to the model).
Outcomes: pass, wrong (finished but the grade failed), loop, no-action, step-limit, time-limit, engine-error.
Results: runtime/harness/<time>-<label>/results.jsonl, transcripts/, summary.md.
"""
import argparse, glob, json, math, os, shutil, subprocess, sys, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
IMAGE = "awc-harness-godot:1.0"
OUTCOMES = ["pass", "wrong", "loop", "no-action", "step-limit", "time-limit", "engine-error"]

TOOLS = [
    {"type": "function", "function": {"name": "list_files", "description": "List the files in the project (or in one folder of it).",
     "parameters": {"type": "object", "properties": {"folder": {"type": "string", "description": "Folder inside the project, such as 'scripts'. Leave empty for everything."}}}}},
    {"type": "function", "function": {"name": "read_file", "description": "Read one file of the project.",
     "parameters": {"type": "object", "properties": {"path": {"type": "string", "description": "Path inside the project, such as 'scripts/player.gd'."}}, "required": ["path"]}}},
    {"type": "function", "function": {"name": "write_file", "description": "Create or replace one file of the project with the full new contents.",
     "parameters": {"type": "object", "properties": {"path": {"type": "string"}, "content": {"type": "string", "description": "The whole file."}}, "required": ["path", "content"]}}},
    {"type": "function", "function": {"name": "run_tests", "description": "Run the project's own tests in headless Godot 4 and return their output. Parse errors show up here too.",
     "parameters": {"type": "object", "properties": {}}}},
    {"type": "function", "function": {"name": "finish", "description": "Say you are done. Give the answer or a short summary of what you changed.",
     "parameters": {"type": "object", "properties": {"summary": {"type": "string"}}, "required": ["summary"]}}},
]


def wilson(k, n, z=1.96):
    """95% confidence interval for a pass rate of k out of n (Wilson score interval)."""
    if n == 0:
        return (0.0, 1.0)
    p = k / n
    d = 1 + z * z / n
    c = (p + z * z / (2 * n)) / d
    h = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
    return (max(0.0, c - h), min(1.0, c + h))


def godot(ws, script, timeout=40):
    """Run a test script in headless Godot inside the container. Returns (exit code, output).
    A script that stops on an error never reaches quit(), so Godot is given `timeout` seconds."""
    name = "awc-harness-" + os.urandom(4).hex()
    cmd = ["docker", "run", "--rm", "--name", name, "--network", "none", "--memory", "2g", "--cpus", "2",
           "-v", f"{ws}:/work", IMAGE, "sh", "-c",
           f"timeout 60 godot --headless --import >/dev/null 2>&1; timeout {timeout} godot --headless --script {script} 2>&1"]
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout + 90)
        out = p.stdout + p.stderr
        if p.returncode == 124:
            out += f"\nGodot was still running after {timeout} s: the script stopped on an error (see above) or loops forever."
        return p.returncode, out
    except subprocess.TimeoutExpired:
        subprocess.run(["docker", "kill", name], capture_output=True)
        return 124, "Godot did not finish in time."

def inside(ws, path):
    full = os.path.realpath(os.path.join(ws, (path or "").lstrip("/\\").replace("res://", "")))
    if not (full == os.path.realpath(ws) or full.startswith(os.path.realpath(ws) + os.sep)):
        raise ValueError("That path is outside the project.")
    return full


def run_tool(ws, name, args):
    if name == "list_files":
        base = inside(ws, args.get("folder") or "")
        out = []
        for d, dirs, files in os.walk(base):
            dirs[:] = [x for x in dirs if not x.startswith(".")]
            for f in files:
                rel = os.path.relpath(os.path.join(d, f), ws).replace("\\", "/")
                if not rel.startswith("tests/grade") and not rel.endswith(".import") and not rel.endswith(".uid"):
                    out.append(rel)
        return "\n".join(sorted(out)) or "(no files)"
    if name == "read_file":
        p = inside(ws, args["path"])
        if os.path.basename(p).startswith("grade"):
            raise ValueError("No such file.")
        with open(p, encoding="utf-8-sig") as f:
            text = f.read()
        return text if len(text) < 20000 else text[:20000] + "\n...(cut at 20,000 characters)"
    if name == "write_file":
        p = inside(ws, args["path"])
        if os.path.relpath(p, ws).replace("\\", "/").startswith("tests/"):
            raise ValueError("The tests folder is read-only.")
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8", newline="\n") as f:
            f.write(args["content"])
        return f"Wrote {args['path']} ({len(args['content'])} characters)."
    if name == "run_tests":
        code, out = godot(ws, "res://tests/test.gd")
        out = "\n".join(l for l in out.splitlines() if l.strip() and not l.startswith("Godot Engine"))
        return f"exit code {code}\n{out[-4000:]}"
    raise ValueError(f"There is no tool called {name}.")


def chat(url, key, model, messages, timeout):
    body = {"model": model, "messages": messages, "tools": TOOLS, "tool_choice": "auto",
            "temperature": 0.7, "max_tokens": 4096}
    if not key:
        # The local engine thinks by default (for chat); agent steps run with thinking off, as in OpenHands.
        body["chat_template_kwargs"] = {"enable_thinking": False}
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    req = urllib.request.Request(url.rstrip("/") + "/chat/completions", json.dumps(body).encode(), headers)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def one_run(task, tdir, a, key, ws, transcript):
    rules = open(os.path.join(HERE, "rules.md"), encoding="utf-8").read()
    if a.model_prompt:
        # A model that was trained with its own instructions gets them first; the harness rules still follow.
        rules = open(a.model_prompt, encoding="utf-8-sig").read().strip() + "\n\n" + rules
    # A staged task is one job cut into small prepared steps: each step has its own prompt and its
    # own visible check (copied in as tests/test.gd). When the model says a step is done, the harness
    # runs that check; if it fails, the model gets the failure and `retries` more tries, then moves on.
    stages = task.get("stages") or []
    stage, retries_left = 0, task.get("retries", 0)

    def enter_stage(n):
        shutil.copy(os.path.join(tdir, stages[n]["test"]), os.path.join(ws, "tests", "test.gd"))
        return f"Step {n + 1} of {len(stages)}: {stages[n]['prompt']}"

    first = task["prompt"] + ("\n\n" + enter_stage(0) if stages else "")
    messages = [{"role": "system", "content": rules}, {"role": "user", "content": first}]
    stats = {"steps": 0, "tool_calls": 0, "bad_calls": 0, "writes": 0, "test_runs": 0,
             "prompt_tokens": 0, "completion_tokens": 0, "summary": "", "stage_fails": 0, "stages_done": 0}
    last_calls, idle, start = [], 0, time.time()
    max_steps = task.get("max_steps", 25)
    limit = task.get("max_minutes", 10) * 60

    def done(outcome, why=""):
        stats.update(outcome=outcome, why=why, seconds=round(time.time() - start, 1))
        return stats

    while True:
        if stats["steps"] >= max_steps:
            return done("step-limit", f"Used all {max_steps} steps.")
        if time.time() - start > limit:
            return done("time-limit", f"Over {task.get('max_minutes', 10)} minutes.")
        stats["steps"] += 1
        try:
            r = chat(a.url, key, a.model, messages, timeout=max(60, limit - (time.time() - start)))
        except (urllib.error.URLError, TimeoutError, OSError, ValueError) as e:
            detail = e.read().decode("utf-8", "replace")[:300] if hasattr(e, "read") else str(e)
            return done("engine-error", detail)
        u = r.get("usage") or {}
        stats["prompt_tokens"] = max(stats["prompt_tokens"], u.get("prompt_tokens") or 0)
        stats["completion_tokens"] += u.get("completion_tokens") or 0
        msg = (r.get("choices") or [{}])[0].get("message") or {}
        calls = msg.get("tool_calls") or []
        messages.append({k: v for k, v in msg.items() if k in ("role", "content", "tool_calls")} | {"role": "assistant"})
        transcript.write(json.dumps({"step": stats["steps"], "content": msg.get("content"), "tool_calls": calls}) + "\n")
        if not calls:
            idle += 1
            if idle >= 2:
                return done("no-action", "Replied twice without using a tool or calling finish.")
            messages.append({"role": "user", "content": "Use one of the tools now, or call finish if you are done."})
            continue
        idle = 0
        for c in calls:
            stats["tool_calls"] += 1
            fn = c.get("function") or {}
            name = fn.get("name", "")
            try:
                args = json.loads(fn.get("arguments") or "{}")
                if not isinstance(args, dict):
                    raise ValueError("Arguments must be a JSON object.")
            except ValueError as e:
                stats["bad_calls"] += 1
                messages.append({"role": "tool", "tool_call_id": c.get("id", ""), "content": f"Error: bad arguments ({e})."})
                continue
            sig = name + json.dumps(args, sort_keys=True)
            last_calls = (last_calls + [sig])[-3:]
            if len(last_calls) == 3 and len(set(last_calls)) == 1:
                return done("loop", f"Made the same call three times in a row: {name}.")
            if name == "finish":
                stats["summary"] = str(args.get("summary", ""))[:2000]
                if not stages:
                    return done("finished")
                code, out = godot(ws, "res://tests/test.gd")
                passed = code == 0 and "FAIL" not in out
                if not passed and retries_left > 0:
                    retries_left -= 1
                    stats["stage_fails"] += 1
                    out = "\n".join(l for l in out.splitlines() if l.strip() and not l.startswith("Godot Engine"))[-3000:]
                    result = f"Not done yet: the check for step {stage + 1} failed.\n{out}\nFix it, run_tests, then call finish again."
                else:
                    if passed:
                        stats["stages_done"] += 1
                    else:
                        stats["stage_fails"] += 1
                    stage += 1
                    retries_left = task.get("retries", 0)
                    if stage >= len(stages):
                        return done("finished")
                    last_calls = []
                    result = (f"Step {stage} is done." if passed else f"Step {stage} still fails its check; moving on.") + "\n\n" + enter_stage(stage)
                transcript.write(json.dumps({"tool": name, "result": result[:2000]}) + "\n")
                messages.append({"role": "tool", "tool_call_id": c.get("id", ""), "content": result})
                break
            try:
                result = run_tool(ws, name, args)
                if name == "write_file":
                    stats["writes"] += 1
                if name == "run_tests":
                    stats["test_runs"] += 1
            except Exception as e:  # the model sees the error and can recover
                stats["bad_calls"] += 1
                result = f"Error: {e}"
            transcript.write(json.dumps({"tool": name, "result": result[:2000]}) + "\n")
            messages.append({"role": "tool", "tool_call_id": c.get("id", ""), "content": result})


def grade(task, tdir, ws, stats):
    if stats["outcome"] != "finished":
        return stats
    if task.get("needs_write") and not stats["writes"]:
        stats.update(outcome="no-action", why="Said it was done without changing any file.")
        return stats
    for word in task.get("answer_must_include", []):
        if word.lower() not in stats["summary"].lower():
            stats.update(outcome="wrong", why=f"The answer does not mention {word}.")
            return stats
    for word in task.get("answer_must_not_include", []):
        if word.lower() in stats["summary"].lower():
            stats.update(outcome="wrong", why=f"The answer mentions {word}, which is not in the project.")
            return stats
    gsrc = os.path.join(tdir, "grade.gd")
    if os.path.exists(gsrc):
        shutil.copy(gsrc, os.path.join(ws, "tests", "grade.gd"))
        code, out = godot(ws, "res://tests/grade.gd")
        if code != 0 or "GRADE PASS" not in out:
            fail = [l for l in out.splitlines() if "FAIL" in l or "ERROR" in l or "Parse" in l]
            stats.update(outcome="wrong", why=(fail[0] if fail else f"Grade exit code {code}")[:300])
            return stats
    stats.update(outcome="pass", why="")
    return stats


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:11435/v1")
    ap.add_argument("--model", default="qwen3.5:9b")
    ap.add_argument("--key-env", default="", help="Name of the environment variable that holds the API key (cloud models).")
    ap.add_argument("--label", default="local")
    ap.add_argument("--task", action="append", help="Task id; repeat for several. Default: all.")
    ap.add_argument("--runs", type=int, default=20)
    ap.add_argument("--model-prompt", default="", help="A text file with the model's own instructions, put before the rules.")
    a = ap.parse_args()
    key = os.environ.get(a.key_env, "") if a.key_env else ""

    tasks = []
    for f in sorted(glob.glob(os.path.join(HERE, "tasks", "*", "task.json"))):
        t = json.load(open(f, encoding="utf-8-sig"))
        if not a.task or t["id"] in a.task:
            tasks.append((t, os.path.dirname(f)))
    if not tasks:
        sys.exit("No matching tasks.")

    out = os.path.join(ROOT, "runtime", "harness", time.strftime("%Y%m%d-%H%M%S") + "-" + a.label)
    os.makedirs(os.path.join(out, "transcripts"), exist_ok=True)
    meta = {"url": a.url, "model": a.model, "label": a.label, "runs": a.runs, "tasks": [t["id"] for t, _ in tasks], "model_prompt": os.path.basename(a.model_prompt),
            "rules_sha": __import__("hashlib").sha256(open(os.path.join(HERE, "rules.md"), "rb").read()).hexdigest()[:12]}
    json.dump(meta, open(os.path.join(out, "meta.json"), "w"), indent=1)
    results = []
    for t, tdir in tasks:
        for i in range(1, a.runs + 1):
            ws = os.path.join(out, "work", f"{t['id']}-{i:03d}")
            shutil.copytree(os.path.join(tdir, "project"), ws)
            with open(os.path.join(out, "transcripts", f"{t['id']}-{i:03d}.jsonl"), "w", encoding="utf-8", buffering=1) as tr:
                s = grade(t, tdir, ws, one_run(t, tdir, a, key, ws, tr))
            s.update(task=t["id"], run=i)
            results.append(s)
            with open(os.path.join(out, "results.jsonl"), "a", encoding="utf-8") as f:
                f.write(json.dumps(s) + "\n")
            print(f"{t['id']} #{i}: {s['outcome']} in {s['seconds']} s, {s['steps']} steps {('- ' + s['why']) if s['why'] else ''}", flush=True)
            shutil.rmtree(ws, ignore_errors=True)
    write_summary(out, meta, results)
    print("Summary:", os.path.join(out, "summary.md"))


def write_summary(out, meta, results):
    lines = [f"# Harness results: {meta['label']} ({meta['model']})", "",
             f"Rules version {meta['rules_sha']}, {meta['runs']} runs per task. "
             "The range is the 95% confidence interval: the true pass rate is very likely inside it.", "",
             "| Task | Passed | Pass rate | 95% range | " + " | ".join(OUTCOMES[1:]) + " | Median time |",
             "|---|---|---|---|" + "---|" * (len(OUTCOMES) - 1) + "---|"]
    for tid in dict.fromkeys(r["task"] for r in results):
        rs = [r for r in results if r["task"] == tid]
        k, n = sum(r["outcome"] == "pass" for r in rs), len(rs)
        lo, hi = wilson(k, n)
        times = sorted(r["seconds"] for r in rs)
        lines.append(f"| {tid} | {k}/{n} | {k / n:.0%} | {lo:.0%} to {hi:.0%} | " +
                     " | ".join(str(sum(r["outcome"] == o for r in rs)) for o in OUTCOMES[1:]) +
                     f" | {times[len(times) // 2]:.0f} s |")
    k, n = sum(r["outcome"] == "pass" for r in results), len(results)
    lo, hi = wilson(k, n)
    lines += ["", f"**All tasks:** {k}/{n} passed ({k / n:.0%}, 95% range {lo:.0%} to {hi:.0%})."]
    open(os.path.join(out, "summary.md"), "w", encoding="utf-8").write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
