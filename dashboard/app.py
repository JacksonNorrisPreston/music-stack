"""Dashboard server: static page + inbox upload/status API + service health.

Serves dashboard/index.html and dashboard/setup.html, accepts music drops
(POST /api/upload) into the inbox folder that inbox-import.timer watches,
reports what is pending (GET /api/status), probes the other stack services
(GET /api/health), feeds the first-run setup page (GET /api/setup,
GET /api/config), and sums up listening, library and sharing (GET /api/stats).
Runs inside the `dashboard` container; /inbox, /needs-attention, /hostdata and
/navidrome are bind mounts from DATA_ROOT.
"""
import ipaddress
import json
import os
import re
import sqlite3
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import date, timedelta

from flask import Flask, abort, jsonify, request, send_from_directory

INBOX = os.environ.get("INBOX_DIR", "/inbox")
NEEDS = os.environ.get("NEEDS_DIR", "/needs-attention")
STATIC = os.environ.get("STATIC_DIR", "/srv/dashboard")
HOSTDATA = os.environ.get("HOSTDATA_DIR", "/hostdata")

# Service URLs (compose service names on the shared network) and the slskd
# API key needed to read its server state.
SLSKD_URL = os.environ.get("SLSKD_URL", "http://slskd:5030")
SLSKD_API_KEY = os.environ.get("SLSKD_API_KEY", "")
NAVIDROME_URL = os.environ.get("NAVIDROME_URL", "http://navidrome:4533")
NAVIDROME_DB = os.environ.get("NAVIDROME_DB", "/navidrome/navidrome.db")

# Public (host-exposed) ports, passed through from .env by docker-compose.yml
# so overriding a port there keeps the dashboard/setup links correct.
PUBLIC_PORTS = {
    "dashboard": int(os.environ.get("DASHBOARD_PORT", "8080")),
    "navidrome": int(os.environ.get("NAVIDROME_PORT", "4533")),
    "slskd": int(os.environ.get("SLSKD_PORT", "5030")),
    "slskd_peer": int(os.environ.get("SLSKD_PEER_PORT", "50300")),
}

# Setup page values: the slskd web login and the Soulseek username. The
# Soulseek password never leaves .env.
SLSKD_WEB_USER = os.environ.get("SLSKD_WEB_USER", "slskd")
SLSKD_WEB_PASS = os.environ.get("SLSKD_WEB_PASS", "")
SOULSEEK_USER = os.environ.get("SOULSEEK_USER", "")
SOULSEEK_PASS_SET = bool(os.environ.get("SOULSEEK_PASS_SET", ""))
# The dashboard has no login, so revealing the slskd web login on the setup
# page can be switched off with SETUP_SHOW_SECRETS=0 in .env.
SHOW_SECRETS = os.environ.get("SETUP_SHOW_SECRETS", "1").strip().lower() not in (
    "0", "false", "no", "off",
)

CHECK_TIMEOUT = 2.5      # seconds per probe
CHECK_CACHE_SECS = 5     # don't re-probe more often than this
WATCHER_FRESH_SECS = 120  # lock touched within this => timer alive
WATCHER_STALE_SECS = 600  # older than this => timer presumed dead
DL_FRESH_SECS = 180       # downloads-import timer runs every 60s
DL_STALE_SECS = 900
CD_STALE_SECS = 180       # cd-rip.status untouched within this => timer dead

app = Flask(__name__)
# Album zips can be large; stream uploads straight to disk.
app.config["MAX_CONTENT_LENGTH"] = 4 * 1024 ** 3


# ---- request checks ----------------------------------------------------
# The dashboard has no login, so a website open in a visitor's browser must
# not be able to use it. Two ways in: posting a form to it from another origin,
# and DNS rebinding, where the site's own name is pointed at this server.

# Extra names this dashboard is reached by, e.g. behind a reverse proxy.
EXTRA_HOSTS = set(os.environ.get("DASHBOARD_HOSTS", "").lower().replace(",", " ").split())
# Names nobody can register publicly, or that only Tailscale can point.
PRIVATE_SUFFIXES = (".local", ".lan", ".home", ".internal", ".home.arpa",
                    ".localdomain", ".localhost", ".ts.net")


def host_name(netloc: str) -> str:
    try:
        return (urllib.parse.urlsplit("//" + netloc).hostname or "").rstrip(".")
    except ValueError:
        return ""


def host_allowed(name: str) -> bool:
    if name in EXTRA_HOSTS or name.endswith(PRIVATE_SUFFIXES):
        return True
    try:
        ipaddress.ip_address(name)
        return True
    except ValueError:
        return bool(name) and "." not in name  # "localhost", "myserver"


