"""AWC wiring, Open WebUI side. Runs inside the awc-chat-openwebui container.

  python awc_wiring.py status   < {"model": ...}
  python awc_wiring.py apply    < {"model", "system", "description", "plugs": {"vm","memory","search","voice","docs","image","windows"},
                                   "tools_url", "tools_key", "starters": [...]}

'apply' backs up webui.db, then sets the AWC tool connections, web search, voice, and the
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
AWC_IDS = {"vm": "awc-vm", "memory": "awc-memory", "windows": "awc-windows"}
OLD_IDS = {"awc-tools"}
NAMES = {"vm": ("AWC VMs", "Two safe Linux VMs and their functions"),
         "memory": ("AWC memory", "Long-term memory"),
         "windows": ("AWC Windows", "Screen, programs, files and clipboard on this PC, each asked first")}
# The voice plug: answers read aloud by Kokoro (awc-voice-kokoro, on the CPU), and the microphone
# button turned into text by Open WebUI's own faster-whisper (engine "" = local, also on the CPU).
KOKORO = "http://awc-voice-kokoro:8880/v1"
VOICE = {"audio.tts.engine": "openai", "audio.tts.openai.api_base_url": KOKORO, "audio.tts.openai.api_key": "not-needed",
         "audio.tts.model": "kokoro", "audio.tts.voice": "af_heart", "audio.stt.engine": "", "audio.stt.whisper_model": "base"}
# The documents plug: Docling (awc-docs-docling) reads PDF, Word, Excel and PowerPoint files added
# to a chat, including their tables and layout, instead of Open WebUI's plain text reader.
DOCLING = "http://awc-docs-docling:5001"
DOCS = {"rag.content_extraction_engine": "docling", "rag.docling_server_url": DOCLING}
# The image plug: Open WebUI's Image button goes to the AWC tool server, which swaps Qwen out of
# the graphics card and has stable-diffusion.cpp (the Image maker, a Windows program) draw.
ENGINE = "http://host.docker.internal:11435/v1"
IMAGE_ID = "awc-image"
IMAGE_MODEL = "z-image-turbo"


def image_connection(args):
    return {"id": IMAGE_ID, "name": "AWC Image maker", "type": "openai", "url": args["tools_url"].rstrip("/") + "/image/v1",
            "key": args["tools_key"],
            "config": {"enable": True, "capabilities": {"image_generation": True, "image_edit": False},
                       "model_ids": [IMAGE_MODEL], "access_grants": [{"principal_type": "user", "principal_id": "*", "permission": "read"}],
                       "auth_type": "bearer", "headers": {}, "size": "1024x1024", "edit_size": "", "steps": None,
                       "api_version": "", "params": {}, "endpoint_method": "", "workflow": "", "nodes": [],
                       "edit_workflow": "", "edit_nodes": []}}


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
    engine = get_config(c, "audio.tts.engine", "")
    voice = {"tts_engine": engine, "awc": engine == "openai" and get_config(c, "audio.tts.openai.api_base_url", "") == KOKORO,
             "stt_engine": get_config(c, "audio.stt.engine", ""), "reachable": False}
    try:
        fetch(KOKORO + "/audio/voices", timeout=5)
        voice["reachable"] = True
    except Exception as e:
        voice["error"] = str(e)[:200]
    out["voice"] = voice
    docs = {"engine": get_config(c, "rag.content_extraction_engine", ""), "reachable": False}
    docs["awc"] = docs["engine"] == "docling" and get_config(c, "rag.docling_server_url", "") == DOCLING
    try:
        urllib.request.urlopen(DOCLING + "/health", timeout=5).read()
        docs["reachable"] = True
    except Exception as e:
        docs["error"] = str(e)[:200]
    out["docs"] = docs
    conns_img = get_config(c, "images.connections", []) or []
    mine = next((x for x in conns_img if x.get("id") == IMAGE_ID), None)
    image = {"connection": bool(mine), "enabled": bool(get_config(c, "image_generation.enable", False)), "reachable": False}
    if mine:
        try:
            fetch(mine["url"] + "/models", key=mine.get("key"), timeout=5)
            image["reachable"] = True
        except Exception as e:
            image["error"] = str(e)[:200]
    image["awc"] = bool(mine) and image["enabled"]
    out["image"] = image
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
    # The model comes from AWC's engine (llama-swap in front of llama.cpp) as an OpenAI-style
    # connection. Ollama's connection is switched off; other OpenAI-style connections are kept.
    urls = list(get_config(c, "openai.api_base_urls", []) or [])
    keys = list(get_config(c, "openai.api_keys", []) or [])
    keys += [""] * (len(urls) - len(keys))
    if ENGINE not in urls:
        default = "https://api.openai.com/v1"
        if urls == [default] and not keys[0]:  # Open WebUI's unused placeholder
            urls, keys = [], []
        urls.append(ENGINE)
        keys.append("local")
        set_config(c, "openai.api_base_urls", urls)
        set_config(c, "openai.api_keys", keys[:len(urls)])
        restart = True
    for key, value in (("openai.enable", True), ("ollama.enable", False)):
        if get_config(c, key, None) != value:
            set_config(c, key, value)
            restart = True
    search =bool(args["plugs"].get("search"))
    if bool(get_config(c, "web.search.enable", False)) != search:
        set_config(c, "web.search.enable", search)
        restart = True
    if args["plugs"].get("voice"):
        for key, value in VOICE.items():
            if get_config(c, key, None) != value:
                set_config(c, key, value)
                restart = True
    elif get_config(c, "audio.tts.openai.api_base_url", "") == KOKORO and get_config(c, "audio.tts.engine", "") == "openai":
        # Pulled out: back to the browser's own voice. Other voice settings are left alone.
        set_config(c, "audio.tts.engine", "")
        restart = True
    if args["plugs"].get("docs"):
        for key, value in DOCS.items():
            if get_config(c, key, None) != value:
                set_config(c, key, value)
                restart = True
    elif get_config(c, "rag.content_extraction_engine", "") == "docling" and get_config(c, "rag.docling_server_url", "") == DOCLING:
        set_config(c, "rag.content_extraction_engine", "")
        restart = True
    conns_img = get_config(c, "images.connections", None)
    others_img = [x for x in (conns_img or []) if x.get("id") != IMAGE_ID]
    wanted_img = others_img + ([image_connection(args)] if args["plugs"].get("image") else [])
    if json.dumps(wanted_img, sort_keys=True) != json.dumps(conns_img or [], sort_keys=True) or conns_img is None:
        set_config(c, "images.connections", wanted_img)
        restart = True
    ours = f"{IMAGE_ID}:{IMAGE_MODEL}"
    if args["plugs"].get("image"):
        for key, value in (("image_generation.enable", True), ("image_generation.default_model", ours)):
            if get_config(c, key, None) != value:
                set_config(c, key, value)
                restart = True
    else:
        if get_config(c, "image_generation.default_model", "") == ours:
            set_config(c, "image_generation.default_model", "")
            restart = True
        if not others_img and get_config(c, "image_generation.enable", False):
            set_config(c, "image_generation.enable", False)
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
    meta["toolIds"] = others + [f"server:{AWC_IDS[p]}" for p in ("vm", "memory", "windows") if args["plugs"].get(p)]
    caps = meta.setdefault("capabilities", {})
    caps["web_search"] = search
    caps["builtin_tools"] = True
    # qwen3.5 reads pictures (its model file has a vision part), so pictures can be added to a chat.
    caps["vision"] = True
    caps["image_generation"] = bool(args["plugs"].get("image"))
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
