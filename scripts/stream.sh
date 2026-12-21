#!/usr/bin/env bash
# Push work/loop.mp4 to the RTMP destination on repeat until the deadline.
#
# -re paces the push at real time (without it ffmpeg floods the ingest and
# TikTok drops the connection), -stream_loop -1 makes the file repeat
# forever, and -c copy keeps the runner's CPU near zero, so a 5+ hour push
# costs nothing in transcoding.
#
# If the connection drops mid-stream it reconnects with the same key, which
# is what keeps one TikTok live alive across a hiccup. Exits 0 when the
# deadline was reached with a working stream, 1 when the last attempt failed.
set -uo pipefail

RTMP_URL="${RTMP_URL:?RTMP_URL is required}"
STREAM_KEY="${STREAM_KEY:?STREAM_KEY is required}"
INPUT="${INPUT:-work/loop.mp4}"
DURATION_SEC="${DURATION_SEC:-19800}"

[ -s "$INPUT" ] || { echo "input file not found: $INPUT" >&2; exit 1; }

BASE="${RTMP_URL%/}"
KEY="${STREAM_KEY#/}"
DEST="$BASE/$KEY"

# Ask the runner to redact the key from every later log line.
if [ -n "${GITHUB_ACTIONS:-}" ]; then
  echo "::add-mask::$STREAM_KEY"
  echo "::add-mask::$KEY"
fi

log() { printf '[stream %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# The key goes into a sed pattern, so escape anything that is special there.
KEY_ESC="$(printf '%s' "$KEY" | sed -e 's/[][\\.^$*+?(){}|/]/\\&/g')"

deadline=$(( $(date +%s) + DURATION_SEC ))
log "pushing to $BASE (key hidden) for up to ${DURATION_SEC}s"

attempt=0
last_rc=0
while :; do
  remaining=$(( deadline - $(date +%s) ))
  if [ "$remaining" -le 5 ]; then
    log "deadline reached, stopping the push"
    break
  fi

  attempt=$((attempt+1))
  started=$(date +%s)
  log "attempt $attempt: ffmpeg starts, will stop after at most ${remaining}s"

  # timeout sends SIGINT so ffmpeg closes the RTMP stream cleanly instead of
  # being cut off; sed masks the key in anything ffmpeg prints.
  timeout --signal=INT --kill-after=20 "$remaining" \
    ffmpeg -nostdin -hide_banner -loglevel warning -re \
      -stream_loop -1 -i "$INPUT" \
      -c copy -flvflags no_duration_filesize -f flv "$DEST" 2>&1 \
    | sed -u -e "s|$KEY_ESC|***|g"
  rc="${PIPESTATUS[0]}"
  last_rc="$rc"
  lasted=$(( $(date +%s) - started ))

  if [ "$rc" -eq 0 ] || [ "$rc" -eq 124 ] || [ "$rc" -eq 130 ]; then
    if [ $(( deadline - $(date +%s) )) -le 5 ]; then
      log "deadline reached, stopping the push"
      break
    fi
    log "stream ended after ${lasted}s (code $rc), reconnecting"
  else
    log "ffmpeg failed after ${lasted}s (code $rc)"
  fi

  if [ "$attempt" -ge 40 ]; then
    log "40 attempts, giving up for this run"
    exit 1
  fi

  # A drop after minutes of streaming is worth retrying at once; a push that
  # died instantly (bad key, wrong URL, TikTok closed the live) backs off.
  if [ "$lasted" -lt 15 ]; then
    backoff=$(( attempt * 10 )); [ "$backoff" -gt 60 ] && backoff=60
  else
    backoff=3
  fi
  sleep "$backoff"
done

log "done: $attempt attempt(s)"
case "$last_rc" in
  0|124|130) exit 0 ;;
  *) log "the last attempt never connected, so this run failed"
     exit 1 ;;
esac
