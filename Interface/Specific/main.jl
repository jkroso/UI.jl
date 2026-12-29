@use "github.com/jkroso/Prospects.jl" @def @property @field_str Field ["Enum" @Enum]
@use "github.com/jkroso/Font.jl" ["units" Length px absolute]
@use "../Geometric"... Width Height Dimension state!
@use "../abstract" describe ConcreteUI SemanticUI WrapMode laid laid! epoch
@use "../fonts" skia_font weight_name
@use "../image" image_aspect
@use GeometryBasics: Vec2, Vec
@use Colors...
@use "github.com/jkroso/MiniFB.jl"...
@use "github.com/jkroso/MiniFB.jl/skia" font_metrics measure_width SkiaFont
@use Skia

@Enum Axis x y

@def mutable struct ConcreteRect <: ConcreteUI
  top::px=0px
  left::px=0px
  height::px=0px
  width::px=0px
  # How narrow it can get before its content would overflow
  min_width::px=0px
  # Space inside it that its children can't use: its padding, its border and the gaps between its children.
  # It's worked out once, when the rectangle is made, because every pass of the layout asks for it.
  extra_x::px=0px
  extra_y::px=0px
  children::Vector{ConcreteUI}=ConcreteUI[]
  # Its geometry's `width`, `height` and offsets. Every pass of the layout asks each child for them.
  # Julia can't know the type of `from`, so asking that instead made a new object for each answer.
  wide::Width=Width()
  high::Height=Height()
  offset_x::px=0px
  offset_y::px=0px
  # What the layout gave it and what it came to at each step. A rectangle whose geometry hasn't
  # changed is used again on the next frame, and these say whether what's in it is still right.
  init_x::px=0px            # the room its parent had for it when it was made, across and down
  init_y::px=0px
  rooted::Bool=false        # it's the root of a layout, which starts out as big as the window
  natural_width::px=0px     # its width and height before its siblings were taken into account
  initial_height::px=0px
  fit_width::px=0px         # the width its parent settled on
  fit_height::px=0px        # its height once its content was measured at that width
  final_height::px=0px      # the height its parent settled on
  epoch::Int=0
  reused::Bool=false        # it's from the last layout, and this layout hasn't yet had to redo it
  placed::Bool=false        # what's in it is in place for where it is now
  # What's known about all that's in it, itself included. `build!` works these out, so that a frame
  # doesn't have to look through the whole tree for them. A rectangle made by hand says it doesn't know.
  level::Bool=false         # nothing is `above` the rest
  still::Bool=false         # there's no Scroll, so nothing moves unless the layout changes
  elements::Int=0           # how many rectangles and texts there are, or 0 for one that doesn't know
  spill::NTuple{4,px}=(0px, 0px, 0px, 0px)   # see `paint_reach`. It's only known once `placed` is true.
end

@property ConcreteUI.firstchild = self.children[1]
@property ConcreteUI.children = getfield(self, :children)
@property ConcreteRect.origin = Vec2{px}(self.left, self.top)
@property ConcreteRect.size = Vec2{px}(self.width, self.height)
@property ConcreteRect.background_color = self.from.background.color
@property ConcreteRect.corners = begin
  tl = self.origin
  tr = Vec2{px}(tl[1]+self.width, tl[2])
  br = Vec2{px}(tl[1]+self.width, tl[2]+self.height)
  bl = Vec2{px}(tl[1], tl[2]+self.height)
  (tl, tr, br, bl)
end

const polarity = Vec{4,Vec2{Int}}(Vec2(1, 1), Vec2(-1, 1), Vec2(-1, -1), Vec2(1, -1))

@property ConcreteRect.centers = Vec{4,Vec2{px}}((c+r*p for (c,r,p) in zip(self.corners, self.radii, polarity))...)

@property ConcreteRect.border_colors = begin
  b = self.from.border
  (b.top.color, b.right.color, b.bottom.color, b.left.color)
end

@property ConcreteRect.border_widths = begin
  b = self.from.border
  Vec{4,px}(b.top.width, b.right.width, b.bottom.width, b.left.width)
end

@property ConcreteRect.radii = begin
  r = self.from.radius
  Vec{4,px}(r.tl, r.tr, r.br, r.bl)
end

@def mutable struct ConcreteText <: ConcreteUI
  width::px=0px
  height::px=0px
  top::px=0px
  left::px=0px
  lines::Vector{SubString{String}}=Vector[]
  words::Vector{SubString{String}}=Vector[]
  # How wide each word is, measured with the Skia font that draws it
  widths::Vector{px}=px[]
  # How wide the widest part is that can't be broken over two lines. It's drawn whole, even in less room than that.
  unbroken::px=-1px  # unknown on a hand-built rectangle
end

