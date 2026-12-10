@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl/skia" rounded_rectangle sk_color
@use "github.com/jkroso/MiniFB.jl" Keys KeyPress MouseMove Typed onkey onmouse ontype flt
@use Skia
@use "github.com/jkroso/Font.jl" ["units" px pt]
@use "../Geometric"...
@use "../Specific"... text_width
@use "../abstract" SemanticUI WrapMode describe focus theme scale handled sized window_of carry!
@use "../draw" draw cursor redraw_in! rect ishovered
@use "../fonts" skia_font
@use "../media" Drawn carry_on! Playback place_of isweb wanted ready failed duration span playing play! pause! seek! place! speed! volume volume! picture_size watch! watching picture shown! Levels finished level listen_keys! let_go_keys! taking_keys now_playing!
@use "./Icon" Icon
@use "./STLViewer" density smooth
@use Colors: RGBA, @colorant_str

# A player for a sound file, and one for a video file:
#
#     AudioPlayer("song.mp3")
#     VideoPlayer("holiday.mov")
#
# Each has a button that plays the file and stops it, and a track that shows
# how far through the file it is. An AudioPlayer's track is a row of bars, a
# tall bar where the sound is loud. Click the track, or drag along it, to go to
# that part of the file. A click on the picture of a video plays it and stops
# it too.
#
# A VideoPlayer can play part of a file:
#
#     VideoPlayer("walk.mov", from=61, to=86)
#
# That one starts 61 seconds into the file and stops at 86. Its track is that
# part of the file, and its times are the file's own, so it shows 1:01 / 1:26
# before it plays.
#
# A VideoPlayer can play a stream from a web address, as well as a file:
#
#     VideoPlayer("http://127.0.0.1:8123/film/index.m3u8", length=5830)
#
# `length` is how long the stream is, in seconds. macOS can't say that while
# the stream is still being made, and the track needs it.
#
# A VideoPlayer can play pictures that the app draws, in place of a file:
#
#     VideoPlayer(source=Drawn(960, 540, 12) do ctx, left, top, wide, high, seconds
#       ...
#     end)
#
# See `Drawn` in media.jl. Such a player makes no sound, so it has no sound
# button.
#
# A VideoPlayer shows the words of its `caption` over the foot of its picture,
# in white with a dark edge, as a subtitle shows. The app sets `caption` as
# the video plays, since the player doesn't read subtitles itself.
#
# A VideoPlayer lays its controls over the foot of its picture, in white, on a
# shade that gets darker toward the foot, as X.com has them. The track goes
# across the whole picture, over a row with the button, the times, the sound
# button and the speed button. They show while the mouse is over the player. While the video plays,
# they go when the mouse has been still for a moment, and they fade in and out.
# While they're away, a small dark label in the bottom left corner of the
# picture says how long is left. A stopped video has a play sign in the middle.
# A file with sound and no pictures has its controls in a bar, as a sound has.
#
# A VideoPlayer whose `screen` is true is made to be all that a screen shows,
# or all of a space that an app keeps for the video. Its picture is as big as
# the room it's given, with black round it. Its controls lie over the foot of
# the picture too, and they're bigger on a bigger screen. They show while the
# video is stopped, and for a moment after the mouse moves. While the video
# plays and the mouse is still, only the picture shows. Its corners are square,
# or as round as its `corners` says.
#
# A VideoPlayer can play as a GIF does in a web page:
#
#     VideoPlayer("cat.mp4", autoplay=true, loop=true, muted=true)
#
# `autoplay` plays it as soon as macOS can. `loop` starts it again each time
# it gets to its end. `muted` plays it with no sound. A muted video doesn't stop
# the file that plays, and a file that starts doesn't stop it. When the app
# stops showing a muted video, it stops, and it plays on when the app shows it
# again.
#
# The speed button says how fast the file plays: 1× is as fast as it was made.
# Click it to play at 1½×, then at 2×, then at ½×, then at 1× again. macOS keeps
# each voice at its own pitch. A sound keeps the speed you give that sound. A
# video plays at one speed, the speed you last chose on any video: the next
# video starts there, and a video already open changes to it too. A video's
# speed button is the last of its controls, at the right. A sound's is a small
# circle that hangs off the bottom edge of its player, at the right, while the
# mouse is over the player or the file plays.
#
# The sound button, a speaker, mutes a video, and a second click turns its sound
# on again. While the mouse is on it, a slider shows above it, and a click or a
# drag on the slider says how loud. Every video has one volume, as it has one
# speed: mute one, and they're all muted. A muted video's speaker has a cross,
# and a video that plays as a GIF, with no sound, has no sound button.
#
# Once a click has given a player the keyboard, the space bar plays and stops,
# ← and → go back and on by 5 seconds, and < and > play slower and faster, by a
# quarter at a time, from ½× to 2×. M mutes a video, and ↑ and ↓ make it louder
# and quieter, by a tenth at a time.
#
# The key with ▶︎⏸ on it plays and stops the player that was last played with a
# click or a key, in any window. macOS sends that key to the app that last
# played, so the Control Centre's Now Playing card shows the file's name and
# how far through it is. The key is the other apps' too, like Music's. So the
# app gives it back when the player has played to its end, or when the app no
# longer shows it, and macOS sends the next press to the app that played
# before. A stop doesn't take the key from another app, and nor does a video
# that plays with no sound.
#
# macOS plays the file, so the players only work on a Mac. One file plays at a
# time: when a player starts, the one that was playing stops. A muted video is
# the exception. When an app stops showing a player, its file stops within a
# second or two.

"The last picture of a video, kept so that a frame in which the video didn't move on draws it again"
mutable struct Still
  image::Ptr{Skia.sk_image_t}
  Still() = finalizer(release!, new(C_NULL))
end

release!(s::Still) = (s.image == C_NULL || Skia.sk_image_unref(s.image); s.image = C_NULL; nothing)

@def mutable struct AudioPlayer <: SemanticUI
  path::String = ""
  # What it remembers between frames
  media::Any = nothing     # the Playback of the file, once the player has been shown
  aim::Any = nothing       # when a click asked for a time in the file, and the time, until the file gets there
  drag::Bool = false       # is the mouse dragging along the track?
  levels::Any = nothing    # the Levels of the file: how loud each part of it is
end

@def mutable struct VideoPlayer <: SemanticUI
  path::String = ""
  height::px = 360px       # the most that the picture has. The player is as wide as a picture of that height, or as the room it's given.
  from::Float64 = 0.0      # the part of the file that it plays, in seconds from the file's start. `to` is Inf for the file's end.
  to::Float64 = Inf
  length::Float64 = 0.0    # how long a stream is in seconds, for a `path` that's a web address. macOS can't say while the stream is being made.
  caption::String = ""     # words that show over the foot of the picture, like a subtitle. Each line of it is a line there.
  screen::Bool = false     # it's all that a screen shows: black is round its picture, and its controls lie over the foot of the picture
  corners::px = 0px        # how round the corners of a player whose `screen` is true are
  autoplay::Bool = false   # it plays as soon as macOS can
  loop::Bool = false       # it starts again at its start each time it gets to its end
  muted::Bool = false      # it plays with no sound, beside the file that plays
  source::Any = nothing    # a Drawn, for a player of pictures that the app draws. It has no file then, and no sound.
  stirred::Float64 = 0.0   # when the mouse last moved over it. Its controls show for a moment after.
  # What it remembers between frames
  media::Any = nothing
  aim::Any = nothing
  drag::Bool = false
  still::Still = Still()   # the picture that it shows now
  over::Bool = false       # did the last frame lay its controls over its picture? Not if it has no picture, or shows a sentence.
  dial::Bool = false       # does the volume slider show over the picture? It does while the mouse is on the sound button or on the slider.
  sliding::Bool = false    # is the mouse dragging along the volume slider?
  heard::Any = nothing     # the volume of every video, as this player last gave it to its file
  fade::Float64 = 0.0      # how much its controls show over the picture: 0 for not at all, 1 for all
  faded::Float64 = 0.0     # when `fade` was last worked out
