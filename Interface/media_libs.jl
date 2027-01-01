# The calls of FFmpeg's libraries, which play sound and video on Windows and
# Linux. A Mac plays them itself, so it only loads these when a test asks for
# them: see media.jl.
#
#     open!() || return           # false when this computer hasn't got them
#     f = @ff av_frame_alloc()::Ptr{Cvoid}
#     width = look(f, FRAME.width)
#
# The libraries aren't linked to. They're looked for the first time that
# something asks for them, in this order:
#
#   1. the folder that the variable UI_FFMPEG names
#   2. a folder called `ffmpeg` beside the program, or in the `share` folder next to it, which is where an app keeps its own
#   3. the package FFMPEG_nogpl_jll, if Julia has it
#
# So an app that never plays a sound never loads them.
#
# FFmpeg gives its facts as C structs. Where a fact is in its struct is the
# same on the three systems, and for every version of a library with the same
# first number. So this reads the first number of each library, and takes no
# other than the ones it knows.

@use Libdl

const Handle = Ptr{Cvoid}

# Each library: its name, the first number of the version that's known here, and the functions that are called
const LIBRARIES = (
  (:avutil, 61, (:avutil_version, :av_log_set_level, :av_frame_alloc, :av_frame_free, :av_frame_unref, :av_frame_ref, :av_frame_move_ref, :av_frame_clone,
                 :av_frame_get_buffer, :av_dict_set, :av_dict_free, :av_dict_get, :av_opt_set, :av_opt_set_int, :av_strerror, :av_display_rotation_get,
                 :av_hwdevice_ctx_create, :av_hwframe_transfer_data, :av_buffer_ref, :av_buffer_unref, :av_channel_layout_default, :av_malloc, :av_free,
                 :av_hwdevice_get_hwframe_constraints, :av_get_pix_fmt_name)),
  (:swresample, 7, (:swresample_version, :swr_alloc_set_opts2, :swr_init, :swr_convert, :swr_free, :swr_get_out_samples)),
  (:swscale, 10, (:swscale_version, :sws_alloc_context, :sws_free_context, :sws_scale_frame)),
  (:avcodec, 63, (:avcodec_version, :avcodec_find_decoder, :avcodec_find_decoder_by_name, :avcodec_find_encoder_by_name, :avcodec_alloc_context3,
                  :avcodec_free_context, :avcodec_parameters_to_context, :avcodec_parameters_from_context, :avcodec_open2, :avcodec_send_packet,
                  :avcodec_receive_frame, :avcodec_send_frame, :avcodec_receive_packet, :avcodec_flush_buffers, :av_packet_alloc, :av_packet_free,
                  :av_packet_unref, :av_packet_move_ref, :av_packet_rescale_ts, :avcodec_get_hw_config, :avcodec_get_name)),
  (:avformat, 63, (:avformat_version, :avformat_alloc_context, :avformat_open_input, :avformat_close_input, :avformat_find_stream_info, :av_find_best_stream,
                   :av_read_frame, :avformat_seek_file, :avformat_index_get_entry_from_timestamp, :avformat_alloc_output_context2, :avformat_new_stream,
                   :avformat_write_header, :av_interleaved_write_frame, :av_write_trailer, :avio_open, :avio_open2, :avio_closep, :avio_read,
                   :avformat_free_context, :avformat_network_init)),
  (:avfilter, 12, (:avfilter_version, :avfilter_graph_alloc, :avfilter_graph_free, :avfilter_graph_parse2, :avfilter_graph_config, :avfilter_graph_get_filter,
                   :av_buffersrc_add_frame, :av_buffersink_get_frame)))

const NAMES = Symbol[f for (_, _, names) in LIBRARIES for f in names]
const ADDRESS = fill(C_NULL, length(NAMES))   # where each function is, in the order of NAMES. They're C_NULL until `open!` has found them.

# What `open!` found: nothing before the first time, and then whether it has the libraries
const found = Ref{Union{Nothing,Bool}}(nothing)
const opening = ReentrantLock()
# The folder that the libraries and the programs `ffmpeg` and `ffprobe` are in, or "" when they're a package's
const home = Ref("")

