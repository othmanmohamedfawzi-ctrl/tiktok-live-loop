#!/usr/bin/env bash
# Build one MP4 per film from the private release assets, so the play order can
# be shuffled without touching the media.
#
# Why per film: joining whole MP4s with the concat demuxer holds for about 0.1 s
# at every film boundary, because a film's container duration is its audio
# length (about 0.16 s longer than its video). This script muxes every film with
# the audio trimmed to the video length, and then a concat playlist of the films
# is gapless: measured max frame interval 0.0333 s at a film boundary, which is
# exactly one frame at 30 fps, the same as inside a film.
#
#   FILMS_REPO=tagomize/nature-films FILMS_TOKEN_FILE=/etc/live-loop/films-token ./films.sh
#
# It builds film by film and stops cleanly when free space runs low, so it can
# be run again later and will pick up at the next unfinished film. Nothing is
# started: playlist.txt appears only when all the films are built.
set -euo pipefail

REPO="${FILMS_REPO:-tagomize/nature-films}"
DEST="${DEST:-/srv/films}"
TOKEN="${FILMS_TOKEN:-}"
TOKEN_FILE="${FILMS_TOKEN_FILE:-/etc/live-loop/films-token}"
SRC_OVERRIDE="${FILMS_SRC_DIR:-}"          # local copy of the parts, for testing
PLAN_ONLY="${PLAN_ONLY:-0}"                # 1 = report what would be built
PARSE_ONLY="${PARSE_ONLY:-0}"              # 1 = parse the play order, build nothing
EXPECTED_FILMS="${EXPECTED_FILMS:-77}"
EXPECTED_PARTS="${EXPECTED_PARTS:-1168}"
LIBRARY_SEC="${LIBRARY_SEC:-0}"            # optional reference length; 0 = skip
MIN_RUNTIME_SEC="${MIN_RUNTIME_SEC:-0}"    # optional floor for the whole library
RESERVE_GB="${RESERVE_GB:-1.5}"            # never fill the disk below this
KEEP_PARTS="${KEEP_PARTS:-0}"              # 1 = keep the parts and elementary streams
MAX_PARALLEL="${MAX_PARALLEL:-6}"
RIG_REPO="${RIG_REPO:-othmanmohamedfawzi-ctrl/tiktok-live-loop}"
PLAY_ORDER_REF="${PLAY_ORDER_REF:-main}"
API_BASE="${API_BASE:-https://api.github.com}"
W="${TARGET_W:-1920}" H="${TARGET_H:-1080}" FPS="${TARGET_FPS:-30}"
VB="${TARGET_VBITRATE:-2500k}"

FILMS="$DEST/films"
SRC="$DEST/source"
ES="$DEST/es"
WORK="$DEST/work"
LEDGER="$DEST/films.tsv"
PLAYLIST="$DEST/playlist.txt"

