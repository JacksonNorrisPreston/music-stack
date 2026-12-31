#!/usr/bin/env bash
#
# music-stack installer — Soulseek -> slskd -> beets -> Navidrome,
# plus a dashboard page (with drag-and-drop inbox import) linking to the
# web UIs.
#
# Idempotent: safe to re-run. Existing .env values are kept; the stack is
# (re)started and health-checked at the end.
#
# Usage:
#   ./install.sh                     # interactive
#   DATA_ROOT=/mnt/disk/music-stack ./install.sh
#
set -euo pipefail
cd "$(dirname "$0")"

DATA_ROOT="${DATA_ROOT:-$HOME/music-stack}"
ENV_FILE=".env"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- checks ---

command -v docker >/dev/null 2>&1 || die "docker not found. Install it first:
  curl -fsSL https://get.docker.com | sh
  (then log out/in or run: newgrp docker)"
docker compose version >/dev/null 2>&1 || die "docker compose plugin not found (install docker-compose-plugin)."
docker info >/dev/null 2>&1 || die "cannot talk to the docker daemon (permission denied?). Try: newgrp docker"
command -v curl >/dev/null 2>&1 || warn "curl not found — the post-start health checks will be skipped."

arch="$(uname -m)"
case "$arch" in
  aarch64|arm64|x86_64|amd64) : ;;
  *) warn "unusual architecture '$arch'; images may not be available." ;;
esac

# --------------------------------------------------------------- .env -----

gen_secret() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
  else
    head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

