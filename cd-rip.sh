#!/usr/bin/env bash
# One scan of the optical drive: if a disc is present, rip it losslessly
# (cd-paranoia -> FLAC), tag it from a MusicBrainz disc-id lookup, and drop
# the result into the inbox, where the normal import pipeline matches,
# de-duplicates and files it. Driven by systemd/cd-rip.timer; safe to run
# manually. A lock file prevents overlapping rips (a full CD takes minutes).
#
# Dependencies: cd-paranoia, flac. Optional but recommended: python3 with the
# discid module, or the cd-discid binary — without them the rip is left
# untagged and beets may not be able to match it (see README: Ripping CDs).
set -uo pipefail
cd "$(dirname "$0")"

# Load .env (DATA_ROOT etc.) if present.
if [[ -f .env ]]; then set -a; source .env; set +a; fi
ROOT="${DATA_ROOT:-$HOME/music-stack-data}"
INBOX="$ROOT/inbox"
STAGING="$ROOT/downloads/.staging"
DATA="$ROOT/data"
LOG="$DATA/cd-rip.log"
LOCK="$DATA/.cd-rip.lock"
STATUS="$DATA/cd-rip.status"
# Disc id of the last disc we ejected. Some drives/desktops close the tray
# again on their own, which would make every scan eject once more; this
# marker keeps us to one eject per disc.
EJECT_MARK="$DATA/cd-rip.ejected"

mkdir -p "$INBOX" "$STAGING" "$DATA"

log() { printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG"; }

# The dashboard reads STATUS for its CD-drive light: keep it small and atomic.
write_status() { # state detail
  local tmp="$STATUS.tmp.$$"
  local detail="${2//\\/\\\\}"
  detail="${detail//\"/\\\"}"
  printf '{"state": "%s", "detail": "%s", "updated": %s}\n' "$1" "$detail" "$(date +%s)" \
    > "$tmp" && mv -f -- "$tmp" "$STATUS"
}

# Open the tray once a rip is complete. eject(1) is the portable way; if it
# isn't installed the tray simply stays closed and the status says so.
try_eject() { # drive
  command -v eject >/dev/null 2>&1 || return 1
  eject "$1" >> "$LOG" 2>&1
}

# Path of an optical device; prefers one that already has a disc in it.
find_drive() {
  local devices=() d best="" size x
  if command -v lsblk >/dev/null 2>&1; then
    while read -r d; do devices+=("/dev/$d"); done \
      < <(lsblk -ln -o NAME,TYPE 2>/dev/null | awk '$2 == "rom" {print $1}')
  fi
  if (( ${#devices[@]} == 0 )); then
    for x in /sys/class/scsi_cd/*; do
      [[ -e "$x" ]] && devices+=("/dev/$(basename "$x")")
    done
  fi
  for d in "${devices[@]}"; do
    [[ -b "$d" ]] || continue
    size=$(blockdev --getsize64 "$d" 2>/dev/null || echo 0)
    if (( size > 0 )); then printf '%s' "$d"; return 0; fi
    [[ -z "$best" ]] && best="$d"
  done
  [[ -n "$best" ]] && { printf '%s' "$best"; return 0; }
  return 1
}

# ---------------------------------------------------------------- scan ----

exec 9>"$LOCK"
if ! flock -n 9; then
  log "previous rip still running; skipping"
  exit 0
fi

for tool in flac; do
  command -v "$tool" >/dev/null 2>&1 || {
    write_status error "$tool not installed"
    log "$tool not installed — see README (Ripping CDs)"
    exit 1
  }
done
# The paranoia binary is called cd-paranoia on Arch but cdparanoia on
# Debian/Ubuntu — accept either.
if command -v cd-paranoia >/dev/null 2>&1; then
  PARANOIA=cd-paranoia
elif command -v cdparanoia >/dev/null 2>&1; then
  PARANOIA=cdparanoia
else
  write_status error "cd-paranoia not installed"
  log "cd-paranoia not installed — see README (Ripping CDs)"
  exit 1
fi

drive=$(find_drive) || {
  write_status no_drive "no optical drive found"
  exit 0
}

size=$(blockdev --getsize64 "$drive" 2>/dev/null || echo 0)
if (( size == 0 )); then
  write_status no_disc "no disc in $drive"
  exit 0
fi

# A disc left in the tray must not be ripped over and over: remember the
# last disc id and skip it. Untagged rips (e.g. a transient MusicBrainz
# outage) are retried a few times, then given up on.
# $DATA/cd-rip.last format: <discid> <tagged|untagged> <epoch> <attempts>
LAST="$DATA/cd-rip.last"

discid=$(python3 "$(dirname "$0")/cd-rip-tag.py" --discid "$drive" 2>/dev/null) || discid=""
att=0
if [[ -n "$discid" && -f "$LAST" ]]; then
  read -r last_id last_state last_ts last_att < "$LAST" || true
  if [[ "$last_id" == "$discid" ]]; then
    if [[ "$last_state" == "tagged" ]]; then
      if [[ -r "$EJECT_MARK" && "$(cat "$EJECT_MARK" 2>/dev/null)" == "$discid" ]]; then
        # Already ejected this disc; the drive firmware closed the tray
        # again on its own. Don't fight it — leave the disc in the drive.
        write_status done "disc already ripped — left in drive"
        log "disc $discid already ripped — tray re-closed, leaving it"
      elif try_eject "$drive"; then
        printf '%s\n' "$discid" > "$EJECT_MARK"
        write_status ejected "disc already ripped — tray ejected"
        log "disc $discid already ripped — tray ejected"
      else
        write_status done "disc already ripped"
        log "disc $discid already ripped — skipping"
      fi
      exit 0
    fi
    att=${last_att:-0}
    if (( att >= 3 )) || (( $(date +%s) - ${last_ts:-0} < 300 )); then
      write_status done "disc already ripped (untagged after $att tries)"
      log "disc $discid untagged after $att tries — skipping"
      exit 0
    fi
    log "disc $discid untagged previously — retrying (attempt $((att + 1)))"
  fi
fi

# ----------------------------------------------------------------- rip ----

ts=$(date +%Y%m%d-%H%M%S)
work="$STAGING/cd-rip-$ts"
mkdir -p "$work"
write_status ripping "ripping $drive"
log "=== disc in $drive -> $work"

cd "$work" || exit 1
if ! "$PARANOIA" -B -w -q -d "$drive" >> "$LOG" 2>&1; then
  write_status error "cd-paranoia failed (see log)"
  log "cd-paranoia FAILED"
  cd .. && rm -rf -- "$work"
  exit 1
fi

shopt -s nullglob
wavs=(track*.cdda.wav)
if (( ${#wavs[@]} == 0 )); then
  write_status error "no audio tracks ripped (data disc?)"
  log "no audio tracks ripped"
  cd .. && rm -rf -- "$work"
  exit 1
fi

for w in "${wavs[@]}"; do
  if ! flac -s "$w" >> "$LOG" 2>&1; then
    write_status error "flac encoding failed (see log)"
    log "flac FAILED on $w"
    cd .. && rm -rf -- "$work"
    exit 1
  fi
done
rm -f -- "${wavs[@]}"
for f in track*.cdda.flac; do mv -- "$f" "${f%.cdda.flac}.flac"; done

# ----------------------------------------------------------------- tag ----

album=""
if album=$(python3 "$(dirname "$0")/cd-rip-tag.py" "$work" "$drive" 2>>"$LOG"); then
  :
else
  album=""
  log "tagging skipped or failed — files left untagged"
fi

# Remember the outcome so the next scan skips this disc (or retries).
if [[ -n "$discid" ]]; then
  if [[ -n "$album" ]]; then
    printf '%s tagged %s 0\n' "$discid" "$(date +%s)" > "$LAST"
  else
    printf '%s untagged %s %s\n' "$discid" "$(date +%s)" "$((att + 1))" > "$LAST"
  fi
fi

# --------------------------------------------------------------- inbox ----

# Name the drop after the album when we know it, so the dashboard listing is
# readable; beets renames it properly once imported.
name="cd-rip-$ts"
if [[ -n "$album" ]]; then
  slug=$(printf '%s' "$album" | tr -cd 'A-Za-z0-9 .&-' | tr -s ' ' \
         | sed 's/^ *//; s/ *$//' | cut -c1-80)
  [[ -n "$slug" ]] && name="$slug"
fi
dest="$INBOX/$name"
[[ -e "$dest" ]] && dest="$INBOX/$name ($ts)"

mv -- "$work" "$dest"
n=${#wavs[@]}
if [[ -n "$album" ]]; then
  if try_eject "$drive"; then
    [[ -n "$discid" ]] && printf '%s\n' "$discid" > "$EJECT_MARK"
    write_status ejected "ripped $n tracks: $album — tray ejected"
  else
    write_status done "ripped $n tracks: $album (tray left closed)"
  fi
else
  # Untagged: keep the disc in the tray so the next scan can retry tagging.
  write_status done "ripped $n tracks (untagged — disc left in for retry)"
fi
log "done: $n tracks -> inbox/$(basename "$dest")"