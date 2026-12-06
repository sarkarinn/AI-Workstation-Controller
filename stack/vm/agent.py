"""AWC VM agent: runs inside the VM (a locked-down Docker container) as the unprivileged 'agent' user.

It only executes commands and file operations inside this container. It holds no
secrets apart from its own access token, and it is reachable only on the VM's private network.
"""
import os
import signal
import subprocess
import shutil
from hmac import compare_digest
from pathlib import Path

from fastapi import Depends, FastAPI, Header, HTTPException
from pydantic import BaseModel, Field

WORKSPACE = Path("/home/agent/workspace")
OUTPUTS = WORKSPACE / "outputs"
MAX_OUTPUT = 20_000
_token_file = Path("/run/secrets/vm-token")
TOKEN = _token_file.read_text().strip() if _token_file.exists() else os.environ.get("VM_TOKEN", "")

app = FastAPI(title="AWC VM agent", docs_url=None, redoc_url=None)


def check_token(authorization: str = Header(default="")):
    if not TOKEN or not compare_digest(authorization.encode(), f"Bearer {TOKEN}".encode()):
        raise HTTPException(status_code=401, detail="Unauthorized")


def inside_workspace(path: str) -> Path:
    full = (WORKSPACE / path).resolve()
    if full != WORKSPACE and WORKSPACE not in full.parents:
        raise HTTPException(status_code=400, detail="Path must stay inside the workspace.")
    return full


def clip(text: str) -> str:
    if len(text) <= MAX_OUTPUT:
        return text
    return text[: MAX_OUTPUT // 2] + f"\n... [{len(text) - MAX_OUTPUT} characters omitted] ...\n" + text[-MAX_OUTPUT // 2 :]


class ExecRequest(BaseModel):
    command: str = Field(min_length=1, max_length=10_000)
    timeout_seconds: int = Field(default=120, ge=1, le=900)
    working_directory: str = "."


@app.post("/exec", dependencies=[Depends(check_token)])
def run(req: ExecRequest):
    cwd = inside_workspace(req.working_directory)
    if not cwd.is_dir():
        raise HTTPException(status_code=400, detail="Working directory does not exist.")
    proc = subprocess.Popen(["bash", "-lc", req.command], cwd=cwd, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True, errors="replace", start_new_session=True)
    try:
        out, err = proc.communicate(timeout=req.timeout_seconds)
        timed_out = False
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        out, err = proc.communicate()
        timed_out = True
    return {"exit_code": proc.returncode, "timed_out": timed_out,
            "stdout": clip(out), "stderr": clip(err)}


class WriteRequest(BaseModel):
    path: str = Field(min_length=1, max_length=500)
    content: str = Field(max_length=2_000_000)


@app.post("/write", dependencies=[Depends(check_token)])
def write(req: WriteRequest):
    target = inside_workspace(req.path)
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(req.content, encoding="utf-8")
    return {"written": str(target.relative_to(WORKSPACE)), "bytes": len(req.content.encode())}


@app.get("/read", dependencies=[Depends(check_token)])
def read(path: str, start_line: int = 1, end_line: int = 0):
    target = inside_workspace(path)
    if not target.is_file():
        raise HTTPException(status_code=404, detail="No such file.")
    lines = target.read_text(encoding="utf-8", errors="replace").splitlines()
    start = max(1, start_line)
    end = min(len(lines), end_line if end_line > 0 else start + 299, start + 299)
    body = "\n".join(f"{i}: {lines[i - 1]}" for i in range(start, end + 1))
    return {"path": path, "total_lines": len(lines), "start_line": start, "end_line": end, "text": clip(body)}


@app.get("/list", dependencies=[Depends(check_token)])
def listing(path: str = "."):
    target = inside_workspace(path)
    if not target.is_dir():
        raise HTTPException(status_code=404, detail="No such folder.")
    entries = []
    for p in sorted(target.iterdir())[:500]:
        entries.append({"name": p.name + ("/" if p.is_dir() else ""),
                        "bytes": p.stat().st_size if p.is_file() else None})
    return {"path": path, "entries": entries}


@app.get("/health")
def health():
    return {"ok": True, "non_persistent": NON_PERSISTENT}


NON_PERSISTENT = os.environ.get("AWC_NONPERSISTENT") == "1"


@app.post("/fresh", dependencies=[Depends(check_token)])
def fresh():
    """Non-Persistent VM only: stop everything the assistant started and erase its memory-backed storage."""
    if not NON_PERSISTENT:
        raise HTTPException(status_code=400, detail="Only the Non-Persistent VM can be wiped this way.")
    me = os.getpid()
    for entry in Path("/proc").iterdir():
        if entry.name.isdigit() and int(entry.name) not in (1, me):
            try:
                os.kill(int(entry.name), signal.SIGKILL)
            except OSError:
                pass
    # Never touch workspace/outputs: it is the user's Documents\AWC Outputs folder.
    keep = {WORKSPACE, OUTPUTS}
    for folder in (Path("/home/agent"), WORKSPACE, Path("/tmp")):
        if not folder.exists():
            continue
        for item in folder.iterdir():
            if item in keep:
                continue
            if item.is_dir() and not item.is_symlink():
                shutil.rmtree(item, ignore_errors=True)
            else:
                item.unlink(missing_ok=True)
    WORKSPACE.mkdir(parents=True, exist_ok=True)
    return {"fresh": True}