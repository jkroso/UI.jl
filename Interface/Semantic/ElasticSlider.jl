# A slider made of something that gives, after the Elastic slider of Arc UI (uiarc.dev). The
# thumb swells under the pointer. The track stretches like rubber past either end and springs
# back with the speed it was let go at. A tag with the value hangs over the thumb while it moves
# and sways with its speed. Marks are detents that the thumb clicks into.
@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl/skia" rounded_rectangle sk_color text font_metrics
@use "github.com/jkroso/MiniFB.jl" Keys KeyPress KeyRelease MouseMove onkey onmouse flt
@use "github.com/jkroso/Font.jl" ["units" px pt]
@use "../Geometric"...
@use "../Specific"... text_width
@use "../abstract" SemanticUI WrapMode describe focus theme scale handled integrate inputs sized carry! onblur window_of
@use "../draw" draw rect cursor redraw_in!
@use "../fonts" skia_font
@use "../objc" libobjc cls sel msg
@use "./Icon" Icon
@use "./Slider" KNOB EDGE SHADOW SHADOW_BLUR SHADOW_DROP
@use Colors: Colorant, RGBA, red, green, blue, alpha
@use Skia

# --- springs -------------------------------------------------------------------------------

"""
A number that a spring pulls toward `goal`, as Motion's springs do, so that a gesture can hand
it a speed. The pointer can also set it by hand, and then it keeps how fast the pointer moved it.
"""
@def mutable struct Spring
  x::Float64 = 0.0
  v::Float64 = 0.0           # its speed, in its own units a second
  goal::Float64 = 0.0
  stiffness::Float64 = 685.0
  damping::Float64 = 52.0
  mass::Float64 = 1.0
  rest::Float64 = 0.001      # it stops when it's this near its goal and no faster than 10 times this a second
  moving::Bool = false
  at::Float64 = 0.0          # the time() the pointer last set it
end

"""
Motion's spring that takes about `seconds` and bounces by `bounce`, as a stiffness and a damping.
Written that way, it keeps the speed that a gesture hands it.
"""
physical(seconds, bounce) = (root = 2π / (seconds * 1.2); (stiffness=root^2, damping=2(1 - bounce) * root))

const SNAPPY = physical(0.2, 0.0)       # Arc's `snappy`: the thumb, its swell and the press
const SNAP_BACK = physical(0.5, 0.42)   # the stretch lets go with more life than anything else: it's the thing that was thrown
const TRAIL = (stiffness=420.0, damping=30.0, mass=0.7)   # the tag follows the thumb on this, so it lags more the faster it goes

"Put it at `x`, still"
jump!(s::Spring, x) = (s.x = s.goal = x; s.v = 0.0; s.moving = false; s)

"Set it by hand at the time `now`, and keep how fast it moved"
set!(s::Spring, x, now=time()) = begin
  dt = now - s.at
  s.v = dt > 0.03 ? 0.0 : dt > 0 ? (x - s.x) / max(dt, 1/240) : s.v
  s.x = s.goal = x
  s.moving = false
  s.at = now
  s
end

"How fast it moves now. One that the pointer set and then left alone for 30ms is still."
speed(s::Spring, now=time()) = s.moving || now - s.at <= 0.03 ? s.v : 0.0

"Send it to `goal` on a spring, starting at the speed `v`"
animate!(s::Spring, goal; v=speed(s), stiffness, damping, mass=1.0, rest=s.rest) = begin
  s.goal, s.v, s.stiffness, s.damping, s.mass, s.rest, s.moving = goal, v, stiffness, damping, mass, rest, true
  s
end

"Move it on by `dt` seconds. It returns whether it moved."
step!(s::Spring, dt) = begin
  s.moving || return false
  n = clamp(ceil(Int, dt / 0.002), 1, 100)   # small steps keep a stiff spring steady
  h = dt / n
  for _ in 1:n
    s.v += (-s.stiffness * (s.x - s.goal) - s.damping * s.v) / s.mass * h
    s.x += s.v * h
  end
  if abs(s.x - s.goal) < s.rest && abs(s.v) < 10s.rest
    s.x, s.v, s.moving = s.goal, 0.0, false
  end
  true
end

"The CSS curve cubic-bezier(x1, y1, x2, y2) at `t`, from 0 to 1"
bezier(x1, y1, x2, y2, t) = begin
  t <= 0 && return 0.0
  t >= 1 && return 1.0
  curve(a, b, u) = 3(1 - u)^2 * u * a + 3(1 - u) * u^2 * b + u^3
  lo, hi = 0.0, 1.0
  for _ in 1:30
    mid = (lo + hi) / 2
    curve(x1, x2, mid) < t ? (lo = mid) : (hi = mid)
  end
  curve(y1, y2, (lo + hi) / 2)
