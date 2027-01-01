# The player that Windows and Linux have. A Mac tests it too, with the same
# files. It makes no sound: UI_SOUND is "none" here.
@use Test: @test
ENV["UI_MEDIA"] = "ffmpeg"
ENV["UI_SOUND"] = "none"
@use "./media" => Media
@use "./media_libs" open! program
@use "./media_sound" tape RATE
@use Skia

# Windows wakes a task 64 times a second unless a program asks for better, as a window of MiniFB does while it moves
Sys.iswindows() && @ccall "winmm".timeBeginPeriod(1::UInt32)::UInt32

if !open!()
  println("media_ffmpeg_test: skipped, since this computer hasn't got FFmpeg's libraries")
else

const dir = mktempdir()
ffmpeg(args) = run(pipeline(`$(program("ffmpeg")) -loglevel error -y $args`, devnull))

"Each picture of these videos has its own number over its top edge, in 16 squares: white for a 1 and black for a 0. The sound is a tone in each odd second."
numbered(size, rate, seconds; tone=440) = "testsrc2=s=$size:r=$rate:d=$seconds[a];nullsrc=s=16x1:r=$rate:d=$seconds,geq=lum='if(mod(floor(N/pow(2,X)),2),235,16)':cb=128:cr=128," *
  "scale=$(split(size, 'x')[1]):16:flags=neighbor[b];[a][b]overlay=0:0,format=yuv420p[v];sine=f=$tone:r=48000:d=$seconds:samples_per_frame=480,volume='if(mod(floor(t),2),0.5,0)':eval=frame[s]"
make(name, size, rate, seconds, args...) = (file = joinpath(dir, name); ffmpeg(`-filter_complex $(numbered(size, rate, seconds)) -map "[v]" -map "[s]" $(collect(args)) $file`); file)

const long = make("long.mp4", "320x180", 30, 6, "-c:v", "mpeg4", "-g", "90", "-bf", "2", "-q:v", "3", "-c:a", "aac")
const short = make("short.mov", "320x180", 30, 1, "-c:v", "mpeg4", "-g", "12", "-q:v", "3", "-c:a", "pcm_s16le")
const webm = make("small.webm", "320x180", 30, 2, "-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "2M", "-c:a", "libvorbis")
const silent = joinpath(dir, "silent.mp4")
ffmpeg(`-i $long -an -c copy $silent`)
const turned = joinpath(dir, "turned.mov")
ffmpeg(`-display_rotation 90 -i $short -c copy $turned`)
const tone = joinpath(dir, "tone.wav")
ffmpeg(`-f lavfi -i "sine=f=440:r=44100:d=4:samples_per_frame=441,volume='if(mod(floor(t),2),0.5,0)':eval=frame" $tone`)

pixel(image, x, y) = begin
  info, rgba = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_RGBA_8888, Skia.SK_ALPHA_TYPE_UNPREMUL, 1, 1)), zeros(UInt8, 4)
  GC.@preserve info rgba Skia.sk_image_read_pixels(image, pointer_from_objref(info), pointer(rgba), Csize_t(4), Cint(x), Cint(y), Skia.sk_image_caching_hint_t(0))
  Int.(rgba)
end
"The number of the picture"
number(image) = (w = Skia.sk_image_get_width(image); h = Skia.sk_image_get_height(image); sum(pixel(image, round(Int, (i + 0.5) * w / 16), round(Int, 8h / 180))[1] > 128 ? 1 << i : 0 for i in 0:15))
"The number of the picture that `p` shows now, or nothing when it's the one from before"
take(p) = (image = Media.picture(p); image == C_NULL ? nothing : (n = number(image); Skia.sk_image_unref(image); n))

"Wait until `f()` is true, for 10 seconds at the most"
until(f) = begin
  stop = time() + 10
  while true
    f() && return true
    time() > stop && return false
    sleep(0.002)
  end
