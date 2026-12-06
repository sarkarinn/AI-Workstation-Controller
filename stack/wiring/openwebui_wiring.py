"""AWC wiring, Open WebUI side. Runs inside the awc-chat-openwebui container.

  python awc_wiring.py status   < {"model": ...}
  python awc_wiring.py apply    < {"model", "system", "description", "plugs": {"vm","memory","search"},
                                   "tools_url", "tools_key", "starters": [...]}

'apply' backs up webui.db, then sets the AWC tool connections, web search, and the
model's tools, system prompt and starter prompts. Anything AWC did not add is kept.
It prints JSON; "restart": true means Open WebUI must restart to load the change.
"""
import json
import shutil
import sqlite3
import sys
import time
import urllib.request

DB = "/app/backend/data/webui.db"
AWC_IDS = {"vm": "awc-vm", "memory": "awc-memory"}
OLD_IDS = {"awc-tools"}
NAMES = {"vm": ("AWC VMs", "Two safe Linux VMs and their functions"),
         "memory": ("AWC memory", "Long-term memory")}


def get_config(c, key, default=None):
    row = c.execute("select value from config where key=?", (key,)).fetchone()
    if not row:
        return default
    try:
        return json.loads(row[0]) if isinstance(row[0], str) else row[0]
    except ValueError:
        return row[0]


def set_config(c, key, value):
    stamp = int(time.time())
    if c.execute("select 1 from config where key=?", (key,)).fetchone():
        c.execute("update config set value=?, updated_at=? where key=?", (json.dumps(value), stamp, key))
    else:
        c.execute("insert into config (key, value, updated_at) values (?, ?, ?)", (key, json.dumps(value), stamp))


def fetch(url, key=None, timeout=5):
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {key}"} if key else {})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def status(args):
    c = sqlite3.connect(DB)
    conns = get_config(c, "tool_server.connections", []) or []
    row = c.execute("select meta, params from model where id=?", (args["model"],)).fetchone()
    meta = json.loads(row[0]) if row else {}
    params = json.loads(row[1]) if row else {}
    tool_ids = meta.get("toolIds") or []
    out = {"model_found": bool(row), "native_tools": params.get("function_calling") == "native"}
    for plug, cid in AWC_IDS.items():
        conn = next((x for x in conns if (x.get("info") or {}).get("id") == cid), None)
        s = {"connection": bool(conn), "enabled": bool(conn and (conn.get("config") or {}).get("enable")),
             "on_model": f"server:{cid}" in tool_ids, "reachable": False, "tools": 0}
        if conn:
            try:
                spec = fetch(conn["url"].rstrip("/") + "/" + conn.get("path", "openapi.json").lstrip("/"))
                s["reachable"] = True
                s["tools"] = sum(len(v) for v in spec.get("paths", {}).values())
            except Exception as e:
                s["error"] = str(e)[:200]
        out[plug] = s
    search = {"enabled": bool(get_config(c, "web.search.enable", False)),
              "engine": get_config(c, "web.search.engine", ""),
              "on_model": bool((meta.get("capabilities") or {}).get("web_search", True))}
    url = get_config(c, "web.search.searxng_query_url", "")
    search["results"] = 0
    if url:
        try:
            data = fetch(url + "?q=weather&format=json", timeout=10)
            search["results"] = len(data.get("results", []))
        except Exception as e:
            search["error"] = str(e)[:200]
    out["search"] = search
    out["old_connection"] = any((x.get("info") or {}).get("id") in OLD_IDS for x in conns)
    print(json.dumps(out))


def apply(args):
    stamp = time.strftime("%Y%m%d-%H%M%S")
    shutil.copy2(DB, f"/app/backend/data/webui.before-wiring.db")
    c = sqlite3.connect(DB)
    restart = False
    conns = get_config(c, "tool_server.connections", []) or []
    kept = [x for x in conns if (x.get("info") or {}).get("id") not in set(AWC_IDS.values()) | OLD_IDS]
    wanted = list(kept)
    for plug, cid in AWC_IDS.items():
        if args["plugs"].get(plug):
            wanted.append({"url": args["tools_url"], "path": f"{plug}/openapi.json", "type": "openapi",
                           "auth_type": "bearer", "key": args["tools_key"], "config": {"enable": True},
                           "info": {"id": cid, "name": NAMES[plug][0], "description": NAMES[plug][1]}})
    if json.dumps(wanted, sort_keys=True) != json.dumps(conns, sort_keys=True):
        set_config(c, "tool_server.connections", wanted)
        restart = True
    if not get_config(c, "ui.default_models", ""):
        set_config(c, "ui.default_models", args["model"])
        restart = True
    search = bool(args["plugs"].get("search"))
    if bool(get_config(c, "web.search.enable", False)) != search:
        set_config(c, "web.search.enable", search)
        restart = True

    row = c.execute("select meta, params from model where id=?", (args["model"],)).fetchone()
    if not row:
        # A fresh Open WebUI has no settings for the model yet: create them, owned by the admin.
        admin = c.execute("select id from user where role='admin' order by created_at limit 1").fetchone()
        if not admin:
            c.commit()
            print(json.dumps({"ok": False, "restart": restart, "error": "Open WebUI has no account yet. Open it, create your account "
                              "(the first one becomes the admin), then press Repair on the wiring board."}))
            return
        now = int(time.time())
        c.execute("insert into model (id, user_id, base_model_id, name, params, meta, updated_at, created_at, is_active) "
                  "values (?, ?, NULL, ?, '{}', '{}', ?, ?, 1)", (args["model"], admin[0], args["model"], now, now))
        row = ("{}", "{}")
    meta, params = json.loads(row[0] or "{}"), json.loads(row[1] or "{}")
    others = [t for t in (meta.get("toolIds") or []) if t.replace("server:", "") not in set(AWC_IDS.values()) | OLD_IDS]
    meta["toolIds"] = others + [f"server:{AWC_IDS[p]}" for p in ("vm", "memory") if args["plugs"].get(p)]
    caps = meta.setdefault("capabilities", {})
    caps["web_search"] = search
    caps["builtin_tools"] = True
    meta["description"] = args["description"]
    meta["suggestion_prompts"] = [{"title": [s["title"], s.get("subtitle", "")], "content": s["prompt"]}
                                  for s in args["starters"]] or None
    params["function_calling"] = "native"
    params["system"] = args["system"]
    c.execute("update model set meta=?, params=?, updated_at=? where id=?",
              (json.dumps(meta), json.dumps(params), int(time.time()), args["model"]))
    c.commit()
    print(json.dumps({"ok": True, "restart": restart, "backup": "webui.before-wiring.db", "at": stamp,
                      "tools": meta["toolIds"], "search": search}))


if __name__ == "__main__":
    payload = json.loads(sys.stdin.buffer.read().decode("utf-8-sig") or "{}")
    {"status": status, "apply": apply}[sys.argv[1]](payload)
