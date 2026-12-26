# Soft Calendar
#
# A calendar card in the soft style where every part looks pressed out of, or
# into, one sheet of plastic. A part has no outline. A light shadow up and to
# the left and a dark one down and to the right raise it, and the same two
# shadows inside a part sink it. It follows a design in a video that @seanaiux
# posted on X in December 2026.
#
#     julia --project=. examples/29_soft_calendar.jl
#
# Things to try:
#   - Click a day. The raised marker slides to it, and the date and the event
#     fade over to the new day's.
#   - Click Month. The tray of days opens to show the whole month, and Week
#     closes it again round the week of the day that's picked.
#   - Click a pale day of the month before or after to go to that month.
#   - The arrow keys move a day or a week at a time.
#   - Click + to add an event to the day. Click the event to see the day's next one.
#
# The round button with the sliders on it goes in when you press it, and does nothing more.

@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl"...
@use "../Interface/Geometric"...
@use "../Interface/abstract" SemanticUI WrapMode describe describe! add_child! handled focus window_of
@use "../Interface/draw" cursor redraw_in! click_starts! click_ends! ishovered
@use "../Interface/Semantic/Icon" Icon
@use Colors: RGBA
@use Dates: Dates, Date, Day, dayofweek, dayname, monthname, firstdayofmonth, firstdayofweek, daysinmonth

grey(r, g, b, a=1.0) = RGBA(r / 255, g / 255, b / 255, a)

const PAGE = grey(221, 226, 233)     # the sheet that everything is pressed from
const FACE = grey(215, 221, 229)     # a raised part, before the light falls on it
const FLOOR = grey(222, 227, 234)    # the bottom of a sunk part
const LIGHT = grey(255, 255, 255)    # where the light falls
const SHADE = grey(150, 161, 178)    # where it doesn't
const INK = grey(45, 48, 56)         # the big date
const TEXT = grey(62, 66, 76)        # the days and the titles
const DIM = grey(152, 157, 168)      # what matters less
const PALE = grey(180, 185, 194)     # the days of other months
const ORANGE = grey(244, 113, 58)    # the day that's picked, and what's on

const SANS = "Helvetica Neue"
const MONO = "Menlo"

const CARD = 380px       # how wide the card is
const EDGE = 28px        # between the card's edge and what's in it
const ROW = 42px         # how high a week of days is
const ABOVE = 23px       # in the tray, above the first week, where the letters of the days are
const BELOW = 10px       # in the tray, below the last week
const MARKER = (34px, 38px)

const SLIDE = 0.32   # seconds the marker takes to slide to a day
const TURN = 0.6     # seconds the date and the event take to fade over to the new ones
const OPEN = 0.5     # seconds the tray takes to open to a month

"A line of text that doesn't wrap"
label(s, size, color; weight=400, family=SANS) =
  Text(string(s), size=size, color=color, weight=weight, family=family, wrap=WrapMode.none)

"`c` with `a` of its strength"
faded(c, a) = RGBA(c.r, c.g, c.b, c.alpha * a)

"""
A box has one shadow, and each part here needs up to four. This makes one box
inside another for each of `shades`. The outermost has the size and the colour
in `outer` and the keywords, like `offset_x`. The innermost holds `content`,
with the padding and alignment in `inner`.
"""
function shaded(shades, corner, outer, inner, content...; kw...)
  length(shades) == 1 && return Box(outer..., corner, shades[1], inner..., content...; kw...)
  fill = (width(grow=GrowType.Grow), height(grow=GrowType.Grow), corner)
  box = Box(fill..., shades[end], inner..., content...)
  for s in shades[end-1:-1:2]
    box = Box(fill..., s, box)
  end
  Box(outer..., corner, shades[1], box; kw...)
end

"`a` with `t` of the way to `b` mixed in"
mix(a, b, t) = RGBA(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t, a.alpha + (b.alpha - a.alpha) * t)