end
"The next picture that `p` shows"
next(p) = (n = Ref{Any}(nothing); until(() -> (n[] = take(p)) !== nothing); n[])
opened(file; size=(0, 0), args...) = (p = Media.Playback(file; args...); until(() -> Media.ready(p) || Media.failed(p)); Media.watch!(p, size...); p)
"Show `p` as a window does, 60 times a second, until `f()` is true. It gives the numbers of the pictures, each with the time that it was shown at."
show(f, p; most=10) = begin
  seen, start, due = Tuple{Int,Float64}[], time(), time()
  while !f() && time() - start < most
    Media.place!(Media.shown!(p))
    n = take(p)
    n === nothing || push!(seen, (n, position(p)))
    due += 1 / 60
    due > time() ? sleep(due - time()) : (due = time())
  end
  seen
end

# --- opening a file -----------------------------------------------------------------

let p = opened(long)
  @test Media.ready(p) && !Media.failed(p) && !Media.playing(p)
  @test isapprox(Media.duration(p), 6, atol=0.05) && Media.span(p) == (0.0, Media.duration(p))
  @test Media.picture_size(p) == (320, 180) && p.turn == 0
  # The first picture shows before it plays, and only once
  @test Media.busy(p) && next(p) == 0 && !Media.busy(p)
  sleep(0.1)
  @test take(p) === nothing && position(p) == 0
  Media.close!(p)
  @test Media.failed(p) && !Media.playing(p) && position(p) == 0 && take(p) === nothing
  @test until(() -> istaskdone(p.film.task))
end

# A file that isn't a video, and one that isn't there
let notes = joinpath(dir, "notes.mp4")
  write(notes, "This isn't a video")
  @test Media.failed(opened(notes)) && Media.failed(opened(joinpath(dir, "gone.mp4")))
end

# A phone that was held upright: the file says to turn each picture
let p = opened(turned)
  @test Media.picture_size(p) == (180, 320) && p.turn == 270 && next(p) == 0
  Media.close!(p)
end

# Smaller pictures are made for a smaller room, and the room is for the picture once it's upright
for (file, room, made) in ((long, (160, 90), (160, 90)), (turned, (90, 160), (160, 90)))
  p, image = opened(file; size=room), Ref(C_NULL)
  @test until(() -> (image[] = Media.picture(p)) != C_NULL)
  @test (Skia.sk_image_get_width(image[]), Skia.sk_image_get_height(image[])) == made
  Skia.sk_image_unref(image[])
  Media.close!(p)
end

# --- playing --------------------------------------------------------------------------

# Each picture shows at its time, and none is left out
for (file, rate) in ((long, 30), (webm, 30), (silent, 30))
  p = opened(file)
  @test next(p) == 0
  Media.play!(p)
  @test Media.playing(p)
  seen = show(() -> position(p) > 1, p)
  @test length(seen) >= 24 && issorted(first.(seen))
  # The picture is never early, and it's soon enough after its time that nobody sees or hears a difference
  @test all(((n, t),) -> -0.005 <= t - n / rate < 0.09, seen)
  Media.pause!(p)
  at = position(p)
  sleep(0.1)
  @test !Media.playing(p) && position(p) == at
  # It goes on from there
  Media.play!(p)
  @test first(show(() -> position(p) > at + 0.2, p))[1] in round(Int, at * rate) .+ (-1:3)
  Media.close!(p)
end

# It stops at its end by itself, on its last picture. Then it plays from its start.
let p = opened(short)
  next(p)
  Media.play!(p)
  seen = show(() -> !Media.playing(p) && !Media.busy(p), p)
  @test seen[end][1] == 29 && isapprox(position(p), Media.duration(p), atol=0.01)
  Media.play!(p)
  @test show(() -> position(p) > 0.3 && Media.playing(p), p)[1][1] == 0
  Media.close!(p)
end

# A part of a file, from its first picture to its last
let p = opened(long; from=1.5, to=2.2)
  @test next(p) == 45 && Media.span(p) == (1.5, 2.2) && position(p) == 1.5
  Media.play!(p)
  seen = show(() -> !Media.playing(p) && !Media.busy(p), p)
  @test position(p) == 2.2 && seen[end][1] == 65
  Media.play!(p)
  @test show(() -> position(p) < 2 && Media.playing(p), p) isa Vector && next(p) < 60
  Media.close!(p)
end

# --- going to a time ------------------------------------------------------------------------

