<p align="center">
  <img src="assets/logo.png" alt="Muronaar logo" width="100">
</p>

<h1 align="center">Muronaar</h1>

<blockquote>
  <p align="center"><em>Muronaar · n. · “perception” — from Ancient Rekrevian language</em></p>
</blockquote>

Muronaar is a continuous video broadcast service built with Liquidsoap 2.4.6.
It loops videos from a directory, discards their original audio and adds an
Internet radio soundtrack. When an OBS publisher connects through nginx RTMP,
its video **and audio** replace the background. Disconnecting returns to the
scheduled programme or background without restarting the HLS outputs. Daily
programmes play shuffled video playlists with their original audio.

One decoded program feeds either one H.264 encoder (1080p by default) or four
encoders: 1080p, 720p, 480p and 240p at 30 fps,
with AAC 128 kbit/s stereo audio. Video is fitted proportionally with letterboxing. Background files with
non-square pixels are fitted using their display aspect ratio (SAR included).
NVENC is preferred; if unavailable, `auto` falls back to CPU encoding with libx264.
A startup probe checks the selected encoding sessions using the same
Liquidsoap executable and FFmpeg libraries as the service.

```text
bg/ videos + radio ────┐
scheduled programmes ─┤
                       ├─ Liquidsoap ─ HLS files ─ nginx static ─ viewers
OBS ─ nginx RTMP/auth ─┘
```

## Repository layout

```text
assets/
  logo.png               README logo
  stream-logo.png        Broadcast overlay
script/
  muronaar.liq           Broadcast, encoder detection and HLS files
  util/
    programme.liq        Daily schedule validation and programme playlists
  config.example.liq     Public example configuration
  config.liq             Your private settings (ignored by git)
dist/
  install.sh             Installer for /opt/muronaar and systemd
  muronaar.service       systemd unit template
  muronaar.tmpfiles.conf Writable status file recreated on boot
  nginx/                 Key-free nginx templates for RTMP, auth and static HLS
test/
  benchmark_presets.py   Optional CPU/quality benchmark
  install.sh             Installer smoke test (temporary files only)
  programme.py           Schedule validation and optional local HLS integration test
```

## Requirements

Use Linux with systemd, Bash, sed, coreutils (`timeout`), Liquidsoap 2.4.6
with FFmpeg support, nginx and the nginx RTMP module. FFmpeg CLI (including
`ffprobe`) is required to probe background video geometry; Liquidsoap encodes
with its own linked FFmpeg libraries.
For H.264, that build must provide `h264_nvenc` or `libx264`; AAC encoding is also required.

On Ubuntu, install the available nginx packages with:

```bash
sudo apt-get install ffmpeg nginx libnginx-mod-rtmp
```

Install a Liquidsoap 2.4.6 build with the required codecs separately. An encoder
listed by the standalone `ffmpeg` command does not guarantee it exists in Liquidsoap.
A 96×96 logo at `assets/stream-logo.png` overlays both background and live video
at 80% opacity, 10 pixels from the top/right edges at 1080p. Its size and margin
scale with the program resolution. The installer copies it to
`--dir/assets/stream-logo.png`; `assets/logo.png` is the README logo.

NVIDIA encoding also requires a compatible GPU and working driver. Ensure the
service identity has access to the executable, its libraries and GPU devices.

## Installation

Run from a checkout. Enter your OBS key interactively, then pass it to the installer:

```bash
read -rsp 'OBS stream key: ' OBS_STREAM_KEY
printf '\n'
sudo ./dist/install.sh --key "$OBS_STREAM_KEY"
unset OBS_STREAM_KEY
```

The default identity is **`muronaar:service`**. Both the user and group must
already exist. The installer does not create accounts.

For an existing `service:service` account, use this instead of the default invocation:

```bash
read -rsp 'OBS stream key: ' OBS_STREAM_KEY
printf '\n'
sudo ./dist/install.sh --user service --group service \
  --dir /opt/muronaar --hls-dir /tmp/muronaar --key "$OBS_STREAM_KEY"
unset OBS_STREAM_KEY
```

