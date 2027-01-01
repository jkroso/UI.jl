# A sound or a video file, as FFmpeg reads it. media_ffmpeg.jl plays one with
# this, and media_stills.jl takes single pictures from one.
#
#     f = open_file("walk.mp4")       # a File, or words that say why it can't be read
#     f.size, f.turn, f.duration      # how big it shows, how far it must turn, and how many seconds it lasts
#     d = decoder(f, f.video, 4)      # what makes pictures of its packets
#     close(f)

@use "./media_libs"... @ff
@use "./media_shared" isweb
@use Skia

"A file that FFmpeg has open"
mutable struct File
  format::Handle               # FFmpeg's AVFormatContext, or C_NULL once it's closed
  video::Int                   # which of its streams has the pictures and which the sound, from 0. -1 for none.
  sound::Int
  start::Float64               # the time that the file calls its start, in seconds. It isn't 0 in every file.
  duration::Float64            # how many seconds it lasts, or 0 when it doesn't say
  guessed::Bool                # FFmpeg guessed the duration from the size of the file, so it may be wrong
  raw::NTuple{2,Int}           # how big its pictures are as they're stored
  size::NTuple{2,Float64}      # and as they show, upright and with the shape that their pixels have
  turn::Int                    # how far each picture must turn to be upright, in degrees clockwise
  step::Float64                # how long each picture shows, in seconds
  bright::Bool                 # its colours are for a brighter screen (HDR), so they have to be changed for this one
  stop::Base.RefValue{Cint}    # not 0 tells FFmpeg to stop waiting for a disk or for a network
end

"FFmpeg asks this while it waits. It stops waiting when the answer isn't 0."
stopped(flag::Ptr{Cint})::Cint = unsafe_load(flag)

# A file of certificates, which a secure web address is checked against. Julia brings one. Linux has its own.
certificates() = begin
  for file in (joinpath(dirname(Sys.BINDIR), "share", "julia", "cert.pem"), joinpath(Sys.BINDIR, "..", "etc", "ssl", "cert.pem"),
               "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/cert.pem")
    isfile(file) && return file
  end
  ""
end

"What FFmpeg is told of a file before it opens it. `growing` is for a stream that's still being made: it's read from its start, and not from now."
ways(path, growing) = begin
  isweb(path) || return Pair{String,String}[]
  o = ["rw_timeout" => "20000000", "reconnect" => "1", "reconnect_on_network_error" => "1", "reconnect_delay_max" => "4", "user_agent" => "Mozilla/5.0 (UI.jl)"]
  file = certificates()
  isempty(file) || push!(o, "ca_file" => file, "tls_verify" => "1")
  growing && push!(o, "live_start_index" => "0")
  o
end

"The stream numbered `i`, from 0"
stream(f::File, i) = unsafe_load(look(f.format, FORMAT.streams), i + 1)
streams(f::File) = Int(look(f.format, FORMAT.count))

