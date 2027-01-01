# The speaker and the microphone of Windows and of Linux, through the system's
# own C calls: waveOut on Windows, and PulseAudio or ALSA on Linux. PipeWire
# answers PulseAudio's calls, so they work on a new Linux too.
#
#     s = speaker()
#     room(s)                  # how many frames it takes now
#     give!(s, samples, n)     # n frames, each a Float32 for the left and one for the right
#     heard(s)                 # how many of them have been heard
#     hush!(s)                 # drop what it has and hasn't played yet. `heard` counts from 0 again.
#     close(s)
#
# A computer may have no speaker, or lose it while a file plays. `speaker` then
# gives a `Silence`, which takes sound and plays none of it at the right speed,
# so a video goes on at the time it should. A Mac gets a Silence too, and so
# does a test, which sets the variable UI_SOUND to "none".
#
# A `heard` comes from the sound system's own clock. It's what the pictures of a
# video follow, since an ear hears a jump in the sound sooner than an eye sees
# one in the pictures.
#
#     m = ear()                # the microphone, or nothing when it can't be used
#     hear!(m, into)           # fills `into` with the Float32s that have come since. It gives how many.
#     close(m)

@use Libdl

const RATE = 48000       # frames in a second. A frame is one sample for each side.
const AHEAD = 0.16       # how many seconds of sound a speaker is given before it's heard. Less than this, and a busy moment makes a gap.

"The place for sound to go. Each kind has `room`, `give!`, `heard`, `hush!` and `close`."
abstract type Speaker end

# --- a speaker that makes no sound --------------------------------------------------------

"A speaker that plays nothing, and takes as long over it as the sound would"
mutable struct Silence <: Speaker
  given::Int
  since::UInt64    # when it started on what it has, or 0 when it has nothing
  before::Int      # how many frames it had played by then
  lost::Bool       # it stands in for a speaker that went, so a real one may come back
end
Silence(lost::Bool=false) = Silence(0, 0, 0, lost)

# What a Silence was given, when a test asks for it by putting a list here
const tape = Ref{Union{Nothing,Vector{Float32}}}(nothing)

heard(s::Silence) = s.since == 0 ? s.before : min(s.given, s.before + round(Int, (time_ns() - s.since) / 1e9 * RATE))
room(s::Silence) = max(0, round(Int, AHEAD * RATE) - (s.given - heard(s)))
give!(s::Silence, samples::Vector{Float32}, n::Integer) = begin
  # One that ran out starts again from now, as a real one does
  done = heard(s)
  (s.since == 0 || done == s.given) && (s.before = done; s.since = time_ns())
  s.given += n
  tape[] === nothing || append!(tape[], view(samples, 1:2n))
  true
end
hush!(s::Silence) = (s.given = s.before = 0; s.since = 0; nothing)
Base.close(s::Silence) = nothing
"Is it a real speaker?"
real_speaker(s::Speaker) = !(s isa Silence)

# --- Windows: waveOut ------------------------------------------------------------------------

"How Windows says what form sound is in"
struct WaveForm
  tag::UInt16
  channels::UInt16
  rate::UInt32
  bytes_a_second::UInt32
  frame_bytes::UInt16
  bits::UInt16
  more::UInt16
end
wave_form(channels) = WaveForm(3, channels, RATE, RATE * 4channels, 4channels, 32, 0)   # 3 says that the samples are Float32s

const HEADER = 48        # bytes of a WAVEHDR
const PIECE = 480        # frames in each piece that Windows is given: a hundredth of a second
const PIECES = round(Int, AHEAD * RATE / PIECE)

"Sound goes to Windows in pieces, each in memory that stays where it is until Windows has played it"
mutable struct WaveOut <: Speaker
  handle::Ptr{Cvoid}
  memory::Ptr{UInt8}   # the header of each piece, then the samples of each
  next::Int            # the piece that's filled next, from 0
  given::Int
  start::Int           # what Windows's count was at the last `hush!`
  broken::Bool
end

header(s, i) = s.memory + i * HEADER
body(s, i, size) = s.memory + PIECES * HEADER + i * size
flags(s, i) = unsafe_load(Ptr{UInt32}(header(s, i) + 24))

"Make `n` pieces of `size` bytes ready for `handle`, with the function `prepare`"
pieces!(s, n, size) = for i in 0:n-1
  h = header(s, i)
  unsafe_store!(Ptr{Ptr{UInt8}}(h), body(s, i, size))
  unsafe_store!(Ptr{UInt32}(h + 8), UInt32(size))