log() { printf '[films %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
vprof() { ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,pix_fmt,r_frame_rate -of csv=p=0 "$1" 2>/dev/null; }
aprof() { ffprobe -v error -select_streams a:0 -show_entries stream=codec_name,sample_rate,channels -of csv=p=0 "$1" 2>/dev/null; }
mb() { awk -v b="${1:-0}" 'BEGIN{printf "%.0f", b/1024/1024}'; }

mkdir -p "$DEST" "$FILMS" "$WORK"

# ------------------------------------------------------------- play order --
ORDER="$DEST/play-order.txt"
if [ -n "$SRC_OVERRIDE" ] && [ -s "$SRC_OVERRIDE/play-order.txt" ]; then
  ORDER="$SRC_OVERRIDE/play-order.txt"
elif [ ! -s "$ORDER" ]; then
  log "fetching the play order from $RIG_REPO@$PLAY_ORDER_REF"
  curl -fsSL --retry 3 --connect-timeout 20 \
    "https://raw.githubusercontent.com/$RIG_REPO/$PLAY_ORDER_REF/play-order.txt" -o "$ORDER" \
    || { log "ABORT: could not fetch play-order.txt from $RIG_REPO@$PLAY_ORDER_REF"; exit 1; }
fi

# One numbered line per film: "01. Albania [albania] - 17 parts, 0:09:56 - <urls>".
# The index keeps the film number, slug and declared length; a file per film
# keeps its part URLs in play order.
IDX="$WORK/films.idx"
: > "$IDX"
mkdir -p "$WORK/urls"
rm -f "$WORK"/urls/*.txt
nfilm=0; nparts=0
while IFS= read -r line; do
  [[ "$line" =~ ^[0-9]+\. ]] || continue
  num=$(printf '%s' "$line" | sed -n 's/^\([0-9]\+\)\..*/\1/p')
  slug=$(printf '%s' "$line" | sed -n 's/.*\[\([^]]*\)\].*/\1/p')
  [ -n "$slug" ] || slug=$(printf '%s' "$line" | sed -n 's/^[0-9]\+\. *\([^[]*\).*/\1/p' | tr ' ' '-' | tr -cd 'a-zA-Z0-9-')
  hms=$(printf '%s' "$line" | sed -n 's/.*, *\([0-9]\+:[0-9][0-9]:[0-9][0-9]\).*/\1/p')
  if [ -n "$hms" ]; then
    dsec=$(awk -F: -v h="$hms" 'BEGIN{split(h,a,":"); printf "%.0f", a[1]*3600+a[2]*60+a[3]}')
  else
    dsec=0
  fi
  stem=$(printf '%03d' "$((10#$num))")
  ufile="$WORK/urls/$stem.txt"
  printf '%s' "$line" | grep -oE 'https?://[^[:space:]]+' > "$ufile" || true
  np=$(wc -l < "$ufile")
  [ "$np" -gt 0 ] || { log "ABORT: film line $num lists no part URLs"; exit 1; }
  nfilm=$((nfilm+1)); nparts=$((nparts+np))
  printf '%s\t%s\t%s\t%s\t%s\n' "$stem" "$slug" "$dsec" "$np" "$ufile" >> "$IDX"
done < "$ORDER"

log "play order: $nfilm film(s), $nparts part(s) (expected $EXPECTED_FILMS / $EXPECTED_PARTS)"
[ "$nfilm" -gt 0 ] || { log "ABORT: no film lines in $ORDER"; exit 1; }
if [ "$EXPECTED_FILMS" != "0" ] && [ "$nfilm" != "$EXPECTED_FILMS" ]; then
  log "ABORT: the play order lists $nfilm film(s) but the library should have $EXPECTED_FILMS."
  log "Set EXPECTED_FILMS=$nfilm deliberately if the library really changed."
  exit 1
fi
if [ "$EXPECTED_PARTS" != "0" ] && [ "$nparts" != "$EXPECTED_PARTS" ]; then
  log "ABORT: the play order lists $nparts part(s) but the library should have $EXPECTED_PARTS."
  log "A film would come out short. Set EXPECTED_PARTS=$nparts deliberately if the library changed."
  exit 1
fi
if [ "$PARSE_ONLY" = "1" ]; then
  log "parse ok: $nfilm film(s), $nparts part(s), first $(head -1 "$IDX" | cut -f1,2)"
  exit 0
fi

# ------------------------------------------------------------------ fetch --
if [ -z "$TOKEN" ] && [ -s "$TOKEN_FILE" ]; then
  TOKEN="$(tr -d '\r\n' < "$TOKEN_FILE")"
fi
if [ -z "$SRC_OVERRIDE" ]; then
  [ -n "$TOKEN" ] || { log "no token: set FILMS_TOKEN or put it in $TOKEN_FILE"; exit 1; }
fi

map_file="$DEST/assets.tsv"
build_asset_map() {
  : > "$map_file"
  local page=1 body n
  while :; do
    body=$(curl -fsS --retry 3 --connect-timeout 20 \
      -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
      "$API_BASE/repos/$REPO/releases?per_page=100&page=$page") \
      || { log "ABORT: could not list releases from $REPO (page $page)"; exit 1; }
    n=$(printf '%s' "$body" | python3 -c 'import json,sys;print(len(json.load(sys.stdin)))' 2>/dev/null || echo 0)
    printf '%s' "$body" | python3 -c '
import json,sys
for r in json.load(sys.stdin):
    tag = r.get("tag_name","")
    for a in r.get("assets",[]):
        print("%s\t%s\t%s" % (tag, a.get("name",""), a.get("id","")))
' >> "$map_file" 2>/dev/null || true
    [ "$n" -lt 100 ] && break
    page=$((page+1)); [ "$page" -gt 30 ] && break
  done
  log "asset map: $(wc -l < "$map_file") asset(s)"
}
url_tag()  { printf '%s' "$1" | sed -n 's|.*/releases/download/\([^/]*\)/.*|\1|p'; }
url_name() { printf '%s' "$1" | sed -n 's|.*/releases/download/[^/]*/||p'; }
asset_id() { awk -F'\t' -v t="$1" -v n="$2" '$1==t && $2==n {print $3; exit}' "$map_file"; }

# One part. The token rides in a header, never in a URL or the process list.
download() {
  local url="$1" out="$2" try name id api tag
  name="$(url_name "$url")"; [ -n "$name" ] || name="$(basename "$url")"
  tag="$(url_tag "$url")"
  if [ -n "$SRC_OVERRIDE" ]; then
    if [ -s "$SRC_OVERRIDE/$tag/$name" ]; then cp "$SRC_OVERRIDE/$tag/$name" "$out"; return 0; fi
    if [ -s "$SRC_OVERRIDE/$name" ]; then cp "$SRC_OVERRIDE/$name" "$out"; return 0; fi
    return 1
  fi
  id="$(asset_id "$tag" "$name")"
  [ -n "$id" ] || return 1
  api="$API_BASE/repos/$REPO/releases/assets/$id"
  for try in 1 2 3 4; do
    if curl -fL --no-progress-meter --retry 2 --retry-delay 3 --connect-timeout 20 \
        -H "Authorization: Bearer $TOKEN" -H "Accept: application/octet-stream" \
        -o "$out.part" "$api"; then
      mv "$out.part" "$out"; return 0
    fi
    log "  retry $try failed for $name"
    sleep $(( try * 5 ))
  done
  rm -f "$out.part"
  return 1
}

if [ -z "$SRC_OVERRIDE" ]; then
  build_asset_map
  missing=0
  while IFS=$'\t' read -r stem slug dsec np ufile; do
    while IFS= read -r u; do
      [[ "$u" == *"/releases/download/"* ]] || continue
      if [ -z "$(asset_id "$(url_tag "$u")" "$(url_name "$u")")" ]; then
        log "ABORT: $(url_tag "$u")/$(url_name "$u") is in the play order but not in $REPO"
        missing=$((missing+1)); [ "$missing" -ge 3 ] && break 2
      fi
    done < "$ufile"
  done < "$IDX"
  [ "$missing" -eq 0 ] || { log "ABORT: $missing part(s) could not be resolved. Nothing downloaded."; exit 1; }
  log "all $nparts part(s) resolve to release assets"
fi

if [ "$PLAN_ONLY" = "1" ]; then
  log "plan: $nfilm film(s), $nparts part(s), library ${LIBRARY_SEC}s, about $(awk -v s="$LIBRARY_SEC" 'BEGIN{printf "%.2f", s*0.56/1024}') GB of films"
  log "plan: free $(df -Pk "$DEST" | awk 'NR==2{printf "%.2f", $4/1024/1024}') GB, reserve ${RESERVE_GB} GB"
  exit 0
fi

# --------------------------------------------------------------- the loop --
have_films=$(find "$FILMS" -maxdepth 1 -type f -name '*.mp4' | wc -l)
log "already built: $have_films of $nfilm film(s)"
[ -s "$LEDGER" ] || : > "$LEDGER"
total_built=$(awk -F'\t' '{s+=$3} END{printf "%.0f", s+0}' "$LEDGER" 2>/dev/null || echo 0)

built_now=0; stopped_for_space=0
while IFS=$'\t' read -r stem slug dsec np ufile; do
  out="$FILMS/$stem-$slug.mp4"
  if [ -s "$out" ] && grep -q "^$stem	" "$LEDGER"; then continue; fi

  # Space: the film itself, plus parts in flight, plus the reserve.
  est_mb=$(awk -v s="$dsec" 'BEGIN{printf "%.0f", s*0.56*1.15}')
  free_mb=$(df -Pm "$DEST" | awk 'NR==2{print $4}')
  need_mb=$(awk -v e="$est_mb" -v r="$RESERVE_GB" 'BEGIN{printf "%.0f", e+120+r*1024}')
  if [ "$free_mb" -lt "$need_mb" ]; then
    log "STOPPING for space: $built_now built this run, ${free_mb} MB free, the next film needs about ${need_mb} MB."
    log "Free space (for example delete the old loop.mp4 once the stream is stopped) and run again."
    stopped_for_space=1
    break
  fi

  log "film $stem ($slug): ${dsec}s, $np part(s), about ${est_mb} MB, ${free_mb} MB free"
  pdir="$SRC/$stem"; edir="$ES/$stem"
  mkdir -p "$pdir" "$edir"

  i=0
  while IFS= read -r u; do
    i=$((i+1))
    pf="$pdir/$(printf '%02d' "$i").mp4"
    [ -s "$pf" ] && continue
    while [ "$(jobs -rp | wc -l)" -ge "$MAX_PARALLEL" ]; do sleep 0.2; done
    ( download "$u" "$pf" || { log "ABORT: film $stem part $i would not download: $u"; exit 1; } ) &
  done < "$ufile"
  wait
  got=$(find "$pdir" -maxdepth 1 -type f -name '*.mp4' | wc -l)
  [ "$got" -eq "$np" ] || { log "ABORT: film $stem has $got of $np part(s) on disk"; exit 1; }

  fdur=0; pvsum=0
  for pf in "$pdir"/*.mp4; do
    b=$(basename "$pf" .mp4)
    vout="$edir/$b.h264"; aout="$edir/$b.aac"
    vp="$(vprof "$pf" || true)"; ap="$(aprof "$pf" || true)"
    [ -n "$vp" ] || { log "ABORT: film $stem part $b is not readable video"; exit 1; }
    pdur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$pf" 2>/dev/null || echo 0)
    fdur=$(awk -v a="$fdur" -v b="$pdur" 'BEGIN{printf "%.3f", a+b}')
    # The video length of the part, which is what the film's video must match.
    # A part's container length is its audio length, about one AAC frame longer
    # than its video, so the two are never compared against each other.
    pvdur=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of csv=p=0 "$pf" 2>/dev/null || echo "")
    [ -n "$pvdur" ] || pvdur="$pdur"
    pvsum=$(awk -v a="$pvsum" -v b="$pvdur" 'BEGIN{printf "%.3f", a+b}')
    work="$pf"; tmpmp4=""
    if ! { [ "$vp" = "h264,$W,$H,yuv420p,$FPS/1" ] && [ -n "$ap" ]; }; then
      tmpmp4="$edir/$b.tmp.mp4"
      vf="scale=$W:$H:force_original_aspect_ratio=decrease,pad=$W:$H:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=$FPS,format=yuv420p"
      venc=(-c:v libx264 -preset veryfast -profile:v high -level 4.1
            -b:v "$VB" -maxrate "$VB" -bufsize 5000k
            -g $((FPS*2)) -keyint_min $((FPS*2)) -sc_threshold 0 -pix_fmt yuv420p)
      if [ -n "$ap" ]; then
        ffmpeg -nostdin -hide_banner -loglevel error -y -i "$pf" -vf "$vf" "${venc[@]}" \
          -c:a aac -b:a 128k -ar 44100 -ac 2 "$tmpmp4"
      else
        ffmpeg -nostdin -hide_banner -loglevel error -y -i "$pf" \
          -f lavfi -i anullsrc=channel_layout=stereo:sample_rate=44100 \
          -map 0:v:0 -map 1:a:0 -shortest -vf "$vf" "${venc[@]}" \
          -c:a aac -b:a 128k -ar 44100 -ac 2 "$tmpmp4"
      fi
      work="$tmpmp4"
    fi
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$work" -map 0:v:0 -c copy -f h264 "$vout" \
      || { log "ABORT: extracting video of film $stem part $b failed"; exit 1; }
    if [ -n "$ap" ] && [ "$ap" = "aac,44100,2" ]; then
      ffmpeg -nostdin -hide_banner -loglevel error -y -i "$work" -map 0:a:0 -c copy -f adts "$aout" \
        || { log "ABORT: extracting audio of film $stem part $b failed"; exit 1; }
    elif [ -n "$ap" ]; then
      ffmpeg -nostdin -hide_banner -loglevel error -y -i "$work" -map 0:a:0 \
        -c:a aac -b:a 128k -ar 44100 -ac 2 -f adts "$aout" \
        || { log "ABORT: re-encoding audio of film $stem part $b failed"; exit 1; }
    else
      ffmpeg -nostdin -hide_banner -loglevel error -y -f lavfi \
        -i "anullsrc=channel_layout=stereo:sample_rate=44100" -t "$pdur" \
        -c:a aac -b:a 128k -ar 44100 -ac 2 -f adts "$aout" \
        || { log "ABORT: building silent audio for film $stem part $b failed"; exit 1; }
    fi
    [ -n "$tmpmp4" ] && rm -f "$tmpmp4"
    [ -s "$vout" ] || { log "ABORT: film $stem part $b produced no video stream"; exit 1; }
    [ -s "$aout" ] || { log "ABORT: film $stem part $b produced no audio stream"; exit 1; }
  done

  # One mux per film, then trim the audio to the video length so the film's
  # container duration is its video duration. Without that trim a playlist of
  # films holds for about 0.1 s at every boundary.
  raw="$WORK/$stem.raw.mp4"
  ffmpeg -nostdin -hide_banner -loglevel error -y \
    -r "$FPS" -f h264 -i <(for f in "$edir"/*.h264; do cat "$f"; done) \
    -f aac -i <(for f in "$edir"/*.aac; do cat "$f"; done) \
    -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart "$raw" \
    || { log "ABORT: muxing film $stem failed"; exit 1; }

  vdur=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of csv=p=0 "$raw" 2>/dev/null || echo 0)
  cdur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$raw" 2>/dev/null || echo 0)
  over=$(awk -v c="${cdur:-0}" -v v="${vdur:-0}" 'BEGIN{printf "%.3f", c-v}')
  if awk -v o="$over" 'BEGIN{exit !(o+0 > 0.04)}'; then
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$raw" -map 0 -c copy -shortest "$out" \
      || { log "ABORT: trimming film $stem to its video length failed"; exit 1; }
    rm -f "$raw"
    log "  film $stem: audio ran ${over}s past the video, trimmed"
  else
    mv "$raw" "$out"
  fi

  # Checks: readable, close to the declared length, and starting on a keyframe
  # so any shuffled order starts cleanly.
  fv=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of csv=p=0 "$out" 2>/dev/null || echo 0)
  fc=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$out" 2>/dev/null || echo 0)
  [ -s "$out" ] || { log "ABORT: film $stem is empty"; exit 1; }
  awk -v d="${fv:-0}" 'BEGIN{exit !(d+0 > 0)}' || { log "ABORT: film $stem has no video duration"; exit 1; }
  if [ "$dsec" -gt 0 ]; then
    awk -v b="$fv" -v e="$dsec" 'BEGIN{exit !(b+0 >= e-3)}' || {
      log "ABORT: film $stem is ${fv}s but the play order says ${dsec}s - a part is missing"
      exit 1
    }
  fi
  kf=$(ffprobe -v error -select_streams v:0 -read_intervals '%+#1' -show_entries packet=flags -of csv=p=0 "$out" 2>/dev/null | head -1 || true)
  case "$kf" in
    *K*) ;;
    *) log "ABORT: film $stem does not start on a keyframe (flags '${kf:-none}') - a shuffled order would start on a damaged frame"; exit 1 ;;
  esac

  bytes=$(stat -c %s "$out" 2>/dev/null || echo 0)
  printf '%s\t%s\t%.3f\t%.3f\t%s\t%s\t%.3f\n' "$stem" "$slug" "$fv" "${fc:-0}" "$bytes" "$np" "$pvsum" >> "$LEDGER"
  total_built=$(awk -v a="$total_built" -v b="$fv" 'BEGIN{printf "%.0f", a+b}')
  built_now=$((built_now+1))
  log "  film $stem done: ${fv}s, $(mb "$bytes") MB"

  if [ "$KEEP_PARTS" != "1" ]; then
    rm -rf "$pdir" "$edir"
  fi
done < "$IDX"

# --------------------------------------------------------------- the result --
have=$(find "$FILMS" -maxdepth 1 -type f -name '*.mp4' | wc -l)
log "built: $have of $nfilm film(s), $((total_built/60)) min $((total_built%60)) s of video"

if [ "$have" -ne "$nfilm" ]; then
  log "INCOMPLETE: $have of $nfilm film(s) are ready. Run this again to continue;"
  log "playlist.txt is written only when every film is built."
  if [ "$stopped_for_space" = "1" ]; then exit 0; fi
  exit 1
fi

# The films carry the parts' video, so they are compared against the parts'
# video. A part's container length is its audio length, about one AAC frame
# longer, and those frames add up: 1168 of them are 26 s, which is not content
# missing but the padding the single-file build carries in its audio track.
pvtotal=$(awk -F'\t' '$7!=""{s+=$7} END{printf "%.0f", s+0}' "$LEDGER")
vtotal=$(awk -F'\t' '{s+=$3} END{printf "%.0f", s+0}' "$LEDGER")
short=$(awk -v b="$vtotal" -v e="$pvtotal" 'BEGIN{printf "%.0f", e-b}')
log "check: films hold ${vtotal}s of video, their parts hold ${pvtotal}s of video (${short}s difference)"
if awk -v s="$short" 'BEGIN{exit !(s+0 > 3)}'; then
  log "ABORT: the films hold ${vtotal}s of video but the parts hold ${pvtotal}s (${short}s missing)."
  log "A part was dropped. Nothing was started; check films.tsv against the play order."
  exit 1
fi
if [ "$LIBRARY_SEC" != "0" ]; then
  short2=$(awk -v b="$vtotal" -v e="$LIBRARY_SEC" 'BEGIN{printf "%.0f", e-b}')
  if awk -v s="$short2" 'BEGIN{exit !(s+0 > 3)}'; then
    log "ABORT: the films hold ${vtotal}s of video, ${short2}s under the ${LIBRARY_SEC}s reference."
    exit 1
  fi
fi
if [ "$MIN_RUNTIME_SEC" != "0" ]; then
  awk -v b="$total_built" -v m="$MIN_RUNTIME_SEC" 'BEGIN{exit !(b+0 >= m)}' || {
    log "ABORT: the films hold ${total_built}s, under the ${MIN_RUNTIME_SEC}s floor. Not starting."
    exit 1
  }
  log "check: ${total_built}s clears the ${MIN_RUNTIME_SEC}s floor"
fi
# Every check passed, so the playlist is written last: an aborted run never
# leaves a playlist behind for the streamer to pick up.
: > "$PLAYLIST.tmp"
while IFS=$'\t' read -r stem slug dsec np ufile; do
  f="$FILMS/$stem-$slug.mp4"
  [ -s "$f" ] || { log "ABORT: $f is missing but the play order lists it"; rm -f "$PLAYLIST.tmp"; exit 1; }
  printf "file '%s'\n" "$f" >> "$PLAYLIST.tmp"
done < "$IDX"
mv "$PLAYLIST.tmp" "$PLAYLIST"
log "wrote $PLAYLIST with $nfilm film(s)"
log "the streamer reads $PLAYLIST"