end

enter_ease(t) = bezier(0.16, 1.0, 0.3, 1.0, t)     # Arc's `enter`
standard_ease(t) = bezier(0.22, 1.0, 0.36, 1.0, t) # Arc's `standard`

# --- the slider ----------------------------------------------------------------------------

"What a drag is doing: where it took hold, where the pointer has been, and the detent it's in"
@def mutable struct Drag
  grab::Float64 = 0.0         # how far right of the thumb's middle it took hold, in percent of the track
  samples::Vector{Tuple{Float64,Float64}} = Tuple{Float64,Float64}[]   # the last few (time, percent)
  detent::Union{Nothing,Float64} = nothing
  edge::Float64 = 0.0         # where the pointer is, in percent of the track, kept between its ends
end

"""
A slider made of something that gives. The thumb swells under the pointer. Pulled past either
end, the track stretches like rubber, and it springs back when it's let go. A tag over the thumb
shows the value while it moves, and sways with its speed. `marks` are detents: the thumb clicks
into one when the pointer comes within a few pixels of it, and a Force Touch trackpad taps.

    ElasticSlider(label="Volume", value=60, max=100, step=1, marks=[0, 50 => "50%", 100],
                  format=v -> "\$(round(Int, v))%", start_icon="volume-down", end_icon="volume-up")
"""
@def mutable struct ElasticSlider <: SemanticUI
  value::Float64 = 0.5
  min::Float64 = 0.0
  max::Float64 = 1.0
  # The gap between the values it stops at, counted from `min`. 0 lets it stop anywhere.
  step::Float64 = 0.0
  # How far ⇧ with an arrow key, Page Up and Page Down move it. 0 is a tenth of its length.
  large_step::Float64 = 0.0
  # Detents: values, or `value => "label"` pairs whose labels show under the track. A click on a label goes to its value.
  marks::Vector{Any} = Any[]
  # Called each time `value` changes
  onchange::Function = slider -> nothing
  # Called once a drag is let go, or a key or a label has changed the value
  oncommit::Function = slider -> nothing
  # What the readout and the tag show for a value. `nothing` shows the number.
  format::Union{Nothing,Function} = nothing
  # A name over the slider, at the left. The readout goes at its right.
  label::String = ""
  # Show the value as text: beside the label, or at the right of the track when there's no label.
  # The tag over the thumb shows it while the slider moves, either way.
  show_value::Bool = true
  # The names of icons, as Icon takes them, at the start and end of the track
  start_icon::String = ""
  end_icon::String = ""
  disabled::Bool = false
  # The sizes when the theme's text has its usual size. The rest of it is in proportion to the thumb.
  thumb::px = 24px
  track::px = 8px
  # The most the track stretches past an end. Give a slider with something close beside it less, so the thumb stops short of it.
  stretch::px = 26px
  # The size of the label, the readout and the tag. `nothing` is 13pt at the theme's size.
  text_size::Any = nothing
  # --- what it's doing ---
  pos::Spring = Spring()          # where the thumb is going, in percent of the track
  lag::Spring = Spring()          # how far behind that it shows, while it catches up
  over::Spring = Spring()         # how far, in px, the track is stretched past an end: below 0 past the start
  press::Spring = Spring()        # 1 while the pointer holds it: the track is thicker
  grow::Spring = Spring(x=1.0, goal=1.0)   # the thumb's size
  trail::Spring = Spring()        # where the tag is, in percent of the track
  goal::Float64 = NaN             # where the thumb was last sent outside a drag. NaN before the first frame.
  drag::Union{Nothing,Drag} = nothing
  keyed::Bool = false             # a key moved it, and it still has the keyboard
  linger_until::Float64 = 0.0     # the tag stays until this time() after a drag
  tag_on::Bool = false
  tag_since::Float64 = 0.0        # when the tag last came or went
  tag_from::NTuple{3,Float64} = (0.0, 1.0, 0.0)   # its opacity, size and drop when it last came or went
  # How much the tag shows, from 0 to 1. A readout of the value beside the slider can fade by it, as its own does.
  tag_opacity::Float64 = 0.0
  tag_scale::Spring = Spring(x=0.7, goal=0.7)
  tag_drop::Spring = Spring(x=6.0, goal=6.0)      # how far below its place it is, at Arc's size
  pops::Dict{Float64,Float64} = Dict{Float64,Float64}()   # the time each tick last popped, by its mark
  stepped::Float64 = 0.0          # when the springs last moved on
  rail::Float64 = 1.0             # the track's length in px in the last frame
  version::Int = 0                # goes up each time the pointer or a key changes it
