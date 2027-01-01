#!/usr/bin/env bash
#
# music-stack installer — Soulseek -> slskd -> beets -> Navidrome, plus a
# dashboard with drag-and-drop import.
#
# Works in four steps: check the machine (changes nothing), ask everything at
# once, do the work, confirm it all runs. Safe to re-run: .env values are kept.
#
set -euo pipefail
cd "$(dirname "$0")"

usage() {
  cat <<'EOF'
Usage: ./install.sh [--yes]

  -y, --yes    ask nothing: accept every default, including installing Docker
               and missing packages with sudo (on Arch this can mean a full
               system upgrade, if the package lists are out of date)
  -h, --help   show this help

Settings for a first install, read from the environment:
  DATA_ROOT                      where music and state live (~/music-stack-data)
  SOULSEEK_USER, SOULSEEK_PASS   Soulseek account
  SHARE_LIBRARY=no               do not share your music with other Soulseek users
  DASHBOARD_PORT, SLSKD_PORT, SLSKD_PEER_PORT, NAVIDROME_PORT, TZ, PUID, PGID
  NO_OPEN=1                      do not open the setup page in a browser

Unattended example:
  SOULSEEK_USER=me SOULSEEK_PASS='secret' DATA_ROOT=/mnt/disk/music ./install.sh --yes
EOF
}

ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    -y|--yes)  ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *)         usage >&2; exit 2 ;;
  esac
done

ENV_FILE=".env"
UNIT_DIR="$HOME/.config/systemd/user"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

interactive() { (( ! ASSUME_YES )) && [[ -t 0 ]]; }

confirm() { # question -> 0 for yes (the default)
  local answer
  (( ASSUME_YES )) && return 0
  [[ -t 0 ]] || die "no terminal to ask: \"$1\"
Run ./install.sh in a terminal, or pass --yes to accept the defaults."
  read -r -p "$1 [Y/n] " answer
  [[ "$answer" != [nN]* ]]
}

offer() { # like confirm, for optional extras: without a terminal, means no
  (( ASSUME_YES )) || [[ -t 0 ]] || return 1
  confirm "$1"
}

as_root() { if (( EUID == 0 )); then "$@"; else sudo "$@"; fi; }

gen_secret() { head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; }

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

set_env() { # KEY VALUE -> replace or append KEY in .env
  local key="$1" quoted line found=0
  quoted="$(env_quote "$2")"
  (
    umask 077
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" == "$key="* ]]; then
        (( found )) || printf '%s=%s\n' "$key" "$quoted"
        found=1
      else
        printf '%s\n' "$line"
      fi
    done < "$ENV_FILE" > "$ENV_FILE.tmp"
    (( found )) || printf '%s=%s\n' "$key" "$quoted" >> "$ENV_FILE.tmp"
  )
  mv "$ENV_FILE.tmp" "$ENV_FILE"
}

# ============================================================== 1. check ===
# Nothing in this section changes the machine.

[[ -z "${SUDO_USER:-}" || "$EUID" != 0 ]] \
  || die "run this as your normal user, without sudo. It asks for sudo when it needs it."
[[ "$PWD" != *[[:space:]]* ]] \
  || die "this folder's path contains spaces, which the systemd timers cannot handle: $PWD"

case "$(uname -m)" in
  aarch64|arm64|x86_64|amd64) ;;
  *) warn "unusual architecture '$(uname -m)'; images may not be available." ;;
esac

# --- existing configuration

first_run=1
if [[ -f "$ENV_FILE" ]]; then
  first_run=0
  asked_root="${DATA_ROOT:-}"
  # shellcheck disable=SC2016
  bash -euc 'source "$1"' _ "./$ENV_FILE" >/dev/null 2>&1 || die "$ENV_FILE cannot be read by the shell.
