#!/usr/bin/env bash
# Offline library preparation. Requires Bash 4+, FFmpeg 8+ and working NVENC.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: transcode-programme.sh [--height 1080|720] [INPUT [OUTPUT]]

Defaults:
  INPUT   /mnt/ext/tmp/programme/rytp
  OUTPUT  INPUT-h264 (a sibling directory)

Recursively converts video files to MP4: H.264 NVENC p5/CQ 20, up to
1920x1080 at 30 fps, square pixels, AAC 128 kbit/s / 48 kHz stereo.
--height 720 limits video to 1280x720. Smaller videos are not enlarged.
Files without audio receive silence. Subdirectories and basenames are kept.
Originals are untouched. Existing outputs are skipped, never overwritten.
Failures are logged in OUTPUT.logs; rerun to retry unfinished files.
EOF
}
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
height=1080
while [[ ${1:-} == --* ]]; do
    case $1 in
        --height) [[ $# -ge 2 ]] || die 'Missing --height value'; height=$2; shift 2 ;;
        --help) usage; exit 0 ;;
        *) die "Unknown option: $1" ;;
    esac
done
[[ $# -le 2 ]] || die 'Too many arguments'
case $height in 1080) width=1920 ;; 720) width=1280 ;; *) die 'Height must be 1080 or 720' ;; esac
for tool in ffmpeg ffprobe realpath find sort flock mktemp; do
    command -v "$tool" >/dev/null || die "Missing command: $tool"
done
input=$(realpath -e -- "${1:-/mnt/ext/tmp/programme/rytp}")
output=$(realpath -m -- "${2:-$input-h264}")
[[ -d $input ]] || die 'Input must be a directory'
[[ $output != "$input" && $output != "$input/"* ]] || die 'Output must be outside the input directory'

# Snapshot the list, including names with spaces/newlines; reject name collisions
# before doing any encoding (e.g. episode.mkv and episode.webm -> episode.mp4).
mapfile -d '' -t files < <(find "$input" -type f \( -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.webm' -o -iname '*.mov' -o -iname '*.avi' -o -iname '*.m4v' -o -iname '*.mpg' -o -iname '*.mpeg' -o -iname '*.ts' -o -iname '*.m2ts' -o -iname '*.flv' -o -iname '*.wmv' -o -iname '*.ogv' \) -print0 | sort -z)
[[ ${#files[@]} -gt 0 ]] || die 'No video files found'
declare -A destinations=()
for source in "${files[@]}"; do
    relative=${source#"$input/"}
    name=${relative%.*}.mp4
    [[ ! ${destinations[$name]+exists} ]] || die "Duplicate output name: $name"
    destinations[$name]=1
done

mkdir -p -- "$output" "$output.logs"
exec 9>"$output.logs/transcode.lock"
flock -n 9 || die 'Another conversion is already using this output directory'
filters=$(ffmpeg -hide_banner -h filter=scale 2>&1)
[[ $filters == *reset_sar* ]] || die 'This script requires scale/reset_sar support (FFmpeg 8+)'
printf 'Checking H.264 NVENC…\n'
ffmpeg -nostdin -hide_banner -loglevel error -f lavfi -i color=size=320x240:rate=30 \
    -frames:v 2 -c:v h264_nvenc -preset p5 -f null - || die 'NVENC test failed; check the NVIDIA driver and FFmpeg build'

temporary=''
cleanup() { [[ -z $temporary ]] || rm -f -- "$temporary"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
converted=0 skipped=0 failed=0 index=0
filter="fps=30,scale=w='min(iw*sar,$width)':h='min(ih,$height)':force_original_aspect_ratio=decrease:force_divisible_by=2:reset_sar=1,format=yuv420p"
for source in "${files[@]}"; do
    index=$((index + 1))
    relative=${source#"$input/"}
    destination=$output/${relative%.*}.mp4
    log=$output.logs/$relative.log
    printf '\n[%d/%d] %s\n' "$index" "${#files[@]}" "$relative"
    if [[ -e $destination || -L $destination ]]; then
        printf 'SKIP (already exists): %s\n' "$destination"
        skipped=$((skipped + 1))
        continue
    fi
    mkdir -p -- "$(dirname -- "$destination")" "$(dirname -- "$log")"
    video=$(ffprobe -v error -select_streams V:0 -show_entries stream=index -of csv=p=0 "$source" 2>"$log") || video=''
    if [[ -z $video ]]; then
        printf 'FAIL: no readable video; see %s\n' "$log" >&2
        failed=$((failed + 1))
        continue
    fi
    audio=$(ffprobe -v error -select_streams a:0 -show_entries stream=index -of csv=p=0 "$source" 2>>"$log") || audio=''
    audio_args=(-map 0:a:0)
    extra_input=()
    if [[ -z $audio ]]; then
        extra_input=(-f lavfi -i anullsrc=r=48000:cl=stereo)
        audio_args=(-map 1:a:0 -shortest)
    fi
    temporary=$(mktemp --tmpdir="$(dirname -- "$destination")" '.muronaar-transcode.XXXXXX.mp4')
    if ffmpeg -nostdin -hide_banner -loglevel warning -stats -xerror -y \
        -i "$source" "${extra_input[@]}" -map 0:V:0 "${audio_args[@]}" \
        -map_metadata -1 -map_chapters -1 -vf "$filter" \
        -c:v h264_nvenc -preset p5 -rc vbr -cq 20 -b:v 0 \
        -maxrate:v 8M -bufsize:v 16M -profile:v high -g 60 -bf 0 \
        -c:a aac -b:a 128k -ar 48000 -ac 2 -movflags +faststart \
        "$temporary" 2>"$log" && \
       ffprobe -v error -show_entries format=duration -of default=nw=1 "$temporary" >>"$log" 2>&1; then
        # -n also protects against a destination appearing during conversion.
        mv -n -- "$temporary" "$destination"
        [[ ! -e $temporary ]] || die "Output appeared during conversion: $destination"
        temporary=''
        converted=$((converted + 1))
        printf 'OK: %s\n' "$destination"
    else
        cleanup
        temporary=''
        failed=$((failed + 1))
        printf 'FAIL: %s\nLog: %s\n' "$relative" "$log" >&2
        tail -n 8 -- "$log" >&2
    fi
done
printf '\nFinished: converted=%d skipped=%d failed=%d\nOutput: %s\nLogs: %s.logs\n' "$converted" "$skipped" "$failed" "$output" "$output"
[[ $failed -eq 0 ]]
