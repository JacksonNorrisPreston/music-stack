# Music Stack

A self-contained, reproducible music stack: discover music on Soulseek, have
Soulbeet/beets tag and file it into a library, and stream it anywhere with
Navidrome — plus a dashboard page linking to all three web UIs with a
drag-and-drop inbox for music that arrives outside Soulseek.

```
Soulseek ──> slskd ──> downloads
                          │
                     Soulbeet + beets
                          │
inbox / dashboard upload ─┤
                          ▼
                       music library
                          │
                          ▼
                    Navidrome (streaming)
                          │
        phone / Subsonic app (LAN, tailnet, …)

dashboard (http://…:8080) links to all three UIs and has a drag-and-drop
import zone that feeds the inbox.
```

## Requirements

- Linux with Docker and the compose plugin (the official
  [get.docker.com](https://get.docker.com) script works everywhere).
- **Raspberry Pi: use a 64-bit OS.** All images are arm64; Soulbeet has no
  32-bit build. A Pi 4 or 5 with 4+ GB RAM and a decent disk/SSD is plenty.
- Any x86_64 Linux box works too — all four images publish amd64 builds, so
  a standard VPS or a repurposed laptop runs the identical stack.
- A Soulseek account (slskd cannot register — create one in the official
  SoulseekQt client first: <https://www.slsknet.org/news/node/1>).
- `curl` (used by the installer's health checks; everything else is just
  Docker). On a fresh VPS you may hit Docker Hub's anonymous pull limits —
  `docker login` first if pulls fail with 429s.

## Quick start

```bash
git clone <this repo> music-stack   # or copy the folder
cd music-stack
./install.sh
```

The installer:

1. checks Docker and the architecture,
2. generates `.env` with random secrets (it asks for your Soulseek
   credentials; you can skip and fill them in later),
3. creates the data directories (default `~/music-stack`, override with
   `DATA_ROOT=/mnt/bigdisk/music-stack ./install.sh`),
4. starts the stack and waits until every service answers,
5. prints the URLs and the first-run setup steps.

It is idempotent — re-running it keeps your `.env` and just restarts/updates
the stack.

## The dashboard

Open `http://<host>:8080/` for a page linking to Navidrome, Soulbeet and
slskd, plus a drag-and-drop import zone (see below). Links are built from the
hostname you used, so it works the same from localhost, the LAN IP, or a
Tailscale name.

The service cards carry live status lights, probed by the dashboard itself:
slskd/Soulbeet/Navidrome up-or-down, the Soulseek connection state (via
slskd's API), whether the inbox watcher timer is still scanning (it
heartbeats a lock file under `DATA_ROOT/data` every ~30s), and the CD-drive
state (no drive / no disc / ripping / done / error, see below).

The dashboard has **no authentication** — fine for LAN/tailnet use, but add a
token before exposing it anywhere else.

## Importing external music

Soulbeet only auto-imports the downloads it enqueued itself through slskd.
Music that arrives another way — torrents, rips, anything — has two routes
into the library, both using the same beets config and library database
Soulbeet uses, so tagging and duplicate detection stay consistent:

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
than silently lost — use `-i` or `-a` for those.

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
where a package manager is recognised). For MusicBrainz tagging, `python3-discid`
(or `cd-discid`) — without them the rip is left untagged and beets may not
be able to match it, in which case it lands in `needs-attention/` like any
other unmatched item.

## First-run setup

| Service | URL (default) | Notes |
|---|---|---|
| Dashboard | `:8080` | links to everything below |
| Navidrome | `:4533` | create the admin user on first visit |
| Soulbeet | `:9765` | `admin`/`admin`, then it forces a password change |
| slskd | `:5030` | login `slskd` / `SLSKD_WEB_PASS` from `.env` |

In Soulbeet, **Settings → Config**: slskd URL `http://slskd:5030`, API key =
`SLSKD_API_KEY` from `.env`. **Settings → Library**: add `/music`. Then search
and download — files land in `$DATA_ROOT/music`, tagged by beets.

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

Note: the dashboard image is built locally — after changing anything under
`dashboard/`, run `docker compose build dashboard && docker compose up -d
dashboard`.

Data lives entirely under `DATA_ROOT`:

| Path | Purpose |
|---|---|
| `data/` | Soulbeet DB, import logs |
| `downloads/`, `incomplete/` | slskd transfers (`downloads/.staging` is used by external imports) |
| `inbox/` | drop zone for external music (auto-imported within ~30s) |
| `needs-attention/` | quarantine for items beets could not match |
| `music/` | the tagged library (shared read-only with slskd) |
| `slskd/` | slskd config/logs |
| `navidrome/` | Navidrome DB, cache, config |

Ports can be changed in `.env` (`DASHBOARD_PORT`, `SOULBEET_PORT`,
`SLSKD_PORT`, `SLSKD_PEER_PORT`, `NAVIDROME_PORT`). If you forward anything on
your router, forward only the Soulseek peer port (`50300`) for better
connectivity — the web UIs do not need to be public.