"""
The shadows of a part that stands above the page: light falls on its top left
and it casts a shadow down and to the right. `lift` is how far it stands out. A
wide inside shadow of light, from the top left, makes its face paler there, as
if the face were a little domed. `dome` is how far across the face the pale
part fades out: about a third of the part's width. `strength` fades all three.
"""
lifted(lift, dome, strength=1.0) =
  (shadow(-5px * lift, -6px * lift, 12px * lift, faded(LIGHT, strength)),
   # It's a little smaller than the part, so that it doesn't dull the light on the other side
   shadow(7px * lift, 8px * lift, 13px * lift, faded(SHADE, 0.72strength), spread=-2.5px * lift),
   # The edges that cast this one are well inside the part at its top and left, and so far out at
   # its right and bottom that no light comes from there
   shadow(1.45dome, 1.45dome, 2dome, faded(LIGHT, 0.62strength), spread=-0.55dome, inset=true))

"""
The shadows of a part that's pressed into the page: its top and left edges
shade its floor, and light catches its bottom and right edges. `depth` is how
far in it is, from 0, level with the page, to 1.
"""
sunk(depth=1.0) =
  (shadow(4px * depth, 4px * depth, 9px * depth, faded(SHADE, 0.6depth), inset=true),
   shadow(-3px * depth, -4px * depth, 7px * depth, faded(LIGHT, depth), inset=true))

"A part that stands above the page. `rim` is how strong the pale line round its edge is."
raised(corner, outer, inner, content...; lift=1.0, dome=11px, rim=0.25, kw...) =
  shaded(lifted(lift, dome), corner, (background(FACE), outer...),
         (border(1px, :solid, faded(LIGHT, rim)), inner...), content...; kw...)

"A part that's pressed into the page"
sunken(corner, outer, inner, content...; kw...) =
  shaded(sunk(), corner, (background(FLOOR), outer...), inner, content...; kw...)

struct Event
  time::String
  title::String
  note::String
end

december(day, events...) = Date(2026, 12, day) => collect(Event, events)

"What's planned, by day"
plans() = Dict{Date,Vector{Event}}(
  december(3, Event("12:30", "Lunch with Nino", "Cafe Leila")),
  december(7, Event("10:00", "Sprint planning", "1h"), Event("15:30", "Dentist", "Old town")),
  december(9, Event("19:00", "Book club", "Online")),
  december(11, Event("08:15", "Car service", "Drop off")),
  december(14, Event("09:30", "Design review", "45m"), Event("17:00", "Gym", "Legs")),
  december(16, Event("13:00", "Renew passport", "Bring photos")),
  december(18, Event("11:00", "Demo day", "Main hall"), Event("14:00", "Retro", "30m"), Event("20:00", "Team dinner", "Barbarestan")),
  december(21, Event("16:00", "Wrap presents", "Home")),
  december(22, Event("18:30", "Pack bags", "Home")),
  december(23, Event("09:00", "Flight to Tbilisi", "3h"), Event("19:30", "Dinner with family", "Home")),
  december(25, Event("18:00", "Christmas dinner", "Home")),
  december(26, Event("11:00", "Walk in the hills", "Mtatsminda")),
  december(28, Event("10:00", "Flight home", "3h")),
  december(30, Event("14:00", "Plan next year", "Notebook")),
  december(31, Event("21:00", "New Year's Eve", "Rooftop")))

"""
A calendar that shows one week or one month, with a marker on the day that's
picked. The fields after `plans` are where its moving parts have got to.
"""
@def mutable struct Calendar <: SemanticUI
  day::Date = Date(2026, 12, 25)
  month::Bool = false                           # it shows the whole month, not one week
  plans::Dict{Date,Vector{Event}} = plans()
  showing::Int = 1                              # which of the day's events the strip shows
  # The marker slides from `from`, a column and a week of the days that are shown, to the day that's picked
  from::Tuple{Float64,Float64} = (0.0, 0.0)
  slid::Float64 = 1.0
  # How many weeks the tray had room for before, when the month it shows changed
  weeks_were::Float64 = 0.0
  # The big date fades over from `before` to the day that's picked
  before::Date = Date(2026, 12, 25)
  turned::Float64 = 1.0
  # The strip fades over from `event_before` to the event it shows
  event_before::Union{Event,Nothing} = nothing
  swapped::Float64 = 1.0
  opened::Float64 = 0.0                         # how far the tray has opened, from a week, 0, to a month, 1
  stepped::Float64 = 0.0                        # the `time()` when these last moved
end

