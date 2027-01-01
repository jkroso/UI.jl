# Sound and video as FFmpeg plays them, on Windows and on Linux. media.jl says
# how to use it, and media_shared.jl has what's the same on every system.
#
# A file plays on three tasks, so the window never waits for a disk, for a
# network, or for a decoder:
#
#   read_on!    reads the file, and puts its packets in two lines
#   show_on!    takes the line of the video, and makes a few pictures ahead of time
#   sound_on!   takes the line of the sound, and gives it to the speaker
#
#              ┌─ video ─► show_on!  ─► shots ─► picture(p), which the window draws
#   read_on! ──┤
#              └─ sound ─► sound_on! ─► the speaker ─► the clock
#
# They share a `Film`, and change it only while they hold its lock. Each of them
# waits for `news` when it has nothing to do, so a file that's stopped uses no
# processor.
#
# The clock says what time of the file is now. It follows what the speaker has
# played, and the picture that shows is the one of that time. A file with no
# sound goes by the computer's own clock.
#
# Time here goes on past the end of a file that loops: 1 second into its second
# round is the file's length and 1 second. So the sound and the pictures of the
# next round get ready while this one ends, and nobody sees a gap.
#
# A new place in the file is an `order`, a number that goes up. The pictures
# that were decoded last are kept for a while (the trail), so a step back, or a
# slow drag back along the track, shows at once. A place a little further on is
# decoded to. For any other, the reader goes to the last picture before it that
# a decoder can start from.
#
# A file that's stopped and that no player has drawn for a while rests: its
# tasks end and give back all their memory. It knows where it was, and goes on
# from there.

@use "./media_shared" Playback isweb place_of ready failed duration span playing picture_size sounding quiet play! pause! rate! guard! gone reach wanted seek! place! volume! volume shown! missed! turned watching watch! picture busy close!
@use "./media_libs"... @ff
@use "./media_file"...
@use "./media_sound"...
@use "github.com/jkroso/MiniFB.jl" => MiniFB
@use Skia

const PACKETS = 1.0        # how many seconds of a file are read before they're needed
const WEB_PACKETS = 20.0   # and of a web address, since a network has slow moments
const MOST_PACKETS = 80_000_000    # and how many bytes, at the most
const SHOTS = 96_000_000           # the most bytes of pictures that wait to be shown, and the most that the trail has
const TRAIL = 48_000_000
const SOUND_AHEAD = 0.5    # how many seconds of sound are decoded before they're needed
const SOUND_BEHIND = 3.0   # and kept after they've played
const FAR_SOUND = 30.0     # sound this far on is decoded to. It takes a few ms.
const REST = 10.0          # a stopped file rests this long after a player last drew it
const WEB_REST = 60.0

"A picture that's ready to show, from the time `at` on. `order` is the place in the file that it was made for."
struct Shot
  image::Ptr{Skia.sk_image_t}
  at::Float64
  order::Int
end

"A picture as the decoder gave it, for the times from `at` to `stop`"
struct Raw
  frame::Handle
  at::Float64
  stop::Float64
end

"""
One thing in the line from the reader: a packet, or a mark. `:start` says that
what follows is from another place in the file, `:jump` that some packets were
left out, and `:finish` that a round of the file is over.
"""
struct Item
  mark::Symbol
  packet::Handle
  pass::Int          # which round of the file it's from, for one that loops. The first is 0.
  at::Float64
  long::Float64
  key::Bool          # a decoder can start from it
  bytes::Int
end

"The packets that wait for a task"
mutable struct Line
  items::Vector{Item}
  bytes::Int
  long::Float64      # how many seconds of the file they are
  used::Bool         # does a task take them?
end
Line() = Line(Item[], 0, 0.0, false)

add!(l::Line, i::Item) = (push!(l.items, i); l.bytes += i.bytes; l.long += i.long; nothing)
take!(l::Line) = (i = popfirst!(l.items); l.bytes -= i.bytes; l.long = isempty(l.items) ? 0.0 : l.long - i.long; i)
empty_line!(l::Line) = (foreach(i -> free_packet!(i.packet), l.items); empty!(l.items); l.bytes = 0; l.long = 0.0; nothing)

"What the three tasks of a file share, and what's known of the file"
mutable struct Film
  path::String
  from::Float64                # the part that plays. `to` is Inf for the end of the file.
  to::Float64
  given::Float64               # how long the file is, as the one who made the Playback said, or 0
  loop::Bool
  muted::Bool
  lock::ReentrantLock
  news::Threads.Condition      # something here changed
  run::Int                     # the tasks that run now have this number. It's 0 while the file rests.
  runs::Int
  stop::Base.RefValue{Cint}    # not 0 makes FFmpeg stop waiting
  task::Union{Task,Nothing}
  # What's known of the file
  state::Int                   # 0 while it's being opened, 1 once it can play, and 2 when it can't
  problem::String
  duration::Float64
  size::NTuple{2,Float64}
  step::Float64                # how long each picture shows
  turn::Int
  has_video::Bool
  has_sound::Bool
  growing::Bool                # it's a stream that's still being made
  # What was asked for
  order::Int
  target::Float64              # the place in the file that the last order asked for
  going::Bool                  # it should play
  speed::Float64
  volume::Float64
  want::Union{Nothing,NTuple{2,Int}}   # how big the pictures should be, once `watch!` has asked for them
  # The clock
  running::Bool                # it goes on by itself since `since`
  base::Float64                # what it said then
  since::UInt64
  pace::Float64
  limit::Float64               # it goes no further than the sound that the speaker has, so a stuck speaker stops it
  # Between the tasks
  video::Line
  sound::Line
  asked::Int                   # the order that a task asked the reader about, since it can't go there by itself
  answered::Int                # and the one that the reader has dealt with
  move::Bool                   # the sound has to come from another place, whatever the pictures need
  moved::Int                   # the last order that the reader went somewhere else in the file for
  trail::Float64               # the time of the first picture of the trail, and where the last one ends
  decoded::Float64
  kept_sound::Float64          # the time of the first of the sound that's kept
  back::Int                    # how many times the reader went further back, since the file's own list was wrong
  shots::Vector{Shot}
  pictured::Int                # the order whose first picture is ready
  shown::Int                   # the order whose first picture was given to the window
  latest::Float64              # the time of the last picture that the window was given
  over::Bool                   # the last picture of the file is made
  missed::Int                  # pictures that came too late to show
end