Values with spaces or symbols need single quotes, e.g. SOULSEEK_PASS='my pa\$\$ word'
Check it with: bash -euc 'source ./$ENV_FILE'"
  env_user="${SOULSEEK_USER:-}" env_pass="${SOULSEEK_PASS:-}"
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  [[ -n "${DATA_ROOT:-}" ]] || die "DATA_ROOT is missing from $ENV_FILE."
  log "existing $ENV_FILE found — keeping its values"
  [[ -z "$asked_root" || "$asked_root" == "$DATA_ROOT" ]] \
    || warn "ignoring DATA_ROOT=$asked_root: $ENV_FILE already says $DATA_ROOT."
  # Credentials skipped last time can be supplied on a re-run.
  if [[ -z "${SOULSEEK_USER:-}" ]]; then SOULSEEK_USER="$env_user" SOULSEEK_PASS="$env_pass"; fi
fi

# --- docker

# Upgrading the kernel on Arch removes the running kernel's modules, and Docker
# cannot start until the machine boots the new one.
kernel_replaced() { have pacman && [[ ! -d "/usr/lib/modules/$(uname -r)" ]]; }
reboot_first() { die "the kernel was upgraded, and Docker needs the new one.
Reboot, then run ./install.sh again."; }

# A shell opened before the user joined the docker group cannot reach the
# daemon yet; sg applies the group without logging out.
use_docker_group() {
  docker info >/dev/null 2>&1 && return 0
  have sg && [[ " $(id -nG "$(id -un)") " == *" docker "* ]] \
    && sg docker -c "docker info" >/dev/null 2>&1 || return 1
  docker() { sg docker -c "$(printf '%q ' docker "$@")"; }
}

need_docker=0
if ! have docker; then
  need_docker=1
  [[ ! -e /run/ostree-booted ]] || die "Docker is not installed, and this system's packages are part of its image.
Add Docker to the image, reboot, then run ./install.sh again:
  sudo rpm-ostree install moby-engine docker-compose"
elif [[ "$(docker --version 2>/dev/null)" == *podman* ]]; then
  die "the 'docker' command here is Podman, which this stack does not support.
Remove it (sudo dnf remove podman-docker), then run ./install.sh again to install Docker."
else
  use_docker_group || ! kernel_replaced || reboot_first
  use_docker_group || die "cannot talk to the Docker daemon. Is it running, and may you use it?
  sudo systemctl enable --now docker
  sudo usermod -aG docker $(id -un)
Then run ./install.sh again."
  docker compose version >/dev/null 2>&1 \
    || die "the Docker compose plugin is missing. Install docker-compose-plugin (Arch: docker-compose)."
fi

# --- systemd user session (runs the import timers)

have_systemd=0
if have systemctl && systemctl --user list-timers >/dev/null 2>&1; then have_systemd=1; fi
need_linger=0
if (( have_systemd )) && have loginctl \
   && [[ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)" != yes ]]; then
  need_linger=1
fi

# --- another copy of the stack

# Container and unit names are fixed, so a second copy would take over the
# first one's timers and then fail on its container names.
other_copy() { die "another copy of this stack is active in $1 ($2).
Update that copy instead, or stop it first:
  (cd '$1' && docker compose down)
  systemctl --user disable --now inbox-import.timer downloads-import.timer cd-rip.timer"; }

here="$(pwd -P)"
if (( ! need_docker )); then
  for c in music-dashboard beets slskd navidrome; do
    owner="$(docker container inspect -f \
      '{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}' \
      "$c" 2>/dev/null)" || continue
    dir="${owner#*|}"
    [[ -n "$dir" ]] || die "a container named '$c' already exists and is not part of this stack. Rename or remove it first."
    [[ "$(realpath -m "$dir")" == "$here" ]] && continue
    [[ ! -d "$dir" && "${owner%%|*}" == music-stack ]] && continue   # this repo was moved
    other_copy "$dir" "container $c"
  done
fi
if (( have_systemd )) && systemctl --user is-enabled inbox-import.timer >/dev/null 2>&1; then
  script="$(sed -n 's/^ExecStart=//p' "$UNIT_DIR/inbox-import.service" 2>/dev/null || true)"
  if [[ -x "$script" && "$(realpath -m "$(dirname "$script")")" != "$here" ]]; then
    other_copy "$(dirname "$script")" "inbox-import.timer"
  fi
fi

# --- packages

pm=""
for candidate in apt-get pacman dnf zypper; do
  if have "$candidate"; then pm="$candidate"; break; fi
done
[[ ! -e /run/ostree-booted ]] || pm=""   # image-based: packages need rpm-ostree and a reboot

# Arch mirrors drop old versions, so out-of-date package lists give 404s.
# Refreshing the lists without upgrading everything is unsupported there.
upgraded=0
pacman_install() {
  as_root pacman -S --needed --noconfirm "$@" && return 0
  (( ! upgraded )) || return 1
  confirm "Could not install $*, most likely because the package lists are out of date. Upgrade the whole system and try again? (pacman -Syu)" \
    || return 1
  upgraded=1
  as_root pacman -Syu --needed --noconfirm "$@"
}

install_pkgs() { # package names for this distribution
  case "$pm" in
    apt-get) as_root apt-get update -qq && as_root apt-get install -y "$@" ;;
    pacman)  pacman_install "$@" ;;
    dnf)     as_root dnf install -y "$@" ;;
    zypper)  as_root zypper --non-interactive install "$@" ;;
    *)       return 1 ;;
  esac
}

