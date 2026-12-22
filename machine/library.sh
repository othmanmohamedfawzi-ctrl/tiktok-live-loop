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
# The library is 1168 parts. If the build finds a different number, something
# is missing from the clone or the play order and the loop would come out
# shorter than the twelve-hour floor, so it stops instead.
EXPECTED_PARTS="${EXPECTED_PARTS:-1168}"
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
log "$total_parts part(s) to prepare (expected $EXPECTED_PARTS; a missing or unreadable part aborts the build)"
if [ "$EXPECTED_PARTS" != "0" ] && [ "$total_parts" != "$EXPECTED_PARTS" ]; then
  log "ABORT: found $total_parts part(s) but the library should have $EXPECTED_PARTS."
  log "Something is missing from the clone or the play order. The loop would be"
  log "shorter than twelve hours, so nothing is built. Fix the source, or set"
  log "EXPECTED_PARTS=$total_parts deliberately if the library really changed."
  exit 1
fi

# ---------------------------------------------------------------- disk guard --
src_gb=$(awk -v k="$(du -sk "$SRC" | cut -f1)" 'BEGIN{printf "%.2f", k/1024/1024}')
free_gb=$(df -Pk "$DEST" | awk 'NR==2{printf "%.2f", $4/1024/1024}')
# With pruning the source shrinks while the elementary streams grow, and the
# streams shrink while the finished loop grows: peak is the library plus the
# part in flight, never two full copies. Without pruning it is two copies.
if [ "$PRUNE_CONVERTED" = "1" ]; then
  need_gb=$(awk -v s="$src_gb" 'BEGIN{printf "%.2f", s+1}')
else
  need_gb=$(awk -v s="$src_gb" 'BEGIN{printf "%.2f", 2*s+1}')
fi
log "disk: ${free_gb} GB free, ${src_gb} GB library, ${need_gb} GB needed (prune=$PRUNE_CONVERTED)"
if ! awk -v f="$free_gb" -v n="$need_gb" 'BEGIN{exit !(f+0 >= n+0)}'; then
  log "REFUSING: not enough free space for this build. Free space or move DEST, then run again."
  exit 1
fi

# -------------------------------------------------------------- normalise --
# The loop is assembled as elementary streams, which is the only -c copy
# method that leaves zero gaps at part boundaries:
#   part.mp4 -> v.h264 + a.aac   (both -c copy, no re-encode)
#   all the .h264 files concatenated, all the .aac files concatenated
#   one mux back into loop.mp4
# The streams are fed to the muxer through pipes and deleted as they are read,
# so the box never holds the source, the elementary streams and the finished
# loop at the same time.
vprof() { ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,pix_fmt,r_frame_rate -of csv=p=0 "$1" 2>/dev/null; }
aprof() { ffprobe -v error -select_streams a:0 -show_entries stream=codec_name,sample_rate,channels -of csv=p=0 "$1" 2>/dev/null; }

ES="$DEST/es"
mkdir -p "$ES"

