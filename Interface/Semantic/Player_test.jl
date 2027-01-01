@use Test: @test
@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl" Window Keys KeyPress KeyRelease onkey
@use "github.com/jkroso/Font.jl/units" px
@use "../abstract" SemanticUI describe
@use "../Geometric"...
@use "../draw" frame rect
@use "../testing"...
@use "../media" Playback Levels ready failed duration span playing volume! picture_size finished progress level sounding silence!
@use "../objc" libobjc sel msg cls
@use "../media" => Media
@use "../media_libs" => Libs
@use Skia
@use "./Player" AudioPlayer VideoPlayer clock parts toggle! pause! speed speed! next_speed stepped speed_label controls_show screen_scale caption_lines has_picture card_bottom key_player CONTROLS_STAY volume muted mute! media slider_room slider_ends
@use "../draw" ishovered
@use "../fonts" skia_font

# A length of time, as a player shows it
@test clock(0) == "0:00"
@test clock(187.9) == "3:07"
@test clock(3787) == "1:03:07"

# Pictures that the app draws play as a file does. The Drawn keeps the time by the clock.
let seen = Any[], d = Media.Drawn((ctx, left, top, wide, high, at) -> push!(seen, (left, top, wide, high, at)), 320, 180, 2)
  @test ready(d) && !failed(d) && duration(d) == 2 && span(d) == (0.0, 2.0) && picture_size(d) == (320, 180)
  @test !playing(d) && position(d) == 0
  Media.seek!(d, 1.5)
  @test position(d) == 1.5
  Media.seek!(d, 9)
  @test position(d) == 2
  # At its end, a play starts it again from its start
  Media.play!(d)
  @test playing(d) && position(d) < 0.5
  Media.speed!(d, 2)
  d.since -= 0.25
  @test 0.5 <= position(d) < 0.9
  Media.pause!(d)
  @test !playing(d) && 0.5 <= position(d) < 0.9
  # It stops at its end by itself, or goes back to its start when it loops
  Media.seek!(d, 1.99); Media.play!(d); d.since -= 1
  @test !playing(Media.place!(d)) && position(d) == 2
  d.loop = true
  Media.seek!(d, 1.99); Media.play!(d); d.since -= 1
  @test playing(Media.place!(d)) && position(d) < 0.5
  Media.pause!(d); Media.seek!(d, 0.5); d.loop = false; d.speed = 1.0

  v = VideoPlayer(source=d, height=180px)
  w = Window(v, size=(400px, 300px))
  frame(w)
  # The player has the shape of the pictures, and the app draws the picture of the Drawn's moment in all of it
  @test has_picture(v) && v.over && muted(v)
  body = rect(v).children[1]
  @test abs(body.width / body.height - 16 / 9) < 0.02
  left, top, wide, high, at = last(seen)
  @test abs(wide - body.width.value) < 1 && abs(high - body.height.value) < 1 && at == 0.5
  # A click on the picture plays it and a second click stops it, and the track goes to a time
  click!(w, (body.left + body.width / 2, body.top + body.height / 3))
  @test playing(d)
  click!(w, (body.left + body.width / 2, body.top + body.height / 3))
  @test !playing(d)
  frame(w)
  track = parts(v)[2]
  click!(w, (track.left + track.width * 0.75, track.top + track.height / 2))
  @test abs(position(d) - 1.5) < 0.1
  # Pictures drawn anew carry on where these were
  d2 = Media.Drawn((a...) -> nothing, 320, 180, 4)
  Media.play!(d)
  v2 = VideoPlayer(source=d2)
  Base.invokelatest(getfield(parentmodule(typeof(v)), :carry!), v2, v)
  @test playing(d2) && abs(position(d2) - position(d)) < 0.1
  Media.pause!(d); Media.pause!(d2)
end

# A click on the speed button goes from 1× to 1.5×, 2×, 0.5× and back to 1×. A speed that < or > gave goes to the next one up.
@test next_speed(1) == 1.5 && next_speed(1.5) == 2 && next_speed(2) == 0.5 && next_speed(0.5) == 1
@test next_speed(0.75) == 1 && next_speed(1.25) == 1.5 && next_speed(1.75) == 2
# < and > go a quarter at a time, and stop at 0.5× and 2×
@test stepped(1, 1) == 1.25 && stepped(1, -1) == 0.75
@test stepped(2, 1) == 2 && stepped(0.5, -1) == 0.5
# The circle shows a part of 1 as a fraction, so that each speed fits in it
@test speed_label(1.0) == "1×" && speed_label(2.0) == "2×"
@test speed_label(0.5) == "½×" && speed_label(0.75) == "¾×" && speed_label(1.25) == "1¼×" && speed_label(1.5) == "1½×" && speed_label(1.75) == "1¾×"
@test speed_label(1.3) == "1.3×"