# What's found is of this process. A built app is a saved image of another.
__init__() = (fill!(ADDRESS, C_NULL); found[] = nothing; home[] = ""; nothing)

"""
Call a function of FFmpeg: `@ff av_read_frame(f::Handle, p::Handle)::Cint`.
Other threads can free memory while it runs, since some of them wait for a disk
or a network.
"""
macro ff(call)
  f, T = call.args
  i = findfirst(==(f.args[1]), NAMES)
  i === nothing && error("$(f.args[1]) isn't in the list of FFmpeg's functions in media_libs.jl")
  address = Expr(:$, :($(GlobalRef(@__MODULE__, :ADDRESS))[$i]))
  esc(:(@ccall gc_safe=true $(Expr(:(::), Expr(:call, address, f.args[2:end]...), T))))
end

const PACKAGE = Base.PkgId(Base.UUID("a6892c6b-5768-548c-b024-ff8dabf482c5"), "FFMPEG_nogpl_jll")

"The folders in which an app can keep the libraries"
places() = filter!(!isempty, [get(ENV, "UI_FFMPEG", ""), joinpath(Sys.BINDIR, "ffmpeg"), joinpath(dirname(Sys.BINDIR), "share", "ffmpeg")])

"The name of a library's file, for the first number of its version"
file_name(name, major) = Sys.iswindows() ? "$name-$major.dll" : Sys.isapple() ? "lib$name.$major.dylib" : "lib$name.so.$major"

"The folder of Julia's own libraries"
julias_own() = Sys.iswindows() ? Sys.BINDIR : joinpath(dirname(Sys.BINDIR), "lib", "julia")

# The libraries of Julia that the others call
const JULIAS = r"^(lib)?(z|zlib1|crypto|ssl|pcre2-8)([-.]|$)"

"""
The libraries in `dir`, open, or nothing when one of them isn't there or can't
be opened. In an app they find the others that they call by themselves. In a
folder anywhere else they may not, so then those are opened first.
"""
open_in(dir) = begin
  files = [joinpath(dir, file_name(name, major)) for (name, major, _) in LIBRARIES]
  all(isfile, files) || return nothing
  opened = [Libdl.dlopen(p; throw_error=false) for p in files]
  if any(isnothing, opened)
    library(p) = occursin(r"\.(dll|dylib|so)(\.\d+)*$", p)
    own = isdir(julias_own()) ? filter(p -> library(p) && occursin(JULIAS, basename(p)), readdir(julias_own(), join=true)) : String[]
    rest = [own; filter(p -> library(p) && !(p in files), readdir(dir, join=true))]
    # Each is tried until it opens: one that calls another can't open before the other has, on a system that looks for it by name
    while !isempty(rest)
      left = filter(p -> Libdl.dlopen(p; throw_error=false) === nothing, rest)
      length(left) == length(rest) && break
      rest = left
    end
    opened = [Libdl.dlopen(p; throw_error=false) for p in files]
  end
  any(isnothing, opened) ? nothing : Ptr{Cvoid}[opened...]
end

"The package's libraries, open, or nothing when Julia hasn't got the package"
open_package() = begin
  m = try
    Base.require(PACKAGE)
  catch
    return nothing
  end
  get_it(name) = Base.invokelatest(getglobal, m, name)
  opened = [Libdl.dlopen(Base.invokelatest(string, get_it(Symbol(:lib, name))); throw_error=false) for (name, _, _) in LIBRARIES]
  any(isnothing, opened) ? nothing : Ptr{Cvoid}[opened...]
end