Film(path, from, to, given, loop, muted) = begin
  l = ReentrantLock()
  Film(path, from, to, given, loop, muted, l, Threads.Condition(l), 0, 0, Ref{Cint}(0), nothing,
       0, "", 0.0, (0.0, 0.0), 1 / 30, 0, false, false, false, 1, from, false, 1.0, 1.0, nothing,
       false, from, 0, 1.0, Inf, Line(), Line(), 0, 0, false, 0, Inf, -Inf, Inf, 0, Shot[], 0, 0, 0.0, false, 0)
end

# --- the clock. Each of these is for a task that has the lock. ---------------------------

"Nanoseconds that stand still while the computer sleeps, so that a film doesn't go on then. Windows counts that time in its other clock."
ticks() = Sys.iswindows() ? (t = Ref{UInt64}(0); @ccall("kernelbase".QueryUnbiasedInterruptTimePrecise(t::Ref{UInt64})::Cvoid); 100t[]) : time_ns()

"The time of the file now. In a file that loops it goes on past the end."
now(s::Film) = s.running ? min(s.base + (ticks() - s.since) / 1e9 * s.pace, max(s.limit, s.base)) : s.base
"Set the clock to `t`, and have it go on from there or not"
set!(s::Film, t, running) = (s.base = t; s.since = ticks(); s.running = running; nothing)
"Where the part that plays ends"
stop_of(s::Film) = s.duration > 0 ? min(s.to, s.duration) : s.to
"How long one round of a file that loops is"
lap(s::Film) = (l = stop_of(s) - s.from; isfinite(l) && l > 0 ? l : 0.0)

"The time in the file for the time `t` of the clock"
in_file(s::Film, t) = begin
  stop = stop_of(s)
  s.loop && t >= stop && lap(s) > 0 ? s.from + mod(t - s.from, lap(s)) : min(t, stop)
end

"Stop the film when it's at its end"
settle!(s::Film) = begin
  s.going && !s.loop && s.state == 1 && now(s) >= stop_of(s) || return
  s.going = false
  set!(s, stop_of(s), false)
  notify(s.news)
end

"Start the clock of a film that has no sound to go by, once its first pictures are ready"
start_clock!(s::Film) = begin
  s.going && !s.running && !s.has_sound && s.state == 1 || return
  waits = s.video.used && !s.over && (s.pictured != s.order || (isweb(s.path) && length(s.shots) < 2))
  waits || (s.pace = s.speed; set!(s, s.base, true))
  nothing
end

# --- reading ---------------------------------------------------------------------------------

"Should the reader read on? `video` and `sound` say whether this round of the file has more of each."
hungry(s::Film, video, sound) = begin
  s.video.bytes + s.sound.bytes < MOST_PACKETS || return false
  most = isweb(s.path) ? WEB_PACKETS : PACKETS
  (video && s.video.used && s.video.long < most) || (sound && s.sound.used && s.sound.long < most)
end

"Open the file of `s`, and read it for as long as the run `run` is the one that goes"
read_on!(s::Film, run::Int, stop, before) = begin
  before === nothing || try wait(before) catch end   # the tasks of the run before give back what they have
  f = open_file(s.path; growing=s.given > 0, stop)
  if f isa String
    lock(s.lock) do
      s.run == run && (s.state = 2; s.problem = f; s.going = false; s.running = false; notify(s.news))
    end
    return
  end
  tasks = Task[]
  packet = new_packet()
  s.muted && f.sound >= 0 && mark!(stream(f, f.sound), STREAM.discard, SKIP_ALL)
  try
    lock(s.lock) do
      s.size, s.step, s.turn, s.has_video, s.has_sound = f.size, f.step, f.turn, f.video >= 0, f.sound >= 0 && !s.muted
      # A stream that's still being made says how long it is so far, and the one who made the Playback knows better
      s.growing = s.given > 0 && isweb(s.path) && (f.duration == 0 || f.duration < s.given - 5)
      s.duration = s.growing || f.duration == 0 ? s.given : f.duration
      s.asked = s.answered = s.back = 0
      s.move, s.moved = false, 0
      s.trail, s.decoded, s.kept_sound = Inf, -Inf, Inf
      s.pictured = 0
      s.over = false
      s.video, s.sound = Line(), Line()
      s.run == run && (s.state = 1)
      notify(s.news)
    end
    read_packets!(s, run, f, packet, tasks)
  catch e
    lock(s.lock) do
      s.run == run && (s.state = 2; s.problem = sprint(showerror, e); s.going = false; s.running = false; notify(s.news))
    end
    @error "A file stopped playing" s.path exception=(e, catch_backtrace())
  finally
    lock(() -> notify(s.news), s.lock)
    foreach(t -> try wait(t) catch end, tasks)
    free_packet!(packet)
    lock(s.lock) do
      empty_line!(s.video)
      empty_line!(s.sound)
    end
    close(f)
  end
  nothing
end

