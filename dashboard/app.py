"""Dashboard server: static page + inbox upload/status API + service health.

Serves dashboard/index.html, accepts music drops (POST /api/upload) into the
inbox folder that inbox-import.timer watches, reports what is pending
(GET /api/status), and probes the other stack services (GET /api/health).
Runs inside the `dashboard` container; /inbox, /needs-attention and /hostdata
are bind mounts from DATA_ROOT.
"""
import json
import os
import re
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


@app.get("/api/status")
def status():
    return jsonify({
        "inbox": listing(INBOX),
        "needs_attention": listing(NEEDS),
        "server_time": int(time.time()),
    })


# ---- service health probes -------------------------------------------

def http_get(url: str, headers: dict | None = None, timeout: float = CHECK_TIMEOUT):
    """GET url; return (status, body[:4096]). Any HTTP response (even 4xx/5xx)
    means the server is alive; network failure returns (None, b"")."""
    req = urllib.request.Request(url, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read(4096)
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