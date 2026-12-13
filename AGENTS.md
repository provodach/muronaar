# Muronaar: agent handoff and working guide

This file records the architecture, operational constraints and decisions behind
this repository. Read it before changing the broadcaster. README.md documents
public installation and configuration; source code remains authoritative.

## Collaboration and scope

- Communicate with the maintainer in Russian; keep public documentation in English.
- Preserve unrelated edits and private configuration. Do not reset whole files to
  Git HEAD: this project has often been developed with several uncommitted changes.
- Prefer simple Bash installers, template replacement and copying. The maintainer
  explicitly removed Python from the installer. Python is fine for test tooling.
- Do not automatically create system accounts or restart production services.
  Prepare reviewable files and installation commands when deployment is requested.
- Do not change OPAM packages, patch OCaml dependencies or suppress FFmpeg warnings
  as a side effect of a script fix. An experimental mm.image alignment patch was
  previously rolled back at the maintainer's request.
- Never commit stream keys, cookies, private config, generated nginx configurations,
  downloaded media or benchmark output. Put temporary artifacts in /tmp or a
  gitignored directory; add ignore rules if new test artifacts remain in the repo.
- No credentials or reusable SSH sessions are stored in this repository. Access
  from a previous device must not be assumed to exist on a new one.

## Repository map

- `script/muronaar.liq`: entry point, inputs, clocks, fitting, watermark, encoder
  probe, HLS output, status writer and optional built-in HTTP origin.
- `script/util/programme.liq`: schedule validation, local-time predicates,
  programme playlists, daily reload and live-preemption handling.
- `script/config.example.liq`: committed configuration reference.
- `script/config.liq`: ignored private configuration; includes stay in `script/`,
  not in `util/`. Copy the example when no private config exists.
- `dist/install.sh`: Bash installer; copies runtime files and renders templates.
- `dist/muronaar.service`: systemd service template.
- `dist/muronaar.tmpfiles.conf`: writable status file recreated at boot.
- `dist/nginx/{rtmp,http,hls}.conf`: separate nginx context-specific templates.
- `assets/logo.png`: project/README logo; do not overwrite with the broadcast logo.
- `assets/stream-logo.png`: broadcast watermark, installed under assets/.
- `test/programme.py`: real Liquidsoap schedule and HLS regression tests.
- `test/install.sh`: installer tests with mocked privileged commands.
- `test/benchmark_presets.py`: encoding benchmark helper; results are hardware
  dependent, not universal preset recommendations.

There is no active `hls_metadata.liq`. That experiment was cancelled. A stale IDE
tab is not evidence that the file should be restored.

## Runtime and dependencies

Target Liquidsoap is **2.4.6** on Ubuntu Server, with FFmpeg libraries exposing
HLS, AAC, libx264 and preferably h264_nvenc. CLI `ffmpeg`, `ffprobe`, GNU `timeout`
and standard Unix utilities are also used. Local development uses an OPAM switch
named `muronaar` where available.

Liquidsoap links FFmpeg libraries; an encoder/decoder appearing in the system
`ffmpeg` CLI does not prove that the service's Liquidsoap build supports it.
The script probes encoding with the **same Liquidsoap executable** before choosing
NVENC or software. Temporary encoder child processes and a timeout wrapper at
startup are expected, not extra persistent broadcaster instances.

Production has used a Ryzen 3 PRO 1300 and GTX 1050 Ti. Multi-resolution software
encoding can miss real-time deadlines on this CPU. `software_threads=2` limits
x264 worker threads, not total process CPU or system load average. Past benchmark
constraints meant about two CPU cores for FFmpeg, with system load kept below
3.5; do not interpret this as a configured hard resource limit.

GTX 1050 Ti can encode H.264 with NVENC but does not hardware-decode AV1. A prior
system FFmpeg 8.0.1 test decoded AV1 1080p50 through libdav1d successfully; that
was not an end-to-end test of the production Liquidsoap build. Recheck actual
hardware, linked codecs and performance before promising AV1 throughput.

