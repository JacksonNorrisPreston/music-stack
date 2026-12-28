#!/usr/bin/env python3
"""Tag CD rips from a MusicBrainz disc-id lookup.

Usage: cd-rip-tag.py <workdir> <drive>
       cd-rip-tag.py --discid <drive>   (print the disc id, tag nothing)

Expects trackNN.flac files in <workdir> (already encoded). Computes the
MusicBrainz disc ID (python `discid` module, else the `cd-discid` binary),
looks the release up, and writes Vorbis tags with metaflac — including
MUSICBRAINZ_TRACKID, so beets can match the import exactly. Prints the album
title on success; exits non-zero (leaving the files untagged) if the lookup
is not possible.
"""
import json
import os
import re
import subprocess
import sys
import urllib.parse
import urllib.request

UA = "music-stack-cdrip/1.0 (self-hosted music stack)"


def get_disc_id(drive: str):
    for mod in ("discid", "libdiscid"):
        # Arch's python-discid installs `discid`; Debian/Ubuntu's
        # python3-libdiscid installs `libdiscid` (same read().id API).
        try:
            import importlib

            discid = importlib.import_module(mod)  # type: ignore
            return discid.read(drive).id
        except Exception:
            pass
    try:
        out = subprocess.run(
            ["cd-discid", drive], capture_output=True, text=True, timeout=10
        )
        if out.returncode == 0 and out.stdout.split():
            return out.stdout.split()[0]
    except Exception:
        pass
    return None


def mb_lookup(disc_id: str):
    url = (
        "https://musicbrainz.org/ws/2/discid/"
        + urllib.parse.quote(disc_id)
        + "?fmt=json&inc=artist-credits+recordings"
    )
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=15) as r:
        data = json.load(r)
    releases = data.get("releases") or []
    if not releases:
        return None
    rel = releases[0]
    credits = rel.get("artist-credit") or []
    artist = "".join(
        (c.get("name") or "") + (c.get("joinphrase") or "") for c in credits
    ).strip() or "Various Artists"
    tracks = []
    for media in rel.get("media") or []:
        for t in media.get("tracks") or []:
            tracks.append(
                {
                    "number": str(t.get("number") or t.get("position") or ""),
                    "title": t.get("title") or "",
                    "recording_id": (t.get("recording") or {}).get("id") or "",
                }
            )
    return {
        "title": rel.get("title") or "",
        "date": rel.get("date") or "",
        "artist": artist,
        "release_id": rel.get("id") or "",
        "tracks": tracks,
    }


def main() -> int:
    if len(sys.argv) == 3 and sys.argv[1] == "--discid":
        disc_id = get_disc_id(sys.argv[2])
        if not disc_id:
            print("could not compute disc id", file=sys.stderr)
            return 1
        print(disc_id)
        return 0
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    workdir, drive = sys.argv[1], sys.argv[2]

    flacs = sorted(
        f for f in os.listdir(workdir) if re.fullmatch(r"track\d+\.flac", f)
    )
    if not flacs:
        print("no trackNN.flac files to tag", file=sys.stderr)
        return 1

    disc_id = get_disc_id(drive)
    if not disc_id:
        print(
            "could not compute disc id (install python-discid or cd-discid)",
            file=sys.stderr,
        )
        return 1
    try:
        rel = mb_lookup(disc_id)
    except Exception as e:
        print(f"MusicBrainz lookup failed: {e}", file=sys.stderr)
        return 1
    if not rel:
        print(f"disc id {disc_id} not found on MusicBrainz", file=sys.stderr)
        return 1

    # Match MB tracks to files by track number, falling back to file order.
    by_number = {}
    for i, t in enumerate(rel["tracks"]):
        key = (t["number"].lstrip("0") or str(i + 1))
        by_number.setdefault(key, t)

    for i, fname in enumerate(flacs):
        num = re.search(r"track(\d+)", fname).group(1)
        t = by_number.get(num.lstrip("0")) or (
            rel["tracks"][i] if i < len(rel["tracks"]) else None
        )
        title = t["title"] if t else f"Track {int(num)}"
        cmd = [
            "metaflac",
            f"--set-tag=TITLE={title}",
            f"--set-tag=ARTIST={rel['artist']}",
            f"--set-tag=ALBUMARTIST={rel['artist']}",
            f"--set-tag=ALBUM={rel['title']}",
            f"--set-tag=TRACKNUMBER={int(num)}",
            f"--set-tag=TOTALTRACKS={len(flacs)}",
        ]
        if rel["date"]:
            cmd.append(f"--set-tag=DATE={rel['date']}")
        if t and t["recording_id"]:
            cmd.append(f"--set-tag=MUSICBRAINZ_TRACKID={t['recording_id']}")
        if rel["release_id"]:
            cmd.append(f"--set-tag=MUSICBRAINZ_ALBUMID={rel['release_id']}")
        cmd.append(os.path.join(workdir, fname))
        subprocess.run(cmd, check=True, capture_output=True)

    print(rel["title"])
    return 0


if __name__ == "__main__":
    sys.exit(main())