end

const WAVE_MAPPER = typemax(UInt32)   # the speaker, or the microphone, that the person chose in Windows's settings

open_wave() = begin
  handle = Ref{Ptr{Cvoid}}(C_NULL)
  err = @ccall gc_safe=true "winmm".waveOutOpen(handle::Ref{Ptr{Cvoid}}, WAVE_MAPPER::UInt32, Ref(wave_form(2))::Ref{WaveForm}, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid}, 0::UInt32)::UInt32
  err == 0 || return nothing
  s = WaveOut(handle[], Ptr{UInt8}(Libc.calloc(1, PIECES * (HEADER + 8PIECE))), 0, 0, 0, false)
  pieces!(s, PIECES, 8PIECE)
  for i in 0:PIECES-1
    @ccall gc_safe=true "winmm".waveOutPrepareHeader(s.handle::Ptr{Cvoid}, header(s, i)::Ptr{UInt8}, HEADER::UInt32)::UInt32
  end
  s
end

const IN_QUEUE = 0x10   # Windows has the piece and hasn't played it yet

room(s::WaveOut) = PIECE * count(i -> flags(s, i) & IN_QUEUE == 0, 0:PIECES-1)
give!(s::WaveOut, samples::Vector{Float32}, n::Integer) = begin
  at = 0
  GC.@preserve samples while at < n && !s.broken
    i, part = s.next, min(PIECE, n - at)
    flags(s, i) & IN_QUEUE == 0 || break
    unsafe_copyto!(Ptr{Float32}(body(s, i, 8PIECE)), pointer(samples, 2at + 1), 2part)
    unsafe_store!(Ptr{UInt32}(header(s, i) + 8), UInt32(8part))
    err = @ccall gc_safe=true "winmm".waveOutWrite(s.handle::Ptr{Cvoid}, header(s, i)::Ptr{UInt8}, HEADER::UInt32)::UInt32
    err == 0 || (s.broken = true; break)
    s.next = (i + 1) % PIECES
    at += part
  end
  s.given += at
  !s.broken
end

"Windows's own count of the frames that it has played. It has 32 bits, so it starts again after a day."
played(s::WaveOut) = begin
  t = Ref((UInt32(2), UInt32(0), UInt32(0)))   # an MMTIME that asks for samples
  err = @ccall gc_safe=true "winmm".waveOutGetPosition(s.handle::Ptr{Cvoid}, t::Ptr{Cvoid}, 12::UInt32)::UInt32
  err == 0 || (s.broken = true)
  t[][1] == 4 ? Int(t[][2]) ÷ 8 : Int(t[][2])   # it can answer in bytes instead
end
heard(s::WaveOut) = clamp(mod(played(s) - s.start, 2^32), 0, s.given)
hush!(s::WaveOut) = begin
  @ccall gc_safe=true "winmm".waveOutReset(s.handle::Ptr{Cvoid})::UInt32
  s.given, s.start = 0, played(s)
  nothing
end
Base.close(s::WaveOut) = begin
  s.handle == C_NULL && return
  @ccall gc_safe=true "winmm".waveOutReset(s.handle::Ptr{Cvoid})::UInt32
  for i in 0:PIECES-1
    @ccall gc_safe=true "winmm".waveOutUnprepareHeader(s.handle::Ptr{Cvoid}, header(s, i)::Ptr{UInt8}, HEADER::UInt32)::UInt32
  end
  @ccall gc_safe=true "winmm".waveOutClose(s.handle::Ptr{Cvoid})::UInt32
  Libc.free(s.memory)
  s.handle = C_NULL
  nothing
end

# --- Linux: PulseAudio, and PipeWire ------------------------------------------------------------

# The libraries of Linux's sound. They're looked for each time, since `dlopen` knows one that's open already.
library(name) = Libdl.dlopen(name; throw_error=false)
call_of(lib, f) = Libdl.dlsym(lib, f)

"How PulseAudio says what form sound is in"
struct PulseForm
  kind::Cint
  rate::UInt32
  channels::UInt8
end
"How much sound PulseAudio keeps, in bytes. The highest number leaves it to choose."
struct PulseRoom
  most::UInt32
  aim::UInt32
  before::UInt32    # how much it waits for before it starts
  ask::UInt32
  piece::UInt32     # for a microphone: how much comes at a time
end

