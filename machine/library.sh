#!/usr/bin/env bash
# Pull the private films library onto this machine and prepare it for a
# 24/7 stream. Run once, then again whenever the library changes.
#
# The parts are release assets in the private repo. library.sh reads the play
# order from the rig repo, downloads each part in that order with the token in
# an HTTP header, and assembles one loop.mp4. Nothing is cloned: the private
# repo tree holds no media.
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
MIN_RUNTIME_SEC="${MIN_RUNTIME_SEC:-0}"    # optional floor, e.g. 43200 for twelve hours
LIBRARY_GB="${LIBRARY_GB:-23.65}"          # measured size of the library
PEAK_GB="${PEAK_GB:-27.65}"                # library + 4 GB margin
RIG_REPO="${RIG_REPO:-othmanmohamedfawzi-ctrl/tiktok-live-loop}"
API_BASE="${API_BASE:-https://api.github.com}"
MAX_PARALLEL="${MAX_PARALLEL:-6}"           # concurrent downloads
PLAY_ORDER_REF="${PLAY_ORDER_REF:-main}"
W="${TARGET_W:-1920}" H="${TARGET_H:-1080}" FPS="${TARGET_FPS:-30}"
VB="${TARGET_VBITRATE:-2500k}"

SRC="$DEST/source"
ES="$DEST/es"
DURLEDGER="$DEST/durations.tsv"
NORM="$DEST/norm"
LIST="$DEST/loop.txt"

log() { printf '[library %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
vprof() { ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,pix_fmt,r_frame_rate -of csv=p=0 "$1" 2>/dev/null; }
aprof() { ffprobe -v error -select_streams a:0 -show_entries stream=codec_name,sample_rate,channels -of csv=p=0 "$1" 2>/dev/null; }

mkdir -p "$DEST" "$NORM" "$ES"

# ------------------------------------------------------------------ fetch --
if [ -z "$TOKEN" ] && [ -s "$TOKEN_FILE" ]; then
  TOKEN="$(tr -d '\r\n' < "$TOKEN_FILE")"
fi
[ -n "$TOKEN" ] || { log "no token: set FILMS_TOKEN or put it in $TOKEN_FILE"; exit 1; }
if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::add-mask::$TOKEN"; fi

mkdir -p "$SRC"

# ------------------------------------------------------- release asset map --
# The browser download URL (github.com/.../releases/download/...) 404s for this
# token, so every part is fetched through the API asset endpoint instead:
#   GET /repos/<repo>/releases/assets/<id>  with Accept: application/octet-stream
# That needs the asset id, so the releases are listed once and mapped by
# (tag, asset name).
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
  log "asset map: $(wc -l < "$map_file") asset(s) from $page release page(s)"
}

# tag and asset name out of a release download URL
url_tag()  { printf '%s' "$1" | sed -n 's|.*/releases/download/\([^/]*\)/.*|\1|p'; }
url_name() { printf '%s' "$1" | sed -n 's|.*/releases/download/[^/]*/||p'; }
asset_id() { awk -F'\t' -v t="$1" -v n="$2" '$1==t && $2==n {print $3; exit}' "$map_file"; }

# One part, with retries. The token rides in a header, so it never appears in
# a URL, in curl's process list, or in a log line.
download() {
  local url="$1" out="$2" try name id api
  name="$(basename "$url")"
  if [[ "$url" == *"/releases/download/"* ]]; then
    name="$(url_name "$url")"
    id="$(asset_id "$(url_tag "$url")" "$name")"
    [ -n "$id" ] || return 1
    api="$API_BASE/repos/$REPO/releases/assets/$id"
    for try in 1 2 3 4; do
      if curl -fL --no-progress-meter --retry 2 --retry-delay 3 --connect-timeout 20 \
          -H "Authorization: Bearer $TOKEN" -H "Accept: application/octet-stream" \
          -o "$out.part" "$api"; then
        mv "$out.part" "$out"
        return 0
      fi
      log "  retry $try failed for $name"
      sleep $(( try * 5 ))
    done
    rm -f "$out.part"
    return 1
  fi
  for try in 1 2 3 4; do
    if curl -fL --no-progress-meter --retry 2 --retry-delay 3 --connect-timeout 20 \
        -o "$out.part" "$url"; then
      mv "$out.part" "$out"
      return 0
    fi
    log "  retry $try failed for $name"
    sleep $(( try * 5 ))
  done
  rm -f "$out.part"
  return 1
}