exact=0; audiofix=0; full=0; total_dur=0
i=0
while IFS= read -r rel; do
  i=$((i+1))
  src="$SRC/$rel"
  stem=$(printf '%05d' "$i")
  vout="$ES/$stem.h264"
  aout="$ES/$stem.aac"

  # A part that is missing, empty or unreadable aborts the build by name. The
  # loop must not quietly get shorter: 12:01:31 clears the twelve-hour floor by
  # only 91 seconds, so one dropped part would put it back under.
  [ -s "$src" ] || { log "ABORT: part $i/$total_parts is missing or empty: $rel"; exit 1; }
  vp="$(vprof "$src" || true)"; ap="$(aprof "$src" || true)"
  [ -n "$vp" ] || { log "ABORT: part $i/$total_parts is not readable video: $rel"; exit 1; }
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

  if [ -s "$vout" ] && [ -s "$aout" ]; then
    continue
  fi

  work="$src"
  tmpmp4=""
  if [ "$tier" = "3" ]; then
    tmpmp4="$ES/$stem.tmp.mp4"
    vf="scale=$W:$H:force_original_aspect_ratio=decrease,pad=$W:$H:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=$FPS,format=yuv420p"
    venc=(-c:v libx264 -preset veryfast -profile:v high -level 4.1
          -b:v "$VB" -maxrate "$VB" -bufsize 5000k
          -g $((FPS*2)) -keyint_min $((FPS*2)) -sc_threshold 0 -pix_fmt yuv420p)
    if [ -n "$ap" ]; then
      ffmpeg -nostdin -hide_banner -loglevel error -y -i "$src" -vf "$vf" "${venc[@]}" \
        -c:a aac -b:a 128k -ar 44100 -ac 2 "$tmpmp4"
    else
      ffmpeg -nostdin -hide_banner -loglevel error -y -i "$src" \
        -f lavfi -i anullsrc=channel_layout=stereo:sample_rate=44100 \
        -map 0:v:0 -map 1:a:0 -shortest -vf "$vf" "${venc[@]}" \
        -c:a aac -b:a 128k -ar 44100 -ac 2 "$tmpmp4"
    fi
    work="$tmpmp4"
  fi

  ffmpeg -nostdin -hide_banner -loglevel error -y -i "$work" -map 0:v:0 -c copy -f h264 "$vout" \
    || { log "ABORT: extracting the video stream of part $i ($rel) failed"; exit 1; }
  if [ -n "$ap" ] && [ "$ap" = "aac,44100,2" ]; then
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$work" -map 0:a:0 -c copy -f adts "$aout" \
      || { log "ABORT: extracting the audio stream of part $i ($rel) failed"; exit 1; }
  elif [ -n "$ap" ]; then
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$work" -map 0:a:0 \
      -c:a aac -b:a 128k -ar 44100 -ac 2 -f adts "$aout"
  else
    ffmpeg -nostdin -hide_banner -loglevel error -y -f lavfi \
      -i "anullsrc=channel_layout=stereo:sample_rate=44100" -t "$dur" \
      -c:a aac -b:a 128k -ar 44100 -ac 2 -f adts "$aout"
  fi
  [ -n "$tmpmp4" ] && rm -f "$tmpmp4"
  [ -s "$vout" ] || { log "ABORT: no video stream came out of part $i ($rel)"; exit 1; }
  [ -s "$aout" ] || { log "ABORT: no audio stream came out of part $i ($rel)"; exit 1; }

  [ $((i % 25)) -eq 0 ] && log "extracted $i/$total_parts"

  if [ "$PRUNE_CONVERTED" = "1" ] && [ -z "$SRC_OVERRIDE" ]; then
    case "$src" in "$SRC"/*) rm -f "$src" ;; esac
  fi
done < "$parts_file"

est_gb=$(awk -v d="$total_dur" 'BEGIN{printf "%.1f", d*(2500+128)/8/1024/1024}')
if [ "$PLAN_ONLY" = "1" ]; then
  log "plan: $exact part(s) copy straight through, $audiofix need audio only, $full need a full encode"
  log "plan: total ${total_dur}s (~$(awk -v d="$total_dur" 'BEGIN{printf "%.1f", d/3600}')h), about ${est_gb} GB at 2.5 Mbps + 128 kbps"
  exit 0
fi
log "extracted: $exact straight copy, $audiofix audio-only, $full re-encoded"

# --------------------------------------------------------------------- mux --
log "muxing $(ls "$ES"/*.h264 2>/dev/null | wc -l) video and $(ls "$ES"/*.aac 2>/dev/null | wc -l) audio streams"
ffmpeg -nostdin -hide_banner -loglevel error -y \
  -r "$FPS" -f h264 -i <(for f in "$ES"/*.h264; do cat "$f"; rm -f "$f"; done) \
  -f aac -i <(for f in "$ES"/*.aac; do cat "$f"; rm -f "$f"; done) \
  -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart "$DEST/loop.mp4"

rmdir "$ES" 2>/dev/null || true

printf "file '%s'\n" "$DEST/loop.mp4" > "$DEST/concat.txt"
cp "$DEST/concat.txt" "$LIST"

# The clone is only needed to build norm/; dropping it halves the disk use.
if [ "${PRUNE_SOURCE:-0}" = "1" ] && [ -z "$SRC_OVERRIDE" ]; then
  log "removing the clone at $SRC (PRUNE_SOURCE=1)"
  rm -rf "$SRC"
fi
dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$DEST/loop.mp4" 2>/dev/null || echo "?")
frames=$(ffprobe -v error -select_streams v:0 -count_frames -show_entries stream=nb_read_frames -of csv=p=0 "$DEST/loop.mp4" 2>/dev/null || echo "?")
log "ready: $total_parts part(s) in one file, ${dur}s, ${frames} frames"

# The loop is only correct if it carries everything the parts carried. Compare
# the built duration with the sum measured from the parts and abort on a
# shortfall instead of shipping a shorter loop.
short=$(awk -v b="$dur" -v e="$total_dur" 'BEGIN{printf "%.3f", e-b}')
awk -v b="$dur" -v e="$total_dur" 'BEGIN{exit !(b+0 >= e-2)}' || {
  log "ABORT: the built loop is ${dur}s but the parts hold ${total_dur}s (${short}s missing)."
  log "A part was dropped somewhere. Nothing was started; fix the part list and run again."
  exit 1
}
log "check: loop matches the parts within $(awk -v b="$dur" -v e="$total_dur" 'BEGIN{printf "%.2f", e-b}')s"
log "the streamer reads $LIST"