"""
How far a speaker is with its sound, when all it says is how much is still to be
heard. Bluetooth headphones take a fifth of a second or more for themselves. The
speaker has to be given that much more, or the sound runs out before the first of
it is heard. Until then nobody knows how long they take.
"""
mutable struct Pace
  given::Int
  heard::Int        # what had been heard when this last changed
  since::Float64    # and when that was
  began::Float64    # when it was given the first of its sound
  early::Bool       # it got its last before it had played any
  done::Float64     # when it'll have played all of it, if it isn't early
  late::Int         # how many frames the output takes for itself, as far as that's known
end
Pace() = Pace(0, 0, 0.0, 0.0, true, 0.0, 0)

const LATEST = 2RATE   # no output takes longer than this

"`n` frames more were given at the time `t`, and `waiting` is how many haven't been heard then"
given!(p::Pace, n, waiting, t) = begin
  p.given == 0 && (p.began = p.since = t)
  p.given += n
  p.early, p.done = p.heard == 0, t + waiting / RATE
  nothing
end

"Have all the frames been heard at the time `t`? An output goes on saying how long it takes, so `waiting` never gets to 0."
all_heard(p::Pace, t) = t > (p.early ? p.began + (p.given + (p.heard == 0 ? max(p.late, RATE ÷ 2) : p.late)) / RATE : p.done)

"How many frames have been heard at the time `t`, when `waiting` are still to be"
heard!(p::Pace, waiting, t) = begin
  p.given == 0 && return 0
  over = all_heard(p, t)
  now = over ? p.given : clamp(p.given - waiting, p.heard, p.given)
  # With nothing new to hear, what was given is on its way through the output. So is the first that's heard.
  if !over && (now == p.heard ? waiting >= AHEAD * RATE + p.late : p.heard == 0)
    p.late = clamp(round(Int, (t - p.since) * RATE), p.late, LATEST)
  end
  now == p.heard || ((p.heard, p.since) = (now, t))
  now
end

"How many frames more it can have at the time `t`"
room!(p::Pace, waiting, t) = begin
  heard!(p, waiting, t)
  max(0, round(Int, AHEAD * RATE) + (p.given == 0 ? 0 : p.late - waiting))
end

"Its sound was dropped. The output takes as long as before."
dropped!(p::Pace) = (p.given = p.heard = 0; nothing)

mutable struct Pulse <: Speaker
  handle::Ptr{Cvoid}
  lib::Ptr{Cvoid}
  pace::Pace
  broken::Bool
end

open_pulse() = begin
  lib = library("libpulse-simple.so.0")
  lib === nothing && return nothing
  any_size = typemax(UInt32)
  form = Ref(PulseForm(5, RATE, 2))   # 5 says that the samples are Float32s
  keep = Ref(PulseRoom(any_size, round(UInt32, AHEAD * RATE) * 8, 8 * UInt32(480), any_size, any_size))
  h = @ccall gc_safe=true $(call_of(lib, :pa_simple_new))(C_NULL::Ptr{Cvoid}, app_name()::Cstring, 1::Cint, C_NULL::Ptr{Cvoid}, "Sound"::Cstring, form::Ref{PulseForm}, C_NULL::Ptr{Cvoid}, keep::Ref{PulseRoom}, C_NULL::Ptr{Cvoid})::Ptr{Cvoid}
  h == C_NULL ? nothing : Pulse(h, lib, Pace(), false)
end

"The name that the system's sound settings show for this app"
app_name() = (n = splitext(basename(string(Base.julia_cmd().exec[1])))[1]; n == "julia" ? "Julia" : uppercasefirst(n))

"How many frames PulseAudio has and hasn't played"
waiting(s::Pulse) = begin
  err = Ref{Cint}(0)
  us = @ccall gc_safe=true $(call_of(s.lib, :pa_simple_get_latency))(s.handle::Ptr{Cvoid}, err::Ref{Cint})::UInt64
  err[] == 0 || (s.broken = true)
  s.broken ? 0 : round(Int, us / 1e6 * RATE)
end
heard(s::Pulse) = s.pace.given == 0 ? 0 : heard!(s.pace, waiting(s), time())
room(s::Pulse) = room!(s.pace, s.pace.given == 0 ? 0 : waiting(s), time())
give!(s::Pulse, samples::Vector{Float32}, n::Integer) = begin
  n > 0 && (s.broken |= (@ccall gc_safe=true $(call_of(s.lib, :pa_simple_write))(s.handle::Ptr{Cvoid}, samples::Ptr{Float32}, (8n)::Csize_t, C_NULL::Ptr{Cint})::Cint) < 0)
  given!(s.pace, n, s.broken ? 0 : waiting(s), time())
  !s.broken
