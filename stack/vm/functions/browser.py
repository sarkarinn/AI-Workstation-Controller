"""AWC VM function: Firefox with mandatory ad-blocking, read through its accessibility tree.

  browser.py read    URL [--screenshot]   read a page as the accessibility tree (headings, links, text)
  browser.py inspect URL                  open an untrusted site and report what it does
  browser.py media   URL                  list the video and audio streams a page plays
  browser.py browse  URL --steps JSON     open a page, then click, type, press keys and scroll, and read the result

Firefox runs headless with reduced motion, no autoplay, no notifications, no location,
no WebRTC and no downloads. Ads and trackers are blocked at the network level with the
EasyList, EasyPrivacy and uBlock filter lists; the blocker cannot be switched off for
'read'. 'inspect' does not block, so it can report everything the site tries to load.
"""
import argparse
import json
import re
import time
from pathlib import Path
from urllib.parse import urlparse

from common import cleanup, deliver, emit, fail, ad_engine, lists_date, new_job_dir, safe_name

FIREFOX_PREFS = {
    "media.autoplay.default": 5,              # block all autoplay
    "media.autoplay.blocking_policy": 2,
    "ui.prefersReducedMotion": 1,
    "dom.webnotifications.enabled": False,
    "dom.push.enabled": False,
    "geo.enabled": False,
    "media.peerconnection.enabled": False,    # no WebRTC, so no address leaks
    "browser.download.enabled": False,
    "privacy.globalprivacycontrol.enabled": True,
    "network.cookie.cookieBehavior": 5,       # partition third-party cookies
    "datareporting.healthreport.uploadEnabled": False,
    "toolkit.telemetry.enabled": False,
    "browser.safebrowsing.malware.enabled": False,
    "font.minimum-size.x-western": 12,
}
UA_NOTE = "AWC VM Firefox (headless, ad-blocking on)"
REQUEST_TYPES = {"xhr": "xmlhttprequest", "fetch": "xmlhttprequest", "eventsource": "xmlhttprequest",
                 "websocket": "websocket", "document": "subdocument", "stylesheet": "stylesheet",
                 "image": "image", "media": "media", "font": "font", "script": "script",
                 "texttrack": "media", "manifest": "other", "ping": "ping"}


def host(url: str) -> str:
    return (urlparse(url).hostname or "").lower()


def site(hostname: str) -> str:
    parts = hostname.split(".")
    return ".".join(parts[-3:]) if len(parts) > 2 and len(parts[-2]) <= 3 else ".".join(parts[-2:])


def check_url(url: str) -> str:
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        fail("Only http and https web addresses can be opened.")
    return url


UBLOCK_XPI = Path("/opt/awc/firefox/ublock_origin.xpi")
UBLOCK_ID = "uBlock0@raymondhill.net"


def open_browser(p, record_dir: Path | None = None, size=(1366, 900), plain=False):
    """Firefox with uBlock Origin, in a fresh throwaway profile. Playwright's Firefox ignores
    enterprise policies, so the add-on is put straight into the profile's extensions folder.
    plain=True leaves it out, so 'inspect' sees everything a site really tries to load.
    Returns (closer, context); both are the same persistent context."""
    import atexit, shutil, tempfile
    profile = Path(tempfile.mkdtemp(prefix="awc-firefox-"))
    atexit.register(shutil.rmtree, profile, True)
    prefs = dict(FIREFOX_PREFS)
    if not plain and UBLOCK_XPI.exists():
        (profile / "extensions").mkdir()
        shutil.copy(UBLOCK_XPI, profile / "extensions" / f"{UBLOCK_ID}.xpi")
        prefs.update({"extensions.autoDisableScopes": 0, "extensions.enabledScopes": 15})
    options = dict(accept_downloads=False, reduced_motion="reduce", service_workers="block",
                   viewport={"width": size[0], "height": size[1]}, locale="en-GB", java_script_enabled=True)
    if record_dir:
        options.update(record_video_dir=str(record_dir), record_video_size={"width": size[0], "height": size[1]})
    context = p.firefox.launch_persistent_context(str(profile), headless=True, firefox_user_prefs=prefs, **options)
    return context, context