end

"`AudioPlayer(\"song.mp3\")` plays that file. A path that isn't absolute starts from the folder that Julia is in now."
AudioPlayer(path::AbstractString; kwargs...) = AudioPlayer(; path=abspath(path), kwargs...)
"`VideoPlayer(\"holiday.mov\")` plays that file. A path that isn't absolute starts from the folder that Julia is in now. A web address stays as it is."
VideoPlayer(path::AbstractString; kwargs...) = VideoPlayer(; path=place_of(path), kwargs...)

const Player = Union{AudioPlayer,VideoPlayer}

"The file as macOS plays it. It's opened the first time that the player is shown."
media(p::AudioPlayer) = (p.media === nothing && (p.media = Playback(p.path)); p.media::Playback)

# The speed every video plays at. 1 is as fast as the file was made. A sound keeps its own speed.
const video_speed = Ref(1.0)

# How loud every video plays, from 0 to 1, and whether a person muted them. Each video plays as loud as the last one that a person changed.
const video_sound = Ref((1.0, false))

media(p::VideoPlayer) = begin
  if p.source isa Drawn
    # Pictures that the app draws make no sound, so the player has no sound button and never takes the ▶︎⏸ key
    p.media === p.source || (p.media = p.source; p.muted = true; p.source.loop = p.loop; p.autoplay && play!(p.source))
  elseif p.media === nothing
    p.media = Playback(p.path, from=p.from, to=p.to, length=p.length, loop=p.loop, muted=p.muted, autoplay=p.autoplay)
  end
  m = p.media::Union{Playback,Drawn}
  # It plays at the speed last chosen, even when that choice was on another video, and as loud
  m.speed == video_speed[] || speed!(m, video_speed[])
  p.heard == video_sound[] || hear!(p)
  m
end

"Give the file of `v` the volume of every video. A video that plays as a GIF has no sound to give it."
hear!(v::VideoPlayer) = begin
  (v.muted || !(v.media isa Playback)) && return nothing
  v.heard = video_sound[]
  loud, off = video_sound[]
  volume!(v.media, off ? 0.0 : loud)
  nothing
end

"How loud every video plays, from 0 for silent to 1 for as loud as its file. A muted video keeps the volume it had, for when its sound comes back on."
volume(v::VideoPlayer) = video_sound[][1]

"Does `v` play with no sound? A person muted every video, or it plays as a GIF does."
muted(v::VideoPlayer) = v.muted || video_sound[][2]

"""
Play every video `x` as loud as its file: 1 for as loud, 0.5 for half as loud.
It turns their sound on if it was muted. A volume of about 0 mutes them, and
they keep the volume they had, for when their sound comes back on.
"""
volume!(v::VideoPlayer, x::Real) = begin
  x = clamp(Float64(x), 0.0, 1.0)
  video_sound[] = x < 0.02 ? (video_sound[][1], true) : (x, false)
  hear!(v)
end

"Mute every video, or turn their sound back on when `on` is false"
mute!(v::VideoPlayer, on::Bool=true) = (video_sound[] = (video_sound[][1], on); hear!(v))

"Has macOS read enough of the file to play it? A player that hasn't been shown yet hasn't asked macOS for its file."
ready(p::Player) = p.media !== nothing && ready(p.media)
"Is it a file that macOS can't play?"
failed(p::Player) = p.media !== nothing && failed(p.media)
"Is it playing now?"
playing(p::Player) = p.media !== nothing && playing(p.media)

"""
Has the player a picture of its video to show? It has none until macOS has read
the start of the file, and it shows black meanwhile. So an app can show a
picture of its own over it until then, like the first frame of the video.
"""
has_picture(v::VideoPlayer) = v.source isa Drawn || v.still.image != C_NULL

"""
How far through the file it is, in seconds. After a click on the track it's the
time that the click asked for, until the file gets there. The file takes a
moment, and the track would jump back to the old time meanwhile.
"""
at(p::Player) = begin
  # A time in a stream that macOS can't go to yet. The track shows it until the stream gets there.
  ahead = wanted(media(p))
  ahead === nothing || return ahead
  now = position(media(p))
  p.aim === nothing && return now
  asked, time_asked = p.aim
  (p.drag || (abs(now - time_asked) > 0.25 && time() - asked < 1)) && return time_asked
  p.aim = nothing
  now
end

"Stop the file where it is. `toggle!` plays it on from there."
pause!(p::Player) = (p.media === nothing || pause!(p.media); keyed(p) && tell!(p); p)

"""
Play the file if it's stopped, and stop it if it's playing. Once it plays,
the key with ▶︎⏸ on it plays and stops this player, unless it plays as a GIF
does, with no sound. A stop leaves the key where it is.
"""
toggle!(p::Player) = begin
  m = media(p)
  ready(m) || return
  if playing(m)
    pause!(p)
  else
    play!(m)
    (p isa VideoPlayer && p.muted) || claim!(p)
  end
  nothing
end

"Go to `s` seconds from the start of the file, or to the nearest end of the part of the file that plays"
goto!(p::Player, s) = begin
  m = media(p)
  ready(m) || return
  s = clamp(s, span(m)...)
  seek!(m, s)
  p.aim = (time(), s)
  keyed(p) && tell!(p)
  nothing
end

# --- the key that plays and stops ------------------------------------------------------
#
# A person who plays a video and turns to another app can stop it with the key
# that has ▶︎⏸ on it. That key plays and stops the player that a person last
# played. A muted video that plays by itself, as a GIF does, never takes the
# key, since it makes no sound. The app gives the key back to the other apps,
# like Music, once that player has played to its end or the app no longer
# shows it.

# The player that the key plays and stops. It's weak, so that a player the app drops goes.
const key_player = Ref(WeakRef(nothing))
# What macOS was last told: whether the player plays, and how fast
const told = Ref((false, 1.0))

"Is `p` the player that the key plays and stops? None is, once the app has given the key back."
keyed(p::Player) = key_player[].value === p && taking_keys()

"Make `p` the player that the key with ▶︎⏸ on it plays and stops, and tell macOS that the app plays it"
claim!(p::Player) = begin
  Sys.isapple() || return
  key_player[] = WeakRef(p)
  listen_keys!(key_pressed, holds=key_held)
  tell!(p)
end

