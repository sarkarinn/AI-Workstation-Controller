"""Shared helpers for the AWC VM functions.

Every function prints one JSON object as its last line of output, so the tool server can
read the result. Finished files are checked before they are handed to the user: they
are first written to a staging folder, then checked (real file type, media streams,
no programs or scripts), and only then moved into the AWC Outputs folder.
"""
import hashlib
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

WORKSPACE = Path("/home/agent/workspace")
OUTPUTS = WORKSPACE / "outputs"
STAGING = OUTPUTS / ".incoming"          # on the Windows disk, so big videos fit
JOBS = WORKSPACE / "jobs"
FILTERS = Path("/opt/awc/filters")

# Never hand these to Windows: programs, scripts and shortcuts.
BLOCKED_EXTENSIONS = {
    ".exe", ".dll", ".com", ".scr", ".pif", ".msi", ".msp", ".bat", ".cmd", ".ps1", ".psm1",
    ".vbs", ".vbe", ".js", ".jse", ".wsf", ".wsh", ".hta", ".lnk", ".url", ".reg", ".jar",
    ".cpl", ".inf", ".sys", ".appx", ".msix", ".iso", ".img", ".vhd", ".vhdx", ".sh", ".elf",
}
BLOCKED_TYPES = ("application/x-dosexec", "application/x-msdownload", "application/x-executable",
                 "application/x-sharedlib", "application/x-pie-executable", "application/x-msi",
                 "application/x-ms-shortcut", "application/x-iso9660-image")


def emit(result: dict, code: int = 0):
    print(json.dumps(result, ensure_ascii=False))
    sys.exit(code)


def fail(message: str, **extra):
    emit({"ok": False, "error": message, **extra}, 1)


def safe_name(name: str, default: str = "file") -> str:
    name = re.sub(r"[^\w\s().,'&+-]", "_", name, flags=re.UNICODE).strip(" ._")
    name = re.sub(r"\s+", " ", name)
    return (name or default)[:100]


def new_job_dir(kind: str) -> Path:
    job = f"{kind}-{time.strftime('%Y%m%d-%H%M%S')}-{hashlib.sha1(str(time.time_ns()).encode()).hexdigest()[:6]}"
    path = STAGING / job
    path.mkdir(parents=True, exist_ok=True)
    return path


def mime_type(path: Path) -> str:
    out = subprocess.run(["file", "--brief", "--mime-type", str(path)], capture_output=True, text=True)
    return out.stdout.strip()


def probe_media(path: Path) -> dict | None:
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                          "format=duration,format_name:stream=codec_type,codec_name,width,height",
                          "-of", "json", str(path)], capture_output=True, text=True)
    if out.returncode != 0:
        return None
    data = json.loads(out.stdout or "{}")
    streams = data.get("streams") or []
    if not streams:
        return None
    fmt = data.get("format") or {}
    return {
        "duration_seconds": round(float(fmt.get("duration") or 0), 1),
        "container": fmt.get("format_name"),
        "streams": [{k: v for k, v in s.items() if v is not None} for s in streams],
    }


def check_file(path: Path) -> dict:
    """Check a file before it goes to Windows. Returns a report; 'ok' is False if refused."""
    report = {"name": path.name, "bytes": path.stat().st_size}
    mime = mime_type(path)
    report["type"] = mime
    if path.suffix.lower() in BLOCKED_EXTENSIONS or mime.startswith(BLOCKED_TYPES):
        report.update(ok=False, reason="Programs, scripts and shortcuts are never handed to Windows.")
        return report
    if report["bytes"] == 0:
        report.update(ok=False, reason="The file is empty.")
        return report
    if mime.startswith(("video/", "audio/")) or path.suffix.lower() in {".mkv", ".ts", ".webm", ".m4a", ".opus"}:
        media = probe_media(path)
        if not media:
            report.update(ok=False, reason="It is not a playable audio or video file.")
            return report
        report["media"] = media
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
    report["sha256"] = digest.hexdigest()
    report["ok"] = True
    return report


def deliver(path: Path, folder: str = "", name: str | None = None) -> dict:
    """Check a staged file and move it into AWC Outputs (optionally a subfolder)."""
    report = check_file(path)
    if not report["ok"]:
        path.unlink(missing_ok=True)
        return report
    target_dir = OUTPUTS.joinpath(*[safe_name(part) for part in folder.split("/") if part]) if folder else OUTPUTS
    target_dir.mkdir(parents=True, exist_ok=True)
    stem = safe_name(Path(name).stem if name else path.stem)
    suffix = path.suffix.lower()
    target = target_dir / f"{stem}{suffix}"
    n = 2
    while target.exists():
        target = target_dir / f"{stem} ({n}){suffix}"
        n += 1
    shutil.move(str(path), target)
    rel = target.relative_to(OUTPUTS)
    report["name"] = target.name
    report["windows_path"] = "Documents\\AWC Outputs\\" + str(rel).replace("/", "\\")
    report["vm_path"] = "outputs/" + str(rel)
    return report


def cleanup(job_dir: Path):
    shutil.rmtree(job_dir, ignore_errors=True)


def ad_engine(include_malware: bool = False, only_malware: bool = False):
    """Ad and tracker blocking with the same filter lists uBlock Origin uses."""
    import adblock
    lists = ["urlhaus.txt"] if only_malware else ["easylist.txt", "easyprivacy.txt", "ublock-filters.txt"]
    if include_malware and not only_malware:
        lists.append("urlhaus.txt")
    rules = adblock.FilterSet(debug=False)
    loaded = 0
    for name in lists:
        f = FILTERS / name
        if f.exists():
            rules.add_filter_list(f.read_text(encoding="utf-8", errors="ignore"))
            loaded += 1
    if not loaded:
        raise RuntimeError("The ad-blocking filter lists are missing from this VM image.")
    return adblock.Engine(filter_set=rules, optimize=True)


def lists_date() -> str:
    f = FILTERS / "fetched.txt"
    return f.read_text().split()[-1] if f.exists() else "unknown"
