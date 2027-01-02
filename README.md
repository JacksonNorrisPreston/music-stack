# Music Stack

Find music on Soulseek with slskd, have beets tag and file it, and stream it
anywhere with Navidrome. A small dashboard links it together and imports music
from elsewhere by drag and drop.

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
```

## Requirements

- 64-bit Linux, x86_64 or arm64 — a server, an old laptop, a VPS or a
  Raspberry Pi 4/5 with 4+ GB RAM and a **64-bit OS**.
- A Soulseek account. slskd cannot register one: create it in the official
  SoulseekQt client first (<https://www.slsknet.org/news/node/1>). You can
  also skip it at install time and add it later.

The installer offers to install anything else that is missing, including
Docker. Podman's `docker` command is not supported.

Notes for some distributions:

- **Arch, Manjaro:** if the package lists are out of date, installing needs a
  full upgrade (`pacman -Syu`). The installer asks first; `--yes` accepts it. If
  that replaces the kernel, reboot and run the installer again.
- **Silverblue, Bazzite** and other image-based Fedora: add Docker yourself with
  `sudo rpm-ostree install moby-engine docker-compose`, then reboot.

## Quick start

```bash
git clone https://github.com/JacksonNorrisPreston/music-stack
cd music-stack
./install.sh
```

Run it as your normal user, not with `sudo`. It works in four steps:

1. **Check** the machine without changing anything: Docker, required tools,
   free ports, a CD drive, and whether another copy of the stack is active.
2. **Ask** every question together: what to install, where to keep music and
   data, your Soulseek login, whether to share your library. A taken port is replaced by the next free one.
3. **Do** the work: install what you agreed to, write `.env` with random
   secrets, start the containers and the import timers.
4. **Confirm** that every service answers and that Soulseek accepts your
   login. If it does not, you can correct it on the spot.

Then open the setup page it prints (`http://<host>:8080/setup`) to create your
Navidrome user.

Re-running `./install.sh` is safe: it keeps `.env`, rebuilds and restarts the
stack, and asks for the Soulseek login if you skipped it.

**Unattended:** `--yes` asks nothing and accepts every default, including
installing Docker and packages with `sudo`. Settings come from the environment:

```bash
SOULSEEK_USER=me SOULSEEK_PASS='secret' DATA_ROOT=/mnt/disk/music ./install.sh --yes
```

`./install.sh --help` lists all of them. Music and data go to
`~/music-stack-data` unless you choose another folder; it cannot be inside
this repository.

If image downloads fail with a 429 error, you have hit Docker Hub's anonymous
pull limit: run `docker login` and try again.

## Using it

| Service | URL (default) | What for |
|---|---|---|
| Dashboard | `:8080` | listening, library and sharing stats, drag-and-drop import, status lights |
| slskd | `:5030` | search and download; log in as `slskd` with `SLSKD_WEB_PASS` from `.env` |
| Navidrome | `:4533` | listen |

Download an album in slskd. Once the whole folder has finished, it is tagged
from MusicBrainz and moved into your library within a few minutes. Navidrome
picks it up on its hourly scan, or right away if you start a scan in its UI.

`:8080/setup` lists what is left to do after installing, and has a button to
copy the slskd password. **The dashboard has no login**, and it shows what was
played recently, so keep it on your LAN or tailnet. To hide the password, set
`SETUP_SHOW_SECRETS=0` in `.env`.

## Importing other music

Drop files on the dashboard or into `inbox/` in your data folder. Folders
(inbox only), archives (`.zip`, `.7z`, `.rar`, `.tar.*`) and single audio files
all work. The original is removed once imported, so finish seeding a torrent
first.

Anything beets cannot match confidently, and any album you already have, is
moved to `needs-attention/`, never deleted. Your existing copy is not touched.
Import those by hand, from anywhere on disk:

```bash
./import-external.sh -i "Some Album"       # choose the match; keep, replace or merge duplicates
./import-external.sh -a "Some Album"       # keep the files' own tags
```

## Ripping CDs

With an optical drive, insert a disc: it is ripped to FLAC, tagged from its
MusicBrainz disc ID and imported, and the tray opens when it is done. Each disc
is ripped once. `./cd-rip.sh` starts a rip by hand.

The installer offers to install the tools: `cd-paranoia`, `flac`, `eject` and
the discid bindings (`python3-libdiscid` on Debian/Ubuntu and Fedora,
`python-discid` on Arch). On RHEL, AlmaLinux and Rocky, enable EPEL first; it
has no discid bindings. Without the bindings, discs are ripped but not tagged, and may end up in
`needs-attention/`.

## Listening on your phone

Install [Tailscale](https://tailscale.com) on the server and the phone; nothing
is exposed to the internet. Then point a Subsonic app (Subtracks, Amperfy,
Substreamer) at `http://<tailnet-name>:4533/` with your Navidrome login.

To scrobble, link ListenBrainz or Last.fm under **Personal settings** in
Navidrome. It covers every app, so leave scrobbling off in the apps themselves.

## Settings and data

Settings are in `.env`. Put values with spaces or symbols in single quotes, and
run `./install.sh` after a change.

| Setting | Purpose |
|---|---|
| `DATA_ROOT` | where everything below is stored |
| `SOULSEEK_USER`, `SOULSEEK_PASS` | Soulseek login |
| `SOULSEEK_SHARE` | set to `'!/music'` to stop sharing your library; remove it to share again |
| `DASHBOARD_PORT`, `SLSKD_PORT`, `NAVIDROME_PORT` | web ports |
| `DASHBOARD_HOSTS` | public names the dashboard answers to, if it is behind a reverse proxy |
| `SLSKD_PEER_PORT` | Soulseek peer port; the only one worth forwarding on your router |
| `PUID`, `PGID` | user and group that own the files |

| Folder in `DATA_ROOT` | Contents |
|---|---|
| `music/` | your library, shared on Soulseek unless you turned that off |
| `inbox/`, `needs-attention/` | waiting to import; not matched, or already in the library |
| `downloads/`, `incomplete/` | slskd transfers |
| `data/` | beets database and import logs |
| `slskd/`, `navidrome/` | each service's own data |

## Updating and troubleshooting

```bash
git pull && ./install.sh                          # update
docker compose down                               # stop (data stays)
docker compose logs -f slskd                      # one service's log
systemctl --user list-timers                      # are the importers running?
tail -f <DATA_ROOT>/data/downloads-import.log     # or inbox-import.log, cd-rip.log
```

- **Something looks broken:** re-run `./install.sh`. It restarts everything and
  reports what does not answer.
- **An album did not appear:** look in `needs-attention/`, then in the log above.
  If beets or Docker was down, it is retried automatically.
- **Imports stop when you log out:** run `loginctl enable-linger`.

## License

The code in this repository is [ISC licensed](LICENSE).

It orchestrates third-party projects that keep their own licenses — most
notably slskd (AGPL-3.0), Navidrome (GPL-3.0), beets (MIT) and Flask
(BSD-3-Clause); they run as separate, unmodified processes/containers and
are not part of this license. The one exception is the two enrichment plugins
in `beets/plugins/`, vendored from [Soulbeet](https://github.com/terry90/soulbeet)
(MIT) and remaining under that license — see `beets/plugins/README.md`.