"""
Has the player that has the key still something for the key to do? Not once
the app has stopped showing it: a file that nobody sees would stop again within
a second or two. Not once it has played to its end either.
"""
key_held() = begin
  p = key_player[].value
  p isa Player || return false
  m = p.media
  m isa Playback && m.player != C_NULL && ready(m) && time() - m.seen < 2 && !(!playing(m) && position(m) >= span(m)[2] - 0.05)
end

"The name that the Control Centre shows for the file of `p`: its name without its ending. A stream has none."
title_of(p::Player) = isweb(p.path) ? "" : splitext(basename(p.path))[1]

"Tell macOS whether `p` plays, what its file is called, and how far through the file it is"
tell!(p::Player) = begin
  m = p.media
  (m isa Playback && m.player != C_NULL) || return
  on = playing(m)
  told[] = (on, m.speed)
  from, to = span(m)
  now_playing!(on ? :playing : :paused, title=title_of(p), duration=to - from, position=at(p) - from, speed=m.speed, video=p isa VideoPlayer)
end

"""
What the key does: it plays or stops the player that has the key. When that
player has nothing left for the key to do, as `key_held` says, it's false, and
the app gives the key back to the other apps.
"""
key_pressed(command::Symbol) = begin
  p = key_player[].value
  key_held() || (let_go_keys!(); return false)
  playing(p.media) == (command == :toggle ? !playing(p.media) : command == :play) || toggle!(p)
  tell!(p)
  redraw_in!(p, 0)
  true
end

"How fast the file plays: 1 is as fast as it was made, and 2 is twice as fast"
speed(p::Player) = media(p).speed

"Play the file at `s` times as fast as it was made. A file that plays changes speed at once."
speed!(p::Player, s) = (speed!(media(p), s); nothing)

"""
Play every video at `s` times as fast as it was made. The next video starts at
that speed, and a video already open changes to it too. A sound keeps its own speed.
"""
speed!(p::VideoPlayer, s) = begin
  s > 0 || error("A file plays at a speed above 0. $s isn't one.")
  video_speed[] = Float64(s)
  p.media === nothing || speed!(p.media, video_speed[])
  nothing
end

# The speeds that < and > step through, and the ones that a click on the speed button goes round
const SPEEDS = (0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0)
const ROUND = (0.5, 1.0, 1.5, 2.0)

"The speed after `s` when the speed button is clicked: the next one up in ROUND, or 0.5 after 2. So 1 goes to 1.5, then 2, then 0.5, and back to 1."
next_speed(s) = (i = findfirst(>(s + 0.001), ROUND); i === nothing ? ROUND[1] : ROUND[i])

"The speed in SPEEDS that's `by` steps on from `s`: 1 for faster, -1 for slower. It stops at 0.5 and at 2."
stepped(s, by) = SPEEDS[clamp(argmin([abs(x - s) for x in SPEEDS]) + by, 1, length(SPEEDS))]

const QUARTERS = Dict(0.25 => "¼", 0.5 => "½", 0.75 => "¾")

"A speed as the speed button shows it, with a fraction for a quarter, a half or three quarters: 1×, 1½× or ¾×"
speed_label(s) = begin
  n, part = floor(Int, s), s - floor(s)
  part == 0 && return "$n×"
  haskey(QUARTERS, part) || return "$(round(s, digits=2))×"
  (n == 0 ? "" : "$n") * QUARTERS[part] * "×"
end

"""
What a player does each time it's described. It notes that the app still shows
it, which keeps the file playing. It asks for the next frame too, because what
it shows changes with time: within `wait` seconds while the file plays, and
sooner while the file loads or goes to a new time.
"""
tick!(p::Player, wait) = begin
  m = place!(shown!(media(p)))
  # The file can stop by itself at its end, or when another file starts. macOS should know.
  keyed(p) && told[] != (playing(m), m.speed) && tell!(p)
  w = window_of(p)
  # The button can come up while the mouse is somewhere else, and then no move tells the player
  p.drag && w !== nothing && !(Keys.mouse_left in w.keys) && (p.drag = false)
  p isa VideoPlayer && p.sliding && w !== nothing && !(Keys.mouse_left in w.keys) && (p.sliding = false)
  if !(ready(m) || failed(m)) || p.aim !== nothing
    redraw_in!(p, 1 / 30)
  elseif wanted(m) !== nothing
    redraw_in!(p, 0.25)   # it waits for more of a stream
  elseif playing(m)
    redraw_in!(p, wait)
  end
  m
end

"A length of time as a clock shows it: 3:07, or 1:03:07 for an hour or more"
clock(seconds) = begin
  s = floor(Int, seconds)
  hours, minutes, s = s ÷ 3600, s % 3600 ÷ 60, s % 60
  hours > 0 ? "$hours:$(lpad(minutes, 2, '0')):$(lpad(s, 2, '0'))" : "$minutes:$(lpad(s, 2, '0'))"
end

"How far through the file it is and where it stops, like 0:12 / 3:40. It stops at the end of the file unless it plays part of the file."
times(p::Player, t) = begin
  stop = clock(span(media(p))[2])
  text = Text("$(clock(at(p))) / $stop", size=sized(12pt, t), color=t.dim, wrap=WrapMode.none, align=TextAlign.Right)
  # Room for its widest time, so that the track keeps its length while the time changes
  Row(width(text_width(text, replace("$stop / $stop", r"\d" => "0"))), text)
end

"The round button that plays and stops. It's grey until the file can play."
button(p::Player, t, size) = begin
  m = media(p)
  Box(width(size), height(size), radius(size / 2), background(ready(m) ? t.accent : t.track),
    Icon(playing(m) ? "pause-fill" : "play-fill", size=size * 0.56, color=t.on_accent))
end

"The words in the speed button, for the speed `s`. They're the accent colour at any speed but 1×."
speed_text(s, t) = Text(speed_label(s), size=sized(9pt, t), color=s == 1 ? t.dim : t.accent, wrap=WrapMode.none, align=TextAlign.Center)

"How big the speed button is across: room for its widest words, 1¾×"
speed_size(t) = text_width(speed_text(1.75, t), "1¾×") + 6px * scale(t)

"Does the speed button show? Only while the mouse is over the player, or while its file plays."
speed_shows(p::Player) = ishovered(p) || playing(media(p))

"""
`body`, which is what a player shows, with the speed button hanging off its
bottom edge, `inset` from its right edge. The button is a circle. A third of it
is over the body, which keeps it clear of the time above it, and the rest is
under the body. The player takes room for the part under the body too, so that
the button doesn't cover what's under the player, and a click on any part of the
button is the player's. The room is there while the button is hidden too, so
that nothing moves when it shows.
"""
hung(body, p::Player, t, inset; wide=width(grow=GrowType.Grow)) = begin
  d = speed_size(t)
  circle = speed_shows(p) ?
    Box(width(d), height(d), radius(d / 2), border(1px, :solid, t.line), background(t.surface), Alignment.Center,
        offset_y=-d / 3, speed_text(speed(p), t)) :
    Box(width(d), height(d), offset_y=-d / 3)   # empty, where the button would be
  Column(wide, body,
    Row(width(grow=GrowType.Grow), height(d * 2 / 3), padding(0px, inset, 0px, 0px), justify=Alignment.End, align=Alignment.Start, circle))
end

