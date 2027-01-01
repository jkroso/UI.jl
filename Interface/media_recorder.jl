# Sound from the microphone of Windows and Linux, recorded into an M4A file as a
# Mac does. media.jl says how to use it. media_sound.jl hears the microphone, and
# FFmpeg makes the file.

@use "./media_shared" Recording start! stop! recording elapsed loudness failed
@use "./media_libs"... @ff
@use "./media_file" new_frame new_packet free_frame! free_packet! free_decoder!
@use "./media_sound" RATE Ear ear hear! waits has_ear

mutable struct FileRecording <: Recording
  path::String
  stop::Threads.Atomic{Bool}
  task::Union{Task,Nothing}   # what records, or nothing when nothing does
  frames::Int                 # how many frames it has
  level::Float64              # how loud the last twentieth of a second was: the root of the mean of its samples squared
  state::Symbol               # :opens while the microphone does, then :records, or :failed
end
FileRecording(path::AbstractString) = FileRecording(abspath(path), Threads.Atomic{Bool}(false), nothing, 0, 0.0, :opens)

# The recordings that are going now, so that they stop when the app quits. A file that isn't stopped can't be played.
const recording_now = FileRecording[]
const hooked = Ref(false)
__init__() = (empty!(recording_now); hooked[] = false; nothing)

"May the app use the microphone? Windows and Linux don't ask for each app, so it's :yes when there is one."
microphone() = has_ear() ? :yes : :no

"An M4A file that's being written"
mutable struct Writer
  format::Handle
  encoder::Handle
  tick::Ratio          # the clock of the file
  size::Int            # frames in each of the encoder's pieces
  packet::Handle
  frame::Handle
  at::Int              # frames written so far
  open::Bool
end

"Start a sound file at `path`, or nothing when it can't be written"
writer(path) = begin
  open!() || return nothing
  made = Ref{Handle}(C_NULL)
  (@ff avformat_alloc_output_context2(made::Ref{Handle}, C_NULL::Handle, "ipod"::Cstring, path::Cstring)::Cint) < 0 && return nothing
  format = made[]
  codec = @ff avcodec_find_encoder_by_name("aac"::Cstring)::Handle
  e = codec == C_NULL ? C_NULL : @ff avcodec_alloc_context3(codec::Handle)::Handle
  w = Writer(format, e, Ratio(1, RATE), 1024, new_packet(), new_frame(), 0, false)
  e == C_NULL && (close(w); return nothing)
  mark!(e, DECODER.rate, RATE)
  mark!(e, DECODER.sound_format, FLOAT_PLANES)
  mark!(e, DECODER.channels, MONO)
  mark!(e, DECODER.tick, Ratio(1, RATE))
  mark!(e, DECODER.bits, 96_000)
  mark!(e, DECODER.flags, look(e, DECODER.flags) | Cint(1 << 22))   # an M4A file has the facts of its sound in one place, and not in each packet
  (@ff avcodec_open2(e::Handle, codec::Handle, C_NULL::Handle)::Cint) < 0 && (close(w); return nothing)
  look(e, DECODER.frame_size) > 0 && (w.size = look(e, DECODER.frame_size))
  s = @ff avformat_new_stream(format::Handle, C_NULL::Handle)::Handle
  @ff avcodec_parameters_from_context(look(s, STREAM.codec)::Handle, e::Handle)::Cint
  mark!(s, STREAM.tick, Ratio(1, RATE))
  (@ff avio_open((format + FORMAT.pb.at)::Handle, ("file:" * path)::Cstring, 2::Cint)::Cint) < 0 && (close(w); return nothing)
  w.open = (@ff avformat_write_header(format::Handle, C_NULL::Handle)::Cint) >= 0
  w.tick = look(s, STREAM.tick)
  w.open || (close(w); return nothing)
  w
end

"Write what the encoder has made"
drain!(w::Writer) = while (@ff avcodec_receive_packet(w.encoder::Handle, w.packet::Handle)::Cint) >= 0
  @ff av_packet_rescale_ts(w.packet::Handle, Ratio(1, RATE)::Ratio, w.tick::Ratio)::Cvoid
  mark!(w.packet, PACKET.stream, 0)
  @ff av_interleaved_write_frame(w.format::Handle, w.packet::Handle)::Cint
end

