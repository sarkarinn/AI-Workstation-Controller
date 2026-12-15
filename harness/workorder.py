"""AWC work orders: the planning AI plans a small job, the local model builds it, a check decides.

Works with any project in Git, not only Godot: each project has its own brief (runtime/workorders/briefs/), and a
check is a Godot script, a Python script or any command in a container. A work order is a folder in
runtime/workorders/<id>/ holding order.json (the job, the files the model may
change, the files to read first, the limits) and the check script. This program:

  prepare <id>   builds the exact text the model will be given (prompt.txt) and the fill gauge (gauge.json).
                 No model and no graphics card needed. The gauge says how much of the model's 32K memory the
                 order fills before any work starts; an order that is too full is blocked.
  run <id>       prepares, then lets the model work, checks the result, and writes result.json, transcript.jsonl
                 and change.patch (the proposed change). A failed check gives the model the output and one more
                 try (order "tries", default 2); after that the order goes back to the planning AI.
  list           prints every order and its state as JSON (for the Work orders tab), archived ones included.

Finished orders can be archived (the Archive button in the tab): the folder moves to
runtime/workorders/archive/<yyyy-MM>/<id>/ and can no longer be prepared or run.

Safety: the game project is only ever READ, through `git show` and `git ls-tree` on the order's base commit, so the
model sees the last saved version and nothing in the project folder changes. The model's edits go to the order's
own work folder, only for the files the order names. Checks run in the awc-harness-godot container with no
network, on a small copy holding only the files the check needs. Applying a proposed change to the project is a
separate step that needs the owner's yes.

  python -I harness/workorder.py prepare 001-kit-warnings
  python -I harness/workorder.py run 001-kit-warnings
"""
import argparse, copy, datetime, difflib, json, os, shutil, subprocess, sys, time, urllib.error

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import run as harness  # the reliability harness: same tools, same rules, same engine call

# Real projects are far bigger than the harness's test projects, so here list_files shows one folder at a time.
# This changes the description in this program only.
harness.TOOLS = copy.deepcopy(harness.TOOLS)
for _t in harness.TOOLS:
    if _t["function"]["name"] == "list_files":
        _t["function"]["description"] = "List the files in one folder of the project."
        _t["function"]["parameters"]["properties"]["folder"]["description"] = (
            "Folder inside the project, such as 'game/kits'. Leave empty to see only the top-level folders and files.")

ORDERS = os.path.join(ROOT, "runtime", "workorders")
BRIEFS = os.path.join(ORDERS, "briefs")
ARCHIVE = os.path.join(ORDERS, "archive")
FEED = os.path.join(ROOT, "runtime", "host-activity.log")
CHARS_PER_TOKEN = 3.3   # Qwen's tokenizer on English and code mixed; a slight overestimate on purpose
RESULT_CAP = 12000      # characters of one tool result the model is given
LIST_CAP = 80           # entries of one list_files result
MEMORY_WARN = 0.75      # share of the model's memory at which it is told to finish

SAME_RESULT = ("Nothing has changed since the last run, so the result is the same. Read the FAIL lines (expected vs got), "
               "change the file with write_file, then run_tests again.")
MEMORY_FULL = "Your memory is nearly full. Call finish now with what you have."
CHECK_HIDDEN = ("The check file is not part of the project and cannot be read or listed. Its FAIL lines (expected vs got) are all "
                "you need: compare them with your code, fix the code, run_tests again.")
LOOP_WARNING = ("You have made the same call three times. Do something different: change the file to fix the FAIL lines, "
                "or call finish.")

ORDER_RULES = """Work order rules (on top of the rules above):
9. You may only change the files listed under "Files you may change". Writing any other file is refused.
10. You see the project as it was at its last saved version. The check runs on a small copy that holds only the files the order lists.
11. When you call finish, the check runs. If it fails you get its output and another try; after the last try the order goes back to the planning AI. Say honestly what you tried.
12. """ + CHECK_HIDDEN


def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def feed(action, detail, level):
    """One line in AWC's Live activity."""
    try:
        with open(FEED, "a", encoding="utf-8") as f:
            f.write(json.dumps({"at": now(), "source": "Work orders", "module": "model", "label": "work order",
                                "action": action, "detail": detail, "level": level}) + "\n")
    except OSError:
        pass


def fail(error):
    """Stop with a reason the Work orders tab can show (it reads standard output)."""
    print(json.dumps({"ok": False, "error": error}))
    sys.exit(1)


GIT = {"exe": None}