"""
Open the file at `path`, or the web address. It gives words in place of a File
when it can't. `stop` is a number that another thread can set to 1, and then
FFmpeg gives up. It can take a while, so call it on a thread of its own.
"""
open_file(path::AbstractString; growing::Bool=false, stop=Ref{Cint}(0)) = begin
  open!() || return "This computer has nothing that can play it"
  f = Ref{Handle}(@ff avformat_alloc_context()::Handle)
  mark!(f[], FORMAT.interrupt, @cfunction(stopped, Cint, (Ptr{Cint},)))
  mark!(f[], FORMAT.interrupt_with, Base.unsafe_convert(Ptr{Cint}, stop))
  options = options_of(ways(path, growing))
  # With `file:` before it, no part of the name of a file is taken for a kind of address
  name = isweb(path) ? String(path) : "file:" * path
  err = GC.@preserve stop @ff avformat_open_input(f::Ref{Handle}, name::Cstring, C_NULL::Handle, options::Ref{Handle})::Cint
  free_options!(options)
  err < 0 && return reason(err)
  err = GC.@preserve stop @ff avformat_find_stream_info(f[]::Handle, C_NULL::Handle)::Cint
  file = finalizer(close, File(f[], -1, -1, 0.0, 0.0, false, (0, 0), (0.0, 0.0), 0, 1 / 30, false, stop))
  err < 0 && (close(file); return reason(err))
  file.video = best(file, VIDEO, -1)
  file.video >= 0 && look(stream(file, file.video), STREAM.disposition) & COVER != 0 && (file.video = -1)
  file.sound = best(file, SOUND, file.video)
  file.video < 0 && file.sound < 0 && (close(file); return "It has no sound and no pictures")
  # The others are left out as the file is read
  for i in 0:streams(file)-1
    i in (file.video, file.sound) || mark!(stream(file, i), STREAM.discard, SKIP_ALL)
  end
  start, long = look(file.format, FORMAT.start), look(file.format, FORMAT.duration)
  file.start = start == NO_TIME ? 0.0 : start / SECOND
  file.duration = long == NO_TIME || long <= 0 ? 0.0 : long / SECOND
  file.guessed = file.duration == 0 || look(file.format, FORMAT.guessed) == 2
  file.video >= 0 && picture_facts!(file)
  file
end

"The stream of the kind `kind` that a person would choose, or -1. `beside` is the stream that it goes with."
best(f::File, kind, beside) = max(-1, Int(@ff av_find_best_stream(f.format::Handle, kind::Cint, (-1)::Cint, beside::Cint, C_NULL::Handle, 0::Cint)::Cint))

"Read how big the pictures of `f` are, how they turn, and how long each shows"
picture_facts!(f::File) = begin
  s = stream(f, f.video)
  c = look(s, STREAM.codec)
  w, h = Int(look(c, CODEC.width)), Int(look(c, CODEC.height))
  f.raw = (w, h)
  aspect = look(s, STREAM.aspect).over > 0 ? look(s, STREAM.aspect) : look(c, CODEC.aspect)
  wide = aspect.over > 0 && aspect.under > 0 ? w * float(aspect) : Float64(w)
  f.turn = turn_of(c)
  f.size = f.turn in (90, 270) ? (Float64(h), wide) : (wide, Float64(h))
  rate = float(look(s, STREAM.rate))
  rate > 0 || (rate = float(look(s, STREAM.base_rate)))
  f.step = 1 <= rate <= 1000 ? 1 / rate : 1 / 30
  f.bright = look(c, CODEC.transfer) in (16, 18)   # the two kinds of HDR: PQ and HLG
  nothing
end

"How far the facts of a stream say its pictures must turn to be upright, in degrees clockwise: 0, 90, 180 or 270"
turn_of(codec) = begin
  sides = look(codec, CODEC.side)
  for i in 0:look(codec, CODEC.sides)-1
    side = sides + i * SIDE_SIZE
    look(side, SIDE.kind) == TURN_FACT || continue
    left = @ff av_display_rotation_get(look(side, SIDE.data)::Handle)::Float64   # it counts the other way
    return isnan(left) ? 0 : mod(90round(Int, -left / 90), 360)
  end
  0
end

Base.close(f::File) = begin
  f.format == C_NULL && return
  GC.@preserve f @ff avformat_close_input(Ref(f.format)::Ref{Handle})::Cvoid
  f.format = C_NULL
  nothing
end

"The time of a packet or of a picture, in seconds from the start of the file, for the number `n` that FFmpeg gives it in the stream `i`"
seconds(f::File, i, n) = n * float(look(stream(f, i), STREAM.tick)) - f.start

"Go to the last place at or before `t` seconds that a decoder can start from. It's false when the file can't."
seek_file!(f::File, t) = begin
  at = round(Int64, (max(t, 0.0) + f.start) * SECOND)
  err = @ff avformat_seek_file(f.format::Handle, (-1)::Cint, typemin(Int64)::Int64, at::Int64, at::Int64, 0::Cint)::Cint
  # A file whose first picture is a little after its start has no place before this one
  err < 0 && (err = @ff avformat_seek_file(f.format::Handle, (-1)::Cint, typemin(Int64)::Int64, at::Int64, typemax(Int64)::Int64, 0::Cint)::Cint)
  err >= 0
