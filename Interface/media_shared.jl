# What's the same on every system for a file that plays. media_mac.jl plays a
# file with macOS, and media_ffmpeg.jl plays one with FFmpeg's libraries, on
# Windows and on Linux. Each has a kind of `Playback` of its own. media.jl picks
# one of the two, and it's the file to use: this one is only for those three.

"""
A sound or a video file that plays. Each kind has these fields:

  path      the file, or its web address
  from, to  the part of the file that plays, in seconds from its start. `to` is Inf for the end of the file.
  speed     how fast it plays: 1 is as fast as the file was made, and 2 is twice as fast
  loop      it starts again at the start of the part that plays, each time it gets to the end
  muted     it makes no sound, and plays beside the file that does
  autoplay  it plays as soon as it's `ready`. It's false once it has started.
  away      it's muted, and it stopped because no player showed it. It plays on when one shows it again.
  wanted    the time that `seek!` asked for and that can't be gone to yet, in a stream that's still being made. NaN when there's none.
  turn      how far each picture must turn to be upright, in degrees clockwise
  seen      when a player last showed it, or 0 if none has
  checked   what `seen` was, the last time that `missed!` looked
  missed    how many times in a row `missed!` found `seen` as it was
"""
abstract type Playback end

"How loud each of some equal lengths of a sound file is. Each kind has the sum of the samples squared for each length, and how many samples that's the sum of."
abstract type Levels end

"Sound from the microphone, recorded into a file"
abstract type Recording end
"Did the recording stop since the microphone can't be used? macOS says that when it starts."
failed(::Recording) = false

"True when `path` is a web address and not the path of a file"
isweb(path) = occursin(r"^https?://"i, path)

"`path` as a Playback keeps it: a web address as it is, and the path of a file from the top of the disk"
place_of(path) = isweb(path) ? String(path) : abspath(path)

# Each kind of Playback has its own methods for these. media.jl says what they do.
function ready end
function failed end
function duration end
function playing end
function picture_size end
function pause! end
function rate! end
function reach end
function seek! end
function place! end
function volume! end
function volume end
function turned end
function watching end
function watch! end
function picture end
function close! end
function guard! end      # start what stops a file that no player shows any more
function gone end        # is it closed?

# And each kind of Levels and of Recording has its own for these
function finished end
function start! end
function stop! end
function recording end
function elapsed end
function loudness end

"Is the picture of the time that it's at still on its way? A player asks for frames until it has come."
busy(::Playback) = false

"""
The part of the file that plays: where it starts and where it stops, in seconds
from the start of the file. It's all of the file unless the Playback was made
for part of it. Both are 0 until the file is `ready`.
"""
span(p::Playback) = begin
  long = duration(p)
  from = clamp(p.from, 0.0, long)
  (from, clamp(p.to, from, long))
end

# One file plays at a time, as in a music app. This is the one that plays now.
const sounding = Ref{Any}(nothing)
# The muted files that play now. They make no sound, so they play beside it, as many as the app shows.
const quiet = Playback[]

"""
Play it from where it is. If it's at the end of the part that plays, or outside
that part, it plays from the start of the part. The file that was playing stops,
unless one of the two is muted.
"""
play!(p::Playback) = begin
  gone(p) && return p
  if p.muted
    any(q -> q === p, quiet) || push!(quiet, p)
  else
    other = sounding[]
    other isa Playback && other !== p && pause!(other)
    sounding[] = p
  end
  from, to = span(p)
  to > 0 && !(from - 0.05 <= position(p) < to - 0.05) && seek!(p, from)
  p.away = p.autoplay = false
  p.missed = 0
  rate!(p, p.speed)
  guard!(p)
  p
end

"""
Play at `s` times as fast as the file was made: 2 is twice as fast, and 0.5 is
half as fast. A file that plays changes speed at once. One that's stopped plays
at that speed when it plays again. Each voice keeps its own pitch.
"""
speed!(p::Playback, s::Real) = begin
  s > 0 || error("A file plays at a speed above 0. $s isn't one.")
  p.speed = Float64(s)
  playing(p) && rate!(p, p.speed)
  p
end

"Stop the file that plays now, if one does"
silence!() = (p = sounding[]; p isa Playback && pause!(p); nothing)

"The time that `seek!` asked for and that can't be gone to yet, or nothing. See `seek!`."
wanted(p::Playback) = isnan(p.wanted) ? nothing : p.wanted

# --- a sound stops when its player goes ---------------------------------------------
#
# A player calls `shown!` each time it's described, which is in each frame
# while the app shows it. If the app takes the player away, there'd be no
# button left to stop the sound with. So while a file plays, a timer looks
# twice a second. When it finds that the player wasn't described since the look
# before last, it stops the file. It waits for two looks because one slow frame
# can take longer than half a second.
#
# A muted file stops in the same way, so that a video nobody sees costs nothing.
# It plays on when a player shows it again, as a GIF in a web page does. A file
# with sound waits for a click: it would be a surprise to hear it start.