read_packets!(s::Film, run, f::File, packet, tasks) = begin
  pass, fresh = 0, true          # which round this is, and has nothing been read yet?
  more = [f.video >= 0, f.sound >= 0]   # has this round more of the video, and of the sound?
  seen, last = 0, 0.0            # how many packets this round had, and where the last one ends
  limit, tries = Inf, 0          # the latest time in the file that a search for this place starts from, and how many times it has been made earlier
  first_key, moved_for = false, 0   # is the next packet of the video the first one of a new place, and what order is that place from?
  mark(m) = foreach(l -> l.used && add!(l, Item(m, C_NULL, pass, 0.0, 0.0, false, 0)), (s.video, s.sound))
  while true
    job = lock(s.lock) do
      while true
        s.run == run || return :quit
        s.has_video && s.want !== nothing && !s.video.used && return :video
        s.has_sound && (s.going || s.video.used) && !s.sound.used && return :sound
        (s.asked > s.answered || s.move) && return :move
        (s.video.used || s.sound.used) && any(more) && hungry(s, more...) && return :read
        wait(s.news)
      end
    end
    if job == :quit
      return
    elseif job == :video || job == :sound
      # A task starts the first time that there's something for it to do. It asks for its place in the file.
      line, work = job == :video ? (s.video, show_on!) : (s.sound, sound_on!)
      lock(s.lock) do
        line.used = true
        # When the other one has started already, both start again from the time that it is now
        fresh || (s.order += 1; s.target = in_file(s, now(s)); set!(s, s.target, false))
        s.asked = s.order
      end
      push!(tasks, Threads.@spawn :default guarded(() -> work(s, run, f), s, run))
    elseif job == :move
      t, order, goes_on = lock(s.lock) do
        stay = fresh ? s.target <= 0.05 : !s.move && carries_on(s, f)
        s.move = false
        (s.target, s.order, stay)
      end
      # How much further back to go, when the first picture that came from there was after the one that's wanted
      extra = s.back == 0 ? 0.0 : 0.5 * 4.0^s.back
      order == moved_for || ((limit, tries) = (Inf, 0))
      moved_for = order
      moved = !goes_on && seek_file!(f, min(t, limit) - extra)
      first_key = moved
      lock(s.lock) do
        if moved || fresh
          empty_line!(s.video)
          empty_line!(s.sound)
          pass = 0
          mark(:start)
          s.moved = order
          more .= (f.video >= 0, f.sound >= 0)
          seen, last = 0, 0.0
        end
        s.answered = order
        notify(s.news)
      end
      fresh = false
    else
      err = @ff av_read_frame(f.format::Handle, packet::Handle)::Cint
      if err == AGAIN
        sleep(0.01)
        continue
      elseif err >= 0
        i = Int(look(packet, PACKET.stream))
        video = i == f.video
        (video ? more[1] && s.video.used : more[2] && i == f.sound && s.sound.used) || (@ff av_packet_unref(packet::Handle)::Cvoid; continue)
        dts, pts = look(packet, PACKET.dts), look(packet, PACKET.pts)
        at = seconds(f, i, pts == NO_TIME ? (dts == NO_TIME ? round(Int64, 0) : dts) : pts)
        long = look(packet, PACKET.duration)
        long = long > 0 ? seconds(f, i, long) + f.start : video ? f.step : 0.0
        if video && first_key
          # A file lists where its pictures are by when they're decoded. So the one that it gives can show after the
          # place that's wanted, and those that show before it need an earlier one.
          first_key = false
          sent = dts == NO_TIME ? at : seconds(f, i, dts)
          if at > s.target + 1e-4 && sent > s.step && tries < 4
            tries += 1
            limit = min(limit, sent - 0.001)
            @ff av_packet_unref(packet::Handle)::Cvoid
            lock(() -> (s.move = true), s.lock)
            continue
          end
        end
        if (dts == NO_TIME ? at : seconds(f, i, dts)) >= s.to
          more[video ? 1 : 2] = false   # the rest is after the part that plays
          @ff av_packet_unref(packet::Handle)::Cvoid
        else
          seen += 1
          last = max(last, at + long)
          own = new_packet()
          @ff av_packet_move_ref(own::Handle, packet::Handle)::Cvoid
          lock(s.lock) do
            line = video ? s.video : s.sound
            add!(line, Item(:packet, own, pass, at + pass * lap(s), long, look(own, PACKET.flags) & KEY != 0, look(own, PACKET.size)))
            video && behind!(s)
            notify(s.news)
          end
        end
        used = (s.video.used && more[1], s.sound.used && more[2])
        any(used) && continue
      end
      # This round is over
      lock(s.lock) do
        # A file that only guessed how long it is knows now
        (f.guessed || s.duration == 0) && !s.growing && err < 0 && last > 0 && (s.duration = last; f.guessed = false)
        mark(:finish)
        notify(s.news)
      end
      if s.loop && seen > 0 && lap(s) > 0 && seek_file!(f, s.from)
        pass += 1
        more .= (f.video >= 0, f.sound >= 0)
        seen = 0
      else
        more .= false
      end
    end
  end
end

"""
Is the place that was asked for a little further on than the last picture that
was decoded, with no better place between them to start from? Then the tasks go
on to it from where they are.
"""
carries_on(s::Film, f::File) = begin
  t = s.target
  s.sound.used && !(s.kept_sound <= t <= s.kept_sound + FAR_SOUND) && return false
  s.video.used || return true
  s.trail <= t || return false
  s.back > 0 && return false
  t <= s.decoded && return true
  key = start_before(f, t)
  key === nothing ? t < s.decoded + 1.5 : key <= s.decoded
end

"Leave out the packets of the video that are long past, when the pictures are far behind the clock or nobody takes them"
behind!(s::Film) = begin
  s.running && s.video.long > 2PACKETS && s.decoded < now(s) - 0.5 || return
  items = s.video.items
  i = findlast(i -> i.key && i.at <= now(s), items)
  (i === nothing || i <= 2) && return
  for x in items[1:i-1]
    free_packet!(x.packet)
    s.video.bytes -= x.bytes
    s.video.long -= x.long
  end
  deleteat!(items, 1:i-1)
  pushfirst!(items, Item(:jump, C_NULL, items[1].pass, 0.0, 0.0, false, 0))
  nothing
end

"Run `f`, a task of `s`, and stop the film when it goes wrong"
guarded(f, s::Film, run) = begin
  try
    f()
  catch e
    lock(s.lock) do
      s.run == run && (s.state = 2; s.problem = sprint(showerror, e); s.going = false; s.running = false; notify(s.news))
    end
    @error "A file stopped playing" s.path exception=(e, catch_backtrace())
  end
  nothing
end

# --- the pictures ------------------------------------------------------------------------------

"How many pictures wait to be shown: a few while it plays, and the next one while it's stopped"
most_shots(s::Film) = s.going ? clamp(SHOTS ÷ (4 * s.want[1] * s.want[2]), 3, 8) : 1