@app.before_request
def check_request():
    name = host_name(request.host)
    if not host_allowed(name):
        return (f"This dashboard does not answer to '{name}'. If that is its address, "
                f"add DASHBOARD_HOSTS={name} to .env and run ./install.sh.\n",
                403, {"Content-Type": "text/plain; charset=utf-8"})
    origin = request.headers.get("Origin")
    if request.method not in ("GET", "HEAD", "OPTIONS") and origin is not None:
        netloc = urllib.parse.urlsplit(origin).netloc.lower()
        if netloc != request.host.lower() and host_name(netloc) not in EXTRA_HOSTS:
            return jsonify({"error": "request came from another site"}), 403
    return None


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
    """Link targets for the dashboard and setup pages."""
    return jsonify({"ports": PUBLIC_PORTS})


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


def check_watcher_lock(lock_name: str, fresh: int, stale: int) -> dict:
    """An import timer touches its .lock file on every scan, so the mtime is
    a heartbeat for the whole pipeline."""
    lock = os.path.join(HOSTDATA, lock_name)
    try:
        age = time.time() - os.stat(lock).st_mtime
    except OSError:
        return {"status": "unknown", "detail": "no scan yet"}
    age = int(age)
    if age <= fresh:
        return {"status": "ok", "detail": f"last scan {age}s ago"}
    if age <= stale:
        return {"status": "warn", "detail": f"last scan {age // 60}m ago"}
    return {"status": "down", "detail": f"last scan {age // 3600}h ago"}


def check_inbox_watcher() -> dict:
    return check_watcher_lock(".inbox-import.lock", WATCHER_FRESH_SECS,
                              WATCHER_STALE_SECS)


def check_downloads_importer() -> dict:
    """downloads-import.timer polls slskd for completed downloads and imports
    them via beets; same lock-heartbeat pattern as the inbox watcher."""
    return check_watcher_lock(".downloads-import.lock", DL_FRESH_SECS,
                              DL_STALE_SECS)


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
            "navidrome": ex.submit(check_http_up, NAVIDROME_URL),
            "inbox_watcher": ex.submit(check_inbox_watcher),
            "downloads_importer": ex.submit(check_downloads_importer),
            "cd_rip": ex.submit(check_cd_rip),
        }
        data = {k: f.result() for k, f in results.items()}
    data["server_time"] = int(now)
    _health_cache.update(ts=now, data=data)
    return jsonify(data)


# ---- first-run setup checks -------------------------------------------

SETUP_CACHE_SECS = 5
_setup_cache: dict = {"ts": 0.0, "data": None}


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


def check_beets_library() -> dict:
    """The beets library DB ($DATA_ROOT/data/beets-libraries/music/
    .beets_library.db) is created on the first import, but stays empty until
    beets has matched something."""
    path = os.path.join(HOSTDATA, "beets-libraries", "music", ".beets_library.db")
    if not os.path.exists(path):
        return {"status": "todo", "detail": "nothing imported yet"}
    try:
        con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=2)
        try:
            items = con.execute("select count(*) from items").fetchone()[0]
        finally:
            con.close()
    except sqlite3.Error as e:
        return {"status": "warn", "detail": f"library DB unreadable: {e}"}
    if not items:
        return {"status": "todo", "detail": "nothing matched yet — see “Needs attention” on the dashboard"}
    return {"status": "done", "detail": f"{items} track{'' if items == 1 else 's'} in the library"}


def check_inbox_watcher_setup() -> dict:
    w = check_inbox_watcher()
    if w["status"] == "ok":
        return {"status": "done", "detail": w["detail"]}
    if w["status"] == "unknown":
        return {"status": "todo", "detail": "has not run yet"}
    return {"status": "warn", "detail": w["detail"]}


def check_downloads_importer_setup() -> dict:
    w = check_downloads_importer()
    if w["status"] == "ok":
        return {"status": "done", "detail": w["detail"]}
    if w["status"] == "unknown":
        return {"status": "todo", "detail": "has not run yet"}
    return {"status": "warn", "detail": w["detail"]}


@app.get("/api/setup")
def setup_status():
    now = time.time()
    cached = _setup_cache["data"]
    if cached and now - _setup_cache["ts"] < SETUP_CACHE_SECS:
        return jsonify(cached)
    with ThreadPoolExecutor(max_workers=5) as ex:
        futures = {
            "soulseek": ex.submit(check_soulseek_account),
            "navidrome_admin": ex.submit(check_navidrome_admin),
            "downloads_importer": ex.submit(check_downloads_importer_setup),
            "inbox_watcher": ex.submit(check_inbox_watcher_setup),
            "beets_library": ex.submit(check_beets_library),
        }
        checks = {k: f.result() for k, f in futures.items()}
    # What is left for the user. The import timers are the installer's job; the
    # page only mentions them when they have stopped.
    required = ["soulseek", "navidrome_admin", "beets_library"]
    done = sum(1 for k in required if checks[k]["status"] == "done")
    data = {
        "checks": checks,
        "required_done": done,
        "required_total": len(required),
        "complete": done == len(required),
        "secrets": {
            "slskd_web_user": SLSKD_WEB_USER,
            "slskd_web_pass": SLSKD_WEB_PASS,
        } if SHOW_SECRETS else None,
        "server_time": int(now),
    }
    _setup_cache.update(ts=now, data=data)
    return jsonify(data)