end
hush!(s::Pulse) = (@ccall gc_safe=true $(call_of(s.lib, :pa_simple_flush))(s.handle::Ptr{Cvoid}, C_NULL::Ptr{Cint})::Cint; dropped!(s.pace))
Base.close(s::Pulse) = (s.handle == C_NULL || @ccall gc_safe=true $(call_of(s.lib, :pa_simple_free))(s.handle::Ptr{Cvoid})::Cvoid; s.handle = C_NULL; nothing)

# --- Linux: ALSA, where there's no PulseAudio ------------------------------------------------------

mutable struct Alsa <: Speaker
  handle::Ptr{Cvoid}
  lib::Ptr{Cvoid}
  given::Int
  broken::Bool
end

"Say what ALSA does with an error: nothing. It writes each one to the terminal otherwise."
quiet_alsa(::Cstring, ::Cint, ::Cstring, ::Cint, ::Cstring)::Cvoid = nothing

"One of ALSA's devices, to play (0) or to record (1) `channels` at once, or nothing"
open_pcm(lib, way, channels) = begin
  @ccall $(call_of(lib, :snd_lib_error_set_handler))(@cfunction(quiet_alsa, Cvoid, (Cstring, Cint, Cstring, Cint, Cstring))::Ptr{Cvoid})::Cint
  h = Ref{Ptr{Cvoid}}(C_NULL)
  err = @ccall gc_safe=true $(call_of(lib, :snd_pcm_open))(h::Ref{Ptr{Cvoid}}, "default"::Cstring, way::Cint, 1::Cint)::Cint   # 1: a call doesn't wait
  err < 0 && return nothing
  err = @ccall gc_safe=true $(call_of(lib, :snd_pcm_set_params))(h[]::Ptr{Cvoid}, 14::Cint, 3::Cint, channels::Cuint, RATE::Cuint, 1::Cint, round(Cuint, AHEAD * 1e6)::Cuint)::Cint   # Float32s, side by side
  err < 0 || return h[]
  @ccall gc_safe=true $(call_of(lib, :snd_pcm_close))(h[]::Ptr{Cvoid})::Cint
  nothing
end

open_alsa() = begin
  lib = library("libasound.so.2")
  lib === nothing && return nothing
  h = open_pcm(lib, 0, 2)
  h === nothing ? nothing : Alsa(h, lib, 0, false)
end

"Start ALSA again after it ran out of sound"
recover!(s, err) = begin
  again = @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_recover))(s.handle::Ptr{Cvoid}, err::Cint, 1::Cint)::Cint
  again < 0 && (s.broken = true)
  nothing
end
waiting(s::Alsa) = begin
  n = Ref{Clong}(0)
  err = @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_delay))(s.handle::Ptr{Cvoid}, n::Ref{Clong})::Cint
  err < 0 ? 0 : Int(n[])
end
heard(s::Alsa) = s.given == 0 ? 0 : clamp(s.given - waiting(s), 0, s.given)
room(s::Alsa) = begin
  n = @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_avail_update))(s.handle::Ptr{Cvoid})::Clong
  n < 0 && (recover!(s, n); return 0)
  Int(n)
end
give!(s::Alsa, samples::Vector{Float32}, n::Integer) = begin
  at = 0
  GC.@preserve samples while at < n && !s.broken
    put = @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_writei))(s.handle::Ptr{Cvoid}, pointer(samples, 2at + 1)::Ptr{Float32}, (n - at)::Culong)::Clong
    put == -11 && break   # it's full
    put < 0 ? recover!(s, put) : (at += put)
  end
  s.given += at
  # It starts by itself only once it's nearly full, and a short sound never fills it
  at > 0 && (@ccall gc_safe=true $(call_of(s.lib, :snd_pcm_state))(s.handle::Ptr{Cvoid})::Cint) == 2 && @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_start))(s.handle::Ptr{Cvoid})::Cint
  !s.broken
end
hush!(s::Alsa) = begin
  @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_drop))(s.handle::Ptr{Cvoid})::Cint
  @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_prepare))(s.handle::Ptr{Cvoid})::Cint
  s.given = 0
  nothing