"Make the pictures of the film, a few before they're needed"
show_on!(s::Film, run, f::File) = begin
  d = decoder(f, f.video, threads_for(f.raw))
  if d == C_NULL
    # Nothing can decode the pictures. The sound plays.
    lock(s.lock) do
      s.video.used = s.has_video = false
      s.size = (0.0, 0.0)
      empty_line!(s.video)
      s.over = true
      start_clock!(s)
      notify(s.news)
    end
    return
  end
  painter = Painter(f.raw[1] * f.raw[2] > 1920 * 1088 ? 4 : 2)
  trail = Raw[]
  most = clamp(TRAIL ÷ (2 * f.raw[1] * f.raw[2] + 1), 4, 24)
  at, order, pass = 1, 0, 0        # the next picture of the trail to show, the order that's being done, and the round
  waiting, ended = false, false    # for the reader to go somewhere, and has the file no more pictures?
  skips = SKIP_NONE
  whole = -Inf                     # pictures were left out before this time, so the trail is no use there
  painted = UInt64(0)              # when the last picture was made
  free_trail!() = (foreach(r -> free_frame!(r.frame), trail); empty!(trail); at = 1)
  try
    while true
      item, raw, size, sought = nothing, nothing, (0, 0), false
      job = lock(s.lock) do
        while true
          s.run == run || return :quit
          if order != s.order
            order = s.order
            ended && (s.over = false)
            i = findlast(r -> r.at <= s.target + 1e-4, trail)
            if i !== nothing && s.target >= whole && (i < length(trail) || ended || trail[i].stop > s.target + 1e-4) && !(s.sound.used && s.target < s.kept_sound)
              at, waiting = i, false
            else
              waiting = true
              s.asked = max(s.asked, order)
              notify(s.news)
            end
          end
          if waiting
            s.answered >= order || (wait(s.news); continue)
            waiting = false
            # The pictures of the old place are no use at the new one
            s.moved == order && (free_trail!(); s.trail = Inf; s.decoded = -Inf; ended = false)
          end
          finding = s.pictured != order
          if at <= length(trail)
            r, next = trail[at], at < length(trail) ? trail[at+1] : nothing
            if next !== nothing && next.at <= s.target + 1e-4
              at += 1
              continue
            end
            if !finding || next !== nothing || ended || r.stop > s.target + 1e-4
              late = now(s) - r.stop
              if !finding && s.running && late > 0.03 && (next !== nothing || !isempty(s.video.items)) && time_ns() - painted < 250_000_000
                s.missed += 1
                at += 1
                continue
              end
              skips = s.running && late > 0.15 ? SKIP_LOOSE : SKIP_NONE
              if finding || length(s.shots) < most_shots(s)
                raw, size, sought = r, s.want, finding
                at += 1
                return :paint
              end
              # Nobody takes the pictures, as when the window is behind another. The old ones make room for the new.
              if s.running && length(s.shots) > 1 && s.shots[2].at < now(s) - 0.25
                Skia.sk_image_unref(popfirst!(s.shots).image)
                continue
              end
              s.running ? wait_most(s, 0.25) : wait(s.news)
              continue
            end
          end
          if !isempty(s.video.items)
            item = take!(s.video)
            notify(s.news)
            return :decode
          end
          if ended && !s.over
            s.over = true
            if finding
              # It's past the last picture, which goes on showing
              isempty(trail) || (raw = trail[end]; size = s.want; sought = true; at = length(trail) + 1; return :paint)
              s.pictured = order
            end
            start_clock!(s)
            notify(s.news)
          end
          # The file comes slower than it plays. The clock waits for it.
          if s.running && !s.sound.used && !ended && isempty(s.shots) && s.decoded < now(s)
            set!(s, max(s.base, s.decoded), false)
          end
          wait(s.news)
        end
      end
      if job == :quit
        break
      elseif job == :paint
        image = paint(painter, raw.frame, size...; bright=f.bright)
        painted = time_ns()
        lock(s.lock) do
          image == NO_IMAGE && (s.pictured = order; notify(s.news); return)
          if order == s.order
            # What's left of an older place goes
            foreach(x -> x.order == order || Skia.sk_image_unref(x.image), s.shots)
            filter!(x -> x.order == order, s.shots)
            push!(s.shots, Shot(image, raw.at, order))
            s.pictured = order
          elseif sought && isempty(s.shots)
            # The person has dragged on meanwhile. They see this one until the next is ready.
            push!(s.shots, Shot(image, raw.at, order))
          else
            Skia.sk_image_unref(image)
          end
          start_clock!(s)
          notify(s.news)
        end
      else
        if item.mark == :packet
          pass = item.pass
          # On the way to a place, the pictures that no other one needs are left out. So they are when it's too slow.
          far = lock(() -> s.pictured != s.order && item.at + 0.25 < s.target, s.lock)
          mark!(d, DECODER.skip, far ? SKIP_LOOSE : skips)
          (far || skips != SKIP_NONE) && (whole = max(whole, item.at + f.step))
          decode!(d, item.packet)
          free_packet!(item.packet)
        elseif item.mark == :start
          restart!(d)
          free_trail!()
          ended, pass, skips, whole = false, 0, SKIP_NONE, -Inf
          lock(() -> (s.trail = Inf; s.decoded = -Inf; s.over = false), s.lock)
        elseif item.mark == :jump
          restart!(d)
        else
          decode!(d, C_NULL)
        end
        fresh = new_frame()
        while take_frame!(d, fresh)
          round = pass * lap(s)
          t = time_of(f, f.video, fresh, isempty(trail) ? 0.0 : trail[end].stop - round)
          stop = t + length_of(f, f.video, fresh)
          if t >= s.to || (pass > 0 && stop <= s.from)
            @ff av_frame_unref(fresh::Handle)::Cvoid
            continue
          end
          push!(trail, Raw(fresh, t + round, stop + round))
          fresh = new_frame()
          while length(trail) > most && at > 2
            free_frame!(popfirst!(trail).frame)
            at -= 1
          end
        end
        free_frame!(fresh)
        if item.mark == :finish
          restart!(d)
          ended = !s.loop || lap(s) <= 0
        end
        lock(s.lock) do
          isempty(trail) && return
          s.trail, s.decoded = max(trail[1].at, whole), trail[end].stop
          # The place that the file's list gave was after the picture that's wanted. The reader goes further back.
          if item.mark == :packet && s.pictured != order && order == s.order && length(trail) == 1 && trail[1].at > s.target + 0.01 && s.back < 3 && s.target > 0.01
            s.back += 1
            s.asked = max(s.asked, s.order)
            s.answered = s.order - 1
            waiting = true
            notify(s.news)
          elseif !isempty(trail) && trail[1].at <= s.target + 0.01
            s.back = 0
          end
        end
      end
    end
  finally
    free_trail!()
    free_decoder!(d)
    close(painter)
    lock(s.lock) do
      foreach(x -> Skia.sk_image_unref(x.image), s.shots)
      empty!(s.shots)
    end
  end
  nothing
end

"Wait for news, for `seconds` at the most"
wait_most(s::Film, seconds) = begin
  timer = Timer(_ -> lock(() -> notify(s.news), s.lock), seconds)
  try wait(s.news) finally close(timer) end
  nothing
end

# --- the sound -----------------------------------------------------------------------------------

"Sound at another speed, with each voice at its own pitch. FFmpeg's `atempo` makes it."
mutable struct Stretch
  graph::Handle
  source::Handle
  sink::Handle
  speed::Float64
  from::Float64            # the time of the first sound that it was given
  given::Int               # how many frames of it has been taken
  made::Vector{Float32}    # what it has made and nobody has taken
  over::Bool               # it has been told that no more comes
end