def git(project, *args):
    """Read-only git: --no-optional-locks so not even the index is refreshed. The order may name git.exe ("git")
    for a PC where Git is not on the PATH."""
    exe = GIT["exe"] or os.environ.get("AWC_GIT") or shutil.which("git") or "git"
    p = subprocess.run([exe, "--no-optional-locks", "-C", project, *args], capture_output=True)
    if p.returncode != 0:
        raise RuntimeError(f"git {' '.join(args[:2])} failed: {p.stderr.decode('utf-8', 'replace').strip()[:300]}")
    return p.stdout


def read_base(order, path):
    """A file of the project at the order's base commit (None if it does not exist there)."""
    try:
        return git(order["project_dir"], "show", f"{order['base_sha']}:{path}").decode("utf-8-sig")
    except RuntimeError:
        return None


def tokens(text):
    return int(len(text) / CHARS_PER_TOKEN) + 1


def archived_dirs():
    """Every archived order's folder: archive/<yyyy-MM>/<id>."""
    out = []
    if os.path.isdir(ARCHIVE):
        for month in sorted(os.listdir(ARCHIVE)):
            mdir = os.path.join(ARCHIVE, month)
            if os.path.isdir(mdir):
                out += [os.path.join(mdir, oid) for oid in sorted(os.listdir(mdir))]
    return [d for d in out if os.path.isfile(os.path.join(d, "order.json"))]


def load(oid):
    if oid != os.path.basename(oid) or oid in ("", ".", ".."):
        fail("Give the order's name only, such as 001-kit-warnings.")
    odir = os.path.join(ORDERS, oid)
    if not os.path.isfile(os.path.join(odir, "order.json")):
        if any(os.path.basename(d) == oid for d in archived_dirs()):
            fail(f"{oid} is archived, so it cannot be recounted or run.")
        fail(f"There is no work order called {oid}.")
    with open(os.path.join(odir, "order.json"), encoding="utf-8-sig") as f:
        order = json.load(f)
    order.setdefault("id", oid)
    order.setdefault("tries", 2)
    order.setdefault("max_steps", 25)
    order.setdefault("max_minutes", 15)
    order.setdefault("context_tokens", 32768)
    order.setdefault("max_start_tokens", 20000)
    order.setdefault("read_first", [])
    order["project_dir"] = os.path.expandvars(order["project_dir"])
    GIT["exe"] = order.get("git")
    return order, odir


def norm(path):
    return (path or "").replace("\\", "/").replace("res://", "").lstrip("/")


