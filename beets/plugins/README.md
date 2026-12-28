# Enrichment plugins

Copied verbatim from the Soulbeet image (`/opt/beets-plugins`) for parity
with what already imported your library:

- `mbtwopass.py` — two-pass MusicBrainz track search (falls back to the
  `alias:` query only when the clean query finds nothing close).
- `mbenrich.py` — MusicBrainz genre enrichment (replaces the dead Last.fm
  key in beets' bundled lastgenre) and singleton cover art.

They carry no license header in the Soulbeet image; Soulbeet itself is
MIT-licensed, so these two files remain under that license (attribution per
its upstream copyright). Upstream: https://github.com/terry90/soulbeet