"The border and the background that each player has"
card(t) = (width(grow=GrowType.Grow), radius(8px), border(1px, :solid, t.line), background(t.surface))

"What a player shows for a file that macOS can't play"
unplayable(p::Player, t, kind) =
  Row(card(t)..., height(56px * scale(t)), padding(16px * scale(t), 0px),
    Text("$(basename(p.path)) isn't a $kind file that can be played", size=sized(12pt, t), color=t.dim))

const BAR, GAP = 2px, 1px   # how wide a bar of an AudioPlayer is, and the space between two bars

describe(a::AudioPlayer) = begin
  t, k = theme(a), scale(theme(a))
  Sys.isapple() || return Row(card(t)..., height(56px * k), padding(16px * k, 0px),
                              Text("Sound plays on a Mac only", size=sized(12pt, t), color=t.dim))
  m = tick!(a, pace(a))
  failed(m) && return unplayable(a, t, "sound")
  a.levels === nothing && (a.levels = Levels(a.path))
  # The file is read a little in each frame, and the bars show as it goes
  finished(a.levels) || (read!(a.levels); redraw_in!(a, 0.001))
  body = Row(card(t)..., height(56px * k), padding(12px * k, 0px), child_gap=12px * k,
    button(a, t, 32px * k),
    Box(width(grow=GrowType.Grow), height(32px * k)),   # the bars are drawn here
    times(a, t))
  hung(body, a, t, 12px * k)
end

describe(v::VideoPlayer) = begin
  t, k = theme(v), scale(theme(v))
  v.over = false
  Sys.isapple() || return Row(card(t)..., height(56px * k), padding(16px * k, 0px),
                              Text("Video plays on a Mac only", size=sized(12pt, t), color=t.dim))
  m = tick!(v, 1 / 60)
  failed(m) && return unplayable(v, t, "video")
  w, h = picture_size(m)
  # A file with sound and no pictures, as an MP4 can be, has no picture to lay its controls over. They're in a bar.
  if ready(m) && (w == 0 || h == 0)
    controls = Row(width(grow=GrowType.Grow), height(40px * k), padding(10px * k, 0px), child_gap=10px * k,
      button(v, t, 26px * k),
      Box(width(grow=GrowType.Grow), height(6px * k), radius(3px * k), background(t.track)),
      times(v, t))
    return hung(Column(card(t)..., controls), v, t, 10px * k)
  end
  # The controls are only given their places here. `draw` draws them over the picture, which it draws over all of this.
  v.over = true
  fade!(v)
  over = Column(width(grow=GrowType.Grow), height(grow=GrowType.Grow), justify=Alignment.End, control_room(v, m))
  v.screen && return Column(width(grow=GrowType.Grow),
    Stack(width(grow=GrowType.Grow), height(v.height), radius(v.corners), background(colorant"black"),
      Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow)),   # the picture is drawn here
      over))
  # A tall narrow video is still wide enough for its controls
  wide = max(240px * k, v.height * (w > 0 && h > 0 ? w / h : 16 / 9))
  Column(width(grow=GrowType.Grow, max=wide),
    Stack(width(grow=GrowType.Grow), radius(PAGE_CORNERS), background(colorant"black"),
      Image(width(grow=GrowType.Grow), aspect=Float64(wide / v.height)),   # the picture is drawn here
      over))
end

# A player of pictures that the app draws anew carries on at the time where the one before was
carry!(new::VideoPlayer, old::VideoPlayer) = (new.source isa Drawn && old.source isa Drawn && carry_on!(new.source, old.source); nothing)

"How round the corners of a video in a page are"
const PAGE_CORNERS = 8px

"How much bigger a video's controls are than they are in a page: 1, or more on a big screen"
control_scale(v::VideoPlayer) = v.screen ? screen_scale(v) : 1.0

"""
Room for the controls that lie over the foot of the picture of `v`: the track
across the whole picture, over a row with the button, the times, the sound
button and the speed button. A video that plays as a GIF has no sound button.
`draw` draws each control in its room, and `parts` finds each room.
"""
control_room(v::VideoPlayer, m) = begin
  u = 1px * scale(theme(v)) * control_scale(v)
  grow = GrowType.Grow
  long = clock(span(m)[2])
  row = Any[Box(width(22u), height(22u)),   # the button
            Box(width(text_width(control_font(v), replace("$long / $long", r"\d" => "0"))), height(20u)),   # room for the widest times
            Box(width(grow=grow), height(22u))]
  v.muted || push!(row, Box(width(22u), height(22u)))   # the sound button
  push!(row, Box(width(control_speed_wide(v)), height(22u)))   # the speed button
  Column(width(grow=grow), padding(0px, 14u, 6u, 14u),
    Box(width(grow=grow), height(14u)),   # the track. Its line is in the middle of this, so that a click near it goes to it.
    Row(width(grow=grow), height(32u), child_gap=14u, align=Alignment.Center, row...))
end

"""
Where a frame put the parts of a player: its button, its track, the strip that
holds them, its picture, or nothing for the picture if it has none, its speed
button, and for a video its times and its sound button, or nothing for the
sound button if it has none. It's nothing when the player shows a sentence in
place of its parts.
"""
parts(::AudioPlayer, ui) = begin
  length(ui.children) == 2 || return nothing
  body, under = ui.children
  length(body.children) == 3 ? (body.children[1], body.children[2], body, nothing, under.children[1]) : nothing
end
parts(v::VideoPlayer, ui) = begin
  if v.over
    # The picture, and over it a column with the controls at its foot: the track, over a row with the button, the times and the speed button
    length(ui.children) == 1 || return nothing
    body = ui.children[1]
    (length(body.children) == 2 && length(body.children[2].children) == 1) || return nothing
    picture, room = body.children[1], body.children[2].children[1]
    (length(room.children) == 2 && length(room.children[2].children) in (4, 5)) || return nothing
    row = room.children[2].children
    button, words, speeds = row[1], row[2], row[end]
    return (button, room.children[1], room, picture, speeds, words, length(row) == 5 ? row[4] : nothing)
  end
  # A video with no pictures has a bar of controls, with its speed button hanging under it
  length(ui.children) == 2 || return nothing
  body, under = ui.children
  strip = isempty(body.children) ? nothing : body.children[end]
  (strip isa ConcreteRect && length(strip.children) == 3) || return nothing
  (strip.children[1], strip.children[2], strip, nothing, under.children[1], strip.children[3], nothing)
end
parts(p::Player) = (r = rect(p); r === nothing ? nothing : parts(p, r))

"""
Where the bottom edge of a player's card was in the last frame, or nothing if
the player wasn't drawn or shows a sentence. For a video, that's the foot of
its picture. A sound's speed button hangs off this edge, so the player reaches
a little lower. Put a thing under the card here.
"""
card_bottom(p::Player) = begin
  found = parts(p)
  found === nothing && return nothing
  # Controls that lie over the picture end inside it
  p isa VideoPlayer && p.over && return found[4].top + found[4].height
  found[3].top + found[3].height
end

"How many bars fit in the track of an AudioPlayer that's `width` wide"
bars(a::AudioPlayer, width) = max(1, floor(Int, Float64(width / ((BAR + GAP) * scale(theme(a))))))