"""
Find FFmpeg's libraries, the first time it's called. It's false when this
computer hasn't got them, or has others than the ones that are known here. It
can take a moment, so call it on a thread of its own where a person waits.
"""
open!() = begin
  known = found[]
  known === nothing || return known
  lock(opening) do
    found[] === nothing || return found[]
    opened = nothing
    for dir in places()
      opened = open_in(dir)
      opened === nothing || (home[] = dir; break)
    end
    opened === nothing && (opened = open_package())
    opened === nothing && return (found[] = false)
    i = 0
    for (lib, (name, major, names)) in zip(opened, LIBRARIES)
      for f in names
        at = Libdl.dlsym(lib, f; throw_error=false)
        at === nothing && return (found[] = false)
        ADDRESS[i += 1] = at
      end
      version = ccall(ADDRESS[i - length(names) + 1], UInt32, ())
      version >> 16 == major || return (found[] = false)
    end
    ccall(ADDRESS[findfirst(==(:av_log_set_level), NAMES)], Cvoid, (Cint,), -8)   # it would write what it finds odd in a file to the terminal
    found[] = true
  end
end

"The program `name` of FFmpeg that comes with the libraries, `ffmpeg` or `ffprobe`, as a command, or nothing when there's none"
program(name::AbstractString) = begin
  open!() || return nothing
  exe = Sys.iswindows() ? "$name.exe" : name
  if !isempty(home[])
    file = joinpath(home[], exe)
    isfile(file) || return nothing
    key = Sys.iswindows() ? "PATH" : Sys.isapple() ? "DYLD_FALLBACK_LIBRARY_PATH" : "LD_LIBRARY_PATH"
    return addenv(`$file`, key => join(filter!(!isempty, [home[], julias_own(), get(ENV, key, "")]), Sys.iswindows() ? ';' : ':'))
  end
  m = Base.require(PACKAGE)
  try
    Base.invokelatest(Base.invokelatest(getglobal, m, Symbol(name)))
  catch
    nothing
  end
end

# --- where each fact is in its struct ------------------------------------------------------
#
# A place is how many bytes from the start of the struct the fact is, and what kind of number it is.

"Where a fact of the type `T` is in a struct"
struct Place{T}
  at::Int
end

"Read a fact of the struct at `p`"
look(p::Ptr, place::Place{T}) where {T} = unsafe_load(Ptr{T}(p + place.at))
"Change a fact of the struct at `p`"
mark!(p::Ptr, place::Place{T}, value) where {T} = unsafe_store!(Ptr{T}(p + place.at), convert(T, value))

"A fraction, as FFmpeg has them"
struct Ratio
  over::Cint
  under::Cint
end
Base.float(r::Ratio) = r.under == 0 ? 0.0 : r.over / r.under

"Which speakers each sound of a file is for, as FFmpeg has it"
struct Layout
  order::Cint
  count::Cint
  mask::UInt64
  opaque::Handle
end
Layout() = Layout(0, 0, 0, C_NULL)
const STEREO = Layout(1, 2, 3, C_NULL)
const MONO = Layout(1, 1, 4, C_NULL)

const FORMAT = (pb=Place{Handle}(32), flags_now=Place{Cint}(40), count=Place{Cuint}(44), streams=Place{Ptr{Handle}}(48), start=Place{Int64}(96), duration=Place{Int64}(104),
                flags=Place{Cint}(128), metadata=Place{Handle}(192), interrupt=Place{Handle}(216), interrupt_with=Place{Handle}(224), guessed=Place{Cint}(300))
const STREAM = (codec=Place{Handle}(16), tick=Place{Ratio}(32), start=Place{Int64}(40), duration=Place{Int64}(48), frames=Place{Int64}(56), disposition=Place{Cint}(64),
                discard=Place{Cint}(68), aspect=Place{Ratio}(72), metadata=Place{Handle}(80), rate=Place{Ratio}(88), base_rate=Place{Ratio}(204))
const CODEC = (kind=Place{Cint}(0), id=Place{Cint}(4), side=Place{Handle}(32), sides=Place{Cint}(40), format=Place{Cint}(44), width=Place{Cint}(72), height=Place{Cint}(76),
               aspect=Place{Ratio}(80), transfer=Place{Cint}(108), channels=Place{Layout}(128), rate=Place{Cint}(152))
