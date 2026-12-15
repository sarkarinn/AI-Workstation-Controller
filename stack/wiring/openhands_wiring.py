"""AWC wiring, OpenHands side. Runs in a throwaway container with the OpenHands settings
volume mounted at /oh (no network).

  python openhands_wiring.py status < {"servers": {"awc-vm": url, ...}}
  python openhands_wiring.py apply  < {"servers": {"awc-vm": url or null, "awc-memory": url or null},
                                       "suffix": "text for the agent"}

'apply' adds or removes the AWC MCP servers in OpenHands' settings and active agent
profile, and keeps AWC's instructions between markers in the system message suffix, so
anything the user wrote there is kept. A backup of each changed file is written first.

It also keeps the agent inside Qwen's 32K window. The model's window holds the prompt and the
answer together, and OpenHands did not know the size, so on long tasks the prompt grew to 32K,
the answer had no room left and was cut off mid tool call: the agent said "Now I'll write the
report" and stopped. AWC tells OpenHands the real input limit and has it summarise older steps
at 20K, which leaves room for a long answer, and adds a short working rule about long files.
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
LLM_PROFILES = ROOT / "profiles"
CONTEXT = 32768          # llama-server --ctx-size for qwen3.5:9b (prompt and answer together)
ENGINE_HOST = "host.docker.internal:11435"
ENGINE_URL = "http://" + ENGINE_HOST + "/v1"
ANSWER = 4096            # --n-predict: the longest single answer
CONDENSE_AT = 20000      # summarise older steps once the prompt passes this
HABITS = ("Working rules: every reply either calls a tool or finishes the task; never end a reply by saying "
          "what you will do next, do it in the same reply. Write a long file (a report) in parts: create it with "
          "the first section, then add each further section with a separate edit, each under about 150 lines. "
          "Keep command output short (head, tail, grep) so the conversation does not fill up. "
          "When the task asks for a report or file, create it within your first 10 steps from what you already "
          "know, then add to it as you find more; stop exploring once every part of the request is covered, "
          "and never run the same check twice.")
START, END = "[AWC wiring]", "[/AWC wiring]"
DESCRIPTIONS = {"awc-vm": "AWC VMs and functions (video, recording, web pages, site checks)",
                "awc-memory": "AWC long-term memory (Mem0)",
                "awc-windows": "AWC Windows actions (screen, programs, files, clipboard), each asked first"}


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


def suffix_text(args):
    text = args.get("suffix", "")
    return (text + "\n\n" + HABITS) if text else HABITS


def fit_llm(llm):
    """Point the local Qwen profile at AWC's model engine and tell OpenHands how big the window is.

    The engine is llama.cpp behind llama-swap (OpenAI-style, port 11435), which already runs Qwen with
    a 32K window and 4,096-token answers, thinking on by default. Agent steps turn thinking off
    (as they did on Ollama): it is slower and, measured, no better at choosing the next step.
    A profile still set up for Ollama is moved over; its API key is kept (llama-swap does not check it)."""
    model = llm.get("model", "")
    if model.startswith("ollama"):
        llm["model"] = "openai/" + model.split("/", 1)[-1]
        llm.pop("litellm_extra_body", None)
    elif not (model.startswith("openai/") and ENGINE_HOST in str(llm.get("base_url", ""))):
        return  # a cloud or other profile: leave it alone
    llm["base_url"] = ENGINE_URL
    llm["max_input_tokens"] = CONTEXT - ANSWER
    llm["max_output_tokens"] = ANSWER
    llm["litellm_extra_body"] = {"chat_template_kwargs": {"enable_thinking": False}}

def fit_context(holder):
    """holder: agent_settings or an agent profile. Summarise older steps before the window fills."""
    cond = holder.get("condenser")
    if isinstance(cond, dict) and cond.get("condenser_kind", "llm_summarizing") == "llm_summarizing":
        if not cond.get("max_tokens") or cond["max_tokens"] > CONDENSE_AT:
            cond["max_tokens"] = CONDENSE_AT
        cond["enabled"] = True
    if isinstance(holder.get("llm"), dict):
        fit_llm(holder["llm"])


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
    ctx["system_message_suffix"] = with_suffix(ctx.get("system_message_suffix"), suffix_text(args))
    fit_context(agent)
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
        profile["system_message_suffix"] = with_suffix(profile.get("system_message_suffix"), suffix_text(args))
        fit_context(profile)
        if json.dumps(profile, sort_keys=True) != profile_before:
            save(f, profile)
            changed = True
    # The LLM profile the agent runs on (settings "active_profile") gets the real input limit too.
    llm_file = LLM_PROFILES / f"{settings.get('active_profile')}.json"
    if settings.get("active_profile") and llm_file.exists():
        llm = load(llm_file)
        llm_before = json.dumps(llm, sort_keys=True)
        fit_llm(llm)
        if json.dumps(llm, sort_keys=True) != llm_before:
            save(llm_file, llm)
            changed = True
    print(json.dumps({"ok": True, "changed": changed, "profile": profile.get("name") if profile else None,
                      "servers": [n for n, u in args["servers"].items() if u], "at": time.strftime("%H:%M:%S")}))


if __name__ == "__main__":
    payload = json.loads(sys.stdin.buffer.read().decode("utf-8-sig") or "{}")
    if not SETTINGS.exists():
        print(json.dumps({"ok": False, "error": "OpenHands settings were not found."}))
        sys.exit(0)
    {"status": status, "apply": apply}[sys.argv[1]](payload)