| Option | Default | Purpose |
| --- | --- | --- |
| `--user NAME` | `muronaar` | Existing service user |
| `--group NAME` | `service` | Existing service group |
| `--dir PATH` | `/opt/muronaar` | Installation directory; created and owned by the selected user/group |
| `--hls-dir PATH` | `/tmp/muronaar` | HLS working directory; created and owned by the same user/group |
| `--key KEY` | Required | OBS key, 1–256 characters from `A-Z a-z 0-9 . _ -` |
| `--liquidsoap PATH` | `liquidsoap` in PATH | Liquidsoap executable, including a custom OPAM build |
| `--help` | — | Show usage |

Paths must be absolute and contain no spaces or special characters.
The Bash installer copies files and substitutes nginx/systemd templates. It
installs `muronaar.liq`, `util/programme.liq`, `config.liq` and `nginx/` into `--dir`, and the generated
unit into `/etc/systemd/system/muronaar.service`. Internal ports come from the
selected config; nginx's public RTMP/auth ports remain 1935/18935.

Configuration is selected in this order:

1. Existing `--dir/config.liq` (updates).
2. Your local `script/config.liq`, if present.
3. `script/config.example.liq`, copied as the installed `config.liq`.

All existing settings are preserved **except `output_hls_dir`**, which is always
set to `--hls-dir`. Missing `programme_reload_time`, `stream_status_file` and `stream_radio_tag_file` settings
are added with their defaults when upgrading. You can also copy the example to `script/config.liq` and edit
it before installation. That private file is excluded by `.gitignore`; if already
tracked in an existing repository, untrack it with `git rm --cached script/config.liq`.

The installer does not create the video library or change existing media ownership.
Create/configure the library yourself and grant the service user read/traverse
access. It does not install packages, make backups, enable nginx snippets or
start/restart services. Back up existing files before updating.

HLS segments default to `/tmp/muronaar`, so on hosts with tmpfs-backed `/tmp` they
stay in RAM. The installer does not mount tmpfs; check your host with
`findmnt -T /tmp/muronaar` after creating the directory.

After configuring nginx and reviewing the installed config:

```bash
sudo systemctl enable --now muronaar
sudo journalctl -u muronaar -f
```

On updates, rerun the installer and restart Muronaar yourself. Reload nginx when
changing the key, directory or ports. Changing `--key` does not affect Liquidsoap.

## Configuration

Edit `--dir/config.liq`, then restart `muronaar`. Start from
`script/config.example.liq` if you do not have private settings. Use literal
integers for `stream_port` and `stream_hls_port` so the installer can read them.

| Setting | Shipped default | Meaning |
| --- | --- | --- |
| `stream_dir` | `/var/lib/muronaar/videos` | Library root containing `bg/` and `programme/` (see below) |
| `stream_radio_tag_file` | `"/opt/wavemanager/share/runtime/tags/provodach.tag"` | Plain-text current radio track; must be readable by the service user |
| `stream_bgsound` | `https://station.waveradio.org/provodach` | Background radio URL; AAC first, URL + `.mp3` as a fallback |
| `stream_port` | `8900` | Internal Liquidsoap RTMP listener |
| `stream_hls_port` | `8088` | Optional built-in HTTP origin port; disabled by default |
| `output_hls_dir` | `/tmp/muronaar` | Working HLS files, also used in file-only mode |
| `programme_reload_time` | `"04:20"` | Daily schedule reread in server local time; `HH:MM` or `HH:MM:SS` |
| `stream_status_file` | `"/run/muronaar.json"` | Current encoder source as JSON; writable by the service user |
| `stream_multi` | `false` | `true`: encode all four resolutions; `false`: encode only `stream_main_size` |
| `stream_main_size` | `1080` | Single-output resolution: `1080`, `720`, `480` or `240`; ignored in multi-output mode |
| `stream_buffer` | `3.0` | Maximum buffering for network-source bridges, seconds |
| `stream_timeout` | `5.0` | Stalled RTMP publisher read timeout, seconds |
| `hls_segment_duration` | `2.0` | Target segment duration and GOP duration |
| `hls_segments` | `20` | Playlist window, per quality |
| `hls_segments_overhead` | `2` | Expired segments retained for lagging clients, per quality |
| `video_bitrate` | `"4500k"` | 1080p target video bitrate |
| `video_bitrate_720` | `"2500k"` | 720p target video bitrate |
| `video_bitrate_480` | `"1200k"` | 480p target video bitrate |
| `video_bitrate_240` | `"350k"` | 240p target video bitrate |
| `video_encoder` | `"auto"` | `auto`: NVENC then libx264; `nvenc`: require GPU; `software`: CPU only |
| `nvenc_preset` | `"p4"` | NVENC preset |
| `software_preset` | `"veryfast"` | libx264 preset |
| `software_threads` | `2` | x264 worker threads **per encoder**, not a total CPU quota |

