# Slim beets import service for music-stack — replaces the beets half of
# Soulbeet. Soulseek search/downloads stay with slskd; this container only
# tags and files what lands in /downloads (from slskd) or /inbox.
#
# Same beets version Soulbeet ships (2.11.0) and the same config shape, so
# the existing library database (dedup history, fingerprints) carries over
# unchanged: it lives under $DATA_ROOT/data and is mounted at /data here,
# exactly like it was under Soulbeet.
# Debian base, not alpine: beets' dependency tree pulls numba/llvmlite, which
# only ship manylinux wheels (no musl builds).
FROM python:3.11-slim

# chromaprint: libchromaprint + headers for beets' chroma plugin (Acoustid
# fingerprinting — matches untagged Soulseek rips by audio, not tags).
# Note: Soulbeet's own image ships the Python bindings but no libchromaprint,
# so its chroma fingerprinting was silently failing; this image fixes that.
# ffmpeg: format probing/analysis helpers used during import.
# build-essential: pychromaprint compiles a small C extension.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        libchromaprint1 libchromaprint-dev ffmpeg build-essential \
 && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir "beets==2.11.0" pyacoustid pychromaprint \
 && apt-get purge -y build-essential && apt-get autoremove -y

# beets config + the two enrichment plugins Soulbeet shipped in its image
# (mbtwopass: two-pass MusicBrainz search; mbenrich: MusicBrainz genres and
# singleton cover art). Copied from the Soulbeet image for parity; see
# plugins/README.md for provenance.
COPY beets.yaml /etc/beets/beets.yaml
COPY plugins/ /opt/beets-plugins/

# Writable home for beets/plugin caches (container may run as your UID).
ENV HOME=/tmp

WORKDIR /music

# Long-lived so `docker compose exec beets beet import ...` always works.
CMD ["sleep", "infinity"]