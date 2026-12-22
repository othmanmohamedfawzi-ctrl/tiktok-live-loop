#!/usr/bin/env bash
# Download the clips and turn them into ONE file, work/loop.mp4, that ffmpeg
# can push on repeat with -c copy.
#
# Two sources, in this order of preference:
#   1. A private GitHub repo, when FILMS_REPO is set. The play order is the
#      line order of the playlist file inside that repo, so the order he
#      keeps there is the order that plays. Needs FILMS_TOKEN with read
#      access to that repo.
#   2. The URLs listed in videos.txt, for clips that are already public.
#
# Every clip is re-encoded to the same profile (resolution, fps, codec,
# pixel format, audio layout) because the join step and the live push both
# rely on every segment looking identical to ffmpeg.
#
# Re-running is cheap: a stamp records which videos.txt (and which output
# settings) produced work/loop.mp4, and a match skips everything.
set -euo pipefail

WORK="${WORK:-work}"
MANIFEST="${MANIFEST:-videos.txt}"
# Private-repo source (optional). FILMS_REPO=owner/repo turns it on.
FILMS_REPO="${FILMS_REPO:-}"
FILMS_TOKEN="${FILMS_TOKEN:-}"
FILMS_REF="${FILMS_REF:-main}"
FILMS_PLAYLIST="${FILMS_PLAYLIST:-playlist.txt}"
FILMS_API="${FILMS_API:-https://api.github.com}"
W="${TARGET_W:-1080}"
H="${TARGET_H:-1920}"
FPS="${TARGET_FPS:-30}"
VBITRATE="${TARGET_VBITRATE:-2500k}"

SRC="$WORK/src"
NORM="$WORK/norm"
STAMP="$WORK/stamp"

log() { printf '[prepare %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

mkdir -p "$SRC" "$NORM"

# Keep the token out of every later log line.
if [ -n "$FILMS_TOKEN" ] && [ -n "${GITHUB_ACTIONS:-}" ]; then
  echo "::add-mask::$FILMS_TOKEN"
fi

urlencode() { python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$1"; }

# Fetch one file from the private repo, token in a header so it never lands
# in a URL that a log could capture.
repo_get() {
  local path="$1" out="$2"
  curl -fL --no-progress-meter --retry 3 --retry-delay 3 --connect-timeout 20 \
    -H "Authorization: Bearer $FILMS_TOKEN" \
    -H "Accept: application/vnd.github.raw" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -o "$out" "$FILMS_API/repos/$FILMS_REPO/contents/$(urlencode "$path")?ref=$(urlencode "$FILMS_REF")"
}

PLAYLIST_FILE=""
if [ -n "$FILMS_REPO" ]; then
  [ -n "$FILMS_TOKEN" ] || { log "FILMS_REPO is set but FILMS_TOKEN is empty; cannot read the private repo"; exit 1; }
  PLAYLIST_FILE="$WORK/playlist.txt"
  log "reading the play order from $FILMS_REPO@$FILMS_REF:$FILMS_PLAYLIST"
  repo_get "$FILMS_PLAYLIST" "$PLAYLIST_FILE" || { log "could not fetch $FILMS_PLAYLIST from $FILMS_REPO"; exit 1; }
  stamp_src="$PLAYLIST_FILE"
else
  stamp_src="$MANIFEST"
fi

want_stamp="$(sha256sum "$stamp_src" 2>/dev/null | cut -d' ' -f1)-${W}x${H}@${FPS}-${VBITRATE}-${FILMS_REPO:-public}"
if [ -s "$WORK/loop.mp4" ] && [ "$(cat "$STAMP" 2>/dev/null || true)" = "$want_stamp" ]; then
  log "loop.mp4 already matches the play list and the output settings, nothing to do"
  exit 0
fi

# ---------------------------------------------------------------- download --
URLS=()
if [ -n "$FILMS_REPO" ]; then
  mapfile -t NAMES < <(grep -vE '^[[:space:]]*(#|$)' "$PLAYLIST_FILE")
  [ "${#NAMES[@]}" -gt 0 ] || { log "$FILMS_PLAYLIST lists no clips"; exit 1; }
  log "${#NAMES[@]} clip(s) in the play order"
  i=0
  for name in "${NAMES[@]}"; do
    i=$((i+1))
    name="${name%$'\r'}"
    ext="mp4"
    case "$name" in
      *.mov) ext=mov ;;
      *.webm) ext=webm ;;
      *.mkv) ext=mkv ;;
      *.m4v) ext=m4v ;;
      *.avi) ext=avi ;;
    esac
    out="$SRC/$(printf '%03d' "$i").$ext"
    if [ -s "$out" ]; then
      log "already downloaded: $name"
      continue
    fi
    log "downloading clip $i: $name"
    repo_get "$name" "$out" || { log "could not fetch $name from $FILMS_REPO"; exit 1; }
  done