"The Monday of the first week that the month of `d` shows"
first_shown(d::Date) = firstdayofweek(firstdayofmonth(d))
"How many weeks the month of `d` shows"
weeks(d::Date) = cld(dayofweek(firstdayofmonth(d)) - 1 + daysinmonth(d), 7)
"The column and the week of `d` among the days that its own month shows, each from 1"
place(d::Date) = (Float64(dayofweek(d)), Float64(Dates.value(d - first_shown(d)) ÷ 7 + 1))
same_month(a::Date, b::Date) = firstdayofmonth(a) == firstdayofmonth(b)

"Quick at first, then slower as it arrives"
ease(d) = 1 - (1 - d)^3
"Slow at both ends"
glide(d) = d < 0.5 ? 4d^3 : 1 - (-2d + 2)^3 / 2
"How far a part has gone when it starts `from` of the way through a move and ends `to` of the way through"
part(d, from, to) = clamp((d - from) / (to - from), 0.0, 1.0)

"The column and the week that the marker is at now"
marker(c::Calendar) = begin
  col, week = place(c.day)
  e = ease(c.slid)
  (c.from[1] + (col - c.from[1]) * e, c.from[2] + (week - c.from[2]) * e)
end

"How many weeks the tray has room for when it's open. It's between two numbers while a month with more or fewer weeks comes in."
room(c::Calendar) = c.weeks_were + (weeks(c.day) - c.weeks_were) * ease(c.slid)

"The event that the strip shows, or `nothing` on a day with nothing planned"
event(c::Calendar) = begin
  list = get(c.plans, c.day, Event[])
  isempty(list) ? nothing : list[mod1(c.showing, length(list))]
end

"True while a part of `c` is on its way somewhere"
moving(c::Calendar) = c.slid < 1 || c.turned < 1 || c.swapped < 1 || c.opened != (c.month ? 1.0 : 0.0)

"Start the moves that a change to `c` needs from where everything is now"
start!(c::Calendar) = (c.stepped = time(); nothing)

"Take each moving part of `c` on by the time since the last frame, and ask for the next frame while any still moves"
step!(c::Calendar) = begin
  moving(c) || return
  now = time()
  # A slow frame doesn't use up a move before it shows
  dt = clamp(now - c.stepped, 0.0, 1 / 30)
  c.stepped = now
  c.slid = min(1.0, c.slid + dt / SLIDE)
  c.turned = min(1.0, c.turned + dt / TURN)
  c.swapped = min(1.0, c.swapped + dt / TURN)
  c.opened = c.month ? min(1.0, c.opened + dt / OPEN) : max(0.0, c.opened - dt / OPEN)
  moving(c) && redraw_in!(c, 1 / 60)
  nothing
end

"Pick the day `d`"
pick!(c::Calendar, d::Date) = begin
  d == c.day && return
  at = marker(c)
  had = room(c)
  c.event_before, c.swapped = event(c), 0.0
  c.before, c.turned = c.day, 0.0
  if same_month(d, c.day)
    c.from = at
  else
    # Another month's days come in at once. The marker starts in the same place on the screen:
    # the same week when the month shows, and the one week that shows otherwise.
    c.from = (at[1], c.month ? at[2] : place(d)[2])
  end
  c.weeks_were = had
  c.day, c.showing, c.slid = d, 1, 0.0
  start!(c)
end

"Show one week, or the whole month"
show_month!(c::Calendar, month::Bool) = (c.month == month || (c.month = month; start!(c)); nothing)

"Show the next of the day's events"
next_event!(c::Calendar) = begin
  length(get(c.plans, c.day, Event[])) > 1 || return
  c.event_before, c.swapped = event(c), 0.0
  c.showing += 1
  start!(c)
end

"Plan something new for the day that's picked, and show it"
add_event!(c::Calendar) = begin
  list = get!(c.plans, c.day, Event[])
  c.event_before, c.swapped = event(c), 0.0
  push!(list, Event("12:00", "New event", ""))
  c.showing = length(list)
  start!(c)
end

onkey(c::Calendar, ::KeyPress{Keys.left}) = (pick!(c, c.day - Day(1)); handled)
onkey(c::Calendar, ::KeyPress{Keys.right}) = (pick!(c, c.day + Day(1)); handled)
onkey(c::Calendar, ::KeyPress{Keys.up}) = (pick!(c, c.day - Day(7)); handled)
onkey(c::Calendar, ::KeyPress{Keys.down}) = (pick!(c, c.day + Day(7)); handled)