@property ConcreteText.size = Vec2{px}(self.width, self.height)

# These print as what they are and where, not as every field of every rectangle around them
Base.show(io::IO, ui::ConcreteRect) =
  print(io, "ConcreteRect of ", ui.from === nothing ? "nothing" : nameof(typeof(ui.from)), ", ", ui.width, " × ", ui.height, " at (", ui.left, ", ", ui.top, ")")
Base.show(io::IO, ui::ConcreteText) =
  print(io, "ConcreteText of ", repr(ui.from.content), ", ", ui.width, " × ", ui.height, " at (", ui.left, ", ", ui.top, ")")

"""
Layout runs in the same order as Clay's:

1. `initialize` builds the concrete tree. Children report their natural widths
   upward, so fit-content containers know how wide their content is. A semantic
   node whose geometry is as it was at the last layout gets its rectangle from
   that layout back. Each later step leaves what's in the rectangle alone if
   it's given the size it was given then, and lays it out afresh if not.
2. `fit_widths!` works down the tree. Each container gives spare width to
   children that grow, takes it from children that can shrink, and resolves
   percentage widths.
3. `fit_heights!` works up the tree. Text wraps to its final width, images
   take their height from their aspect ratio, and fit-content containers
   measure the height of what they now contain.
4. `grow_heights!` works down the tree and shares out spare height.
5. `position!` places each child, using `align` and `justify`.
"""
function describe(ui::Container, (w, h))
  toplevel = ConcreteRect(width=w, height=h)
  cui = initialize(ui, toplevel)
  push!(toplevel.children, cui)
  fit_widths!(ui, cui)
  fit_heights!(ui, cui)
  isgrowable(ui, Axis.y) && (cui.height = clamp(h, minsize(cui, field"height"), maxsize(cui, field"height")))
  grow_heights!(ui, cui)
  # A rectangle that's used again may have been moved since the last layout, as a popup's is
  cui.left = cui.top = 0px
  position!(ui, cui)
  cui
end

field(d::Axis) = d == Axis.x ? field"width" : field"height"
field(ui, d::Axis) = field(d)
dimension(ui::Container, d::Axis) = getproperty(ui, field(d))

"The axes along which a container lays its children end to end"
main_axes(::Row) = (Axis.x,)
main_axes(::Column) = (Axis.y,)
main_axes(::Union{Box,Wedge}) = (Axis.x, Axis.y)
main_axes(::Container) = ()

"Space inside a container that its children can't use along one axis"
extra(cui::ConcreteRect, axis::Axis) = axis == Axis.x ? cui.extra_x : cui.extra_y
extra(::ConcreteText, ::Axis) = 0px

# A length is nearly always in px already, and then there's nothing to convert
inpx(x::px) = x
inpx(x) = convert(px, x)

"Start a container's `extra` with its padding and border"
function measure_extra!(rect::ConcreteRect, ui::Container)
  (;padding, border) = ui
  rect.extra_x = padding.left + padding.right + border.left.width + border.right.width
  rect.extra_y = padding.top + padding.bottom + border.top.width + border.bottom.width
  rect
end

"Add the gaps between a container's children to its `extra`, along its layout direction. Each gap includes any border drawn in it."
function measure_gaps!(rect::ConcreteRect, ui::Container)
  length(rect.children) > 1 || return rect
  gaps = (ui.child_gap + ui.border.between.width) * (length(rect.children) - 1)
  axes = main_axes(ui)
  Axis.x in axes && (rect.extra_x += gaps)
  Axis.y in axes && (rect.extra_y += gaps)
  rect
end

"Space a container has for its children along one axis"
inner(cui::ConcreteRect, axis::Axis) = axis == Axis.x ? cui.width - cui.extra_x : cui.height - cui.extra_y

extra_width(ui::ConcreteUI) = extra(ui, Axis.x)
extra_height(ui::ConcreteUI) = extra(ui, Axis.y)
"compute the width inside an element available for it's children to occupy"
internalwidth(ui::ConcreteUI) = inner(ui, Axis.x)
internalheight(::Nothing) = 0px
internalheight(ui::ConcreteUI) = inner(ui, Axis.y)

"True when a dimension doesn't depend on the parent: it measures its content"
fits_content(d::Dimension) = d.preferred == 0px && d.percent == 0 && d.grow != GrowType.Grow
"True when a dimension starts at its content size and then takes spare space"
grows_from_content(d::Dimension) = d.preferred == 0px && d.percent == 0 && d.grow == GrowType.Grow

"The first guess at an element's size, before its siblings are taken into account. `room` is the space its parent has for it."
initial_size(d::Dimension, room::px) = begin
  size = if d.preferred != 0px
    d.preferred
  elseif d.percent > 0
    room * d.percent
  else
    room
  end
  clamp(size, d.min, d.max)