Stretch(speed, from) = begin
  g = @ff avfilter_graph_alloc()::Handle
  # One atempo goes down to half the speed, so a slower one is made of several
  steps, left = String[], speed
  while left < 0.5
    push!(steps, "atempo=0.5")
    left *= 2
  end
  push!(steps, "atempo=$left")
  text = "abuffer=time_base=1/$RATE:sample_rate=$RATE:sample_fmt=flt:channel_layout=stereo," * join(steps, ',') * ",aformat=sample_fmts=flt:channel_layouts=stereo,abuffersink"
  ins, outs = Ref{Handle}(C_NULL), Ref{Handle}(C_NULL)
  err = @ff avfilter_graph_parse2(g::Handle, text::Cstring, ins::Ref{Handle}, outs::Ref{Handle})::Cint
  err >= 0 && (err = @ff avfilter_graph_config(g::Handle, C_NULL::Handle)::Cint)
  part(name) = @ff avfilter_graph_get_filter(g::Handle, name::Cstring)::Handle
  n = length(steps)
  x = finalizer(close, Stretch(g, err < 0 ? C_NULL : part("Parsed_abuffer_0"), err < 0 ? C_NULL : part("Parsed_abuffersink_$(n + 2)"), speed, from, 0, Float32[], false))
  (x.source == C_NULL || x.sink == C_NULL) && (close(x); error("FFmpeg can't play sound at another speed: $(reason(err))"))
  x
end
Base.close(x::Stretch) = (x.graph == C_NULL || @ff avfilter_graph_free(Ref(x.graph)::Ref{Handle})::Cvoid; x.graph = C_NULL; nothing)

"Give the stretch `n` frames of `ring`, from the frame `at` on, or tell it that no more comes when n is 0"
stretch!(x::Stretch, ring, at, n) = begin
  if n == 0
    x.over || @ff av_buffersrc_add_frame(x.source::Handle, C_NULL::Handle)::Cint
    x.over = true
  else
    frame = new_frame()
    mark!(frame, FRAME.format, FLOATS)
    mark!(frame, FRAME.samples, n)
    mark!(frame, FRAME.rate, RATE)
    mark!(frame, FRAME.channels, STEREO)
    if (@ff av_frame_get_buffer(frame::Handle, 0::Cint)::Cint) >= 0
      GC.@preserve ring unsafe_copyto!(Ptr{Float32}(look(frame, FRAME.data)), pointer(ring, 2at + 1), 2n)
      @ff av_buffersrc_add_frame(x.source::Handle, frame::Handle)::Cint
    end
    free_frame!(frame)
  end
  out = new_frame()
  while (@ff av_buffersink_get_frame(x.sink::Handle, out::Handle)::Cint) >= 0
    m = 2 * Int(look(out, FRAME.samples))
    was = length(x.made)
    resize!(x.made, was + m)
    unsafe_copyto!(pointer(x.made, was + 1), Ptr{Float32}(look(out, FRAME.data)), m)
    @ff av_frame_unref(out::Handle)::Cvoid
  end
  free_frame!(out)
  nothing
end

"A part of the sound that the speaker was given: its first frame there, the time of the film that it's from, and its speed"
struct Part
  first::Int
  at::Float64
  speed::Float64
end

"What the task of the sound keeps to itself"
mutable struct Mouth
  ring::Vector{Float32}        # the sound around now: two samples for each frame, and RATE frames for a second
  from::Float64                # the time of its first frame, or NaN before the first has come
  start::Float64               # the time that was asked for
  fed::Int                     # how many of its frames the speaker was given, or are before the time that it starts from
  gap::Int                     # frames of silence to add before what comes next
  later::Vector{Float32}       # what comes after the gap
  out::Union{Nothing,Speaker}
  opening::Union{Nothing,Task} # opens a speaker, which a sound system that doesn't answer can hold up
  tried::Float64               # when it last looked for a speaker
  played::Int                  # how much the speaker had played when that last changed
  moved::Float64               # and when that was
  looked::Float64              # when it last looked at how the speaker gets on
  given::Int                   # how many frames the speaker has been given since it was last hushed
  parts::Vector{Part}
  stretch::Union{Nothing,Stretch}
  gain::Float32                # how loud the last frame was played
  piece::Vector{Float32}
end
Mouth() = Mouth(Float32[], NaN, 0.0, 0, 0, Float32[], nothing, nothing, 0.0, 0, 0.0, 0.0, 0, Part[], nothing, 0f0, Float32[])

frames(m::Mouth) = length(m.ring) ÷ 2
ends(m::Mouth) = isnan(m.from) ? m.start : m.from + frames(m) / RATE
"Forget all the sound, and start at the time `t`. What comes from a little before it is kept, for a step back."
clear!(m::Mouth, t) = (empty!(m.ring); empty!(m.later); m.gap = 0; m.from = NaN; m.start = t; quiet!(m, t))
"Have the speaker drop what it hasn't played, and go on from the time `t` the next time"
quiet!(m::Mouth, t) = begin
  m.out === nothing || hush!(m.out)
  m.given = 0
  empty!(m.parts)
  m.stretch === nothing || (close(m.stretch); m.stretch = nothing)
  m.fed = isnan(m.from) ? 0 : max(0, round(Int, (t - m.from) * RATE))
  m.gain = 0f0
  m.played, m.moved = 0, time()
  nothing
end
"Give the speaker back to the system"
shut!(m::Mouth) = begin
  m.out === nothing || close(m.out)
  late = m.opening
  if late !== nothing
    istaskdone(late) || (stuck[] = time() + 60)
    Threads.@spawn :default close(fetch(late))
  end
  m.out = m.opening = nothing
  nothing
end

const SLOW_SPEAKER = 0.7   # how many seconds the film waits for a speaker to open. It starts in silence after that, and the sound joins it.
const STUCK_SPEAKER = 2.0  # and for one to play the sound that it was given
# Until when a speaker that took sound and played none of it is left alone
const stuck = Ref(0.0)

"Find a speaker when there's none, and swap one that doesn't work for silence. `from` is the time of the film to go on from."
find_speaker!(m::Mouth, from) = begin
  swap(new) = (m.out === nothing || (quiet!(m, from()); close(m.out)); m.out = new; quiet!(m, from()))
  # After a time without a look, as when the computer slept, the speaker has as long as before to play something
  time() - m.looked > 0.5 && (m.moved = time())
  m.looked = time()
  if m.out !== nothing && broken(m.out)
    # It was unplugged. The film goes on in silence, and looks for another.
    swap(Silence(true))
    m.tried = time()
  elseif m.out !== nothing && real_speaker(m.out) && m.given > m.played && time() - m.moved > STUCK_SPEAKER
    swap(Silence())
    stuck[] = time() + 60
  end
  if m.opening === nothing && (m.out === nothing || (m.out isa Silence && m.out.lost && time() - m.tried > 2))
    m.tried = time()
    time() < stuck[] && m.out === nothing && return swap(Silence())
    m.opening = Threads.@spawn :default speaker()
  end
  m.opening === nothing && return
  m.out === nothing && timedwait(() -> istaskdone(m.opening), SLOW_SPEAKER; pollint=0.002)
  if istaskdone(m.opening)
    new = fetch(m.opening)
    m.opening = nothing
    m.out === nothing || real_speaker(new) ? swap(new) : close(new)
  elseif m.out === nothing
    swap(Silence(true))
  end
  nothing