"One of the two words on the switch at the top"
@def mutable struct ViewChoice <: SemanticUI
  calendar::Calendar
  month::Bool = false
end

const CHOICE = (96px, 28px)

describe(v::ViewChoice) = begin
  c = v.calendar
  # The word under the raised part is the dark one
  on = (c.opened > 0.5) == v.month
  Box(width(CHOICE[1]), height(CHOICE[2]),
      Box(label(v.month ? "Month" : "Week", 11.5px, on ? TEXT : DIM, weight=500)))
end

cursor(::ViewChoice) = :hand
onkey(v::ViewChoice, ::KeyPress{Keys.mouse_left}) = (show_month!(v.calendar, v.month); handled)

"The switch between a week and a month: a track with a raised part that slides under the word that's on"
switch(c::Calendar) = begin
  # The raised part is across before the tray has finished
  across = c.month ? glide(part(c.opened, 0.0, 0.7)) : 1 - glide(part(1 - c.opened, 0.0, 0.7))
  sunken(radius(17px), (width(2CHOICE[1] + 6px), height(CHOICE[2] + 6px)), (padding(3px),),
    Stack(Alignment.Start,
      raised(radius(14px), (width(CHOICE[1]), height(CHOICE[2])), (), lift=0.55, offset_x=CHOICE[1] * across),
      Row(describe!(ViewChoice(calendar=c, month=false)), describe!(ViewChoice(calendar=c, month=true)))))
end

"""
A round button that goes in while the mouse button is down on it, and comes
out again when the button is let go. `face` makes what's drawn on it.
"""
@def mutable struct RoundButton <: SemanticUI
  face::Any = () -> Box()
  size::Any = 34px
  act::Any = () -> nothing
  down::Float64 = 0.0      # how far in it is, from 0, standing out, to 1, pressed in
  stepped::Float64 = 0.0   # the `time()` when it last moved
end

const PRESS = 0.1      # seconds a button takes to go in
const RELEASE = 0.22   # seconds it takes to come out again

"A plus sign with arms `size` long"
plus(size, color) = Stack(Box(width(size), height(1.6px), radius(0.8px), background(color)),
                          Box(width(1.6px), height(size), radius(0.8px), background(color)))

"True while the mouse button is down on `b`"
pressed(b::RoundButton) = (w = window_of(b); ishovered(b) && w !== nothing && Keys.mouse_left in w.keys)

"Take `b` on towards where the mouse button puts it, and ask for the next frame while it's on its way"
step!(b::RoundButton) = begin
  to = pressed(b) ? 1.0 : 0.0
  b.down == to && return
  now = time()
  dt = clamp(now - b.stepped, 0.0, 1 / 30)
  b.stepped = now
  b.down = to > b.down ? min(1.0, b.down + dt / PRESS) : max(0.0, b.down - dt / RELEASE)
  b.down == to || redraw_in!(b, 1 / 60)
  nothing
end

# As it goes in, the shadows that it casts on the page draw in under it and fade, and the shadows
# that its edge casts on its own floor grow. Part of the way in, it has both.
describe(b::RoundButton) = begin
  step!(b)
  d = glide(b.down)
  shades = filter(!isempty, (lifted(0.8 * (1 - 0.6d), b.size / 3, 1 - d)..., sunk(d)...))
  shaded(shades, radius(b.size / 2), (background(mix(FACE, FLOOR, d)), width(b.size), height(b.size)),
         (border(1px, :solid, faded(LIGHT, 0.25 * (1 - d))),), b.face())
end

cursor(::RoundButton) = :hand
onkey(b::RoundButton, e::KeyPress{Keys.mouse_left}) = (click_starts!(b, e); handled)
onkey(b::RoundButton, e::KeyRelease{Keys.mouse_left}) = click_ends!(b.act, b, e)

"A day in the tray. A click picks it."
@def mutable struct DayCell <: SemanticUI
  calendar::Calendar
  date::Date
end

