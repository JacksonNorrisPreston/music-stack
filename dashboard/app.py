"""Dashboard server: static page + inbox upload/status API.

Serves dashboard/index.html, accepts music drops (POST /api/upload) into the
inbox folder that inbox-import.timer watches, and reports what is pending
(GET /api/status). Runs inside the `dashboard` container; /inbox and
/needs-attention are bind mounts from DATA_ROOT.
"""
import os
import re
import time

from flask import Flask, abort, jsonify, request, send_from_directory

INBOX = os.environ.get("INBOX_DIR", "/inbox")
NEEDS = os.environ.get("NEEDS_DIR", "/needs-attention")
STATIC = os.environ.get("STATIC_DIR", "/srv/dashboard")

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