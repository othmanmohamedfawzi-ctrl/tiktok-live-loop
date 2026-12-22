#!/usr/bin/env bash
# One-time setup on the machine that will hold the stream.
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root (sudo bash install.sh)"; exit 1; }

command -v ffmpeg >/dev/null || { apt-get update -qq && apt-get install -y -qq ffmpeg git curl ca-certificates; }

id -u liveloop >/dev/null 2>&1 || useradd --system --home /srv/films --shell /usr/sbin/nologin liveloop
install -d -o liveloop -g liveloop /srv/films
install -d -m 0750 /etc/live-loop

install -m 0755 "$(dirname "$0")/library.sh" /usr/local/bin/live-loop-library
install -m 0755 "$(dirname "$0")/live-loop-stream.sh" /usr/local/bin/live-loop-stream
install -m 0755 "$(dirname "$0")/films.sh" /usr/local/bin/live-loop-films
install -m 0755 "$(dirname "$0")/shuffle.sh" /usr/local/bin/live-loop-shuffle
install -m 0644 "$(dirname "$0")/live-loop.service" /etc/systemd/system/live-loop.service

if [ ! -s /etc/live-loop/env ]; then
  cat > /etc/live-loop/env <<'ENV'
# YouTube: RTMP_URL=rtmp://a.rtmp.youtube.com/live2
RTMP_URL=
# Paste the stream key here (chmod 600, root only).
STREAM_KEY=
LIST=/srv/films/loop.txt
RECYCLE_SEC=39600
ENV
  chmod 0600 /etc/live-loop/env
  echo "wrote /etc/live-loop/env - fill in RTMP_URL and STREAM_KEY"
fi
[ -s /etc/live-loop/films-token ] || { umask 077; : > /etc/live-loop/films-token; echo "put the films token in /etc/live-loop/films-token"; }

systemctl daemon-reload
systemctl enable live-loop.service >/dev/null
echo "installed. next:"
echo "  1. put the films token in /etc/live-loop/films-token"
echo "  2. sudo -u liveloop FILMS_TOKEN_FILE=/etc/live-loop/films-token /usr/local/bin/live-loop-films"
echo "     (or live-loop-library for the single loop.mp4 route)"
echo "  3. fill RTMP_URL and STREAM_KEY in /etc/live-loop/env"
echo "  4. systemctl start live-loop"