def add_blocker(context, engine, counter: dict):
    """Mandatory ad-blocking: every request is checked against the filter lists."""
    def handle(route, request):
        if request.resource_type == "document" and request.is_navigation_request() and request.frame.parent_frame is None:
            return route.continue_()
        frame_url = request.frame.url if request.frame else ""
        kind = REQUEST_TYPES.get(request.resource_type, "other")
        try:
            result = engine.check_network_urls(request.url, frame_url or request.url, kind)
            blocked = result.matched and not result.exception
        except Exception:
            blocked = False
        if blocked:
            counter["blocked"] = counter.get("blocked", 0) + 1
            counter.setdefault("domains", set()).add(host(request.url))
            return route.abort("blockedbyclient")
        return route.continue_()
    context.route("**/*", handle)


def hide_ads(page, engine):
    try:
        res = engine.url_cosmetic_resources(page.url)
        selectors = list(res.hide_selectors)[:2000]
        if selectors:
            page.add_style_tag(content=",".join(selectors) + "{display:none !important}")
    except Exception:
        pass


def settle(page, seconds=2.5):
    try:
        page.wait_for_load_state("networkidle", timeout=int(seconds * 4000))
    except Exception:
        pass
    page.wait_for_timeout(int(seconds * 1000))


def cmd_read(url: str, screenshot: bool):
    from playwright.sync_api import sync_playwright
    engine = ad_engine()
    counter = {}
    with sync_playwright() as p:
        browser, context = open_browser(p)
        add_blocker(context, engine, counter)
        page = context.new_page()
        page.on("dialog", lambda d: d.dismiss())
        try:
            response = page.goto(url, wait_until="domcontentloaded", timeout=45000)
        except Exception as e:
            browser.close()
            fail(f"The page did not load: {str(e).splitlines()[0][:200]}")
        settle(page)
        hide_ads(page, engine)
        try:
            tree = page.locator("body").aria_snapshot(timeout=15000)
        except Exception:
            tree = page.inner_text("body")[:20000]
        result = {"ok": True, "url": page.url, "status": response.status if response else None,
                  "title": page.title(), "ads_and_trackers_blocked": counter.get("blocked", 0),
                  "filter_lists_date": lists_date()}
        if len(tree) > 16000:
            tree = tree[:16000] + "\n... [page continues; ask for a specific part or follow a link]"
        result["accessibility_tree"] = tree
        if screenshot:
            job = new_job_dir("page")
            shot = job / f"{safe_name(page.title() or host(page.url), 'page')}.png"
            page.screenshot(path=str(shot), full_page=False)
            result["screenshot"] = deliver(shot, "Screenshots")
            cleanup(job)
        browser.close()
    emit(result)


def page_tree(page, limit=16000):
    try:
        tree = page.locator("body").aria_snapshot(timeout=15000)
    except Exception:
        tree = page.inner_text("body")[:20000]
    if len(tree) > limit:
        tree = tree[:limit] + "\n... [page continues; scroll, or follow a link]"
    return tree


def find_target(page, name: str, kinds=("link", "button", "tab", "menuitem", "checkbox", "radio", "option")):
    """What a person would call it: a link or button by its words, else any visible text."""
    for kind in kinds:
        loc = page.get_by_role(kind, name=name)
        if loc.count():
            return loc.first
    loc = page.get_by_text(name)
    return loc.first if loc.count() else None


def find_field(page, name: str):
    if name:
        for loc in (page.get_by_label(name), page.get_by_placeholder(name),
                    page.get_by_role("searchbox", name=name), page.get_by_role("textbox", name=name),
                    page.get_by_role("combobox", name=name)):
            if loc.count():
                return loc.first
    for kind in ("searchbox", "textbox", "combobox"):
        loc = page.get_by_role(kind)
        if loc.count():
            return loc.first
    return None