let p = opened(long)
  next(p)
  # The picture is the one of that time and no other, in any order
  for n in (100, 20, 21, 22, 19, 95, 170, 179, 0, 89, 90, 91, 50)
    Media.seek!(p, n / 30 + 0.01)
    @test position(p) == n / 30 + 0.01
    @test next(p) == n
  end
  # A time past the last picture shows the last one
  Media.seek!(p, 100)
  @test isapprox(position(p), 6, atol=0.05) && next(p) == 179
  # A drag along the track asks for a new time in each frame, and the pictures keep up
  for way in (1:2:80, 80:-2:1)
    seen = Int[]
    for n in way
      Media.seek!(p, n / 30 + 0.01)
      sleep(0.016)
      x = take(p)
      x === nothing || push!(seen, x)
    end
    @test length(seen) > 15 && (isempty(seen) || until(() -> (x = take(p); x === nothing || push!(seen, x); seen[end] == last(way))))
  end
  # While it plays, it plays on from there
  Media.play!(p)
  Media.seek!(p, 3)
  seen = show(() -> position(p) > 3.3, p)
  @test Media.playing(p) && seen[1][1] == 90 && issorted(first.(seen)) && length(seen) >= 8
  Media.close!(p)
end

# --- over and over ------------------------------------------------------------------------------

# The last picture is followed by the first, with no gap between them, by the sound's clock and by the computer's
for muted in (false, true)
  p = opened(short; loop=true, muted, autoplay=true)
  seen = show(() -> p.film.base > 2.4, p)
  numbers = first.(seen)
  steps = mod.(diff(numbers), 30)
  # A busy computer leaves out a few. The step from the last picture to the first is no longer than any other.
  @test length(numbers) >= 50 && all(s -> 1 <= s <= 6, steps) && count(<=(2), steps) > 0.8 * length(steps)
  @test Media.playing(p) && position(p) < 1.01
  Media.pause!(p)
  at = position(p)
  @test 0 <= at <= 1
  Media.play!(p)
  @test show(() -> position(p) > min(at + 0.1, 0.95), p) isa Vector
  Media.close!(p)
end

# --- the sound ------------------------------------------------------------------------------------

"Play `file` from `from` until `to`, and give the left side of the sound that went to the speaker"
record(file, from, to; speed=1, volume=1) = begin
  p = Media.Playback(file)
  until(() -> Media.ready(p))
  Media.speed!(p, speed)
  Media.volume!(p, volume)
  from > 0 && Media.seek!(p, from)
  tape[] = Float32[]
  Media.play!(p)
  until(() -> position(p) >= to || !Media.playing(p))
  Media.close!(p)
  sound = tape[]
  tape[] = nothing
  until(() -> istaskdone(p.film.task))
  sound[1:2:end]
end
"How many times in a second the tone in `sound` goes up through 0"
pitch(sound) = count(i -> sound[i] < 0 <= sound[i+1], 1:length(sound)-1) / (length(sound) / RATE)
"How many seconds into `sound` it isn't silent any more"
starts(sound) = findfirst(x -> abs(x) > 0.02, sound) / RATE

for (file, off) in ((tone, 0.002), (long, 0.03))
  sound = record(file, 0, 1.4)
  @test isapprox(starts(sound), 1, atol=off)
  sound = record(file, 0.6, 1.4)
  @test isapprox(starts(sound), 0.4, atol=off)
  @test isapprox(pitch(sound[RATE ÷ 2:RATE*7÷10]), 440, atol=15)
end
# After a step back, the sound is still there and the pictures aren't. Both go on from there, past the sound that was kept.
let p = opened(long)
  Media.seek!(p, 1)
  Media.play!(p)
  show(() -> position(p) > 3.2, p)
  Media.seek!(p, 1.5)
  times, sound = Float64[], Float32[]
  tape[] = sound
  show(() -> (push!(times, position(p)); times[end] > 5.2), p)
  tape[] = nothing
  @test issorted(times) && times[1] < 1.7
  # The tone is in each odd second. So from 1.5, it sounds for half a second, then rests for one, and sounds for the next.
  loud(from, to) = sqrt(sum(abs2, view(sound, 1+2round(Int, (from - 1.5) * RATE):2round(Int, (to - 1.5) * RATE))) / (2(to - from) * RATE))
  @test loud(1.6, 1.9) > 0.03 && loud(2.1, 2.9) < 0.01 && loud(3.1, 3.9) > 0.03 && loud(4.1, 4.9) < 0.01
  Media.close!(p)
