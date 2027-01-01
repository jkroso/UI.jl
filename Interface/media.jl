# Sound and video. On a Mac, macOS plays a file (media_mac.jl), and it plays what
# QuickTime plays: MP3, M4A, WAV, AIFF and FLAC sound, and MP4 and MOV video. On
# Windows and Linux, FFmpeg's libraries play it (media_ffmpeg.jl), and they also
# play WebM, MKV, OGG and most others. `can_play()` says whether this computer
# can play anything.
#
#     p = Playback("song.mp3")
#     play!(p)
#     position(p), duration(p)   # in seconds
#     seek!(p, 30)
#     speed!(p, 1.5)             # half as fast again, with each voice at its own pitch
#     pause!(p)
#
# `Playback("walk.mov", from=61, to=86)` plays only that part of the file: from
# 61 seconds after its start to 86. It starts at 61, and it stops at 86 as it
# would at the end of the file.
#
# `Playback("http://127.0.0.1:8123/film/index.m3u8", length=5830)` plays what
# that web address gives, which can be a stream that's still being made. macOS
# can't say how long such a stream is until its last piece is written, so
# `length` says it, in seconds.
#
# `Playback("cat.mp4", loop=true, muted=true, autoplay=true)` plays as a GIF
# does in a web page. `autoplay` plays it as soon as macOS can. `loop` starts
# it again from the start each time it gets to the end. `muted` plays it with
# no sound, and then it doesn't count as the one file that plays: any number of
# muted files play at once, beside the one with sound.
#
# macOS reads the file while the app's event loop runs, so a `Playback` is
# `ready` a moment after it's made, and only in an app with a window open.

@use "./media_shared"...
@use "./media_mac" MacPlayback MacLevels MacRecording key_target check_keys! command_centre
@use "./media_mac" => Mac
@use "./media_ffmpeg" FilePlayback
@use "./media_levels" FileLevels
@use "./media_recorder" FileRecording
@use "./media_recorder" => Recorder
@use "./media_libs" open!

"Does FFmpeg play the files, and not macOS? It does on every system but a Mac, and on a Mac when a test sets UI_MEDIA to \"ffmpeg\"."
by_ffmpeg() = !Sys.isapple() || get(ENV, "UI_MEDIA", "") == "ffmpeg"

"Can this computer play a file? Windows and Linux can when FFmpeg's libraries came with the app. The first call looks for them."
can_play() = !by_ffmpeg() || open!()

"""
A sound or a video file that plays: see the top of this file. `from` and `to`
are the part of it that plays, in seconds from its start. `length` is how long a
stream is that's still being made. `loop` starts it again at its end, `muted`
plays it with no sound, and `autoplay` plays it as soon as it's ready.
"""
Playback(path::AbstractString; kwargs...) = by_ffmpeg() ? FilePlayback(path; kwargs...) : MacPlayback(path; kwargs...)

"""
How loud each of `parts` equal lengths of a sound file is. `read!` reads some
more of the file, and `level` is how loud a length of it is.
"""
Levels(path::AbstractString, parts::Integer=600) = by_ffmpeg() ? FileLevels(path, parts) : MacLevels(path, parts)

"A recording from the microphone into the file at `path`. `start!` starts it."
Recording(path::AbstractString) = by_ffmpeg() ? FileRecording(path) : MacRecording(path)

"May the app use the microphone? `:yes`, `:no`, or `:ask` when macOS hasn't asked the person yet. Only macOS asks."
microphone() = by_ffmpeg() ? Recorder.microphone() : Mac.microphone()
"Can macOS ask the person whether the app may use the microphone?"
can_ask() = !by_ffmpeg() && Mac.can_ask()
"Ask the person whether the app may use the microphone, unless macOS has asked already. `microphone()` says when they answer."
ask_microphone!() = by_ffmpeg() ? nothing : Mac.ask_microphone!()

# --- the keys that play and stop: see media_mac.jl ---
#
# On Windows and Linux an app can give its own way to get them, in `key_service`.

"""
What gets the key that plays and stops when macOS doesn't: the functions
`listen!`, `let_go!`, `taking` and `now_playing!`, which take what the ones
below take. It's nothing until an app gives one, and then the key does nothing.
"""
const key_service = Ref{Union{Nothing,NamedTuple{(:listen!, :let_go!, :taking, :now_playing!)}}}(nothing)
keys_of(name, args...; kwargs...) = key_service[] === nothing ? nothing : Base.invokelatest(key_service[][name], args...; kwargs...)

"Call `f(command)` each time the key that plays and stops is pressed. `holds()` says whether the app still has something for the key to do."
listen_keys!(f; holds=() -> true) = by_ffmpeg() ? keys_of(:listen!, f; holds) : Mac.listen_keys!(f; holds)
"Give the key that plays and stops back to the other apps"
let_go_keys!() = by_ffmpeg() ? keys_of(:let_go!) : Mac.let_go_keys!()
"Has this app the key that plays and stops now?"
taking_keys() = by_ffmpeg() ? keys_of(:taking) === true : Mac.taking_keys()
"Tell the system what this app plays, so that the key comes to it"
now_playing!(state::Symbol; kwargs...) = by_ffmpeg() ? keys_of(:now_playing!, state; kwargs...) : Mac.now_playing!(state; kwargs...)

export Drawn, carry_on!, Playback, ready, failed, duration, span, playing, play!, pause!, seek!, place!, volume!, speed!, picture_size, watch!, watching, picture, shown!, close!, silence!,
       sounding, listen_keys!, let_go_keys!, taking_keys, now_playing!, Levels, finished, progress, level, Recording, start!, stop!, recording, elapsed, loudness, microphone, ask_microphone!, can_ask,
       busy, gone, can_play, by_ffmpeg, key_service