## Configuration and paths

See all literals and defaults in `script/config.example.liq`:

- `stream_dir`: library root, containing `bg/` and `programme/`.
- `stream_bgsound`: preferred radio URL, AAC supported; `.mp3` is appended for
  the secondary fallback. Default is the public Provodach radio URL.
- `stream_port=8900`: internal RTMP listener.
- `stream_hls_port=8088`: optional Liquidsoap HTTP origin, inactive in file mode.
- `output_hls_dir="/tmp/muronaar"`: HLS artifacts, ideally on tmpfs.
  `/tmp` is not guaranteed to be tmpfs on every installation; verify the mount.
- `programme_reload_time="04:20"`: daily server-local reload; HH:MM or HH:MM:SS.
- `stream_status_file="/run/muronaar.json"`: pre-created writable JSON status.
- `stream_radio_tag_file="/opt/wavemanager/share/runtime/tags/provodach.tag"`: readable plain-text radio track title.
- `stream_multi=false`: one rendition; true enables **four**, not three.
- `stream_main_size=1080`: single-rendition height, 1080/720/480/240 only.
- `stream_buffer`, `stream_timeout`: input buffering / dead publisher timeout.
- `hls_segment_duration=2.0`, `hls_segments=20`, `hls_segments_overhead=2`.
- Per-rendition bitrates, `video_encoder` (`auto`, `nvenc`, `software`),
  `nvenc_preset`, `software_preset`, `software_threads`.

Installed layout is `/opt/muronaar/{muronaar.liq,config.liq,util/programme.liq,
assets/stream-logo.png}` plus generated nginx templates. Historical deployment
used `service:service`; public installer defaults are `muronaar:service`.
A production library has used `/mnt/storage/srv/video/provodach` with radio
`http://localhost:8000/provodach`. Local sample media has used
`/home/namikiri/tmp/stream`. These are environment-specific, not public defaults.

## Source selection and scheduling

Priority is **RTMP live > programme > background**.

Background plays video only from `stream_dir/bg`, randomized without repetitions
within each round; rescans at the end of each round. Its original audio is
excluded at the source boundary. Sound comes from AAC radio, then MP3, then
silence. Background file playback pauses and radio inputs disconnect while
programmes or live are actually selected, reducing CPU/network work.

Schedule location: `stream_dir/programme/programme.json`. Current schema:

```json
[
  {
    "id": "rytp",
    "air_time": [
      {"time_from": "18:00:00", "time_to": "20:00:00"},
      {"time_from": "22:00:00", "time_to": "23:00:00"}
    ],
    "title": "RYTP",
    "description": "A selection of videos."
  }
]
```

- All five top-level fields are required; id/title/description are strings.
  `air_time` is an array of objects with required string `time_from`/`time_to`.
  **Empty `air_time` disables that programme.**
- Top-level `time_from` and `time_to` were replaced by `air_time`; existing
  schedules need migration. Do not accidentally restore the old schema.
- ID matches a child directory under programme/; only ASCII letters, digits,
  underscore and hyphen are accepted. Active slots require the directory.
- Times are HH:MM:SS in the process/server local timezone, repeated daily.
  Start is inclusive, end exclusive; crossing midnight is supported.
- Equal endpoints and overlapping intervals (including across midnight and
  within the same programme) invalidate the schedule. Adjacent slots are valid.
- Missing/unreadable/empty/malformed schedule, invalid entries, or `[]` means
  background-only playback, at startup **and on daily reload**. Expected JSON
  errors must not keep an obsolete schedule alive.
- Each interval becomes a passive shuffled playlist, using its files' own audio
  and video, round rescans and one prepared request. Start cuts into bg
  immediately; at end, finish the currently playing video before returning to bg.
  Finishing a video can delay a following slot.
- Live always interrupts immediately and pauses automation. On return,
  re-evaluate current time: expired slots must not resume solely because their
  paused file had not reached EOF. Still-active slots may resume.