# Quote a value so that bash (the scripts source .env) and docker compose both
# read it back literally. They disagree on a backtick next to ' or \, so that
# combination returns 1.
env_quote() {
  local v="$1"
  if [[ "$v" != *[\'\\]* ]]; then printf "'%s'" "$v"; return 0; fi
  [[ "$v" != *\`* ]] || return 1
  v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; v="${v//\$/\\\$}"
  printf '"%s"' "$v"
}

first_run=0
if [[ -f "$ENV_FILE" ]]; then
  log "existing $ENV_FILE found — keeping its values"
  # shellcheck disable=SC1090
  bash -euc 'source "$1"' _ "./$ENV_FILE" >/dev/null 2>&1 || die "$ENV_FILE cannot be read by the shell.
Values with spaces or symbols need single quotes, e.g. SOULSEEK_PASS='my pa\$\$ word'
Check it with: bash -euc 'source ./$ENV_FILE'"
  # shellcheck disable=SC1090
  source "$ENV_FILE"
else
  first_run=1
fi

# --------------------------------------------------------------- ports ----
# Make sure every published port is actually free before starting anything.
# Fresh install: a conflict is resolved by picking the next free port (it
# gets written into the generated .env). Re-run: ports come from .env, so a
# conflict is a hard error pointing at the variable to change — silently
# picking a new port there would break links the user has already shared.

port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") >/dev/null 2>&1; }

# Ports published by our own stack do not count as conflicts: a re-run of
# this idempotent installer finds its own containers already listening.
own_ports=""
while read -r p; do [[ -n "$p" ]] && own_ports+=" $p"; done < <(
  docker ps --filter name=dashboard --filter name=slskd --filter name=navidrome \
            --format '{{.Names}}' 2>/dev/null \
    | while read -r c; do docker port "$c" 2>/dev/null; done \
    | sed -nE 's#.*[^0-9]([0-9]+)$#\1#p'   # "8080/tcp -> 0.0.0.0:8081" -> 8081
)

port_free() { # port -> 0 if free (or held by our own stack)
  local p="$1"
  port_in_use "$p" || return 0
  case " $own_ports " in *" $p "*) return 0 ;; esac
  return 1
}

pick_free_port() { # default -> next free port at or above the default
  local p="$1"
  while ! port_free "$p"; do
    (( p += 1 ))
    (( p < 65536 )) || die "no free port found at or above $1"
  done
  echo "$p"
}

port_holder() { # best-effort "what is on this port", for the error message
  ss -ltnp "sport = :$1" 2>/dev/null | tail -n +2 | head -1 || true
}

for var in DASHBOARD_PORT SLSKD_PORT SLSKD_PEER_PORT NAVIDROME_PORT; do
  cur="${!var:-}"
  if [[ -z "$cur" ]]; then
    case "$var" in
      DASHBOARD_PORT)  cur=8080 ;;
      SLSKD_PORT)      cur=5030 ;;
      SLSKD_PEER_PORT) cur=50300 ;;
      NAVIDROME_PORT)  cur=4533 ;;
    esac
  fi
  if ! port_free "$cur"; then
    if (( first_run )); then
      cur="$(pick_free_port "$cur")"
      log "$var: default port was in use — using $cur (written to $ENV_FILE)"
    else
      msg="$var=$cur is already in use by another service."
      holder="$(port_holder "$cur")"
      [[ -n "$holder" ]] && msg+="
$holder"
      msg+="
Set $var to a free port in $ENV_FILE (or stop that service) and re-run."
      die "$msg"
    fi
  fi
  export "$var=$cur"
done

if (( first_run )); then
  log "creating $ENV_FILE"
  soulseek_user=""
  soulseek_pass=""
  if [[ -t 0 ]]; then
    read -r -p "Soulseek username (Enter to skip, set later): " soulseek_user
    if [[ -n "$soulseek_user" ]]; then
      while :; do
        IFS= read -r -s -p "Soulseek password: " soulseek_pass; echo
        env_quote "$soulseek_pass" >/dev/null && break
        warn "a password with a backtick together with ' or \\ cannot be stored in $ENV_FILE — enter another, or press Enter to set it later."
      done
    fi
  fi
  data_root_q="$(env_quote "$DATA_ROOT")" || die "unsupported characters in DATA_ROOT: $DATA_ROOT"
  soulseek_user_q="$(env_quote "$soulseek_user")" || die "unsupported characters in the Soulseek username"
  soulseek_pass_q="$(env_quote "$soulseek_pass")"
  (umask 077; cat > "$ENV_FILE") <<EOF
# Generated by install.sh on $(date -u +%FT%TZ)
# Put values containing spaces or symbols in single quotes.
DATA_ROOT=$data_root_q
SECRET_KEY=$(gen_secret)
SLSKD_API_KEY=$(gen_secret)
SLSKD_WEB_PASS=$(gen_secret)
SOULSEEK_USER=$soulseek_user_q
SOULSEEK_PASS=$soulseek_pass_q
TZ=${TZ:-UTC}
# The containers run as this user and group, so they can write to DATA_ROOT.
PUID=${PUID:-$(id -u)}
PGID=${PGID:-$(id -g)}
# Host ports (install.sh resolves conflicts before writing; change here).
DASHBOARD_PORT=$DASHBOARD_PORT
SLSKD_PORT=$SLSKD_PORT
SLSKD_PEER_PORT=$SLSKD_PEER_PORT
NAVIDROME_PORT=$NAVIDROME_PORT
# Set to 0 to hide the copyable .env values on the dashboard /setup page.
#SETUP_SHOW_SECRETS=1
EOF
  chmod 600 "$ENV_FILE"
  [[ -n "$soulseek_user" ]] || warn "no Soulseek credentials yet — the stack still starts; add SOULSEEK_USER/SOULSEEK_PASS to $ENV_FILE and run 'docker compose up -d slskd' (the dashboard's Setup & Help page walks you through it)."
fi

# ------------------------------------------------------------- storage ----

log "preparing data directories under $DATA_ROOT"
mkdir -p "$DATA_ROOT"/{data,downloads/.staging,incomplete,inbox,music,needs-attention,slskd,navidrome}

# .env files from before PUID/PGID were written: match whoever owns the data.
if (( ! first_run )) && [[ -z "${PUID:-}" || -z "${PGID:-}" ]]; then
  PUID="${PUID:-$(stat -c %u "$DATA_ROOT/music")}"
  PGID="${PGID:-$(stat -c %g "$DATA_ROOT/music")}"
  log "adding PUID=$PUID PGID=$PGID to $ENV_FILE (owner of $DATA_ROOT/music)"
  printf '\nPUID=%s\nPGID=%s\n' "$PUID" "$PGID" >> "$ENV_FILE"
fi

# ---------------------------------------------------- inbox watcher ------

# The inbox timer imports anything dropped into $DATA_ROOT/inbox (or uploaded
# via the dashboard) within ~30s. The downloads timer imports slskd downloads
# within ~60s of them completing. Installed as systemd *user* units because
# the import scripts run docker as your user.
if command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1; then
  log "installing the import timers"
  install -d "$HOME/.config/systemd/user"
  for unit in inbox-import.service inbox-import.timer \
             downloads-import.service downloads-import.timer; do
    sed "s|__REPO_DIR__|$PWD|g" "systemd/$unit" > "$HOME/.config/systemd/user/$unit"
  done
  systemctl --user daemon-reload
  systemctl --user enable --now inbox-import.timer downloads-import.timer >/dev/null 2>&1 \
    && log "inbox-import.timer (30s) and downloads-import.timer (60s) enabled" \
    || warn "could not enable the import timers — start them with: systemctl --user enable --now inbox-import.timer downloads-import.timer"
else
  warn "no systemd user session — the import watchers were not installed. Start them manually with: ./inbox-import.sh and ./downloads-import.sh (or cron jobs)"
fi

# ---------------------------------------------------------- CD ripper -----

# Optional: watch the optical drive and rip discs into the inbox (cd-rip.sh).
# Only installed when a CD drive is present. Needs cd-paranoia + flac + eject;
# MusicBrainz tagging (recommended) also needs python3-discid or cd-discid.
cd_drive=""
if command -v lsblk >/dev/null 2>&1; then
  cd_drive=$(lsblk -ln -o NAME,TYPE 2>/dev/null | awk '$2 == "rom" {print "/dev/" $1; exit}')
fi
if [[ -z "$cd_drive" ]]; then
  for x in /sys/class/scsi_cd/*; do
    [[ -e "$x" ]] && { cd_drive="/dev/$(basename "$x")"; break; }
  done
fi

if [[ -z "$cd_drive" ]]; then
  log "no optical drive — skipping the CD ripper"
else
  log "optical drive detected: $cd_drive"
  if ! { command -v cd-paranoia >/dev/null 2>&1 || command -v cdparanoia >/dev/null 2>&1; } \
     || ! command -v flac >/dev/null 2>&1 \
     || ! command -v eject >/dev/null 2>&1; then
    do_install="y"
    if [[ -t 0 ]]; then
      read -r -p "Install CD ripping tools (cdparanoia, flac, eject, discid bindings)? [Y/n] " do_install
    fi
    if [[ "$do_install" != [nN]* ]]; then
      if command -v pacman >/dev/null 2>&1; then
        sudo pacman -S --needed --noconfirm cdparanoia flac python-discid eject \
          || warn "could not install CD tools — see README (Ripping CDs)"
      elif command -v apt-get >/dev/null 2>&1; then
        # Debian/Ubuntu: the discid module is python3-libdiscid (python3-discid
        # is the Arch name); cd-discid is a small CLI fallback for the tagger.
        sudo apt-get install -y cdparanoia flac python3-libdiscid cd-discid eject \
          || warn "could not install CD tools — see README (Ripping CDs)"
      elif command -v dnf >/dev/null 2>&1; then
        sudo dnf install -y cdparanoia flac python3-libdiscid eject \
          || sudo dnf install -y libcdio-paranoia flac python-discid eject \
          || warn "could not install CD tools — see README (Ripping CDs)"
      elif command -v zypper >/dev/null 2>&1; then
        sudo zypper --non-interactive install cdparanoia flac python3-discid eject \
          || sudo zypper --non-interactive install cdparanoia flac python-discid eject \
          || warn "could not install CD tools — see README (Ripping CDs)"
      else
        warn "no known package manager — install cd-paranoia, flac and eject manually (README: Ripping CDs)"
      fi
    else
      warn "skipped — install cd-paranoia, flac and eject manually to enable CD ripping (README: Ripping CDs)"
    fi
  fi

  if { command -v cd-paranoia >/dev/null 2>&1 || command -v cdparanoia >/dev/null 2>&1; } \
     && command -v flac >/dev/null 2>&1 \
     && command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1; then
    log "installing the cd-rip timer"
    install -d "$HOME/.config/systemd/user"
    for unit in cd-rip.service cd-rip.timer; do
      sed "s|__REPO_DIR__|$PWD|g" "systemd/$unit" > "$HOME/.config/systemd/user/$unit"
    done
    systemctl --user daemon-reload
    systemctl --user enable --now cd-rip.timer >/dev/null 2>&1 \
      && log "cd-rip.timer enabled (every 30s)" \
      || warn "could not enable cd-rip.timer — start it with: systemctl --user enable --now cd-rip.timer"
  fi
fi

# ------------------------------------------------------------- launch -----

# The inbox/CD timers are systemd *user* units: they stop when you log out
# unless lingering is enabled for this user.
if command -v systemctl >/dev/null 2>&1 && command -v loginctl >/dev/null 2>&1; then
  linger_user="${USER:-$(id -un)}"
  linger="$(loginctl show-user "$linger_user" -p Linger --value 2>/dev/null || true)"
  if [[ "$linger" != "yes" ]]; then
    # A user may enable lingering for themselves (no sudo needed), so offer
    # to do it right here instead of leaving the timers one logout away from
    # silently stopping.
    if [[ -t 0 && -t 1 ]]; then
      read -r -p "Enable systemd lingering so the import timers keep running after logout? [Y/n] " enable_linger
      if [[ "${enable_linger}" != [nN]* ]]; then
        if loginctl enable-linger "$linger_user" >/dev/null 2>&1; then
          log "lingering enabled for $linger_user — the timers survive logout"
        else
          warn "could not enable lingering automatically — run once: sudo loginctl enable-linger $linger_user"
        fi
      else
        warn "skipped — systemd user timers stop when you log out; re-enable with: sudo loginctl enable-linger $linger_user"
      fi
    else
      warn "systemd user timers stop when you log out — enable lingering once: sudo loginctl enable-linger $linger_user"
    fi
  fi
fi

# --build refreshes the locally built dashboard image when dashboard/ changed.
log "starting the stack (rebuilds the dashboard image)"
docker compose up -d --build

# ------------------------------------------------------------ health ------

failed_file="$(mktemp)"
trap 'rm -f "$failed_file"' EXIT

wait_for() { # name url
  local name="$1" url="$2" i
  for ((i = 1; i <= 60; i++)); do
    if curl -sf -o /dev/null --max-time 3 "$url"; then
      log "$name is up"
      return 0
    fi
    sleep 2
  done
  warn "$name did not answer at $url within 2 minutes — check: docker compose logs $name"
  echo "$name" >> "$failed_file"
}

if command -v curl >/dev/null 2>&1; then
  log "waiting for services (first run pulls images and can take a while)"
  wait_for "dashboard" "http://localhost:${DASHBOARD_PORT:-8080}/" &
  wait_for "slskd"     "http://localhost:${SLSKD_PORT:-5030}/" &
  wait_for "navidrome" "http://localhost:${NAVIDROME_PORT:-4533}/" &
  wait
else
  warn "skipping health checks (no curl) — verify with: docker compose ps"
fi

services_failed=0
if [[ -s "$failed_file" ]]; then
  services_failed=1
  warn "not answering yet: $(tr '\n' ' ' < "$failed_file") — inspect with: docker compose ps && docker compose logs"
fi

# ------------------------------------------------------------- summary ----

dash_port="${DASHBOARD_PORT:-8080}"
dash_url="http://localhost:$dash_port/"
setup_url="http://localhost:$dash_port/setup"
# hostname(1) varies: util-linux/Debian support -I, Arch's inetutils does
# not (it exits 64) — and under pipefail that would kill the script here.
# Fall back to iproute2 either way.
lan_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
[[ -n "$lan_ip" ]] || lan_ip="$(ip -4 -o addr show scope global 2>/dev/null \
  | awk '{split($4,a,"/"); print a[1]; exit}' || true)"
echo
if (( services_failed )); then
  log "music-stack started, but some services are not answering yet."
else
  log "music-stack is running. Open the dashboard:"
fi
echo
echo "  local:   $dash_url"
[[ -n "$lan_ip" ]] && echo "  LAN:     http://$lan_ip:$dash_port/"
echo
echo "First-run setup: open $setup_url"
echo "  A live checklist (turns green as you go) and copy buttons for the values you need:"
echo "  slskd URL http://slskd:5030, the API key from $ENV_FILE, and the slskd web login."
echo "  Service UIs: Navidrome :${NAVIDROME_PORT:-4533}   slskd :${SLSKD_PORT:-5030}"
echo
echo "Search Soulseek in the slskd web UI; completed downloads are tagged by beets"
echo "and filed into the library within ~60s, then streamed by Navidrome."
echo
echo "Drag-and-drop import: drop music on the dashboard and it lands in $DATA_ROOT/inbox,"
echo "tagged and filed automatically within ~30s. Music that beets cannot match lands in"
echo "$DATA_ROOT/needs-attention/."
echo
echo "Remote listening: install Tailscale on this machine and your phone, then use"
echo "  http://<tailnet-name>:$dash_port/ and point a Subsonic app at port ${NAVIDROME_PORT:-4533}."

# On a fresh local install, open the setup page for the user (desktop only).
if [[ "$first_run" == 1 && -t 1 && -z "${NO_OPEN:-}" && -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] \
   && command -v xdg-open >/dev/null 2>&1; then
  log "opening $setup_url in your browser"
  (xdg-open "$setup_url" >/dev/null 2>&1 &) || true
fi

exit "$services_failed"