describe(cell::DayCell) = begin
  c, d = cell.calendar, cell.date
  col, week = place(d)
  shown = same_month(d, c.day)
  shown || (week = d < c.day ? 1.0 : Float64(weeks(c.day)))
  # The number that the marker is over is the bright one, also while the marker passes
  at = marker(c)
  lit = abs(at[1] - col) < 0.5 && abs(at[2] - week) < 0.5
  planned = shown ? min(3, length(get(c.plans, d, Event[]))) : 0
  Stack(width(grow=GrowType.Grow), height(ROW),
    Box(label(string(Dates.day(d)), 14px, lit ? ORANGE : shown ? TEXT : PALE, weight=lit ? 700 : 400)),
    # A dot for each thing that's planned
    Row(offset_y=13px, child_gap=2.5px,
      (Box(width(2.5px), height(2.5px), radius(1.25px), background(faded(ORANGE, 0.85))) for _ in 1:planned)...))
end

cursor(::DayCell) = :hand
onkey(cell::DayCell, ::KeyPress{Keys.mouse_left}) = (pick!(cell.calendar, cell.date); handled)

"The tray of days: one week, or every week of the month as it opens, with the raised marker under the day that's picked"
tray(c::Calendar) = begin
  n = weeks(c.day)
  open = glide(c.opened)
  col, week = marker(c)
  # One week shows when it's shut, and the weeks slide so that it's the marker's week
  view = ROW * (1 + (room(c) - 1) * open)
  scrolled = ROW * (week - 1) * (1 - open)
  across = (CARD - 2EDGE) / 7
  first = first_shown(c.day)
  rows = map(1:n) do i
    top = ROW * (i - 1) - scrolled
    # How much of this week is in view. A week fades as it leaves, and one that has left isn't made.
    seen = clamp((min(top + ROW, view) - max(top, 0px)) / ROW, 0.0, 1.0)
    seen <= 0 && return Box(width(grow=GrowType.Grow), height(min=ROW, preferred=ROW))
    Row(width(grow=GrowType.Grow), height(min=ROW, preferred=ROW), opacity=seen^2,
      (describe!(DayCell(calendar=c, date=first + Day(7(i - 1) + j - 1))) for j in 1:7)...)
  end
  letters = Row(width(grow=GrowType.Grow), height(ABOVE), offset_y=7.5px,
    (Box(width(grow=GrowType.Grow), Box(label(l, 7.5px, j > 5 ? ORANGE : PALE, family=MONO, weight=j > 5 ? 700 : 400)))
     for (j, l) in enumerate("MTWTFSS"))...)
  sunken(radius(22px), (width(grow=GrowType.Grow), height(ABOVE + view + BELOW)), (),
    Stack(width(grow=GrowType.Grow), height(grow=GrowType.Grow), Alignment.Start,
      # The marker is under the numbers, and outside the box that cuts the weeks off, which would cut its shadow off too
      raised(radius(11px), (width(MARKER[1]), height(MARKER[2])), (), lift=0.7,
             offset_x=across * (col - 1) + (across - MARKER[1]) / 2,
             offset_y=ABOVE + ROW * (week - 1) - scrolled + (ROW - MARKER[2]) / 2 + 2.5px),
      Column(width(grow=GrowType.Grow), height(grow=GrowType.Grow), Alignment.Start,
        letters,
        Column(width(grow=GrowType.Grow), height(view), Alignment.Start, clip=true,
          # It has its whole height, or the layout would squash it to the height of what shows
          Column(width(grow=GrowType.Grow), height(min=ROW * n), offset_y=-scrolled, rows...)))))
end

"What the strip says about `e`: when it is, what it is and a note, or that the day is free"
strip_line(e::Event) =
  Row(width(grow=GrowType.Grow), height(grow=GrowType.Grow), padding(12px, 0px), Alignment.Center,
    Box(width(2.5px), height(16px), radius(1.25px), background(ORANGE)),
    Box(width(8px)),
    Box(label(e.time, 9.5px, DIM, family=MONO)),
    Box(width(8px)),
    Box(label(e.title, 12px, TEXT, weight=500)),
    Box(width(7px)),
    Box(padding(0px, 1px, 0px, 0px), label(e.note, 9.5px, PALE)))
strip_line(::Nothing) =
  Row(width(grow=GrowType.Grow), height(grow=GrowType.Grow), padding(15px, 0px), Alignment.Center,
    Box(label("Nothing planned", 12px, DIM)))