# ------------------------------------------------------- parallel download --
# The build is latency-bound, not bandwidth-bound: each part is a redirect plus
# a blob fetch, so a handful of concurrent curls cuts the wall clock without
# changing the order. Part N of the play order is still NNNNN.mp4, and a part
# already on disk is skipped, so a restart resumes where it stopped.
download_missing() {
  local i=0 url src started missing=0 skipped=0 st
  : > "$DEST/failed.txt"
  started=$(date +%s)
  while IFS= read -r url; do
    i=$((i+1))
    [[ "$url" == http* ]] || continue
    src="$(part_path "$i")"
    st=$(printf '%05d' "$i")
    # Already extracted in an earlier run: nothing to fetch, and any source
    # still lying around from that run is deleted so it cannot become a second
    # copy of the library on a 40 GB disk.
    if [ -s "$ES/$st.h264" ] && [ -s "$ES/$st.aac" ]; then
      if [ -s "$src" ]; then rm -f "$src"; fi
      skipped=$((skipped+1))
      continue
    fi
    [ -s "$src" ] && continue
    while [ "$(jobs -rp | wc -l)" -ge "$MAX_PARALLEL" ]; do sleep 0.2; done
    ( download "$url" "$src" || printf '%s\t%s\n' "$i" "$url" >> "$DEST/failed.txt" ) &
    if [ $((i % 100)) -eq 0 ]; then
      log "  queued up to part $i/$total_parts"
    fi
  done < "$parts_file"
  wait
  if [ -s "$DEST/failed.txt" ]; then
    missing=$(wc -l < "$DEST/failed.txt")
    log "ABORT: $missing part(s) would not download:"
    head -3 "$DEST/failed.txt" | while IFS=$'\t' read -r n u; do log "  part $n: $u"; done
    exit 1
  fi
  log "download stage done in $(( $(date +%s) - started ))s with $MAX_PARALLEL workers ($skipped part(s) already extracted, skipped)"
}

# ------------------------------------------------------------- play order --
# The play order lives in the rig repo. Every line names a film; the URLs on
# it are that film's parts, in play order. Every URL in the file, read top to
# bottom, is the whole library in order.
parts_file="$DEST/parts.txt"
ORDER="${PLAY_ORDER:-}"
if [ -z "$ORDER" ] && [ -n "$SRC_OVERRIDE" ]; then
  for c in play-order.txt playlist.txt order.txt films.txt; do
    if [ -s "$SRC_OVERRIDE/$c" ]; then ORDER="$SRC_OVERRIDE/$c"; break; fi
  done
fi
if [ -z "$ORDER" ]; then
  ORDER="$DEST/play-order.txt"
  log "fetching the play order from $RIG_REPO@$PLAY_ORDER_REF"
  curl -fsSL --retry 3 --connect-timeout 20 \
    "https://raw.githubusercontent.com/$RIG_REPO/$PLAY_ORDER_REF/play-order.txt" -o "$ORDER" \
    || { log "ABORT: could not fetch play-order.txt from $RIG_REPO@$PLAY_ORDER_REF"; exit 1; }
fi

# URLs are taken only from the numbered film lines. A URL mentioned anywhere
# else - an example in the header, a comment - is not a part and must not count.
films=$(grep -cE '^[0-9]+\.' "$ORDER" || true)
if [ "$films" -gt 0 ]; then
  grep -E '^[0-9]+\.' "$ORDER" | grep -oE 'https?://[^[:space:]]+' > "$parts_file" || true
fi
if [ ! -s "$parts_file" ]; then
  # No numbered film lines with URLs: a plain list, one path or URL per line
  grep -vE '^[[:space:]]*(#|$)' "$ORDER" | sed 's/\r$//' > "$parts_file"
fi
total_parts=$(wc -l < "$parts_file")
[ "$total_parts" -gt 0 ] || { log "ABORT: the play order lists no parts ($ORDER)"; exit 1; }
log "play order: $films film(s), $total_parts part(s) (expected $EXPECTED_PARTS)"
if [ "$EXPECTED_PARTS" != "0" ] && [ "$total_parts" != "$EXPECTED_PARTS" ]; then
  log "ABORT: the play order lists $total_parts part(s) but the library should have $EXPECTED_PARTS."
  log "The loop would be shorter than twelve hours, so nothing is built. Fix the play"
  log "order, or set EXPECTED_PARTS=$total_parts deliberately if the library really changed."
  exit 1
fi

# Every part must resolve to an asset id before a single byte is downloaded,
# so a bad play order fails in seconds rather than after an hour.
if [ "${PARSE_ONLY:-0}" != "1" ]; then
  build_asset_map
  missing=0
  while IFS= read -r u; do
    [[ "$u" == *"/releases/download/"* ]] || continue
    t="$(url_tag "$u")"; n="$(url_name "$u")"
    if [ -z "$(asset_id "$t" "$n")" ]; then
      log "ABORT: the play order names $t/$n but the repo has no such release asset"
      missing=$((missing+1))
      [ "$missing" -ge 3 ] && break
    fi
  done < "$parts_file"
  [ "$missing" -eq 0 ] || { log "ABORT: $missing part(s) could not be resolved. Nothing downloaded."; exit 1; }
  log "all $total_parts part(s) resolve to release assets"
fi

