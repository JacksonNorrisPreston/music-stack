"""Dashboard server: static page + inbox upload/status API + service health.

Serves dashboard/index.html and dashboard/setup.html, accepts music drops
(POST /api/upload) into the inbox folder that inbox-import.timer watches,
reports what is pending (GET /api/status), probes the other stack services
(GET /api/health), and feeds the first-run setup/help page (GET /api/setup,
GET /api/config). Runs inside the `dashboard` container; /inbox,
/needs-attention and /hostdata are bind mounts from DATA_ROOT.
"""
import json
import os
import re
import sqlite3
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

from flask import Flask, abort, jsonify, request, send_from_directory

INBOX = os.environ.get("INBOX_DIR", "/inbox")
NEEDS = os.environ.get("NEEDS_DIR", "/needs-attention")
STATIC = os.environ.get("STATIC_DIR", "/srv/dashboard")
HOSTDATA = os.environ.get("HOSTDATA_DIR", "/hostdata")

# Service URLs (compose service names on the shared network) and the slskd
# API key needed to read its server state.
SLSKD_URL = os.environ.get("SLSKD_URL", "http://slskd:5030")
SLSKD_API_KEY = os.environ.get("SLSKD_API_KEY", "")
SOULBEET_URL = os.environ.get("SOULBEET_URL", "http://soulbeet:9765")
NAVIDROME_URL = os.environ.get("NAVIDROME_URL", "http://navidrome:4533")

# Public (host-exposed) ports, passed through from .env by docker-compose.yml
# so overriding a port there keeps the dashboard/setup links correct.
PUBLIC_PORTS = {
    "dashboard": int(os.environ.get("DASHBOARD_PORT", "8080")),
    "navidrome": int(os.environ.get("NAVIDROME_PORT", "4533")),
    "soulbeet": int(os.environ.get("SOULBEET_PORT", "9765")),
    "slskd": int(os.environ.get("SLSKD_PORT", "5030")),
    "slskd_peer": int(os.environ.get("SLSKD_PEER_PORT", "50300")),
}
# Host-side storage root, shown in the help text (display only).
DATA_ROOT_SHOWN = os.environ.get("DATA_ROOT", "~/music-stack")

# Setup page values. Only the slskd web login/API key and the Soulseek
# username are passed in; the Soulseek password never leaves .env.
SLSKD_WEB_USER = os.environ.get("SLSKD_WEB_USER", "slskd")
SLSKD_WEB_PASS = os.environ.get("SLSKD_WEB_PASS", "")
SOULSEEK_USER = os.environ.get("SOULSEEK_USER", "")
SOULSEEK_PASS_SET = bool(os.environ.get("SOULSEEK_PASS_SET", ""))
# The dashboard has no login, so revealing .env secrets on the setup page can
# be switched off with SETUP_SHOW_SECRETS=0 in .env.
SHOW_SECRETS = os.environ.get("SETUP_SHOW_SECRETS", "1").strip().lower() not in (
    "0", "false", "no", "off",
)

CHECK_TIMEOUT = 2.5      # seconds per probe
CHECK_CACHE_SECS = 5     # don't re-probe more often than this
WATCHER_FRESH_SECS = 120  # lock touched within this => timer alive
WATCHER_STALE_SECS = 600  # older than this => timer presumed dead
CD_STALE_SECS = 180       # cd-rip.status untouched within this => timer dead

app = Flask(__name__)
# Album zips can be large; stream uploads straight to disk.
app.config["MAX_CONTENT_LENGTH"] = 4 * 1024 ** 3


def safe_name(name: str) -> str:
    """Strip path components and anything exotic; keep it boring."""
    name = os.path.basename(name or "")
    name = re.sub(r"[^\w.\- ]", "_", name).strip(" .") or "upload"
    return name[:200]


def unique_path(path: str) -> str:
    if not os.path.exists(path):
        return path
    base, ext = os.path.splitext(path)
    i = 1
    while os.path.exists(f"{base}-{i}{ext}"):
        i += 1
    return f"{base}-{i}{ext}"


