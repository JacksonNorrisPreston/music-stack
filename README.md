# Music Stack

A self-contained, reproducible music stack: discover music on Soulseek in
slskd's web UI, have beets tag and file it into a library, and stream it
anywhere with Navidrome — plus a dashboard page linking to the web UIs with
a drag-and-drop inbox for music that arrives outside Soulseek. Deliberately
slim: no all-in-one music app, just the pieces wired together.

```
Soulseek ──> slskd (search + downloads UI)
                          │
              downloads-import.timer (~60s)
                          │
                     beets (tag + file)
                          │
inbox / dashboard upload ─┤   (inbox-import.timer, ~30s)
                          ▼
                       music library
                          │
                          ▼
                    Navidrome (streaming)
                          │
        phone / Subsonic app (LAN, tailnet, …)

dashboard (http://…:8080) links to the UIs and has a drag-and-drop
import zone that feeds the inbox.
```

## Requirements

- Linux with Docker and the compose plugin (the official
  [get.docker.com](https://get.docker.com) script works everywhere).
- **Raspberry Pi: use a 64-bit OS.** All images publish arm64 builds. A Pi 4
  or 5 with 4+ GB RAM and a decent disk/SSD is plenty.
- Any x86_64 Linux box works too — every image publishes amd64 builds, so
  a standard VPS or a repurposed laptop runs the identical stack.
- A Soulseek account (slskd cannot register — create one in the official
  SoulseekQt client first: <https://www.slsknet.org/news/node/1>).
- `curl` (used by the installer's health checks; everything else is just
  Docker). On a fresh VPS you may hit Docker Hub's anonymous pull limits —
  `docker login` first if pulls fail with 429s.

## Quick start

```bash
git clone https://github.com/JacksonNorrisPreston/music-stack music-stack
cd music-stack
./install.sh
```

The installer:

1. checks Docker and the architecture,
2. checks that the ports it publishes (`8080`, `5030`, `50300`, `4533`)
   are free — on a first run a conflict is resolved by picking the next
   free port and recording it in `.env`; on a re-run it fails with a clear
   "port in use" message instead of breaking silently,
3. generates `.env` with random secrets (it asks for your Soulseek
   credentials; you can skip — the stack still starts and the setup page
   shows how to add them later),
4. creates the data directories (default `~/music-stack`, override with
   `DATA_ROOT=/mnt/bigdisk/music-stack ./install.sh`),
5. installs the import timers (inbox + completed-slskd-downloads, and the
   CD-rip timer if a drive is present) and offers to enable `loginctl
   enable-linger` for you, so they keep running after you log out,
6. starts the stack (`docker compose up -d --build`, so the locally built
   dashboard image is always current) and waits until every service answers,
7. prints the URLs and the **Setup & Help** page (`http://<host>:8080/setup`),
   which walks through the remaining first-run steps with live checks.

On a fresh install with a graphical session it opens the setup page in your
browser (`NO_OPEN=1` suppresses that). It is idempotent — re-running it keeps
your `.env` and just restarts/rebuilds the stack.

## The dashboard

Open `http://<host>:8080/` for a page linking to Navidrome and slskd, plus a
drag-and-drop import zone (see below). Links are built from the hostname you
used, so it works the same from localhost, the LAN IP, or a Tailscale name.

The service cards carry live status lights, probed by the dashboard itself:
slskd/Navidrome up-or-down, the Soulseek connection state (via slskd's API),
whether the import timers are still scanning (they heartbeat lock files under
`DATA_ROOT/data`), and the CD-drive state (no drive / no disc / ripping /
done / error, see below).

### Setup & Help page

`/setup` is the first-run and help page. It shows a live checklist — Soulseek
account connected, Navidrome admin user created, downloads importer running,
inbox watcher running, first album imported (plus the CD drive if one is
present) — and each item turns green as the stack sees it done. It includes
copy buttons for the values you need (the internal slskd URL, the API key
from `.env`, the slskd web login), the day-to-day how-to, phone listening,
importing, CD ripping, paths, update commands and troubleshooting. The main
dashboard shows a banner linking there while any step is outstanding.

Because the dashboard has no login, that page can be told not to reveal the
`.env` values: put `SETUP_SHOW_SECRETS=0` in `.env` and restart the dashboard
(`docker compose up -d dashboard`, or `./install.sh`).

The service cards, links and the setup page all use the ports from `.env`
(`DASHBOARD_PORT`, `NAVIDROME_PORT`, `SLSKD_PORT`, ...), so changing a port
there keeps every link on the dashboard correct.

The dashboard has **no authentication** — fine for LAN/tailnet use, but add a
token before exposing it anywhere else.

## Importing music

Downloads queued in slskd are imported automatically: `downloads-import.timer`
(every 60s) polls slskd's API and hands each folder to `import-external.sh`
once all of its transfers have finished. Music that arrives another way — torrents, rips, any
thing — has two routes into the library, both using the same beets config and
library database, so tagging and duplicate detection stay consistent:

1. **The inbox** (automatic): drop files into `$DATA_ROOT/inbox`, or just
   drag and drop them onto the dashboard. A systemd user timer
   (`inbox-import.timer`, installed by `install.sh`, every 30s) runs
   `inbox-import.sh`, which imports each item via `import-external.sh`.
2. **Manually**, from anywhere on disk:

```bash
./import-external.sh "Some Album"          # auto-match on MusicBrainz (default)
./import-external.sh -i "Some Album"       # choose the match yourself
./import-external.sh -a "Some Album"       # keep the files' own tags, just file them
```

Accepted inputs: folders, archives (`.zip`/`.7z`/`.rar`/`.tar.*`) and single
audio files. Matched albums are **moved** into the library (finish seeding
before importing a torrent); anything beets cannot match confidently is
quarantined to `$DATA_ROOT/needs-attention/` (shown on the dashboard) rather
than silently lost — use `-i` or `-a` for those. If Docker or beets is not
running, items stay where they are and are retried on the next scan.

```bash
systemctl --user status inbox-import.timer   # watcher status
systemctl --user list-timers                 # next run
tail -f "$DATA_ROOT/data/inbox-import.log"   # import log
```

## Ripping CDs

If the machine has an optical drive, `install.sh` sets up `cd-rip.timer`
(every 30s): insert a disc and within half a minute it is ripped losslessly
(`cd-paranoia` → FLAC), tagged from a MusicBrainz disc-id lookup, and dropped
into the inbox — the normal pipeline then matches, de-duplicates and files
it. A disc that is already in the library is detected as a duplicate and
discarded automatically. A disc left in the tray is only ripped once (the
disc id is remembered); if tagging failed — e.g. a transient MusicBrainz
outage — it is retried on the next scans, up to 3 times. Once a rip is tagged
successfully the tray is ejected automatically (an untagged rip keeps the
disc in the tray for a retry). The eject happens once per disc — if the
drive or desktop closes the tray again on its own, the disc is left alone
rather than ejected in a loop. The dashboard's Connections panel shows the
drive state; the log is `$DATA_ROOT/data/cd-rip.log`. Manual rip:
`./cd-rip.sh`.

Requirements: `cd-paranoia`, `flac` and `eject` (installed by `install.sh`
where a package manager is recognised). For MusicBrainz tagging, the discid
bindings (`python3-libdiscid` on Debian/Ubuntu, `python-discid` on Arch; the
`cd-discid` CLI also works) — without them the rip is left untagged and beets may not
be able to match it, in which case it lands in `needs-attention/` like any
other unmatched item.

## First-run setup

Open **`http://<host>:8080/setup`** — the Setup & Help page — and follow the
checklist; it turns green as each step is detected as done, and has copy
buttons for the slskd URL and API key so nothing has to be retyped from
`.env`. The short version:

| Service | URL (default) | Notes |
|---|---|---|
| Dashboard | `:8080` | links to everything below; `/setup` is the guided checklist |
| Navidrome | `:4533` | create the admin user on first visit |
| slskd | `:5030` | login `slskd` / `SLSKD_WEB_PASS` from `.env` — this is the Soulseek frontend |

There is no account to link anywhere: the stack is pre-wired. Search and
download in slskd — completed transfers are tagged by beets and filed into
`$DATA_ROOT/music` within ~60s, then streamed by Navidrome.

Skipped Soulseek credentials at install time? Add `SOULSEEK_USER` /
`SOULSEEK_PASS` to `.env` (in single quotes, so symbols in the password are
safe) and run `docker compose up -d slskd` — the stack
starts fine without them; slskd just shows as not connected until they are set.

## Listening on your phone

Easiest: [Tailscale](https://tailscale.com) on the server and the phone (no
port forwarding, nothing exposed publicly). Then:

- browse `http://<tailnet-name>:8080/` for the dashboard, or
- point a Subsonic app (Subtracks, Amperfy, Substreamer) at
  `http://<tailnet-name>:4533/` with your Navidrome credentials.

Scrobbling: Navidrome supports ListenBrainz/Last.fm natively — link your
account under **Personal settings** in Navidrome and every Subsonic client's
plays are scrobbled server-side. Keep any per-app scrobbler turned off to
avoid duplicates.

## Operations

```bash
docker compose logs -f              # all logs
docker compose pull && docker compose up -d   # update images
docker compose stop                 # stop
docker compose down                 # stop and remove containers (data stays)
```

Note: the dashboard image is built locally — `./install.sh` runs
`docker compose up -d --build`, so re-running it after an update always
refreshes the dashboard. By hand after changing anything under `dashboard/`:
`docker compose up -d --build dashboard`. (If the page is newer than the
container, the dashboard says so and prints this command.)

Data lives entirely under `DATA_ROOT`:

| Path | Purpose |
|---|---|
| `data/` | beets library DB, import logs |
| `downloads/`, `incomplete/` | slskd transfers (`downloads/.staging` is used by external imports) |
| `inbox/` | drop zone for external music (auto-imported within ~30s) |
| `needs-attention/` | quarantine for items beets could not match |
| `music/` | the tagged library (shared read-only with slskd) |
| `slskd/` | slskd config/logs |
| `navidrome/` | Navidrome DB, cache, config |

Ports can be changed in `.env` (`DASHBOARD_PORT`, `SLSKD_PORT`,
`SLSKD_PEER_PORT`, `NAVIDROME_PORT`); the dashboard reads them from its
container environment, so its links and the setup page follow the override.
The containers run as `PUID`:`PGID`, which `install.sh` sets to your user.
(`install.sh` writes the ports it resolved into `.env` on first run; if a
port is taken on a later run it tells you which variable to change.) If you forward anything on your router, forward only the Soulseek
peer port (`50300`) for better connectivity — the web UIs do not need to be
public.

## License

The code in this repository is [ISC licensed](LICENSE).

It orchestrates third-party projects that keep their own licenses — most
notably slskd (AGPL-3.0), Navidrome (GPL-3.0), beets (MIT) and Flask
(BSD-3-Clause); they run as separate, unmodified processes/containers and
are not part of this license. The one exception is the two enrichment plugins
in `beets/plugins/`, vendored from [Soulbeet](https://github.com/terry90/soulbeet)
(MIT) and remaining under that license — see `beets/plugins/README.md`.
