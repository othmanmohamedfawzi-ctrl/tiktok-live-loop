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

say "user and directories"
id -u liveloop >/dev/null 2>&1 || useradd --system --home /srv/films --shell /usr/sbin/nologin liveloop
install -d -o liveloop -g liveloop /srv/films
install -d -m 0750 /etc/live-loop

say "scripts"
for f in library.sh live-loop-stream.sh live-loop.service preflight.sh; do
  curl -fsSL "$RAW/$f" -o "/tmp/$f"
done
install -m 0755 /tmp/library.sh /usr/local/bin/live-loop-library
install -m 0755 /tmp/live-loop-stream.sh /usr/local/bin/live-loop-stream
install -m 0644 /tmp/live-loop.service /etc/systemd/system/live-loop.service
install -m 0755 /tmp/preflight.sh /usr/local/bin/live-loop-preflight
rm -f /tmp/library.sh /tmp/live-loop-stream.sh /tmp/live-loop.service /tmp/preflight.sh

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
[ -s /etc/live-loop/films-token ] || { umask 077; : > /etc/live-loop/films-token; chmod 0600 /etc/live-loop/films-token; }

systemctl daemon-reload
systemctl enable live-loop.service >/dev/null

say "disk check"
/usr/local/bin/live-loop-preflight || echo "NOTE: the disk check did not pass; do not run the build until it does."

say "installed. the service is ENABLED but NOT STARTED - nothing can stream"
cat <<'NEXT'
The unit is enabled so it comes back after a reboot once it has been started
once, and it is not started now: a half-built library can never go live on its
own. The stream begins only when someone runs "systemctl start live-loop".

Next, three steps:

1. films token (paste it, then press Enter twice):
     sudo -s 'umask 077; cat > /etc/live-loop/films-token'

2. check the library plan - prints how many parts copy and how many encode,
   plus the total size, without changing anything:
     sudo -u liveloop env FILMS_TOKEN_FILE=/etc/live-loop/films-token \
       PLAN_ONLY=1 /usr/local/bin/live-loop-library

3. build it for real (this is the download and any encoding):
     sudo -u liveloop env FILMS_TOKEN_FILE=/etc/live-loop/films-token \
       PRUNE_CONVERTED=1 /usr/local/bin/live-loop-library

Then put the stream key in /etc/live-loop/env and start:
     sudo systemctl start live-loop
     journalctl -u live-loop -f
NEXT
