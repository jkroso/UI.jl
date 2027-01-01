# How much sound a speaker gets ahead, with a made-up speaker and a made-up clock. It makes no sound.
@use Test: @test
ENV["UI_SOUND"] = "none"
@use "./media_sound" RATE AHEAD Pace given! heard! room! dropped!

"A speaker that plays in step with the clock, through an output that takes `delay` seconds for itself. It tells of itself as PulseAudio does."
mutable struct Output
  delay::Float64
  written::Int
  read::Int
  gap::Float64    # how many seconds it had nothing to play while there was more to come
end
waiting(o) = max(0, o.written - max(0, o.read - round(Int, o.delay * RATE)))

"Play `seconds` of sound: when the last of it was heard, or nothing, and how long its gaps were. `change` is the time of a new delay, and that delay."
play(seconds; delay=0.0, pace=Pace(), output=Output(delay, 0, 0, 0.0), change=(Inf, 0.0), stuck=false) = begin
  left, output.gap = round(Int, seconds * RATE), 0.0
  for step in 0:800
    t = 50 + step / 100
    t - 50 >= change[1] && (output.delay = change[2])
    space = min(left, room!(pace, waiting(output), t))
    left -= space
    while space > 0
      n = min(space, RATE ÷ 50)
      output.written += n
      space -= n
      given!(pace, n, waiting(output), t)
    end
    left == 0 && heard!(pace, waiting(output), t) == pace.given && return (step / 100, output.gap)
    stuck && continue
    got = min(RATE ÷ 100, output.written - output.read)
    output.read += got
    left > 0 && (output.gap += 0.01 - got / RATE)
  end
  (nothing, output.gap)
end

# However long the output takes, the sound has no gaps, and it's over when the last of it has been heard
for delay in (0.0, 0.02, 0.05, 0.13, 0.17, 0.3, 0.8), seconds in (0.3, 4.0)
  over, gap = play(seconds; delay)
  @test gap < 0.001
  @test over ≈ seconds + delay atol=(seconds < delay + AHEAD ? 0.5 : 0.011)
end
# A sound so short that all of it was given before the first was heard is over soon, and isn't cut short
for delay in (0.0, 0.02, 0.05, 0.17, 0.3), seconds in (0.05, 0.1)
  @test seconds + delay - 0.011 <= play(seconds; delay)[1] <= seconds + 0.51
end

# The person puts Bluetooth headphones on, or takes them off
@test play(5.0; delay=0.02, change=(2.0, 0.25)) |> ((over, gap),) -> gap < 0.001 && 5.24 <= over <= 5.27
@test play(5.0; delay=0.25, change=(2.0, 0.02)) |> ((over, gap),) -> gap < 0.001 && 5.01 <= over <= 5.04

# After a pause, it's known how long the output takes
let pace = Pace(), output = Output(0.25, 0, 0, 0.0)
  play(2.0; pace, output)
  dropped!(pace)
  output.written = output.read
  over, gap = play(2.0; pace, output)
  @test gap < 0.001 && 2.24 <= over <= 2.27
end

# One that takes sound and plays none of it never says that it was heard, so the film can go on without it
@test play(5.0; stuck=true)[1] === nothing

println("media_sound_test: done")