missing=() required_missing=()
need_tool() { required_missing+=("$1"); missing+=("$2"); }
have curl    || need_tool curl curl
have flock   || need_tool flock util-linux
have python3 || need_tool python3 "$([[ $pm == pacman ]] && echo python || echo python3)"
# Archives: bsdtar opens zip, 7z and rar, so it covers whichever is missing.
if ! have bsdtar && ! { have unzip && have 7z && have unrar; }; then
  case "$pm" in
    apt-get) missing+=(libarchive-tools) ;;
    pacman)  missing+=(libarchive) ;;
    *)       missing+=(bsdtar) ;;
  esac
fi

# --- optical drive (optional CD ripping)

have_cd_tools() { { have cd-paranoia || have cdparanoia; } && have flac && have eject; }
cd_drive=""
if have lsblk; then
  cd_drive="$(lsblk -ln -o NAME,TYPE 2>/dev/null | awk '$2 == "rom" && !d {d = "/dev/" $1} END {print d}')"
fi

# --- ports

port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") >/dev/null 2>&1; }

# Ports held by our own containers are not conflicts. (Other copies of the
# stack were ruled out above, so these names are ours.)
own_ports=" "
if (( ! need_docker )); then
  for c in music-dashboard slskd navidrome; do
    own_ports+="$(docker port "$c" 2>/dev/null | sed -nE 's/.*:([0-9]+)$/\1/p' | tr '\n' ' ' || true) "
  done
fi
port_free() { ! port_in_use "$1" || [[ "$own_ports" == *" $1 "* ]]; }

taken=" " moved_ports=()
for spec in DASHBOARD_PORT:8080 SLSKD_PORT:5030 SLSKD_PEER_PORT:50300 NAVIDROME_PORT:4533; do
  var="${spec%%:*}" wanted="${spec##*:}"
  wanted="${!var:-$wanted}" port="$wanted"
  if (( first_run )); then
    while ! port_free "$port" || [[ "$taken" == *" $port "* ]]; do
      (( ++port < 65536 )) || die "no free port found at or above $wanted for $var"
    done
    [[ "$port" == "$wanted" ]] || moved_ports+=("$var: $wanted is in use, using $port")
  elif ! port_free "$port"; then
    # Moving a port on a re-run would break links already in use.
    die "$var=$port is in use by another program.
$(ss -ltnp "sport = :$port" 2>/dev/null | tail -n +2 | head -1 || true)
Set $var to a free port in $ENV_FILE, or stop that program, and re-run."
  fi
  taken+="$port "
  export "$var=$port"
done

# --- data folder