"The strip under the tray, with one of the day's events. A click shows the day's next one."
@def mutable struct EventStrip <: SemanticUI
  calendar::Calendar
end

describe(s::EventStrip) = begin
  c = s.calendar
  # The old line rises as it fades out, and the new one rises into its place
  gone, come = part(c.swapped, 0.0, 0.45), ease(part(c.swapped, 0.3, 1.0))
  layer(line, opacity, y) = Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), opacity=opacity, offset_y=y, line)
  sunken(radius(20px), (width(grow=GrowType.Grow), height(45px)), (),
    Stack(width(grow=GrowType.Grow), height(grow=GrowType.Grow), clip=true,
      (gone < 1 ? (layer(strip_line(c.event_before), 1 - gone, -7px * gone),) : ())...,
      layer(strip_line(event(c)), come, 7px * (1 - come))))
end

cursor(s::EventStrip) = length(get(s.calendar.plans, s.calendar.day, Event[])) > 1 ? :hand : nothing
onkey(s::EventStrip, ::KeyPress{Keys.mouse_left}) = (next_event!(s.calendar); handled)

"The big date: the day's number on the left, and its name over the month on the right"
heading(c::Calendar) = begin
  gone, come = part(c.turned, 0.0, 0.4), ease(part(c.turned, 0.35, 1.0))
  # Each of these is drawn twice while the day changes: the old one going and the new one coming
  twice(make) = Stack(Alignment.Start,
    (gone < 1 ? (Box(opacity=1 - gone, offset_y=-8px * gone, make(c.before)),) : ())...,
    Box(opacity=come, offset_y=8px * (1 - come), make(c.day)))
  number = twice(d -> Box(height(92px), offset_x=-2.5px, label(string(Dates.day(d)), 91px, INK, weight=300)))
  name(d) = Box(height(22px), label(dayname(d), 16px, TEXT, weight=500))
  names = Stack(Alignment.End,
    (gone < 1 ? (Box(opacity=1 - gone, offset_y=-6px * gone, name(c.before)),) : ())...,
    Box(opacity=come, offset_y=6px * (1 - come), name(c.day)))
  # The month stays as it is unless the new day is in another one
  stays = same_month(c.before, c.day)
  month(d) = Box(height(16px), label("$(monthname(d)) $(Dates.year(d))", 11.5px, DIM))
  months = Stack(Alignment.End,
    (!stays && gone < 1 ? (Box(opacity=1 - gone, month(c.before)),) : ())...,
    Box(opacity=stays ? 1.0 : come, month(c.day)))
  Row(width(grow=GrowType.Grow), height(126px), Alignment.End, padding(0px, 0px, 22px, 0px),
    number,
    Box(width(grow=GrowType.Grow)),
    Column(Alignment.End, padding(0px, 0px, 21.5px, 0px), child_gap=1.5px, names, months))
end

describe(c::Calendar) = begin
  step!(c)
  settings, add, strip = c.children
  Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), background(PAGE),
    # The card's pale edge is 1px of the room inside it
    raised(radius(34px), (width(CARD),), (padding(EDGE - 1px),), lift=2.4, dome=125px, rim=0.45,
      Column(width(grow=GrowType.Grow), Alignment.Start,
        Row(width(grow=GrowType.Grow), switch(c), Box(width(grow=GrowType.Grow)), describe!(settings)),
        heading(c),
        tray(c),
        Box(height(17px)),
        Row(width(grow=GrowType.Grow), child_gap=10px, describe!(strip), describe!(add)))))
end

"A calendar with its buttons"
calendar(; kw...) = begin
  c = Calendar(; kw...)
  c.from, c.weeks_were, c.before, c.opened = place(c.day), Float64(weeks(c.day)), c.day, c.month ? 1.0 : 0.0
  add_child!(c, RoundButton(face=() -> describe!(Icon("sliders", color=TEXT, size=10.5px))))
  add_child!(c, RoundButton(face=() -> plus(11px, ORANGE), size=45px, act=() -> add_event!(c)))
  add_child!(c, EventStrip(calendar=c))
  c
end

if abspath(PROGRAM_FILE) == @__FILE__
  onkey(w::Window, ::KeyPress{Keys.escape}) = close(w)
  app = calendar()
  window = Window(app, title="Calendar", size=(540px, 675px))
  focus(app)
  display(window)
end
