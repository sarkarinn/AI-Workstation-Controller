"""AWC wire test. Runs inside an app's container (Open WebUI, OpenHands or Mem0), so each
test travels the same network path that app uses.

  python - < probe.py   is not used; Set-AWCWiring.ps1 copies this file in and runs
  python /tmp/awc_probe.py  < {"checks": [{"name", "url", "method", "headers", "body", "read"}]}

"read" says how to judge the answer:
  openapi   count the tools in an OpenAPI document
  mcp_list  count the tools an MCP server lists
  mcp_call  an MCP tools/call that must not report an error
  facts     a recall_facts answer (a list of facts, possibly empty)
  results   SearXNG results (at least one)
  model:X   the model engine's /v1/models must list model X
  embed     an embedding answer with at least one number
  run       a run_in_vm answer with exit code 0
  ok        any 2xx answer
It prints one JSON line: {"ok": bool, "steps": [{"name", "ok", "detail", "seconds"}]}.
"""
import json
import sys
import time
import urllib.request


def judge(read, data):
    if read == "openapi":
        n = sum(len(v) for v in data.get("paths", {}).values())
        return n > 0, f"{n} tools offered"
    if read == "mcp_list":
        n = len(data.get("result", {}).get("tools", []))
        return n > 0, f"{n} tools offered"
    if read == "mcp_call":
        result = data.get("result", {})
        text = " ".join(c.get("text", "") for c in result.get("content", []))[:160]
        return not result.get("isError") and "error" not in data, text or "answered"
    if read == "facts":
        facts = data.get("facts")
        return isinstance(facts, list), f"memory answered with {len(facts or [])} fact(s)"
    if read == "results":
        n = len(data.get("results", []))
        return n > 0, f"{n} results"
    if read.startswith("model:"):
        want = read[6:]
        names = [m.get("id") for m in data.get("data", [])] + [m.get("name") for m in data.get("models", [])]
        return want in names, (f"{want} is installed" if want in names else f"{want} is missing")
    if read == "embed":
        emb = data.get("embeddings") or data.get("data") or []
        return bool(emb), "embedding made" if emb else "no embedding came back"
    if read == "run":
        out = (data.get("stdout") or "").strip()
        return data.get("exit_code") == 0, (f"the VM answered: {out[:120]}" if out else f"exit code {data.get('exit_code')}")
    return True, "answered"


def main():
    checks = json.loads(sys.stdin.buffer.read().decode("utf-8-sig") or "{}").get("checks", [])
    steps = []
    for c in checks:
        start = time.time()
        body = json.dumps(c["body"]).encode() if c.get("body") is not None else None
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream", **c.get("headers", {})}
        req = urllib.request.Request(c["url"], data=body, headers=headers, method=c.get("method", "POST" if body else "GET"))
        try:
            with urllib.request.urlopen(req, timeout=c.get("timeout", 30)) as r:
                raw = r.read().decode("utf-8", "replace")
            if raw.lstrip().startswith("data:"):
                raw = next((l[5:] for l in raw.splitlines() if l.startswith("data:")), "{}")
            read = c.get("read", "ok")
            if read == "ok":
                ok, detail = True, "answered"
            else:
                data = json.loads(raw) if raw.strip() else {}
                ok, detail = judge(read, data)
        except Exception as e:
            ok, detail = False, f"{type(e).__name__}: {str(e)[:200]}"
        steps.append({"name": c["name"], "ok": ok, "detail": detail, "seconds": round(time.time() - start, 1)})
    print(json.dumps({"ok": all(s["ok"] for s in steps) and bool(steps), "steps": steps}))


if __name__ == "__main__":
    main()