else
  mapfile -t URLS < <(grep -vE '^[[:space:]]*(#|$)' "$MANIFEST" 2>/dev/null || true)
fi

if [ -z "$FILMS_REPO" ] && [ "${#URLS[@]}" -gt 0 ]; then
  log "${#URLS[@]} clip(s) listed in $MANIFEST"
  i=0
  for url in "${URLS[@]}"; do
    i=$((i+1))
    ext="mp4"
    case "${url%%\?*}" in
      *.mov) ext=mov ;;
      *.webm) ext=webm ;;
      *.mkv) ext=mkv ;;
      *.m4v) ext=m4v ;;
      *.avi) ext=avi ;;
    esac
    out="$SRC/$(printf '%03d' "$i").$ext"
    if [ -s "$out" ]; then
      log "already downloaded: $(basename "$out")"
      continue
    fi
    log "downloading clip $i"
    curl -fL --no-progress-meter --retry 3 --retry-delay 3 --connect-timeout 20 -o "$out" "$url"
  done
elif [ -z "$FILMS_REPO" ] && compgen -G "$SRC/*" >/dev/null; then
  log "no entries in $MANIFEST, using the clips already in $SRC"
elif [ -z "$FILMS_REPO" ]; then
  log "nothing to do: $MANIFEST is empty and $SRC has no clips"
  exit 1
fi

# --------------------------------------------------------------- normalise --
: > "$WORK/concat.txt"
count=0
for f in "$SRC"/*; do
  [ -f "$f" ] || continue
  stem="$(basename "${f%.*}")"
  target="$NORM/$stem.mp4"

  if [ -s "$target" ] && [ "$target" -nt "$f" ]; then
    log "normalised already: $stem"
  else
    log "normalising $stem"
    audio_streams="$(ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 "$f" || true)"
    vf="scale=$W:$H:force_original_aspect_ratio=decrease,pad=$W:$H:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=$FPS,format=yuv420p"
    venc=(-c:v libx264 -preset veryfast -profile:v high -level 4.1
          -b:v "$VBITRATE" -maxrate "$VBITRATE" -bufsize 5000k
          -g $((FPS*2)) -keyint_min $((FPS*2)) -sc_threshold 0
          -pix_fmt yuv420p)
    if [ -n "$audio_streams" ]; then
      ffmpeg -nostdin -hide_banner -loglevel warning -y -i "$f" \
        -vf "$vf" "${venc[@]}" \
        -c:a aac -b:a 128k -ar 44100 -ac 2 \
        -movflags +faststart "$target"
    else
      # A clip with no audio gets silence, so the live stream always carries
      # an audio track (some players mute streams that have none).
      log "  no audio in $stem, adding silence"
      ffmpeg -nostdin -hide_banner -loglevel warning -y -i "$f" \
        -f lavfi -i anullsrc=channel_layout=stereo:sample_rate=44100 \
        -map 0:v:0 -map 1:a:0 -shortest \
        -vf "$vf" "${venc[@]}" \
        -c:a aac -b:a 128k -ar 44100 -ac 2 \
        -movflags +faststart "$target"
    fi
  fi

  printf "file '%s'\n" "$(cd "$NORM" && pwd)/$(basename "$target")" >> "$WORK/concat.txt"
  count=$((count+1))
done

[ "$count" -gt 0 ] || { log "no clips to normalise"; exit 1; }

# ------------------------------------------------------- one file to loop on --
log "joining $count clip(s) into $WORK/loop.mp4"
# Video is copied (no CPU cost). Audio is re-encoded, because copying it makes
# the joins land on uneven audio-frame boundaries and ffmpeg then shifts
# timestamps at every seam; encoding it gives one continuous track.
ffmpeg -nostdin -hide_banner -loglevel warning -y \
  -f concat -safe 0 -i "$WORK/concat.txt" \
  -c:v copy -c:a aac -b:a 128k -ar 44100 -ac 2 \
  -movflags +faststart "$WORK/loop.mp4"

duration="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$WORK/loop.mp4")"
size="$(du -h "$WORK/loop.mp4" | cut -f1)"
log "loop.mp4 ready: ${duration}s, $size, $W x $H @ ${FPS}fps, $VBITRATE"

# Keep the cache small: the originals are no longer needed once loop.mp4 is built.
rm -rf "$SRC"
printf '%s\n' "$want_stamp" > "$STAMP"
