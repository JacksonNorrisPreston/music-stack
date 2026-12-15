#!/usr/bin/env bash
# Import music from anywhere into the Soulbeet library, using the same beets
# config and library database Soulbeet itself uses — so tagging and duplicate
# detection stay consistent with everything Soulbeet imported.
#
# Usage:
#   ./import-external.sh <path> [path ...]
#
#   <path> may be a folder of music, an archive (.zip/.7z/.rar/.tar.*), or a
#   single audio file — anywhere on disk, not just under downloads/.
#
# Options:
#   -i    interactive: let beets ask about ambiguous matches instead of
#         auto-accepting the best one (same as Soulbeet's default behaviour)
#   -a    as-is: keep the files' own tags and just reorganise them into the
#         library, no online lookup. Use for music MusicBrainz does not know.
#
# What happens to each input:
#   - Archives and single files are extracted/copied into a staging folder
#     under downloads/.staging, imported, and the source is removed on
#     success (the archive has been consumed).
#   - Folders already under downloads/ are imported in place; other folders
#     are copied to staging first (the original is left untouched).
#   - Matched albums are MOVED into the library (beets import.move: yes).
#   - Anything beets could not match is moved to $DATA_ROOT/needs-attention/
#     instead of being left behind — except in -i mode, where it stays in
#     place for you to deal with.
#
# Files are MOVED, so finish seeding a torrent before importing it.
set -euo pipefail
cd "$(dirname "$0")"

# Load .env (DATA_ROOT etc.) if present.
if [[ -f .env ]]; then set -a; source .env; set +a; fi

ROOT="${DATA_ROOT:-$HOME/music-stack}"
DL_HOST="$ROOT/downloads"
NEEDS_HOST="$ROOT/needs-attention"
STAGING_HOST="$DL_HOST/.staging"
BEET_LIB=/data/beets-libraries/music/.beets_library.db   # inside the container
AUDIO_EXTS=(flac mp3 ogg oga opus m4a aac wav wma ape mpc tak wv aiff aif)

log() { printf '%s %s\n' "$(date -Is)" "$*"; }

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# ------------------------------------------------------------- docker ------

if ! docker ps >/dev/null 2>&1; then
  # Docker unreachable from this shell: usually it predates the docker-group
  # change. Re-run ourselves with the group applied (no re-login needed).
  if [ -z "${Y2_DOCKER_GROUP:-}" ] && command -v newgrp >/dev/null 2>&1; then
    export Y2_DOCKER_GROUP=1
    quoted=$(printf ' %q' "$@")
    exec newgrp docker <<EOS
exec "$0"$quoted
EOS
  fi
  echo "Cannot reach the Docker daemon:" >&2
  docker ps 2>&1 | head -3 >&2
  exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -qx soulbeet; then
  echo "The soulbeet container is not running." >&2
  docker ps -a --filter name=soulbeet --format '  {{.Status}}' >&2
  echo "Start the stack with: docker compose up -d   (or re-run ./install.sh)" >&2
  exit 1
fi

# Soulbeet creates this on its first import; make sure it exists either way,
# or beet stops to ask "Create it?" with no way to answer.
mkdir -p "$STAGING_HOST" "$NEEDS_HOST" "$ROOT/data/beets-libraries/music"

# ------------------------------------------------------------- helpers -----

has_audio() { # dir -> true if any audio file remains
  local args=() first=1 ext
  for ext in "${AUDIO_EXTS[@]}"; do
    if (( first )); then args+=(-iname "*.$ext"); first=0
    else args+=(-o -iname "*.$ext"); fi
  done
  find "$1" -type f \( "${args[@]}" \) -print -quit 2>/dev/null | grep -q .
}

quarantine() { # src -> move under needs-attention/
  local dest="$NEEDS_HOST/$(basename "$1")"
  [ -e "$dest" ] && dest="$NEEDS_HOST/$(date +%s)-$(basename "$1")"
  mv -- "$1" "$dest"
  log "unmatched files moved to needs-attention/$(basename "$dest")"
}