end

"The initial pass creates the new tree and sets the width of all nodes to their natural value"
function initialize(ui::Container, parent::ConcreteRect)
  x, y, rooted = inner(parent, Axis.x), inner(parent, Axis.y), parent.from === nothing
  rect = kept(ui, x, y, rooted)
  if rect !== nothing
    # Nothing in this geometry has changed, so start from the rectangle the last layout made for it
    setfield!(rect, :parent, parent)
    rect.width, rect.height, rect.reused = rect.natural_width, rect.initial_height, true
    return rect
  end
  rect = build!(ConcreteRect(from=ui, parent=parent), ui, x, y, rooted)
  source = ui.from
  source isa SemanticUI && laid!(source, rect)
  rect
end

"The rectangle the last layout made for `ui`, if `ui` hasn't changed since and its parent has the same room for it"
kept(ui::Container, x::px, y::px, rooted::Bool) = begin
  source = ui.from
  source isa SemanticUI || return nothing
  rect = laid(source)
  rect isa ConcreteRect && rect.from === ui && rect.epoch == epoch[] && rect.init_x == x && rect.init_y == y &&
    rect.rooted == rooted ? rect : nothing
end

"""
Give `rect` its natural size and make the rectangles in it. `x` and `y` are the
room its parent has for it. A layout does this to a new rectangle, and again to
one from the last layout that turns out to be given another size than it was.
"""
function build!(rect::ConcreteRect, ui::Container, x::px, y::px, rooted::Bool)
  rect.init_x, rect.init_y, rect.rooted, rect.epoch, rect.reused, rect.placed = x, y, rooted, epoch[], false, false
  rect.wide, rect.high, rect.offset_x, rect.offset_y = ui.width, ui.height, ui.offset_x, ui.offset_y
  rect.width = initial_size(ui.width, x)
  rect.height = initial_size(ui.height, y)
  # Children take their first size from the room inside it, before the gaps between them are known
  measure_extra!(rect, ui)
  rect.children = ConcreteUI[initialize(child, rect) for child in ui.children]
  measure_gaps!(rect, ui)
  survey!(rect, ui)
  # Like Clay, growing elements start at their content size and grow from
  # there. The root is the exception: it starts out as big as the window.
  if fits_content(ui.width) || (grows_from_content(ui.width) && !rooted)
    content = content_width(ui, rect)
    if content !== nothing
      rect.width = clamp(content, ui.width.min, ui.width.max)
    elseif !fits_content(ui.width)
      rect.width = clamp(0px, ui.width.min, ui.width.max)
    end
  end
  # Something that never shrinks is as narrow as it can get already
  rect.min_width = ui.width.grow == GrowType.None ? rect.width :
                   max(ui.width.min, content_min_width(ui, rect))
  rect.natural_width, rect.initial_height = rect.width, rect.height
  rect
end

"Work out what `rect` knows about all that's in it, from what its children know"
function survey!(rect::ConcreteRect, ui::Container)
  level, still, elements = !ui.above, !(ui isa Scroll), 1
  for child in rect.children
    if child isa ConcreteRect
      level &= child.level
      still &= child.still
      elements += child.elements
    else
      elements += 1
    end
  end
  rect.level, rect.still, rect.elements = level, still, elements
  rect
end

# Type-stable accessors over `Vector{ConcreteUI}` (ConcreteRect or ConcreteText) so layout loops never box `px`
@inline child_width(c::ConcreteUI) = c isa ConcreteRect ? c.width : (c::ConcreteText).width
@inline child_height(c::ConcreteUI) = c isa ConcreteRect ? c.height : (c::ConcreteText).height
@inline child_size(c::ConcreteUI, ::Field{:width}) = child_width(c)
@inline child_size(c::ConcreteUI, ::Field{:height}) = child_height(c)
@inline set_child_size!(c::ConcreteUI, ::Field{:width}, v::px) = (c isa ConcreteRect ? (c.width = v) : ((c::ConcreteText).width = v))
@inline set_child_size!(c::ConcreteUI, ::Field{:height}, v::px) = (c isa ConcreteRect ? (c.height = v) : ((c::ConcreteText).height = v))

function sum_widths(cs::Vector{ConcreteUI})
  s = 0px
  for c in cs; s += child_width(c); end
  s
end
function sum_heights(cs::Vector{ConcreteUI})
  s = 0px
  for c in cs; s += child_height(c); end
  s
end
function max_widths(cs::Vector{ConcreteUI})
  m = 0px
  for c in cs; w = child_width(c); w > m && (m = w); end
  m
end
function max_heights(cs::Vector{ConcreteUI})
  m = 0px
  for c in cs; h = child_height(c); h > m && (m = h); end
  m