"""
How long an AudioPlayer waits for its next frame while it plays: until the next
bar changes colour. It's never more than a quarter of a second, so that the
time it shows keeps up. A long file needs few frames, so it costs little to play.
"""
pace(a::AudioPlayer) = begin
  found = parts(a)
  found === nothing ? 1 / 30 : clamp(duration(media(a)) / bars(a, found[2].width), 1 / 30, 0.25)
end

"How much of the part that plays has played: 0 at its start and 1 at its end"
played(p::Player) = begin
  from, to = span(media(p))
  to > from ? clamp((at(p) - from) / (to - from), 0.0, 1.0) : 0.0
end

draw(ctx, size, ui::ConcreteRect, a::AudioPlayer) = begin
  found = parts(a, ui)
  (found === nothing || a.levels === nothing) && return
  t, k = theme(a), scale(theme(a))
  area = found[2]
  step = (BAR + GAP) * k
  n = bars(a, area.width)
  loud = [level(a.levels, (i - 1) / n, i / n) for i in 1:n]
  loudest = maximum(loud)
  done = played(a)
  for i in 1:n
    # The loudest part of the file is as tall as the track, and silence is a dot
    tall = max(BAR * k, area.height * (loudest > 0 ? loud[i] / loudest : 0.0))
    rounded_rectangle(ctx, area.left + step * (i - 1), area.top + (area.height - tall) / 2, BAR * k, tall, BAR * k / 2,
                      background=(i - 0.5) / n <= done ? t.accent : t.track)
  end
end

draw(ctx, size, ui::ConcreteRect, v::VideoPlayer) = begin
  found = parts(v, ui)
  found === nothing && return
  _, track, strip, area = found
  t, k = theme(v), scale(theme(v))
  m = media(v)
  if !v.over
    # A video with no pictures has a track in a bar, as a sound has: the part that has played, and a knob at the end of it
    full = track.width * played(v)
    full > 0px && rounded_rectangle(ctx, track.left, track.top, full, track.height, track.height / 2, background=t.accent)
    r = 6px * k
    rounded_rectangle(ctx, track.left + full - r, track.top + track.height / 2 - r, 2r, 2r, r, background=t.accent)
    return
  end
  body = ui.children[1]
  # Words like subtitles go up out of the way of the controls while the controls show
  screen(ctx, body, area, v, m, v.fade * flt(area.top + area.height - strip.top))
  # The controls, and the shade behind them, stop at the round corners of the picture
  corners = v.screen ? v.corners : PAGE_CORNERS
  clip = Skia.sk_path_new()
  Skia.sk_path_add_rounded_rect(clip, Ref(Skia.sk_rect_t(flt(body.left), flt(body.top), flt(body.left + body.width), flt(body.top + body.height))),
                                flt(corners), flt(corners), Skia.SK_PATH_DIRECTION_CW)
  Skia.sk_canvas_save(ctx)
  Skia.sk_canvas_clip_path_with_operation(ctx, clip, Skia.SK_CLIP_OP_INTERSECT, true)
  see_through(ctx, 1 - v.fade) do
    resting(ctx, v, m, found...)
  end
  see_through(ctx, v.fade) do
    controls_over(ctx, v, m, found...)
  end
  Skia.sk_canvas_restore(ctx)
  Skia.sk_path_delete(clip)
  # A video that's stopped has a play sign in the middle
  ready(m) && !playing(m) && disc(ctx, flt(area.left + area.width / 2), flt(area.top + area.height / 2), flt(26px * k * control_scale(v)))
end

"Draw what `f` draws, `opacity` of the way from not there to fully there. It draws nothing at 0."
see_through(f, ctx, opacity) = begin
  opacity <= 0 && return
  opacity >= 1 && return (f(); nothing)
  Skia.sk_canvas_save_layer_alpha(ctx, C_NULL, UInt8(round(255 * opacity)))
  try
    f()
  finally
    Skia.sk_canvas_restore(ctx)
  end
  nothing
end

"""
Draw the picture of the video in `area`, as big as fits, with black beside it.
Its words, like subtitles, are `lift` above the foot of the picture, which is
room for the controls that are over it.
"""
screen(ctx, ui, area, v::VideoPlayer, m::Playback, lift) = begin
  if ready(m)
    if !watching(m)
      # Ask for pictures no bigger than they're shown. A big video costs less that way.
      w, h = picture_size(m)
      room = min(area.width.value / w, area.height.value / h) * density(ctx)
      room < 0.8 ? watch!(m, 2round(Int, w * room / 2), 2round(Int, h * room / 2)) : watch!(m)
    end
    new = picture(m)
    new == C_NULL || (release!(v.still); v.still.image = new)
  end
  framed(ctx, ui, area, v, lift) do paint, left, top, wide, tall
    image = v.still.image
    image == C_NULL && return
    w, h = Float32(Skia.sk_image_get_width(image)), Float32(Skia.sk_image_get_height(image))
    # A picture that the file says to turn is drawn round the middle of the screen, turned
    sideways = m.turn in (90, 270)
    fit = sideways ? min(wide / h, tall / w) : min(wide / w, tall / h)
    Skia.sk_canvas_save(ctx)
    Skia.sk_canvas_translate(ctx, left + wide / 2, top + tall / 2)
    Skia.sk_canvas_rotate_radians(ctx, Float32(deg2rad(m.turn)))
    from = Ref(Skia.sk_rect_t(0f0, 0f0, w, h))
    to = Ref(Skia.sk_rect_t(-w * fit / 2, -h * fit / 2, w * fit / 2, h * fit / 2))
    Skia.sk_canvas_draw_image_rect(ctx, image, from, to, Ref(smooth), paint, Skia.SRC_RECT_CONSTRAINT_FAST)
    Skia.sk_canvas_restore(ctx)
  end
end

# Pictures that the app draws: the app draws the picture of this moment, as big as fits
screen(ctx, ui, area, v::VideoPlayer, m::Drawn, lift) =
  framed(ctx, ui, area, v, lift) do paint, left, top, wide, tall
    (m.width > 0 && m.height > 0) || return
    fit = min(wide / m.width, tall / m.height)
    w, h = m.width * fit, m.height * fit
    Skia.sk_canvas_save(ctx)
    try
      Base.invokelatest(m.paint, ctx, left + (wide - w) / 2, top + (tall - h) / 2, w, h, position(m))
    finally
      Skia.sk_canvas_restore(ctx)
    end
  end

"""
Draw black in `area`, then what `f(paint, left, top, wide, tall)` draws there,
then the words of `v`, like subtitles. All of it stops at the player's round
corners.
"""
framed(f, ctx, ui, area, v::VideoPlayer, lift) = begin
  left, top, wide, tall = flt(area.left), flt(area.top), flt(area.width), flt(area.height)
  # The picture stops at the player's round corners
  corners = v.screen ? v.corners : PAGE_CORNERS
  edge = Ref(Skia.sk_rect_t(flt(ui.left), flt(ui.top), flt(ui.left + ui.width), flt(ui.top + ui.height)))
  clip = Skia.sk_path_new()
  Skia.sk_path_add_rounded_rect(clip, edge, flt(corners), flt(corners), Skia.SK_PATH_DIRECTION_CW)
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_canvas_save(ctx)
  Skia.sk_canvas_clip_path_with_operation(ctx, clip, Skia.SK_CLIP_OP_INTERSECT, true)
  Skia.sk_paint_set_color(paint, sk_color(colorant"black"))
  Skia.sk_canvas_draw_rect(ctx, Ref(Skia.sk_rect_t(left, top, left + wide, top + tall)), paint)
  f(paint, left, top, wide, tall)
  captions(ctx, v.caption, left, top, wide, tall - Float32(lift))
  Skia.sk_canvas_restore(ctx)
  Skia.sk_paint_delete(paint)
  Skia.sk_path_delete(clip)
