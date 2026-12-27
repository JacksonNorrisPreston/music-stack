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
# (capped), heartbeat/lock in $DATA_ROOT/data/.downloads-import.lock (the
# dashboard reads the lock mtime as a liveness signal).
set -uo pipefail
cd "$(dirname "$0")"

if [[ -f .env ]]; then set -a; source .env; set +a; fi
ROOT="${DATA_ROOT:-$HOME/music-stack}"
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

# Ask slskd for completed downloads; emit "<id>\t<directory>" lines.
python3 - "$SLSKD_URL" "$API_KEY" <<'PYEOF' >> "$LOG" 2>&1
import json, os, subprocess, sys, urllib.request, datetime

url, key = sys.argv[1], sys.argv[2]
root = os.environ.get("DATA_ROOT", os.path.expanduser("~/music-stack"))
dl_root = os.path.join(root, "downloads")
seen_file = os.path.join(root, "data", ".downloads-imported")
here = os.path.dirname(os.path.abspath(__file__))

def log(msg):
    print(datetime.datetime.now().astimezone().isoformat(timespec="seconds"), msg, flush=True)

try:
    req = urllib.request.Request(url.rstrip("/") + "/api/v0/transfers/downloads",
                                 headers={"X-API-Key": key})
    with urllib.request.urlopen(req, timeout=10) as r:
        items = json.load(r)
except Exception as e:
    log(f"slskd API unreachable: {e}")
    sys.exit(1)

seen = set()
if os.path.exists(seen_file):
    with open(seen_file) as f:
        seen = {line.strip() for line in f if line.strip()}

new_ids = []
for d in items:
    if d.get("state") != "Completed":
        continue
    tid = str(d.get("id", ""))
    if not tid or tid in seen:
        continue
    directory = (d.get("directory") or "").strip("/")
    target = os.path.join(dl_root, directory) if directory else dl_root
    if not os.path.isdir(target):
        # Not on disk (yet) — leave it for the next scan; do not checkpoint.
        log(f"completed transfer {tid} not on disk yet: {target}")
        continue
    log(f"==> importing slskd download: {target}")
    rc = subprocess.run(["./import-external.sh", target], cwd=here).returncode
    if rc == 0:
        new_ids.append(tid)
        log(f"imported: {target}")
    else:
        # Import failed (quarantined to needs-attention, or a hard error).
        # Checkpoint anyway so we do not loop on it every minute.
        new_ids.append(tid)
        log(f"import failed (rc={rc}) for {target}; see needs-attention/")

if new_ids:
    with open(seen_file, "a") as f:
        f.write("\n".join(new_ids) + "\n")
    # Keep the checkpoint file bounded.
    with open(seen_file) as f:
        lines = f.readlines()
    if len(lines) > 500:
        with open(seen_file, "w") as f:
            f.writelines(lines[-500:])
PYEOF
exit 0