# Daily schedules use the process's local timezone, just like time predicates.
programme = ()

def programme.seconds(value) =
  if not r/^[0-9]{2}:[0-9]{2}:[0-9]{2}$/.test(value) then
    error.raise(error.invalid, "Programme time must use HH:MM:SS: #{value}")
  end
  parts = list.map(int_of_string, string.split(separator=":", value))
  h = list.nth(parts, 0)
  m = list.nth(parts, 1)
  s = list.nth(parts, 2)
  if h > 23 or m > 59 or s > 59 then
    error.raise(error.invalid, "Invalid programme time: #{value}")
  end
  h * 3600 + m * 60 + s
end

def programme.local_seconds() =
  now = time.local()
  now.hour * 3600 + now.min * 60 + now.sec
end

# Half-open intervals: the start is included; the end is excluded.
def programme.in_window(now, start, stop) =
  if start < stop then now >= start and now < stop
  else now >= start or now < stop end
end

def programme.snapshot(library) =
  filename = "#{library}/programme/programme.json"
  try
    if file.exists(filename) then file.contents(filename) else null end
  catch err do
    log("Cannot read #{filename}; using background only: #{error.message(err)}")
    null
  end
end

def programme.parse_checked(library, contents) =
  filename = "#{library}/programme/programme.json"
  if contents == null then
    log("No programme schedule at #{filename}; using background only")
    []
  else
    let json.parse (entries : [{id: string, air_time: [{time_from: string, time_to: string}],
                               title: string, description: string}]) = null.get(contents)
    parsed = list.flatten(list.map(fun (entry) -> begin
      if not r/^[A-Za-z0-9_-]+$/.test(entry.id) then
        error.raise(error.invalid, "Invalid programme id: #{entry.id}; use letters, digits, _ or -")
      end
      list.map(fun (window) -> begin
        start = programme.seconds(window.time_from)
        stop = programme.seconds(window.time_to)
        if start == stop then
          error.raise(error.invalid, "Programme #{entry.id} has identical start and end times")
        end
        directory = "#{library}/programme/#{entry.id}"
        if not file.is_directory(directory) then
          error.raise(error.invalid, "Missing programme directory: #{directory}")
        end
        {id=entry.id, start=start, stop=stop, title=entry.title,
         description=entry.description, directory=directory}
      end, entry.air_time)
    end, entries))
    # Reject overlaps rather than silently suppressing one of the programmes.
    list.iteri(fun (i, entry) ->
      list.iter(fun (other) -> begin
        if programme.in_window(entry.start, other.start, other.stop) or
           programme.in_window(other.start, entry.start, entry.stop) then
          error.raise(error.invalid, "Overlapping programmes: #{entry.id} and #{other.id}")
        end
      end, list.slice(offset=i + 1, parsed)), parsed)
    log("Loaded #{list.length(parsed)} daily programme slots from #{filename}")
    parsed
  end
end

# An unusable schedule is an empty schedule, both at startup and daily reload.
# Keep validation strict internally, but never let a bad JSON file stop bg.
def programme.parse(library, contents) =
  try
    programme.parse_checked(library, contents)
  catch err do
    log("Invalid programme schedule at #{library}/programme/programme.json; using background only: #{error.message(err)}")
    []
  end
end

def programme.load(library) =
  programme.parse(library, programme.snapshot(library))
end

def programme.build(~fit_video, ~recheck, entries) =
  branches = list.mapi(fun (index, entry) -> begin
    # Passive file sources only advance while selected. One prepared request
    # permits immediate cut-in without continuously decoding every programme.
    s = playlist(id="programme_#{index}_#{entry.id}", mode="randomize",
                 loop=true, reload=1, reload_mode="rounds", prefetch=1,
                 entry.directory)
    s = fit_video(s)
    s = metadata.map(fun (_) -> [
      ("muronaar_state", "programme"), ("programme_id", entry.id), ("programme_title", entry.title),
      ("programme_description", entry.description)
    ], s)
    ({programme.in_window(programme.local_seconds(), entry.start, entry.stop)}, s)
  end, entries)
  # With no true predicate this source is unavailable. While a file is playing,
  # track sensitivity retains it until its actual EOF, even after time_to.
  switch(id="scheduled_programmes", track_sensitive={not recheck()}, branches)
end


# Rebuild off-clock; the streaming callback only reads a prepared source ref.
def programme.controller(~fit_video, ~reload_time, library) =
  reload_at = programme.seconds(if string.length(reload_time) == 5 then "#{reload_time}:00" else reload_time end)
  recheck = ref(false)
  contents = ref(programme.snapshot(library))
  initial = programme.build(fit_video=fit_video, recheck=recheck, programme.parse(library, contents()))
  current = ref((initial : source))
  # Do not put the first schedule in `init`: source.dynamic retains its init
  # callback, which would keep that source graph alive after later reloads.
  relay = source.dynamic(id="programme_schedule", track_sensitive=false, {current()})
  # The ref holds a plain source: activation belongs to the prepared candidate
  # and remains attached when it is returned by source.dynamic's callback.
  def reload() =
    try
      candidate_contents = programme.snapshot(library)
      if candidate_contents != contents() then
        candidate = programme.build(fit_video=fit_video, recheck=recheck,
                                    programme.parse(library, candidate_contents))
        candidate = relay.prepare(candidate)
        current := candidate
        contents := candidate_contents
        log("Programme schedule replaced")
      else
        log("Programme schedule unchanged")
      end
    catch err do
      log("Cannot reload programme schedule; keeping previous schedule: #{error.message(err)}")
    end
  end
  def local_day() =
    now = time.local()
    "#{now.year}-#{now.year_day}"
  end
  # Startup already reads the file, including when started after today's reload.
  last_reload = ref(if programme.local_seconds() >= reload_at then local_day() else "" end)
  thread.run(every=1.0, fast=false, fun () -> begin
    today = local_day()
    if programme.local_seconds() >= reload_at and last_reload() != today then
      last_reload := today
      reload()
    end
  end)
  # While RTMP has priority, disable the old selection's EOF protection. The
  # first programme frame on return restores normal finish-the-file behavior.
  relay.on_frame(synchronous=true, {recheck := false})
  relay.{preempt = fun () -> recheck := true}
end