end

"""
Draw the sign that plays or the sign that stops, as big as a circle of radius
`r` round `(cx, cy)`: a triangle that points right, or two bars when `stop`.
"""
play_sign(ctx, paint, cx, cy, r, stop) = begin
  sign = Skia.sk_path_new()
  if stop
    for x in (cx - 0.5f0 * r, cx + 0.12f0 * r)
      Skia.sk_path_add_rect(sign, Ref(Skia.sk_rect_t(x, cy - 0.6f0 * r, x + 0.38f0 * r, cy + 0.6f0 * r)), Skia.SK_PATH_DIRECTION_CW)
    end
  else
    Skia.sk_path_move_to(sign, cx - 0.42f0 * r, cy - 0.62f0 * r)
    Skia.sk_path_line_to(sign, cx + 0.62f0 * r, cy)
    Skia.sk_path_line_to(sign, cx - 0.42f0 * r, cy + 0.62f0 * r)
    Skia.sk_path_close(sign)
  end
  Skia.sk_canvas_draw_path(ctx, sign, paint)
  Skia.sk_path_delete(sign)
end

"A dark disc of radius `r` round `(cx, cy)`, with the white sign that plays"
disc(ctx, cx, cy, r) = begin
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_paint_set_color(paint, sk_color(RGBA(0.0, 0.0, 0.0, 0.5)))
  Skia.sk_canvas_draw_circle(ctx, cx, cy, r, paint)
  Skia.sk_paint_set_color(paint, sk_color(colorant"white"))
  # The triangle is a little right of the middle, so that it looks in the middle
  play_sign(ctx, paint, cx + 0.06f0 * r, cy, 0.66f0 * r, false)
  Skia.sk_paint_delete(paint)
end

"Write `said` in `ink` with the font `f`, from `x` at its left, in the middle of a line whose middle is `y`"
say(ctx, f, said, x, y, ink) = begin
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_paint_set_color(paint, sk_color(ink))
  s = String(said)
  blob = GC.@preserve s Skia.sk_textblob_make_from_text(pointer(s), Csize_t(ncodeunits(s)), f.raw, Skia.SK_TEXT_ENCODING_UTF8)
  Skia.sk_canvas_draw_text_blob(ctx, blob, flt(x), flt(y) + f.size * 0.36f0, paint)
  Skia.sk_textblob_unref(blob)
  Skia.sk_paint_delete(paint)
end

"Fill from `top` to `bottom`, `wide` across from `left`, with black that's clear at the top and `dark` at the foot. It darkens slowly at first."
shade(ctx, left, top, wide, bottom, dark) = begin
  points = [Skia.sk_point_t(0f0, flt(top)), Skia.sk_point_t(0f0, flt(bottom))]
  colours = [sk_color(RGBA(0.0, 0.0, 0.0, a)) for a in (0.0, 0.3dark, dark)]
  places = Float32[0, 0.5, 1]
  shader = GC.@preserve points colours places Skia.sk_shader_new_linear_gradient(points, colours, places, Cint(3), Skia.sk_tile_mode_t(0), C_NULL)
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_shader(paint, shader)
  Skia.sk_canvas_draw_rect(ctx, Ref(Skia.sk_rect_t(flt(left), flt(top), flt(left + wide), flt(bottom))), paint)
  Skia.sk_paint_delete(paint)
  Skia.sk_shader_unref(shader)
end

const CONTROLS_STAY = 2.5   # seconds that a video's controls show for while it plays, after the mouse moves
const FADE = 0.15           # seconds that they take to show or to go

"How much bigger the controls of a player that fills a screen are than a player's in a page: more on a taller screen"
screen_scale(v::VideoPlayer) = clamp(Float64(v.height / 720px), 1.0, 1.8)

"The font of the times of a video"
control_font(v::VideoPlayer) = skia_font(theme(v).family, sized(12pt, theme(v)) * control_scale(v))

"How wide the speed button of a video is: room for its widest words, 1¾×"
control_speed_wide(v::VideoPlayer) = text_width(control_font(v), "1¾×") + 16px * scale(theme(v)) * control_scale(v)

"""
True while a VideoPlayer shows its controls over its picture. One that fills a
screen shows them while it's stopped, while its track is dragged, and for a
moment after the mouse moves. One in a page shows them while the mouse is over
it: all the time while it's stopped, and for a moment after the mouse moves
while it plays. A video with no pictures shows its bar of controls all the time.
"""
controls_show(v::VideoPlayer) = begin
  (v.over || v.screen) || return true
  (v.drag || v.sliding) && return true
  stopped = v.media === nothing || !playing(v.media)
  moved = time() - v.stirred < CONTROLS_STAY
  v.screen ? stopped || moved : ishovered(v) && (stopped || moved)
end

"Take `v.fade` a step toward 1 while the controls show, and toward 0 while they don't. It asks for frames until it gets there."
fade!(v::VideoPlayer) = begin
  goal = controls_show(v) ? 1.0 : 0.0
  now = time()
  # The first frame shows them as they are. After a long wait with no frames, the fade starts from where it was.
  step = v.faded == 0 ? 1.0 : clamp(now - v.faded, 0.0, 1 / 30) / FADE
  v.faded = now
  v.fade = goal > v.fade ? min(goal, v.fade + step) : max(goal, v.fade - step)
  v.fade == goal || redraw_in!(v, 1 / 60)
  nothing
end