end

"The time of the film that the frame `n` of what the speaker was given is from, and the speed it's played at"
time_at(m::Mouth, n) = begin
  i = something(findlast(p -> p.first <= n, m.parts), 1)
  p = m.parts[i]
  deleteat!(m.parts, 1:i-1)
  (p.at + (n - p.first) / RATE * p.speed, p.speed)
end

"Put the sound `samples`, which starts at the time `t`, where it goes in the ring. None of it goes past `stop`."
lay!(m::Mouth, samples, t, stop) = begin
  n = length(samples) ÷ 2
  stop < t + n / RATE && (n = max(0, round(Int, (stop - t) * RATE)))
  n == 0 && return
  if isnan(m.from)
    m.from = clamp(t, m.start - SOUND_BEHIND, m.start)
    m.fed = round(Int, (m.start - m.from) * RATE)
  end
  off = round(Int, (t - ends(m)) * RATE)
  skip = off < -RATE ÷ 50 ? min(n, -off) : 0   # what's before the place that it starts at, or is there already
  if off > RATE ÷ 50
    # A part with no sound, which is added as it's needed
    m.gap = off
    append!(m.later, view(samples, 1:2n))
  else
    append!(m.ring, view(samples, 2skip+1:2n))
  end
  nothing
end

"Play the sound of the film, and have its clock follow the speaker"
sound_on!(s::Film, run, f::File) = begin
  d = decoder(f, f.sound, 1)
  if d == C_NULL
    lock(s.lock) do
      s.sound.used = s.has_sound = false
      empty_line!(s.sound)
      start_clock!(s)
      notify(s.news)
    end
    return
  end
  m, mixer, frame, samples = Mouth(), Mixer(RATE, 2), new_frame(), Float32[]
  order, pass = 0, 0
  lost, ended = true, false     # does it wait for the reader to go to another place, and has the file no more sound?
  next = 0.0                    # the time of a piece that doesn't say its own
  try
    while true
      item = nothing
      job = lock(s.lock) do
        while true
          s.run == run || return :quit
          settle!(s)
          if order != s.order
            order = s.order
            t = s.target
            if !lost && m.from <= t + 0.001 && t <= m.from + FAR_SOUND
              quiet!(m, t)
            else
              # The mark that the sound starts again at is in its line already when the reader went there for the pictures
              lost = true
              s.moved == order || (s.move = true)
              notify(s.news)
            end
          end
          left = frames(m) - m.fed
          if left < SOUND_AHEAD * RATE && m.gap > 0
            # The silence before a later part of the sound
            n = min(m.gap, RATE ÷ 4)
            append!(m.ring, zeros(Float32, 2n))
            (m.gap -= n) == 0 && (append!(m.ring, m.later); empty!(m.later))
            continue
          end
          if (lost || left < SOUND_AHEAD * RATE) && !isempty(s.sound.items)
            item = take!(s.sound)
            notify(s.news)
            return :decode
          end
          # It starts once it has a little to go on with, and the first picture is there
          enough = m.given > 0 || ended || left > 0.1RATE || m.gap > 0
          s.going && !lost && enough && (!s.video.used || s.pictured == order || s.over) && return :play
          m.out === nothing || return :hush
          wait(s.news)
        end
      end
      if job == :quit
        break
      elseif job == :decode
        if item.mark == :start
          restart!(d)
          close(mixer)
          t = lock(() -> s.target, s.lock)
          # After a step back, the sound that's kept goes on from there, and only the pictures needed the reader to go
          # back. What comes now is in the ring already, for a while, and `lay!` leaves that out.
          lost && clear!(m, t)
          lost, ended, pass, next = false, false, 0, t
        elseif item.mark == :finish
          lost || decode!(d, C_NULL)
        elseif lost
          free_packet!(item.packet)
          continue
        else
          pass = item.pass
          decode!(d, item.packet)
          free_packet!(item.packet)
        end
        while take_frame!(d, frame)
          t = time_of(f, f.sound, frame, next)
          empty!(samples)
          n = mix!(mixer, samples, frame)
          @ff av_frame_unref(frame::Handle)::Cvoid
          next = t + n / RATE
          lay!(m, samples, t + pass * lap(s), s.loop || isfinite(s.to) ? stop_of(s) + pass * lap(s) : Inf)
        end
        if item.mark == :finish && !lost
          empty!(samples)
          mix!(mixer, samples, C_NULL) > 0 && lay!(m, samples, next + pass * lap(s), s.loop || isfinite(s.to) ? stop_of(s) + pass * lap(s) : Inf)
          restart!(d)
          ended = !s.loop || lap(s) <= 0
        end
        # A few seconds of what has played are kept, for a step back
        extra = min(m.fed - round(Int, SOUND_BEHIND * RATE), frames(m))
        if extra > RATE
          deleteat!(m.ring, 1:2extra)
          m.from += extra / RATE
          m.fed -= extra
        end
        lock(() -> (s.kept_sound = lost || isnan(m.from) ? Inf : m.from), s.lock)
      elseif job == :hush
        quiet!(m, lock(() -> (s.limit = Inf; s.base), s.lock))
        shut!(m)
      else
        play_sound!(s, m, run, order, ended)
        sleep(0.01)
      end
    end
  finally
    shut!(m)
    m.stretch === nothing || close(m.stretch)
    close(mixer)
    free_frame!(frame)
    free_decoder!(d)
  end
  nothing
end

