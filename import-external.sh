#!/usr/bin/env bash
# Import music from anywhere into the library, using the stack's beets
# service (beets/beets.yaml + the shared library database under
# $DATA_ROOT/data) — so tagging and duplicate detection stay consistent
# with everything the pipeline imported.
#
# Usage:
#   ./import-external.sh <path> [path ...]
#
#   <path> may be a folder of music, an archive (.zip/.7z/.rar/.tar.*), or a
#   single audio file — anywhere on disk, not just under downloads/.
#
# Options:
#   -i    interactive: let beets ask about ambiguous matches instead of
#         auto-accepting the best one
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
#   - Anything beets could not match, and albums the library already has, is
#     moved to $DATA_ROOT/needs-attention/ instead of being left behind — except in -i mode, where it stays in
#     place for you to deal with.
#
# Exit status: 0 ok, 1 something failed, 75 docker or the beets container is
# not available (nothing was consumed; the timers retry on the next scan).
#
# Files are MOVED, so finish seeding a torrent before importing it.
set -euo pipefail
cd "$(dirname "$0")"

# Load .env (DATA_ROOT etc.) if present.
if [[ -f .env ]]; then set -a; source .env; set +a; fi

ROOT="${DATA_ROOT:-$HOME/music-stack-data}"
DL_HOST="$ROOT/downloads"
NEEDS_HOST="$ROOT/needs-attention"
STAGING_HOST="$DL_HOST/.staging"
BEET_LIB=/data/beets-libraries/music/.beets_library.db   # inside the container
AUDIO_EXTS=(flac mp3 ogg oga opus m4a aac wav wma ape mpc tak wv aiff aif)

EX_TEMPFAIL=75

log() { printf '%s %s\n' "$(date -Is)" "$*"; }

usage() { sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# ------------------------------------------------------------- docker ------

if ! docker ps >/dev/null 2>&1; then
  # Docker unreachable from this shell: usually it predates the docker-group
  # change. Re-run ourselves with the group applied (no re-login needed).
  # Only for members of the group: newgrp would ask others for a password.
  if [ -z "${Y2_DOCKER_GROUP:-}" ] && id -nG "$(id -un)" | grep -qw docker \
     && command -v newgrp >/dev/null 2>&1; then
    export Y2_DOCKER_GROUP=1
    quoted=$(printf ' %q' "$@")
    exec newgrp docker <<EOS
exec "$0"$quoted
EOS
  fi
  echo "Cannot reach the Docker daemon:" >&2
  docker ps 2>&1 | head -3 >&2 || true
  exit "$EX_TEMPFAIL"
fi

# Which run of the container this is; changes if it stops, restarts or is
# recreated, so a failed import can be told apart from an interrupted one.
beets_run() {
  docker inspect -f '{{.State.Status}} {{.Id}} {{.State.StartedAt}}' beets 2>/dev/null || true
}

started_with="$(beets_run)"
if [[ "$started_with" != "running "* ]]; then
  echo "The beets container is not running." >&2
  docker ps -a --filter name=beets --format '  {{.Status}}' >&2
  echo "Start the stack with: docker compose up -d   (or re-run ./install.sh)" >&2
  exit "$EX_TEMPFAIL"
fi

# The library DB is created on the first import; make sure the directory
# exists either way, or beet stops to ask "Create it?" with no way to answer.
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

extract() { # tool archive dir -> use the tool, or bsdtar if it is missing
  local tool="$1"
  command -v "$tool" >/dev/null 2>&1 || tool=bsdtar
  case "$tool" in
    unzip)  unzip -qq -o "$2" -d "$3" ;;
    7z)     7z x -y "-o$3" "$2" >/dev/null ;;
    unrar)  unrar x -inul "$2" "$3/" ;;
    bsdtar) bsdtar -xf "$2" -C "$3" ;;
  esac
}

quarantine() { # src -> move under needs-attention/
  local dest="$NEEDS_HOST/$(basename "$1")"
  [ -e "$dest" ] && dest="$NEEDS_HOST/$(date +%s)-$(basename "$1")"
  mv -- "$1" "$dest"
  log "files that were not imported moved to needs-attention/$(basename "$dest")"
}

beet_import() { # <container-path>
  if [ -n "$INTERACTIVE" ]; then
    docker exec -i -t beets \
      beet -c /etc/beets/beets.yaml -l "$BEET_LIB" \
      import "$1" < /dev/tty
  else
    docker exec -i beets \
      beet -c /etc/beets/beets.yaml -l "$BEET_LIB" \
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
if [ -n "$ASIS" ]; then beetq=(-q -A); fi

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
      *.zip) extract unzip "$a" "$work" || ok=0 ;;
      *.7z)  extract 7z    "$a" "$work" || ok=0 ;;
      *.rar) extract unrar "$a" "$work" || ok=0 ;;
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
  elif sleep 2; [[ "$(beets_run)" != "$started_with" ]]; then
    # (The pause gives docker time to notice that the container died.)
    # The container went away mid-import (restart, update): not the music's
    # fault. Drop our staging copy, keep the source, and let the caller retry.
    log "beets stopped during the import of $a; not consumed, retry later"
    [ -z "$staged" ] || rm -rf -- "$work"
    exit "$EX_TEMPFAIL"
  else
    log "beets import failed for $a"
    if [ -z "$INTERACTIVE" ]; then
      [ -n "$staged" ] && quarantine "$work"
    fi
    fail=1
  fi
done

exit $fail