end
# A voice keeps its pitch at every speed
for speed in (0.5, 0.75, 1.5, 2)
  sound = record(tone, 0.5, 1.9; speed)
  @test isapprox(starts(sound), 0.5 / speed, atol=0.06)
  from = round(Int, (0.5 / speed + 0.1) * RATE)
  @test isapprox(pitch(sound[from:from+RATE÷4]), 440, atol=15)
end
# Half as loud
let loud = record(tone, 1, 1.4), half = record(tone, 1, 1.4; volume=0.5)
  middle(s) = maximum(abs, s[RATE ÷ 10:RATE ÷ 4])
  @test isapprox(middle(half), middle(loud) / 2, atol=0.01) && middle(loud) > 0.05
end

# A new speed while it plays moves the clock faster, with no jump
let p = opened(long)
  Media.play!(p)
  show(() -> position(p) > 0.3, p)
  Media.speed!(p, 2)
  @test Media.playing(p)
  show(() -> position(p) > 1, p)
  at, t = position(p), time()
  show(() -> time() > t + 0.5, p)
  @test isapprox(position(p) - at, 2 * (time() - t), atol=0.12)
  Media.close!(p)
end

# --- one at a time, and nobody there ----------------------------------------------------------------

let a = Media.Playback(tone), b = Media.Playback(long), gif = Media.Playback(short; muted=true, loop=true)
  @test until(() -> Media.ready(a) && Media.ready(b) && Media.ready(gif))
  foreach(Media.shown!, (a, b, gif))
  Media.play!(gif); Media.play!(a); Media.play!(b)
  @test !Media.playing(a) && Media.playing(b) && Media.playing(gif) && Media.sounding[] === b
  # They stop once no player has shown them for a second or so. The one with no sound plays on when one shows it again.
  @test until(() -> !Media.playing(b) && !Media.playing(gif))
  Media.shown!(b); Media.shown!(gif)
  @test !Media.playing(b) && Media.playing(gif)
  Media.silence!()
  # A file that's stopped rests after a while, and gives its memory back. It knows where it was.
  b.seen = gif.seen = time() - 100
  Media.pause!(gif)
  Media.seek!(b, 2)
  @test until(() -> b.film.run == 0 && gif.film.run == 0) && until(() -> istaskdone(b.film.task))
  @test Media.ready(b) && position(b) == 2 && Media.duration(b) > 5.9
  Media.shown!(b)
  Media.play!(b)
  @test until(() -> position(b) > 2.2) && position(b) < 3
  foreach(Media.close!, (a, b, gif))
end

# Julia frees a Playback that nothing holds, and its tasks end
let tasks = [(p = opened(long); next(p); p.film.task) for _ in 1:3]
  @test until(() -> (GC.gc(); yield(); all(istaskdone, tasks)))
end

# --- how loud a file is ----------------------------------------------------------------------------------

let l = Media.Levels(tone, 8)
  @test !Media.finished(l) && Media.progress(l) == 0
  @test until(() -> read!(l)) && Media.progress(l) == 1
  # A tone at a half of an eighth, which is how loud the filter `sine` is, in each odd second
  @test Media.level(l, 0, 0.25) < 0.001 && isapprox(Media.level(l, 0.25, 0.5), 0.0625 / sqrt(2), atol=0.002)
end
@test Media.finished(Media.Levels(joinpath(dir, "notes.mp4"), 8))

# --- recording -----------------------------------------------------------------------------------------------

# The microphone of a test is a tone
let r = Media.Recording(joinpath(dir, "memo.m4a"))
  @test Media.microphone() == :yes && !Media.recording(r) && Media.start!(r) && Media.recording(r)
  @test until(() -> Media.elapsed(r) > 0.5) && Media.loudness(r) > 0.5
  Media.stop!(r)
  took = Media.elapsed(r)
  @test !Media.recording(r) && Media.loudness(r) == 0
  p = Media.Playback(r.path)
  @test until(() -> Media.ready(p)) && isapprox(Media.duration(p), took, atol=0.1)
  Media.close!(p)
  @test isapprox(pitch(record(r.path, 0.1, 0.4)[RATE÷20:RATE÷5]), 440, atol=15)
end

end