def cmd_browse(url: str, steps: list, screenshot: bool):
    """Several steps on one page, the way a person uses a site: click 'Next', type into 'Search',
    press Enter. Each step is one of {"click": words}, {"type": text, "into": field words},
    {"press": key}, {"scroll": "down"|"up"}, {"wait": seconds}. Ad-blocking stays on throughout."""
    from playwright.sync_api import sync_playwright
    engine = ad_engine()
    counter = {}
    done = []
    with sync_playwright() as p:
        browser, context = open_browser(p)
        add_blocker(context, engine, counter)
        page = context.new_page()
        page.on("dialog", lambda d: d.dismiss())
        try:
            page.goto(url, wait_until="domcontentloaded", timeout=45000)
        except Exception as e:
            browser.close()
            fail(f"The page did not load: {str(e).splitlines()[0][:200]}")
        settle(page)
        hide_ads(page, engine)
        for i, step in enumerate(steps[:10], 1):
            if not isinstance(step, dict):
                done.append(f"{i}. skipped: not a step"); continue
            try:
                if "click" in step:
                    target = find_target(page, str(step["click"]))
                    if not target:
                        done.append(f"{i}. could not find '{step['click']}' to click; stopped here"); break
                    target.click(timeout=10000)
                    done.append(f"{i}. clicked '{step['click']}'")
                elif "type" in step:
                    field = find_field(page, str(step.get("into") or ""))
                    if not field:
                        done.append(f"{i}. found no box to type into; stopped here"); break
                    field.fill(str(step["type"])[:500], timeout=10000)
                    done.append(f"{i}. typed into {step.get('into') or 'the first box'}")
                elif "press" in step:
                    page.keyboard.press(str(step["press"])[:30])
                    done.append(f"{i}. pressed {step['press']}")
                elif "scroll" in step:
                    page.mouse.wheel(0, -900 if str(step["scroll"]).lower() == "up" else 900)
                    done.append(f"{i}. scrolled {step['scroll']}")
                elif "wait" in step:
                    page.wait_for_timeout(int(min(float(step["wait"]), 15) * 1000))
                    done.append(f"{i}. waited {step['wait']} s")
                else:
                    done.append(f"{i}. skipped: unknown step {list(step)[:1]}")
                    continue
                settle(page, 1.5)
                if host(page.url):
                    check_url(page.url)
                hide_ads(page, engine)
            except Exception as e:
                done.append(f"{i}. failed: {str(e).splitlines()[0][:160]}; stopped here")
                break
        result = {"ok": True, "url": page.url, "title": page.title(), "steps": done,
                  "ads_and_trackers_blocked": counter.get("blocked", 0), "accessibility_tree": page_tree(page)}
        if screenshot:
            job = new_job_dir("page")
            shot = job / f"{safe_name(page.title() or host(page.url), 'page')}.png"
            page.screenshot(path=str(shot), full_page=False)
            result["screenshot"] = deliver(shot, "Screenshots")
            cleanup(job)
        browser.close()
    emit(result)


SUSPICIOUS_JS = r"\beval\(|\batob\(|unescape\(|String\.fromCharCode|document\.write\(|\\x[0-9a-f]{2}\\x[0-9a-f]{2}"
PAGE_FACTS = """() => {
  const forms = [...document.forms].map(f => ({action: f.action || location.href, method: (f.method||'get').toLowerCase(),
      password: !!f.querySelector('input[type=password]'), fields: f.querySelectorAll('input,select,textarea').length}));
  const loosePassword = !!document.querySelector('input[type=password]');
  const frames = [...document.querySelectorAll('iframe')].map(f => { const r = f.getBoundingClientRect();
      return {src: f.src || '(inline)', hidden: r.width < 3 || r.height < 3 || getComputedStyle(f).visibility === 'hidden' || getComputedStyle(f).display === 'none'}; });
  const scripts = [...document.scripts];
  const inline = scripts.filter(s => !s.src).map(s => s.textContent || '');
  const refresh = document.querySelector('meta[http-equiv=refresh i]');
  const links = [...document.links].map(a => a.href).filter(h => h.startsWith('http'));
  return {forms, loosePassword, frames, externalScripts: scripts.filter(s => s.src).length,
          inlineScripts: inline.length, inlineScriptChars: inline.reduce((n, s) => n + s.length, 0),
          inlineSample: inline.join('\\n').slice(0, 400000), metaRefresh: refresh ? refresh.content : null,
          links: links.slice(0, 400), text: (document.body ? document.body.innerText : '').slice(0, 1500),
          lang: document.documentElement.lang || null};
}"""


