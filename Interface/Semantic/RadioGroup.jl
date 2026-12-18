@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl/skia" rounded_rectangle
@use "github.com/jkroso/MiniFB.jl" Keys KeyPress onkey int
@use "github.com/jkroso/Font.jl" ["units" px]
@use "../Geometric"...
@use "../Specific"... text_width
@use "../abstract" SemanticUI WrapMode describe describe! add_child! theme scale handled integrate inputs sized carry! step_animation ease
@use "../draw" draw cursor ishovered redraw_in!
@use "./Slider" KNOB
@use Colors: @colorant_str, RGBA, red, green, blue

# These are the sizes when the theme's text has its usual size. A RadioGroup can be given
# others, like `RadioGroup(labels=l, choice_h=34px, choice_x=20px)`.
const CHOICE_H = 26px   # how high each choice is
const CHOICE_X = 14px   # inside a choice, on each side of its label
const BAR_PAD = 2px     # between the line round the bar and the choices, and between two choices
const CORNER = 6px      # how round a choice's corners are. The bar's corners are rounder by the
                        # gap round the choices, so that the two curves follow each other.
const EDGE = 1px        # how thick the line round the bar is
const FACE = "Light"    # the weight of a label
const PICKED_FACE = ""  # the weight of the picked choice's label, a step heavier: the font's usual weight

@def mutable struct RadioGroup <: SemanticUI
  selected::Int = 1
  labels::Vector{String} = String[]
  # Called after a click picks a choice. `group.selected` is the new choice.
  onchange::Function = group -> nothing
  choice_h::Any = CHOICE_H
  choice_x::Any = CHOICE_X
  bar_pad::Any = BAR_PAD
  corner::Any = CORNER
  # The choice that was picked before the last click, so that the raised choice can slide
  # from there, how far it has slid, from 0 to 1, and when it last moved
  was::Int = 0
  slid::Float64 = 1.0
  stepped::Float64 = 0.0
end

@def mutable struct RadioItem <: SemanticUI
  group::RadioGroup
  index::Int
  wide::Any = nothing   # how wide its part of the bar is
end

cursor(::RadioItem) = :hand

onkey(item::RadioItem, ::KeyPress{Keys.mouse_left}) = begin
  g = item.group
  g.selected == item.index && return handled
  g.was, g.slid, g.stepped = g.selected, 0.0, time()
  g.selected = item.index
  g.onchange(g)
  handled
end

# A RadioGroup is a bar of choices side by side, like a Mac's segmented control. A thin line
# goes round the bar, and the page shows through behind the choices. The one that's picked
# is raised: it has the background that components put text on, and a soft shadow. On a dark
# page the raised part is light, as a slider's knob is, and its label is dark. When a click
# picks another choice, the raised part slides across to it.
const LIFT = RGBA(0.16, 0.1, 0.03, 0.3)   # the colour of the shadow under the picked choice
const DARK_LIFT = RGBA(0, 0, 0, 0.6)      # the shadow on a dark page, where a light one wouldn't show
const SLIDE = 0.24      # seconds the raised part takes to slide to a new choice

"Whether the theme's components are on a dark page"
isdark(t) = (red(t.surface) + green(t.surface) + blue(t.surface)) / 3 < 0.5

"The shadow under the picked choice, for a page with the theme's colours"
lift(t) = isdark(t) ? DARK_LIFT : LIFT

"The colour of the raised part under the picked choice"
thumb(t) = isdark(t) ? KNOB : t.surface

"The colour of the picked choice's label, which is on the raised part"
thumb_text(t) = isdark(t) ? t.surface : t.text

describe(item::RadioItem) = begin
  t = theme(item)
  k = scale(t)
  g = item.group
  picked = item.index == g.selected
  Box(width(preferred=item.wide, grow=GrowType.None), height(g.choice_h * k), Alignment.Center, radius(g.corner * k),
      (picked || !ishovered(item) ? () : (background(t.hover),))...,
    # The label is in a box of its own, so it stays in the middle and doesn't grow into the spare room
    Box(Text(g.labels[item.index], size=sized(13pt, t), subfamily=picked ? PICKED_FACE : FACE,
             color=picked ? thumb_text(t) : t.dim, wrap=WrapMode.none)))
end

describe(rg::RadioGroup) = begin
  t = theme(rg)
  k = scale(t)
  n = length(rg.labels)
  h, pad = rg.choice_h * k, rg.bar_pad * k
  # Each choice is as wide as its label is when it's picked, so no choice moves when the pick does
  widths = [text_width(Text(l, size=sized(13pt, t), subfamily=PICKED_FACE), l) + 2rg.choice_x * k for l in rg.labels]
  lefts = [sum(widths[1:i-1], init=0px) + (i - 1) * pad for i in 1:n]
  items = [describe!(RadioItem(group=rg, index=i, wide=widths[i])) for i in 1:n]
  bar = Row(height(h), child_gap=pad)
  for it in items
    add_child!(bar, it)
  end
  # A box counts its border as part of the space inside it, as it does its padding
  frame = (height(h + 2pad + 2EDGE * k), Alignment.Start, padding(pad), radius((rg.corner + rg.bar_pad) * k),
           border(EDGE * k, :solid, t.line))
  n == 0 && return Stack(frame..., bar)
  to = clamp(rg.selected, 1, n)
  from = rg.was in 1:n ? rg.was : to
  # Where the raised part is on its way from the last choice to this one. Each frame moves it on.
  if rg.slid < 1
    rg.slid, rg.stepped = step_animation(rg.slid, rg.stepped, SLIDE)
    redraw_in!(rg, 1/60)
  end
  d = ease(rg.slid)
  x = lefts[from] + (lefts[to] - lefts[from]) * d
  w = widths[from] + (widths[to] - widths[from]) * d
  Stack(frame...,
    Box(width(preferred=w, grow=GrowType.None), height(h), offset_x=x, radius(rg.corner * k),
        background(thumb(t)), shadow(0px, 1px * k, 3px * k, lift(t))),
    bar)
end

"The label of the choice that's picked, or `nothing` when there are no choices"
integrate(rg::RadioGroup) = isempty(rg.labels) ? nothing : rg.labels[clamp(rg.selected, 1, length(rg.labels))]

# What `describe` reads, so that it only runs again when one of these changes
inputs(rg::RadioGroup) = (rg.labels, rg.selected, rg.slid, rg.choice_h, rg.choice_x, rg.bar_pad, rg.corner)

# A group made again in place of this one, as when the code that made it runs again, slides on from where it was
carry!(new::RadioGroup, old::RadioGroup) = begin
  new.was, new.slid, new.stepped = old.was, old.slid, old.stepped
  new
end
inputs(item::RadioItem) = (item.index, item.group.selected, item.group.labels, item.wide, item.group.choice_h, item.group.corner)

export RadioGroup
