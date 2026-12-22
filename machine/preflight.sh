#!/usr/bin/env bash
# Read-only check, run before anything is downloaded or built.
#
# Prints the disk situation and the projected peak, and exits non-zero when
# the peak does not fit with a margin. It changes nothing and needs no token.
set -uo pipefail

DEST="${DEST:-/srv/films}"
LIBRARY_GB="${LIBRARY_GB:-23.65}"     # measured size of the films repo
MARGIN_GB="${MARGIN_GB:-4}"           # one part in flight during extraction, logs, apt
[ -d "$DEST" ] || DEST="$(dirname "$DEST")"

free_gb=$(df -Pk "$DEST" | awk 'NR==2{printf "%.1f", $4/1024/1024}')
total_gb=$(df -Pk "$DEST" | awk 'NR==2{printf "%.1f", $2/1024/1024}')
used_gb=$(df -Pk "$DEST" | awk 'NR==2{printf "%.1f", $3/1024/1024}')
peak_gb=$(awk -v l="$LIBRARY_GB" -v m="$MARGIN_GB" 'BEGIN{printf "%.2f", l+m}')

echo "disk at $DEST: ${total_gb} GB total, ${used_gb} GB used, ${free_gb} GB free"
echo "library ${LIBRARY_GB} GB + ${MARGIN_GB} GB margin = ${peak_gb} GB peak needed"
echo "the build extracts each part to elementary streams and deletes the source as it"
echo "goes, then muxes one loop.mp4 from those streams through pipes: source, streams"
echo "and finished file are never all on disk at once"

if awk -v f="$free_gb" -v p="$peak_gb" 'BEGIN{exit !(f+0 >= p+0)}'; then
  echo "OK: ${free_gb} GB free covers the ${peak_gb} GB peak, $(awk -v f="$free_gb" -v p="$peak_gb" 'BEGIN{printf "%.1f", f-p}') GB to spare"
  exit 0
fi
echo "REFUSING: ${free_gb} GB free is below the ${peak_gb} GB peak. Free space, or move DEST to a bigger disk."
exit 1