def cmd_inspect(url: str):
    from playwright.sync_api import sync_playwright
    labeller = ad_engine()
    malware = ad_engine(only_malware=True)
    requests, failed, downloads, popups, dialogs, console_errors = [], [], [], [], [], 0
    started = time.time()
    with sync_playwright() as p:
        browser, context = open_browser(p, plain=True)
        page = context.new_page()
        context.on("page", lambda pg: popups.append(pg.url or "(blank)"))

        def on_request(r):
            requests.append({"url": r.url, "type": r.resource_type, "host": host(r.url),
                             "frame": r.frame.url if r.frame else ""})
        page.on("request", on_request)
        page.on("requestfailed", lambda r: failed.append(host(r.url)))
        page.on("download", lambda d: downloads.append({"url": d.url, "file": d.suggested_filename}))
        page.on("dialog", lambda d: (dialogs.append(f"{d.type}: {d.message[:150]}"), d.dismiss()))

        def on_console(m):
            nonlocal console_errors
            if m.type == "error":
                console_errors += 1
        page.on("console", on_console)
        error = None
        response = None
        for attempt in (1, 2):
            try:
                response = page.goto(url, wait_until="domcontentloaded", timeout=45000)
                error = None
                break
            except Exception as e:
                error = str(e).splitlines()[0][:300]
                settle(page, 2)
                if page.url not in ("about:blank", ""):
                    # The site sent the browser somewhere else while loading (a script
                    # redirect): that is behaviour to report, not a failure to load.
                    error = None
                    break
        settle(page, 4)
        facts = {}
        try:
            facts = page.evaluate(PAGE_FACTS)
        except Exception:
            pass
        chain = []
        if response:
            r = response.request
            while r:
                chain.insert(0, r.url)
                r = r.redirected_from
        if page.url not in ("about:blank", "") and (not chain or chain[-1] != page.url):
            chain = (chain or [url]) + [page.url]
        security = None
        if response:
            try:
                security = response.security_details()
            except Exception:
                security = None
        status = response.status if response else None
        final_url = page.url
        title = ""
        try:
            title = page.title()
        except Exception:
            pass
        job = new_job_dir("inspect")
        shot = job / "screenshot.png"
        try:
            page.screenshot(path=str(shot))
        except Exception:
            shot = None
        browser.close()

    start_host = host(url)
    final_host = host(final_url)
    first_party = site(final_host) if final_host else site(start_host)
    hosts = {}
    ads = 0
    bad_hosts = set()
    for r in requests:
        h = r["host"]
        if not h:
            continue
        hosts[h] = hosts.get(h, 0) + 1
        kind = REQUEST_TYPES.get(r["type"], "other") if r["type"] != "document" else "document"
        try:
            if labeller.check_network_urls(r["url"], r["frame"] or url, kind).matched:
                ads += 1
            if malware.check_network_urls(r["url"], r["frame"] or url, kind).matched:
                bad_hosts.add(h)
        except Exception:
            pass
    third_party = sorted(h for h in hosts if site(h) != first_party)
    suspicious_js = len(re.findall(SUSPICIOUS_JS, facts.get("inlineSample", ""), flags=re.I))

    high, medium, info = [], [], []
    if error:
        medium.append(f"The page did not load normally: {error}")
    if bad_hosts:
        high.append("It contacted addresses on the URLhaus known-malware list: " + ", ".join(sorted(bad_hosts)))
    if downloads:
        high.append("It tried to download a file by itself (blocked): " + ", ".join(d["file"] for d in downloads))
    for f in facts.get("forms", []):
        if f["password"]:
            target = host(f["action"])
            if target and site(target) != first_party:
                high.append(f"It has a password form that sends what you type to a different site ({target}). This is a common phishing sign.")
            elif final_url.startswith("http:"):
                high.append("It asks for a password over an unencrypted (http) connection.")
            else:
                info.append("It has a password or sign-in form. Only use it if you trust this exact address: " + final_host)
    if len(chain) > 3:
        medium.append(f"It redirected {len(chain) - 1} times before showing a page.")
    if chain and site(host(chain[0])) != site(host(chain[-1])):
        medium.append(f"It sent you to a different site: {host(chain[0])} -> {host(chain[-1])}.")
    if final_url.startswith("http:"):
        medium.append("The connection is not encrypted (http, not https).")
    if popups:
        medium.append(f"It opened {len(popups)} pop-up window(s): " + ", ".join(host(u) for u in popups[:5]))
    if dialogs:
        medium.append(f"It showed {len(dialogs)} pop-up message(s): " + "; ".join(dialogs[:3]))
    hidden_frames = [fr for fr in facts.get("frames", []) if fr["hidden"]]
    if hidden_frames:
        medium.append(f"It has {len(hidden_frames)} hidden frame(s), which can be used to load things you cannot see.")
    if suspicious_js >= 5:
        medium.append(f"Its scripts use code-hiding tricks {suspicious_js} times (eval, atob, character codes). Some sites do this legitimately; scam sites often do.")
    if facts.get("metaRefresh"):
        medium.append("It reloads or forwards itself automatically (meta refresh).")
    info.append(f"It loaded {len(requests)} items from {len(hosts)} addresses; {len(third_party)} belong to other companies; {ads} were ads or trackers.")
    if security:
        valid_to = security.get("validTo")
        issuer = security.get("issuer")
        expiry = time.strftime("%d %B %Y", time.gmtime(valid_to)) if valid_to else "unknown"
        info.append(f"Certificate issued by {issuer}, valid until {expiry} ({security.get('protocol')}).")
        if valid_to and valid_to - time.time() < 0:
            high.append("Its security certificate has expired.")

    verdict = ("Looks risky. Do not enter details or download anything from it." if high else
               "Some warning signs. Be careful with it." if medium else
               "No obvious problems found. That is not proof it is safe.")
    stamp = time.strftime("%Y-%m-%d %H%M")
    folder = f"Site reports/{safe_name(final_host or start_host, 'site')} {stamp}"
    lines = [f"# Site report: {final_host or start_host}", "",
             f"Checked {time.strftime('%d %B %Y at %H:%M UTC', time.gmtime())} in the AWC Non-Persistent VM, which was wiped afterwards.", "",
             f"**Verdict: {verdict}**", "",
             f"- Address you gave: {url}", f"- Where it ended up: {final_url}", f"- Page title: {title or '(none)'}",
             f"- HTTP status: {status}", ""]
    for heading, items in (("Serious warning signs", high), ("Warning signs", medium), ("Facts", info)):
        if items:
            lines += [f"## {heading}", ""] + [f"- {i}" for i in items] + [""]
    if chain:
        lines += ["## Redirects", ""] + [f"{n + 1}. {u}" for n, u in enumerate(chain)] + [""]
    lines += ["## Other companies it contacted", ""] + [f"- {h} ({hosts[h]})" for h in third_party[:60]] + [""]
    if facts.get("text"):
        lines += ["## Start of the visible text", "", "```", facts["text"][:1200], "```", ""]
    lines += ["## How this was checked", "",
              "Firefox opened the address once, headless, in a VM that has no access to your files and was wiped afterwards. "
              "Downloads, notifications, location and WebRTC were blocked. Requests were compared with EasyList, EasyPrivacy, "
              f"the uBlock filters and the URLhaus malware list (lists from {lists_date()}). "
              "A site can behave differently for different visitors, so a clean report is not a guarantee."]
    report_file = job / "report.md"
    report_file.write_text("\n".join(lines), encoding="utf-8")
    delivered = [deliver(report_file, folder, "report.md")]
    if shot and shot.exists():
        delivered.append(deliver(shot, folder, "screenshot.png"))
    cleanup(job)
    emit({"ok": True, "verdict": verdict, "serious": high, "warnings": medium, "facts": info,
          "final_url": final_url, "title": title, "redirects": chain, "third_party_hosts": third_party[:30],
          "files": delivered, "seconds": round(time.time() - started)})


