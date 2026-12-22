#!/usr/bin/env bash
# Push the prepared library to an RTMP ingest, forever.
#
# Reads loop.txt (written by library.sh) and pushes it with -re so ffmpeg
# sends in real time, -stream_loop -1 so it starts again at the top, and
# -c copy so the CPU stays near zero on a small machine.
#
# Every drop reconnects with the same key; every RECYCLE_SEC the connection
# is closed cleanly and reopened, so one connection does not live for weeks.
#
# Configuration comes from the environment (systemd EnvironmentFile):
#   RTMP_URL, STREAM_KEY, LIST, RECYCLE_SEC
set -uo pipefail

RTMP_URL="${RTMP_URL:?RTMP_URL is required}"
STREAM_KEY="${STREAM_KEY:?STREAM_KEY is required}"
INPUT="${INPUT:-/srv/films/loop.mp4}"
RECYCLE_SEC="${RECYCLE_SEC:-39600}"     # 11 hours
BACKOFF="${BACKOFF:-10}"

[ -s "$INPUT" ] || { echo "no loop file at $INPUT - run library.sh first" >&2; exit 1; }
if [ "${INPUT##*.}" = "txt" ]; then
  SRC_ARGS=(-f concat -safe 0 -i "$INPUT")
else
  SRC_ARGS=(-i "$INPUT")
fi

BASE="${RTMP_URL%/}"
KEY="${STREAM_KEY#/}"
DEST="$BASE/$KEY"

log() { printf '[stream %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# Never let the key reach the log.
mask() { sed -u -e "s|${KEY//|/\\|}|***|g"; }

log "pushing $INPUT to $BASE (key hidden), recycling every ${RECYCLE_SEC}s"
attempt=0
while :; do
  attempt=$((attempt+1))
  started=$(date +%s)
  log "attempt $attempt"
  timeout --signal=INT --kill-after=20 "$RECYCLE_SEC" \
    ffmpeg -nostdin -hide_banner -loglevel warning -re \
      -stream_loop -1 "${SRC_ARGS[@]}" \
      -c copy -flvflags no_duration_filesize -f flv "$DEST" 2>&1 | mask
  rc="${PIPESTATUS[0]}"
  lasted=$(( $(date +%s) - started ))
  # A stop close to the recycle point is the cycle ending normally; anything
  # much shorter is a real failure worth backing off from.
  clean_after=15
  if [ "$RECYCLE_SEC" -gt 45 ]; then clean_after=$(( RECYCLE_SEC - 30 ));
  elif [ "$RECYCLE_SEC" -le 20 ]; then clean_after=$(( RECYCLE_SEC - 2 )); fi
  if [ "$lasted" -lt "$clean_after" ]; then
    log "ffmpeg stopped after ${lasted}s (code $rc) - waiting ${BACKOFF}s before the next try"
    sleep "$BACKOFF"
  else
    log "cycle finished after ${lasted}s (code $rc), reconnecting"
    sleep 3
  fi
done
