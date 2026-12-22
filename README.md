# TikTok LIVE loop on GitHub Actions

Push a folder of finished videos to a TikTok LIVE as one continuous loop, with no server,
no VPS and no card. GitHub Actions runs the encoder for free on a public repository.

## How it works

1. A workflow job starts (on a schedule, or when you press **Run workflow**).
2. It downloads the clips listed in `videos.txt`, re-encodes each one to the same profile
   (1080x1920, 30 fps, H.264 + AAC) and joins them into a single `work/loop.mp4`.
3. `ffmpeg` pushes that file to TikTok's RTMP ingest with `-re` (real time pacing) and
   `-stream_loop -1` (repeat forever), copying the video without re-encoding, so the runner's
   CPU stays near zero for the whole push.
4. About 5.5 hours in, the push stops cleanly (GitHub kills a job at 6 hours) and the workflow
   **queues the next run**. That run reconnects to the same live with the same stream key, so
   the broadcast keeps going without you touching anything.
5. A schedule every 6 hours acts as a safety net: if a chain breaks, the next scheduled run
   picks it up.

## Why you still have to start the LIVE yourself

TikTok's own help page says: *"Every new LIVE broadcast will need a new server URL and stream
key."* (webcast.tiktokv.com/falcon/webcast_mt/page/obs_intro). The key is issued per broadcast:
you press Go LIVE on the app, and only then does TikTok show the server URL and key. A reconnect
with the same key works while that live is still open; a new live needs a new pair. TikTok does
not publish how long it keeps a live open after the push stops, so the gap between chained runs
is the one thing only a real run can answer.

## What it cannot do

It cannot **start** a TikTok LIVE. TikTok's own help page says: *"Every new LIVE broadcast will
need a new server URL and stream key."* So a new broadcast always starts with you, on TikTok.
The rig only keeps an existing live alive.

## What you need first

- **LIVE access with a stream key.** TikTok hands out RTMP keys only to accounts that qualify
  (account age, followers, previous LIVE time; the exact rules are in TikTok's LIVE Studio help
  centre). If the stream-key option does not appear on the account, this repo has nothing to
  push to yet.
- **Videos on a plain https link.** A public Cloudflare R2 bucket, S3, Bunny or any direct
  download URL. Do not commit videos to this repository.
- **Two repository secrets** (below). Never put them in a file here.

## Setup, once

1. Push these files to a public repository.
2. **Settings → Secrets and variables → Actions → New repository secret**, twice:
   - `TIKTOK_RTMP_URL` — the server URL TikTok shows, for example
     `rtmp://push-rtmp-l1-va01.tiktokcdn.com/live` (no trailing slash needed)
   - `TIKTOK_STREAM_KEY` — the stream key that goes with it
3. Put one video URL per line in `videos.txt`.
4. **Actions → test-push → Run workflow.** Ten minutes, no TikTok involved: it pushes to a
   throwaway receiver inside the runner and checks the stream ran in real time.
5. On TikTok, start the LIVE and copy the server URL + key into the secrets from step 2.
6. **Actions → tiktok-live-loop → Run workflow.**

## What you do at each restart

The chain keeps one live running for about two days (8 runs of ~5.5 hours). You only step in
when the live itself is over: TikTok ended it, you ended it, or a run failed.

1. On TikTok: start a new LIVE.
2. Copy the new **server URL** and **stream key**.
3. On GitHub: **Settings → Secrets → Actions**, update `TIKTOK_RTMP_URL` and
   `TIKTOK_STREAM_KEY`.
4. **Actions → tiktok-live-loop → Run workflow.**

That is the whole ritual: new live, two secrets, one button. Two minutes, about twice a day at
most, and only when a live actually ended.

To stop the stream now: **Actions → the running job → Cancel workflow**. The push ends within a
second and no new run is queued.

## How it behaves when things go wrong

| Situation | What the rig does |
| --- | --- |
| Network hiccup, TikTok drops the connection | Reconnects with the same stream key 3 seconds later, same live |
| Push fails instantly (bad key, closed live, wrong URL) | Backs off 10s → 60s, gives up after 40 attempts, and does **not** queue a follow-on run |
| A run fails | The 6-hourly schedule starts the next one |
| You cancel a run | The stream stops, nothing is queued |

