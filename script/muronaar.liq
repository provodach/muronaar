#!/usr/bin/env liquidsoap
%include "config.liq"
%include "util/programme.liq"

if not list.mem(stream_main_size, [1080, 720, 480, 240]) then
  error.raise(error.invalid, "stream_main_size must be 1080, 720, 480 or 240")
end
program_height = if stream_multi then 1080 else stream_main_size end
program_width = if program_height == 1080 then 1920 elsif program_height == 720 then 1280 elsif program_height == 480 then 854 else 426 end

# Batch three video frames per engine tick to reduce 1080p processing overhead.
settings.frame.duration := 0.1
settings.frame.video.width := program_width
settings.frame.video.height := program_height
settings.frame.video.framerate := 30
settings.frame.audio.samplerate := 48000
settings.frame.audio.channels := 2

# One decoded program feeds the selected encoders on the same clock. Maxrate plus
# audio/mux overhead determines the conservative master BANDWIDTH values.
all_hls_variants = [
  {name="1080", width=1920, height=1080, playlist="stream.m3u8",
   bitrate=video_bitrate, maxrate="5000k", bufsize="9000k", bandwidth=5500000},
  {name="720", width=1280, height=720, playlist=if stream_multi then "stream-720.m3u8" else "stream.m3u8" end,
   bitrate=video_bitrate_720, maxrate="3000k", bufsize="5000k", bandwidth=3400000},
  {name="480", width=854, height=480, playlist=if stream_multi then "stream-480.m3u8" else "stream.m3u8" end,
   bitrate=video_bitrate_480, maxrate="1500k", bufsize="2400k", bandwidth=1800000},
  {name="240", width=426, height=240, playlist=if stream_multi then "stream-240.m3u8" else "stream.m3u8" end,
   bitrate=video_bitrate_240, maxrate="400k", bufsize="700k", bandwidth=600000}
]
hls_variants = if stream_multi then all_hls_variants else
  list.filter(fun (v) -> v.height == stream_main_size, all_hls_variants)
end
# Segment boundaries must match across resolutions for adaptive switching.
hls_gop = int(hls_segment_duration * 30.0)
if hls_gop < 1 then error.raise(error.invalid, "hls_segment_duration must be at least one video frame") end