# A player takes a web address as well as the path of a file. The address stays as it's written.
@test Media.isweb("http://127.0.0.1:8700/a/index.m3u8") && Media.isweb("HTTPS://example.com/a.mp4")
@test !Media.isweb("/tmp/a.mp4") && !Media.isweb("httpd.mp4")
@test Media.place_of("http://127.0.0.1:8700/a/index.m3u8") == "http://127.0.0.1:8700/a/index.m3u8"
@test Media.place_of("a.mp4") == abspath("a.mp4")
let v = VideoPlayer("http://127.0.0.1:8700/a/index.m3u8", length=90)
  @test v.path == "http://127.0.0.1:8700/a/index.m3u8" && v.length == 90
end

# A video that fills a screen has bigger controls on a taller screen, up to a point
@test !VideoPlayer(path="a.mp4").screen
@test screen_scale(VideoPlayer(path="a.mp4", height=600px)) == 1 && screen_scale(VideoPlayer(path="a.mp4", height=1080px)) == 1.5
@test screen_scale(VideoPlayer(path="a.mp4", height=2000px)) == 1.8
# A subtitle that's too long for the picture is cut between two words
let f = skia_font("Helvetica Neue", 20, "Medium")
  @test caption_lines(f, "one two three", 10000f0) == ["one two three"]
  @test caption_lines(f, "one two three", 1f0) == ["one", "two", "three"]
  @test caption_lines(f, "", 100f0) == String[]
end

# The rest plays files: with macOS on a Mac, and with FFmpeg's libraries on Windows and Linux. A Mac tests those too
# when UI_MEDIA is "ffmpeg". No sound comes out.
by_ffmpeg = Media.by_ffmpeg()
by_ffmpeg && (ENV["UI_SOUND"] = "none")
Media.can_play() || println("Player_test: the playing is skipped, since this computer hasn't got FFmpeg's libraries")
if Media.can_play()

"Write a WAV file `seconds` long: a tone in its first half and silence in its second"
tone(path, seconds) = open(path, "w") do io
  rate = 8000
  n = rate * seconds
  write(io, "RIFF", UInt32(36 + 2n), "WAVE", "fmt ", UInt32(16), UInt16(1), UInt16(1), UInt32(rate), UInt32(2rate), UInt16(2), UInt16(16),
        "data", UInt32(2n))
  write(io, [i < n ÷ 2 ? round(Int16, 16384 * sin(2pi * 220 * i / rate)) : Int16(0) for i in 0:n-1])
end

# macOS reads a file, and its timers run, while the app's event loop runs. A test
# has no window open, so it runs the loop itself for a moment at a time.
const CoreFoundation = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
loop(seconds) = by_ffmpeg ? (sleep(seconds); Int32(0)) : ccall((:CFRunLoopRunInMode, CoreFoundation), Int32, (Ptr{Cvoid}, Float64, UInt8),
                      unsafe_load(cglobal((:kCFRunLoopDefaultMode, CoreFoundation), Ptr{Cvoid})), seconds, 0)

"Run the loop until `f()` is true, for 5 seconds at the most. It's true if `f()` came true."
until(f) = begin
  stop = time() + 5
  while !f() && time() < stop
    loop(0.02)
  end
  f()
end

"Press the mouse's button at `from`, drag it to `to`, and let it go there"
drag!(w, from, to) = begin
  move!(w, from)
  w.keys |= Keys.mouse_left
  onkey(w, KeyPress{Keys.mouse_left}(0, w))
  move!(w, to)
  w.keys ⊻= Keys.mouse_left
  onkey(w, KeyRelease{Keys.mouse_left}(0, w))
  frame(w)
end

"Press the mouse's button and let it go where the mouse is, with no move before it"
press_here!(w) = begin
  w.keys |= Keys.mouse_left
  onkey(w, KeyPress{Keys.mouse_left}(0, w))
  w.keys ⊻= Keys.mouse_left
  onkey(w, KeyRelease{Keys.mouse_left}(0, w))
  frame(w)