end

"The time of the last picture at or before `t` seconds that a decoder can start from, as the file's own list has it, or nothing when it has no list"
start_before(f::File, t) = begin
  s = stream(f, f.video)
  n = floor(Int64, (t + f.start) / float(look(s, STREAM.tick)))
  e = @ff avformat_index_get_entry_from_timestamp(s::Handle, n::Int64, 1::Cint)::Handle   # 1: at or before
  e == C_NULL ? nothing : seconds(f, f.video, look(e, INDEX.time))
end

# AV1 has a decoder in FFmpeg that only works with a graphics chip, so another library decodes it
const BETTER = Dict("av1" => ("libdav1d", "libaom-av1"))

"""
What makes pictures or sound of the packets of the stream `i`, on `threads`
threads of its own, or C_NULL when there's none for its kind. Free it with
`free_decoder!`.
"""
decoder(f::File, i, threads; prepare=nothing) = begin
  s = stream(f, i)
  c = look(s, STREAM.codec)
  id = look(c, CODEC.id)
  codec = C_NULL
  for name in get(BETTER, unsafe_string(@ff avcodec_get_name(id::Cint)::Cstring), ())
    codec == C_NULL && (codec = @ff avcodec_find_decoder_by_name(name::Cstring)::Handle)
  end
  codec == C_NULL && (codec = @ff avcodec_find_decoder(id::Cint)::Handle)
  codec == C_NULL && return C_NULL
  d = @ff avcodec_alloc_context3(codec::Handle)::Handle
  @ff avcodec_parameters_to_context(d::Handle, c::Handle)::Cint
  mark!(d, DECODER.packet_tick, look(s, STREAM.tick))
  mark!(d, DECODER.threads, threads)
  prepare === nothing || prepare(d, codec)
  err = @ff avcodec_open2(d::Handle, codec::Handle, C_NULL::Handle)::Cint
  err < 0 && (free_decoder!(d); return C_NULL)
  d
end
free_decoder!(d) = (d == C_NULL || @ff avcodec_free_context(Ref(d)::Ref{Handle})::Cvoid; nothing)
free_frame!(f) = (f == C_NULL || @ff av_frame_free(Ref(f)::Ref{Handle})::Cvoid; nothing)
free_packet!(p) = (p == C_NULL || @ff av_packet_free(Ref(p)::Ref{Handle})::Cvoid; nothing)
new_frame() = @ff av_frame_alloc()::Handle
new_packet() = @ff av_packet_alloc()::Handle

"How many threads decode pictures of this size. Each thread keeps pictures of its own, so a big video has no more than it needs."
threads_for((w, h)) = clamp(w * h > 2100 * 1200 ? 8 : w * h > 900 * 600 ? 4 : 2, 1, max(1, Sys.CPU_THREADS - 1))

"Start the decoder `d` on `packet`, or tell it that no more come with C_NULL"
decode!(d, packet) = @ff avcodec_send_packet(d::Handle, packet::Handle)::Cint
"Take the next picture or piece of sound that `d` has made into `frame`. It's true when there was one."
take_frame!(d, frame) = (@ff avcodec_receive_frame(d::Handle, frame::Handle)::Cint) >= 0
"Make `d` forget what it was decoding, before it starts at another place"
restart!(d) = (d == C_NULL || @ff avcodec_flush_buffers(d::Handle)::Cvoid; nothing)

"The time of the picture or the sound in `frame`, in seconds from the start of the file, or `otherwise` when it has none"
time_of(f::File, i, frame, otherwise) = begin
  n = look(frame, FRAME.time)
  n == NO_TIME && (n = look(frame, FRAME.pts))
  n == NO_TIME ? otherwise : seconds(f, i, n)
end
"How long the picture in `frame` shows, in seconds"
length_of(f::File, i, frame) = (n = look(frame, FRAME.duration); n > 0 ? n * float(look(stream(f, i), STREAM.tick)) : f.step)