end

const DETENT = 7.0       # how near a mark the pointer has to come to click into it
const BUMP = 260.0       # how fast a key at an end hits it, in px a second
const REACH = 12.0       # how far round the thumb a press still takes hold of it
const LINGER = 0.7       # seconds the tag stays after a drag
const TRACK_NAME = "ElasticSlider track"

"How big it is against Arc's own, which has a 24px thumb"
unit(s::ElasticSlider) = s.thumb.value / 24 * scale(theme(s))
thumb_px(s::ElasticSlider) = s.thumb.value * scale(theme(s))
track_px(s::ElasticSlider) = s.track.value * scale(theme(s))
stretch_px(s::ElasticSlider) = s.stretch.value * scale(theme(s))
text_size(s::ElasticSlider) = s.text_size === nothing ? sized(13pt, theme(s)) : s.text_size
span(s::ElasticSlider) = s.max == s.min ? 1.0 : s.max - s.min

"Where `v` is along the track, in percent"
pct(s::ElasticSlider, v) = (v - s.min) / span(s) * 100
value_at(s::ElasticSlider, p) = s.min + p / 100 * span(s)

decimals(x) = (t = string(Float64(x)); occursin('e', t) ? 6 : x == round(x) ? 0 : length(split(t, '.')[2]))

"The value nearest to `v` that it can stop at"
snap(s::ElasticSlider, v) = s.step > 0 ?
  clamp(round(s.min + round((v - s.min) / s.step) * s.step; digits=max(decimals(s.step), decimals(s.min))), s.min, s.max) :
  clamp(v, s.min, s.max)

"The text for the value `v`"
shown(s::ElasticSlider, v=s.value) = s.format !== nothing ? string(s.format(v)) :
  s.step > 0 ? (d = max(decimals(s.step), decimals(s.min)); d == 0 ? string(round(Int, v)) : string(round(v; digits=d))) :
  string(round(v; digits=2))

"Its marks as (value, label) pairs, with the ones outside its ends left out"
mark_list(s::ElasticSlider) = begin
  out = Tuple{Float64,String}[]
  for m in s.marks
    v, label = m isa Pair ? (Float64(m.first), string(m.second)) : (Float64(m), "")
    s.min <= v <= s.max && push!(out, (v, label))
  end
  out
end

"How far an arrow key moves it: one step, or a fiftieth of its length"
small_step(s::ElasticSlider) = s.step > 0 ? s.step : span(s) / 50
large_step(s::ElasticSlider) = s.large_step > 0 ? s.large_step : max(small_step(s), snap(s, s.min + span(s) / 10) - s.min)

fade(c::Colorant, a) = RGBA(red(c), green(c), blue(c), clamp(alpha(c) * a, 0.0, 1.0))

describe(s::ElasticSlider) = begin
  t = theme(s)
  now = time()
  s.drag === nothing || release_if_up!(s, now)
  follow_value!(s)
  animate_frame!(s, now)
  k = unit(s)
  thumb = thumb_px(s)
  size = text_size(s)
  dim = s.disabled ? 0.5 : 1.0
  readout = Text(shown(s), size=size, color=fade(t.dim, dim * (1 - s.tag_opacity)), wrap=WrapMode.none)
  # The part that takes the pointer, as tall as a control. It draws nothing itself: the draw below does.
  body = Any[Box(width(grow=GrowType.Grow), height(px(thumb * 1.5)), name=TRACK_NAME)]
  # The icon on the side that's pulled moves out with the track. The other stays.
  icon_size = px(round(thumb * 2 / 3))
  isempty(s.start_icon) || pushfirst!(body, Box(offset_x=px(min(0.0, s.over.x)), Icon(s.start_icon, size=icon_size, color=fade(t.dim, dim))))
  isempty(s.end_icon) || push!(body, Box(offset_x=px(max(0.0, s.over.x)), Icon(s.end_icon, size=icon_size, color=fade(t.dim, dim))))
  if s.show_value && isempty(s.label)
    # Room for its widest value, so the track keeps its length while the text changes
    room = maximum(v -> text_width(readout, shown(s, v)), (s.min, s.max, s.value))
    push!(body, Row(width(room), justify=Alignment.End, readout))
  end
  parts = Any[Row(width(grow=GrowType.Grow), Alignment.Center, child_gap=px(12k), body...)]
  # Room under the track for the marks' labels, which the draw below writes
  any(m -> !isempty(m[2]), mark_list(s)) && push!(parts, Box(width(grow=GrowType.Grow), height(px(1.25 * flt(size)))))
  isempty(s.label) && return Column(width(grow=GrowType.Grow), parts...)
  # Each Text is in a Box, or it would take half the room that the gap between them grows into
  header = Row(width(grow=GrowType.Grow), Alignment.Center,
    Box(Text(s.label, size=size, weight=500, color=fade(t.text, dim), wrap=WrapMode.none)),
    Box(width(grow=GrowType.Grow)),
    (s.show_value ? (Box(readout),) : ())...)
  Column(width(grow=GrowType.Grow), child_gap=px(8k), header, Column(width(grow=GrowType.Grow), parts...))
