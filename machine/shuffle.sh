#!/usr/bin/env bash
# Put the per-film library into a new random play order.
#
# The streamer reads playlist.txt, so this only rewrites that file: no media is
# read, copied or re-encoded, and the switch takes effect the next time the
# stream starts. Every film is gapless against the next one because films.sh
# muxes each film with its audio trimmed to its video length.
#
#   live-loop-shuffle                 # a fresh random order
#   live-loop-shuffle --seed 42       # the same order every time
#
# Nothing is started or restarted here. Restart live-loop.service to play it.
set -euo pipefail

DEST="${DEST:-/srv/films}"
FILMS="${FILMS_DIR:-$DEST/films}"
PLAYLIST="${PLAYLIST:-$DEST/playlist.txt}"
EXPECTED_FILMS="${EXPECTED_FILMS:-77}"
SEED=""
ALLOW_PARTIAL=0

while [ $# -gt 0 ]; do
  case "$1" in
    --seed)         SEED="${2:-}"; [ -n "$SEED" ] || { echo "--seed needs a number" >&2; exit 2; }; shift 2 ;;
    --seed=*)       SEED="${1#*=}"; shift ;;
    --allow-partial) ALLOW_PARTIAL=1; shift ;;
    --playlist)     PLAYLIST="${2:-}"; shift 2 ;;
    --films-dir)    FILMS="${2:-}"; shift 2 ;;
    -h|--help)      sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

[ -d "$FILMS" ] || { echo "no films directory at $FILMS - run live-loop-films first" >&2; exit 1; }
mapfile -t all < <(find "$FILMS" -maxdepth 1 -type f -name '*.mp4' -printf '%f\n' | sort)
n="${#all[@]}"
[ "$n" -gt 0 ] || { echo "no film files in $FILMS" >&2; exit 1; }
if [ "$ALLOW_PARTIAL" != "1" ] && [ "$EXPECTED_FILMS" != "0" ] && [ "$n" -ne "$EXPECTED_FILMS" ]; then
  echo "found $n film(s) in $FILMS but expected $EXPECTED_FILMS." >&2
  echo "A playlist now would leave films out of the stream. Build the rest first," >&2
  echo "or pass --allow-partial deliberately." >&2
  exit 1
fi

if [ -z "$SEED" ]; then
  SEED="$(python3 -c 'import random;print(random.randrange(1, 2**31-1))')"
fi

order="$(python3 - "$SEED" "${all[@]}" <<'PY'
import random, sys
seed = int(sys.argv[1]); films = sys.argv[2:]
random.Random(seed).shuffle(films)
print("\n".join(films))
PY
)"

# Write it out only if every film appears exactly once.
tmp="$PLAYLIST.tmp"
{
  printf '# shuffled %s  seed=%s  films=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$SEED" "$n"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    printf "file '%s/%s'\n" "$FILMS" "$f"
  done <<< "$order"
} > "$tmp"

listed=$(grep -c "^file '" "$tmp" || true)
uniq=$(grep "^file '" "$tmp" | sort -u | wc -l)
if [ "$listed" -ne "$n" ] || [ "$uniq" -ne "$n" ]; then
  echo "refusing to install the playlist: $listed line(s), $uniq unique, $n film(s)" >&2
  rm -f "$tmp"
  exit 1
fi
mv "$tmp" "$PLAYLIST"

echo "wrote $PLAYLIST: $n film(s), seed $SEED"
echo "first: $(grep "^file '" "$PLAYLIST" | head -1 | sed "s|file '||;s|'$||")"
echo "last:  $(grep "^file '" "$PLAYLIST" | tail -1 | sed "s|file '||;s|'$||")"
echo "restart live-loop.service to play this order."