- Daily reload compares raw file contents, builds/prepares a new graph off the
  output clock and swaps the source ref. A changed schedule takes effect when
  prepared, even if a programme is playing. Startup already reads the file.
- `source.dynamic` intentionally has no `init` callback retaining the initial
  graph; avoid keeping old playlists alive across reloads.

## Video, clocks and known pitfalls

All active outputs share a decoded programme, timestamps and GOP cadence.
Frame rate is 30 fps, audio 48 kHz stereo; frame duration 0.1 s batches three
video frames per engine tick. RTMP and radio reads use separate clocks and
bounded buffers so stalled network reads do not block HLS. Network start/stop,
file writes, ffprobe and schedule rebuilding must stay off synchronous output
callbacks. Such callbacks should only update/read lightweight refs.

Videos preserve display aspect ratio and fit the output with letterboxing.
Liquidsoap 2.4.6 canvas decoding ignores non-square pixel SAR in some cases:
`file_geometry` probes width/height/SAR during request preparation and
`fit_file_video` applies metadata-derived geometry. Do not replace this with a
fixed 720x576 canvas or stretch every source. Flatten viewport/render before
scaling; prefer cached `video.resize` over per-frame `video.scale` for dynamic
file geometry. Past regressions produced green/corrupt frames and scaler spam;
check decoded frames and actual playback, not just stream resolution.

The common output includes the watermark for bg, programme and live: 96 px size,
10 px top/right margin at 1080p, opacity 0.8, proportionally scaled at other
heights. Request the PNG once; do not create an image decoder per video frame.
Some libswscale alignment warnings can still occur; do not patch installed
OCaml/mm packages without a separately agreed task.

## HLS and HTTP

- Video H.264 NVENC or libx264, audio AAC 128 kbit/s stereo, yuv420p.
- Dimensions: 1920x1080, 1280x720, 854x480, 426x240.
- Single mode always publishes `stream.m3u8`, irrespective of height.
- Multi mode publishes `stream.m3u8`, `stream-720.m3u8`, `stream-480.m3u8`,
  `stream-240.m3u8`; `master.m3u8` advertises the active renditions.
- FFmpeg's HLS muxer owns media playlists and fragmented MP4 segments, with
  delete_segments, temp_file, independent_segments and omit_endlist.
- Do not switch back to Liquidsoap's MP4 HLS splitter without regression tests:
  it previously included audio samples in init files and broke late joins in VLC.
- Session-specific init/segment names and epoch-based sequences prevent stale
  artifacts from being reused after restarts. GOP boundaries align across outputs.
- Startup creates output_hls_dir and deletes only recognized Muronaar artifacts;
  never recursively clear unrelated directory contents. One instance owns a dir.
- Active architecture: filesystem HLS, nginx serves `/vod/` **statically**, no
  reverse proxy/cache. Optional built-in Liquidsoap HTTP serving remains in code
  but its entry-point call is commented. Do not enable both output paths at once.
- nginx allowlists artifact names; update it if naming/renditions change.
- HLS title/description playlist rewriting was explicitly rejected. Do not add a
  custom media-playlist writer to implement metadata. FFmpeg owns these files;
  the one-time static master playlist is an existing separate feature.

## Status, nginx and installation

Native Liquidsoap JSON writes `state`, `title`, `description` and `media` on
change from an off-clock poll. `state` is bg/programme/live. For bg, title is
`Радио «Проводач»` and media is trimmed text from stream_radio_tag_file, reread
every 250 ms; unreadable/missing tags yield empty media and recover automatically.
For live, title is `прямое вещание`, media/description are empty. For programme,
title/description come from schedule metadata and media is the playing basename
including extension. This replaces the former current_video field. Metadata is
observed **after final source selection**, not on prefetched requests. Status is
written in-place because the service cannot rename into /run; readers should
retry a partial JSON read. Last status alone does not establish service health.