"Give the speaker what it has room for, and set the clock to what it has played"
play_sound!(s::Film, m::Mouth, run, order, ended) = begin
  find_speaker!(m, () -> lock(() -> now(s), s.lock))
  speed, loud = s.speed, Float32(s.volume)
  # A new speed starts after what the speaker has already
  if m.stretch !== nothing && m.stretch.speed != speed
    x = m.stretch
    m.fed = max(0, round(Int, (x.from + x.given / RATE * x.speed - m.from) * RATE))
    close(x)
    m.stretch = nothing
  end
  space = room(m.out)
  while space >= RATE ÷ 200
    n, t = min(space, RATE ÷ 50), ends(m) + (m.fed - frames(m)) / RATE
    if speed == 1
      n = min(n, frames(m) - m.fed)
      n > 0 || break
      resize!(m.piece, 2n)
      copyto!(m.piece, 1, m.ring, 2m.fed + 1, 2n)
      m.fed += n
    else
      m.stretch === nothing && (m.stretch = Stretch(speed, t))
      x = m.stretch
      while length(x.made) < 2n && !x.over
        left = min(frames(m) - m.fed, 1024)
        left <= 0 && !ended && break
        left = max(left, 0)
        stretch!(x, m.ring, m.fed, left)
        m.fed += left
      end
      n = min(n, length(x.made) ÷ 2)
      n > 0 || break
      resize!(m.piece, 2n)
      copyto!(m.piece, 1, x.made, 1, 2n)
      deleteat!(x.made, 1:2n)
      t = x.from + x.given / RATE * speed
      x.given += n
    end
    # The volume changes over the length of the piece, since a jump makes a click
    for i in 1:n
      g = m.gain + (loud - m.gain) * Float32(i / n)
      m.piece[2i-1] *= g
      m.piece[2i] *= g
    end
    m.gain = loud
    push!(m.parts, Part(m.given, t, speed))
    give!(m.out, m.piece, n)
    m.given += n
    space -= n
  end
  played = m.given == 0 ? 0 : heard(m.out)
  played == m.played || ((m.played, m.moved) = (played, time()))
  lock(s.lock) do
    (s.run == run && s.order == order && s.going) || return
    if m.given == 0
      # There's no sound left. The film goes on by the computer's clock.
      ended && !s.running && (s.pace = speed; set!(s, s.base, true))
      ended && (s.pace = speed)
    elseif played > 0 && played < m.given
      t, pace = time_at(m, played)
      wrong = t - now(s)
      s.pace = pace
      # The speaker's count goes in steps, so the clock follows it slowly, unless it's far off
      set!(s, !s.running || abs(wrong) > 0.2 ? t : now(s) + 0.08wrong, true)
    elseif played == m.given && !ended && m.fed >= frames(m)
      # The file comes slower than it plays. The clock waits for it.
      set!(s, ends(m), false)
      quiet!(m, s.base)
    elseif played == m.given && ended
      s.pace = speed
      s.running || set!(s, s.base, true)
    end
    given = m.given == 0 ? nothing : m.parts[end]
    s.limit = ended || given === nothing ? Inf : given.at + (m.given - given.first) / RATE * given.speed
    settle!(s)
  end
  nothing
end

# --- a file that plays ------------------------------------------------------------------------------

"A sound or a video file that FFmpeg plays. media_shared.jl says what its fields are."
mutable struct FilePlayback <: Playback
  path::String
  film::Film
  turn::Int
  seen::Float64
  checked::Float64
  missed::Int
  from::Float64
  to::Float64
  speed::Float64
  wanted::Float64
  loop::Bool
  muted::Bool
  autoplay::Bool
  away::Bool
  open::Bool
end

FilePlayback(path::AbstractString; from::Real=0.0, to::Real=Inf, length::Real=0.0, loop::Bool=false, muted::Bool=false, autoplay::Bool=false) = begin
  from, to = max(Float64(from), 0.0), Float64(to)
  s = Film(place_of(path), from, to, max(Float64(length), 0.0), loop, muted)
  p = finalizer(dropped!, FilePlayback(s.path, s, 0, 0.0, 0.0, 0, from, to, 1.0, NaN, loop, muted, autoplay, false, true))
  lock(() -> push!(kept, WeakRef(p)), keeping)
  begin!(s)
  p
end

"Start the tasks of `s`, if it rests"
begin!(s::Film) = lock(s.lock) do
  s.run == 0 && !leaving[] || return
  told[] || (told[] = true; atexit(leave_all!))
  s.run = s.runs += 1
  s.stop = Ref{Cint}(0)
  s.target = in_file(s, s.base)
  set!(s, s.target, false)
  s.order += 1
  run, stop, before = s.run, s.stop, s.task
  # It lets go of itself when it ends. A task keeps what it worked with, which has the task before it, and so on.
  # Julia also can't save a program with a task in it: see the app/build.jl of Ladder.
  s.task = Threads.@spawn :default try
    read_on!(s, run, stop, before)
  finally
    lock(() -> s.task === current_task() && (s.task = nothing), s.lock)
  end
  nothing
end

"End the tasks of `s`, which gives back its memory"
rest!(s::Film) = lock(s.lock) do
  s.run == 0 && return
  set!(s, in_file(s, now(s)), false)
  s.limit = Inf
  s.going = false
  s.run = 0
  s.stop[] = 1
  notify(s.news)
  nothing
end

gone(p::FilePlayback) = !p.open

"Stop it and give its memory back"
close!(p::FilePlayback) = begin
  p.open || return
  p.open = false
  lock(keeping) do
    sounding[] === p && (sounding[] = nothing)
    filter!(q -> q !== p, quiet)
  end
  rest!(p.film)
  nothing
end

"Julia has freed `p`. A finaliser can't wait for a lock, so another task ends the tasks of the film."
dropped!(p::FilePlayback) = begin
  s = p.film
  s.stop[] = 1
  s.run == 0 || Threads.@spawn :default rest!(s)
  nothing
end

ready(p::FilePlayback) = p.open && p.film.state == 1
failed(p::FilePlayback) = !p.open || p.film.state == 2
duration(p::FilePlayback) = ready(p) ? p.film.duration : 0.0
picture_size(p::FilePlayback) = ready(p) ? p.film.size : (0.0, 0.0)
turned(p::FilePlayback) = p.film.turn

Base.position(p::FilePlayback) = ready(p) ? lock(() -> (settle!(p.film); clamp(in_file(p.film, now(p.film)), 0.0, max(p.film.duration, 0.0))), p.film.lock) : 0.0
playing(p::FilePlayback) = p.open && lock(() -> (settle!(p.film); p.film.going), p.film.lock)

pause!(p::FilePlayback) = begin
  p.away = false
  p.open && rate!(p, 0)
  p
end

rate!(p::FilePlayback, r) = begin
  s = p.film
  lock(s.lock) do
    settle!(s)
    if r == 0
      s.going || return
      s.going = false
      t, was = in_file(s, now(s)), now(s)
      set!(s, t, false)
      # In a later round of a file that loops, what's ready is for the times of that round. It starts again from here.
      t == was || (s.order += 1; s.target = t)
    else
      s.sound.used || set!(s, now(s), s.running)
      s.speed = Float64(r)
      s.sound.used || (s.pace = s.speed)
      s.going = true
      s.run == 0 && begin!(s)
      start_clock!(s)
    end
    notify(s.news)
  end
  nothing
end

play!(p::FilePlayback) = lock(() -> invoke(play!, Tuple{Playback}, p), keeping)