Use the same user/group when updating. Existing video files must be readable,
all parent directories traversable and the HLS directory writable by that identity.
Missing videos produce black video; unavailable radio eventually falls back to silence.

Segments use fragmented MP4 (`.m4s` plus an init `.mp4`). Each quality retains
about 22 completed segments by default. Startup removes only Muronaar-owned HLS
artifacts from `output_hls_dir`; unrelated files/subdirectories remain. Do not
point multiple running instances at one HLS directory, or put HLS output inside
the video library.

There is no OBS key in Liquidsoap. nginx checks the key and pushes the authorized
stream to `/live/muronaar`, a fixed internal stream name. If you change either
Liquidsoap port, rerun the installer and reload nginx after updating the service.

## Daily programmes

`stream_dir` is the library root. **When updating from the old layout, move
background videos into its `bg/` subdirectory.** The background playlist scans
only `bg/`, shuffles without repeats within each round, and rescans after each round.

```text
/mnt/storage/srv/video/provodach/   # stream_dir
  bg/
    background-one.mp4
    background-two.mp4
  programme/
    programme.json
    rytp/
      episode-one.mp4
      episode-two.mp4
    documentaries/
      episode.mp4
```

Example `programme/programme.json`:

```json
[
  {
    "id": "rytp",
    "air_time": [
      {"time_from": "18:00:00", "time_to": "20:00:00"},
      {"time_from": "22:00:00", "time_to": "23:00:00"}
    ],
    "title": "RYTP hour",
    "description": "A selection of our favourite videos."
  }
]
```

All five fields are required. `id`, `title` and `description` are strings;
`air_time` is an array of objects with required `time_from` and `time_to` strings.
An empty `air_time` array disables that programme. `id` names a directory directly inside
`programme/`; use ASCII letters, digits, `_` or `-`. Times use `HH:MM:SS`, from
`00:00:00` through `23:59:59`, and repeat every day in the **server process's
local timezone**. The start is included and the end excluded. An interval such
as `23:00:00`–`01:00:00` crosses midnight. Equal start/end times and overlapping
intervals make the schedule invalid, including overlaps across midnight. Each programme can have several non-overlapping intervals in `air_time`.

The schedule is read at startup and once each day at `programme_reload_time`
(04:20 by default). A running server that misses the exact second checks it on
the next scheduler tick after that time. The file is compared with the previous
contents; changes rebuild and prepare the programme playlists off the output
clock, then replace the schedule without restarting HLS. A changed schedule
applies immediately once prepared, including when a programme is playing.

If the file is absent, empty, unreadable, contains invalid JSON or invalid
entries, or contains `[]`, the schedule is treated as empty and the background
plays. Validation errors (including missing programme directories and overlapping
slots) are logged without stopping the broadcast. The same rule applies to
startup and daily reload: a bad schedule replaces the previous schedule with
background-only playback. A later valid file is picked up on the next daily
reload or restart. Empty directories or undecodable files also fall back to the
background while unavailable.

At a programme's start, its playlist interrupts the background immediately;
background file playback pauses and both radio inputs disconnect. Programme
files supply **both video and audio**; they use the same aspect-ratio correction,
logo and HLS encoders as the background. Each programme shuffles its files once
per round and rescans its directory at the end of the round. Passive playlists
prepare a request ahead, but do not continuously render inactive video sources.

At `time_to`, the current video finishes naturally before returning to the
background and reconnecting the radio. This can delay the following programme
if its slot starts while the previous programme's final video is still playing.
Background playback resumes from its paused position. Allow for the usual radio
connection/buffering time when its soundtrack resumes.

OBS retains highest priority. Its video and audio interrupt either a programme
or the background; the background radio is also stopped during live broadcasting.
All file playback pauses while OBS is selected. On return, the current schedule
and server time are checked again: a programme still within its slot resumes
from its paused position; an expired slot is discarded in favour of the current
programme or background. The old programme's finish-the-file rule does not keep
an expired programme on air after OBS disconnects.