"""
Draw the controls of a video over the foot of its picture: a shade that
darkens to the foot of the picture, the sign that plays or stops, the track
with the part that has played, the times, the sound button and the speed
button. They're white, since the picture under them is any colour. The speed
button is a ring at 1×, and white all over at any other speed. While the mouse
is on the sound button, the volume slider shows above it.
"""
controls_over(ctx, v::VideoPlayer, m, button, track, strip, picture, speeds, words, sound) = begin
  u = scale(theme(v)) * control_scale(v)
  white = colorant"white"
  shade(ctx, picture.left, strip.top - 48px * u, picture.width, picture.top + picture.height, 0.62)
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_paint_set_color(paint, sk_color(white))
  play_sign(ctx, paint, flt(button.left + button.width / 2), flt(button.top + button.height / 2), flt(button.width / 2), playing(m))
  Skia.sk_paint_delete(paint)
  # The track gets thicker while the mouse is near it, with a knob at the end of the part that has played
  w = window_of(v)
  near = v.drag || (w !== nothing && !(v.dial && sound !== nothing) && within(track, w.mouse, 2px))
  thick = (near ? 6px : 4px) * u
  y = track.top + (track.height - thick) / 2
  rounded_rectangle(ctx, track.left, y, track.width, thick, thick / 2, background=RGBA(1.0, 1.0, 1.0, 0.35))
  full = track.width * played(v)
  full > 0px && rounded_rectangle(ctx, track.left, y, full, thick, thick / 2, background=white)
  if near
    knob = 6px * u
    rounded_rectangle(ctx, track.left + full - knob, y + thick / 2 - knob, 2knob, 2knob, knob, background=white)
  end
  f = control_font(v)
  say(ctx, f, "$(clock(at(v))) / $(clock(span(m)[2]))", words.left, words.top + words.height / 2, white)
  s = speed(v)
  ends = speeds.height / 2   # its ends are round
  if s == 1
    line = 1.5px * u   # a line round it, inside its edge
    rounded_rectangle(ctx, speeds.left + line / 2, speeds.top + line / 2, speeds.width - line, speeds.height - line, ends - line / 2,
                      color=RGBA(1.0, 1.0, 1.0, 0.7), stroke_width=line)
  else
    rounded_rectangle(ctx, speeds.left, speeds.top, speeds.width, speeds.height, ends, background=white)
  end
  said = speed_label(s)
  say(ctx, f, said, speeds.left + speeds.width / 2 - text_width(f, said) / 2, speeds.top + speeds.height / 2, s == 1 ? white : colorant"black")
  sound === nothing && return
  speaker(ctx, flt(sound.left + sound.width / 2), flt(sound.top + sound.height / 2), flt(sound.width / 2), volume(v), muted(v))
  v.dial && slider(ctx, v, slider_room(v, sound, picture))
end

"""
Draw a white speaker, as big as a circle of radius `r` round `(cx, cy)`. A
muted one has a cross in front of it. Any other has one wave in front of it
for a quiet sound and two for a loud one, as `loud` says, from 0 to 1.
"""
speaker(ctx, cx, cy, r, loud, off) = begin
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_paint_set_color(paint, sk_color(colorant"white"))
  # The box and the cone, a little left of the middle, which leaves room for the waves at the right
  body = Skia.sk_path_new()
  points = ((-0.8f0, -0.26f0), (-0.42f0, -0.26f0), (-0.04f0, -0.64f0), (-0.04f0, 0.64f0), (-0.42f0, 0.26f0), (-0.8f0, 0.26f0))
  Skia.sk_path_move_to(body, cx + points[1][1] * r, cy + points[1][2] * r)
  for (x, y) in points[2:end]
    Skia.sk_path_line_to(body, cx + x * r, cy + y * r)
  end
  Skia.sk_path_close(body)
  Skia.sk_canvas_draw_path(ctx, body, paint)
  Skia.sk_path_delete(body)
  Skia.sk_paint_set_style(paint, Skia.SK_PAINT_STYLE_STROKE)
  Skia.sk_paint_set_stroke_width(paint, 0.13f0 * r)
  Skia.sk_paint_set_stroke_cap(paint, Skia.SK_STROKE_CAP_ROUND)
  lines = Skia.sk_path_new()
  if off
    for (y0, y1) in ((-0.3f0, 0.3f0), (0.3f0, -0.3f0))
      Skia.sk_path_move_to(lines, cx + 0.24f0 * r, cy + y0 * r)
      Skia.sk_path_line_to(lines, cx + 0.84f0 * r, cy + y1 * r)
    end
  else
    for (reach, shows) in ((0.36f0, true), (0.72f0, loud >= 0.5))
      shows || continue
      oval = Ref(Skia.sk_rect_t(cx - 0.04f0 * r - reach * r, cy - reach * r, cx - 0.04f0 * r + reach * r, cy + reach * r))
      Skia.sk_path_arc_to_with_oval(lines, oval, -45f0, 90f0, true)
    end
  end
  Skia.sk_canvas_draw_path(ctx, lines, paint)
  Skia.sk_path_delete(lines)
  Skia.sk_paint_delete(paint)
end

"""
Where the volume slider of `v` shows: an upright dark pill over the picture,
above the sound button `sound` and the track. It's shorter over a short picture.
"""
slider_room(v::VideoPlayer, sound, picture) = begin
  u = 1px * scale(theme(v)) * control_scale(v)
  wide, bottom = 28u, sound.top - 20u   # the track's line is about 12u over the button
  tall = clamp(bottom - picture.top - 8u, 48u, 100u)
  (left=sound.left + sound.width / 2 - wide / 2, top=bottom - tall, width=wide, height=tall)
end

"The top and the foot of the track in the volume slider at `room`: loudest at its top, and silent at its foot"
slider_ends(v::VideoPlayer, room) = (pad = 14px * scale(theme(v)) * control_scale(v); (room.top + pad, room.top + room.height - pad))

"Draw the volume slider of `v` at `room`: a dark pill, with a white track that's filled from its foot as far as the volume. A muted video's is empty."
slider(ctx, v::VideoPlayer, room) = begin
  u = scale(theme(v)) * control_scale(v)
  rounded_rectangle(ctx, room.left, room.top, room.width, room.height, room.width / 2, background=RGBA(0.0, 0.0, 0.0, 0.6))
  top, foot = slider_ends(v, room)
  thick = 4px * u
  x = room.left + (room.width - thick) / 2
  rounded_rectangle(ctx, x, top, thick, foot - top, thick / 2, background=RGBA(1.0, 1.0, 1.0, 0.35))
  level = muted(v) ? 0.0 : volume(v)
  full = (foot - top) * level
  full > 0px && rounded_rectangle(ctx, x, foot - full, thick, full, thick / 2, background=colorant"white")
  knob = 6px * u
  rounded_rectangle(ctx, x + thick / 2 - knob, foot - full - knob, 2knob, 2knob, knob, background=colorant"white")
end

"Set the volume from how far up the slider `y` is"
slide!(v::VideoPlayer, y, sound, picture) = begin
  top, foot = slider_ends(v, slider_room(v, sound, picture))
  volume!(v, (foot - y) / (foot - top))
end

"""
What a video in a page shows while its controls are away: a small dark label
in the bottom left corner of its picture, which says how long is left. One that
fills a screen shows only its picture.
"""
resting(ctx, v::VideoPlayer, m, button, track, strip, picture, speeds, words, sound) = begin
  (v.screen || !ready(m)) && return
  u = scale(theme(v))
  f = skia_font(theme(v).family, sized(11pt, theme(v)))
  said = clock(max(0.0, span(m)[2] - at(v)))
  tall, side = 20px * u, 6px * u
  x, y = picture.left + 10px * u, picture.top + picture.height - 10px * u - tall
  rounded_rectangle(ctx, x, y, text_width(f, said) + 2side, tall, 4px * u, background=RGBA(0.0, 0.0, 0.0, 0.6))
  say(ctx, f, said, x + side, y + tall / 2, colorant"white")
end

"A line of `words` that's too long for `room` as lines that fit, cut between two words"
caption_lines(f, words, room) = begin
  lines, line = String[], ""
  for word in split(words)
    longer = isempty(line) ? String(word) : line * " " * word
    if flt(text_width(f, longer)) <= room || isempty(line)
      line = longer
    else
      push!(lines, line)
      line = String(word)
    end
  end
  isempty(line) || push!(lines, line)
  lines