end
function sum_min_widths(cs::Vector{ConcreteUI})
  s = 0px
  for c in cs; s += child_min(c, field"width"); end
  s
end
function max_min_widths(cs::Vector{ConcreteUI})
  m = 0px
  for c in cs; w = child_min(c, field"width"); w > m && (m = w); end
  m
end

"How narrow a container's content can get without overflowing"
content_min_width(ui::Container, rect) = clips(ui) ? extra(rect, Axis.x) : _content_min_width(ui, rect)
"True when a container hides content that doesn't fit, so it can be narrower than it"
clips(ui::Container) = ui.clip || ui.clip_x || ui isa Scroll
_content_min_width(::Row, rect) = sum_min_widths(rect.children) + rect.extra_x
_content_min_width(::Union{Box,Wedge,Stack,Column,Scroll}, rect) = max_min_widths(rect.children) + rect.extra_x
_content_min_width(::Container, rect) = 0px

"How wide a container's content is, or `nothing` if the content doesn't say"
content_width(::Row, rect) = sum_widths(rect.children) + rect.extra_x
content_width(::Union{Box,Wedge,Stack,Column,Scroll}, rect) = max_widths(rect.children) + rect.extra_x
content_width(::Container, rect) = nothing
content_width(img::Image, rect) = begin
  img.height.preferred == 0px && return nothing
  img.height.preferred * aspect(img)
end

"How tall a container's content is"
content_height(::Column, rect) = sum_heights(rect.children) + rect.extra_y
content_height(::Container, rect) = max_heights(rect.children) + rect.extra_y
content_height(img::Image, rect) = rect.width / aspect(img)

aspect(img::Image) = img.aspect > 0 ? img.aspect : isempty(img.src) ? 1.0 : image_aspect(img.src)

"The rule for a rectangle's size along one axis"
@inline rule(c::ConcreteRect, ::Field{:width}) = c.wide
@inline rule(c::ConcreteRect, ::Field{:height}) = c.high

# What `isgrowable`, `isshrinkable`, `minsize` and `maxsize` say of a child, for loops over children
@inline child_grows(c::ConcreteUI, f::Field) = c isa ConcreteRect ? isgrowable(c, f) : isgrowable(c::ConcreteText, f)
@inline child_shrinks(c::ConcreteUI, f::Field) = c isa ConcreteRect ? isshrinkable(c, f) : isshrinkable(c::ConcreteText, f)
@inline child_min(c::ConcreteUI, f::Field) = c isa ConcreteRect ? minsize(c, f) : minsize(c::ConcreteText, f)
@inline child_max(c::ConcreteUI, f::Field) = c isa ConcreteRect ? maxsize(c, f) : maxsize(c::ConcreteText, f)

isgrowable(ui, d::Axis) = isgrowable(ui, field(ui, d))
isgrowable(ui::ConcreteRect, f::Field) = rule(ui, f).grow == GrowType.Grow
isgrowable(ui::Container, f::Field) = getproperty(ui, f).grow == GrowType.Grow
isgrowable(ui::Union{ConcreteText,Text}, f::Field) = true
# Text is exactly as tall as the lines it wraps into
isgrowable(ui::Union{ConcreteText,Text}, ::Field{:height}) = false
isshrinkable(ui, d::Axis) = isshrinkable(ui, field(ui, d))
isshrinkable(ui::ConcreteRect, f::Field) = shrinks(rule(ui, f))
isshrinkable(ui::Container, f::Field) = shrinks(getproperty(ui, f))
shrinks(d::Dimension) = d.grow != GrowType.None && d.percent == 0
isshrinkable(ui::Union{ConcreteText,Text}, ::Field{:width}) = true
# Wrapped text can't get any shorter than the lines it was wrapped into
isshrinkable(ui::Union{ConcreteText,Text}, ::Field{:height}) = false

# Leftover space smaller than this counts as none. Without it, repeatedly
# sharing a tiny floating point remainder can loop forever.
const slack = 0.01px

"Distribute the excess width accross all elements that can accept it"
grow!(ui::ConcreteRect, direction::Axis) = direction == Axis.x ? grow_axis!(ui, field"width") : grow_axis!(ui, field"height")

function grow_axis!(ui::ConcreteRect, prop::Field)
  remainder = remaining_size(ui, prop)
  remainder > slack || return remainder
  distribute!(ui.children, prop, remainder, Val(true))
end

shrink!(ui::ConcreteRect, remainder::Length, direction::Axis) =
  direction == Axis.x ? shrink_axis!(ui, inpx(remainder), field"width") : shrink_axis!(ui, inpx(remainder), field"height")

function shrink_axis!(ui::ConcreteRect, remainder::px, prop::Field)
  remainder < -slack || return remainder
  distribute!(ui.children, prop, remainder, Val(false))