# ---- statistics --------------------------------------------------------

STATS_CACHE_SECS = 30
STATS_DAYS = 30           # length of the listening chart
_stats_cache: dict = {"ts": 0.0, "data": None}


def navidrome_query(fn):
    """Run fn(connection) on Navidrome's database, opened read-only. Returns
    None if it is missing or its tables are not what we expect."""
    if not os.path.exists(NAVIDROME_DB):
        return None
    # While Navidrome is stopped its WAL files are gone and cannot be created
    # on a read-only mount; immutable=1 reads the database without them.
    for mode in ("mode=ro", "immutable=1"):
        try:
            con = sqlite3.connect(f"file:{NAVIDROME_DB}?{mode}", uri=True, timeout=2)
            try:
                return fn(con)
            finally:
                con.close()
        except sqlite3.Error as e:
            app.logger.warning("Navidrome database (%s): %s", mode, e)
    return None


def library_stats(con) -> dict:
    songs, seconds, size = con.execute(
        "select count(*), coalesce(sum(duration), 0), coalesce(sum(size), 0)"
        " from media_file where missing = 0").fetchone()
    albums = con.execute("select count(*) from album where missing = 0").fetchone()[0]
    recent = con.execute(
        "select name, album_artist, created_at / 1000 from album where missing = 0"
        " order by created_at desc limit 5").fetchall()
    return {
        "songs": songs, "albums": albums, "seconds": int(seconds), "bytes": size,
        "recent": [{"title": t, "artist": a, "time": ts} for t, a, ts in recent],
    }


def listening_stats(con) -> dict:
    """Every user's plays. Navidrome records when a track was played, not for
    how long, so time listened counts each play as the whole track."""
    plays = "from scrobbles s join media_file m on m.id = s.media_file_id"
    day = "date(s.submission_time, 'unixepoch', 'localtime')"
    count, seconds = con.execute(
        f"select count(*), coalesce(sum(m.duration), 0) {plays}").fetchone()
    first = date.today() - timedelta(days=STATS_DAYS - 1)
    by_day = {d: (n, int(s)) for d, n, s in con.execute(
        f"select {day}, count(*), sum(m.duration) {plays} where {day} >= ? group by 1",
        (first.isoformat(),))}
    days = [(first + timedelta(days=i)).isoformat() for i in range(STATS_DAYS)]
    artists = con.execute(
        f"select m.artist, count(*), sum(m.duration) {plays}"
        " group by m.artist order by 2 desc, 3 desc limit 5").fetchall()
    recent = con.execute(
        f"select m.title, m.artist, s.submission_time {plays}"
        " order by s.submission_time desc limit 5").fetchall()
    return {
        "plays": count, "seconds": int(seconds),
        "days": [{"date": d, "plays": by_day.get(d, (0, 0))[0],
                  "seconds": by_day.get(d, (0, 0))[1]} for d in days],
        "artists": [{"name": a, "plays": n, "seconds": int(s)} for a, n, s in artists],
        "recent": [{"title": t, "artist": a, "time": ts} for t, a, ts in recent],
    }


def slskd_json(path: str):
    status, body = http_get(SLSKD_URL + "/api/v0/" + path,
                            {"X-API-Key": SLSKD_API_KEY}, limit=1 << 20)
    try:
        return json.loads(body) if status == 200 else None
    except ValueError:
        return None


def transfer_stats() -> dict | None:
    """All-time totals from slskd's transfer history. slskd reports the last
    week unless given a start."""
    report = slskd_json("telemetry/reports/transfers/summary?start=2000-01-01T00:00:00Z")
    if not isinstance(report, dict):
        return None
    out = {}
    for key, direction in (("uploaded", "Upload"), ("downloaded", "Download")):
        done = (report.get(direction) or {}).get("Succeeded") or {}
        out[key] = {"files": done.get("count", 0), "bytes": done.get("totalBytes", 0),
                    "people": done.get("distinctUsers", 0)}
    return out


def share_stats() -> dict | None:
    info = slskd_json("application")
    shares = info.get("shares") if isinstance(info, dict) else None
    if not isinstance(shares, dict):
        return None
    return {"files": shares.get("files", 0), "folders": shares.get("directories", 0)}


@app.get("/api/stats")
def stats():
    """A section is null when its source cannot be read."""
    now = time.time()
    cached = _stats_cache["data"]
    if cached and now - _stats_cache["ts"] < STATS_CACHE_SECS:
        return jsonify(cached)
    with ThreadPoolExecutor(max_workers=4) as ex:
        futures = {
            "library": ex.submit(navidrome_query, library_stats),
            "listening": ex.submit(navidrome_query, listening_stats),
            "transfers": ex.submit(transfer_stats),
            "shares": ex.submit(share_stats),
        }
        data = {k: f.result() for k, f in futures.items()}
    data["server_time"] = int(now)
    _stats_cache.update(ts=now, data=data)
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