if [ "${PARSE_ONLY:-0}" = "1" ]; then
  log "parse ok: $films film(s), $total_parts part(s), first $(head -1 "$parts_file" | sed 's|.*/download/||')"
  exit 0
fi

# A part that will be downloaded lands at $SRC/NNNNN.mp4 in play order.
part_path() { printf '%s/%05d.mp4' "$SRC" "$1"; }

# ---------------------------------------------------------------- plan mode --
if [ "$PLAN_ONLY" = "1" ]; then
  sample=(1 $(( total_parts / 2 )) "$total_parts")
  log "plan: sampling 3 part(s) to check the profile (the full classification happens in the build)"
  for n in "${sample[@]}"; do
    url="$(sed -n "${n}p" "$parts_file")"
    out="$DEST/sample-$n.mp4"
    if [[ "$url" == http* ]]; then
      download "$url" "$out" || { log "ABORT: sample part $n would not download: $url"; exit 1; }
    else
      out="$SRC/$url"; [ -s "$out" ] || out="$url"
    fi
    vp="$(vprof "$out" || true)"; ap="$(aprof "$out" || true)"
    if [ "$vp" = "h264,$W,$H,yuv420p,$FPS/1" ] && [ "$ap" = "aac,44100,2" ]; then
      log "  part $n: $vp | $ap -> copies straight through"
    elif [ "$vp" = "h264,$W,$H,yuv420p,$FPS/1" ] && [ -n "$ap" ]; then
      log "  part $n: $vp | $ap -> audio re-encoded only"
    else
      log "  part $n: ${vp:-unreadable} | ${ap:-no audio} -> full encode"
    fi
    rm -f "$out"
  done
  log "plan: $films film(s), $total_parts part(s), library ${LIBRARY_GB} GB, peak ${PEAK_GB} GB"
  exit 0
fi

# ---------------------------------------------------------------- disk guard --
src_gb="$LIBRARY_GB"
have_gb=$(awk -v k="$(du -sk "$SRC" 2>/dev/null | cut -f1 || echo 0)" 'BEGIN{printf "%.2f", k/1024/1024}')
log "already downloaded: ${have_gb} GB of ${src_gb} GB"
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

# Everything must be on disk before extraction starts, and the extraction stage
# stays sequential: two vCPUs are not the place to add load.
log "downloading the parts that are not on disk yet"
download_missing

# -------------------------------------------------------------- normalise --
# The loop is assembled as elementary streams, which is the only -c copy
# method that leaves zero gaps at part boundaries:
#   part.mp4 -> v.h264 + a.aac   (both -c copy, no re-encode)
#   all the .h264 files concatenated, all the .aac files concatenated
#   one mux back into loop.mp4
# The streams are fed to the muxer through pipes and deleted as they are read,
# so the box never holds the source, the elementary streams and the finished
# loop at the same time.
exact=0; audiofix=0; full=0; total_dur=0
i=0
while IFS= read -r rel; do
  i=$((i+1))
  stem=$(printf '%05d' "$i")
  vout="$ES/$stem.h264"
  aout="$ES/$stem.aac"
  if [ -s "$vout" ] && [ -s "$aout" ]; then
    # Already extracted in an earlier, interrupted run: do not download again.
    # Raw H.264 carries no container duration, so the length comes from the
    # ledger written when it was extracted, or from its frame count.
    d=$(awk -F'\t' -v s="$stem" '$1==s {print $2; exit}' "$DURLEDGER" 2>/dev/null || true)
    if [ -z "$d" ]; then
      fr=$(ffprobe -v error -f h264 -count_frames -select_streams v:0 -show_entries stream=nb_read_frames -of csv=p=0 "$vout" 2>/dev/null || echo 0)
      d=$(awk -v f="${fr:-0}" -v r="$FPS" 'BEGIN{printf "%.3f", (r>0? f/r : 0)}')
    fi
    total_dur=$(awk -v a="$total_dur" -v b="$d" 'BEGIN{printf "%.3f", a+b}')
    exact=$((exact+1))
    continue
  fi
  if [[ "$rel" == http* ]]; then
    src="$(part_path "$i")"
    if [ ! -s "$src" ]; then
      download "$rel" "$src" || { log "ABORT: part $i/$total_parts would not download: $rel"; exit 1; }
    fi
  else
    src="$SRC/$rel"
    [ -s "$src" ] || src="$rel"
  fi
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
  printf '%s\t%s\n' "$stem" "$dur" >> "$DURLEDGER"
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
if [ "$MIN_RUNTIME_SEC" != "0" ]; then
  awk -v b="$dur" -v m="$MIN_RUNTIME_SEC" 'BEGIN{exit !(b+0 >= m)}' || {
    log "ABORT: the loop is ${dur}s, under the ${MIN_RUNTIME_SEC}s floor. Not starting."
    exit 1
  }
  log "check: ${dur}s clears the ${MIN_RUNTIME_SEC}s floor"
fi
log "the streamer reads $LIST"