end

# Grow the smallest children or shrink the largest until they meet the next size or hit a limit.
function distribute!(children::Vector{ConcreteUI}, prop::Field, remainder::px, ::Val{grow}) where grow
  eligible(c) = grow ? child_grows(c, prop) : child_shrinks(c, prop)
  limit(c) = grow ? child_max(c, prop) : child_min(c, prop)
  reached(size, bound) = grow ? size >= bound : size <= bound

  n = 0
  for c in children
    eligible(c) && (n += 1)
  end
  n == 0 && return remainder
  if n == 1
    for c in children
      eligible(c) || continue
      size, bound = child_size(c, prop) + remainder, limit(c)
      capped = reached(size, bound)
      set_child_size!(c, prop, capped ? bound : size)
      return capped ? size - bound : 0px
    end
  end
  active = sizehint!(ConcreteUI[], n)
  for c in children
    eligible(c) && push!(active, c)
  end
  sort!(active, by=c -> child_size(c, prop), rev=!grow)
  while !isempty(active) && (grow ? remainder > slack : remainder < -slack)
    first_size = child_size(active[1], prop)
    count = 1
    while count < length(active) && child_size(active[count + 1], prop) == first_size
      count += 1
    end
    delta = remainder / count
    if count < length(active)
      next_size = child_size(active[count + 1], prop)
      if next_size != 0px
        gap = next_size - first_size
        delta = grow ? min(delta, gap) : max(delta, gap)
      end
    end
    # Compact the tied prefix in place. The rest is still sorted and only moves once.
    kept = 0
    for i in 1:count
      c = active[i]
      size = child_size(c, prop) + delta
      remainder -= delta
      bound = limit(c)
      if reached(size, bound)
        set_child_size!(c, prop, bound)
        remainder += size - bound
      else
        set_child_size!(c, prop, size)
        kept += 1
        kept == i || (active[kept] = c)
      end
    end
    kept < count && deleteat!(active, kept+1:count)
  end
  remainder
end

remaining_size(ui::ConcreteRect, ::Field{:height}) = (ui.height - ui.extra_y) - sum_heights(ui.children)
remaining_size(ui::ConcreteRect, ::Field{:width}) = (ui.width - ui.extra_x) - sum_widths(ui.children)

"Size children that ask for a percentage of this container"
resolve_percent!(cui::ConcreteRect, axis::Axis) =
  axis == Axis.x ? resolve_percent_axis!(cui, field"width") : resolve_percent_axis!(cui, field"height")

function resolve_percent_axis!(cui::ConcreteRect, prop::Field)
  available = prop === field"width" ? cui.width - cui.extra_x : cui.height - cui.extra_y
  for child in cui.children
    child isa ConcreteRect || continue
    d = rule(child, prop)
    d.percent > 0 || continue
    set_child_size!(child, prop, clamp(available * d.percent, d.min, d.max))
  end
end

"""
Size children across the layout direction. Children that grow fill the space,
and children sized by their content are clamped to it, which is what makes long
text wrap inside a narrow Column. Children with a fixed size keep it.
"""
cross_fit!(cui::ConcreteRect, axis::Axis) =
  axis == Axis.x ? cross_fit_axis!(cui, field"width") : cross_fit_axis!(cui, field"height")

function cross_fit_axis!(cui::ConcreteRect, prop::Field)
  available = prop === field"width" ? cui.width - cui.extra_x : cui.height - cui.extra_y
  for child in cui.children
    if child_grows(child, prop)
      set_child_size!(child, prop, clamp(available, child_min(child, prop), child_max(child, prop)))
    elseif prop === field"width" && child isa ConcreteRect && fits_content(child.wide) && child.width > available
      set_child_size!(child, prop, max(available, child_min(child, prop)))
    end
  end
end

"Settle the width of every child, working down from the root"
fit_widths!(::Text, ::ConcreteText) = nothing
function fit_widths!(ui::Container, cui::ConcreteRect)
  if cui.reused
    # It's as wide as it was at the last layout, so everything in it is too
    cui.width == cui.fit_width && return
    width = cui.width
    build!(cui, ui, cui.init_x, cui.init_y, cui.rooted)
    cui.width = width
  end
  cui.fit_width = cui.width
  resolve_percent!(cui, Axis.x)
  if Axis.x in main_axes(ui) || ui isa Scroll
    shrink!(cui, grow!(cui, Axis.x), Axis.x)
  else
    cross_fit!(cui, Axis.x)
  end
  for child in cui.children
    fit_widths!(child.from, child)
  end
end