MEDIA_PATTERN = re.compile(r"\.(m3u8|mpd|mp4|webm|m4a|mp3|ogg|mov|m4v|ts)(\?|$)", re.I)


def find_media(url: str, wait_seconds: float = 8) -> list[dict]:
    """Open a page with ad-blocking on, start its players, and list the media it streams."""
    from playwright.sync_api import sync_playwright
    engine = ad_engine()
    found, seen = [], set()
    with sync_playwright() as p:
        browser, context = open_browser(p)
        add_blocker(context, engine, {})
        page = context.new_page()
        page.on("dialog", lambda d: d.dismiss())

        def on_response(resp):
            ctype = (resp.headers.get("content-type") or "").lower()
            u = resp.url
            if u in seen:
                return
            if ctype.startswith(("video/", "audio/")) or "mpegurl" in ctype or "dash+xml" in ctype or MEDIA_PATTERN.search(u):
                if re.search(r"\.(ts|m4s)(\?|$)", u, re.I):
                    return   # a fragment of a playlist, not a stream of its own
                seen.add(u)
                found.append({"url": u, "type": ctype or "unknown"})
        page.on("response", on_response)
        page.goto(url, wait_until="domcontentloaded", timeout=45000)
        settle(page, 2)
        try:
            page.evaluate("() => document.querySelectorAll('video,audio').forEach(m => { m.muted = true; m.play().catch(() => {}); })")
        except Exception:
            pass
        page.wait_for_timeout(int(wait_seconds * 1000))
        try:
            for src in page.evaluate("() => [...document.querySelectorAll('video,audio,source')].map(e => e.currentSrc || e.src).filter(s => s && s.startsWith('http'))"):
                if src not in seen:
                    seen.add(src)
                    found.append({"url": src, "type": "element"})
        except Exception:
            pass
        browser.close()
    # Playlists first: they hold the whole stream.
    found.sort(key=lambda m: 0 if ("mpegurl" in m["type"] or ".m3u8" in m["url"]) else 1 if ".mpd" in m["url"] else 2)
    return found


