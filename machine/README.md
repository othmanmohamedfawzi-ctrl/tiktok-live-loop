# The machine kit: a stream that stays up for days

GitHub Actions cannot do this: a job is killed at six hours, every restart is
a new machine, and GitHub's Actions terms do not allow using runners for a
broadcast. A machine that stays on does the job with no job limit and no
per-run authentication.

## What it does

1. `library.sh` clones the private films repo once with a token, normalises
   every part to one profile (1920x1080 landscape, 30 fps, 2.5 Mbps, AAC stereo), and
   writes `loop.txt`, the play list the streamer reads.
2. `live-loop-stream.sh` pushes `loop.txt` with `-re -stream_loop -1 -c copy`:
   real time, repeats forever, no transcoding, so the CPU sits near idle.
3. systemd keeps it running: `Restart=always`, and the script reconnects with
   the same stream key after any drop and recycles the connection every
   eleven hours.

## Install

```bash
sudo bash install.sh
sudoedit /etc/live-loop/env                  # RTMP_URL + STREAM_KEY
sudo -s 'umask 077; cat > /etc/live-loop/films-token'   # paste the films token
sudo -u liveloop env FILMS_TOKEN_FILE=/etc/live-loop/films-token \
     PRUNE_SOURCE=1 /usr/local/bin/live-loop-library
sudo systemctl start live-loop
journalctl -u live-loop -f
```

Re-run `live-loop-library` whenever the films change; it only encodes parts
that are new or newer than what is already prepared.

## What it needs from the machine

- 2 vCPU, 2 GB RAM is plenty (the push itself is a copy, not an encode).
- Disk: the clone is ~23 GB. The prepared copy is roughly the same size again,
  so plan ~50 GB, or ~25 GB with `PRUNE_SOURCE=1` after the first run.
- One-time cost: encoding 1158 parts. At `veryfast` 1920x1080 a 2-vCPU box
  runs at a few times real time, so budget several hours for the first pass.
- Bandwidth: 2.5 Mbps sustained, about 27 GB a day, 800 GB a month, plus the
  one-time 23 GB download.

## YouTube specifics

- `RTMP_URL=rtmp://a.rtmp.youtube.com/live2`, `STREAM_KEY` from the channel's
  Studio -> Live -> Stream page. The key is persistent, so reconnects reuse it.
- YouTube notes that a stream over 12 hours may not be archived, and allows up
  to 10 concurrent streams per channel. The eleven-hour recycle keeps each
  connection well inside that and gives a clean handover.