# Probe the SAME Liquidsoap executable and FFmpeg libraries as the service.
# Listing CLI ffmpeg encoders (or nvidia-smi) does not prove this build can
# initialize NVENC. A short isolated encode catches missing codecs/drivers,
# unsupported GPUs, exhausted sessions and invalid encoder settings.
def probe_video_encoder(codec_name, codec_preset) =
  codec_threads = if codec_name == "libx264" then software_threads else 0 end
  probe_script = file.temp("muronaar-encoder-", ".liq")
  probes = list.map(fun (variant) -> {variant=variant, path=file.temp("muronaar-encoder-", ".ts")}, hls_variants)
  extra_options = if codec_name == "libx264" then ", sc_threshold=0" else ", strict_gop=1" end
  probe_outputs = string.concat(separator="\n", list.map(fun (p) -> "
output.file(
  %ffmpeg(format=\"mpegts\",
    %video(codec=#{string.quote(codec_name)}, preset=#{string.quote(codec_preset)}, threads=#{codec_threads},
      width=#{p.variant.width}, height=#{p.variant.height}, framerate=30, pixel_format=\"yuv420p\",
      b=#{string.quote(p.variant.bitrate)}, maxrate=#{string.quote(p.variant.maxrate)}, bufsize=#{string.quote(p.variant.bufsize)},
      profile=\"high\", g=#{hls_gop}, bf=0, flags=\"+cgop\"#{extra_options})),
  #{string.quote(p.path)}, probe
)", probes))
  probe_code = "
settings.log.level := 1
settings.frame.duration := 0.1
settings.frame.video.width := #{program_width}
settings.frame.video.height := #{program_height}
settings.frame.video.framerate := 30
probe = source({video=source.tracks(blank()).video})
frames = ref(0)
probe.on_frame(synchronous=true, fun () -> begin
  frames := frames() + 1
  if frames() >= 5 then thread.run({shutdown()}) end
end)
#{probe_outputs}
"
  try
    file.write(data=probe_code, probe_script)
    # Liquidsoap's process timeout needs its scheduler, which is not running
    # during startup. Use Ubuntu/coreutils timeout for a real startup deadline.
    result = process.run(
      "exec timeout --signal=TERM --kill-after=2s 20s #{process.quote(liquidsoap.executable)} #{process.quote(probe_script)}"
    )
    usable = result.status == "exit" and result.status.code == 0 and list.for_all(fun (p) -> file.size(p.path) > 0, probes)
    if not usable then
      log("Encoder probe failed for #{codec_name}: #{result.status} (#{result.status.code})")
      details = string.trim(result.stderr)
      if details != "" then log(string.concat(separator="\n", list.prefix(6, string.split(separator="\n", details)))) end
    end
    file.remove(probe_script)
    list.iter(fun (p) -> file.remove(p.path), probes)
    usable
  catch err do
    file.remove(probe_script)
    list.iter(fun (p) -> file.remove(p.path), probes)
    error.raise(err)
  end
end

selected_video_codec =
  if video_encoder == "software" then
    "libx264"
  elsif video_encoder == "auto" or video_encoder == "nvenc" then
    if probe_video_encoder("h264_nvenc", nvenc_preset) then
      "h264_nvenc"
    elsif video_encoder == "auto" then
      log("NVENC is unavailable; falling back to software H.264 (libx264)")
      "libx264"
    else
      error.raise(error.invalid, "NVENC is required by video_encoder but its encode probe failed")
    end
  else
    error.raise(error.invalid, "video_encoder must be auto, nvenc or software")
  end

selected_video_preset =
  if selected_video_codec == "h264_nvenc" then nvenc_preset else software_preset end
selected_video_threads =
  if selected_video_codec == "libx264" then software_threads else 0 end

if selected_video_codec == "libx264" and not probe_video_encoder("libx264", software_preset) then
  error.raise(error.invalid, "Software H.264 (libx264) encode probe failed; no usable video encoder")
end
output_sizes = string.concat(separator="/", list.map(fun (v) -> "#{v.name}p", hls_variants))
log("Video encoder selected: #{selected_video_codec}, preset=#{selected_video_preset}, threads=#{selected_video_threads}, outputs=#{output_sizes}@30")

file.mkdir(parents=true, output_hls_dir)

# One service instance owns this directory. Remove only Muronaar HLS artifacts
# before the muxer starts; never recurse or remove unrelated files/directories.
def cleanup_hls_file(filename) =
  owned =
    r/^(segment-[0-9]+(-(1080|720|480|240))?-[0-9]+\.m4s|init-[0-9]+(-(1080|720|480|240))?\.mp4|video_[0-9]+\.(m4s|mp4|ts)|stream(-720|-480|-240)?\.m3u8|master\.m3u8|video\.m3u8|hls-state\.json)(\.tmp)?$/.test(filename) or
    r/^liq[0-9a-f]+tmp$/.test(filename)
  artifact_path = "#{output_hls_dir}/#{filename}"
  if owned and not file.is_directory(artifact_path) then
    file.remove(artifact_path)
    log("Removed previous HLS artifact: #{filename}")
  end
end
list.iter(cleanup_hls_file, file.ls(output_hls_dir))

# The 2.4.6 canvas decoder fits coded dimensions but ignores non-square pixels.
# Probe during request preparation, never in the synchronous playback callback.
def file_geometry(~metadata:_, filename) =
  try
    result = process.run("timeout 5s ffprobe -v error -select_streams v:0 -show_entries stream=width,height,sample_aspect_ratio -of csv=p=0 #{process.quote(filename)}")
    if result.status != "exit" or result.status.code != 0 then
      error.raise(error.failure, "ffprobe failed")
    end
    fields = string.split(separator=",", string.trim(result.stdout))
    w = int_of_string(list.nth(fields, 0))
    h = int_of_string(list.nth(fields, 1))
    sar_fields = string.split(separator=":", list.nth(default="1:1", fields, 2))
    sar_num = float_of_string(default=1.0, list.nth(default="1", sar_fields, 0))
    sar_den = float_of_string(default=1.0, list.nth(default="1", sar_fields, 1))
    sar = if sar_num > 0.0 and sar_den > 0.0 then sar_num / sar_den else 1.0 end
    if w <= 0 or h <= 0 then error.raise(error.failure, "invalid video dimensions") end
    # Match the decoder's integer fit, then correct its centered image for SAR.
    aw = if program_height * w < program_width * h then w * program_height / h else program_width end
    ah = if program_height * w < program_width * h then program_height else h * program_width / w end
    dar = float(w) * sar / float(h)
    dw = min(float(program_width), float(program_height) * dar)
    dh = min(float(program_height), float(program_width) / dar)
    sx = dw / float(aw)
    sy = dh / float(ah)
    [
      ("muronaar_xscale", string(sx)), ("muronaar_yscale", string(sy)),
      ("muronaar_x", string(int((float(program_width) - float(program_width) * sx) / 2.0))),
      ("muronaar_y", string(int((float(program_height) - float(program_height) * sy) / 2.0)))
    ]
  catch _ do
    log("Cannot probe video geometry: #{filename}; using decoder proportions")
    []
  end
end
decoder.metadata.add("muronaar_geometry", file_geometry)

# Select ONLY video at the source boundary: files are decoded without audio.
# Shuffle each complete round without repeats; rescan the directory each round.
files = playlist(
  id="background_files", mode="randomize", loop=true,
  reload=1, reload_mode="rounds", prefetch=1,
  "#{stream_dir}/bg"
)
files_video = source.tracks(files).video
files = source({video=files_video, metadata=track.metadata(files_video), track_marks=track.track_marks(files_video)})
# Use the same SAR correction for silent background and programmes with audio.
def fit_file_video(s) =
  transform = ref({sx=1.0, sy=1.0, x=0, y=0})
  s.on_track(synchronous=true, fun (m) -> begin
    transform := {
      sx=float_of_string(default=1.0, m["muronaar_xscale"]),
      sy=float_of_string(default=1.0, m["muronaar_yscale"]),
      x=int_of_string(default=0, m["muronaar_x"]),
      y=int_of_string(default=0, m["muronaar_y"])
    }
  end)
  # Flatten decoder image fragments into the full-size canvas before scaling.
  # This avoids passing their narrow/unaligned strides to libswscale.
  s = video.viewport(width=program_width, height=program_height, s)
  s = video.render(transparent=false, s)
  # video.resize reuses its scaler; video.scale constructs one on every frame.
  s = video.resize(proportional=false,
    width={max(1, int(float(program_width) * transform().sx + 0.5))},
    height={max(1, int(float(program_height) * transform().sy + 0.5))},
    x={transform().x}, y={transform().y}, s)
  s = video.viewport(width=program_width, height=program_height, s)
  s = video.render(transparent=false, s)
  s
end
files = fit_file_video(files)
files = mksafe(files)

# FFmpeg autodetects AAC/ADTS as well as MP3. Both retry independently;
# the AAC URL has priority, with MP3 and finally silence as fallbacks.
background_wanted = ref(false)

def radio_input(source_id, source_url) =
  s = input.http(
    id=source_id, start=false, self_sync=true, timeout=10.0, max_buffer=stream_buffer,
    new_track_on_metadata=false, source_url
  )
  radio_source = s
  s = source({audio=source.tracks(s).audio})
  clock.assign_new(id="#{source_id}_clock", [s])
  bridge = buffer(buffer=1.0, max=stream_buffer, s)
  # Network start/stop may block: keep it off the video output clock.
  thread.run(every=0.25, fast=false, fun () -> begin
    if background_wanted() and not radio_source.is_started() then
      radio_source.start()
    elsif not background_wanted() and radio_source.is_started() then
      radio_source.stop()
      # Discard the old radio tail before the next background session.
      ignore(bridge.seek(1000000.0))
    end
  end)
  bridge
end
radio = fallback(
  id="background_radio", track_sensitive=false,
  [radio_input("radio_aac", stream_bgsound),
   radio_input("radio_mp3", "#{stream_bgsound}.mp3"), blank()]
)
background = source.mux.video(video=files, radio)
background.on_frame(synchronous=true, {background_wanted := true})
background = metadata.map(insert_missing=true, fun (_) -> [("muronaar_state", "bg")], background)

programmes = programme.controller(fit_video=fit_file_video, reload_time=programme_reload_time, stream_dir)
programmes.on_frame(synchronous=true, {background_wanted := false})
# Programmes are fallible outside their windows; the inner switch retains the
# final programme file through EOF. This outer fallback cuts into bg immediately.
automation = fallback(id="automation", track_sensitive=false, [programmes, background])

# Isolate RTMP reads on their own clock: even a half-open connection must
# never block the HLS clock. The bounded bridge becomes unavailable on underrun.
# rw_timeout (microseconds) also detects a publisher that stalls without FIN.
live = input.ffmpeg(
  id="rtmp_ingest", format="live_flv", self_sync=true,
  max_buffer=stream_buffer, poll_delay=1.0,
  int_args=[("listen", 1), ("rw_timeout", int(stream_timeout * 1000000.0))],
  # Fixed internal stream name, not an authentication key. OBS is authorized by nginx.
  "rtmp://0.0.0.0:#{stream_port}/live/muronaar"
)
clock.assign_new(id="rtmp_clock", [live])
live = buffer(id="rtmp_bridge", buffer=1.0, max=stream_buffer, live)
live = video.resize(width=program_width, height=program_height, proportional=true, live)
live = metadata.map(insert_missing=true, fun (_) -> [("muronaar_state", "live")], live)
live.on_frame(synchronous=true, fun () -> begin
  background_wanted := false
  programmes.preempt()
end)

# Overlay once on the common program, so background and RTMP share the logo.
# Installed layout: <install-dir>/assets; repository layout: ../assets.
def add_stream_logo(s) =
  script_dir = path.dirname(liquidsoap.script.path)
  installed_logo = "#{script_dir}/assets/stream-logo.png"
  repo_logo = "#{script_dir}/../assets/stream-logo.png"
  logo_path = if file.exists(installed_logo) then installed_logo elsif file.exists(repo_logo) then repo_logo else
    error.raise(error.invalid, "Missing assets/stream-logo.png; reinstall Muronaar assets")
  end
  logo_size = max(1, int(96.0 * float(program_height) / 1080.0 + 0.5))
  logo_margin = max(1, int(10.0 * float(program_height) / 1080.0 + 0.5))
  # Resolve before the output clock starts; the PNG needs no file metadata probes.
  logo_request = request.create(persistent=true, resolve_metadata=false, logo_path)
  if not request.resolve(logo_request) then
    error.raise(error.invalid, "Cannot resolve stream logo")
  end
  logo = request.image(id="stream_logo", width=logo_size, height=logo_size, logo_request)
  logo = video.opacity(0.8, logo)
  logo = video.scale(x=program_width-logo_size-logo_margin, y=logo_margin, logo)
  program_tracks = source.tracks(s)
  program_video = track.video.add([program_tracks.video, source.tracks(logo).video])
  source(id="branded_program", program_tracks.{video=program_video})
end

# Switch decoded frames once for all variants. Each encoder keeps its state
# across source changes; all active outputs share timestamps and GOP cadence.
program = fallback(id="program", track_sensitive=false, [live, automation])
program = add_stream_logo(program)
# Composite once, rather than re-rendering the same layers in each encoder.
program = video.render(transparent=false, program)
clock.assign_new(id="program_clock", sync="cpu", [program])

# Observe metadata AFTER the final live/automation selection, never on a
# prefetched playlist. Native JSON handles Unicode, quotes and backslashes.
current_status = ref({state="", title="", description="", media=""})
program.on_metadata(synchronous=true, fun (m) -> begin
  state = m["muronaar_state"]
  if list.mem(state, ["bg", "programme", "live"]) then
    current_status := {state=state,
      title=if state == "bg" then "Радио «Проводач»"
            elsif state == "live" then "прямое вещание"
            else m["programme_title"] end,
      description=if state == "programme" then m["programme_description"] else "" end,
      media=if state == "programme" then path.basename(m["filename"]) else "" end}
  end
end)
# Disk writes stay off the output clock. A pre-created /run file can be written
# by the service without granting it permission to rename files in /run itself.
last_status = ref("")
status_error = ref(false)
radio_tag_error = ref(false)
def read_radio_tag() =
  try
    title = string.trim(file.contents(stream_radio_tag_file))
    radio_tag_error := false
    title
  catch err do
    if not radio_tag_error() then
      log("Cannot read radio tag from #{stream_radio_tag_file}: #{error.message(err)}")
      radio_tag_error := true
    end
    ""
  end
end
thread.run(every=0.25, fast=false, fun () -> begin
  status = current_status()
  if status.state != "" then
    # Radio metadata changes independently of background-video metadata.
    media = if status.state == "bg" then read_radio_tag() else status.media end
    payload = json.stringify(compact=true, {state=status.state, title=status.title,
      description=status.description, media=media}) ^ "\n"
    if payload != last_status() then
      try
        file.write(data=payload, stream_status_file)
        last_status := payload
        status_error := false
      catch err do
        if not status_error() then
          log("Cannot write stream status to #{stream_status_file}: #{error.message(err)}")
          status_error := true
        end
      end
    end
  end
end)
program.on_track(synchronous=false, fun (m) -> begin
  if m["programme_id"] != "" then
    log("Programme #{m[\"programme_id\"]}: #{m[\"programme_title\"]}; file=#{m[\"filename\"]}")
  else
    log("Program source/track changed")
  end
end)

# Delegate segmentation to FFmpeg's HLS muxer. Liquidsoap's MP4 HLS splitter
# put audio samples into EXT-X-MAP init files, breaking late joins in VLC.
# Unique filenames and epoch-based sequences prevent reuse across restarts.
session_number = int(time() * 1000000.0)
session_id = string(session_number)
def make_hls_encoder(v) =
  if selected_video_codec == "h264_nvenc" then
    %ffmpeg(
      format="hls",
      hls_time=hls_segment_duration,
      hls_list_size=hls_segments,
      hls_delete_threshold=hls_segments_overhead,
      hls_segment_type="fmp4",
      hls_flags="delete_segments+independent_segments+temp_file+omit_endlist",
      # All variants start from the same segment sequence and source PTS.
      start_number=session_number,
      hls_fmp4_init_filename="init-#{session_id}-#{v.name}.mp4",
      hls_segment_filename="#{output_hls_dir}/segment-#{session_id}-#{v.name}-%09d.m4s",
      %audio(codec="aac", b="128k", ar=48000, channels=2),
      %video(codec=selected_video_codec, b=v.bitrate, maxrate=v.maxrate, bufsize=v.bufsize,
        width=v.width, height=v.height,
        preset=selected_video_preset, threads=selected_video_threads, profile="high",
        g=hls_gop, bf=0, flags="+cgop", strict_gop=1,
        framerate=30, pixel_format="yuv420p")
    )
  else
    %ffmpeg(
      format="hls",
      hls_time=hls_segment_duration,
      hls_list_size=hls_segments,
      hls_delete_threshold=hls_segments_overhead,
      hls_segment_type="fmp4",
      hls_flags="delete_segments+independent_segments+temp_file+omit_endlist",
      # All variants start from the same segment sequence and source PTS.
      start_number=session_number,
      hls_fmp4_init_filename="init-#{session_id}-#{v.name}.mp4",
      hls_segment_filename="#{output_hls_dir}/segment-#{session_id}-#{v.name}-%09d.m4s",
      %audio(codec="aac", b="128k", ar=48000, channels=2),
      %video(codec=selected_video_codec, b=v.bitrate, maxrate=v.maxrate, bufsize=v.bufsize,
        width=v.width, height=v.height,
        preset=selected_video_preset, threads=selected_video_threads, profile="high",
        g=hls_gop, bf=0, flags="+cgop", sc_threshold=0,
        framerate=30, pixel_format="yuv420p")
    )
  end
end

# Keep the file-only entry point; HTTP and filesystem use the same muxers.
def start_hls_muxer(s) =
  list.iter(fun (v) -> output.url(
    id="hls_#{v.name}", restart_delay=null,
    url="#{output_hls_dir}/#{v.playlist}", make_hls_encoder(v), s
  ), hls_variants)
  master = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n" ^
    string.concat(list.map(fun (v) ->
      "#EXT-X-STREAM-INF:BANDWIDTH=#{v.bandwidth},RESOLUTION=#{v.width}x#{v.height},FRAME-RATE=30.000\n#{v.playlist}\n",
      hls_variants))
  file.write(data=master, "#{output_hls_dir}/master.m3u8")
end

# Finish and close file reads before handing a response to Harbor. Otherwise
# a disconnected client can leave a file.read getter open until garbage collection.
# Accumulate chunks once, avoiding repeated concatenation of a whole segment.
def read_hls_data(artifact_path) =
  fd = file.open(write=false, artifact_path)
  try
    chunks = ref([])
    chunk = ref(fd.read())
    while chunk() != "" do
      chunks := [chunk(), ...chunks()]
      chunk := fd.read()
    end
    fd.close()
    string.concat(list.rev(chunks()))
  catch err do
    if not fd.closed() then fd.close() end
    error.raise(err)
  end
end

# Built-in Harbor HTTP origin. Serve only published HLS filenames, never
# temporary files, directory listings or arbitrary filesystem paths.
def serve_hls(http_request, response) =
  response.header("Access-Control-Allow-Origin", "*")
  response.header("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS")
  cache_policy = ref("no-store")
  filename = http_request.query["filename"]
  allowed = r/^(master\.m3u8|stream(-720|-480|-240)?\.m3u8|segment-[0-9]+(-(1080|720|480|240))?-[0-9]+\.m4s|init-[0-9]+(-(1080|720|480|240))?\.mp4)$/.test(filename)
  artifact_path = "#{output_hls_dir}/#{filename}"
  if not allowed then
    response.status_code(404)
  elsif http_request.method == "OPTIONS" then
    response.status_code(204)
  else
    try
      if r/\.m3u8$/.test(filename) then
        # Read the playlist atomically into a string: its size can change
        # between stat() and open() as FFmpeg publishes a new version.
        playlist_data = read_hls_data(artifact_path)
        response.content_type("application/vnd.apple.mpegurl")
        # Harbor frames getter responses with chunked transfer encoding.
        # A manual Content-Length conflicts with it and nginx rejects the response.
        if http_request.method == "GET" then response.data(string.getter.single(playlist_data)) end
      else
        # The origin buffers one short immutable fragment per GET; nginx
        # caches it, so client disconnects never hold file descriptors open.
        if http_request.method == "GET" then
          artifact_data = read_hls_data(artifact_path)
          response.data(string.getter.single(artifact_data))
        else
          ignore(file.size(artifact_path))
        end
        response.content_type("video/mp4")
        cache_policy := "public, max-age=600, immutable"
      end
    catch _ do
      # A segment may expire between receiving the request and opening it.
      response.status_code(404)
      cache_policy := "no-store"
    end
  end
  # response.header appends headers; emit exactly one cache policy per response.
  response.header("Cache-Control", cache_policy())
end

def output_hls_http(s) =
  def register_hls_method(method) =
    harbor.http.register(port=stream_hls_port, method=method, "/:filename", serve_hls)
  end
  list.iter(register_hls_method, ["GET", "HEAD", "OPTIONS"])
  start_hls_muxer(s)
end

# Active: write HLS files; nginx serves output_hls_dir directly.
start_hls_muxer(program)

# Optional built-in HTTP origin (disabled). To use it, comment out the call
# above and uncomment the next line; stream_hls_port sets its listener port.
# output_hls_http(program)
