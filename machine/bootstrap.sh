#!/usr/bin/env bash
# One-shot setup for a fresh Ubuntu box (22.04 or 24.04), run as root:
#
#   curl -fsSL https://raw.githubusercontent.com/othmanmohamedfawzi-ctrl/tiktok-live-loop/main/machine/bootstrap.sh | sudo bash
#
# Installs ffmpeg, creates the service user and directories, drops the three
# scripts in place and enables the unit. It starts nothing: the stream only
# begins after the films token and the stream key are in place and someone
# runs "systemctl start live-loop".
set -euo pipefail

# Pinned to a commit so the bytes cannot change between the URL you were given
# and the moment you run it: pass SHA=<commit> on the command line.
PIN="${SHA:-main}"
RAW="https://raw.githubusercontent.com/othmanmohamedfawzi-ctrl/tiktok-live-loop/$PIN/machine"

[ "$(id -u)" -eq 0 ] || { echo "run as root: pipe into sudo bash"; exit 1; }

say() { printf '\n== %s\n' "$*"; }

say "packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ffmpeg curl ca-certificates
ffmpeg -version | head -1

say "swap, if the box has none"
if ! swapon --show 2>/dev/null | grep -q .; then
  if [ ! -f /swapfile ]; then
    fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
  fi
  swapon /swapfile 2>/dev/null || true
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  echo "swapfile added: $(swapon --show=size --noheadings | tr -d ' ')"
else
  echo "swap already present: $(swapon --show=size --noheadings | tr -d ' ')"
fi

say "user and directories"
getent group liveloop >/dev/null || groupadd --system liveloop
id -u liveloop >/dev/null 2>&1 || useradd --system --gid liveloop --home /srv/films --shell /usr/sbin/nologin liveloop
install -d -o liveloop -g liveloop /srv/films
# The service user has to read its own token, so the directory is root:liveloop
# 0750 and the token file is root:liveloop 0640. The env file stays root-only.
install -d -m 0750 -o root -g liveloop /etc/live-loop

say "scripts"
for f in library.sh live-loop-stream.sh live-loop.service preflight.sh films.sh shuffle.sh; do
  curl -fsSL "$RAW/$f" -o "/tmp/$f"
done
install -m 0755 /tmp/library.sh /usr/local/bin/live-loop-library
install -m 0755 /tmp/live-loop-stream.sh /usr/local/bin/live-loop-stream
install -m 0644 /tmp/live-loop.service /etc/systemd/system/live-loop.service
install -m 0755 /tmp/preflight.sh /usr/local/bin/live-loop-preflight
install -m 0755 /tmp/films.sh /usr/local/bin/live-loop-films
install -m 0755 /tmp/shuffle.sh /usr/local/bin/live-loop-shuffle
rm -f /tmp/library.sh /tmp/live-loop-stream.sh /tmp/live-loop.service /tmp/preflight.sh /tmp/films.sh /tmp/shuffle.sh

say "configuration"
if [ ! -s /etc/live-loop/env ]; then
  cat > /etc/live-loop/env <<'ENV'
# YouTube ingest:
RTMP_URL=rtmp://a.rtmp.youtube.com/live2
# Paste the stream key here. This file is root-only, 0600.
STREAM_KEY=
LIST=/srv/films/loop.txt
RECYCLE_SEC=39600
ENV
  chmod 0600 /etc/live-loop/env
fi
[ -s /etc/live-loop/films-token ] || { install -m 0640 -o root -g liveloop /dev/null /etc/live-loop/films-token; }
chown root:liveloop /etc/live-loop/films-token 2>/dev/null || true
chmod 0640 /etc/live-loop/films-token 2>/dev/null || true

systemctl daemon-reload
systemctl enable live-loop.service >/dev/null

say "self test: the exact assembly path, two seconds of video"
tmp=$(mktemp -d)
ffmpeg -nostdin -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=1920x1080:rate=30" -f lavfi -i "sine=frequency=440:sample_rate=44100" \
  -t 2 -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac -ar 44100 -ac 2 "$tmp/t.mp4"
ffmpeg -nostdin -hide_banner -loglevel error -y -i "$tmp/t.mp4" -map 0:v:0 -c copy -f h264 "$tmp/t.h264"
ffmpeg -nostdin -hide_banner -loglevel error -y -i "$tmp/t.mp4" -map 0:a:0 -c copy -f adts "$tmp/t.aac"
ffmpeg -nostdin -hide_banner -loglevel error -y -r 30 -f h264 -i "$tmp/t.h264" -f aac -i "$tmp/t.aac" \
  -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart "$tmp/out.mp4"
got=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$tmp/out.mp4")
res=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 "$tmp/out.mp4")
rm -rf "$tmp"
if ! awk -v g="$got" 'BEGIN{exit !(g+0 >= 1.6 && g+0 <= 2.4)}'; then
  echo "SELF TEST FAILED: remuxed 2s came out as ${got}s"
  exit 1
fi
echo "self test OK: ${res} ${got}s through the same extract/remux path the build uses"

say "disk check"
/usr/local/bin/live-loop-preflight || echo "NOTE: the disk check did not pass; do not run the build until it does."

say "installed. the service is ENABLED but NOT STARTED - nothing can stream"
cat <<'NEXT'
The unit is enabled so it comes back after a reboot once it has been started
once, and it is not started now: a half-built library can never go live on its
own. The stream begins only when someone runs "systemctl start live-loop".

Next, three steps:

1. films token (paste it, then press Enter twice):
     sudo -s 'cat > /etc/live-loop/films-token; chown root:liveloop /etc/live-loop/films-token; chmod 0640 /etc/live-loop/films-token'

2. check the library plan - prints how many parts copy and how many encode,
   plus the total size, without changing anything:
     sudo -u liveloop env FILMS_TOKEN_FILE=/etc/live-loop/films-token \
       PLAN_ONLY=1 /usr/local/bin/live-loop-library

3. build it for real (this is the download and any encoding):
     sudo -u liveloop env FILMS_TOKEN_FILE=/etc/live-loop/films-token \
       PRUNE_CONVERTED=1 /usr/local/bin/live-loop-library

Per-film route (one MP4 per film, so the order can be shuffled): build the
films instead of one loop.mp4, then shuffle and start:
     sudo -u liveloop env FILMS_TOKEN_FILE=/etc/live-loop/films-token \
       /usr/local/bin/live-loop-films
     sudo /usr/local/bin/live-loop-shuffle          # new random order
     sudo systemctl start live-loop

Then put the stream key in /etc/live-loop/env and start:
     sudo systemctl start live-loop
     journalctl -u live-loop -f
NEXT