def record_page(url: str, seconds: int, out_dir: Path, stop_file: Path) -> Path:
    """Record what a page shows (video only: headless Firefox has no sound output)."""
    from playwright.sync_api import sync_playwright
    engine = ad_engine()
    with sync_playwright() as p:
        browser, context = open_browser(p, record_dir=out_dir, size=(1280, 720))
        add_blocker(context, engine, {})
        page = context.new_page()
        page.on("dialog", lambda d: d.dismiss())
        page.goto(url, wait_until="domcontentloaded", timeout=45000)
        settle(page, 2)
        hide_ads(page, engine)
        end = time.time() + seconds
        while time.time() < end and not stop_file.exists():
            page.wait_for_timeout(1000)
        video = page.video
        context.close()
        path = Path(video.path()) if video else None
        browser.close()
    # The profile's own first blank tab is recorded too; only the page's video is kept.
    for other in out_dir.glob("*.webm"):
        if path and other != path:
            other.unlink(missing_ok=True)
    if not path or not path.exists():
        raise RuntimeError("Firefox did not produce a recording.")
    return path


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("command", choices=["read", "inspect", "media", "browse"])
    ap.add_argument("url")
    ap.add_argument("--screenshot", action="store_true")
    ap.add_argument("--steps", default="[]")
    a = ap.parse_args()
    target = check_url(a.url)
    try:
        if a.command == "read":
            cmd_read(target, a.screenshot)
        elif a.command == "browse":
            try:
                steps = json.loads(a.steps)
            except ValueError:
                fail("The steps were not valid JSON.")
            cmd_browse(target, steps if isinstance(steps, list) else [], a.screenshot)
        elif a.command == "inspect":
            cmd_inspect(target)
        else:
            emit({"ok": True, "media": find_media(target)})
    except SystemExit:
        raise
    except Exception as e:
        fail(f"{type(e).__name__}: {str(e).splitlines()[0][:300] if str(e) else ''}")