"Measure every element's height now its width is known, working up from the leaves"
function fit_heights!(ui::Container, cui::ConcreteRect)
  # Used again at the same width, it's as tall as its content made it last time
  cui.reused && return (cui.height = cui.fit_height; nothing)
  for child in cui.children
    fit_heights!(child.from, child)
  end
  d = ui.height
  if d.preferred != 0px
    cui.height = clamp(d.preferred, d.min, d.max)
  elseif d.percent == 0
    cui.height = clamp(content_height(ui, cui), d.min, d.max)
  end
  cui.fit_height = cui.height
  nothing
end

# The width of the text element should already of been allocated so here we just wrap the text
# and set the height accordingly
function fit_heights!(from::Text, ui::ConcreteText)
  ui.lines = wraplines(from, ui)
  # Height tracks visible glyph bounds, NOT the font's full line box.
  # A single line is exactly cap_height tall — placing the baseline at the box
  # bottom — so wrapping a Text in a centred Box visually centres the cap area
  # of digits and capitals. Descenders (g, y, p) extend below the box; for
  # multi-line text we add full lineheight per extra line so descenders of one
  # line never collide with caps of the next.
  # We use Skia's actual `capHeight` (varies by font, ~0.72–0.79 × em) instead
  # of Font.jl's 0.72 approximation so the reserved height matches what the
  # renderer will actually draw — otherwise glyphs appear high in their box.
  if length(ui.lines) > 1
    caph = skia_cap_height(from)
    leading = absolute(from.lineheight, from.size)
    ui.height = caph + convert(px, (length(ui.lines) - 1) * leading)
  end
  nothing
end

wraplines(from::Text, ui::ConcreteText) = begin
  if from.wrap == WrapMode.newlines
    isempty(ui.lines) ? split(from.content, '\n') : ui.lines
  elseif from.wrap == WrapMode.none || isempty(ui.words)
    SubString{String}[SubString(from.content)]
  else
    wraptext(from.content, ui.width, ui.words, ui.widths, text_width(from, " "))
  end
end

"Share out spare height, working down from the root"
grow_heights!(::Text, ::ConcreteText) = nothing
function grow_heights!(ui::Container, cui::ConcreteRect)
  if cui.reused
    # It's as tall as it was at the last layout, so everything in it is too
    cui.height == cui.final_height && return
    cui.reused = false
    width, height = cui.width, cui.height
    build!(cui, ui, cui.init_x, cui.init_y, cui.rooted)
    cui.width = width
    fit_widths!(ui, cui)
    fit_heights!(ui, cui)
    cui.height = height
  end
  cui.final_height = cui.height
  resolve_percent!(cui, Axis.y)
  if Axis.y in main_axes(ui)
    shrink!(cui, grow!(cui, Axis.y), Axis.y)
  elseif ui isa Scroll
    # Content scrolls rather than shrinks. Content that grows still fills
    # the viewport when it's shorter than it.
    for child in cui.children
      child_grows(child, field"height") && (child.height = max(child.height, inner(cui, Axis.y)))
    end
  else
    cross_fit!(cui, Axis.y)
  end
  for child in cui.children
    grow_heights!(child.from, child)
  end
end

minsize(ui::Container, prop::Field) = getproperty(ui, prop).min
minsize(ui::ConcreteRect, ::Field{:width}) = ui.min_width
minsize(ui::ConcreteRect, ::Field{:height}) = ui.high.min
function minsize(ui::ConcreteText, ::Field{:width})
  # Whitespace alone can shrink away. Otherwise initialize already measured the widest part.
  words = ui.from.wrap == WrapMode.words
  words && isempty(ui.widths) && return 0px
  ui.unbroken >= 0px && return ui.unbroken
  words ? maximum(ui.widths) : natural_width(ui.from)
end
minsize(ui::ConcreteText, ::Field{:height}) = ui.height

maxsize(ui::Container, prop::Field) = max(getproperty(ui, prop).preferred, getproperty(ui, prop).max)
maxsize(ui::ConcreteText, ::Field{:height}) = ui.height
maxsize(ui::ConcreteText, ::Field{:width}) = px(Inf)
maxsize(ui::ConcreteRect, prop::Field) = (d = rule(ui, prop); max(d.preferred, d.max))

function best(growable; by=field"width", comp=(>))
  first = growable[1]
  smallest_val = getproperty(first, by)
  group = eltype(growable)[first]
  for next in @view(growable[2:end])
    next_val = getproperty(next, by)
    comp(next_val, smallest_val) && return group, next_val
    push!(group, next)
  end
  group, 0px
end

"""
How wide `s` is when drawn in `t`'s font. Layout measures with the same Skia
font that draws the text, so the two always agree. Measuring the font file
directly can't, for fonts like the macOS system font that the system adjusts
for each size.
"""
text_width(t::Text, s::AbstractString) = text_width(font(t), s)
text_width(f::SkiaFont, s::Union{String,SubString{String}}) = px(measure_width(f, s))
text_width(f::SkiaFont, s::AbstractString) = text_width(f, String(s))