def listing(directory: str) -> list[dict]:
    try:
        entries = list(os.scandir(directory))
    except FileNotFoundError:
        return []
    out = []
    for e in entries:
        if e.name.startswith(".") or e.name.endswith(".partial"):
            continue
        try:
            if e.is_dir(follow_symlinks=False):
                size = sum(
                    f.stat(follow_symlinks=False).st_size
                    for f in os.scandir(e.path)
                    if f.is_file(follow_symlinks=False)
                )
                is_dir = True
            else:
                size = e.stat(follow_symlinks=False).st_size
                is_dir = False
            mtime = int(e.stat(follow_symlinks=False).st_mtime)
        except OSError:
            continue
        out.append({"name": e.name, "dir": is_dir, "size": size, "mtime": mtime})
    out.sort(key=lambda x: x["mtime"], reverse=True)
    return out


@app.get("/")
def index():
    return send_from_directory(STATIC, "index.html")


@app.get("/setup")
def setup_page():
    return send_from_directory(STATIC, "setup.html")


@app.get("/api/config")
def config():
    """Link targets and display values for the dashboard and setup pages."""
    return jsonify({
        "ports": PUBLIC_PORTS,
        "data_root": DATA_ROOT_SHOWN,
        "slskd_internal_url": SLSKD_URL,
        "show_secrets": SHOW_SECRETS,
    })


@app.get("/api/status")
def status():
    return jsonify({
        "inbox": listing(INBOX),
        "needs_attention": listing(NEEDS),
        "server_time": int(time.time()),
    })


# ---- service health probes -------------------------------------------

def http_get(url: str, headers: dict | None = None, timeout: float = CHECK_TIMEOUT,
             limit: int = 4096):
    """GET url; return (status, body[:limit]). Any HTTP response (even 4xx/5xx)
    means the server is alive; network failure returns (None, b"")."""
    req = urllib.request.Request(url, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read(limit)
    except urllib.error.HTTPError as e:
        return e.code, b""
    except Exception:
        return None, b""


def check_http_up(url: str) -> dict:
    status, _ = http_get(url + "/")
    if status is None:
        return {"status": "down", "detail": "no response"}
    return {"status": "ok", "detail": "up"}


def check_slskd() -> dict:
    """slskd up, and is it connected + logged in to Soulseek?"""
    status, body = http_get(SLSKD_URL + "/api/v0/server", {"X-API-Key": SLSKD_API_KEY})
    if status is None:
        return {"status": "down", "detail": "no response"}
    if status == 401:
        return {"status": "warn", "detail": "up, but API key rejected"}
    if status != 200:
        return {"status": "warn", "detail": f"up, HTTP {status}"}
    try:
        info = json.loads(body)
    except (ValueError, TypeError):
        return {"status": "warn", "detail": "up, unexpected response"}
    state = info.get("state", "?")
    if info.get("isConnected") and info.get("isLoggedIn"):
        return {"status": "ok", "detail": state}
    return {"status": "warn", "detail": state}


def check_inbox_watcher() -> dict:
    """inbox-import.timer touches $DATA_ROOT/data/.inbox-import.lock on every
    scan (every ~30s), so its mtime is a heartbeat for the whole pipeline."""
    lock = os.path.join(HOSTDATA, ".inbox-import.lock")
    try:
        age = time.time() - os.stat(lock).st_mtime
    except OSError:
        return {"status": "unknown", "detail": "no scan yet"}
    age = int(age)
    if age <= WATCHER_FRESH_SECS:
        return {"status": "ok", "detail": f"last scan {age}s ago"}
    if age <= WATCHER_STALE_SECS:
        return {"status": "warn", "detail": f"last scan {age // 60}m ago"}
    return {"status": "down", "detail": f"last scan {age // 3600}h ago"}


def check_cd_rip() -> dict:
    """cd-rip.timer rewrites $DATA_ROOT/data/cd-rip.status on every scan
    (no drive / no disc / ripping / done / ejected / error)."""
    try:
        with open(os.path.join(HOSTDATA, "cd-rip.status")) as f:
            info = json.load(f)
    except (OSError, ValueError):
        return {"status": "unknown", "detail": "no data"}
    state = str(info.get("state", "?"))
    detail = str(info.get("detail", ""))
    try:
        age = time.time() - float(info.get("updated", 0))
    except (TypeError, ValueError):
        age = 1e9
    if state == "ripping":
        # A rip runs for many minutes; only call it stale if it never moves.
        return {"status": "ok" if age < 3600 else "warn", "detail": detail or "ripping"}
    if age > CD_STALE_SECS:
        return {"status": "warn", "detail": f"stale ({int(age) // 60}m): {detail}"}
    if state == "error":
        return {"status": "down", "detail": detail}
    if state in ("no_drive", "no_disc"):
        return {"status": "unknown", "detail": detail}
    if state in ("done", "ejected"):
        return {"status": "ok", "detail": detail}
    return {"status": "unknown", "detail": detail}


_health_cache: dict = {"ts": 0.0, "data": None}


@app.get("/api/health")
def health():
    now = time.time()
    cached = _health_cache["data"]
    if cached and now - _health_cache["ts"] < CHECK_CACHE_SECS:
        return jsonify(cached)
    with ThreadPoolExecutor(max_workers=5) as ex:
        results = {
            "slskd": ex.submit(check_slskd),
            "soulbeet": ex.submit(check_http_up, SOULBEET_URL),
            "navidrome": ex.submit(check_http_up, NAVIDROME_URL),
            "inbox_watcher": ex.submit(check_inbox_watcher),
            "cd_rip": ex.submit(check_cd_rip),
        }
        data = {k: f.result() for k, f in results.items()}
    data["server_time"] = int(now)
    _health_cache.update(ts=now, data=data)
    return jsonify(data)


# ---- first-run setup checks -------------------------------------------

SETUP_CACHE_SECS = 5
_setup_cache: dict = {"ts": 0.0, "data": None}


def read_soulbeet_db() -> dict | None:
    """Read the few Soulbeet settings the setup page checks from its SQLite
    DB (mounted read-only as /hostdata). None when the DB is missing or
    unreadable (e.g. Soulbeet has not started yet)."""
    path = os.path.join(HOSTDATA, "soulbeet.db")
    if not os.path.exists(path):
        return None
    try:
        con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=2)
        try:
            cfg = dict(con.execute("select key, value from app_config"))
            folders = [r[0] for r in con.execute("select path from folders")]
        finally:
            con.close()
    except sqlite3.Error:
        return None
    return {"config": cfg, "folders": folders}