Use `/run`, not legacy `/var/run`, in new defaults. tmpfiles pre-creates the status
file with service ownership and 0644. The installer migrates only the old default
path, preserving custom paths. nginx exact `/vod/status.json` aliases this file,
uses application/json and no-store, and takes priority over the HLS allowlist.

nginx RTMP listens on 1935, application `inlive`. OBS uses
`rtmp://HOST/inlive` and its configured stream key. `on_publish` checks app and
key through an HTTP callback on localhost:18935. nginx pushes to
`rtmp://127.0.0.1:8900/live/muronaar`; the internal name is **not a secret**.
Retain external OBS authentication; no shared key is needed internally.
RTMP relay does not use HTTP proxy buffering directives. Templates belong in
separate contexts: rtmp.conf at main level, http.conf inside http {}, hls.conf
inside the public HTTP/HTTPS server {}. Preserve other radio/vhost locations.

Installer flags: `--key`, `--user`, `--group`, `--dir`, `--hls-dir`,
`--liquidsoap`. Accounts must already exist. Existing installed config takes
precedence over local private config, then example; values are preserved except
output_hls_dir is set from --hls-dir. Missing schedule/status settings are added.
It installs systemd/tmpfiles and renders private nginx files, but does not edit
active nginx or start/restart services. Do not claim otherwise in instructions.

## Validation and deployment checklist

Run relevant checks, with a Liquidsoap 2.4.6 environment:

```bash
bash -n dist/install.sh
bash test/install.sh
opam exec --switch=muronaar -- liquidsoap --check script/muronaar.liq
opam exec --switch=muronaar -- python3 test/programme.py
opam exec --switch=muronaar -- python3 test/programme.py --integration
opam exec --switch=muronaar -- python3 test/programme.py --runtime
opam exec --switch=muronaar -- python3 test/programme.py --fallback
git diff --check
```

`--integration` checks immediate start, shuffled tracks, final EOF, radio
stop/reconnect and decoded HLS audio/video. `--runtime` checks live preemption,
daily reload and schedule re-evaluation. `--fallback` checks malformed/empty
schedules and invalid reload. Tests use synthetic media and local sockets;
a sandbox prohibiting socket creation requires an appropriate execution context,
not a code workaround. Artifacts live under /tmp, removed on success and retained
on failure. Use isolated output dirs, status paths and ports; never let a test's
startup cleanup touch production HLS. Do not stop production radio to benchmark.

Latest change (2026-12-13): `air_time` array schema implemented in util/programme,
README and tests; validation, Liquidsoap --check and HLS integration passed.
Existing external programme.json files were not automatically migrated.

Before deploying, inspect actual service ExecStart, account, installed config and
nginx context. Past production Liquidsoap lived in a service user's OPAM switch;
`/usr/bin/liquidsoap` may not be the same binary and its libraries may differ.
Stage files in a private /tmp directory for the maintainer when privileged access
is unavailable. Reusing an old SSH control socket path does not restore access.

## Local-only media acquisition tooling

A helper `/home/namikiri/download-adeqrytp.sh` was created outside this repo; it
will not travel with a Git commit. It uses user-local nightly yt-dlp, explicit
Node.js runtime, `--channel @HANDLE` (or full YouTube @ URL), optional `--cookies`,
best available video/audio losslessly merged to MKV, an archive and progress.
Destination was `/home/namikiri/tmp/stream/programme/rytp/`. Names use title only,
with `--replace-in-metadata title '[^\w .-]' '_'` to preserve Unicode letters,
numbers, spaces, dots, hyphens and underscores while replacing other symbols.
Cookies live outside Git and must never be copied into this repository.
YouTube cookies can rotate; follow current upstream YouTube export instructions,
not merely a generic browser-cookie export recipe. Do not promise cookies alone
will solve every anti-bot error. Whole-channel downloads require explicit intent.
A one-time cleanup removed files over 1 GB; the helper does not enforce that limit.