const SIDE = (data=Place{Handle}(0), size=Place{Csize_t}(8), kind=Place{Cint}(16))
const SIDE_SIZE = 24
const PACKET = (pts=Place{Int64}(8), dts=Place{Int64}(16), size=Place{Cint}(32), stream=Place{Cint}(36), flags=Place{Cint}(40), duration=Place{Int64}(64))
const FRAME = (data=Place{Ptr{UInt8}}(0), row=Place{Cint}(64), planes=Place{Ptr{Ptr{UInt8}}}(96), width=Place{Cint}(104), height=Place{Cint}(108), samples=Place{Cint}(112),
               format=Place{Cint}(116), pts=Place{Int64}(136), rate=Place{Cint}(180), flags=Place{Cint}(276), range=Place{Cint}(280), primaries=Place{Cint}(284), transfer=Place{Cint}(288),
               matrix=Place{Cint}(292), time=Place{Int64}(304), hardware=Place{Handle}(328), cut_top=Place{Csize_t}(344), channels=Place{Layout}(384), duration=Place{Int64}(408))
const DECODER = (tick=Place{Ratio}(84), packet_tick=Place{Ratio}(92), bits=Place{Int64}(56), flags=Place{Cint}(64), format=Place{Cint}(136), get_format=Place{Handle}(192),
                 rate=Place{Cint}(344), sound_format=Place{Cint}(348), channels=Place{Layout}(352), frame_size=Place{Cint}(376), device=Place{Handle}(560), extra_frames=Place{Cint}(572),
                 threads=Place{Cint}(656), thread_kind=Place{Cint}(660), skip=Place{Cint}(704))
const HARDWARE = (format=Place{Cint}(0), ways=Place{Cint}(4), device=Place{Cint}(8))
const SCALER = (flags=Place{Cuint}(16), threads=Place{Cint}(40))
const ENTRY = (key=Place{Cstring}(0), value=Place{Cstring}(8))
const INDEX = (time=Place{Int64}(8),)

# --- FFmpeg's numbers -----------------------------------------------------------------------

const NO_TIME = typemin(Int64)
const END_OF_FILE = Cint(-541478725)
const AGAIN = Cint(Sys.isapple() ? -35 : -11)   # it needs more before it can give any
const EXIT = Cint(-1414092869)
const SECOND = 1_000_000                        # the ticks in a second of the times of a whole file
const VIDEO, SOUND = Cint(0), Cint(1)
const BGRA, RGBA = Cint(28), Cint(26)
const FLOATS, FLOAT_PLANES = Cint(3), Cint(8)   # samples as Float32s: with the channels side by side, and each channel on its own
const SKIP_NONE, SKIP_LOOSE, SKIP_ALL = Cint(0), Cint(8), Cint(48)   # which pictures a decoder leaves out: none, the ones that no other needs, or all
const COVER = Cint(1024)                        # a stream that's one picture, like the cover of an album
const KEY = Cint(1)                             # a packet that a decoder can start from
const TURN_FACT = Cint(5)                       # the fact of a stream that says how to turn its pictures

"Give FFmpeg `options`, each a name and its value, as the kind of list that it takes. Free it with `free_options!`."
options_of(options) = begin
  list = Ref{Handle}(C_NULL)
  for (k, v) in options
    @ff av_dict_set(list::Ref{Handle}, string(k)::Cstring, string(v)::Cstring, 0::Cint)::Cint
  end
  list
end
free_options!(list) = (@ff av_dict_free(list::Ref{Handle})::Cvoid; nothing)

"What FFmpeg says went wrong, for the number that one of its functions gave"
reason(err) = begin
  room = zeros(UInt8, 256)
  @ff av_strerror(err::Cint, room::Ptr{UInt8}, 256::Csize_t)::Cint
  GC.@preserve room unsafe_string(pointer(room))
end

export @ff, open!, program, look, mark!, options_of, free_options!, reason, Handle, Ratio, Layout, STEREO, MONO,
       FORMAT, STREAM, CODEC, SIDE, SIDE_SIZE, PACKET, FRAME, DECODER, HARDWARE, SCALER, ENTRY, INDEX, NO_TIME, END_OF_FILE, AGAIN, EXIT, SECOND, VIDEO, SOUND, BGRA, RGBA,
       FLOATS, FLOAT_PLANES, SKIP_NONE, SKIP_LOOSE, SKIP_ALL, COVER, KEY, TURN_FACT