"Note that a player shows `p` now. A muted file that stopped because no player showed it plays on."
shown!(p::Playback) = begin
  p.seen = time()
  p.away && play!(p)
  p
end

"Stop `p` if no player showed it since the look before last. A file that no player ever showed plays on: a script may have started it."
missed!(p::Playback) = begin
  p.seen > 0 || return
  p.seen == p.checked ? (p.missed += 1) : (p.missed = 0; p.checked = p.seen)
  p.missed >= 2 || return
  pause!(p)
  p.away = p.muted
  nothing
end

# --- how loud each part of a sound file is ---

"How much of the file is read: 0 for none of it and 1 for all of it"
progress(l::Levels) = finished(l) ? 1.0 : l.frames > 0 ? min(1.0, l.at / l.frames) : 0.0

"""
How loud the file is between `from` and `to`, which are fractions of its length
from 0 to 1. It's the root of the mean of its samples squared: 0 is silence,
and a file as loud as a file can be is near 1. A part that isn't read yet is 0.
"""
level(l::Levels, from, to) = begin
  n = length(l.squares)
  a = clamp(floor(Int, from * n) + 1, 1, n)
  b = clamp(ceil(Int, to * n), a, n)
  count = sum(view(l.counts, a:b))
  count == 0 ? 0.0 : sqrt(sum(view(l.squares, a:b)) / count)
end

# --- pictures that an app draws ------------------------------------------------------------
#
# A VideoPlayer can play pictures that an app draws, in place of a file:
#
#     VideoPlayer(source=Drawn(960, 540, 12) do ctx, left, top, wide, high, seconds
#       ...   # draw the picture of that moment on the Skia canvas `ctx`, in that rectangle
#     end)
#
# A Drawn is 960 by 540 here, and 12 seconds long. It keeps the time itself, by
# the clock, so it plays, stops, goes to a time and changes speed as a file
# does. It makes no sound.

"Pictures that an app draws for each moment, which a VideoPlayer plays as it plays a file"
mutable struct Drawn
  paint::Any         # (ctx, left, top, wide, high, seconds) draws the picture of the moment `seconds` in that rectangle
  width::Float64
  height::Float64
  long::Float64      # how long it is, in seconds
  place::Float64     # where it was when it last started or stopped, in seconds from its start
  since::Float64     # when it started to play, by `time()`, or 0 while it's stopped
  speed::Float64
  loop::Bool
  seen::Float64      # when a player last showed it
end

Drawn(paint, width::Real, height::Real, long::Real; loop::Bool=false) = Drawn(paint, width, height, long, 0.0, 0.0, 1.0, loop, 0.0)

ready(::Drawn) = true
failed(::Drawn) = false
wanted(::Drawn) = nothing
watching(::Drawn) = true
watch!(d::Drawn, width::Integer=0, height::Integer=0) = d
picture(::Drawn) = C_NULL
volume(::Drawn) = 0.0
volume!(d::Drawn, v) = d
close!(d::Drawn) = pause!(d)
busy(::Drawn) = false
gone(::Drawn) = false
duration(d::Drawn) = d.long
span(d::Drawn) = (0.0, d.long)
picture_size(d::Drawn) = (round(Int, d.width), round(Int, d.height))
playing(d::Drawn) = d.since > 0
Base.position(d::Drawn) = clamp(d.since > 0 ? d.place + (time() - d.since) * d.speed : d.place, 0.0, d.long)
pause!(d::Drawn) = (d.place = position(d); d.since = 0.0; d)
"Play on from where it is, or from its start when it's at its end"
play!(d::Drawn) = begin
  d.place = position(d)
  d.place >= d.long - 0.001 && (d.place = 0.0)
  d.since = time()
  d
end
seek!(d::Drawn, s) = (d.place = clamp(Float64(s), 0.0, d.long); d.since > 0 && (d.since = time()); d)
speed!(d::Drawn, s::Real) = (d.place = position(d); d.since > 0 && (d.since = time()); d.speed = Float64(s); d)
shown!(d::Drawn) = (d.seen = time(); d)
"Stop it at its end, or take it back to its start if it loops"
place!(d::Drawn) = begin
  (d.since > 0 && position(d) >= d.long) || return d
  d.loop ? seek!(d, 0.0) : pause!(d)
end
"Take the time, the speed and whether it plays from `old`, so that pictures drawn anew carry on where the ones before were"
carry_on!(d::Drawn, old::Drawn) = begin
  d.speed = old.speed
  d.place = min(position(old), d.long)
  d.since = old.since > 0 ? time() : 0.0
  d
end

export Playback, Levels, Recording, isweb, place_of, ready, failed, duration, span, playing, picture_size, sounding, quiet, play!, pause!, rate!, speed!, silence!, guard!, gone,
       reach, wanted, seek!, place!, volume!, volume, shown!, missed!, turned, watching, watch!, picture, busy, close!, finished, progress, level,
       start!, stop!, recording, elapsed, loudness, Drawn, carry_on!