def check_navidrome_admin() -> dict:
    """Navidrome's UI config says firstTime=true until an admin user exists."""
    status, body = http_get(NAVIDROME_URL + "/app/", limit=65536)
    if status is None:
        return {"status": "unknown", "detail": "Navidrome not answering"}
    if status != 200:
        return {"status": "unknown", "detail": f"Navidrome answered HTTP {status}"}
    m = re.search(r'firstTime\\?"\s*:\s*(true|false)', body.decode("utf-8", "replace"))
    if not m:
        return {"status": "unknown", "detail": "could not read Navidrome state"}
    if m.group(1) == "true":
        return {"status": "todo", "detail": "no admin user yet"}
    return {"status": "done", "detail": "admin user exists"}


def check_soulseek_account() -> dict:
    sl = check_slskd()
    if sl["status"] == "down":
        return {"status": "unknown", "detail": "slskd not answering"}
    if sl["status"] == "ok":
        who = f" as {SOULSEEK_USER}" if SOULSEEK_USER else ""
        return {"status": "done", "detail": f"connected{who}"}
    if not SOULSEEK_USER and not SOULSEEK_PASS_SET:
        return {"status": "todo", "detail": "no Soulseek account set in .env"}
    return {"status": "warn", "detail": f"slskd up, not logged in ({sl['detail']})"}