# --- pictures ------------------------------------------------------------------------------

const NO_IMAGE = Ptr{Skia.sk_image_t}(C_NULL)

"What turns a decoder's pictures into Skia's, at the size that they're shown. It's for one thread at a time."
mutable struct Painter
  scaler::Handle
  into::Handle     # an AVFrame that stands for the memory of Skia's picture
end
Painter(threads::Integer=1) = begin
  s = @ff sws_alloc_context()::Handle
  mark!(s, SCALER.flags, 2)            # each pixel of a smaller picture is the mean of the ones that it's made of
  mark!(s, SCALER.threads, threads)
  finalizer(close, Painter(s, new_frame()))
end
Base.close(p::Painter) = begin
  p.scaler == C_NULL && return
  @ff sws_free_context(Ref(p.scaler)::Ref{Handle})::Cvoid
  free_frame!(p.into)
  p.scaler = p.into = C_NULL
  nothing
end

"""
The picture in `frame` as a Skia image, `w` by `h` pixels, or NO_IMAGE when it
can't be made. It's the caller's to unref. FFmpeg writes the pixels straight
into the image's memory. `see` keeps what's see-through in a picture, as a GIF
has it. `bright` changes the colours of an HDR picture to those of this screen.
"""
paint(p::Painter, frame, w::Integer, h::Integer; see::Bool=false, bright::Bool=false) = begin
  w, h = max(1, w), max(1, h)
  # With no bytes to copy, Skia gives memory with nothing in it yet
  data = Skia.sk_data_new_with_copy(C_NULL, Csize_t(4w * h))
  data == C_NULL && return NO_IMAGE
  scale!(p, frame, Ptr{UInt8}(Skia.sk_data_get_data(data)), w, h; bright) && return image_of(data, w, h; see)
  Skia.sk_data_unref(data)
  NO_IMAGE
end

"A Skia image of the pixels in `data`, which it takes: blue, green, red and how solid, each a byte"
image_of(data, w, h; see::Bool=false) = begin
  info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_BGRA_8888, see ? Skia.SK_ALPHA_TYPE_UNPREMUL : Skia.SK_ALPHA_TYPE_OPAQUE, w, h))
  image = Skia.sk_image_new_raster_data(info, data, Csize_t(4w))
  Skia.sk_data_unref(data)
  image
end

"Are the colours of the picture in `frame` red, green and blue, as a GIF's are, and not as a video keeps them?"
in_rgb(frame) = begin
  name = @ff av_get_pix_fmt_name(look(frame, FRAME.format)::Cint)::Cstring
  name != C_NULL && occursin(r"rgb|bgr|gbr|pal8", unsafe_string(name))
end

"Write the picture in `frame` at `bytes`, `w` by `h` pixels. It's false when FFmpeg can't."
scale!(p::Painter, frame, bytes::Ptr{UInt8}, w, h; bright::Bool=false) = begin
  to = p.into
  mark!(to, FRAME.data, bytes)
  mark!(to, FRAME.row, 4w)
  mark!(to, FRAME.width, w)
  mark!(to, FRAME.height, h)
  mark!(to, FRAME.format, BGRA)
  mark!(to, FRAME.range, 2)
  mark!(to, FRAME.matrix, 0)   # RGB
  # The colours stay as the video has them, unless they're for a brighter screen
  mark!(to, FRAME.primaries, bright ? 1 : look(frame, FRAME.primaries))
  mark!(to, FRAME.transfer, bright ? 13 : look(frame, FRAME.transfer))
  # A file that doesn't say how its colours are made has those of an HD video when it's big, and of a TV's when it's small
  look(frame, FRAME.matrix) == 2 && !in_rgb(frame) && mark!(frame, FRAME.matrix, look(frame, FRAME.height) >= 720 ? 1 : 6)
  err = @ff sws_scale_frame(p.scaler::Handle, to::Handle, frame::Handle)::Cint
  mark!(to, FRAME.data, C_NULL)
  err >= 0
end

