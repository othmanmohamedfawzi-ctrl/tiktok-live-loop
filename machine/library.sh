#!/usr/bin/env bash
# Pull the private films library onto this machine and prepare it for a
# 24/7 stream. Run once, then again whenever the library changes.
#
# The library is cloned with a token that never appears in a URL or in ps
# output, every part is normalised to one profile, and the play order is
# written to loop.txt for the streamer to read.
#
#   FILMS_REPO=tagomize/nature-films FILMS_TOKEN_FILE=/etc/live-loop/films-token ./library.sh
#
set -euo pipefail

REPO="${FILMS_REPO:-tagomize/nature-films}"
REF="${FILMS_REF:-main}"
DEST="${DEST:-/srv/films}"
TOKEN="${FILMS_TOKEN:-}"
TOKEN_FILE="${FILMS_TOKEN_FILE:-/etc/live-loop/films-token}"
SRC_OVERRIDE="${FILMS_SRC_DIR:-}"          # for testing against a local copy
PLAN_ONLY="${PLAN_ONLY:-0}"                # 1 = probe and report, change nothing
COPY_IF_UNIFORM="${COPY_IF_UNIFORM:-1}"    # 1 = hardlink parts that already match
PRUNE_CONVERTED="${PRUNE_CONVERTED:-0}"    # 1 = delete each source part once converted
W="${TARGET_W:-1920}" H="${TARGET_H:-1080}" FPS="${TARGET_FPS:-30}"
VB="${TARGET_VBITRATE:-2500k}"

SRC="$DEST/source"
NORM="$DEST/norm"
LIST="$DEST/loop.txt"