end

"""
A value that changed outside a drag, from a key, the app or an undo, sends the thumb there on a
spring from wherever it shows. On the first frame it's just there.
"""
follow_value!(s::ElasticSlider) = begin
  s.drag === nothing || return
  target = pct(s, s.value)
  isnan(s.goal) && (jump!(s.pos, target); jump!(s.trail, target); s.goal = target; return)
  abs(target - s.goal) < 1e-9 && return
  from, v = s.pos.x + s.lag.x, speed(s.pos) + speed(s.lag)
  jump!(s.lag, 0.0)
  jump!(s.pos, from)
  animate!(s.pos, target; SNAPPY..., v=v, rest=0.002)
  s.goal = target
end

"Move every spring on to `now`, show or hide the tag, and ask for another frame while anything moves"
animate_frame!(s::ElasticSlider, now) = begin
  dt = clamp(now - s.stepped, 0.0, 1/30)   # a slow frame doesn't use up an animation before it shows
  s.stepped = now
  moving = step!(s.pos, dt) | step!(s.lag, dt) | step!(s.over, dt) | step!(s.press, dt) | step!(s.grow, dt)
  # The tag trails the thumb
  at = s.pos.x + s.lag.x
  if abs(s.trail.x - at) > s.trail.rest || abs(s.trail.v) > 10s.trail.rest
    s.trail.goal = at
    s.trail.moving || animate!(s.trail, at; TRAIL..., v=s.trail.v, rest=0.005)
  end
  moving |= step!(s.trail, dt)
  moving |= step_tag!(s, now, dt)
  filter!(p -> now - p.second < 0.36, s.pops)
  moving |= !isempty(s.pops)
  if moving
    redraw_in!(s, 1/60)
  elseif s.linger_until > now
    redraw_in!(s, s.linger_until - now)   # to take the tag away on time
  end
end

"""
The tag shows while the pointer holds the thumb, while a key moves it, and for a moment after.
It comes in from a little below, smaller and clear, and goes the same way, a little quicker.
"""
step_tag!(s::ElasticSlider, now, dt) = begin
  want = s.drag !== nothing || s.keyed || now < s.linger_until
  if want != s.tag_on
    s.tag_on, s.tag_since = want, now
    s.tag_from = (s.tag_opacity, s.tag_scale.x, s.tag_drop.x)
    if want
      s.tag_opacity < 0.01 && (jump!(s.tag_scale, 0.7); jump!(s.tag_drop, 6.0))
      animate!(s.tag_scale, 1.0; SNAPPY..., rest=0.001)
      animate!(s.tag_drop, 0.0; SNAPPY..., rest=0.01)
    end
  end
  op, sc, dr = s.tag_from
  if s.tag_on
    d = clamp((now - s.tag_since) / 0.15, 0.0, 1.0)
    s.tag_opacity = op + (1 - op) * enter_ease(d)
    moving = step!(s.tag_scale, dt) | step!(s.tag_drop, dt)
    return moving || d < 1
  end
  d = clamp((now - s.tag_since) / 0.1, 0.0, 1.0)
  e = standard_ease(d)
  s.tag_opacity = op * (1 - e)
  jump!(s.tag_scale, sc + (0.85 - sc) * e)
  jump!(s.tag_drop, dr + (4.0 - dr) * e)
  d < 1
end

"A tick grows to 2.1 times its size and back when the thumb clicks into its detent"
pop_scale(e) = e >= 0.36 ? 1.0 : e < 0.18 ? 1 + 1.1 * enter_ease(e / 0.18) : 2.1 - 1.1 * enter_ease((e - 0.18) / 0.18)

