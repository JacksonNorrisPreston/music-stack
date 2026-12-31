#!/usr/bin/env bash
# One scan of $DATA_ROOT/inbox: import anything new via import-external.sh.
# Driven by systemd/inbox-import.timer; safe to run manually. A lock file
# prevents overlapping runs, and anything that cannot be imported is moved to
# $DATA_ROOT/needs-attention/ rather than silently piling up.
set -uo pipefail
cd "$(dirname "$0")"

if [[ -f .env ]]; then set -a; source .env; set +a; fi
ROOT="${DATA_ROOT:-$HOME/music-stack-data}"
INBOX="$ROOT/inbox"
NEEDS="$ROOT/needs-attention"
LOG="$ROOT/data/inbox-import.log"
LOCK="$ROOT/data/.inbox-import.lock"

mkdir -p "$INBOX" "$NEEDS" "$ROOT/downloads/.staging" "$(dirname "$LOG")"

exec 9>"$LOCK"
if ! flock -n 9; then
  echo "$(date -Is) previous scan still running; skipping" >> "$LOG"
  exit 0
fi

shopt -s nullglob
items=("$INBOX"/*)
shopt -u nullglob
[ ${#items[@]} -eq 0 ] && exit 0

for item in "${items[@]}"; do
  name="$(basename "$item")"
  # Skip hidden files and uploads still being written (*.partial).
  case "$name" in .*|*.partial) continue ;; esac

  echo "$(date -Is) === $name" >> "$LOG"
  rc=0
  ./import-external.sh "$item" >> "$LOG" 2>&1 || rc=$?
  if (( rc == 75 )); then
    # Docker or beets is not up (boot, restart, update): leave everything in
    # the inbox and try again on the next scan.
    echo "$(date -Is) beets is not available; will retry: $name" >> "$LOG"
    exit 0
  elif (( rc == 0 )); then
    # import-external.sh removes consumed archives/files itself; folders it
    # leaves in place, but the inbox is a drop zone — remove what is left.
    [ -e "$item" ] && rm -rf -- "$item"
    echo "$(date -Is) done: $name" >> "$LOG"
  else
    # Hard failure: quarantine the original so it stops being retried and
    # nothing is lost.
    if [ -e "$item" ]; then
      dest="$NEEDS/$name"
      [ -e "$dest" ] && dest="$NEEDS/$(date +%s)-$name"
      mv -- "$item" "$dest"
      echo "$(date -Is) quarantined to needs-attention/$(basename "$dest")" >> "$LOG"
    fi
    echo "$(date -Is) FAILED: $name (see log above)" >> "$LOG"
  fi
done