"""Run the harness tasks through Aider instead of the harness's own tool loop, and grade them the same way.

Aider is a coding assistant designed to work well with small models: it shows the model a map of the
project, has it rewrite whole files, and runs the tests after each edit, feeding failures back.
The task prompts, step budget (as a time limit), hidden graders and summary are the same as run.py.

  docker build -t awc-harness-aider:0.86.2 harness\\aider      (once, after harness\\godot)
  python -I harness/aider_run.py --runs 20

Aider needs to reach the model, so its container is not cut off from the network like run.py's.
Aider uses its own instructions, not harness/rules.md (those describe run.py's tools).
"""
import argparse, glob, hashlib, json, os, shutil, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run  # noqa: E402  (same grading and summary)

IMAGE = "awc-harness-aider:0.86.2"


def snapshot(ws):
    out = {}
    for d, dirs, files in os.walk(ws):
        dirs[:] = [x for x in dirs if not x.startswith(".")]
        for f in files:
            p = os.path.join(d, f)
            rel = os.path.relpath(p, ws).replace("\\", "/")
            if not rel.endswith((".import", ".uid")):
                out[rel] = hashlib.sha256(open(p, "rb").read()).hexdigest()
    return out


def one_run(task, tdir, a, ws, transcript):
    start = time.time()
    limit = task.get("max_minutes", 10) * 60
    before = snapshot(ws)
    name = "awc-harness-aider-" + os.urandom(4).hex()
    cfg = os.path.join(run.HERE, "aider")
    aider = ("aider --model openai/" + a.model + " --openai-api-base " + a.url + " --openai-api-key local"
             " --model-settings-file /cfg/model-settings.yml --model-metadata-file /cfg/model-metadata.json"
             " --edit-format whole --map-tokens 1024 --yes-always --no-auto-commits --no-dirty-commits"
             " --no-show-model-warnings --no-check-update --analytics-disable --no-pretty --no-stream"
             " --no-suggest-shell-commands --no-gitignore --test-cmd 'sh /cfg/test.sh' --auto-test"
             ' --message "$PROMPT"')
    script = f"git init -q && git add -A && git commit -qm start && timeout {limit} {aider}"
    cmd = ["docker", "run", "--rm", "--name", name, "--memory", "2g", "--cpus", "2",
           "--add-host", "host.docker.internal:host-gateway", "-e", "PROMPT=" + task["prompt"],
           "-v", f"{ws}:/work", "-v", f"{cfg}:/cfg:ro", IMAGE, "sh", "-c", script]
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=limit + 120)
        out, code = p.stdout + p.stderr, p.returncode
    except subprocess.TimeoutExpired:
        subprocess.run(["docker", "kill", name], capture_output=True)
        out, code = "", 124
    transcript.write(out)
    after = snapshot(ws)
    changed = [f for f in after if before.get(f) != after[f]]
    stats = {"steps": out.count("Tokens:"), "tool_calls": 0, "bad_calls": 0,
             "writes": len([f for f in changed if not f.startswith("tests/")]),
             "test_runs": out.count("sh /cfg/test.sh"), "prompt_tokens": 0, "completion_tokens": 0,
             "summary": out[-6000:], "seconds": round(time.time() - start, 1), "why": ""}
    if code == 124:
        stats.update(outcome="time-limit", why=f"Over {task.get('max_minutes', 10)} minutes.")
    elif "litellm." in out and ("APIConnectionError" in out or "BadRequestError" in out or "InternalServerError" in out):
        line = [l for l in out.splitlines() if "litellm." in l][:1]
        stats.update(outcome="engine-error", why=(line[0] if line else "model error")[:300])
    else:
        stats.update(outcome="finished")
    return stats


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://host.docker.internal:11435/v1")
    ap.add_argument("--model", default="qwen3.5:9b")
    ap.add_argument("--label", default="aider")
    ap.add_argument("--task", action="append")
    ap.add_argument("--runs", type=int, default=20)
    a = ap.parse_args()
    tasks = []
    for f in sorted(glob.glob(os.path.join(run.HERE, "tasks", "*", "task.json"))):
        t = json.load(open(f, encoding="utf-8-sig"))
        if t.get("stages"):
            continue  # staged tasks need run.py's step-by-step loop
        if not a.task or t["id"] in a.task:
            tasks.append((t, os.path.dirname(f)))
    out = os.path.join(run.ROOT, "runtime", "harness", time.strftime("%Y%m%d-%H%M%S") + "-" + a.label)
    os.makedirs(os.path.join(out, "transcripts"), exist_ok=True)
    meta = {"url": a.url, "model": a.model, "label": a.label, "runs": a.runs, "tasks": [t["id"] for t, _ in tasks],
            "rules_sha": "aider-" + IMAGE.split(":")[1]}
    json.dump(meta, open(os.path.join(out, "meta.json"), "w"), indent=1)
    results = []
    for t, tdir in tasks:
        for i in range(1, a.runs + 1):
            ws = os.path.join(out, "work", f"{t['id']}-{i:03d}")
            shutil.copytree(os.path.join(tdir, "project"), ws)
            with open(os.path.join(out, "transcripts", f"{t['id']}-{i:03d}.txt"), "w", encoding="utf-8") as tr:
                s = run.grade(t, tdir, ws, one_run(t, tdir, a, ws, tr))
            s["summary"] = s["summary"][-1500:]
            s.update(task=t["id"], run=i)
            results.append(s)
            with open(os.path.join(out, "results.jsonl"), "a", encoding="utf-8") as f:
                f.write(json.dumps(s) + "\n")
            print(f"{t['id']} #{i}: {s['outcome']} in {s['seconds']} s {('- ' + s['why']) if s['why'] else ''}", flush=True)
            shutil.rmtree(ws, ignore_errors=True)
    run.write_summary(out, meta, results)
    print("Summary:", os.path.join(out, "summary.md"))


if __name__ == "__main__":
    main()