# --- where its parts are -------------------------------------------------------------------

"The rectangle of the part that takes the pointer, in the layout `ui` of the slider"
control(ui) = begin
  ui isa ConcreteRect || return nothing
  ui.from isa Container && ui.from.name == TRACK_NAME && return ui
  for child in ui.children
    found = control(child)
    found === nothing || return found
  end
  nothing
end

"""
Where the track is in the last frame, as `(left, top, width, height)` in px, or `nothing`
before the first frame. It's in by half a thumb from each end of the part that takes the
pointer, so a thumb at either end stays inside it.
"""
rail(s::ElasticSlider) = begin
  r = rect(s)
  c = r === nothing ? nothing : control(r)
  c === nothing && return nothing
  th, h = thumb_px(s), track_px(s)
  (left=c.left + px(th / 2), top=c.top + c.height / 2 - px(h / 2), width=c.width - px(th), height=px(h))
end

"The left end and the length of the track in the control `c`, in px"
rail_of(s::ElasticSlider, c) = (th = thumb_px(s); (c.left.value + th / 2, max(1.0, c.width.value - th)))

"The labels of the marks under the control `c`, as (value, label, left, baseline, width), and the font they're in"
mark_labels(s::ElasticSlider, c) = begin
  t = theme(s)
  size = flt(text_size(s)) * 12 / 14
  f = skia_font(t.family, size)
  l, w = rail_of(s, c)
  half = thumb_px(s) / 2
  base = c.top.value + c.height.value + (1.25 * flt(text_size(s)) + font_metrics(f).capHeight) / 2
  labels = map(filter(m -> !isempty(m[2]), mark_list(s))) do (v, label)
    x = l + pct(s, v) / 100 * w
    lw = text_width(f, label).value
    # The labels at the ends keep in line with the ends of the control
    left = v == s.min ? x + max(-lw / 2, -half) : v == s.max ? x + min(-lw / 2, -lw + half) : x - lw / 2
    (value=v, label=label, left=left, baseline=base, width=lw)
  end
  labels, f
end

# --- the pointer and the keys -------------------------------------------------------------

cursor(s::ElasticSlider) = s.disabled ? :arrow : :hand

"How far from the nearest mark within reach `p` is, as that mark, or `nothing`"
detent_at(s::ElasticSlider, p) = begin
  best, gap = nothing, DETENT * unit(s)
  for (v, _) in mark_list(s)
    d = abs((p - pct(s, v)) / 100 * s.rail)
    if d <= gap
      best, gap = v, d
    end
  end
  best
end

"A tap from a Force Touch trackpad, as a Mac gives when a dragged thing lines up with a guide"
tap() = if Sys.isapple()
  performer = msg(cls("NSHapticFeedbackManager"), "defaultPerformer")
  # The pattern is "alignment", to be done now
  performer == C_NULL || ccall((:objc_msgSend, libobjc), Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Int, UInt),
                               performer, sel("performFeedbackPattern:performanceTime:"), 1, 1)
  nothing
end

"The tick of `mark` pops, and with `haptic` the trackpad taps"
pulse!(s::ElasticSlider, mark, now; haptic=true) = (s.pops[mark] = now; haptic && tap(); nothing)

"Change the value to `next`, and tell `onchange` if that's new"
emit!(s::ElasticSlider, next) = begin
  next == s.value && return
  s.value = next
  s.onchange(s)
end

"Move the thumb to `placed` through a spring on how far behind it shows, so the jump reads as travel"
glide!(s::ElasticSlider, placed) = begin
  from = s.pos.x + s.lag.x
  jump!(s.pos, placed)
  jump!(s.lag, from - placed)
  animate!(s.lag, 0.0; SNAPPY..., rest=0.002)
end

"The pointer is at `at` percent of the track while it holds the thumb"
follow!(s::ElasticSlider, at, now; first=false) = begin
  d = s.drag
  raw = at - d.grab
  edge = clamp(raw, 0.0, 100.0)
  # iOS's resistance: each pixel past the end gives less, and it never goes past `stretch`
  limit = stretch_px(s)
  past = (raw - edge) / 100 * s.rail
  set!(s.over, sign(past) * (1 - 1 / (abs(past) * 0.55 / limit + 1)) * limit, now)
  detent = detent_at(s, edge)
  placed = detent === nothing ? edge : pct(s, detent)
  if first || detent != d.detent
    detent === nothing || first || pulse!(s, detent, now)
    glide!(s, placed)
  else
    set!(s.pos, placed, now)
  end
  d.detent, d.edge = detent, edge
  push!(d.samples, (now, placed))
  length(d.samples) > 6 && popfirst!(d.samples)
  s.version += 1
  emit!(s, detent === nothing ? snap(s, value_at(s, edge)) : detent)
