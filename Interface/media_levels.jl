# How loud each part of a sound file is, as FFmpeg reads it. A player draws it as
# a row of bars. media.jl says how to use it.
#
# A task of its own reads the file, since an hour of sound takes a moment.
# `read!` starts it, and says whether it has read all of the file.

@use "./media_shared" Levels finished close!
@use "./media_libs"... @ff
@use "./media_file"...

mutable struct FileLevels <: Levels
  path::String
  frames::Int                  # in the whole file
  at::Int                      # frames read so far
  squares::Vector{Float64}
  counts::Vector{Int}
  stop::Base.RefValue{Cint}    # not 0 when nobody wants it any more
  state::Int                   # 0 before it's read, 1 while it is, and 2 once it has been
  lock::ReentrantLock
end

FileLevels(path::AbstractString, parts::Integer=600) =
  finalizer(l -> (l.stop[] = 1; nothing), FileLevels(abspath(path), 0, 0, zeros(parts), zeros(Int, parts), Ref{Cint}(0), isfile(path) && makes_sound(path) ? 0 : 2, ReentrantLock()))

"Could the file be sound? A look at its first bytes says that a file of text isn't, so that `finished` is right from the start."
makes_sound(path) = begin
  start = try open(io -> read(io, 512), path) catch; UInt8[] end
  !isempty(start) && !all(b -> b == 0x09 || b == 0x0a || b == 0x0d || 0x20 <= b < 0x7f, start)
end

close!(l::FileLevels) = (l.stop[] = 1; l.state = 2; l)
finished(l::FileLevels) = l.state == 2

"Is the file all read? The first call starts to read it, on a thread of its own, so `budget` isn't needed."
Base.read!(l::FileLevels, budget=0.006) = begin
  if l.state == 0
    l.state = 1
    Threads.@spawn :default try
      read_levels!(l, l.path, l.stop, l.squares, l.counts)
    catch e
      @error "Reading how loud a file is went wrong" l.path exception=(e, catch_backtrace())
    finally
      l.state = 2
    end
  end
  yield()
  finished(l)
end

read_levels!(l, path, stop, squares, counts) = begin
  f = open_file(path; stop)
  f isa String && return
  d = f.sound < 0 ? C_NULL : decoder(f, f.sound, 1)
  if d == C_NULL || f.duration <= 0
    free_decoder!(d)
    close(f)
    return
  end
  f.video < 0 || mark!(stream(f, f.video), STREAM.discard, SKIP_ALL)
  rate = max(Int(look(d, DECODER.rate)), 8000)
  l.frames = total = max(1, round(Int, f.duration * rate))
  n = length(squares)
  packet, frame, mixer, samples = new_packet(), new_frame(), Mixer(rate, 2), Float32[]
  note() = begin
    at = l.at
    @inbounds for i in 0:length(samples)÷2-1
      # A file can go on a little after the length that it says
      part = min(n, 1 + (at + i) * n ÷ total)
      squares[part] += abs2(samples[2i+1]) + abs2(samples[2i+2])
      counts[part] += 2
    end
    l.at = at + length(samples) ÷ 2
    empty!(samples)
  end
  drain() = while take_frame!(d, frame)
    mix!(mixer, samples, frame)
    @ff av_frame_unref(frame::Handle)::Cvoid
  end
  try
    while stop[] == 0 && (@ff av_read_frame(f.format::Handle, packet::Handle)::Cint) >= 0
      look(packet, PACKET.stream) == f.sound && (decode!(d, packet); drain())
      @ff av_packet_unref(packet::Handle)::Cvoid
      length(samples) > 100_000 && (note(); yield())
    end
    decode!(d, C_NULL)
    drain()
    mix!(mixer, samples, C_NULL)
    note()
  finally
    free_packet!(packet)
    free_frame!(frame)
    free_decoder!(d)
    close(mixer)
    close(f)
  end
  nothing
end

export FileLevels
