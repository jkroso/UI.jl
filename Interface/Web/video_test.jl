# The videos and the moving pictures of a web page. macOS reads them on a Mac,
# and FFmpeg's libraries do on Windows and Linux, or on a Mac when UI_MEDIA is
# "ffmpeg".
@use Test: @test
@use Skia
@use "./video" => Film
@use "./reel_times" timing
@use "./main" => Web

const clip = joinpath(@__DIR__, "test_clip.mp4")
moving(kind) = read(joinpath(@__DIR__, "test_moving.$kind"))

"The red, green, blue and solid of a pixel of a Frame, each from 0 to 255"
pixel(f, x, y) = begin
  info, rgba = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_RGBA_8888, Skia.SK_ALPHA_TYPE_UNPREMUL, 1, 1)), zeros(UInt8, 4)
  GC.@preserve info rgba Skia.sk_image_read_pixels(f.image, pointer_from_objref(info), pointer(rgba), Csize_t(4), Cint(x), Cint(y), Skia.sk_image_caching_hint_t(0))
  Int.(rgba)
end
red(c) = c[1] > 200 && c[2] < 60 && c[3] < 60 && c[4] > 200

# How long each picture shows, and how many times they run, from the bytes alone. This is the same on every system.
@test timing(moving("gif")) == ([0.5, 0.5, 0.5], Inf)
@test timing(moving("png")) == ([0.5, 0.5, 0.5], 2.0)
@test timing(moving("webp")) == ([0.5, 0.5, 0.5], 2.0)
# A file that's cut off gives what was read before that, and one with nothing in it gives nothing
@test length(timing(moving("gif")[1:end÷2])[1]) < 3 && timing(Vector{UInt8}("GIF89a")) == (Float64[], 1.0) && timing(UInt8[]) == (Float64[], 1.0)

if !Film.can_play()
  println("video_test: the rest is skipped, since this computer hasn't got FFmpeg's libraries")
else

# The picture of any moment of a video, in any order. The one that shows already is given again.
for v in (Film.video(clip), Film.video(read(clip), "clip.mp4"))
  @test (v.wide, v.high) == (64, 48) && isapprox(v.long, 2, atol=0.05)
  start, later = Film.frame(v, 0.0), Film.frame(v, 1.5)
  @test start !== nothing && later !== nothing && later !== start && (later.wide, later.high) == (64, 48)
  @test Film.frame(v, 1.5) === later
  same(a, b) = all(maximum(abs.(pixel(a, x, y) .- pixel(b, x, y))) < 6 for x in 2:10:62, y in 2:10:46)
  @test same(Film.frame(v, 0.0), start) && same(Film.frame(v, 1.5), later)
  @test Film.frame(v, 99) !== nothing
  file = v.file
  close(v)
  @test Film.frame(v, 0.0) === nothing && (isempty(file) || !isfile(file))
end
@test Film.video(joinpath(@__DIR__, "none.mp4")) === nothing && Film.video(Vector{UInt8}("no video"), "a.mp4") === nothing && Film.video(UInt8[]) === nothing

# A red square at the left, in the middle and at the right, for half a second each
for (kind, runs) in ("gif" => Inf, "png" => 2, "webp" => 2)
  r = Film.reel(moving(kind))
  @test (r.wide, r.high) == (40, 20) && r.starts == [0.0, 0.5, 1.0] && r.long == 1.5 && r.runs == runs
  # Whether each of the three places is red, at the time `t`
  places(t) = [red(pixel(Film.frame(r, t), x, 10)) for x in (7, 20, 33)]
  @test places(0.1) == [1, 0, 0] && places(0.6) == [0, 1, 0] && places(1.4) == [0, 0, 1] && places(1.6) == [1, 0, 0]
  # Pictures that weren't kept are read again, in any order
  fill!(r.frames, nothing)
  @test places(1.4) == [0, 0, 1] && places(0.1) == [1, 0, 0] && places(0.6) == [0, 1, 0]
  # A file that has stopped shows its last picture
  @test places(99) == (runs == Inf ? [1, 0, 0] : [0, 0, 1])
  close(r)
  @test Film.frame(r, 0.6) !== nothing
end
@test Film.reel(Vector{UInt8}("GIF89a and then nonsense")) === nothing && Film.reel(read(clip)) === nothing

# In a page, as a <video> and as an <img>
let p = Web.page("""<!DOCTYPE html><body style="margin:0"><video src="a.mp4" autoplay muted style="display:block"></video><img src="a.webp" style="display:block"></body>""";
                 wide=100, at=0.7, load=src -> src == "a.mp4" ? read(clip) : src == "a.webp" ? moving("webp") : nothing)
  @test p.tall == 68 && Web.moving(p)
end

end