end

"""
Let go of the thumb. It springs to its value with the speed it was thrown at, and the stretch
springs back with the speed it was let go at.
"""
release!(s::ElasticSlider, now) = begin
  d = s.drag
  d === nothing && return
  s.drag = nothing
  v = 0.0
  if length(d.samples) >= 2
    (t1, p1), (t2, p2) = d.samples[1], d.samples[end]
    elapsed = t2 - t1
    elapsed > 0.008 && now - t2 < 0.06 && (v = (p2 - p1) / elapsed)
  end
  v += speed(s.lag, now)
  next = d.detent === nothing ? snap(s, value_at(s, d.edge)) : d.detent
  from = s.pos.x + s.lag.x
  jump!(s.lag, 0.0)
  jump!(s.pos, from)
  s.goal = pct(s, next)
  animate!(s.pos, s.goal; SNAPPY..., v=v, rest=0.002)
  animate!(s.over, 0.0; SNAP_BACK..., v=speed(s.over, now), rest=0.05)
  animate!(s.press, 0.0; SNAPPY..., rest=0.001)
  animate!(s.grow, 1.0; SNAPPY..., rest=0.001)
  emit!(s, next)
  s.linger_until = now + LINGER
  s.version += 1
  s.oncommit(s)
  redraw_in!(s, 0)
end

"A release can go to another node than the slider, so a frame with the button up lets go too"
release_if_up!(s::ElasticSlider, now) = begin
  w = window_of(s)
  w === nothing || Keys.mouse_left in w.keys || release!(s, now)
end

onkey(s::ElasticSlider, e::KeyPress{Keys.mouse_left}) = begin
  s.disabled && return handled
  focus(s)
  r = rect(s)
  c = r === nothing ? nothing : control(r)
  c === nothing && return handled
  now = time()
  x, y = e.window.mouse[1].value, e.window.mouse[2].value
  l, w = rail_of(s, c)
  s.rail = w
  # A click on a mark's label goes to its value
  labels, f = mark_labels(s, c)
  size = flt(text_size(s))
  for m in labels
    if m.left - 4 <= x <= m.left + m.width + 4 && m.baseline - size <= y <= m.baseline + size / 2
      m.value == s.value && return handled
      emit!(s, m.value)
      pulse!(s, m.value, now; haptic=false)
      s.version += 1
      s.oncommit(s)
      return handled
    end
  end
  # A press on the thumb keeps hold of it where it was taken, so the thumb stays under the pointer.
  # A press on the track pulls the thumb over on a spring.
  from = s.pos.x + s.lag.x
  mid = c.top.value + c.height.value / 2
  grabbed = hypot(x - (l + from / 100 * w + s.over.x), y - mid) <= thumb_px(s) / 2 * s.grow.x + REACH * unit(s)
  inside = c.left.value <= x <= c.left.value + c.width.value && c.top.value <= y <= c.top.value + c.height.value
  (grabbed || inside) || return handled
  at = (x - l) / w * 100
  jump!(s.lag, 0.0)
  jump!(s.pos, from)
  s.drag = Drag(grab=grabbed ? at - from : 0.0, edge=from)
  s.linger_until = 0.0
  animate!(s.press, 1.0; SNAPPY..., rest=0.001)
  animate!(s.grow, 1.28; SNAPPY..., rest=0.001)
  follow!(s, grabbed ? from + s.drag.grab : at, now; first=true)
  redraw_in!(s, 0)
  handled
end

# A drag is the slider's, so the nodes above don't act on it too
onmouse(s::ElasticSlider, e::MouseMove) = begin
  s.drag === nothing && return nothing
  now = time()
  Keys.mouse_left in e.window.keys || (release!(s, now); return handled)
  r = rect(s)
  c = r === nothing ? nothing : control(r)
  c === nothing && return handled
  l, w = rail_of(s, c)
  s.rail = w
  follow!(s, (e.position[1].value - l) / w * 100, now)
  redraw_in!(s, 0)
  handled
end

onkey(s::ElasticSlider, ::KeyRelease{Keys.mouse_left}) = s.drag === nothing ? nothing : (release!(s, time()); handled)