end
Base.close(s::Alsa) = (s.handle == C_NULL || @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_close))(s.handle::Ptr{Cvoid})::Cint; s.handle = C_NULL; nothing)

# --- choosing one ---------------------------------------------------------------------------------

# UI_SOUND can also be "alsa", to go around a PulseAudio that doesn't work
only_alsa() = get(ENV, "UI_SOUND", "") == "alsa"

"Should sound go nowhere? It should on a Mac, where macOS plays sound in another way, and in a test."
no_sound() = !(Sys.iswindows() || Sys.islinux()) || get(ENV, "UI_SOUND", "") == "none"

"The speaker that the person chose in the system's settings, or a Silence when there's none that works"
speaker() = begin
  no_sound() && return Silence()
  s = Sys.iswindows() ? open_wave() : @something(only_alsa() ? nothing : open_pulse(), open_alsa(), Some(nothing))
  s === nothing ? Silence(true) : s
end

"Did the speaker stop working, as when it's unplugged?"
broken(s::Silence) = false
broken(s::Speaker) = s.broken

# --- the microphone --------------------------------------------------------------------------------

"Sound that comes in. Each kind has `hear!` and `close`."
abstract type Ear end

const EAR_PIECE = 960    # frames in each piece that Windows fills: a fiftieth of a second
const EAR_PIECES = 25

mutable struct WaveIn <: Ear
  handle::Ptr{Cvoid}
  memory::Ptr{UInt8}
  next::Int
  broken::Bool
end
header(s::WaveIn, i) = s.memory + i * HEADER
body(s::WaveIn, i, size) = s.memory + EAR_PIECES * HEADER + i * size

open_wave_in() = begin
  handle = Ref{Ptr{Cvoid}}(C_NULL)
  err = @ccall gc_safe=true "winmm".waveInOpen(handle::Ref{Ptr{Cvoid}}, WAVE_MAPPER::UInt32, Ref(wave_form(1))::Ref{WaveForm}, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid}, 0::UInt32)::UInt32
  err == 0 || return nothing
  s = WaveIn(handle[], Ptr{UInt8}(Libc.calloc(1, EAR_PIECES * (HEADER + 4EAR_PIECE))), 0, false)
  pieces!(s, EAR_PIECES, 4EAR_PIECE)
  for i in 0:EAR_PIECES-1
    @ccall gc_safe=true "winmm".waveInPrepareHeader(s.handle::Ptr{Cvoid}, header(s, i)::Ptr{UInt8}, HEADER::UInt32)::UInt32
    @ccall gc_safe=true "winmm".waveInAddBuffer(s.handle::Ptr{Cvoid}, header(s, i)::Ptr{UInt8}, HEADER::UInt32)::UInt32
  end
  err = @ccall gc_safe=true "winmm".waveInStart(s.handle::Ptr{Cvoid})::UInt32
  err == 0 || (close(s); return nothing)
  s
end

hear!(s::WaveIn, into::Vector{Float32}) = begin
  n = 0
  while n + EAR_PIECE <= length(into) && flags(s, s.next) & 1 != 0   # 1 says that Windows has filled the piece
    h = header(s, s.next)
    got = Int(unsafe_load(Ptr{UInt32}(h + 12))) ÷ 4
    GC.@preserve into unsafe_copyto!(pointer(into, n + 1), Ptr{Float32}(body(s, s.next, 4EAR_PIECE)), got)
    n += got
    err = @ccall gc_safe=true "winmm".waveInAddBuffer(s.handle::Ptr{Cvoid}, h::Ptr{UInt8}, HEADER::UInt32)::UInt32
    err == 0 || (s.broken = true; break)
    s.next = (s.next + 1) % EAR_PIECES
  end
  n
end
Base.close(s::WaveIn) = begin
  s.handle == C_NULL && return
  @ccall gc_safe=true "winmm".waveInReset(s.handle::Ptr{Cvoid})::UInt32
  for i in 0:EAR_PIECES-1
    @ccall gc_safe=true "winmm".waveInUnprepareHeader(s.handle::Ptr{Cvoid}, header(s, i)::Ptr{UInt8}, HEADER::UInt32)::UInt32
  end
  @ccall gc_safe=true "winmm".waveInClose(s.handle::Ptr{Cvoid})::UInt32
  Libc.free(s.memory)
  s.handle = C_NULL
  nothing
end