"Go to `t` seconds from the start of the file"
go_to!(s::Film, t) = lock(s.lock) do
  s.limit = Inf
  s.order += 1
  s.target = t
  set!(s, t, false)
  foreach(x -> Skia.sk_image_unref(x.image), s.shots)
  empty!(s.shots)
  s.run == 0 && s.going && begin!(s)
  s.run == 0 && s.want !== nothing && begin!(s)
  notify(s.news)
  nothing
end

seek!(p::FilePlayback, t) = begin
  p.open || return p
  ready(p) || (p.film.base = p.film.target = max(Float64(t), 0.0); return p)
  t = clamp(Float64(t), 0.0, max(duration(p), 0.0))
  p.wanted = p.film.growing && t > max(reach(p), position(p)) + 0.5 ? t : NaN
  isnan(p.wanted) && go_to!(p.film, t)
  p
end

reach(p::FilePlayback) = ready(p) ? p.film.duration : 0.0

place!(p::FilePlayback) = begin
  ready(p) || return p
  p.turn = p.film.turn
  isnan(p.wanted) || reach(p) + 0.5 < p.wanted || seek!(p, p.wanted)
  p.autoplay && play!(p)
  p
end

volume!(p::FilePlayback, v) = (p.film.volume = clamp(Float64(v), 0.0, 1.0); p)
volume(p::FilePlayback) = p.open ? p.film.volume : 0.0

watching(p::FilePlayback) = p.film.want !== nothing
watch!(p::FilePlayback, width::Integer=0, height::Integer=0) = begin
  s = p.film
  ready(p) && s.want === nothing && s.has_video || return p
  p.turn = s.turn
  wide, high = s.size
  width > 0 && height > 0 && ((wide, high) = (width, height))
  s.turn in (90, 270) && ((wide, high) = (high, wide))
  lock(s.lock) do
    s.want = (max(1, round(Int, wide)), max(1, round(Int, high)))
    s.run == 0 && begin!(s)
    notify(s.news)
  end
  p
end

picture(p::FilePlayback) = begin
  s = p.film
  p.open && s.want !== nothing || return NO_IMAGE
  lock(s.lock) do
    # It rested before anybody saw it
    s.run == 0 && s.shown != s.order && begin!(s)
    shots = s.shots
    isempty(shots) && return NO_IMAGE
    t = now(s)
    i = findlast(x -> x.at <= t + 0.002, shots)
    # A window that draws as often as the video has pictures finds none of them due in one frame and two in the next,
    # when the two go nearly together. So a picture that isn't half over waits, while the one before it shows.
    i !== nothing && i > 1 && s.running && t < shots[i].at + s.step / 2 && (i -= 1)
    if s.shown != s.order && shots[1].order == s.order
      i = something(i, 1)
      s.shown = s.order
    elseif shots[1].order != s.order
      i = length(shots)
    end
    i === nothing && return NO_IMAGE
    s.running && (s.missed += i - 1)
    for x in 1:i-1
      Skia.sk_image_unref(shots[x].image)
    end
    image = shots[i].image
    s.latest = shots[i].at
    deleteat!(shots, 1:i)
    notify(s.news)
    image
  end
end

# The picture of a new place takes a moment, and so can the last one before a stop. A player asks for frames until it has it.
busy(p::FilePlayback) = begin
  s = p.film
  p.open && s.state == 1 && s.want !== nothing && s.run != 0 && s.has_video || return false
  lock(s.lock) do
    settle!(s)
    s.shown == s.order || return true
    s.going && return false
    isempty(s.shots) ? !s.over && s.latest + 1.5s.step < s.base : s.shots[1].at <= s.base + 1e-4
  end
end

# --- files that nobody shows any more --------------------------------------------------------------------

# The playbacks that are open, and the lock of this list, of `sounding` and of `quiet`. Another thread looks at them.
const kept = WeakRef[]
const keeping = ReentrantLock()
const guarding = Ref(false)

# A built app is a saved image of a process that may have played something
__init__() = (empty!(kept); moment[] = nothing; guarding[] = leaving[] = told[] = false; stuck[] = 0.0; nothing)

# The process ends. What's still at work in FFmpeg then can crash it, so each file stops first.
const leaving = Ref(false)
const told = Ref(false)   # Julia has been asked to call `leave_all!` when it ends

"Stop every file, and wait a moment for their tasks to end"
leave_all!() = begin
  leaving[] = true
  films = Film[p.film for r in copy(kept) for p in (r.value,) if p isa FilePlayback]
  foreach(rest!, films)
  timedwait(() -> all(s -> s.task === nothing || istaskdone(s.task), films), 1.0; pollint=0.005)
  nothing
end

shown!(p::FilePlayback) = begin
  p.seen = time()
  p.away && play!(p)
  p.film.run == 0 || guard!(p)
  p
end

# What the window's thread runs when it has a moment. See `window_is_free!`.
const moment = Ref{Union{Nothing,Task}}(nothing)

"""
Has the window's thread had a moment for something else since the last time
this was asked? It hasn't while it makes a frame, which can take a second when
a big page opens. The players of that window showed nothing meanwhile, and
that's no reason to stop them.
"""
window_is_free!() = begin
  moment[] === nothing || istaskdone(moment[]) || return false
  t = Task(() -> nothing)
  t.sticky = true
  ccall(:jl_set_task_tid, Cint, (Any, Cint), t, 0)
  moment[] = t
  schedule(t)
  MiniFB.looping[] && MiniFB.wake!()
  true
end

"Start to look twice a second for files that nobody shows, if nothing does yet"
guard!(::FilePlayback) = lock(keeping) do
  guarding[] && return
  guarding[] = true
  Threads.@spawn :default try
    while !leaving[]
      sleep(0.5)
      lock(look_round!, keeping) || break
    end
  catch e
    guarding[] = false
    leaving[] || @error "Looking for files that nobody shows went wrong" exception=(e, catch_backtrace())
  end
  nothing
end

"Stop each file that plays and that no player showed since the look before last. Have the ones that are stopped rest. It's false when nothing's left to look at."
look_round!() = begin
  filter!(r -> r.value !== nothing && r.value.open, kept)
  left = false
  free = (sounding[] !== nothing || !isempty(quiet)) && window_is_free!()
  for r in kept
    p = r.value
    p === nothing && continue
    free && playing(p) && missed!(p)
    p.film.run == 0 && continue
    if playing(p)
      left = true
    elseif p.seen > 0
      time() - p.seen > (isweb(p.path) ? WEB_REST : REST) ? rest!(p.film) : (left = true)
    end
  end
  p = sounding[]
  p isa FilePlayback && !playing(p) && (sounding[] = nothing)
  filter!(playing, quiet)
  guarding[] = left
  left
end

export FilePlayback