"""
A key moves it toward `wanted`. At an end it can't go further, so the track stretches toward
the key and springs back, and the key lands on something.
"""
key_to!(s::ElasticSlider, wanted) = begin
  s.disabled && return handled
  s.keyed = true
  next = snap(s, wanted)
  if next == s.value
    toward = sign(wanted - s.value)
    toward == 0 || animate!(s.over, 0.0; SNAP_BACK..., v=toward * BUMP * unit(s), rest=0.05)
  else
    emit!(s, next)
    any(m -> m[1] == next, mark_list(s)) && pulse!(s, next, time(); haptic=false)
    s.oncommit(s)
  end
  s.version += 1
  redraw_in!(s, 0)
  handled
end

nudge!(s::ElasticSlider, e, by) = key_to!(s, s.value + by * (Keys.shft in e.window.keys ? large_step(s) : small_step(s)))

onkey(s::ElasticSlider, e::KeyPress{Keys.right}) = nudge!(s, e, 1)
onkey(s::ElasticSlider, e::KeyPress{Keys.up}) = nudge!(s, e, 1)
onkey(s::ElasticSlider, e::KeyPress{Keys.left}) = nudge!(s, e, -1)
onkey(s::ElasticSlider, e::KeyPress{Keys.down}) = nudge!(s, e, -1)
onkey(s::ElasticSlider, ::KeyPress{Keys.pageup}) = key_to!(s, s.value + large_step(s))
onkey(s::ElasticSlider, ::KeyPress{Keys.pagedown}) = key_to!(s, s.value - large_step(s))
onkey(s::ElasticSlider, ::KeyPress{Keys.home}) = key_to!(s, s.min)
onkey(s::ElasticSlider, ::KeyPress{Keys._end}) = key_to!(s, s.max)

onblur(s::ElasticSlider, from) = (from === s && s.keyed && (s.keyed = false; s.version += 1; redraw_in!(s, 0)); nothing)

# --- drawing -------------------------------------------------------------------------------

"Fill `path` with `colour`, blurred by `blur`, for a soft shadow"
soft(ctx, path, colour, blur) = begin
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_paint_set_color(paint, sk_color(colour))
  # A blur fades out over 3 sigma, and sigma is half of the blur
  mask = Skia.sk_maskfilter_new_blur_with_flags(Skia.SK_BLUR_STYLE_NORMAL, flt(blur / 2), true)
  Skia.sk_paint_set_maskfilter(paint, mask)
  Skia.sk_canvas_draw_path(ctx, path, paint)
  Skia.sk_maskfilter_unref(mask)
  Skia.sk_paint_delete(paint)
end

"A soft shadow of a rounded rectangle"
soft_box(ctx, x, y, w, h, r, colour, blur) = begin
  path = Skia.sk_path_new()
  Skia.sk_path_add_rounded_rect(path, Ref(Skia.sk_rect_t(flt(x), flt(y), flt(x + w), flt(y + h))), flt(r), flt(r), Skia.SK_PATH_DIRECTION_CW)
  soft(ctx, path, colour, blur)
  Skia.sk_path_delete(path)
end