end

"The middle of a rectangle that a frame laid out"
middle(r) = (r.left + r.width / 2, r.top + r.height / 2)

"How fast the file plays now. It's 0 while the file is stopped."
rate(m::Playback) = by_ffmpeg ? (playing(m) ? m.film.speed : 0.0) : ccall((:objc_msgSend, libobjc), Float32, (Ptr{Cvoid}, Ptr{Cvoid}), m.player, sel("rate"))

const dir = mktempdir()
const sound = joinpath(dir, "tone.wav")
tone(sound, 6)
write(joinpath(dir, "notes.wav"), "This isn't sound")

# --- how loud each part of a file is ---------------------------------------------

let l = Levels(sound, 10)
  @test !finished(l) && progress(l) == 0
  while !read!(l) end
  @test finished(l) && progress(l) == 1
  # A tone that goes half way to as loud as a file can be: the root of the mean of its squares is 0.5 ÷ √2
  @test level(l, 0, 0.5) ≈ 0.5 / sqrt(2) atol=0.01
  @test level(l, 0.5, 1) == 0
end

# A file that isn't sound has no levels to read
let l = Levels(joinpath(dir, "notes.wav"))
  @test finished(l) && level(l, 0, 1) == 0
end

# --- the players in a window ---------------------------------------------------------

@def mutable struct Shelf <: SemanticUI end
describe(s::Shelf) = Column(width(grow=GrowType.Grow), height(grow=GrowType.Grow), padding(10px), child_gap=10px, Alignment.Start, s.children...)

let a = AudioPlayer(sound), other = AudioPlayer(sound), bad = AudioPlayer(joinpath(dir, "notes.wav")), only_sound = VideoPlayer(sound)
  w = Window(Shelf(a, other, bad, only_sound), size=(500px, 400px))
  shown() = (frame(w); true)
  @test until(() -> shown() && ready(a.media) && ready(other.media) && failed(bad.media) && ready(only_sound.media))
  frame(w)
  @test duration(a.media) ≈ 6 atol=0.01
  @test finished(a.levels)
  # A file that can't be played shows a sentence in place of its button and its track
  @test parts(bad) === nothing
  # A video file with sound and no pictures has a button and a track, and no picture
  @test parts(only_sound)[4] === nothing && picture_size(only_sound.media) == (0, 0)

  foreach(p -> volume!(p.media, 0), (a, other, only_sound))   # a test makes no noise
  button, track, _, _ = parts(a)
  # A click on the button plays the file, and a second click stops it
  click!(w, middle(button))
  @test playing(a.media) && sounding[] === a.media
  click!(w, middle(button))
  @test !playing(a.media)
  # A click on the middle of the track goes to the middle of the file
  click!(w, middle(track))
  @test until(() -> shown() && abs(position(a.media) - 3) < 0.1)
  # The click gave the player the keyboard: the space bar plays and stops, and ← goes back 5 seconds, or to the start
  press!(w, Keys.space)
  @test playing(a.media)
  press!(w, Keys.space)
  @test !playing(a.media)
  press!(w, Keys.left)
  @test until(() -> shown() && position(a.media) < 0.05)

  # The speed button is a circle that hangs off the bottom edge of the player, inside its right edge
  _, bars, body, _, speeds = parts(a)
  long = bars.width
  @test speeds.width == speeds.height && speeds.top < body.top + body.height < speeds.top + speeds.height
  @test bars.left + bars.width < speeds.left && speeds.left + speeds.width < body.left + body.width
  # The player takes room for the part under its edge
  @test rect(a).top + rect(a).height ≈ speeds.top + speeds.height
  # The circle shows while the mouse is over the player. It hides when the mouse leaves, and the player keeps its room.
  shows() = !isempty(parts(a)[5].children)
  @test shows()
  tall = rect(a).height
  move!(w, (495px, 395px))
  @test !shows() && rect(a).height == tall
  # While the file plays, the circle shows wherever the mouse is
  toggle!(a); frame(w)
  @test shows()
  pause!(a); frame(w)
  @test !shows()
  # A file plays at 1× until the circle is clicked, and then at 1.5×, 2×, 0.5× and 1× again
  @test speed(a) == 1
  for s in (1.5, 2.0, 0.5, 1.0)
    click!(w, middle(speeds))
    @test speed(a) == s
  end
  # A click on the half of the circle that's under the edge works too
  click!(w, (speeds.left + speeds.width / 2, speeds.top + speeds.height - 3px))
  @test speed(a) == 1.5
  speed!(a, 1)
  # A file that plays changes speed at once
  press!(w, Keys.space)
  @test playing(a.media) && rate(a.media) == 1
  click!(w, middle(speeds))
  @test speed(a) == 1.5 && rate(a.media) == 1.5
  # It plays at that speed again after a stop
  press!(w, Keys.space)
  @test !playing(a.media)
  press!(w, Keys.space)
  @test rate(a.media) == 1.5
  pause!(a)
  # < and > go a quarter slower and faster, and stop at 0.5× and 2×. Other characters do nothing.
  type!(w, ">")
  @test speed(a) == 1.75
  type!(w, ">>>")
  @test speed(a) == 2
  type!(w, "<<<<<<<<")
  @test speed(a) == 0.5
  type!(w, "a.,")
  @test speed(a) == 0.5
  # The track is as long at each speed
  type!(w, ">")
  @test speed(a) == 0.75 && parts(a)[2].width == long
  speed!(a, 1)
  @test speed(a) == 1

  # One file plays at a time
  toggle!(a)
  toggle!(other)
  @test playing(other.media) && !playing(a.media)
  silence!()
  @test !playing(other.media)

  # A file plays on while each frame shows its player
  toggle!(a)
  for _ in 1:40
    frame(w)
    loop(0.03)
  end
  @test playing(a.media)
  # With no frame for a second and a half, the timer stops it
  loop(1.6)
  @test !playing(a.media)
  # And it plays on from there
  at = position(a.media)
  toggle!(a)
  @test until(() -> shown() && position(a.media) > at + 0.05)
  pause!(a)
  @test !playing(a.media)

  # A file stops by itself at its end, and then it plays from its start
  toggle!(other)
  press!(w, Keys.right); press!(w, Keys.right)   # the keyboard is still `a`'s, so this leaves `other` alone
  click!(w, middle(parts(other)[2]) .+ (parts(other)[2].width * 0.48, 0px))
  @test until(() -> shown() && !playing(other.media))
  @test position(other.media) ≈ 6 atol=0.05
  toggle!(other)
  @test until(() -> shown() && playing(other.media) && 0.05 < position(other.media) < 2)
  pause!(other)