The schedule controls source selection on the encoder. Viewers see the same
change later according to HLS segment and player buffering latency.

## Current status

The default `stream_status_file` is `/run/muronaar.json`:

```json
{"state":"programme","title":"Потехе — сас","description":"A selection of videos.","media":"episode-one.mp4"}
```

The nginx `hls.conf` template exposes this file at `/vod/status.json` with
`Content-Type: application/json`, CORS and `Cache-Control: no-store`. The
installer renders its file path from `stream_status_file`.

| State | `title` | `media` | `description` |
| --- | --- | --- | --- |
| `bg` | `Радио «Проводач»` | Current radio track from `stream_radio_tag_file` | Empty |
| `live` | `прямое вещание` | Empty | Empty |
| `programme` | Programme title from the schedule | Playing file basename, including extension | Programme description from the schedule |

The `media` field replaces the former `current_video` field. Native Liquidsoap
JSON serialization preserves Unicode and escapes titles and filenames correctly.
Status follows the actual selected encoder source (before HLS/player buffering),
not prefetched files. The off-clock poll runs every 250 ms and writes only when
the JSON changes. During background playback it also rereads the plain-text radio
tag independently of video changes, trimming leading/trailing whitespace. An
unreadable or missing tag produces empty `media`, logs the error once, and is
retried on subsequent polls; recovery is automatic. Grant the service user read
and directory traversal access to the configured tag path. File reads and status
writes never run in the synchronous output callback.

The installer installs `/etc/tmpfiles.d/muronaar.conf` and runs
`systemd-tmpfiles --create` to give the selected service user ownership of the
status file. The rule recreates it after reboot, when `/run` is cleared.
Changing `stream_status_file` requires rerunning the installer to update that
rule. When starting Liquidsoap directly, choose a writable path or create the
default file and grant the Liquidsoap user write permission yourself.

Writes to the pre-created file are in place, because the service cannot rename
files directly in `/run`. A concurrent reader should retry a read if it sees an
empty or incomplete JSON document. The file records the last broadcast state;
check systemd to determine whether the service is currently running.

## nginx

Templates in `dist/nginx/` contain placeholders, **no configured credentials**.
Use the rendered files in `--dir/nginx/`, not the templates directly. The examples
below assume the default `/opt/muronaar`; use your chosen directory otherwise.
Inside nginx.conf's existing `http {}` block, include the authorization server:

```nginx
include /opt/muronaar/nginx/http.conf;
```

Outside `http {}`, at the main level of nginx.conf, include RTMP:

```nginx
include /opt/muronaar/nginx/rtmp.conf;
```

Inside your public HTTP/HTTPS virtual host, add:

```nginx
server {
    listen 80;
    server_name video.example.org;
    include /opt/muronaar/nginx/hls.conf;
    # Keep/add your normal HTTPS listener and certificates here.
}
```

If you already have a virtual host, add only the include to that server block.
On Ubuntu the RTMP package normally loads its module through `modules-enabled`.
Do not put the RTMP include in `conf.d` when that directory is included inside
`http {}`. Remove any older Muronaar snippets first to avoid duplicate locations,
cache zones or listeners. Validate and reload:

```bash
sudo nginx -t && sudo systemctl reload nginx
```

nginx serves `/vod/` directly from `output_hls_dir` using `alias`, without an
HTTP upstream or proxy cache. Responses carry `Cache-Control: no-store`.
Only published HLS filenames are allowed; temporary files and config files
return 404. nginx workers need read access to segments and traverse access to
the directory and its parents. The service uses a 0022 umask for readable files.
When changing `output_hls_dir`, update nginx's `alias` too (the installer renders
it from `--hls-dir`). Liquidsoap's optional HTTP output remains in the script,
but is disabled by default.

Publish TCP 1935 (or `--rtmp-port`) through your router/firewall to nginx. Keep
Liquidsoap's ingest/HLS ports private: direct ingest bypasses nginx authorization.
The auth callback listens only on loopback. These templates assume nginx and
Liquidsoap run on the same host; for separate hosts, adjust the upstream addresses.

## OBS and viewing

In OBS, select **Custom** under Settings → Stream:

- **Server:** `rtmp://video.example.org/inlive` (add `:PORT` for a non-default port).
- **Stream Key:** the value supplied through `--key`.
- Use H.264 video, AAC audio and a two-second keyframe interval.
- Publish the audio you want viewers to hear. Desktop capture can unintentionally
  include the radio playing in your monitoring player.

| Public path | Output |
| --- | --- |
| `/vod/stream.m3u8` | Selected resolution in single-output mode; 1920×1080 in multi-output mode |
| `/vod/stream-720.m3u8` | 1280×720, multi-output mode only |
| `/vod/stream-480.m3u8` | 854×480, multi-output mode only |
| `/vod/stream-240.m3u8` | 426×240, multi-output mode only |
| `/vod/master.m3u8` | Lists the active output(s) |

The master lists resolutions, bandwidth estimates and media-playlist URLs.
An adaptive HLS player downloads one quality at a time and can switch at aligned
segment boundaries. With `stream_multi = true`, all four variants are encoded continuously regardless of
viewer count. Use a compatible HLS player; browsers without native HLS need a
player such as hls.js. A direct media-playlist URL fixes the quality.

Multi-output NVENC requires four concurrent sessions. CPU fallback is functional, but four
outputs can exceed a small CPU's real-time budget. Thread count does not cap CPU
usage. Monitor `Latency is too high` in the journal; use single-output mode or
reduce preset complexity if needed. In single-output mode, processing uses the
selected resolution throughout, avoiding an unnecessary intermediate 1080p frame.

## Preparing programme files offline

`tools/transcode-programme.sh` converts a local library using FFmpeg 8+ and
H.264 NVENC. It defaults to `/mnt/ext/tmp/programme/rytp` as input and a separate
`/mnt/ext/tmp/programme/rytp-h264` output directory:

```bash
./tools/transcode-programme.sh
# Optional: lower the maximum size or specify different directories.
./tools/transcode-programme.sh --height 720 /path/to/rytp /path/to/rytp-h264
```

Output is MP4, H.264 High/yuv420p, 30 fps, up to 1920×1080 (1280×720 with
`--height 720`), and AAC 128 kbit/s, 48 kHz stereo. Display proportions are
preserved with square pixels, without upscaling smaller sources. Silent videos
receive a silent audio track. NVENC uses preset p5 and VBR/CQ 20 with an
8 Mbit/s maximum rate; input decoding and scaling use the CPU.

The script recursively preserves directory structure and basenames, rejects
output-name collisions, checks NVENC before encoding, and runs one conversion
at a time. Originals are never modified. Completed MP4 files appear only after
successful encoding and probing; interrupted temporary files are removed.
Existing output files are skipped, so an interrupted batch can be rerun. To
change settings for an existing conversion, choose a new output directory.
Errors and FFmpeg progress are recorded in the sibling `OUTPUT.logs` directory;
the batch continues after individual failures and exits nonzero if any fail.
Upload the converted media separately; the script does not deploy media or
restart the broadcaster.

## Development checks

```bash
bash -n dist/install.sh
bash test/install.sh
[[ -f script/config.liq ]] || cp script/config.example.liq script/config.liq
liquidsoap --check script/muronaar.liq
python3 test/programme.py
# Optional: ~1 minute, local HTTP radio and software-encoded 240p HLS.
python3 test/programme.py --integration
python3 test/programme.py --runtime
python3 test/programme.py --fallback
# Exercise clips from an existing library without changing its schedule/files:
python3 test/programme.py --integration --media-dir /home/namikiri/tmp/stream
```

The installer smoke test uses temporary directories outside the checkout.
Local configuration, Python caches and generated/test-output directories are
excluded by `.gitignore`. The optional Python script `test/benchmark_presets.py`
measures software encoder CPU cost and SSIM; Python is not used by the installer.
Schedule tests use temporary directories outside the checkout; failed test
directories are retained there for diagnosis. Run them with the same Liquidsoap
2.4.6 executable as the service (`--liquidsoap /path/to/liquidsoap` if needed).

References: [Liquidsoap 2.4.6](https://www.liquidsoap.info/doc-2.4.6/documentation),
[Liquidsoap switches](https://www.liquidsoap.info/doc-2.4.6/reference/source-track-processing#switch),
[nginx static file mapping](https://nginx.org/en/docs/http/ngx_http_core_module.html#alias),
[nginx RTMP directives](https://github.com/arut/nginx-rtmp-module/wiki/Directives).