def prepare(oid, quiet=False):
    order, odir = load(oid)
    changed = False
    if not order.get("created"):
        # When the order was written: the time its folder was made.
        st = os.stat(odir)
        made = getattr(st, "st_birthtime", st.st_ctime)
        order["created"] = datetime.datetime.fromtimestamp(made, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        changed = True
    if not order.get("base_sha"):
        # Pin the base once, so later reruns of the same order see exactly the same project.
        order["base_sha"] = git(order["project_dir"], "rev-parse", order.get("base", "HEAD")).decode().strip()
        changed = True
    if changed:
        with open(os.path.join(odir, "order.json"), "w", encoding="utf-8") as f:
            json.dump(order, f, indent=1)
    # General rules for every project; anything specific to one program (Godot, Python, a website...) is in its brief.
    rules = open(os.path.join(HERE, "workorder-rules.md"), encoding="utf-8").read().strip() + "\n\n" + ORDER_RULES
    brief_path = os.path.join(BRIEFS, order["brief"])
    brief = open(brief_path, encoding="utf-8-sig").read().strip()
    files_text, missing = [], []
    for p in dict.fromkeys(norm(x) for x in order["read_first"]):
        text = read_base(order, p)
        if text is None:
            missing.append(p)
            continue
        files_text.append(f"--- {p} ---\n{text.rstrip()}\n--- end of {p} ---")
    task = (f"# Work order {order['id']}: {order['title']}\n\n{order['task'].strip()}\n\n"
            f"Files you may change: {', '.join(norm(x) for x in order['may_change'])}\n"
            f"Check: run_tests runs it. It passes when it exits with code 0 and prints no FAIL line.\n"
            + ("Only add lines: every line already in a file must stay exactly as it is, or the check fails.\n" if order.get("keep_existing") else "") +
            f"Limits: {order['max_steps']} steps, {order['max_minutes']} minutes, {order['tries']} tries.")
    files_block = ("# Files to read first (as saved in the project)\n\n" + "\n\n".join(files_text)) if files_text else ""
    user = brief + "\n\n---\n\n" + task + ("\n\n" + files_block if files_block else "")
    tools = json.dumps(harness.TOOLS, indent=1)
    parts = {"Rules": tokens(rules), "Tool descriptions": tokens(tools), "Brief": tokens(brief),
             "The job": tokens(task), "Files to read first": tokens(files_block)}
    start = sum(parts.values()) + 20
    gauge = {"estimated_start": start, "context": order["context_tokens"], "max_start": order["max_start_tokens"],
             "left_to_work": order["context_tokens"] - start, "parts": parts, "estimate": True,
             "blocked": start > order["max_start_tokens"], "missing_files": missing, "at": now(),
             "note": "Estimated before the run from the text length; the real count is added after the run."}
    with open(os.path.join(odir, "prompt.txt"), "w", encoding="utf-8", newline="\n") as f:
        f.write("=== SYSTEM (rules) ===\n" + rules + "\n\n=== USER (brief, job and files) ===\n" + user +
                "\n\n=== TOOLS the model can call ===\n" + tools + "\n")
    with open(os.path.join(odir, "gauge.json"), "w", encoding="utf-8") as f:
        json.dump(gauge, f, indent=1)
    if not quiet:
        print(json.dumps({"ok": not gauge["blocked"] and not missing, "gauge": gauge}))
    return order, odir, rules, user, gauge


# ---------------------------------------------------------------- the model's tools for an order
class Workspace:
    def __init__(self, order, odir):
        self.order, self.odir = order, odir
        self.work = os.path.join(odir, "work")
        self.may = {norm(p) for p in order["may_change"]}
        self.listing = None

    def path(self, rel):
        rel = norm(rel)
        if not rel or ".." in rel.split("/"):
            raise ValueError("That path is outside the project.")
        return rel

    def current(self, rel):
        """The file as the model sees it now: its own edit if it made one, else the saved project version."""
        w = os.path.join(self.work, rel)
        if os.path.isfile(w):
            return open(w, encoding="utf-8").read()
        return read_base(self.order, rel)

    def files(self):
        if self.listing is None:
            out = git(self.order["project_dir"], "ls-tree", "-r", "--name-only", self.order["base_sha"]).decode("utf-8", "replace")
            self.listing = [l for l in out.splitlines() if l and not l.endswith((".uid", ".import"))]
        return self.listing

    def tool(self, name, args):
        if name == "list_files":
            folder = norm(args.get("folder")).strip("/")
            folder = "" if folder == "." else folder
            if ".." in folder.split("/"):
                raise ValueError("That path is outside the project.")
            if folder:
                hits = [f for f in self.files() if f.startswith(folder + "/")]
            else:  # the top level only: folders first (shown with a / at the end), then files
                tops = sorted({f.split("/")[0] + "/" for f in self.files() if "/" in f})
                hits = tops + [f for f in self.files() if "/" not in f]
            tip = "list one folder, for example list_files(folder='game/kits')"
            if len(hits) > LIST_CAP:
                return "\n".join(hits[:LIST_CAP]) + f"\n...({len(hits) - LIST_CAP} more; {tip})"
            if not folder:
                return "\n".join(hits) + f"\n(top level only; {tip})"
            return "\n".join(hits) or "(no files there)"
        if name == "read_file":
            rel = self.path(args.get("path", ""))
            text = self.current(rel)
            if text is None and rel.startswith("tests/"):
                return CHECK_HIDDEN  # it is looking for the check
            if text is None:
                raise ValueError("No such file in the project.")
            return text if len(text) <= RESULT_CAP else text[:RESULT_CAP] + f"\n...(cut at {RESULT_CAP} characters)"
        if name == "write_file":
            rel = self.path(args.get("path", ""))
            if rel not in self.may:
                raise ValueError(f"This order does not allow changing {rel}. You may change: {', '.join(sorted(self.may))}.")
            full = os.path.join(self.work, rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8", newline="\n") as f:
                f.write(args["content"])
            return f"Wrote {rel} ({len(args['content'])} characters)."
        if name == "run_tests":
            code, out = self.check()
            return f"exit code {code}\n{out[-4000:]}"
        raise ValueError(f"There is no tool called {name}.")

    def lost_lines(self):
        """For an order with keep_existing: lines of the saved files that the model changed or removed."""
        lost = []
        for rel in sorted(self.may):
            w, old = os.path.join(self.work, rel), read_base(self.order, rel)
            if old is None or not os.path.isfile(w):
                continue
            old, new = old.splitlines(), open(w, encoding="utf-8").read().splitlines()
            rest = iter(new)
            if all(line in rest for line in old):  # every old line is still there, in the same order
                continue
            for op, a1, a2, _, _ in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes():
                if op in ("replace", "delete"):
                    lost += old[a1:a2]
        return lost

    def check(self):
        """The order's check. With keep_existing, changed or removed lines fail it, and are reported first."""
        lost = self.lost_lines() if self.order.get("keep_existing") else []
        code, out = self.run_check()
        if lost:
            shown = "\n".join("  " + (line.strip()[:200] or "(blank line)") for line in lost[:5])
            more = f"\n  ...and {len(lost) - 5} more" if len(lost) > 5 else ""
            out = f"FAIL  You changed or removed existing lines:\n{shown}{more}\nPut them back exactly as they were.\n{out}"
            code = code or 1
        return code, out

    def run_check(self):
        """Run the check script on a small copy: the files it needs (with the model's edits) and the check."""
        c = self.order["check"]
        ws = os.path.join(self.odir, "checkrun")
        shutil.rmtree(ws, ignore_errors=True)
        os.makedirs(os.path.join(ws, "tests"))
        for rel in dict.fromkeys(norm(x) for x in c.get("needs", []) + list(self.may)):
            text = self.current(rel)
            if text is None:
                continue
            os.makedirs(os.path.dirname(os.path.join(ws, rel)), exist_ok=True)
            with open(os.path.join(ws, rel), "w", encoding="utf-8", newline="\n") as f:
                f.write(text)
        kind = c.get("kind", "godot")
        src = os.path.join(self.odir, c["script"]) if c.get("script") else None
        if kind == "python":
            shutil.copy(src, os.path.join(ws, "tests", "workorder_check.py"))
            code, out = container(ws, "timeout 60 python3 -I tests/workorder_check.py 2>&1")
        elif kind == "command":
            # Any other program: the check is a command run in a container image named by the order
            # (default: the harness image, which has Python 3.12 and Godot). Still no network.
            if src:
                shutil.copy(src, os.path.join(ws, "tests", os.path.basename(src)))
            code, out = container(ws, c["run"], image=c.get("image") or harness.IMAGE, timeout=int(c.get("seconds", 90)))
        else:
            with open(os.path.join(ws, "project.godot"), "w", encoding="utf-8", newline="\n") as f:
                f.write('config_version=5\n\n[application]\n\nconfig/name="work order check"\nconfig/features=PackedStringArray("4.7")\n')
            shutil.copy(src, os.path.join(ws, "tests", "workorder_check.gd"))
            code, out = harness.godot(ws, "res://tests/workorder_check.gd")
        out = "\n".join(l for l in out.splitlines() if l.strip() and not l.startswith("Godot Engine"))
        return code, out


def container(ws, command, image=None, timeout=90):
    name = "awc-workorder-" + os.urandom(4).hex()
    cmd = ["docker", "run", "--rm", "--name", name, "--network", "none", "--memory", "2g", "--cpus", "2",
           "-v", f"{ws}:/work", "-w", "/work", image or harness.IMAGE, "sh", "-c", command]
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout)
        return p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired:
        subprocess.run(["docker", "kill", name], capture_output=True)
        return 124, "The check did not finish in time."


def passed(code, out):
    return code == 0 and "FAIL" not in out


# ---------------------------------------------------------------- one order, start to end
def run(oid, a):
    order, odir, rules, user, gauge = prepare(oid, quiet=True)
    if gauge["missing_files"]:
        fail("Files named in the order are not in the project: " + ", ".join(gauge["missing_files"]))
    if gauge["blocked"]:
        fail(f"The order fills {gauge['estimated_start']} of {gauge['context']} tokens before work starts "
             f"(limit {gauge['max_start']}). The planning AI needs to trim it.")
    shutil.rmtree(os.path.join(odir, "work"), ignore_errors=True)
    ws = Workspace(order, odir)
    state = {"state": "running", "started": now()}
    json.dump(state, open(os.path.join(odir, "state.json"), "w"))
    feed("started", f"{order['id']}: {order['title']}. Fills about {gauge['estimated_start'] // 1000}K of {gauge['context'] // 1000}K before work starts.", "working")
    messages = [{"role": "system", "content": rules}, {"role": "user", "content": user}]
    st = {"steps": 0, "tool_calls": 0, "bad_calls": 0, "writes": 0, "test_runs": 0, "tries_used": 0,
          "start_tokens_real": None, "peak_tokens": 0, "completion_tokens": 0, "summary": "", "check_output": ""}
    t0, idle, last = time.time(), 0, []
    tested, warned = False, False   # tested: the check ran and no file was written since; warned: told that memory is nearly full
    loop_warned = False             # told once that it is repeating itself; the next time stops the run
    limit = order["max_minutes"] * 60
    tr = open(os.path.join(odir, "transcript.jsonl"), "w", encoding="utf-8", buffering=1)

    def end(outcome, why=""):
        st.update(outcome=outcome, why=why, seconds=round(time.time() - t0, 1))
        return st

    def step():
        nonlocal idle, last, tested, warned, loop_warned
        while True:
            if st["steps"] >= order["max_steps"]:
                return end("step-limit", f"Used all {order['max_steps']} steps.")
            if time.time() - t0 > limit:
                return end("time-limit", f"Over {order['max_minutes']} minutes.")
            st["steps"] += 1
            try:
                r = harness.chat(a.url, "", a.model, messages, timeout=max(60, limit - (time.time() - t0)))
            except (urllib.error.URLError, TimeoutError, OSError, ValueError) as e:
                detail = e.read().decode("utf-8", "replace")[:300] if hasattr(e, "read") else str(e)
                return end("engine-error", detail)
            u = r.get("usage") or {}
            pt = u.get("prompt_tokens") or 0
            if st["start_tokens_real"] is None:
                st["start_tokens_real"] = pt
            st["peak_tokens"] = max(st["peak_tokens"], pt)
            st["completion_tokens"] += u.get("completion_tokens") or 0
            msg = (r.get("choices") or [{}])[0].get("message") or {}
            calls = msg.get("tool_calls") or []
            messages.append({k: v for k, v in msg.items() if k in ("content", "tool_calls")} | {"role": "assistant"})
            tr.write(json.dumps({"step": st["steps"], "tokens": pt, "content": msg.get("content"), "tool_calls": calls}) + "\n")
            if pt > order["context_tokens"] - 2500:
                return end("context-full", f"The model's memory reached {pt} of {order['context_tokens']} tokens.")
            if not calls:
                idle += 1
                if idle >= 2:
                    return end("no-action", "Replied twice without using a tool or calling finish.")
                text = "Use one of the tools now, or call finish if you are done."
                if not warned and pt > order["context_tokens"] * MEMORY_WARN:
                    warned, text = True, MEMORY_FULL
                    tr.write(json.dumps({"tool": "(memory warning)", "result": text}) + "\n")
                messages.append({"role": "user", "content": text})
                continue
            idle = 0
            for c in calls:
                st["tool_calls"] += 1
                fn = c.get("function") or {}
                name = fn.get("name", "")
                try:
                    args = json.loads(fn.get("arguments") or "{}")
                    if not isinstance(args, dict):
                        raise ValueError("Arguments must be a JSON object.")
                except ValueError as e:
                    st["bad_calls"] += 1
                    messages.append({"role": "tool", "tool_call_id": c.get("id", ""), "content": f"Error: bad arguments ({e})."})
                    continue
                sig = name + json.dumps(args, sort_keys=True)
                last = (last + [sig])[-3:]
                if len(last) == 3 and len(set(last)) == 1:
                    if loop_warned:
                        return end("loop", f"Made the same call three times in a row again after a warning: {name}.")
                    loop_warned, last = True, []
                    tr.write(json.dumps({"tool": name, "result": LOOP_WARNING}) + "\n")
                    messages.append({"role": "tool", "tool_call_id": c.get("id", ""), "content": LOOP_WARNING})
                    continue
                if name == "finish":
                    st["summary"] = str(args.get("summary", ""))[:2000]
                    st["tries_used"] += 1
                    feed("checking", f"{order['id']}: try {st['tries_used']} of {order['tries']}, running the check.", "working")
                    code, out = ws.check()
                    tested = True
                    st["check_output"] = f"exit code {code}\n{out[-4000:]}"
                    if passed(code, out):
                        return end("pass")
                    if not st["writes"]:
                        result = "The check fails and you have not changed any file yet. Do the job first."
                    elif st["tries_used"] >= order["tries"]:
                        return end("sent-back", f"The check still failed after {order['tries']} tries.")
                    else:
                        result = (f"Not done yet: the check failed (try {st['tries_used']} of {order['tries']}).\n{st['check_output']}\n"
                                  f"Fix the cause, run_tests, then call finish again. {CHECK_HIDDEN}")
                    last = []
                    tr.write(json.dumps({"tool": name, "result": result[:2000]}) + "\n")
                    messages.append({"role": "tool", "tool_call_id": c.get("id", ""), "content": result})
                    break
                try:
                    if name == "run_tests" and tested:
                        result = SAME_RESULT
                    else:
                        result = ws.tool(name, args)
                        if name == "write_file":
                            st["writes"] += 1
                            tested = False
                        elif name == "run_tests":
                            st["test_runs"] += 1
                            tested = True
                            st["check_output"] = result  # kept even if the model never calls finish
                            if not result.startswith("exit code 0\n") or "FAIL" in result:
                                result += "\n" + CHECK_HIDDEN
                except Exception as e:  # the model sees the error and can recover
                    st["bad_calls"] += 1
                    result = f"Error: {e}"
                tr.write(json.dumps({"tool": name, "args": {k: (v if k != "content" else f"({len(v)} characters)") for k, v in args.items()}, "result": result[:2000]}) + "\n")
                messages.append({"role": "tool", "tool_call_id": c.get("id", ""), "content": result})
            if not warned and pt > order["context_tokens"] * MEMORY_WARN:
                warned = True
                tr.write(json.dumps({"tool": "(memory warning)", "result": MEMORY_FULL}) + "\n")
                messages.append({"role": "user", "content": MEMORY_FULL})

    st = step()
    tr.close()
    # The proposed change: every file the model changed, against the saved project version.
    patch, changed = [], []
    for rel in sorted(ws.may):
        w = os.path.join(ws.work, rel)
        if not os.path.isfile(w):
            continue
        old = read_base(order, rel) or ""
        new = open(w, encoding="utf-8").read()
        if old == new:
            continue
        changed.append(rel)
        patch += difflib.unified_diff(old.splitlines(True), new.splitlines(True), "a/" + rel, "b/" + rel)
    with open(os.path.join(odir, "change.patch"), "w", encoding="utf-8", newline="\n") as f:
        f.writelines(l if l.endswith("\n") else l + "\n" for l in patch)
    st.update(changed_files=changed, lines_changed=sum(1 for l in patch if l[:1] in "+-" and l[:3] not in ("+++", "---")),
              order=order["id"], model=a.model, base_sha=order["base_sha"], finished=now(), gauge_estimate=gauge["estimated_start"])
    with open(os.path.join(odir, "result.json"), "w", encoding="utf-8") as f:
        json.dump(st, f, indent=1)
    json.dump({"state": "done", "started": state["started"], "finished": now()}, open(os.path.join(odir, "state.json"), "w"))
    words = {"pass": ("passed its check", "done"), "sent-back": ("went back to the planning AI", "warning")}
    w, level = words.get(st["outcome"], (f"stopped ({st['outcome']})", "error"))
    feed("finished", f"{order['id']} {w} after {st['tries_used']} tries, {st['steps']} steps, {st['seconds']:.0f} s. {st['why']}".strip(), level)
    print(json.dumps({"ok": True, "outcome": st["outcome"], "why": st["why"], "changed_files": changed}))


def list_orders():
    out = []
    live = [os.path.join(ORDERS, oid) for oid in sorted(os.listdir(ORDERS))] if os.path.isdir(ORDERS) else []
    live = [d for d in live if os.path.isfile(os.path.join(d, "order.json"))]
    for odir, archived in [(d, False) for d in live] + [(d, True) for d in archived_dirs()]:
        item = {"id": os.path.basename(odir), "archived": archived}
        for name in ("order", "gauge", "result", "state", "review"):
            p = os.path.join(odir, name + ".json")
            if os.path.isfile(p):
                try:
                    item[name] = json.load(open(p, encoding="utf-8-sig"))
                except ValueError:
                    pass
        out.append(item)
    print(json.dumps({"ok": True, "orders": out}))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("action", choices=["prepare", "run", "list"])
    ap.add_argument("id", nargs="?")
    ap.add_argument("--url", default="http://127.0.0.1:11435/v1")
    ap.add_argument("--model", default="qwen3.5:9b")
    a = ap.parse_args()
    if a.action == "list":
        return list_orders()
    if not a.id:
        sys.exit("Give the order id.")
    if a.action == "prepare":
        prepare(a.id)
    else:
        run(a.id, a)


if __name__ == "__main__":
    main()
