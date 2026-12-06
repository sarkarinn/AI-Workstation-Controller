"""AWC VM function: video and audio.

  media.py clip URL [--start T] [--end T] [--audio-only] [--audio-format mp3] [--name N]
  media.py record-start URL --minutes M [--mode stream|page] [--name N]
  media.py record-status JOB
  media.py record-stop JOB

clip downloads a video (or part of one, or just its sound) from almost any site with
yt-dlp. If yt-dlp does not know the site, Firefox opens the page, starts its player
and finds the stream itself. record captures a live or long stream for a set time
('stream', with sound), or films a web page ('page', picture only), in the background.
Every finished file is checked with ffprobe before it is moved to AWC Outputs.
"""
import argparse
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

from common import JOBS, STAGING, cleanup, deliver, emit, fail, new_job_dir, safe_name

YTDLP = [sys.executable, "-m", "yt_dlp", "--no-playlist", "--no-progress", "--newline",
         "--restrict-filenames", "--no-mtime", "--max-filesize", "4G", "--socket-timeout", "30",
         "--retries", "3"]
VIDEO_FORMAT = "bv*[height<=?1080]+ba/b[height<=?1080]/bv*+ba/b"


def hms(value: str | None) -> str | None:
    if not value:
        return None
    value = value.strip()
    if value.replace(".", "", 1).isdigit():
        secs = float(value)
        return f"{int(secs // 3600):02d}:{int(secs % 3600 // 60):02d}:{secs % 60:06.3f}"
    return value


def run_ytdlp(url: str, job: Path, start=None, end=None, audio_only=False, audio_format="mp3",
              referer=None, timeout=780) -> tuple[list[Path], str]:
    args = YTDLP + ["-o", str(job / "%(title).80B [%(id)s].%(ext)s")]
    if audio_only:
        args += ["-f", "ba/b", "-x", "--audio-format", audio_format]
    else:
        args += ["-f", VIDEO_FORMAT, "--merge-output-format", "mp4"]
    if start or end:
        args += ["--download-sections", f"*{hms(start) or '0'}-{hms(end) or 'inf'}", "--force-keyframes-at-cuts"]
    if referer:
        args += ["--referer", referer]
    args.append(url)
    proc = subprocess.run(args, capture_output=True, text=True, timeout=timeout, cwd=job)
    files = [f for f in job.iterdir() if f.is_file() and not f.name.endswith((".part", ".ytdl", ".json"))]
    log = (proc.stdout[-1500:] + "\n" + proc.stderr[-2500:]).strip()
    return files, log


def cmd_clip(a):
    job = new_job_dir("clip")
    deadline = time.time() + 800
    try:
        files, log = run_ytdlp(a.url, job, a.start, a.end, a.audio_only, a.audio_format)
        source = "yt-dlp"
        if not files:
            # Not a site yt-dlp knows: let Firefox find the stream the page plays.
            from browser import find_media
            candidates = find_media(a.url)
            for media in candidates[:4]:
                if time.time() > deadline - 60:
                    break
                files, log2 = run_ytdlp(media["url"], job, a.start, a.end, a.audio_only, a.audio_format,
                                        referer=a.url, timeout=max(60, int(deadline - time.time())))
                if files:
                    source = "Firefox found the stream: " + media["url"][:200]
                    break
                log += "\n" + log2
            if not files:
                fail("No video or audio could be downloaded from that page.",
                     details=log[-1200:], streams_seen=len(candidates))
        results = []
        for f in files:
            name = a.name or f.stem.rsplit(" [", 1)[0].replace("_", " ")
            results.append(deliver(f, "Videos" if not a.audio_only else "Audio", name + f.suffix))
        ok = [r for r in results if r.get("ok")]
        if not ok:
            fail("The download finished but did not pass the file check.", files=results)
        emit({"ok": True, "source": source, "files": results})
    finally:
        cleanup(job)


# ---------- background recordings ----------

def job_file(job_id: str) -> Path:
    if not job_id.replace("-", "").isalnum():
        fail("Unknown recording.")
    return JOBS / job_id / "job.json"


def save(job: dict):
    path = JOBS / job["id"] / "job.json"
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(job))
    tmp.replace(path)


def cmd_record_start(a):
    if not 1 <= a.minutes <= 240:
        fail("A recording can be 1 to 240 minutes long.")
    job_id = "rec-" + time.strftime("%Y%m%d-%H%M%S") + "-" + os.urandom(2).hex()
    folder = JOBS / job_id
    folder.mkdir(parents=True, exist_ok=True)
    job = {"id": job_id, "url": a.url, "minutes": a.minutes, "mode": a.mode, "name": a.name or "",
           "status": "starting", "started": time.time()}
    save(job)
    log = open(folder / "log.txt", "w")
    subprocess.Popen([sys.executable, __file__, "record-run", job_id], stdout=log, stderr=subprocess.STDOUT,
                     stdin=subprocess.DEVNULL, start_new_session=True, cwd=str(folder), close_fds=True)
    emit({"ok": True, "job": job_id, "status": "recording", "minutes": a.minutes, "mode": a.mode,
          "note": "Recording in the background. Check it with recording_status; it is saved to AWC Outputs\\Recordings when done."})