"Write `n` samples, from the one numbered `from`"
put!(w::Writer, samples::Vector{Float32}, from, n) = begin
  f = w.frame
  mark!(f, FRAME.format, FLOAT_PLANES)
  mark!(f, FRAME.samples, n)
  mark!(f, FRAME.rate, RATE)
  mark!(f, FRAME.channels, MONO)
  if (@ff av_frame_get_buffer(f::Handle, 0::Cint)::Cint) >= 0
    GC.@preserve samples unsafe_copyto!(Ptr{Float32}(look(f, FRAME.data)), pointer(samples, from), n)
    mark!(f, FRAME.pts, w.at)
    w.at += n
    @ff avcodec_send_frame(w.encoder::Handle, f::Handle)::Cint
    drain!(w)
  end
  @ff av_frame_unref(f::Handle)::Cvoid
  nothing
end

"End the file, which can be played from then on"
Base.close(w::Writer) = begin
  w.format == C_NULL && return
  if w.open
    @ff avcodec_send_frame(w.encoder::Handle, C_NULL::Handle)::Cint
    drain!(w)
    @ff av_write_trailer(w.format::Handle)::Cint
  end
  look(w.format, FORMAT.pb) == C_NULL || @ff avio_closep((w.format + FORMAT.pb.at)::Handle)::Cint
  free_decoder!(w.encoder)
  @ff avformat_free_context(w.format::Handle)::Cvoid
  free_packet!(w.packet)
  free_frame!(w.frame)
  w.format = w.encoder = C_NULL
  nothing
end

"Record from the microphone `m` into the file `w`, until `stop` is true"
record!(r::FileRecording, m::Ear, w::Writer, stop) = begin
  heard, samples = zeros(Float32, RATE ÷ 4), Float32[]
  power, count = 0.0, 0
  try
    while true
      last = stop[]
      n = hear!(m, heard)
      if n > 0
        power += sum(abs2, view(heard, 1:n))
        count += n
        count >= RATE ÷ 20 && ((r.level, power, count) = (sqrt(power / count), 0.0, 0))
        r.frames += n
        append!(samples, view(heard, 1:n))
        from = 1
        while length(samples) - from + 1 >= w.size
          put!(w, samples, from, w.size)
          from += w.size
        end
        from > 1 && deleteat!(samples, 1:from-1)
      end
      (last || m.broken) && break
      waits(m) || sleep(0.02)
    end
    isempty(samples) || put!(w, samples, 1, length(samples))
  catch e
    @error "Recording went wrong" r.path exception=(e, catch_backtrace())
  finally
    close(m)
    close(w)
  end
  nothing
end

const SLOW_MICROPHONE = 0.5   # how many seconds `start!` waits for one to open. Headphones can take longer to change over to theirs.

"Open the microphone, and record from it unless `stop` is true by then"
open_and_record!(r::FileRecording, stop) = begin
  m = ear()
  stop[] && (m === nothing || close(m); return)
  w = m === nothing ? nothing : writer(r.path)
  if w === nothing
    m === nothing || close(m)
    r.state = :failed
    return
  end
  r.state = :records
  record!(r, m, w, stop)
end

# It's true when it records, and when the microphone hasn't opened yet. `failed` says later when that one can't be used.
start!(r::FileRecording) = begin
  recording(r) && return true
  mkpath(dirname(r.path))
  stop = r.stop = Threads.Atomic{Bool}(false)
  r.frames, r.level, r.state = 0, 0.0, :opens
  hooked[] || (atexit(() -> foreach(stop!, copy(recording_now))); hooked[] = true)
  push!(recording_now, r)
  r.task = Threads.@spawn :default open_and_record!(r, stop)
  timedwait(() -> r.state != :opens || istaskdone(r.task), SLOW_MICROPHONE; pollint=0.005)
  failed(r) || return true
  stop!(r)
  false
end
failed(r::FileRecording) = r.state == :failed || (r.state == :opens && r.task !== nothing && istaskdone(r.task))

stop!(r::FileRecording) = begin
  r.task === nothing && return r
  r.stop[] = true
  # It takes a fiftieth of a second to write the rest of the file. A microphone that gives nothing at all doesn't hold up
  # the window for long, and one that hasn't opened yet doesn't hold it up.
  r.state == :opens || timedwait(() -> istaskdone(r.task), 2; pollint=0.005)
  r.task = nothing
  filter!(x -> x !== r, recording_now)
  r
end

recording(r::FileRecording) = r.task !== nothing && !istaskdone(r.task)
elapsed(r::FileRecording) = r.frames / RATE

# As on a Mac: the 50 decibels under the loudest are spread evenly from 0 to 1
loudness(r::FileRecording) = recording(r) ? clamp((20log10(max(r.level, 1e-6)) + 50) / 50, 0.0, 1.0) : 0.0

export FileRecording, microphone
