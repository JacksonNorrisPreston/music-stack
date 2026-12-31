#!/usr/bin/env bash
# One scan of slskd's completed downloads: import anything new via
# import-external.sh (the same beets path the inbox uses). Driven by
# systemd/downloads-import.timer; safe to run manually.
#
# slskd's own web UI is the Soulseek frontend: search, browse, queue. This
# watcher is the "connected to beets" half — when a transfer completes, the
# files land in $DATA_ROOT/downloads and get tagged + filed automatically.
#
# State: processed transfer ids in $DATA_ROOT/data/.downloads-imported
# (pruned to what slskd still lists), heartbeat/lock in $DATA_ROOT/data/.downloads-import.lock (the
# dashboard reads the lock mtime as a liveness signal).
set -uo pipefail
cd "$(dirname "$0")"

if [[ -f .env ]]; then set -a; source .env; set +a; fi
ROOT="${DATA_ROOT:-$HOME/music-stack-data}"
DL_HOST="$ROOT/downloads"
DATA_HOST="$ROOT/data"
LOG="$DATA_HOST/downloads-import.log"
LOCK="$DATA_HOST/.downloads-import.lock"
SEEN="$DATA_HOST/.downloads-imported"

mkdir -p "$DATA_HOST"

exec 9>"$LOCK"
if ! flock -n 9; then
  echo "$(date -Is) previous scan still running; skipping" >> "$LOG"
  exit 0
fi
# Heartbeat for the dashboard even when there is nothing to do.
touch "$LOCK"

SLSKD_URL="${SLSKD_URL:-http://localhost:${SLSKD_PORT:-5030}}"
API_KEY="${SLSKD_API_KEY:-}"
if [[ -z "$API_KEY" ]]; then
  echo "$(date -Is) no SLSKD_API_KEY in .env; skipping" >> "$LOG"
  exit 0
fi

# Ask slskd for its downloads and import every folder that has finished.
python3 - "$SLSKD_URL" "$API_KEY" <<'PYEOF' >> "$LOG" 2>&1
import json, os, subprocess, sys, urllib.request, datetime

url, key = sys.argv[1], sys.argv[2]
root = os.environ.get("DATA_ROOT", os.path.expanduser("~/music-stack-data"))
dl_root = os.path.join(root, "downloads")
seen_file = os.path.join(root, "data", ".downloads-imported")
TEMPFAIL = 75  # import-external.sh: docker/beets unavailable, try again later

def log(msg):
    print(datetime.datetime.now().astimezone().isoformat(timespec="seconds"), msg, flush=True)

try:
    req = urllib.request.Request(url.rstrip("/") + "/api/v0/transfers/downloads",
                                 headers={"X-API-Key": key})
    with urllib.request.urlopen(req, timeout=10) as r:
        users = json.load(r)
except Exception as e:
    log(f"slskd API unreachable: {e}")
    sys.exit(1)

seen = set()
if os.path.exists(seen_file):
    with open(seen_file) as f:
        seen = {line.strip() for line in f if line.strip()}

# The response is grouped: [{username, directories: [{directory, files: [...]}]}].
# `directory` is the remote path; slskd saves the files under its last segment.
# Group by that local folder, since beets imports a whole folder at a time.
folders, listed = {}, set()
for user in users:
    for d in user.get("directories") or []:
        name = (d.get("directory") or "").replace("\\", "/").rstrip("/").split("/")[-1]
        if name in ("", ".", "..", ".staging"):
            continue
        for t in d.get("files") or []:
            listed.add(str(t["id"]))
            folders.setdefault(name, []).append(t)

def checkpoint(ids):
    # Only ids slskd still lists matter, which keeps the file bounded.
    seen.update(ids)
    tmp = seen_file + ".tmp"
    with open(tmp, "w") as f:
        f.writelines(i + "\n" for i in sorted(seen & listed))
    os.replace(tmp, seen_file)

for name, files in folders.items():
    # State is a flag list: "Completed, Succeeded", "Completed, Errored",
    # "InProgress", "Queued, Remotely", ...
    states = [[p.strip() for p in str(t.get("state", "")).split(",")] for t in files]
    new = [str(t["id"]) for t, st in zip(files, states)
           if "Succeeded" in st and str(t["id"]) not in seen]
    if not new:
        continue
    if any("Completed" not in st for st in states):
        continue  # still downloading: wait, so an album is not imported in pieces
    target = os.path.join(dl_root, name)
    if not os.path.isdir(target):
        continue  # not on disk yet, or already imported/removed by hand
    log(f"==> importing slskd download: {target}")
    rc = subprocess.run(["./import-external.sh", target], stdin=subprocess.DEVNULL).returncode
    if rc == TEMPFAIL:
        log("beets is not available; will retry on the next scan")
        break
    # Checkpoint failures too, so we do not loop on them every minute.
    checkpoint(new)
    if rc == 0:
        log(f"import finished: {target}")
    else:
        log(f"import failed (rc={rc}); files left in {target}")
PYEOF
