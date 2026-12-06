"""AWC wiring, OpenHands side. Runs in a throwaway container with the OpenHands settings
volume mounted at /oh (no network).

  python openhands_wiring.py status < {"servers": {"awc-vm": url, ...}}
  python openhands_wiring.py apply  < {"servers": {"awc-vm": url or null, "awc-memory": url or null},
                                       "suffix": "text for the agent"}

'apply' adds or removes the AWC MCP servers in OpenHands' settings and active agent
profile, and keeps AWC's instructions between markers in the system message suffix, so
anything the user wrote there is kept. A backup of each changed file is written first.
"""
import json
import os
import shutil
import sys
import time
from pathlib import Path

ROOT = Path("/oh")
SETTINGS = ROOT / "settings.json"
PROFILES = ROOT / "agent-profiles"
START, END = "[AWC wiring]", "[/AWC wiring]"
DESCRIPTIONS = {"awc-vm": "AWC VMs and functions (video, recording, web pages, site checks)",
                "awc-memory": "AWC long-term memory (Mem0)"}


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def save(path: Path, data):
    stat = path.stat()
    backup = path.with_name(path.name + ".before-awc-wiring")
    shutil.copy2(path, backup)
    tmp = path.with_name(path.name + ".awc-tmp")
    tmp.write_text(json.dumps(data, indent=2), encoding="utf-8")
    os.chown(tmp, stat.st_uid, stat.st_gid)
    os.chown(backup, stat.st_uid, stat.st_gid)
    tmp.replace(path)


def with_suffix(old, text):
    old = old or ""
    if START in old and END in old:
        head, rest = old.split(START, 1)
        tail = rest.split(END, 1)[1]
        old = (head.rstrip() + "\n" + tail.lstrip()).strip()
    if not text:
        return old or None
    return (old + "\n\n" if old else "") + f"{START}\n{text}\n{END}"


def active_profile(settings):
    pid = settings.get("active_agent_profile_id")
    for f in PROFILES.glob("*.json"):
        try:
            data = load(f)
        except ValueError:
            continue
        if data.get("id") == pid:
            return f, data
    return None, None


def status(args):
    settings = load(SETTINGS)
    mcp = (settings.get("agent_settings") or {}).get("mcp_config") or {}
    f, profile = active_profile(settings)
    refs = profile.get("mcp_server_refs") if profile else None
    out = {"profile": profile.get("name") if profile else None}
    for name, url in args.get("servers", {}).items():
        entry = mcp.get(name)
        out[name] = {"present": bool(entry), "enabled": bool(entry and entry.get("enabled")),
                     "url_matches": bool(entry and url and entry.get("url") == url),
                     "on_profile": refs is None or name in refs}
    print(json.dumps(out))


def apply(args):
    settings = load(SETTINGS)
    before = json.dumps(settings, sort_keys=True)
    changed = False
    agent = settings.setdefault("agent_settings", {})
    mcp = agent.get("mcp_config") or {}
    for name, url in args["servers"].items():
        if url:
            mcp[name] = {"url": url, "transport": "streamable-http", "description": DESCRIPTIONS.get(name, name),
                         "headers": {}, "enabled": True}
        else:
            mcp.pop(name, None)
    agent["mcp_config"] = mcp
    ctx = agent.setdefault("agent_context", {})
    ctx["system_message_suffix"] = with_suffix(ctx.get("system_message_suffix"), args.get("suffix", ""))
    if json.dumps(settings, sort_keys=True) != before:
        save(SETTINGS, settings)
        changed = True
    f, profile = active_profile(settings)
    if profile:
        profile_before = json.dumps(profile, sort_keys=True)
        refs = profile.get("mcp_server_refs")
        if refs is not None:
            refs = [r for r in refs if r not in args["servers"]]
            refs += [n for n, u in args["servers"].items() if u]
            profile["mcp_server_refs"] = refs
        profile["system_message_suffix"] = with_suffix(profile.get("system_message_suffix"), args.get("suffix", ""))
        if json.dumps(profile, sort_keys=True) != profile_before:
            save(f, profile)
            changed = True
    print(json.dumps({"ok": True, "changed": changed, "profile": profile.get("name") if profile else None,
                      "servers": [n for n, u in args["servers"].items() if u], "at": time.strftime("%H:%M:%S")}))


if __name__ == "__main__":
    payload = json.loads(sys.stdin.buffer.read().decode("utf-8-sig") or "{}")
    if not SETTINGS.exists():
        print(json.dumps({"ok": False, "error": "OpenHands settings were not found."}))
        sys.exit(0)
    {"status": status, "apply": apply}[sys.argv[1]](payload)
