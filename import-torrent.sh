#!/usr/bin/env bash
# Deprecated alias — use import-external.sh, which handles archives
# (.zip/.7z/.rar/.tar.*) and paths anywhere on disk, not just under downloads/.
exec "$(dirname "$0")/import-external.sh" "$@"