mutable struct PulseIn <: Ear
  handle::Ptr{Cvoid}
  lib::Ptr{Cvoid}
  broken::Bool
end
open_pulse_in() = begin
  lib = library("libpulse-simple.so.0")
  lib === nothing && return nothing
  any_size = typemax(UInt32)
  form = Ref(PulseForm(5, RATE, 1))
  keep = Ref(PulseRoom(any_size, any_size, any_size, any_size, 4EAR_PIECE))
  h = @ccall gc_safe=true $(call_of(lib, :pa_simple_new))(C_NULL::Ptr{Cvoid}, app_name()::Cstring, 2::Cint, C_NULL::Ptr{Cvoid}, "Recording"::Cstring, form::Ref{PulseForm}, C_NULL::Ptr{Cvoid}, keep::Ref{PulseRoom}, C_NULL::Ptr{Cvoid})::Ptr{Cvoid}
  h == C_NULL ? nothing : PulseIn(h, lib, false)
end
# This one waits for its piece, a fiftieth of a second
hear!(s::PulseIn, into::Vector{Float32}) = begin
  n = min(EAR_PIECE, length(into))
  err = @ccall gc_safe=true $(call_of(s.lib, :pa_simple_read))(s.handle::Ptr{Cvoid}, into::Ptr{Float32}, (4n)::Csize_t, C_NULL::Ptr{Cint})::Cint
  err < 0 ? (s.broken = true; 0) : n
end
Base.close(s::PulseIn) = (s.handle == C_NULL || @ccall gc_safe=true $(call_of(s.lib, :pa_simple_free))(s.handle::Ptr{Cvoid})::Cvoid; s.handle = C_NULL; nothing)

"Does `hear!` wait for sound to come? Most of them give what there is."
waits(::Ear) = false
waits(::PulseIn) = true

mutable struct AlsaIn <: Ear
  handle::Ptr{Cvoid}
  lib::Ptr{Cvoid}
  broken::Bool
end
open_alsa_in() = begin
  lib = library("libasound.so.2")
  lib === nothing && return nothing
  h = open_pcm(lib, 1, 1)
  h === nothing && return nothing
  @ccall gc_safe=true $(call_of(lib, :snd_pcm_start))(h::Ptr{Cvoid})::Cint
  AlsaIn(h, lib, false)
end
hear!(s::AlsaIn, into::Vector{Float32}) = begin
  n = @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_readi))(s.handle::Ptr{Cvoid}, into::Ptr{Float32}, length(into)::Culong)::Clong
  n == -11 && return 0   # nothing has come since
  n < 0 && (recover!(s, n); return 0)
  Int(n)
end
Base.close(s::AlsaIn) = (s.handle == C_NULL || @ccall gc_safe=true $(call_of(s.lib, :snd_pcm_close))(s.handle::Ptr{Cvoid})::Cint; s.handle = C_NULL; nothing)

"A tone in place of a microphone, for a test that records: UI_SOUND is \"none\""
mutable struct Tone <: Ear
  since::UInt64
  given::Int
  broken::Bool
end
hear!(s::Tone, into::Vector{Float32}) = begin
  n = min(length(into), round(Int, (time_ns() - s.since) / 1e9 * RATE) - s.given)
  for i in 1:n
    into[i] = 0.5f0 * sin(2f0 * Float32(pi) * 440 * ((s.given + i) % RATE) / RATE)
  end
  s.given += n
  n
end
Base.close(::Tone) = nothing

# How many seconds the tone takes to start, for a test of a slow microphone. There's none to use after the seconds of a number under 0.
const tone_takes = Ref(0.0)
tone() = (sleep(abs(tone_takes[])); tone_takes[] < 0 ? nothing : Tone(time_ns(), 0, false))

"The microphone that the person chose in the system's settings, or nothing when there's none that can be used"
ear() = no_sound() ? tone() : Sys.iswindows() ? open_wave_in() : @something(only_alsa() ? nothing : open_pulse_in(), open_alsa_in(), Some(nothing))

"Is there a microphone? It doesn't open one."
has_ear() = begin
  no_sound() && return true
  Sys.iswindows() && return (@ccall "winmm".waveInGetNumDevs()::UInt32) > 0
  library("libpulse-simple.so.0") !== nothing || library("libasound.so.2") !== nothing
end

export RATE, AHEAD, Speaker, Silence, speaker, room, give!, heard, hush!, broken, real_speaker, Ear, ear, hear!, waits, has_ear