Logs are in the **Actions** tab. The stream key is masked by the runner and also scrubbed by the
scripts, so it never appears in a log.

## Settings you might want to change

In `.github/workflows/live-loop.yml`, under `env:`:

- `TARGET_W` / `TARGET_H` — output size, default `1080` / `1920` (vertical)
- `TARGET_FPS` — default `30`
- `TARGET_VBITRATE` — default `2500k`; TikTok recommends around 1.8 Mbps

The push length is capped at 5h30m inside a 6-hour job limit. `hours` (workflow input) can lower
it, not raise it past the cap.

## Limits worth knowing

- **6 hours per job**, hard limit from GitHub. The rig works around it by chaining runs.
- **Scheduled workflows are disabled after 60 days without repository activity.** If the rig is
  going to sit idle for months, press Run workflow or make a commit every couple of months.
- **Free, on public repositories**, with standard GitHub-hosted runners.
- Scheduled runs can start a few minutes late when GitHub is busy. The chain, not the schedule,
  is what keeps the stream continuous.

## Files

```
.github/workflows/live-loop.yml   the stream: schedule, chaining, secrets check
.github/workflows/test-push.yml   ten-minute test against a local receiver
scripts/prepare.sh                download + normalise + join the clips into work/loop.mp4
scripts/stream.sh                 push the loop with -re until the deadline, reconnect on drops
videos.txt                        one video URL per line
```

## بالعربي باختصار

- المستودع بياخد روابط الفيديوهات من `videos.txt`، ينزّلها، يظبطها كلها على نفس المقاس
  (1080×1920، 30 إطار)، يلزقها في فيلم واحد، ويبعته لتيك توك على التكرار بسرعة حقيقية.
- مفتاح البث والرابط بيتحطوا في **Secrets** على جيت هاب، مش في الملفات، ومش بيظهروا في اللوج.
- جيت هاب بيقطع أي تشغيل بعد ٦ ساعات، فالشغل بيقف قبلها ويشغّل اللي بعده لوحده، والبث بيكمل
  بنفس المفتاح.
- **جيت هاب مش بيفتح لايف جديد.** لما اللايف يقف خالص: تفتح لايف جديد من تيك توك، تاخد الرابط
  والمفتاح الجديد، تحدّثهم في الإعدادات، وتدوس Run workflow.

## Films from a private repo (optional)

If the films live in a private GitHub repo instead of public URLs, the rig can
read them straight from there. Set:

| Kind | Name | Example |
| --- | --- | --- |
| Variable | `FILMS_REPO` | `othmanmohamedfawzi-ctrl/films` |
| Secret | `FILMS_TOKEN` | a fine-grained token with **Contents: read** on that repo |
| Variable | `FILMS_PLAYLIST` | `playlist.txt` (the default) |
| Variable | `FILMS_REF` | `main` (the default) |

`playlist.txt` inside that repo is the play order: one file path per line,
blank lines and `#` comments ignored. The order of the lines is the order the
clips play, and the loop restarts at the top. Changing a line, or reordering
them, rebuilds the loop on the next run; nothing else needs touching.

The token is sent in an `Authorization` header, never in a URL, and it is
masked in the logs. With `FILMS_REPO` set, `videos.txt` is ignored.

## The schedule was removed on purpose

`live-loop.yml` used to fire every six hours. It is now manual only, so a
stream can never begin without someone starting it. The `chain` input also
defaults to `0`, so a run ends when its hours are up instead of queueing
another.

## The machine kit

`machine/` holds everything for a persistent host that runs the stream 24/7
instead of a six-hour job: `bootstrap.sh` (one-shot setup for a fresh Ubuntu
box), `library.sh` (pull the films, prepare the play list), `live-loop-stream.sh`
(push it forever), `live-loop.service` and a README with the numbers.

    curl -fsSL https://raw.githubusercontent.com/othmanmohamedfawzi-ctrl/tiktok-live-loop/main/machine/bootstrap.sh | sudo bash