"How big to make each picture: as big as the file has it, or `(w, h)` when that's smaller. `(w, h)` is for the picture once it's upright."
size_for(f::File, w, h) = begin
  wide, high = f.turn in (90, 270) ? reverse(f.size) : f.size
  w > 0 && h > 0 || return (round(Int, wide), round(Int, high))
  f.turn in (90, 270) && ((w, h) = (h, w))
  (round(Int, w), round(Int, h))
end

# --- sound ---------------------------------------------------------------------------------

"What turns a file's sound into Float32s at one rate, with one or two channels side by side"
mutable struct Mixer
  swr::Handle
  rate::Int
  channels::Int
  form::Tuple{Int,Int,Layout}    # the form of the sound that it takes now
end
Mixer(rate, channels) = finalizer(close, Mixer(C_NULL, rate, channels, (-1, 0, Layout())))
Base.close(m::Mixer) = (m.swr == C_NULL || @ff swr_free(Ref(m.swr)::Ref{Handle})::Cvoid; m.swr = C_NULL; m.form = (-1, 0, Layout()); nothing)

"Add the sound in `frame` to `to`, or what the mixer still has when `frame` is C_NULL. It gives how many frames that was."
mix!(m::Mixer, to::Vector{Float32}, frame) = begin
  planes, n = C_NULL, 0
  if frame != C_NULL
    form = (Int(look(frame, FRAME.format)), Int(look(frame, FRAME.rate)), look(frame, FRAME.channels))
    form == m.form || tune!(m, form)
    planes, n = look(frame, FRAME.planes), Int(look(frame, FRAME.samples))
  end
  m.swr == C_NULL && return 0
  most = Int(@ff swr_get_out_samples(m.swr::Handle, n::Cint)::Cint)
  most <= 0 && return 0
  was = length(to)
  resize!(to, was + most * m.channels)
  got = GC.@preserve to begin
    out = Ref(Ptr{UInt8}(pointer(to, was + 1)))
    Int(@ff swr_convert(m.swr::Handle, out::Ref{Ptr{UInt8}}, most::Cint, planes::Ptr{Ptr{UInt8}}, n::Cint)::Cint)
  end
  resize!(to, was + max(0, got) * m.channels)
  max(0, got)
end

"Get ready for sound of the form `form`: what each sample is, how many in a second, and for which speakers"
tune!(m::Mixer, form) = begin
  close(m)
  kind, rate, channels = form
  given = Ref(channels)
  channels.order == 0 && @ff av_channel_layout_default(given::Ref{Layout}, channels.count::Cint)::Cvoid
  made = Ref{Handle}(C_NULL)
  err = @ff swr_alloc_set_opts2(made::Ref{Handle}, Ref(m.channels == 1 ? MONO : STEREO)::Ref{Layout}, FLOATS::Cint, m.rate::Cint, given::Ref{Layout}, kind::Cint, rate::Cint, 0::Cint, C_NULL::Handle)::Cint
  # FFmpeg makes a sound with one channel quieter in two, and one with many can get too loud. Neither happens on a Mac.
  err >= 0 && channels.count == 1 && m.channels == 2 && @ff av_opt_set(made[]::Handle, "rematrix_volume"::Cstring, "1.4142135"::Cstring, 0::Cint)::Cint
  err >= 0 && channels.count > 2 && @ff av_opt_set(made[]::Handle, "rematrix_maxval"::Cstring, "1"::Cstring, 0::Cint)::Cint
  err >= 0 && (err = @ff swr_init(made[]::Handle)::Cint)
  m.form = form
  if err < 0
    made[] == C_NULL || @ff swr_free(made::Ref{Handle})::Cvoid
    return
  end
  m.swr = made[]
  nothing
end

export File, open_file, stream, seconds, seek_file!, start_before, decoder, free_decoder!, free_frame!, free_packet!, new_frame, new_packet, threads_for,
       decode!, take_frame!, restart!, time_of, length_of, NO_IMAGE, Painter, paint, scale!, image_of, size_for, Mixer, mix!