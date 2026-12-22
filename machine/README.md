# The machine kit: a stream that stays up for days

GitHub Actions cannot do this: a job is killed at six hours, every restart is
a new machine, and GitHub's Actions terms do not allow using runners for a
broadcast. A machine that stays on does the job with no job limit and no
per-run authentication.

## What it does

1. `films.sh` reads `play-order.txt` from the rig repo, downloads each part from
   its release asset with the token in an HTTP header, and builds one MP4 per
   film, ready to be played in any order. (`library.sh` is the older route: the
   same download, but it assembles a single `loop.mp4` and the order is then
   fixed.) Nothing is cloned: the private repo tree holds no media, only
   releases.
2. `live-loop-stream.sh` pushes the playlist (or `loop.mp4`) with
   `-re -stream_loop -1 -c copy`: real time, repeats forever, no transcoding, so
   the CPU sits near idle.
3. systemd keeps it running: `Restart=always`, and the script reconnects with
   the same stream key after any drop and recycles the connection every
   eleven hours.

## Per-film library and a shuffled play order

A new order can only cost a text file if the media is already cut per film. The
catch is that joining whole MP4s with the concat demuxer holds for about a tenth
of a second at every film boundary: a film's container duration is its audio
length, about 0.16 s longer than its video, and the demuxer offsets the next
film by the container duration.

Measured on this machine at 1080p30, two films built from the same parts:

| build | max video frame interval at the boundary | audio |
| --- | --- | --- |
| plain film MP4s joined | 0.1264 s (inside a film: 0.0333 s, one frame) | 0.0232 s |
| films with the audio trimmed to the video (`-shortest`) | 0.0333 s | 0.0257 s |
| the same playlist through the concat demuxer to FLV, as the streamer does it | 0.0340 s | 0.0260 s |

So `films.sh` muxes each film and then trims its audio to its video length, and
a playlist of films is gapless. It writes:

- `/srv/films/films/NNN-slug.mp4` - one per film
- `/srv/films/films.tsv` - number, slug, video duration, container duration, bytes, parts
- `/srv/films/playlist.txt` - the concat list the streamer reads, written only
  once every film exists

It refuses rather than shipping a short library: film count against
`EXPECTED_FILMS` (77), part count against `EXPECTED_PARTS` (1168), every part
resolved to an asset id before a byte is downloaded, each film against the
length the play order declares, and the first video frame of each film must be
a keyframe (a shuffled order would otherwise start on a damaged frame).

The total is checked video against video: the films' video length against the
parts' video length, which is what a dropped part would show up in. It is never
checked against the parts' container length, because a part's container length
is its audio length - about one AAC frame (23 ms) longer than its video - and
1168 of those frames are 26 s. The single-file `loop.mp4` carries all of them in
its audio track, which is why the built loop reads 43317.662 s against the
parts' 43291.5 s: the picture is complete, the audio is one frame per part
ahead. Per film, the trim drops them at every film boundary, so the drift is
bounded by one film instead of one pass. `LIBRARY_SEC` (default 0, off) adds an
optional reference length on top; `MIN_RUNTIME_SEC=43200` is the twelve-hour
floor.

Shuffle (rewrites `playlist.txt` only, starts nothing):

```bash
sudo /usr/local/bin/live-loop-shuffle              # fresh random order
sudo /usr/local/bin/live-loop-shuffle --seed 42    # the same order every time
sudo systemctl restart live-loop                   # play it
```

Disk: the 77 films are 23.65 GB, about what `loop.mp4` was, so the steady state
fits a 40 GB disk with roughly 11 GB free. The changeover does not: `loop.mp4`
and the films cannot sit there together. `films.sh` therefore stops cleanly when
free space runs low and picks up at the next unfinished film on the next run,
which gives the two-phase changeover - build what fits while the stream runs,
then stop, delete `loop.mp4`, and run it again.

## The library, measured

- 77 films in 1168 parts, 23.65 GB in the repo, 12:01:31 of seamless film once
  assembled. One pass clears the twelve-hour floor by 91 seconds, which is why
  the build refuses to run on a different part count.
- At 2.5 Mbps video + 128 kbps audio that pass is 1.18 GB per hour, so a pass
  is about 14 GB of stream, and the disk holds the 23.45 GB library, not the
  stream.
- Build peak with `PRUNE_CONVERTED=1`: the library plus one part in flight,
  about 24.7 GB. The preflight states 27.65 GB (23.65 + 4 GB margin). Without
  pruning the source and the streams coexist and it would be two copies, which
  is why the build refuses without pruning.
- Build time: the download dominates, and it was latency-bound rather than
  bandwidth-bound - about 6 s per part sequentially is nearly two hours. Parts
  are now fetched with a pool of 6 concurrent curls (`MAX_PARALLEL`, default 6)
  while keeping the order and the NNNNN.mp4 naming, so the stage lands wherever
  is higher: 1168 x 6 s / 6 (about 20 minutes) or the line rate (23.65 GB at
  8.7 MB/s is 46 minutes). Extraction and mux stay sequential. Extraction is one
  read plus one write of the library plus 2316 short ffmpeg runs, about 10-15
  minutes; the single mux is another read and write, 3-5 minutes. Expect 25-40
  minutes on a 2 vCPU box with NVMe.

## Resume

A part whose `.h264`/`.aac` pair already exists in `es/` is never downloaded
again, and any source file left beside it is deleted, so a restart neither
re-fetches nor doubles the library on disk. Lengths are kept in
`durations.tsv`, so a resumed run still checks the finished loop against every
part. `MIN_RUNTIME_SEC` adds an optional hard floor (43200 = twelve hours).

## The build refuses rather than shipping a short loop

- A part count other than `EXPECTED_PARTS` (default 1168) aborts the build.
- A missing, empty or unreadable part aborts it, naming the part.
- A part whose video or audio stream fails to extract aborts it, naming the part.
- After the mux, the built duration is compared with the sum the parts contain;
  a shortfall over two seconds aborts with the missing seconds printed.

## Install (pinned)

```bash
curl -fsSL https://raw.githubusercontent.com/othmanmohamedfawzi-ctrl/tiktok-live-loop/<COMMIT>/machine/bootstrap.sh | sudo SHA=<COMMIT> bash
```

`SHA=<COMMIT>` is not decoration: bootstrap fetches the other scripts at that
same commit, so every byte comes from one frozen tree. The unit is enabled but
not started - nothing streams until someone runs `systemctl start live-loop`.

## Install (from a copy of this directory)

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