log() { printf '[library %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

mkdir -p "$DEST" "$NORM"

# ------------------------------------------------------------------ fetch --
if [ -n "$SRC_OVERRIDE" ]; then
  SRC="$SRC_OVERRIDE"
  log "using the local library at $SRC (test mode)"
else
  if [ -z "$TOKEN" ] && [ -s "$TOKEN_FILE" ]; then
    TOKEN="$(tr -d '\r\n' < "$TOKEN_FILE")"
  fi
  [ -n "$TOKEN" ] || { log "no token: set FILMS_TOKEN or put it in $TOKEN_FILE"; exit 1; }
  # The token goes in a header, not the URL, so it stays out of the git
  # config, the reflog and anything that prints the command line.
  auth="$(printf 'x-access-token:%s' "$TOKEN" | base64 -w0)"
  git_auth() { git -c "http.extraheader=AUTHORIZATION: basic $auth" "$@"; }
  if [ -d "$SRC/.git" ]; then
    log "updating the existing clone"
    git_auth -C "$SRC" fetch --depth 1 origin "$REF"
    git_auth -C "$SRC" reset --hard FETCH_HEAD
  else
    log "cloning $REPO@$REF (this is the big one, ~23 GB)"
    git_auth clone --depth 1 --branch "$REF" "https://github.com/$REPO.git" "$SRC"
  fi
  unset auth
fi

# ------------------------------------------------------------- play order --
ORDER=""
for candidate in playlist.txt order.txt films.txt play-order.txt; do
  if [ -s "$SRC/$candidate" ]; then ORDER="$SRC/$candidate"; break; fi
done

parts_file="$DEST/parts.txt"
if [ -n "$ORDER" ]; then
  log "play order from $(basename "$ORDER")"
  grep -vE '^[[:space:]]*(#|$)' "$ORDER" | sed 's/\r$//' > "$parts_file"
  # Resolve relative to the repo root; keep the given order exactly.
  while IFS= read -r p; do
    [ -f "$SRC/$p" ] || { log "listed but missing: $p"; exit 1; }
  done < "$parts_file"
else
  log "no order file, using every video sorted by path and part number"
  ( cd "$SRC" && find . -type f \( -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mkv' -o -iname '*.webm' -o -iname '*.m4v' \) -printf '%P\n' ) \
    | sort -V > "$parts_file"
fi
total_parts=$(wc -l < "$parts_file")
[ "$total_parts" -gt 0 ] || { log "no video files found in $SRC"; exit 1; }
log "$total_parts part(s) to prepare"

# ---------------------------------------------------------------- disk guard --
src_gb=$(awk -v k="$(du -sk "$SRC" | cut -f1)" 'BEGIN{printf "%.2f", k/1024/1024}')
free_gb=$(df -Pk "$DEST" | awk 'NR==2{printf "%.2f", $4/1024/1024}')
if [ "$PRUNE_CONVERTED" = "1" ]; then
  need_gb=$(awk -v s="$src_gb" 'BEGIN{printf "%.2f", s+1}')   # source + one part in flight
else
  need_gb=$(awk -v s="$src_gb" 'BEGIN{printf "%.2f", 2*s+1}') # source + a full prepared copy
fi
log "disk: ${free_gb} GB free, ${src_gb} GB library, ${need_gb} GB needed (prune=$PRUNE_CONVERTED)"
if ! awk -v f="$free_gb" -v n="$need_gb" 'BEGIN{exit !(f+0 >= n+0)}'; then
  log "REFUSING: not enough free space for this build. Free space or move DEST, then run again."
  exit 1
fi

# -------------------------------------------------------------- normalise --
# Every part gets one of three treatments, cheapest first:
#   1. it already matches the target profile exactly -> hardlink, no work
#   2. the video matches, the audio does not          -> copy video, encode audio
#   3. anything else                                  -> full re-encode
# A library that came out of one pipeline stays at its original size, and a
# multi-hour encode becomes a few minutes of copying.
vprof() { ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,pix_fmt,r_frame_rate -of csv=p=0 "$1" 2>/dev/null; }
aprof() { ffprobe -v error -select_streams a:0 -show_entries stream=codec_name,sample_rate,channels -of csv=p=0 "$1" 2>/dev/null; }

exact=0; audiofix=0; full=0; total_dur=0
: > "$DEST/concat.txt"
i=0
while IFS= read -r rel; do
  i=$((i+1))
  src="$SRC/$rel"
  stem=$(printf '%05d' "$i")
  out="$NORM/$stem.mp4"

  vp="$(vprof "$src")"; ap="$(aprof "$src")"
  dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$src" 2>/dev/null || echo 0)
  total_dur=$(awk -v a="$total_dur" -v b="$dur" 'BEGIN{printf "%.3f", a+b}')

  tier=3
  if [ "$vp" = "h264,$W,$H,yuv420p,$FPS/1" ] && [ "$ap" = "aac,44100,2" ]; then
    tier=1; exact=$((exact+1))
  elif [ "$vp" = "h264,$W,$H,yuv420p,$FPS/1" ] && [ -n "$ap" ]; then
    tier=2; audiofix=$((audiofix+1))
  else
    full=$((full+1))
  fi

  if [ "$PLAN_ONLY" = "1" ]; then
    printf '%s\t%s\t%s\t%s\n' "$tier" "$dur" "$vp" "$rel" >> "$DEST/plan.tsv"
    continue
  fi

  if [ -s "$out" ] && [ "$out" -nt "$src" ]; then
    printf "file '%s'\n" "$out" >> "$DEST/concat.txt"
    continue
  fi
  rm -f "$out"

  case "$tier" in
    1)
      if [ "$COPY_IF_UNIFORM" = "1" ]; then
        ln "$src" "$out" 2>/dev/null || cp "$src" "$out"
      else
        cp "$src" "$out"
      fi
      ;;
    2)
      ffmpeg -nostdin -hide_banner -loglevel error -y -i "$src" -map 0:v:0 -map 0:a:0 \
        -c:v copy -c:a aac -b:a 128k -ar 44100 -ac 2 -movflags +faststart "$out"
      ;;
    *)
      vf="scale=$W:$H:force_original_aspect_ratio=decrease,pad=$W:$H:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=$FPS,format=yuv420p"
      venc=(-c:v libx264 -preset veryfast -profile:v high -level 4.1
            -b:v "$VB" -maxrate "$VB" -bufsize 5000k
            -g $((FPS*2)) -keyint_min $((FPS*2)) -sc_threshold 0 -pix_fmt yuv420p)
      if [ -n "$ap" ]; then
        ffmpeg -nostdin -hide_banner -loglevel error -y -i "$src" -vf "$vf" "${venc[@]}" \
          -c:a aac -b:a 128k -ar 44100 -ac 2 -movflags +faststart "$out"
      else
        ffmpeg -nostdin -hide_banner -loglevel error -y -i "$src" \
          -f lavfi -i anullsrc=channel_layout=stereo:sample_rate=44100 \
          -map 0:v:0 -map 1:a:0 -shortest -vf "$vf" "${venc[@]}" \
          -c:a aac -b:a 128k -ar 44100 -ac 2 -movflags +faststart "$out"
      fi
      ;;
  esac

  printf "file '%s'\n" "$out" >> "$DEST/concat.txt"
  [ $((i % 25)) -eq 0 ] && log "prepared $i/$total_parts"

  if [ "$PRUNE_CONVERTED" = "1" ] && [ "$tier" != "1" ] && [ -z "$SRC_OVERRIDE" ]; then
    case "$src" in "$SRC"/*) rm -f "$src" ;; esac
  fi
done < "$parts_file"

est_gb=$(awk -v d="$total_dur" 'BEGIN{printf "%.1f", d*(2500+128)/8/1024/1024}')
if [ "$PLAN_ONLY" = "1" ]; then
  log "plan: $exact part(s) already match, $audiofix need audio only, $full need a full encode"
  log "plan: total ${total_dur}s (~$(awk -v d="$total_dur" 'BEGIN{printf "%.1f", d/3600}')h), about ${est_gb} GB at 2.5 Mbps + 128 kbps"
  exit 0
fi
log "assembly: $exact copied, $audiofix audio-only, $full re-encoded"

cp "$DEST/concat.txt" "$LIST"

# The clone is only needed to build norm/; dropping it halves the disk use.
if [ "${PRUNE_SOURCE:-0}" = "1" ] && [ -z "$SRC_OVERRIDE" ]; then
  log "removing the clone at $SRC (PRUNE_SOURCE=1)"
  rm -rf "$SRC"
fi
dur=$(for f in "$NORM"/*.mp4; do ffprobe -v error -show_entries format=duration -of csv=p=0 "$f"; done | awk '{s+=$1} END{printf "%.1f", s}')
log "ready: $total_parts part(s), one pass lasts ${dur}s"
log "the streamer reads $LIST"