def check_soulbeet_slskd() -> dict:
    db = read_soulbeet_db()
    if db is None:
        return {"status": "unknown", "detail": "Soulbeet DB not readable yet"}
    url = (db["config"].get("slskd_url") or "").strip()
    key = (db["config"].get("slskd_api_key") or "").strip()
    if not url:
        return {"status": "todo", "detail": "slskd URL not set in Soulbeet"}
    if "localhost" in url or "127.0.0.1" in url:
        return {"status": "warn",
                "detail": f"{url} is not reachable from the container — use {SLSKD_URL}"}
    if not key:
        return {"status": "todo", "detail": "slskd API key not set in Soulbeet"}
    if SLSKD_API_KEY and key != SLSKD_API_KEY:
        return {"status": "warn", "detail": "API key differs from SLSKD_API_KEY in .env"}
    return {"status": "done", "detail": url}


def check_soulbeet_library() -> dict:
    db = read_soulbeet_db()
    if db is None:
        return {"status": "unknown", "detail": "Soulbeet DB not readable yet"}
    paths = [p for p in db["folders"] if p]
    if any(p.rstrip("/") == "/music" for p in paths):
        return {"status": "done", "detail": "/music"}
    if paths:
        return {"status": "warn", "detail": f"library is {paths[0]}, expected /music"}
    return {"status": "todo", "detail": "no library folder added"}


def check_inbox_watcher_setup() -> dict:
    w = check_inbox_watcher()
    if w["status"] == "ok":
        return {"status": "done", "detail": w["detail"]}
    if w["status"] == "unknown":
        return {"status": "todo", "detail": "has not run yet"}
    return {"status": "warn", "detail": w["detail"]}


def check_cd_rip_setup() -> dict:
    cd = check_cd_rip()
    detail = cd.get("detail", "")
    if "no optical drive" in detail:
        return {"status": "skipped", "detail": "no optical drive"}
    if cd["status"] == "ok":
        return {"status": "done", "detail": detail}
    if cd["status"] == "unknown" and detail == "no data":
        return {"status": "unknown", "detail": "cd-rip timer not running"}
    if cd["status"] == "unknown":
        return {"status": "done", "detail": detail}
    return {"status": "warn", "detail": detail}


@app.get("/api/setup")
def setup_status():
    now = time.time()
    cached = _setup_cache["data"]
    if cached and now - _setup_cache["ts"] < SETUP_CACHE_SECS:
        return jsonify(cached)
    with ThreadPoolExecutor(max_workers=6) as ex:
        futures = {
            "soulseek": ex.submit(check_soulseek_account),
            "navidrome_admin": ex.submit(check_navidrome_admin),
            "soulbeet_slskd": ex.submit(check_soulbeet_slskd),
            "soulbeet_library": ex.submit(check_soulbeet_library),
            "inbox_watcher": ex.submit(check_inbox_watcher_setup),
            "cd_rip": ex.submit(check_cd_rip_setup),
        }
        checks = {k: f.result() for k, f in futures.items()}
    required = ["soulseek", "navidrome_admin", "soulbeet_slskd", "soulbeet_library",
                "inbox_watcher"]
    done = sum(1 for k in required if checks[k]["status"] == "done")
    data = {
        "checks": checks,
        "required_done": done,
        "required_total": len(required),
        "complete": done == len(required),
        "show_secrets": SHOW_SECRETS,
        "secrets": {
            "slskd_api_key": SLSKD_API_KEY,
            "slskd_web_user": SLSKD_WEB_USER,
            "slskd_web_pass": SLSKD_WEB_PASS,
            "slskd_internal_url": SLSKD_URL,
        } if SHOW_SECRETS else None,
        "server_time": int(now),
    }
    _setup_cache.update(ts=now, data=data)
    return jsonify(data)


@app.post("/api/upload")
def upload():
    files = request.files.getlist("files")
    if not files:
        abort(400, "no files in request")
    saved = []
    for f in files:
        if not f.filename:
            continue
        dest = unique_path(os.path.join(INBOX, safe_name(f.filename)))
        # Write as *.partial first: the watcher skips those, so a half-uploaded
        # file is never imported.
        tmp = dest + ".partial"
        f.save(tmp)
        os.rename(tmp, dest)
        saved.append(os.path.basename(dest))
    if not saved:
        abort(400, "no usable filenames")
    return jsonify({"saved": saved}), 201


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080, threaded=True)