"The Skia font that measures and draws `t`"
font(t::Text) = skia_font(t.family, t.size, style(t))

"The name of the style `t` is drawn in: its `subfamily`, or without one the name of its `weight`, like \"Bold\" for 700"
style(t::Text) = !isempty(t.subfamily) || t.weight == 400 ? t.subfamily : weight_name(t.weight)

const EMPTY_WORDS = SubString{String}[]
const EMPTY_WIDTHS = px[]

function initialize(ui::Text, parent)
  f = font(ui)
  if ui.wrap == WrapMode.words
    words = split(ui.content)
    widths = px[text_width(f, w) for w in words]
    # Text that wraps at words is as wide as `wraptext` counts it: a word and a
    # space at a time. The whole line measured at once can be narrower, because
    # of kerning, and then text in a box made to fit it would wrap its last word.
    natural = !isempty(words) ? words_width(widths, text_width(f, " ")) : text_width(f, ui.content)
    return ConcreteText(from=ui,
                        width=natural,
                        height=cap_height(f),  # natural height = visible glyph height (single line)
                        words=words,
                        widths=widths,
                        unbroken=isempty(widths) ? natural : maximum(widths),
                        parent=parent)
  end
  # Newline breaks don't depend on layout width. Keep the lines we measure for fit_heights!.
  lines = ui.wrap == WrapMode.newlines ? split(ui.content, '\n') : EMPTY_WORDS
  natural = isempty(lines) ? text_width(f, ui.content) : maximum(line -> text_width(f, line), lines, init=0px)
  ConcreteText(from=ui,
               lines=lines,
               width=natural,
               height=cap_height(f),
               words=EMPTY_WORDS,
               widths=EMPTY_WIDTHS,
               unbroken=natural,
               parent=parent)
end

"How wide words are on one line with a space between each, added up the way `wraptext` adds them"
words_width(widths, space_width) = begin
  w = widths[1]
  for width in @view widths[2:end]
    w += space_width + width
  end
  w
end

natural_width(ui::Text) =
  ui.wrap == WrapMode.newlines ?
    maximum(line -> text_width(ui, line), split(ui.content, '\n'), init=0px) :
    text_width(ui, ui.content)

"Skia's own height of a capital letter in a font, in px. It's looked up once for each font."
const cap_heights = IdDict{SkiaFont,px}()
__init__() = empty!(cap_heights)
cap_height(f::SkiaFont) = get!(() -> px(font_metrics(f).capHeight), cap_heights, f)::px
skia_cap_height(t::Text) = cap_height(font(t))

"Break `s` into lines no wider than `limit`, given the width of each of its words"
function wraptext(s::String, limit::px, words, widths, space_width::px)
  isempty(words) && return SubString{String}[SubString(s)]
  lines = SubString{String}[]
  pairs = zip(widths, words)
  w, lastword = first(pairs)
  offset = 1
  for (width, word) in Iterators.drop(pairs, 1)
    w += space_width + width
    if w > limit
      push!(lines, @view s[offset:prevind(s, word.offset)])
      lastword = word
      offset = nextind(s, word.offset)
      w = width
    else
      lastword = word
    end
  end
  offset > lastindex(s) && return lines
  push!(lines, @view s[offset:end])
end

"""
Put `child` where its parent has room for it, then what's in it. Its own
`offset_x` and `offset_y`, which animations use, move it and all that's in it
from there, without moving its siblings.

A child from the last layout that's already there has everything in it in place
too, so there's nothing to do. A Scroll in it may have scrolled since, though.
"""
@inline settle!(child::ConcreteUI, left::px, top::px) = child isa ConcreteRect ? settle_rect!(child, left, top) : settle_text!(child::ConcreteText, left, top)
settle_text!(child::ConcreteText, left::px, top::px) = (child.left = left; child.top = top; nothing)
function settle_rect!(child::ConcreteRect, left::px, top::px)
  left += child.offset_x
  top += child.offset_y
  child.placed && child.still && child.left == left && child.top == top && return nothing
  child.left, child.top = left, top
  arrange!(child.from, child)
end
# Julia looks up a method for the kind of container once, for all that's done here
arrange!(from::Container, rect::ConcreteRect) = begin
  position!(from, rect)
  # One that has only moved since it was last put in place still holds the same things
  rect.placed || (rect.spill = measure_spill(from, rect); rect.placed = true)
  nothing
end