end

"""
Draw `words` over the foot of the picture, which is at `left` and `top` and is
`wide` across and `tall` down. Each line is in the middle, in white letters
with a dark edge, so that it reads over a light picture and over a dark one.
The letters are as big as suits the picture.
"""
captions(ctx, words, left, top, wide, tall) = begin
  isempty(strip(words)) && return
  size = Float32(clamp(round(tall * 0.052f0), 11f0, 60f0))
  f = skia_font("Helvetica Neue", size, "Medium")
  lines = reduce(vcat, [caption_lines(f, l, wide * 0.9f0) for l in split(words, '\n') if !isempty(strip(l))], init=String[])
  edge, fill = Skia.sk_paint_new(), Skia.sk_paint_new()
  for paint in (edge, fill)
    Skia.sk_paint_set_antialias(paint, true)
  end
  Skia.sk_paint_set_style(edge, Skia.SK_PAINT_STYLE_STROKE)
  Skia.sk_paint_set_stroke_width(edge, size * 0.16f0)
  Skia.sk_paint_set_stroke_join(edge, Skia.SK_STROKE_JOIN_ROUND)
  Skia.sk_paint_set_color(edge, sk_color(RGBA(0.0, 0.0, 0.0, 0.85)))
  Skia.sk_paint_set_color(fill, sk_color(colorant"white"))
  # The last line sits a little above the foot of the picture, and the lines before it are over it
  step = size * 1.25f0
  y = top + tall - tall * 0.06f0 - step * (length(lines) - 1)
  for line in lines
    x = left + (wide - flt(text_width(f, line))) / 2
    s = String(line)
    blob = GC.@preserve s Skia.sk_textblob_make_from_text(pointer(s), Csize_t(ncodeunits(s)), f.raw, Skia.SK_TEXT_ENCODING_UTF8)
    Skia.sk_canvas_draw_text_blob(ctx, blob, x, y, edge)
    Skia.sk_canvas_draw_text_blob(ctx, blob, x, y, fill)
    Skia.sk_textblob_unref(blob)
    y += step
  end
  Skia.sk_paint_delete(edge)
  Skia.sk_paint_delete(fill)
end

# --- the mouse and the keyboard ----------------------------------------------------

cursor(::Player) = :hand
# A player that fills a screen is under the mouse wherever the mouse is, so it keeps the arrow
cursor(v::VideoPlayer) = v.screen ? :arrow : :hand

within(r, (x, y), slack=0px) = r.left - slack <= x <= r.left + r.width + slack && r.top - slack <= y <= r.top + r.height + slack

"Go to the part of the file that's under `x` on the track"
scrub!(p::Player, x, track) = begin
  from, to = span(media(p))
  goto!(p, from + (to - from) * clamp(Float64((x - track.left) / track.width), 0.0, 1.0))
end

onkey(p::Player, e::KeyPress{Keys.mouse_left}) = begin
  focus(p)
  found = parts(p)
  found === nothing && return handled
  button, track, strip, picture, speeds = found
  mouse = e.window.mouse
  if p isa VideoPlayer && p.over
    sound = found[7]
    # A click while the controls are away brings them back, and plays or stops as a click on the picture does
    hidden = !controls_show(p)
    p.stirred = time()
    if hidden
      toggle!(p)
    elseif sound !== nothing && p.dial && within(slider_room(p, sound, picture), mouse, 2px)
      p.sliding = true
      slide!(p, mouse[2], sound, picture)
    elseif sound !== nothing && within(sound, mouse, 4px)
      mute!(p, !muted(p))
    elseif within(button, mouse, 4px)
      toggle!(p)
    elseif within(speeds, mouse, 2px)
      speed!(p, next_speed(speed(p)))
    elseif within(track, mouse, 4px)
      p.drag = true
      scrub!(p, mouse[1], track)
    elseif !within(strip, mouse)
      toggle!(p)   # a click on the picture. One between the controls does nothing.
    end
    return handled
  end
  if within(button, mouse, 4px)
    toggle!(p)
  elseif speed_shows(p) && within(speeds, mouse, 2px)
    speed!(p, next_speed(speed(p)))
  elseif within(strip, mouse)
    # A click a little past an end of the track goes to that end. A click on the time does nothing.
    if track.left - 6px <= mouse[1] <= track.left + track.width + 6px
      p.drag = true
      scrub!(p, mouse[1], track)
    end
  else
    toggle!(p)   # a click on the picture
  end
  handled
end

# A drag is the player's, so the nodes above don't act on it too
onmouse(p::Player, e::MouseMove) = begin
  # Controls over a picture come back when the mouse moves, and the track gets thicker as the mouse comes to it
  if p isa VideoPlayer && p.over
    p.stirred = time()
    redraw_in!(p, 0)
    dial!(p, e.position)
    if p.sliding
      Keys.mouse_left in e.window.keys || (p.sliding = false; return nothing)
      found = parts(p)
      found === nothing || found[7] === nothing || slide!(p, e.position[2], found[7], found[4])
      return handled
    end
  end
  (p.drag && Keys.mouse_left in e.window.keys) || (p.drag = false; return nothing)
  found = parts(p)
  found === nothing || scrub!(p, e.position[1], found[2])
  handled
end

"""
Show the volume slider while the mouse is on the sound button, and keep it while
the mouse is on the slider or goes up to it. It goes when the mouse goes
anywhere else.
"""
dial!(v::VideoPlayer, mouse) = begin
  found = parts(v)
  (found === nothing || found[7] === nothing) && return (v.dial = false)
  sound = found[7]
  room = slider_room(v, sound, found[4])
  up = (left=room.left, top=room.top, width=room.width, height=sound.top + sound.height - room.top)
  v.dial = v.sliding || within(sound, mouse, 4px) || (v.dial && within(up, mouse, 8px))
end

onkey(p::Player, ::KeyPress{Keys.space}) = (toggle!(p); handled)
onkey(p::Player, ::KeyPress{Keys.left}) = (goto!(p, at(p) - 5); handled)
onkey(p::Player, ::KeyPress{Keys.right}) = (goto!(p, at(p) + 5); handled)

# ↑ and ↓ make every video louder and quieter, and show the slider for a moment
onkey(v::VideoPlayer, ::KeyPress{Keys.up}) = louder!(v, 0.1)
onkey(v::VideoPlayer, ::KeyPress{Keys.down}) = louder!(v, -0.1)
louder!(v::VideoPlayer, by) = begin
  v.muted && return nothing
  volume!(v, (muted(v) ? 0.0 : volume(v)) + by)
  v.dial = v.over
  v.stirred = time()
  redraw_in!(v, 0)
  handled
end

# < and > as the keyboard types them, so that they're the keys with < and > on them on any keyboard. M as it types it too.
ontype(p::Player, e::Typed) = begin
  if e.char in ('m', 'M') && p isa VideoPlayer && !p.muted
    mute!(p, !muted(p))
    redraw_in!(p, 0)
    return handled
  end
  e.char in ('<', '>') || return nothing
  speed!(p, stepped(speed(p), e.char == '>' ? 1 : -1))
  handled
end

export AudioPlayer, VideoPlayer, toggle!, pause!, speed!, card_bottom, controls_show, has_picture