check_data_root() { # path -> 0 if usable, else prints why not
  local path="$1" parent
  [[ "$path" == /* ]] || { echo "it must be an absolute path"; return 1; }
  { [[ "$path" != *:* ]] && env_quote "$path" >/dev/null; } \
    || { echo "it contains characters Docker cannot handle"; return 1; }
  path="$(realpath -m "$path")"
  [[ "$path/" != "$here/"* ]] || { echo "it is inside this repository ($here)"; return 1; }
  parent="$path"
  while [[ ! -e "$parent" ]]; do parent="$(dirname "$parent")"; done
  [[ -d "$parent" && -w "$parent" ]] || { echo "you cannot write to $parent"; return 1; }
}

if (( first_run )); then
  data_root="${DATA_ROOT:-$HOME/music-stack-data}"
  reason="$(check_data_root "$data_root")" || die "cannot use DATA_ROOT=$data_root: $reason"
fi

# ================================================================ 2. ask ===
# Every question, together. After this the script runs on its own.

read_soulseek_pass() {
  while :; do
    IFS= read -r -s -p "Soulseek password: " SOULSEEK_PASS; echo
    env_quote "$SOULSEEK_PASS" >/dev/null && return 0
    warn "a backtick together with ' or \\ cannot be stored in $ENV_FILE — use another password."
  done
}

for note in ${moved_ports[@]+"${moved_ports[@]}"}; do log "$note"; done

if (( need_docker )); then
  confirm "Docker is not installed. Install it now? (sudo; adds you to the docker group, which is root-equivalent)" \
    || die "Docker is required: https://docs.docker.com/engine/install/"
fi

install_missing=0
if (( ${#required_missing[@]} )); then
  [[ -n "$pm" ]] && confirm "Install required packages: ${missing[*]}? (sudo)" \
    || die "required tools are missing: ${required_missing[*]}"
  install_missing=1
elif (( ${#missing[@]} )); then
  if [[ -n "$pm" ]] && offer "Install ${missing[*]}, to import every archive type? (sudo)"; then
    install_missing=1
  else
    warn "without bsdtar, some of .zip/.7z/.rar cannot be imported."
  fi
fi

if (( first_run )) && interactive && [[ -z "${DATA_ROOT:-}" ]]; then
  while :; do
    read -r -p "Folder for music and data [$data_root]: " answer
    answer="${answer:-$data_root}"
    # shellcheck disable=SC2088
    [[ "$answer" == "~" || "$answer" == "~/"* ]] && answer="$HOME${answer:1}"
    if reason="$(check_data_root "$answer")"; then data_root="$answer"; break; fi
    warn "cannot use $answer: $reason"
  done
fi

SOULSEEK_USER="${SOULSEEK_USER:-}" SOULSEEK_PASS="${SOULSEEK_PASS:-}"
login_added=0
if (( ! first_run )) && ! grep -qE "^SOULSEEK_USER=['\"]?[^'\"]" "$ENV_FILE"; then login_added=1; fi
if [[ -z "$SOULSEEK_USER" ]] && interactive; then
  read -r -p "Soulseek username (Enter to skip for now): " SOULSEEK_USER
fi
if [[ -n "$SOULSEEK_USER" && -z "$SOULSEEK_PASS" ]] && interactive; then read_soulseek_pass; fi
for v in "$SOULSEEK_USER" "$SOULSEEK_PASS"; do
  env_quote "$v" >/dev/null || die "the Soulseek login has a backtick together with ' or \\, which $ENV_FILE cannot store."
done

# Soulseek runs on sharing, but the choice is the user's. Asked along with the
# login; SOULSEEK_SHARE in .env holds the answer.
NO_SHARE='!/music'
if [[ -z "${SOULSEEK_SHARE+set}" && -n "$SOULSEEK_USER" ]]; then
  if [[ "${SHARE_LIBRARY:-}" == [nN0]* ]]; then
    SOULSEEK_SHARE="$NO_SHARE"
  elif [[ -z "${SHARE_LIBRARY:-}" ]] && interactive && (( first_run || login_added )) \
      && ! confirm "Share your music library with other Soulseek users? (read-only; many users refuse uploads to people who share nothing)"; then
    SOULSEEK_SHARE="$NO_SHARE"
  fi
fi

install_cd=0 cd_rip=0
if [[ -n "$cd_drive" ]] && (( have_systemd )); then
  if have_cd_tools; then
    cd_rip=1
  elif [[ -n "$pm" ]] && offer "CD drive found ($cd_drive). Rip inserted discs automatically? (installs ripping tools)"; then
    install_cd=1
  fi
fi

enable_linger=0
if (( need_linger )) && offer "Keep importing music while you are logged out?"; then enable_linger=1; fi

# ================================================================= 3. do ===

if (( install_missing )); then
  log "installing ${missing[*]}"
  if ! install_pkgs "${missing[@]}"; then
    (( ${#required_missing[@]} == 0 )) || die "could not install: ${missing[*]}"
    warn "could not install ${missing[*]} — some archive types will not import."
  fi
fi

if (( need_docker )); then
  log "installing Docker"
  # Docker's own script rejects distributions it does not know, such as
  # Nobara. Fedora's packages work on those.
  # shellcheck disable=SC1091
  os_id="$(. /etc/os-release 2>/dev/null && echo "${ID:-}")" || os_id=""
  if [[ "$pm" == pacman ]]; then
    install_pkgs docker docker-compose docker-buildx || die "could not install Docker"
  elif [[ "$pm" == dnf && ! "$os_id" =~ ^(fedora|fedora-asahi-remix|rhel|centos|rocky|almalinux|ol)$ ]]; then
    install_pkgs moby-engine docker-compose \
      || die "could not install Docker: https://docs.docker.com/engine/install/"
  else
    docker_script="$(mktemp)"
    curl -fsSL https://get.docker.com -o "$docker_script" || die "could not download https://get.docker.com"
    as_root sh "$docker_script" || die "Docker's installer failed: https://docs.docker.com/engine/install/"
    rm -f "$docker_script"
  fi
  (( EUID == 0 )) || as_root usermod -aG docker "$(id -un)"
  if have systemctl && ! as_root systemctl enable --now docker; then
    ! kernel_replaced || reboot_first
    die "Docker is installed but does not start — see: journalctl -u docker"
  fi
  hash -r
  use_docker_group || die "Docker is installed. Log out and back in, then run ./install.sh again."
fi

if (( install_cd )); then
  log "installing CD ripping tools"
  case "$pm" in
    apt-get) install_pkgs cdparanoia flac python3-libdiscid cd-discid eject ;;
    pacman)  install_pkgs cdparanoia flac python-discid ;;   # eject is in util-linux
    dnf)     install_pkgs cdparanoia flac python3-libdiscid eject \
               || install_pkgs cdparanoia flac eject ;;         # EPEL has no discid
    zypper)  install_pkgs cdparanoia flac python3-discid eject \
               || install_pkgs cdparanoia flac python-discid eject ;;
  esac || true
  if have_cd_tools; then
    cd_rip=1
  else
    warn "CD ripping is off: could not install its tools (README: Ripping CDs)."
    [[ "$pm" != dnf ]] || warn "on RHEL, AlmaLinux and Rocky they are in EPEL: enable it, then run ./install.sh again."
  fi
fi

if (( first_run )); then
  DATA_ROOT="$data_root"
  PUID="${PUID:-$(id -u)}" PGID="${PGID:-$(id -g)}"
  log "creating $ENV_FILE"
  (umask 077; cat > "$ENV_FILE") <<EOF
# Generated by install.sh on $(date -u +%FT%TZ)
# Put values containing spaces or symbols in single quotes.
DATA_ROOT=$(env_quote "$DATA_ROOT")
SLSKD_API_KEY=$(gen_secret)
SLSKD_WEB_PASS=$(gen_secret)
SOULSEEK_USER=$(env_quote "$SOULSEEK_USER")
SOULSEEK_PASS=$(env_quote "$SOULSEEK_PASS")
TZ=$(env_quote "${TZ:-$(timedatectl show -p Timezone --value 2>/dev/null || echo UTC)}")
# The containers run as this user and group, so they can write to DATA_ROOT.
PUID=$PUID
PGID=$PGID
# Host ports (install.sh resolves conflicts before writing; change here).
DASHBOARD_PORT=$DASHBOARD_PORT
SLSKD_PORT=$SLSKD_PORT
SLSKD_PEER_PORT=$SLSKD_PEER_PORT
NAVIDROME_PORT=$NAVIDROME_PORT
# Set to 0 to hide the slskd web login on the dashboard /setup page.
#SETUP_SHOW_SECRETS=1
EOF
elif (( login_added )) && [[ -n "$SOULSEEK_USER" ]]; then
  log "adding the Soulseek login to $ENV_FILE"
  set_env SOULSEEK_USER "$SOULSEEK_USER"
  set_env SOULSEEK_PASS "$SOULSEEK_PASS"
fi

if [[ "${SOULSEEK_SHARE:-}" == "$NO_SHARE" ]]; then set_env SOULSEEK_SHARE "$NO_SHARE"; fi

log "preparing $DATA_ROOT"
mkdir -p "$DATA_ROOT"/{data,downloads/.staging,incomplete,inbox,music,needs-attention,slskd,navidrome}

# .env files from before PUID/PGID were written: match whoever owns the data.
if (( ! first_run )) && [[ -z "${PUID:-}" || -z "${PGID:-}" ]]; then
  PUID="${PUID:-$(stat -c %u "$DATA_ROOT/music")}"
  PGID="${PGID:-$(stat -c %g "$DATA_ROOT/music")}"
  log "adding PUID=$PUID PGID=$PGID to $ENV_FILE (owner of $DATA_ROOT/music)"
  set_env PUID "$PUID"
  set_env PGID "$PGID"
fi

# From here on compose must read .env itself: exported copies would win.
export -n SOULSEEK_USER SOULSEEK_PASS SOULSEEK_SHARE DATA_ROOT PUID PGID TZ

log "starting the stack (the first run downloads images, which can take a while)"
docker compose up -d --build || die "docker compose failed — see the output above.
If it mentions a pull rate limit (429), run 'docker login' and try again."

if (( have_systemd )); then
  units=(inbox-import downloads-import)
  (( ! cd_rip )) || units+=(cd-rip)
  install -d "$UNIT_DIR"
  for unit in "${units[@]}"; do
    for kind in service timer; do
      sed "s|__REPO_DIR__|$PWD|g" "systemd/$unit.$kind" > "$UNIT_DIR/$unit.$kind"
    done
  done
  systemctl --user daemon-reload
  if systemctl --user enable --now "${units[@]/%/.timer}" >/dev/null 2>&1; then
    log "import timers running: ${units[*]}"
  else
    warn "could not enable the import timers — try: systemctl --user enable --now ${units[*]/%/.timer}"
  fi
  if (( enable_linger )); then
    loginctl enable-linger "$(id -un)" >/dev/null 2>&1 || as_root loginctl enable-linger "$(id -un)" \
      || warn "could not enable lingering — imports pause while you are logged out."
  elif (( need_linger )); then
    warn "imports pause while you are logged out. To change that: loginctl enable-linger"
  fi
else
  warn "no systemd user session, so nothing imports automatically. Run ./inbox-import.sh and ./downloads-import.sh from cron."
fi

# ============================================================ 4. confirm ===

failed=()
wait_for() { # name port
  local i
  for ((i = 0; i < 120; i++)); do
    if curl -sf -o /dev/null --max-time 3 "http://localhost:$2/"; then return 0; fi
    sleep 1
  done
  failed+=("$1")
}
log "waiting for the services to answer"
wait_for dashboard "$DASHBOARD_PORT"
wait_for slskd "$SLSKD_PORT"
wait_for navidrome "$NAVIDROME_PORT"

# shellcheck disable=SC1090
api_key="$(source "$ENV_FILE"; printf %s "$SLSKD_API_KEY")"

soulseek_state() { # -> ok | rejected | waiting
  local server logs
  server="$(curl -sf --max-time 3 -H "X-API-Key: $api_key" "http://localhost:$SLSKD_PORT/api/v0/server" || true)"
  if [[ "$server" == *'"isLoggedIn":true'* ]]; then echo ok; return; fi
  logs="$(docker logs --since "$(docker container inspect -f '{{.State.StartedAt}}' slskd)" slskd 2>&1 || true)"
  if grep -qiE 'INVALIDPASS|INVALIDUSERNAME|invalid username or password' <<<"$logs"; then
    echo rejected
  else
    echo waiting
  fi
}

soulseek="skipped"
if [[ -n "$SOULSEEK_USER" && " ${failed[*]-} " != *" slskd "* ]]; then
  log "logging in to Soulseek as $SOULSEEK_USER"
  while :; do
    for ((i = 0; i < 30; i++)); do
      soulseek="$(soulseek_state)"
      [[ "$soulseek" == waiting ]] || break
      sleep 1
    done
    [[ "$soulseek" == rejected ]] && interactive || break
    warn "Soulseek rejected that username or password."
    read -r -p "Soulseek username (Enter to leave it for later): " answer
    [[ -n "$answer" ]] || break
    env_quote "$answer" >/dev/null || { warn "that username cannot be stored in $ENV_FILE."; break; }
    SOULSEEK_USER="$answer"
    read_soulseek_pass
    set_env SOULSEEK_USER "$SOULSEEK_USER"
    set_env SOULSEEK_PASS "$SOULSEEK_PASS"
    docker compose up -d slskd dashboard >/dev/null 2>&1 \
      || die "could not restart slskd — see: docker compose logs slskd"
    wait_for slskd "$SLSKD_PORT"
  done
fi

lan_ip="$(ip -4 -o route get 1.1.1.1 2>/dev/null | sed -nE 's/.* src ([0-9.]+).*/\1/p' || true)"
setup_url="http://localhost:$DASHBOARD_PORT/setup"

echo
if (( ${#failed[@]} )); then
  warn "not answering yet: ${failed[*]} — see: docker compose logs ${failed[*]}"
else
  log "music-stack is running."
fi
case "$soulseek" in
  ok)       log "Soulseek: connected as $SOULSEEK_USER" ;;
  rejected) warn "Soulseek rejected the login. Correct SOULSEEK_USER and SOULSEEK_PASS in $ENV_FILE, then re-run ./install.sh" ;;
  waiting)  warn "Soulseek has not connected yet. It may be slow or down; the setup page shows when it connects." ;;
  skipped)  [[ -n "$SOULSEEK_USER" ]] || warn "no Soulseek account set. Re-run ./install.sh to add one." ;;
esac
if [[ -n "$SOULSEEK_USER" ]]; then
  if [[ "${SOULSEEK_SHARE:-}" == "$NO_SHARE" ]]; then
    log "Sharing: off. To share your library, remove SOULSEEK_SHARE from $ENV_FILE and re-run ./install.sh"
  elif [[ -z "${SOULSEEK_SHARE+set}" ]]; then
    log "Sharing: other Soulseek users can download from $DATA_ROOT/music. To stop, set SOULSEEK_SHARE='$NO_SHARE' in $ENV_FILE and re-run ./install.sh"
  fi
fi
echo
echo "  Dashboard:  http://localhost:$DASHBOARD_PORT/"
[[ -z "$lan_ip" ]] || echo "  On the LAN: http://$lan_ip:$DASHBOARD_PORT/"
echo "  Your data:  $DATA_ROOT"
echo
echo "Next: create your Navidrome user, from the checklist at $setup_url"

if (( first_run )) && [[ -t 1 && -z "${NO_OPEN:-}" && -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] && have xdg-open; then
  (xdg-open "$setup_url" >/dev/null 2>&1 &) || true
fi

(( ${#failed[@]} == 0 )) || exit 1
[[ "$soulseek" != rejected ]] || exit 1