"How far a node's shadow, or the glyphs of a text, reach past its left, top, right and bottom edges"
shadow_reach(ui::ConcreteUI) = (0px, 0px, 0px, 0px)
shadow_reach(ui::ConcreteText)::NTuple{4,px} = begin
  from = ui.from::Text
  pad = max(2px, inpx(from.size)::px * 0.5)
  over = ui.unbroken - ui.width
  over > 0px || return (pad * 0.5, pad, pad * 0.5, pad)
  align = from.align
  left = align == TextAlign.Left ? 0px : align == TextAlign.Center ? over / 2 : over
  (pad * 0.5 + left, pad, pad * 0.5 + over - left, pad)
end
shadow_reach(ui::ConcreteRect)::NTuple{4,px} = ui.from isa Container ? shadow_reach(ui.from) : (0px, 0px, 0px, 0px)
shadow_reach(from::Container)::NTuple{4,px} = begin
  s = from.shadow::Shadow
  (isempty(s) || s.inset) && return (0px, 0px, 0px, 0px)
  # A blur fades out over 3 sigma, and sigma is half of the blur
  sx, sy = s.x, s.y
  grow = s.spread + 1.5 * s.blur
  (max(0px, grow - sx), max(0px, grow - sy), max(0px, grow + sx), max(0px, grow + sy))
end

"""
How far a node and all that's in it paint past its left, top, right and bottom edges. A name that's
too long for its cell, or a card's shadow, paints outside of the box around it. A box can only be
left out of a drawing when none of this shows. Something in it that's `above` the rest isn't counted.
"""
@inline paint_reach(ui::ConcreteUI) = ui isa ConcreteRect && ui.placed ? ui.spill : shadow_reach(ui)

measure_spill(from::Container, rect::ConcreteRect)::NTuple{4,px} = begin
  l, t, r, b = shadow_reach(from)
  (from.clip || from isa Scroll) && return (l, t, r, b)
  right, bottom = rect.left + rect.width, rect.top + rect.height
  for c in rect.children
    c isa ConcreteRect && !c.level && c.from.above && continue
    cl, ct, cr, cb = paint_reach(c)
    x, y = c isa ConcreteRect ? (c.left, c.top) : ((c::ConcreteText).left, (c::ConcreteText).top)
    if !from.clip_x
      l = max(l, rect.left - x + cl)
      r = max(r, x + child_width(c) + cr - right)
    end
    t = max(t, rect.top - y + ct)
    b = max(b, y + child_height(c) + cb - bottom)
  end
  (l, t, r, b)
end


function position!(::Text, ui::ConcreteText) end

"Where content of size `content` starts inside `space` that begins at `start`"
place(start, space, content, a::Alignment) =
  a == Alignment.Center ? start + (space - content)/2 :
  a == Alignment.End    ? start + space - content :
                          start

"The top left corner of a container's content area"
content_origin((;padding, border)::Container, ui::ConcreteRect) =
  (ui.left + padding.left + border.left.width, ui.top + padding.top + border.top.width)

function position!(scroll::Scroll, ui::ConcreteRect)
  isempty(ui.children) && return
  child = ui.children[1]
  left, top = content_origin(scroll, ui)
  state = state!(scroll)
  state.content_height = child.height + extra(ui, Axis.y)
  state.viewport = inner(ui, Axis.y)
  state.offset = clamp(state.offset, 0px, max(0px, state.content_height - ui.height))
  settle!(child, left, top - state.offset)
end

function position!(box::Union{Box,Wedge}, ui::ConcreteRect)
  isempty(ui.children) && return
  child = ui.children[1]
  left, top = content_origin(box, ui)
  settle!(child, place(left, inner(ui, Axis.x), child.width, box.align), place(top, inner(ui, Axis.y), child.height, box.align))
end

function position!(row::Row, ui::ConcreteRect)
  left, top = content_origin(row, ui)
  h = ui.height - ui.extra_y
  used = sum_widths(ui.children)
  left = place(left, ui.width - ui.extra_x, used, row.justify)
  between = row.child_gap + row.border.between.width
  for child in ui.children
    settle!(child, left, place(top, h, child_height(child), row.align))
    left += child_width(child) + between
  end
end

function position!(col::Column, ui::ConcreteRect)
  left, top = content_origin(col, ui)
  w = ui.width - ui.extra_x
  used = sum_heights(ui.children)
  top = place(top, ui.height - ui.extra_y, used, col.justify)
  between = col.child_gap + col.border.between.width
  for child in ui.children
    settle!(child, place(left, w, child_width(child), col.align), top)
    top += child_height(child) + between
  end
end

function position!(stack::Stack, ui::ConcreteRect)
  left, top = content_origin(stack, ui)
  w, h = ui.width - ui.extra_x, ui.height - ui.extra_y
  for child in ui.children
    settle!(child, place(left, w, child_width(child), stack.align), place(top, h, child_height(child), stack.align))
  end
end

position!(::Container, ::ConcreteRect) = nothing

export describe, ConcreteText, ConcreteRect, font