"""
The track, the part of it that's full, a dot at each mark, the thumb, the tag over it, and
the labels of the marks. The track is the only part that stretches. The rest rides along.
"""
draw(ctx, size, ui::ConcreteRect, s::ElasticSlider) = begin
  c = control(ui)
  c === nothing && return
  t = theme(s)
  k = unit(s)
  now = time()
  th = thumb_px(s)
  l, w = rail_of(s, c)
  s.rail = w
  mid = c.top.value + c.height.value / 2
  over = s.over.x
  # A disabled slider is drawn at half strength, as a whole
  s.disabled && Skia.sk_canvas_save_layer_alpha(ctx, C_NULL, 0x80)
  # The band grows away from the end it's held at, and thins as it does, like a band pulled tight. A press thickens it.
  bw = w + abs(over)
  bh = track_px(s) * (1 + s.press.x * 0.45) * (1 - min(abs(over) / stretch_px(s), 1.0) * 0.32)
  bl, bt = over < 0 ? l + w - bw : l, mid - bh / 2
  rounded_rectangle(ctx, bl, bt, bw, bh, bh / 2, background=t.line)
  at = s.pos.x + s.lag.x
  fw = bw * clamp(at, 0.0, 100.0) / 100
  fw > 0 && rounded_rectangle(ctx, bl, bt, fw, bh, min(fw, bh) / 2, background=t.accent)
  # A dot at each mark between the ends, light on the full part. It pops when the thumb clicks into it.
  for (v, _) in mark_list(s)
    s.min < v < s.max || continue
    x = l + pct(s, v) / 100 * w
    r = 2k * (haskey(s.pops, v) ? pop_scale(now - s.pops[v]) : 1.0)
    rounded_rectangle(ctx, x - r, mid - r, 2r, 2r, r, background=v <= s.value ? fade(t.on_accent, 0.6) : fade(t.text, 0.32))
  end
  # The thumb, which swells while it's held
  x = l + at / 100 * w + over
  r = th / 2 * s.grow.x
  path = Skia.sk_path_new()
  Skia.sk_path_add_circle(path, flt(x), flt(mid + SHADOW_DROP.value * k), flt(r - 0.5k), Skia.SK_PATH_DIRECTION_CW)
  soft(ctx, path, SHADOW, SHADOW_BLUR.value * k)
  Skia.sk_path_delete(path)
  rounded_rectangle(ctx, x - r, mid - r, 2r, 2r, r, background=KNOB)
  rounded_rectangle(ctx, x - r, mid - r, 2r, 2r, r, color=EDGE, stroke_width=1)
  # A ring round it while the keys move it, so it's clear where they go
  s.keyed && rounded_rectangle(ctx, x - r - 3k, mid - r - 3k, 2r + 6k, 2r + 6k, r + 3k, color=fade(t.accent, 0.5), stroke_width=2k)
  s.tag_opacity > 0.005 && draw_tag(ctx, s, c, l, w, mid)
  # The marks' labels. The one at the value is darker.
  labels, f = mark_labels(s, c)
  for m in labels
    text(ctx, (m.left, m.baseline), f, m.value == s.value ? t.text : t.dim, m.label)
  end
  s.disabled && Skia.sk_canvas_restore(ctx)
end

"""
The tag: a dark pill with the value, hung over the thumb. It trails the thumb on a spring and
swings from a point under it with the thumb's speed. It keeps inside the ends of the control.
"""
draw_tag(ctx, s::ElasticSlider, c, l, w, mid) = begin
  t = theme(s)
  k = unit(s)
  size = flt(text_size(s))
  f = skia_font(t.family, size, "Medium")
  words = shown(s)
  tw = text_width(f, words).value
  bw, bh = tw + 1.7size, 2.0size
  left, right = c.left.value, c.left.value + c.width.value
  cx = clamp(l + s.trail.x / 100 * w, left + bw / 2, right - bw / 2) + s.over.x
  bottom = mid - thumb_px(s) / 2 - 10k
  # It swings and grows from a point under it, at 130% of its height
  ox, oy = cx, bottom + 0.3bh
  turn = clamp(-s.trail.v / 100 * w * 0.009, -11.0, 11.0)
  op = s.tag_opacity
  Skia.sk_canvas_save(ctx)
  Skia.sk_canvas_translate(ctx, flt(ox), flt(oy + s.tag_drop.x * k))
  Skia.sk_canvas_rotate_radians(ctx, flt(deg2rad(turn)))
  Skia.sk_canvas_scale(ctx, flt(s.tag_scale.x), flt(s.tag_scale.x))
  Skia.sk_canvas_translate(ctx, flt(-ox), flt(-oy))
  soft_box(ctx, cx - bw / 2, bottom - bh + 2k, bw, bh, bh / 2, RGBA(0.0, 0.0, 0.0, 0.18op), 8k)
  rounded_rectangle(ctx, cx - bw / 2, bottom - bh, bw, bh, bh / 2, background=fade(t.text, op))
  text(ctx, (cx - tw / 2, bottom - bh / 2 + font_metrics(f).capHeight / 2), f, fade(t.surface, op), words)
  Skia.sk_canvas_restore(ctx)
end

"The value the slider is at"
integrate(s::ElasticSlider) = s.value

# What `describe` reads, so that it only runs again when one of these changes
inputs(s::ElasticSlider) = (s.value, s.min, s.max, s.step, s.marks, s.format === nothing ? UInt(0) : objectid(s.format), s.label, s.show_value, s.start_icon,
                            s.end_icon, s.disabled, s.thumb, s.track, s.stretch, s.text_size, s.version, s.tag_opacity)

# A slider made again in place of this one carries on moving from where it was
carry!(new::ElasticSlider, old::ElasticSlider) = begin
  for f in (:pos, :lag, :over, :press, :grow, :trail, :goal, :keyed, :linger_until, :tag_on, :tag_since,
            :tag_from, :tag_opacity, :tag_scale, :tag_drop, :pops, :stepped, :rail)
    setfield!(new, f, getfield(old, f))
  end
  new
end

export ElasticSlider