def cmd_record_run(job_id: str):
    path = job_file(job_id)
    job = json.loads(path.read_text())
    seconds = int(job["minutes"] * 60)
    staging = STAGING / job_id
    staging.mkdir(parents=True, exist_ok=True)
    stop_file = path.parent / "stop"
    job.update(status="recording", pid=os.getpid(), staging=str(staging))
    save(job)
    try:
        if job["mode"] == "page":
            from browser import record_page
            raw = record_page(job["url"], seconds, staging, stop_file)
        else:
            raw = record_stream(job, seconds, staging, stop_file)
        if raw.suffix.lower() in (".ts", ".mkv"):
            mp4 = raw.with_suffix(".mp4")
            subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(raw), "-c", "copy", "-movflags", "+faststart", str(mp4)],
                           capture_output=True, timeout=600)
            if mp4.exists() and mp4.stat().st_size > 0:
                raw.unlink(missing_ok=True)
                raw = mp4
        name = job["name"] or f"Recording {time.strftime('%Y-%m-%d %H%M', time.localtime(job['started']))}"
        result = deliver(raw, "Recordings", name + raw.suffix)
        job.update(status="done" if result.get("ok") else "failed", result=result, finished=time.time())
        if not result.get("ok"):
            job["error"] = result.get("reason")
    except Exception as e:
        job.update(status="failed", error=f"{type(e).__name__}: {str(e)[:300]}", finished=time.time())
    finally:
        cleanup(staging)
    save(job)


def record_stream(job: dict, seconds: int, staging: Path, stop_file: Path) -> Path:
    url = job["url"]
    out = staging / "recording.ts"
    info = subprocess.run(YTDLP + ["-J", url], capture_output=True, text=True, timeout=120)
    if info.returncode == 0:
        meta = json.loads(info.stdout or "{}")
        args = YTDLP + ["-f", "b/bv*+ba", "--hls-use-mpegts", "-o", str(out)]
        if meta.get("is_live"):
            args += ["--downloader", "ffmpeg", "--downloader-args", f"ffmpeg_o:-t {seconds}"]
        else:
            args += ["--download-sections", f"*0-{seconds}"]
        cmd = args + [url]
    else:
        from browser import find_media
        streams = find_media(url)
        if not streams:
            raise RuntimeError("No video or audio stream was found on that page.")
        cmd = ["ffmpeg", "-v", "error", "-y", "-headers", f"Referer: {url}\r\n", "-i", streams[0]["url"],
               "-t", str(seconds), "-c", "copy", "-f", "mpegts", str(out)]
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True,
                            cwd=str(staging), text=True)
    end = time.time() + seconds + 120
    while proc.poll() is None:
        if stop_file.exists() or time.time() > end:
            os.killpg(proc.pid, signal.SIGINT)
            try:
                proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
            break
        time.sleep(1)
    candidates = sorted((f for f in staging.iterdir() if f.is_file() and f.stat().st_size > 0),
                        key=lambda f: f.stat().st_size, reverse=True)
    if not candidates:
        err = proc.stderr.read()[-400:] if proc.stderr else ""
        raise RuntimeError("Nothing was recorded. " + err)
    return candidates[0]


def cmd_record_status(job_id: str):
    path = job_file(job_id)
    if not path.exists():
        fail("There is no recording with that name in this VM (it may have been wiped).")
    job = json.loads(path.read_text())
    if job["status"] == "recording":
        staging = Path(job.get("staging", ""))
        size = sum(f.stat().st_size for f in staging.glob("**/*") if f.is_file()) if staging.exists() else 0
        job["recorded_mb"] = round(size / 1e6, 1)
        job["minutes_elapsed"] = round((time.time() - job["started"]) / 60, 1)
        alive = job.get("pid") and Path(f"/proc/{job['pid']}").exists()
        if not alive:
            job["status"] = "failed"
            job["error"] = "The recorder stopped unexpectedly. " + (path.parent / "log.txt").read_text()[-300:]
            save(job)
    emit({"ok": True, **{k: v for k, v in job.items() if k not in ("pid", "staging")}})


def cmd_record_stop(job_id: str):
    path = job_file(job_id)
    if not path.exists():
        fail("There is no recording with that name in this VM.")
    (path.parent / "stop").touch()
    for _ in range(90):
        job = json.loads(path.read_text())
        if job["status"] in ("done", "failed"):
            break
        time.sleep(1)
    cmd_record_status(job_id)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("command", choices=["clip", "record-start", "record-run", "record-status", "record-stop"])
    ap.add_argument("target")
    ap.add_argument("--start")
    ap.add_argument("--end")
    ap.add_argument("--audio-only", action="store_true")
    ap.add_argument("--audio-format", default="mp3", choices=["mp3", "m4a", "wav", "flac", "opus"])
    ap.add_argument("--name")
    ap.add_argument("--minutes", type=int, default=60)
    ap.add_argument("--mode", default="stream", choices=["stream", "page"])
    a = ap.parse_args()
    if a.name:
        a.name = safe_name(a.name)
    try:
        if a.command == "clip":
            a.url = a.target
            cmd_clip(a)
        elif a.command == "record-start":
            a.url = a.target
            cmd_record_start(a)
        elif a.command == "record-run":
            cmd_record_run(a.target)
        elif a.command == "record-status":
            cmd_record_status(a.target)
        else:
            cmd_record_stop(a.target)
    except SystemExit:
        raise
    except subprocess.TimeoutExpired:
        fail("It took too long and was stopped. Try a shorter clip.")
    except Exception as e:
        fail(f"{type(e).__name__}: {str(e)[:300]}")
