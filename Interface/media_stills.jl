# Single pictures of a video file, for Windows and Linux: the small picture of a
# file in a folder, and the videos of a web page.
#
#     s = stills("walk.mp4")          # or nothing, for a file that FFmpeg can't read
#     s.size, s.duration              # how big its pictures show, and how many seconds it lasts
#     image, w, h = still(s, 2.5)     # Skia's picture of 2.5 seconds after its start. It's yours to unref.
#     close(s)
#
# The thread that asks for a picture waits for it. The next picture takes a
# ms or a few, and one from somewhere else in the file takes about 50, so a
# video can play this way in a web page. media_ffmpeg.jl plays one with no
# such waits, and with its sound.

@use "./media_shared" isweb
@use "./media_libs"... @ff
@use "./media_file"...
@use Skia

"A video file that single pictures are taken from. It's for one thread at a time."
mutable struct Stills
  file::File
  decoder::Handle
  packet::Handle
  painter::Painter
  now::Handle          # the picture of the times from `at` to `till`
  next::Handle         # and the one after it
  at::Float64
  till::Float64
  fresh::Bool          # nothing is decoded yet at this place
  ended::Bool          # the decoder has been told that no more comes
  most::Int            # the most pixels across or down that its pictures are made with
  size::NTuple{2,Int}  # how big they're made
  duration::Float64
end

"The video in the file at `path`, or nothing when it has no pictures or can't be read. None of its pictures is wider or taller than `most` pixels."
stills(path::AbstractString; most::Integer=4096) = begin
  isweb(path) || isfile(path) || return nothing
  f = open_file(path)
  f isa String && return nothing
  f.sound < 0 || mark!(stream(f, f.sound), STREAM.discard, SKIP_ALL)
  d = f.video < 0 ? C_NULL : decoder(f, f.video, threads_for(f.raw))
  d == C_NULL && (close(f); return nothing)
  finalizer(close, Stills(f, d, new_packet(), Painter(4), new_frame(), new_frame(), NaN, NaN, true, false, most, shape(f, most), f.duration))
end

"How big the pictures of `f` are made, upright and with square pixels, when none may be wider or taller than `most`"
shape(f::File, most) = begin
  w, h = f.size
  k = min(1.0, most / max(w, h, 1))
  (max(1, round(Int, w * k)), max(1, round(Int, h * k)))
end

Base.close(s::Stills) = begin
  s.decoder == C_NULL && return
  free_decoder!(s.decoder)
  free_packet!(s.packet)
  free_frame!(s.now)
  free_frame!(s.next)
  s.decoder = s.packet = s.now = s.next = C_NULL
  close(s.painter)
  close(s.file)
  nothing
end

"Decode the picture after the last one into `frame`. It's false at the end of the file. What's before the time `t` can be left out."
decode_next!(s::Stills, frame, t=-Inf) = begin
  f = s.file
  while true
    take_frame!(s.decoder, frame) && return true
    s.ended && return false
    if (@ff av_read_frame(f.format::Handle, s.packet::Handle)::Cint) < 0
      decode!(s.decoder, C_NULL)
      s.ended = true
      continue
    end
    if look(s.packet, PACKET.stream) == f.video
      n = look(s.packet, PACKET.pts)
      mark!(s.decoder, DECODER.skip, n != NO_TIME && seconds(f, f.video, n) + 0.25 < t ? SKIP_LOOSE : SKIP_NONE)
      decode!(s.decoder, s.packet)
    end
    @ff av_packet_unref(s.packet::Handle)::Cvoid
  end
end

"Make the next picture the one of now, and decode the one after it. It's false when there's none."
advance!(s::Stills, t=-Inf) = begin
  f = s.file
  if s.fresh
    decode_next!(s, s.next, t) || return false
    s.fresh = false
    s.till = time_of(f, f.video, s.next, 0.0)
  end
  s.till == Inf && return false
  s.now, s.next = s.next, s.now
  s.at = s.till
  @ff av_frame_unref(s.next::Handle)::Cvoid
  s.till = decode_next!(s, s.next, t) ? time_of(f, f.video, s.next, s.at + f.step) : Inf
  true
end

"Go to another place in the file, from which the picture of the time `t` can be decoded"
move!(s::Stills, t) = begin
  f, limit = s.file, t
  for _ in 1:5
    seek_file!(f, limit) || return false
    restart!(s.decoder)
    s.at = s.till = NaN
    s.fresh, s.ended = true, false
    advance!(s, t) || return false
    (s.at <= t + 1e-4 || limit <= 0) && return true
    # A file lists its pictures by when they're decoded, so the one it gave shows after this time
    limit = max(0.0, limit - max(0.5, 2 * (s.at - limit)))
  end
  true
end

"Find the picture that shows at `t` seconds. It's false when there's none."
find!(s::Stills, t) = begin
  s.at <= t + 1e-4 && t + 1e-4 < s.till && return true
  near = s.at <= t + 1e-4 && (s.till == Inf || t < s.till + 1 || (key = start_before(s.file, t); key !== nothing && key <= s.till))
  near || move!(s, t) || return !isnan(s.at)
  while s.till <= t + 1e-4
    advance!(s, t) || break
  end
  true
end

"""
The picture of the video at `t` seconds after its start, with how wide and tall
it is, or nothing when it can't be read. A time past the end gives the last one.
"""
still(s::Stills, t::Real) = begin
  s.decoder == C_NULL && return nothing
  find!(s, max(0.0, Float64(t))) || return nothing
  f, (w, h) = s.file, s.size
  image = upright(s.painter, s.now, f.turn, w, h; bright=f.bright)
  image == NO_IMAGE ? nothing : (image, w, h)
end

"""
The picture in `frame`, turned by `turn` degrees clockwise, as a Skia image `w`
by `h` pixels, or NO_IMAGE. `see` and `bright` are as `paint` has them.
"""
upright(p::Painter, frame, turn, w, h; see::Bool=false, bright::Bool=false) = begin
  turn == 0 && return paint(p, frame, w, h; see, bright)
  wide, high = turn == 180 ? (w, h) : (h, w)
  flat = Matrix{UInt32}(undef, wide, high)
  GC.@preserve flat scale!(p, frame, Ptr{UInt8}(pointer(flat)), wide, high; bright) || return NO_IMAGE
  data = Skia.sk_data_new_with_copy(C_NULL, Csize_t(4w * h))
  out = unsafe_wrap(Array, Ptr{UInt32}(Skia.sk_data_get_data(data)), (w, h))
  @inbounds if turn == 90
    for y in 1:h, x in 1:w; out[x, y] = flat[y, high-x+1]; end
  elseif turn == 180
    for y in 1:h, x in 1:w; out[x, y] = flat[wide-x+1, high-y+1]; end
  else
    for y in 1:h, x in 1:w; out[x, y] = flat[wide-y+1, x]; end
  end
  image_of(data, w, h; see)
end

export Stills, stills, still, advance!, upright