end

# --- video ----------------------------------------------------------------------------
#
# ffmpeg makes the test's videos: a picture 160 wide and 90 tall, and the same
# video with a note that says to turn it on its side, as a phone's video has.

ffmpeg = by_ffmpeg ? Libs.program("ffmpeg") : Sys.which("ffmpeg")
if ffmpeg !== nothing
  flat, turned = joinpath(dir, "flat.mp4"), joinpath(dir, "turned.mp4")
  run(pipeline(`$ffmpeg -loglevel error -y -f lavfi -i testsrc=duration=2:size=160x90:rate=10 -pix_fmt yuv420p $flat`, devnull))
  run(pipeline(`$ffmpeg -loglevel error -y -display_rotation 90 -i $flat -c copy $turned`, devnull))
  let v = VideoPlayer(flat, height=180px), t = VideoPlayer(turned, height=180px)
    w = Window(Shelf(v, t), size=(500px, 600px))
    shown() = (frame(w); true)
    # Each player gets its first picture once the file is read
    @test until(() -> shown() && v.still.image != C_NULL && t.still.image != C_NULL)
    @test picture_size(v.media) == (160, 90) && v.media.turn == 0
    # macOS says how big the turned video shows, and the player turns each picture to match
    @test picture_size(t.media) == (90, 160) && t.media.turn in (90, 270)
    button, track, strip, picture = parts(v)
    # The player is as wide as a picture 180px tall, and the picture fills it
    @test rect(v).width ≈ 320px && picture.height == 180px
    # A click on the picture plays the video, and a second click stops it
    click!(w, middle(picture))
    @test playing(v.media)
    @test until(() -> shown() && position(v.media) > 0.2)
    click!(w, middle(picture))
    @test !playing(v.media)
    # A click near the end of the track goes there
    click!(w, (track.left + track.width * 0.75, track.top + track.height / 2))
    @test until(() -> shown() && abs(position(v.media) - 1.5) < 0.1)
    # A video's speed button is the last of its controls, at the right of the row under the track, and < and > change its speed
    speeds = parts(v)[5]
    @test track.top + track.height <= speeds.top && speeds.left + speeds.width <= strip.left + strip.width
    click!(w, middle(speeds))
    @test speed(v) == 1.5
    type!(w, "<")
    @test speed(v) == 1.25
    # The speed is one for every video. One already open changes, and one made after starts there.
    @test speed(t) == 1.25
    later = VideoPlayer(flat, height=90px)
    @test speed(later) == 1.25
    speed!(v, 1)
    @test speed(t) == 1 && speed(later) == 1
    # The turned video is tall and narrow, but wide enough for its controls
    @test rect(t).width ≈ 240px && parts(t)[2].width > 40px
  end

  # A player of part of a file: from 0.5 seconds to 1.2
  let v = VideoPlayer(flat, height=180px, from=0.5, to=1.2), rest = VideoPlayer(flat, height=180px, from=1.5)
    w = Window(Shelf(v, rest), size=(700px, 600px))
    shown() = (frame(w); true)
    # Its first picture is the one at the start of the part
    @test until(() -> shown() && v.still.image != C_NULL && abs(position(v.media) - 0.5) < 0.05)
    @test span(v.media) == (0.5, 1.2)
    # With no `to`, the part goes on to the end of the file
    @test until(() -> shown() && span(rest.media) == (1.5, 2.0) && abs(position(rest.media) - 1.5) < 0.05)
    button, track, strip, picture = parts(v)
    # It stops at the end of the part, as it would at the end of the file
    click!(w, middle(picture))
    @test playing(v.media)
    @test until(() -> shown() && !playing(v.media))
    @test position(v.media) ≈ 1.2 atol=0.05
    # And then it plays from the start of the part
    toggle!(v)
    @test until(() -> shown() && playing(v.media) && position(v.media) < 1.0)
    pause!(v)
    # The track is the part, so a click three quarters of the way along goes three quarters of the way through the part
    click!(w, (track.left + track.width * 0.75, track.top + track.height / 2))
    @test until(() -> shown() && abs(position(v.media) - (0.5 + 0.7 * 0.75)) < 0.05)
    # ← can't go before the part
    press!(w, Keys.left)
    @test until(() -> shown() && abs(position(v.media) - 0.5) < 0.05)
  end

  # A video that plays as a GIF does in a web page: by itself, over and over, and with no sound
  let gif = VideoPlayer(flat, height=90px, screen=true, corners=12px, autoplay=true, loop=true, muted=true), v = VideoPlayer(flat, height=180px)
    w = Window(Shelf(gif, v), size=(500px, 400px))
    shown() = (frame(w); true)
    # It plays as soon as macOS has read it
    @test until(() -> shown() && playing(gif) && has_picture(gif))
    @test ready(gif) && !failed(gif)
    # The video is 2 seconds long. It gets to its end, and starts again from its start.
    @test until(() -> shown() && position(gif.media) > 1.6)
    @test until(() -> shown() && position(gif.media) < 0.5)
    @test playing(gif)
    # It's muted, so it isn't the file that plays: a file with sound plays beside it, and doesn't stop it
    @test sounding[] !== gif.media
    @test until(() -> shown() && ready(v))
    toggle!(v)
    @test playing(v) && playing(gif) && sounding[] === v.media
    pause!(v)
    # With no frame for a second and a half, the timer stops it. It plays on when a frame shows it again.
    loop(1.6)
    @test !playing(gif)
    frame(w)
    @test playing(gif)
    # A video with sound that stopped in the same way waits for a click
    toggle!(v)
    loop(1.6)
    @test !playing(v)
    frame(w)
    @test !playing(v)
    # A click stops the muted video, and it stays stopped while it's away and when it shows again
    picture = parts(gif)[4]
    click!(w, (picture.left + picture.width / 2, picture.top + 10px))   # over the controls, lower down, a click goes along the track
    @test !playing(gif)
    loop(1.6)
    frame(w)
    @test !playing(gif)
    # The picture fills the player, which has round corners
    @test rect(gif).height == 90px && parts(gif)[4].height == 90px
    # Nothing hangs under it. Its track goes across the picture, and its speed button is at the right of the row under the track.
    # A click on it changes the speed.
    _, track, strip, _, speeds = parts(gif)
    @test track.top + track.height <= speeds.top && speeds.left + speeds.width <= strip.left + strip.width
    # It has no sound to turn up or down, so it has no sound button
    @test parts(gif)[7] === nothing
    @test strip.top <= track.top && speeds.top + speeds.height <= strip.top + strip.height
    click!(w, middle(speeds))
    @test speed(gif) == 1.5 && !playing(gif)
    click!(w, middle(speeds))
    @test speed(gif) == 2
    speed!(gif, 1)
  end
  # --- controls over the picture ---
  #
  # A video lays its controls over the foot of its picture, as X.com has them. They show while the mouse is over the player.
  let v = VideoPlayer(flat, height=180px)
    w = Window(Shelf(v), size=(500px, 700px))
    shown() = (frame(w); true)
    @test until(() -> shown() && has_picture(v))
    volume!(v.media, 0)
    let
      button, track, strip, picture, speeds, words = parts(v)
      # The picture fills the player: there's no border and nothing under it. A thing that goes under the player goes under the picture.
      @test v.over && rect(v).height == picture.height == 180px && rect(v).width ≈ 320px
      @test card_bottom(v) == picture.top + picture.height == rect(v).top + rect(v).height
      # Each control is inside the picture, and the times are left of the speed button
      for c in (track, strip, speeds, words)
        @test picture.left <= c.left && c.left + c.width <= picture.left + picture.width + 0.01px
        @test picture.top <= c.top && c.top + c.height <= picture.top + picture.height + 0.01px
      end
      @test words.left + words.width <= speeds.left
      # The track goes across the picture, over a row with the button, then the times
      @test track.top + track.height <= button.top && track.width > picture.width - 30px && button.left < words.left
      # With the mouse away, the controls go. With it over the player, they show.
      move!(w, (495px, 695px)); frame(w)
      @test !controls_show(v)
      move!(w, middle(picture)); frame(w)
      @test ishovered(v) && controls_show(v)
      # They fade in over some frames
      @test until(() -> shown() && v.fade == 1)
      # While it plays, they go once the mouse has been still for a moment
      move!(w, middle(track))
      toggle!(v)
      @test controls_show(v)
      v.stirred = time() - CONTROLS_STAY - 0.1
      @test !controls_show(v)
      @test until(() -> shown() && v.fade == 0)
      # A click while they're away, with no move before it, brings them back and stops it, as a click on the picture does.
      # It doesn't go along the track that's under the mouse.
      was = position(v.media)
      press_here!(w)
      @test !playing(v) && controls_show(v) && abs(position(v.media) - was) < 0.2
      # A click on the speed button changes the speed
      click!(w, middle(speeds))
      @test speed(v) == 1.5
      speed!(v, 1)
      # A click on the track goes to that part of the video
      click!(w, (track.left + track.width * 0.75, track.top + track.height / 2))
      @test until(() -> shown() && abs(position(v.media) - 1.5) < 0.1) && !playing(v)
      # A click on the picture above the controls plays it, and a second one stops it
      click!(w, (picture.left + picture.width / 2, picture.top + 20px))
      @test playing(v)
      click!(w, (picture.left + picture.width / 2, picture.top + 20px))
      @test !playing(v)
      # A click on the times does nothing
      click!(w, middle(words))
      @test !playing(v) && abs(position(v.media) - 1.5) < 0.1

      # The sound button is between the times and the speed button
      sound = parts(v)[7]
      @test sound !== nothing && words.left + words.width <= sound.left && sound.left + sound.width <= speeds.left
      @test volume(v) == 1 && !muted(v)
      # A click on it mutes the video, and a second click turns its sound back on
      click!(w, middle(sound))
      @test muted(v) && volume(v.media) == 0 && !playing(v)
      # Every video is muted: one made later starts with no sound
      later = VideoPlayer(flat, height=90px)
      @test muted(later) && volume(media(later)) == 0
      click!(w, middle(sound))
      @test !muted(v) && volume(v.media) == 1
      # While the mouse is on the sound button, the slider shows above it, over the picture
      @test v.dial
      room = slider_room(v, sound, picture)
      top, foot = slider_ends(v, room)
      @test picture.top <= room.top && room.top + room.height <= sound.top
      # A click a quarter of the way up the slider plays every video a quarter as loud
      click!(w, (room.left + room.width / 2, foot - (foot - top) / 4))
      @test v.dial && isapprox(volume(v), 0.25, atol=0.02) && isapprox(volume(v.media), 0.25, atol=0.02) && !playing(v)
      @test isapprox(volume(media(later)), 0.25, atol=0.02)
      # A drag down to its foot mutes them, and they keep the volume they had for when their sound comes back on
      drag!(w, (room.left + room.width / 2, foot - (foot - top) / 4), (room.left + room.width / 2, foot + 30px))
      @test muted(v) && volume(v.media) == 0 && isapprox(volume(v), 0.25, atol=0.03)
      # The mouse on the picture puts the slider away
      move!(w, middle(picture))
      @test !v.dial
      # Once a click has given the video the keyboard, M mutes it and turns its sound back on. ↑ and ↓ go a tenth at a time.
      type!(w, "m")
      @test !muted(v) && isapprox(volume(v.media), 0.25, atol=0.03)
      type!(w, "m")
      @test muted(v)
      press!(w, Keys.up)
      @test !muted(v) && isapprox(volume(v), 0.1, atol=0.001) && v.dial
      press!(w, Keys.up); press!(w, Keys.up)
      @test isapprox(volume(v.media), 0.3, atol=0.001)
      press!(w, Keys.down)
      @test isapprox(volume(v), 0.2, atol=0.001)
      volume!(v, 1)
      @test volume(v) == 1 && !muted(v) && volume(media(later)) == 1
    end
  end

  # --- the key with ▶︎⏸ on it ---
  #
  # macOS calls a method of the object that `listen_keys!` gave it. A test calls the method as macOS does.
  by_ffmpeg || let key = name -> ccall((:objc_msgSend, libobjc), Int, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), Media.key_target[], sel(name), C_NULL),
      v = VideoPlayer(flat, height=90px, loop=true), other = VideoPlayer(flat, height=90px),
      gif = VideoPlayer(flat, height=90px, autoplay=true, loop=true, muted=true)
    w = Window(Shelf(v, other, gif), size=(500px, 400px))
    shown() = (frame(w); true)
    @test until(() -> shown() && ready(v) && ready(other) && playing(gif))
    foreach(p -> volume!(p.media, 0), (v, other))
    Media.let_go_keys!()
    # The muted video that plays by itself doesn't take the key, and nor does a click that plays it: it makes no sound
    toggle!(gif); toggle!(gif)
    @test playing(gif) && !Media.taking_keys()
    # Playing a video gives it the key
    toggle!(v)
    @test key_player[].value === v && Media.key_target[] != C_NULL && Media.taking_keys()
    # The key stops it, and plays it again
    @test key("toggle:") == 0 && !playing(v)
    @test key("toggle:") == 0 && playing(v)
    # The Control Centre's buttons play and stop it too. Play leaves a video that plays as it is.
    @test key("play:") == 0 && playing(v)
    @test key("pause:") == 0 && !playing(v)
    @test key("pause:") == 0 && !playing(v)
    # Playing another video gives the key to that one, and stopping it leaves the key there
    toggle!(other); toggle!(other)
    @test key_player[].value === other
    @test key("toggle:") == 0 && playing(other) && !playing(v)
    pause!(other)
    # Once the app stops showing the player, the app gives the key back to the other apps, like Music.
    # It no longer answers the key, and it tells macOS that it plays nothing.
    loop(2.1)
    Media.check_keys!()
    centre = msg(cls("MPNowPlayingInfoCenter"), "defaultCenter")
    state() = ccall((:objc_msgSend, libobjc), UInt, (Ptr{Cvoid}, Ptr{Cvoid}), centre, sel("playbackState"))
    answers() = ccall((:objc_msgSend, libobjc), Bool, (Ptr{Cvoid}, Ptr{Cvoid}), msg(Media.command_centre(), "togglePlayPauseCommand"), sel("isEnabled"))
    @test !Media.taking_keys() && state() == 3 && !answers()
    @test key("toggle:") == 100 && !playing(other)
    # Showing it again doesn't take the key back. Playing it does.
    frame(w)
    Media.check_keys!()
    @test key("toggle:") == 100 && !playing(other)
    toggle!(other)
    @test Media.taking_keys() && answers() && state() == 1
    @test key("toggle:") == 0 && !playing(other)
    # Once it has played to its end, the app gives the key back too
    toggle!(other)
    @test until(() -> shown() && !playing(other))
    Media.check_keys!()
    @test !Media.taking_keys() && state() == 3
    pause!(gif)
  end

  # On Windows and Linux an app gives its own way to get the key
  by_ffmpeg && let v = VideoPlayer(flat, height=90px, loop=true), on_key = Ref{Any}(nothing), still = Ref{Any}(nothing), told = Any[]
    let_go!() = (on_key[] === nothing || push!(told, :gone); on_key[] = nothing)
    Media.key_service[] = (listen! = (f; holds) -> (on_key[] = f; still[] = holds), let_go!, taking = () -> on_key[] !== nothing,
                           now_playing! = (state; kwargs...) -> push!(told, state => kwargs[:title]))
    w = Window(Shelf(v), size=(500px, 200px))
    shown() = (frame(w); true)
    @test until(() -> shown() && ready(v))
    volume!(v.media, 0)
    toggle!(v)
    @test playing(v) && Media.taking_keys() && told == [:playing => "flat"]
    on_key[](:toggle)
    @test !playing(v) && last(told) == (:paused => "flat")
    # A paused video on the screen keeps the key. The window makes a frame only when something asks for one.
    frame(w)
    t = time()
    while (left = t + 3 - time()) > 0
      soon = w.wake > 0 ? w.wake : Inf
      sleep(min(soon, left))
      soon < left && frame(w)
    end
    @test still[]() && on_key[](:toggle) && playing(v)
    pause!(v)
    # A video that's gone from the screen doesn't
    sleep(2.1)
    @test !still[]() && !on_key[](:toggle) && !playing(v) && !Media.taking_keys() && last(told) == :gone
    Media.key_service[] = nothing
  end

  # A player that isn't shown hasn't asked macOS for its file
  let v = VideoPlayer(flat)
    @test !ready(v) && !failed(v) && !playing(v) && !has_picture(v)
  end

  # A video bigger than the room it's shown in asks macOS for smaller pictures
  let small = VideoPlayer(flat, height=20px, screen=true, autoplay=true, muted=true)
    w = Window(Shelf(small), size=(500px, 400px))
    shown() = (frame(w); true)
    @test until(() -> shown() && has_picture(small))
    @test small.still.image != C_NULL && Skia.sk_image_get_width(small.still.image) < 160
    pause!(small)
  end

  # The pictures come in sRGB, as macOS shows the video itself. An HD video of #F38020 shows as (241,139,33).
  # Its own numbers, which the pictures had before, are a little darker: about (239,128,30).
  # FFmpeg's engine keeps the video's own numbers, as the browsers of Windows and Linux do.
  orange = joinpath(dir, by_ffmpeg ? "orange.webm" : "orange.mp4")
  lossless = by_ffmpeg ? `-c:v libvpx-vp9 -lossless 1 -color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv` :
                         `-c:v libx264 -crf 0 -x264-params colorprim=bt709:transfer=bt709:colormatrix=bt709:range=tv`
  run(pipeline(`$ffmpeg -loglevel error -y -f lavfi -i color=c=0xF38020:s=64x64:d=1:r=10
                -vf scale=out_color_matrix=bt709:out_range=tv,format=yuv420p $lossless $orange`, devnull))
  let m = Playback(orange), image = Ref(Ptr{Skia.sk_image_t}(C_NULL))
    @test until(() -> ready(m))
    Media.watch!(m)
    Media.play!(m)
    # `picture` gives each picture once, and `until` asks once more after it comes, so keep the first
    @test until(() -> (image[] == C_NULL && (image[] = Media.picture(m)); image[] != C_NULL))
    if image[] != C_NULL
      info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_RGBA_8888, Skia.SK_ALPHA_TYPE_UNPREMUL, 1, 1))
      rgba = zeros(UInt8, 4)
      GC.@preserve info rgba Skia.sk_image_read_pixels(image[], pointer_from_objref(info), pointer(rgba), Csize_t(4), Cint(32), Cint(32), Skia.sk_image_caching_hint_t(0))
      @test all(abs.(Int.(rgba[1:3]) .- (by_ffmpeg ? [239, 128, 30] : [241, 139, 33])) .<= 3)
      Skia.sk_image_unref(image[])
    end
    Media.close!(m)
  end
end

end