beet_import() { # <container-path>
  if [ -n "$INTERACTIVE" ]; then
    docker exec -i -t soulbeet \
      /opt/venv/bin/beet -c /app/beets_config.yaml -l "$BEET_LIB" \
      import "$1" < /dev/tty
  else
    docker exec -i soulbeet \
      /opt/venv/bin/beet -c /app/beets_config.yaml -l "$BEET_LIB" \
      import "${beetq[@]}" "$1" < /dev/null
  fi
}

# ------------------------------------------------------------- args --------

INTERACTIVE="" ASIS=""
args=()
for a in "$@"; do
  case "$a" in
    -i|--interactive) INTERACTIVE=1 ;;
    -a|--asis)        ASIS=1 ;;
    -h|--help)        usage ;;
    *)                args+=("$a") ;;
  esac
done
[ ${#args[@]} -ge 1 ] || usage

beetq=(-q)
if [ -n "$INTERACTIVE" ]; then beetq=(); fi
if [ -n "$ASIS" ]; then beetq=(-A); fi

# ------------------------------------------------------------- import ------

fail=0
for a in "${args[@]}"; do
  [[ "$a" = /* ]] || a="$PWD/$a"
  a="${a%/}"
  if [ ! -e "$a" ]; then
    log "no such file: $a"
    fail=1
    continue
  fi

  staged=""   # non-empty when we made a staging copy to import

  if [ -d "$a" ] && [[ "$a" == "$DL_HOST"/* ]]; then
    # Already inside the container's /downloads mount: import in place.
    work="$a"
    cpath="/downloads/${a#"$DL_HOST"/}"
    log "==> importing $a (in place)"
  else
    # Stage: extract archives / copy folders or files into downloads/.staging.
    base="$(basename "$a")"
    stem="$base"
    case "$base" in
      *.tar.gz|*.tar.bz2|*.tar.xz) stem="${base%.*.*}" ;;
      *.*)                         stem="${base%.*}" ;;
    esac
    work="$STAGING_HOST/$(date +%s)-$stem"
    n=2
    while [ -e "$work" ]; do work="$STAGING_HOST/$(date +%s)-$stem-$n"; ((n++)); done
    mkdir -p "$work"
    log "==> importing $a"
    ok=1
    case "$base" in
      *.zip) unzip -qq -o "$a" -d "$work"            || ok=0 ;;
      *.7z)  7z x -y "-o$work" "$a" >/dev/null       || ok=0 ;;
      *.rar) unrar x -inul "$a" "$work/"             || ok=0 ;;
      *.tar|*.tar.gz|*.tgz|*.tar.bz2|*.tar.xz)
             tar xf "$a" -C "$work"                  || ok=0 ;;
      *) if [ -d "$a" ]; then cp -a "$a/." "$work/"; else cp -L "$a" "$work/"; fi ;;
    esac
    if (( ! ok )); then
      log "extraction failed: $a"
      rm -rf -- "$work"
      if [ -z "$INTERACTIVE" ]; then quarantine "$a"; else fail=1; fi
      continue
    fi
    cpath="/downloads/.staging/$(basename "$work")"
    staged=1
  fi

  if beet_import "$cpath"; then
    if has_audio "$work"; then
      if [ -n "$INTERACTIVE" ]; then
        log "some files did not match; left in $work (interactive mode)"
      else
        quarantine "$work"
      fi
    elif [ -n "$staged" ]; then
      rm -rf -- "$work"
    else
      rmdir -- "$work" 2>/dev/null || log "left non-audio files in $work"
    fi
    # The source archive/file has been consumed; remove it. (Folders are
    # never deleted — the watcher or the user cleans those up.)
    if [ -n "$staged" ] && [ -f "$a" ]; then
      rm -f -- "$a"
      log "removed consumed source: $a"
    fi
  else
    log "beets import failed for $a"
    if [ -z "$INTERACTIVE" ]; then
      [ -n "$staged" ] && quarantine "$work"
    fi
    fail=1
  fi
done

exit $fail