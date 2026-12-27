# Works out how each element of a page looks: its `Style`, from the page's
# CSS, what its tag says (`<td bgcolor=red width=50%>`), and what a browser
# gives each tag to start with.
#
#     doc = document(html)
#     look = styles(doc, 700)      # for a page 700 px wide
#     s = look[element]
#     s.display, s.color, s.size   # :block, 0xff000000, 16.0
#     px(s.width, 700)             # a length in px, where a percent is of 700
#     look.before[element]         # the style of its `::before`, when it has one. Also `after` and `marker`.
#
# A length is a `Len`: so many px, a share of something that's known later
# (the width of the box that the element is in), `auto`, or a word like
# `min-content`. A colour is a UInt32 like 0xAARRGGBB.
#
# What's here: the cascade, with layers (@layer), `!important`, `inherit`,
# `initial`, `unset` and `revert`. Variables (`--x`, `var(--x)`). Sums
# (`calc()`, `min()`, `max()`, `clamp()`). Every way to write a colour. The
# parts of an element (`::before`, `::after`, `::marker`). Rules for the box
# that an element is in (@container), once `containers` says how big each is.
# Fonts from the web (@font-face). Animations (@keyframes): with a time, each
# element looks as its animations make it then. With none, an element shows
# the end of an animation that stops and stays there. With a time and a
# `Clock`, a style that changes from one layout to the next takes the time
# that its `transition` says.
#
# Dark mode: `with(() -> styles(doc, 700), DARK => true)` works out the styles
# for a screen in dark mode, so `@media (prefers-color-scheme: dark)` is for
# it. An element whose `color-scheme` (or the page's `<meta
# name="color-scheme">`) says it can be dark takes the dark colours of the
# system then: `canvas`, `canvastext`, links, form fields and the second
# colour of `light-dark()`. A page that says `color-scheme: dark` is dark on
# any screen. One that says nothing stays light, as in a browser.

@use "./dom" Element Text Document attr walk text shadow shadow_host enclosing_shadow_host shadow_adopted
@use "./css" Declaration Rule Stylesheet Selector sheet read! declarations matches media container container_name pieces closing resolve selectors DARK REDUCED_MOTION each_token element_bloom compound_bloom Bloom BLOOM_ZERO BLOOM_ALL bloom_has starting_rules merge_sheet! HOVERED ACTIVED FOCUSED FOCUSED_VISIBLE STATE_HOVER STATE_ACTIVE STATE_FOCUS STATE_FOCUS_WITHIN has_descendant CURRENT_HOST
using Base.ScopedValues: ScopedValue, with
@use "./text" => Fonts

# --- lengths ------------------------------------------------------------------------------

const LEN_PX          = 0x00
const LEN_PCT         = 0x01
const LEN_EM          = 0x02
const LEN_AUTO        = 0x03
const LEN_COMPOUND    = 0x04
const LEN_MATH        = 0x05
const LEN_MIN_CONTENT = 0x06
const LEN_MAX_CONTENT = 0x07
const LEN_FIT_CONTENT = 0x08
const LEN_FIT_LIMIT   = 0x09
const LEN_STRETCH     = 0x0a
const LEN_CONTENT     = 0x0b
const LEN_CH          = 0x0c

const LEN_HOW_WORDS = (:min_content, :max_content, :fit_content, :fit_limit, :stretch, :content)

struct CompoundLen
  px::Float64
  pct::Float64
  em::Float64
end

"A CSS length stored in 24 bytes with full Float64 precision so `Style` stays below Julia's 2032-byte GC small-pool cutoff."
struct Len
  val::Float64    # px, pct, or em when single-unit; 0.0 otherwise
  kind::UInt8
  extra::Any      # nothing for single-unit/auto/keyword; CompoundLen for multi-unit/fit_limit; Math for min/max/calc
end

"A length that's worked out from others when what a percent is of is known: the least of them, the most, their sum, or one of them made bigger"
struct Math
  op::Symbol            # :min, :max, :add or :scale
  args::Vector{Len}
  k::Float64
end

@inline function len_word_kind(how::Symbol)::UInt8
  how === :min_content ? LEN_MIN_CONTENT :
  how === :max_content ? LEN_MAX_CONTENT :
  how === :fit_content ? LEN_FIT_CONTENT :
  how === :fit_limit ? LEN_FIT_LIMIT :
  how === :stretch ? LEN_STRETCH :
  how === :content ? LEN_CONTENT : error("unknown Len keyword: $how")
end

@inline function Len(px::Real, pct::Real, em::Real, auto::Bool, how::Symbol, math)
  math !== nothing && return Len(0.0, LEN_MATH, math)
  if how !== :length
    k = len_word_kind(how)
    return k == LEN_FIT_LIMIT ? Len(0.0, LEN_FIT_LIMIT, CompoundLen(Float64(px), Float64(pct), Float64(em))) : Len(0.0, k, nothing)
  end
  auto && return Len(0.0, LEN_AUTO, nothing)
  fpx, fpct, fem = Float64(px), Float64(pct), Float64(em)
  if fpct == 0.0 && fem == 0.0
    return Len(fpx, LEN_PX, nothing)
  elseif fpx == 0.0 && fem == 0.0
    return Len(fpct, LEN_PCT, nothing)
  elseif fpx == 0.0 && fpct == 0.0
    return Len(fem, LEN_EM, nothing)
  end
  Len(0.0, LEN_COMPOUND, CompoundLen(fpx, fpct, fem))
end
Len(px::Real) = Len(Float64(px), LEN_PX, nothing)
Len(px::Real, pct::Real, em::Real, auto::Bool) = Len(px, pct, em, auto, :length, nothing)
Len(m::Math) = Len(0.0, LEN_MATH, m)

@inline function Base.getproperty(l::Len, name::Symbol)
  k = getfield(l, :kind)
  if name === :px
    return k == LEN_PX ? getfield(l, :val) : (k == LEN_COMPOUND || k == LEN_FIT_LIMIT) ? (getfield(l, :extra)::CompoundLen).px : 0.0
  elseif name === :pct
    return k == LEN_PCT ? getfield(l, :val) : (k == LEN_COMPOUND || k == LEN_FIT_LIMIT) ? (getfield(l, :extra)::CompoundLen).pct : 0.0
  elseif name === :em
    return k == LEN_EM ? getfield(l, :val) : (k == LEN_COMPOUND || k == LEN_FIT_LIMIT) ? (getfield(l, :extra)::CompoundLen).em : 0.0
  elseif name === :auto
    return k == LEN_AUTO
  elseif name === :how
    return (LEN_MIN_CONTENT <= k <= LEN_CONTENT) ? (@inbounds LEN_HOW_WORDS[k - LEN_MIN_CONTENT + 1]) : :length
  elseif name === :math
    return k == LEN_MATH ? getfield(l, :extra) : nothing
  end
  getfield(l, name)
end

const AUTO = Len(0.0, LEN_AUTO, nothing)
const ZERO = Len(0.0, LEN_PX, nothing)
percent(share) = share == 0 ? ZERO : Len(Float64(share), LEN_PCT, nothing)
"A word in place of a length, like `min-content`"
word(how::Symbol) = Len(0.0, len_word_kind(how), nothing)

solve(m::Math, base) = m.op == :min ? minimum(a -> px(a, base), m.args) : m.op == :max ? maximum(a -> px(a, base), m.args) :
                       m.op == :add ? sum(a -> px(a, base), m.args) : px(m.args[1], base) * m.k

"`l` in px, where a percent is of `base`"
@inline function px(l::Len, base=0.0)
  k = getfield(l, :kind)
  k == LEN_PX && return getfield(l, :val)
  k == LEN_PCT && return getfield(l, :val) * (isfinite(base) ? base : 0.0)
  k == LEN_MATH && return solve(getfield(l, :extra)::Math, base)
  if k == LEN_COMPOUND || k == LEN_FIT_LIMIT
    c = getfield(l, :extra)::CompoundLen
    return c.px + c.pct * (isfinite(base) ? base : 0.0)
  end
  0.0
end
@inline isauto(l::Len) = getfield(l, :kind) == LEN_AUTO
@inline function ispercent(l::Len)
  k = getfield(l, :kind)
  k == LEN_PCT && return getfield(l, :val) != 0.0
  k == LEN_MATH && return any(ispercent, (getfield(l, :extra)::Math).args)
  (k == LEN_COMPOUND || k == LEN_FIT_LIMIT) && return (getfield(l, :extra)::CompoundLen).pct != 0.0
  false
end
"True for a word in place of a length, like `min-content`"
@inline iskey(l::Len) = LEN_MIN_CONTENT <= getfield(l, :kind) <= LEN_CONTENT
Base.:+(a::Len, b::Len) = a.math === nothing && b.math === nothing && getfield(a, :kind) != LEN_CH && getfield(b, :kind) != LEN_CH ?
  Len(a.px + b.px, a.pct + b.pct, a.em + b.em, false) : Len(Math(:add, [a, b], 1.0))
Base.:*(a::Len, k::Real) = getfield(a, :kind) == LEN_CH ? Len(getfield(a, :val) * Float64(k), LEN_CH, nothing) :
  a.math === nothing ? Len(a.px * k, a.pct * k, a.em * k, false) : Len(Math(:scale, [a], Float64(k)))
Base.:-(a::Len, b::Len) = a + b * -1

@inline needs_flat(l::Len) = begin
  k = getfield(l, :kind)
  k == LEN_EM || k == LEN_CH || k == LEN_MATH || ((k == LEN_COMPOUND || k == LEN_FIT_LIMIT) && (getfield(l, :extra)::CompoundLen).em != 0.0)
end

"`l` with its ems and chs as px, for a font `size` px tall"
flat(l::Len, size, ch=0.5 * size) = begin
  k = getfield(l, :kind)
  if k == LEN_EM
    return Len(getfield(l, :val) * size)
  elseif k == LEN_CH
    return Len(getfield(l, :val) * (ch isa Function ? ch() : Float64(ch)))
  elseif k == LEN_COMPOUND || k == LEN_FIT_LIMIT
    c = getfield(l, :extra)::CompoundLen
    return c.em == 0.0 ? l : Len(c.px + c.em * size, c.pct, 0.0, false, k == LEN_FIT_LIMIT ? :fit_limit : :length, nothing)
  elseif k == LEN_MATH
    m = getfield(l, :extra)::Math
    out = Len(Math(m.op, Len[flat(a, size, ch) for a in m.args], m.k))
    return ispercent(out) ? out : Len(px(out))
  end
  l
end

"What's known of the page while a style is worked out"
struct Context
  wide::Float64     # how wide the page is, in px
  root::Float64     # the font size of the <html> element
  quirks::Bool      # a number with no unit is px
  high::Float64     # how high the window that the page is seen through is
  cwide::Float64    # width of the nearest query container, or `wide`
  chigh::Float64    # height of the nearest size query container, or `high`
end
Context(wide, root, quirks) = Context(wide, root, quirks, 800.0, wide, 800.0)
Context(wide, root, quirks, high) = Context(wide, root, quirks, high, wide, high)

const UNITS = Dict("px" => 1.0, "pt" => 4 / 3, "pc" => 16.0, "in" => 96.0, "cm" => 96 / 2.54, "mm" => 96 / 25.4, "q" => 96 / 101.6)
const NUMBER = r"^([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)([a-z%]*)$"
const ANGLES = Dict("deg" => π / 180, "rad" => 1.0, "grad" => π / 200, "turn" => 2π)

"What the number `x` with the unit `unit` is: a length, or a plain number (an angle is in radians), or nothing"
quantity(x, unit, c::Context) =
  unit == "" ? x : unit == "%" ? Len(0, x / 100, 0, false) : unit == "px" ? Len(x) :
  unit == "em" ? Len(0, 0, x, false) : unit == "ex" ? Len(0, 0, x / 2, false) : unit == "ch" ? Len(Float64(x), LEN_CH, nothing) : unit == "cap" ? Len(0, 0, 0.7x, false) :
  unit == "ic" ? Len(0, 0, x, false) : unit == "lh" ? Len(0, 0, 1.2x, false) : unit == "rlh" ? Len(1.2x * c.root) :
  unit == "rem" ? Len(x * c.root) :
  unit in ("vw", "svw", "lvw", "dvw", "vi") ? Len(x * c.wide / 100) :
  unit in ("vh", "svh", "lvh", "dvh", "vb") ? Len(x * c.high / 100) :
  unit in ("vmin", "svmin", "lvmin", "dvmin") ? Len(x * min(c.wide, c.high) / 100) :
  unit in ("vmax", "svmax", "lvmax", "dvmax") ? Len(x * max(c.wide, c.high) / 100) :
  unit in ("cqw", "cqi") ? Len(x * c.cwide / 100) :
  unit in ("cqh", "cqb") ? Len(x * c.chigh / 100) :
  unit == "cqmin" ? Len(x * min(c.cwide, c.chigh) / 100) :
  unit == "cqmax" ? Len(x * max(c.cwide, c.chigh) / 100) :
  haskey(UNITS, unit) ? Len(x * UNITS[unit]) : haskey(ANGLES, unit) ? x * ANGLES[unit] :
  unit in ("s", "ms", "x", "dppx", "dpi", "hz") ? x : nothing

"The length that `v` writes, or nothing. With `bare`, a number with no unit is px."
len(v::AbstractString, c::Context; bare=c.quirks, percent=true) = begin
  v = lowercase(strip(v))
  v == "auto" && return AUTO
  m = match(NUMBER, v)
  if m !== nothing
    x = tryparse(Float64, m[1])
    x === nothing && return nothing
    unit = m[2]
    unit == "" && return x == 0 || bare ? Len(x) : nothing
    unit == "%" && return percent ? Len(0, x / 100, 0, false) : nothing
    l = quantity(x, unit, c)
    return l isa Len ? l : nothing
  end
  occursin('(', v) || return nothing
  x = math(v, c)
  x isa Len ? (percent || !ispercent(x) ? x : nothing) : x isa Float64 && (x == 0 || bare) ? Len(x) : nothing
end

"The number that `v` writes, as it is or as a sum, or nothing"
number(v::AbstractString, c::Context) = begin
  x = tryparse(Float64, v)
  x !== nothing && return x
  occursin('(', v) || return nothing
  x = math(v, c)
  x isa Float64 ? x : nothing
end

"The angle that `v` writes, in radians, or nothing. A plain 0 is an angle."
angle(v::AbstractString) = begin
  m = match(r"^([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(deg|rad|grad|turn)?$", lowercase(strip(v)))
  m === nothing && return nothing
  x = Base.parse(Float64, m[1])
  m[2] === nothing ? (x == 0 ? 0.0 : nothing) : x * ANGLES[m[2]]
end

"True for a length that's less than nothing whatever it's a share of. A sum like `100% - 20px` isn't."
negative(l::Len) = l.math === nothing && max(l.px, l.pct, l.em) <= 0 && min(l.px, l.pct, l.em) < 0

"A length that isn't `auto` and isn't less than nothing"
size_len(v, c; kw...) = (l = len(v, c; kw...); l === nothing || l.auto || negative(l) ? nothing : l)
"A length that can be `auto`, and isn't less than nothing"
box_len(v, c; kw...) = (l = len(v, c; kw...); l === nothing || negative(l) ? nothing : l)

const MATH = r"[a-z][a-z0-9-]*\(|\(|\)|,|[*/]|[+-](?=\s)|[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?[a-z%]*|-?[a-z][a-z-]*"

plain(a) = a isa Len && a.math === nothing && a.pct == 0 && a.em == 0 && !a.auto

"What the function `name` of a sum makes of `args`: each is a length, a number or a word"
apply(name, args) = begin
  any(isnothing, args) && return nothing
  nums = all(a -> a isa Float64, args)
  if name == "calc"
    length(args) == 1 ? args[1] : nothing
  elseif name in ("min", "max")
    isempty(args) && return nothing
    f = name == "min" ? min : max
    nums ? f(args...) : !all(a -> a isa Len, args) ? nothing : all(plain, args) ? Len(f((a.px for a in args)...)) : Len(Math(Symbol(name), Len[args...], 1.0))
  elseif name == "clamp"
    length(args) == 3 || return nothing
    lo, mid, hi = args
    top = hi isa Symbol ? mid : apply("min", Any[mid, hi])
    lo isa Symbol ? top : apply("max", Any[lo, top])
  elseif name == "abs" && length(args) == 1
    nums ? abs(args[1]) : plain(args[1]) ? Len(abs(args[1].px)) : nothing
  elseif name == "sign" && length(args) == 1
    nums ? sign(args[1]) : plain(args[1]) ? sign(args[1].px) : nothing
  elseif name == "round"
    how = !isempty(args) && args[1] isa Symbol ? popfirst!(args) : :nearest
    f = how == :up ? ceil : how == :down ? floor : how == :to_zero ? trunc : round
    a = args[1]
    b = length(args) > 1 ? args[2] : (a isa Len ? Len(1) : 1.0)
    a isa Float64 && b isa Float64 ? (b == 0 ? NaN : f(a / b) * b) : plain(a) && plain(b) && b.px != 0 ? Len(f(a.px / b.px) * b.px) : nothing
  elseif name in ("mod", "rem") && length(args) == 2
    f = name == "mod" ? mod : rem
    nums ? f(args...) : all(plain, args) && args[2].px != 0 ? Len(f(args[1].px, args[2].px)) : nothing
  elseif name in ("sin", "cos", "tan", "asin", "acos", "atan", "sqrt", "exp") && length(args) == 1 && nums
    name == "sin" ? sin(args[1]) : name == "cos" ? cos(args[1]) : name == "tan" ? tan(args[1]) : name == "asin" ? asin(clamp(args[1], -1, 1)) :
    name == "acos" ? acos(clamp(args[1], -1, 1)) : name == "atan" ? atan(args[1]) : name == "sqrt" ? sqrt(max(0.0, args[1])) : exp(args[1])
  elseif name == "pow" && length(args) == 2 && nums
    Float64(args[1]^args[2])
  elseif name == "atan2" && length(args) == 2
    nums ? atan(args...) : all(plain, args) ? atan(args[1].px, args[2].px) : nothing
  elseif name == "log" && nums && length(args) in (1, 2)
    length(args) == 1 ? log(max(args[1], 0.0)) : log(args[2], max(args[1], 0.0))
  elseif name == "hypot" && !isempty(args)
    nums ? hypot(args...) : all(plain, args) ? Len(hypot((a.px for a in args)...)) : nothing
  else
    nothing
  end
end

"""
What a sum like `calc(100% - 2 * 10px)` or `clamp(1rem, 2.5vw, 2rem)` comes
to: a length, a number, or nothing. `names` gives the numbers that words
stand for, as in a colour that's worked out from another.
"""
math(s::AbstractString, c::Context; names=nothing) = begin
  toks = [m.match for m in eachmatch(MATH, lowercase(s))]
  i = Ref(1)
  peek() = i[] <= length(toks) ? toks[i[]] : ""
  take() = (t = peek(); i[] += 1; t)
  value() = begin
    t = take()
    if t == "("
      v = total()
      take()
      return v
    elseif endswith(t, "(")
      name = replace(t[1:end-1], r"^(webkit|moz)-" => "")
      args = Any[]
      if peek() != ")"
        push!(args, total())
        while peek() == ","
          take()
          push!(args, total())
        end
      end
      take()
      return apply(name, args)
    end
    m = match(NUMBER, t)
    if m !== nothing
      x = tryparse(Float64, m[1])
      return x === nothing ? nothing : quantity(x, m[2], c)
    end
    names !== nothing && haskey(names, t) && return names[t]
    t == "pi" ? Float64(π) : t == "e" ? Float64(ℯ) : t == "infinity" ? Inf : t == "-infinity" ? -Inf : t == "" ? nothing : Symbol(replace(t, '-' => '_'))
  end
  product() = begin
    a = value()
    while peek() in ("*", "/")
      op = take()
      b = value()
      (a === nothing || b === nothing) && return nothing
      a = op == "*" ? (a isa Len && b isa Float64 ? a * b : a isa Float64 && b isa Len ? b * a : a isa Float64 && b isa Float64 ? a * b : nothing) :
          b isa Float64 && b != 0 ? (a isa Len ? a * (1 / b) : a isa Float64 ? a / b : nothing) : nothing
    end
    a
  end
  total() = begin
    a = product()
    while peek() in ("+", "-")
      op = take()
      b = product()
      a = a isa Len && b isa Len ? (op == "+" ? a + b : a - b) : a isa Float64 && b isa Float64 ? (op == "+" ? a + b : a - b) : nothing
    end
    a
  end
  v = total()
  v isa Symbol ? nothing : v
end

"What `calc(...)` comes to as a length, or nothing: kept for the callers that have only what's in its brackets"
calc(s::AbstractString, c::Context) = (v = math("calc(" * s * ")", c); v isa Len ? v : nothing)

# --- colours ------------------------------------------------------------------------------

const COLOURS = Dict{String,UInt32}(
  "black" => 0xff000000, "silver" => 0xffc0c0c0, "gray" => 0xff808080, "grey" => 0xff808080, "white" => 0xffffffff, "maroon" => 0xff800000,
  "red" => 0xffff0000, "purple" => 0xff800080, "fuchsia" => 0xffff00ff, "magenta" => 0xffff00ff, "green" => 0xff008000, "lime" => 0xff00ff00,
  "olive" => 0xff808000, "yellow" => 0xffffff00, "navy" => 0xff000080, "blue" => 0xff0000ff, "teal" => 0xff008080, "aqua" => 0xff00ffff,
  "cyan" => 0xff00ffff, "orange" => 0xffffa500, "aliceblue" => 0xfff0f8ff, "antiquewhite" => 0xfffaebd7, "aquamarine" => 0xff7fffd4,
  "azure" => 0xfff0ffff, "beige" => 0xfff5f5dc, "bisque" => 0xffffe4c4, "blanchedalmond" => 0xffffebcd, "blueviolet" => 0xff8a2be2,
  "brown" => 0xffa52a2a, "burlywood" => 0xffdeb887, "cadetblue" => 0xff5f9ea0, "chartreuse" => 0xff7fff00, "chocolate" => 0xffd2691e,
  "coral" => 0xffff7f50, "cornflowerblue" => 0xff6495ed, "cornsilk" => 0xfffff8dc, "crimson" => 0xffdc143c, "darkblue" => 0xff00008b,
  "darkcyan" => 0xff008b8b, "darkgoldenrod" => 0xffb8860b, "darkgray" => 0xffa9a9a9, "darkgrey" => 0xffa9a9a9, "darkgreen" => 0xff006400,
  "darkkhaki" => 0xffbdb76b, "darkmagenta" => 0xff8b008b, "darkolivegreen" => 0xff556b2f, "darkorange" => 0xffff8c00, "darkorchid" => 0xff9932cc,
  "darkred" => 0xff8b0000, "darksalmon" => 0xffe9967a, "darkseagreen" => 0xff8fbc8f, "darkslateblue" => 0xff483d8b, "darkslategray" => 0xff2f4f4f,
  "darkslategrey" => 0xff2f4f4f, "darkturquoise" => 0xff00ced1, "darkviolet" => 0xff9400d3, "deeppink" => 0xffff1493, "deepskyblue" => 0xff00bfff,
  "dimgray" => 0xff696969, "dimgrey" => 0xff696969, "dodgerblue" => 0xff1e90ff, "firebrick" => 0xffb22222, "floralwhite" => 0xfffffaf0,
  "forestgreen" => 0xff228b22, "gainsboro" => 0xffdcdcdc, "ghostwhite" => 0xfff8f8ff, "gold" => 0xffffd700, "goldenrod" => 0xffdaa520,
  "greenyellow" => 0xffadff2f, "honeydew" => 0xfff0fff0, "hotpink" => 0xffff69b4, "indianred" => 0xffcd5c5c, "indigo" => 0xff4b0082,
  "ivory" => 0xfffffff0, "khaki" => 0xfff0e68c, "lavender" => 0xffe6e6fa, "lavenderblush" => 0xfffff0f5, "lawngreen" => 0xff7cfc00,
  "lemonchiffon" => 0xfffffacd, "lightblue" => 0xffadd8e6, "lightcoral" => 0xfff08080, "lightcyan" => 0xffe0ffff,
  "lightgoldenrodyellow" => 0xfffafad2, "lightgray" => 0xffd3d3d3, "lightgrey" => 0xffd3d3d3, "lightgreen" => 0xff90ee90, "lightpink" => 0xffffb6c1,
  "lightsalmon" => 0xffffa07a, "lightseagreen" => 0xff20b2aa, "lightskyblue" => 0xff87cefa, "lightslategray" => 0xff778899,
  "lightslategrey" => 0xff778899, "lightsteelblue" => 0xffb0c4de, "lightyellow" => 0xffffffe0, "limegreen" => 0xff32cd32, "linen" => 0xfffaf0e6,
  "mediumaquamarine" => 0xff66cdaa, "mediumblue" => 0xff0000cd, "mediumorchid" => 0xffba55d3, "mediumpurple" => 0xff9370db,
  "mediumseagreen" => 0xff3cb371, "mediumslateblue" => 0xff7b68ee, "mediumspringgreen" => 0xff00fa9a, "mediumturquoise" => 0xff48d1cc,
  "mediumvioletred" => 0xffc71585, "midnightblue" => 0xff191970, "mintcream" => 0xfff5fffa, "mistyrose" => 0xffffe4e1, "moccasin" => 0xffffe4b5,
  "navajowhite" => 0xffffdead, "oldlace" => 0xfffdf5e6, "olivedrab" => 0xff6b8e23, "orangered" => 0xffff4500, "orchid" => 0xffda70d6,
  "palegoldenrod" => 0xffeee8aa, "palegreen" => 0xff98fb98, "paleturquoise" => 0xffafeeee, "palevioletred" => 0xffdb7093, "papayawhip" => 0xffffefd5,
  "peachpuff" => 0xffffdab9, "peru" => 0xffcd853f, "pink" => 0xffffc0cb, "plum" => 0xffdda0dd, "powderblue" => 0xffb0e0e6, "rebeccapurple" => 0xff663399,
  "rosybrown" => 0xffbc8f8f, "royalblue" => 0xff4169e1, "saddlebrown" => 0xff8b4513, "salmon" => 0xfffa8072, "sandybrown" => 0xfff4a460,
  "seagreen" => 0xff2e8b57, "seashell" => 0xfffff5ee, "sienna" => 0xffa0522d, "skyblue" => 0xff87ceeb, "slateblue" => 0xff6a5acd,
  "slategray" => 0xff708090, "slategrey" => 0xff708090, "snow" => 0xfffffafa, "springgreen" => 0xff00ff7f, "steelblue" => 0xff4682b4,
  "tan" => 0xffd2b48c, "thistle" => 0xffd8bfd8, "tomato" => 0xffff6347, "turquoise" => 0xff40e0d0, "violet" => 0xffee82ee, "wheat" => 0xfff5deb3,
  "whitesmoke" => 0xfff5f5f5, "yellowgreen" => 0xff9acd32, "transparent" => 0x00000000,
  # The colours of the system, as a light Mac has them
  "-webkit-link" => 0xff0000ee, "linktext" => 0xff0000ee, "visitedtext" => 0xff551a8b, "activetext" => 0xffff0000, "-webkit-activelink" => 0xffff0000,
  "windowtext" => 0xff000000, "window" => 0xffffffff, "canvas" => 0xffffffff, "canvastext" => 0xff000000, "buttonface" => 0xffefefef,
  "buttontext" => 0xff000000, "buttonborder" => 0xff767676, "field" => 0xffffffff, "fieldtext" => 0xff000000, "highlight" => 0xffb3d7ff,
  "highlighttext" => 0xff000000, "selecteditem" => 0xff0063e1, "selecteditemtext" => 0xffffffff, "mark" => 0xffffff00, "marktext" => 0xff000000,
  "graytext" => 0xff808080, "accentcolor" => 0xff0a7aff, "accentcolortext" => 0xffffffff, "threedface" => 0xffefefef, "menu" => 0xffefefef,
  "menutext" => 0xff000000, "infobackground" => 0xffffffe1, "infotext" => 0xff000000, "activeborder" => 0xff767676, "inactiveborder" => 0xff767676,
  "threedshadow" => 0xff767676, "threeddarkshadow" => 0xff767676, "threedhighlight" => 0xffefefef, "threedlightshadow" => 0xffefefef,
  "buttonhighlight" => 0xffefefef, "buttonshadow" => 0xff767676, "captiontext" => 0xff000000, "inactivecaptiontext" => 0xff808080,
  "background" => 0xffffffff, "appworkspace" => 0xffffffff, "scrollbar" => 0xffffffff, "activecaption" => 0xffffffff, "inactivecaption" => 0xffffffff)

# The colours of the system that differ in the dark scheme, as WebKit on a Mac in dark mode has them. Some are see-through.
const NIGHT = Dict{String,UInt32}(
  "-webkit-link" => 0xff9e9eff, "linktext" => 0xff9e9eff, "visitedtext" => 0xffd0adf0, "activetext" => 0xffff9e9e, "-webkit-activelink" => 0xffff9e9e,
  "window" => 0xff1e1e1e, "canvas" => 0xff1e1e1e, "background" => 0xff1e1e1e, "inactiveborder" => 0xff1e1e1e, "inactivecaption" => 0xff1e1e1e,
  "canvastext" => 0xffffffff, "highlighttext" => 0xffffffff, "infotext" => 0xffffffff, "captiontext" => 0xffffffff, "inactivecaptiontext" => 0xffffffff,
  "windowtext" => 0xd9ffffff, "buttontext" => 0xd9ffffff, "fieldtext" => 0xd9ffffff, "menutext" => 0xd9ffffff, "activecaption" => 0xd9ffffff,
  "buttonface" => 0x40ffffff, "field" => 0x40ffffff, "threedface" => 0x40ffffff, "graytext" => 0x40ffffff,
  "threedlightshadow" => 0x1affffff, "buttonhighlight" => 0x1affffff, "threedhighlight" => 0xffb4b4b4, "highlight" => 0xcc3f638b,
  "menu" => 0xff373737, "activeborder" => 0xff1aa9ff, "appworkspace" => 0xffffffff)

"""
True while the styles being worked out are for an element whose colour
scheme is dark: the system's colours, like `canvas`, are those of `NIGHT`
then, and `light-dark()` gives its second colour. `styles` sets it from each
element's `color-scheme`.
"""
const DARK_SCHEME = ScopedValue(false)

"The background of a page whose colour scheme is dark, where the page gives none"
const DARK_CANVAS = 0xff1e1e1e

argb(r, g, b, a=1.0) = UInt32(round(clamp(a, 0, 1) * 255)) << 24 | UInt32(round(clamp(r, 0, 255))) << 16 | UInt32(round(clamp(g, 0, 255))) << 8 | UInt32(round(clamp(b, 0, 255)))
alpha(c::UInt32) = (c >> 24) / 255
# In a style, this stands for the element's own text colour until that's known. It's a colour that draws nothing, which no page writes.
const CURRENT = 0x00fffe01

"The colour of six or eight hex digits, or of three or four"
hex(h) = begin
  all(c -> isdigit(c) || 'a' <= c <= 'f', h) || return nothing
  n = length(h)
  n in (3, 4) && (h = join(c^2 for c in h))
  n in (3, 4, 6, 8) || return nothing
  x = Base.parse(UInt32, h[1:6], base=16)
  a = length(h) == 8 ? Base.parse(UInt32, h[7:8], base=16) : 0x000000ff
  a << 24 | x
end

hue(p, q, t) = (t = mod(t, 1); t < 1 / 6 ? p + (q - p) * 6t : t < 1 / 2 ? q : t < 2 / 3 ? p + (q - p) * (2 / 3 - t) * 6 : p)

# Each way to write a colour is a space. These turn a colour of a space into red, green and blue from 0 to 1, and back.
lin(c) = abs(c) <= 0.04045 ? c / 12.92 : sign(c) * ((abs(c) + 0.055) / 1.055)^2.4
gam(c) = abs(c) <= 0.0031308 ? 12.92c : sign(c) * (1.055 * abs(c)^(1 / 2.4) - 0.055)
times(m, v) = (m[1] * v[1] + m[2] * v[2] + m[3] * v[3], m[4] * v[1] + m[5] * v[2] + m[6] * v[3], m[7] * v[1] + m[8] * v[2] + m[9] * v[3])
const RGB_XYZ = (0.41239079926595934, 0.357584339383878, 0.1804807884018343, 0.21263900587151027, 0.715168678767756, 0.07219231536073371,
                 0.01933081871559182, 0.11919477979462598, 0.9505321522496607)
const XYZ_RGB = (3.2409699419045226, -1.537383177570094, -0.4986107602930034, -0.9692436362808796, 1.8759675015077202, 0.04155505740717559,
                 0.05563007969699366, -0.20397695888897652, 1.0569715142428786)
const P3_XYZ = (0.4865709486482162, 0.26566769316909306, 0.1982172852343625, 0.2289745640697488, 0.6917385218365064, 0.079286914093745,
                0.0, 0.04511338185890264, 1.043944368900976)
const XYZ_P3 = (2.493496911941425, -0.9313836179191239, -0.40271078445071684, -0.8294889695615747, 1.7626640603183463, 0.023624685841943577,
                0.03584583024378447, -0.07617238926804182, 0.9568845240076872)
const D65_D50 = (1.0479297925449969, 0.022946870601609652, -0.05019226628920524, 0.02962780877005599, 0.9904344267538799, -0.017073799063418826,
                 -0.009243040646204504, 0.015055191490298152, 0.7518742814281371)
const D50_D65 = (0.955473421488075, -0.02309845494876471, 0.06325924320057072, -0.0283697093338637, 1.0099953980813041, 0.021041441191917323,
                 0.012314014864481998, -0.020507649298898964, 1.330365926242124)
const WHITE = (0.3457 / 0.3585, 1.0, (1 - 0.3457 - 0.3585) / 0.3585)

hsl_rgb(h, s, l) = begin
  q = l < 0.5 ? l * (1 + s) : l + s - l * s
  p = 2l - q
  (hue(p, q, h / 360 + 1 / 3), hue(p, q, h / 360), hue(p, q, h / 360 - 1 / 3))
end
rgb_hsl(r, g, b) = begin
  hi, lo = max(r, g, b), min(r, g, b)
  l = (hi + lo) / 2
  d = hi - lo
  d == 0 && return (0.0, 0.0, l)
  s = d / (1 - abs(2l - 1))
  h = hi == r ? mod((g - b) / d, 6) : hi == g ? (b - r) / d + 2 : (r - g) / d + 4
  (60h, s, l)
end
hwb_rgb(h, w, k) = begin
  w + k >= 1 && return (w / (w + k), w / (w + k), w / (w + k))
  map(x -> x * (1 - w - k) + w, hsl_rgb(h, 1.0, 0.5))
end
rgb_hwb(r, g, b) = (rgb_hsl(r, g, b)[1], min(r, g, b), 1 - max(r, g, b))
oklab_rgb(L, a, b) = begin
  l, m, s = (L + 0.3963377774a + 0.2158037573b)^3, (L - 0.1055613458a - 0.0638541728b)^3, (L - 0.0894841775a - 1.2914855480b)^3
  map(gam, (4.0767416621l - 3.3077115913m + 0.2309699292s, -1.2684380046l + 2.6097574011m - 0.3413193965s, -0.0041960863l - 0.7034186147m + 1.7076147010s))
end
rgb_oklab(r, g, b) = begin
  r, g, b = lin(r), lin(g), lin(b)
  l, m, s = cbrt(0.4122214708r + 0.5363325363g + 0.0514459929b), cbrt(0.2119034982r + 0.6806995451g + 0.1073969566b), cbrt(0.0883024619r + 0.2817188376g + 0.6299787005b)
  (0.2104542553l + 0.7936177850m - 0.0040720468s, 1.9779984951l - 2.4285922050m + 0.4505937099s, 0.0259040371l + 0.7827717662m - 0.8086757660s)
end
lab_rgb(L, a, b) = begin
  e, k = 216 / 24389, 24389 / 27
  fy = (L + 16) / 116
  fx, fz = a / 500 + fy, fy - b / 200
  xyz = ((fx^3 > e ? fx^3 : (116fx - 16) / k) * WHITE[1], (L > k * e ? fy^3 : L / k) * WHITE[2], (fz^3 > e ? fz^3 : (116fz - 16) / k) * WHITE[3])
  map(gam, times(XYZ_RGB, times(D50_D65, xyz)))
end
rgb_lab(r, g, b) = begin
  e, k = 216 / 24389, 24389 / 27
  xyz = times(D65_D50, times(RGB_XYZ, (lin(r), lin(g), lin(b))))
  f = map((v, w) -> (t = v / w; t > e ? cbrt(t) : (k * t + 16) / 116), xyz, WHITE)
  (116f[2] - 16, 500 * (f[1] - f[2]), 200 * (f[2] - f[3]))
end
polar(l, a, b) = (l, hypot(a, b), mod(rad2deg(atan(b, a)), 360))
square(l, c, h) = (l, c * cosd(h), c * sind(h))

const ROUND = ("hsl", "hwb", "lch", "oklch")   # the spaces whose colours have a hue

"The red, green and blue, from 0 to 1, of the colour with the channels `x`, `y` and `z` in `space`"
from_space(space, x, y, z) =
  space == "srgb" ? (x, y, z) : space == "srgb-linear" ? map(gam, (x, y, z)) : space == "hsl" ? hsl_rgb(x, y, z) : space == "hwb" ? hwb_rgb(x, y, z) :
  space == "oklab" ? oklab_rgb(x, y, z) : space == "oklch" ? oklab_rgb(square(x, y, z)...) : space == "lab" ? lab_rgb(x, y, z) :
  space == "lch" ? lab_rgb(square(x, y, z)...) : space in ("xyz", "xyz-d65") ? map(gam, times(XYZ_RGB, (x, y, z))) :
  space == "xyz-d50" ? map(gam, times(XYZ_RGB, times(D50_D65, (x, y, z)))) :
  space == "display-p3" ? map(gam, times(XYZ_RGB, times(P3_XYZ, map(lin, (x, y, z))))) : (x, y, z)

"The channels in `space` of the colour with the red, green and blue `r`, `g` and `b`, from 0 to 1"
to_space(space, r, g, b) =
  space == "srgb" ? (r, g, b) : space == "srgb-linear" ? map(lin, (r, g, b)) : space == "hsl" ? rgb_hsl(r, g, b) : space == "hwb" ? rgb_hwb(r, g, b) :
  space == "oklab" ? rgb_oklab(r, g, b) : space == "oklch" ? polar(rgb_oklab(r, g, b)...) : space == "lab" ? rgb_lab(r, g, b) :
  space == "lch" ? polar(rgb_lab(r, g, b)...) : space in ("xyz", "xyz-d65") ? times(RGB_XYZ, map(lin, (r, g, b))) :
  space == "xyz-d50" ? times(D65_D50, times(RGB_XYZ, map(lin, (r, g, b)))) :
  space == "display-p3" ? map(gam, times(XYZ_P3, times(RGB_XYZ, map(lin, (r, g, b))))) : (r, g, b)

unpack(c::UInt32) = (((c >> 16) & 0xff) / 255, ((c >> 8) & 0xff) / 255, (c & 0xff) / 255, (c >> 24) / 255)
const PLAIN = Context(0.0, 16.0, false)

"The words of what's in a colour's brackets: a comma or a space is between two, and a `/` is a word of its own"
channels(inside) = begin
  out = IOBuffer()
  depth = 0
  for ch in inside
    ch == '(' ? (depth += 1) : ch == ')' ? (depth -= 1) : nothing
    depth == 0 && ch == ',' ? print(out, ' ') : depth == 0 && ch == '/' ? print(out, " / ") : print(out, ch)
  end
  terms(String(take!(out)))
end

"The colour that `name(inside)` writes, like `oklch(60% 0.2 240 / 50%)`, or nothing"
functional(name, inside) = begin
  if name == "light-dark"
    parts = pieces(inside, ',')
    return isempty(parts) ? nothing : colour(parts[length(parts) > 1 && DARK_SCHEME[] ? 2 : 1])
  elseif name == "color-mix"
    parts = [strip(p) for p in pieces(inside, ',')]
    length(parts) == 3 || return nothing
    m = match(r"^in\s+([a-z0-9-]+)", parts[1])
    m === nothing && return nothing
    space = m[1]
    one(p) = begin
      ws = terms(p)
      share = findfirst(w -> endswith(w, '%'), ws)
      k = share === nothing ? nothing : tryparse(Float64, chop(ws[share]))
      c = colour(join((ws[i] for i in eachindex(ws) if i != share), " "))
      c isa UInt32 ? (c, k) : nothing
    end
    a, b = one(parts[2]), one(parts[3])
    (a === nothing || b === nothing) && return nothing
    pa, pb = a[2], b[2]
    pa === nothing && pb === nothing && ((pa, pb) = (50.0, 50.0))
    pa === nothing && (pa = 100 - pb)
    pb === nothing && (pb = 100 - pa)
    pa + pb <= 0 && return nothing
    dim = min(1.0, (pa + pb) / 100)
    t = pb / (pa + pb)
    ra, rb = unpack(a[1]), unpack(b[1])
    ca, cb = to_space(space, ra[1:3]...), to_space(space, rb[1:3]...)
    al = ra[4] * (1 - t) + rb[4] * t
    mixed = ntuple(3) do i
      if (space in ROUND) && i == (space in ("hsl", "hwb") ? 1 : 3)
        d = mod(cb[i] - ca[i] + 180, 360) - 180   # round the short way
        return mod(ca[i] + d * t, 360)
      end
      # A see-through colour counts for less
      al <= 0 ? ca[i] : (ca[i] * ra[4] * (1 - t) + cb[i] * rb[4] * t) / al
    end
    r, g, bl = from_space(space, mixed...)
    return argb(255r, 255g, 255bl, al * dim)
  end
  haskey(SPACES, name) || name == "color" || return nothing
  ws = channels(inside)
  names = nothing
  if !isempty(ws) && ws[1] == "from" && length(ws) > 2
    origin = colour(ws[2])
    origin isa UInt32 || return nothing
    ws = ws[3:end]
    r, g, b, a = unpack(origin)
    space = name == "color" ? (isempty(ws) ? "srgb" : ws[1]) : SPACES[name][1]
    x, y, z = to_space(space, r, g, b)
    keys = name == "color" ? (occursin("xyz", space) ? ("x", "y", "z") : ("r", "g", "b")) : SPACES[name][2]
    scale = name in ("rgb", "rgba") ? (255.0, 255.0, 255.0) : name in ("hsl", "hsla") ? (1.0, 100.0, 100.0) : name == "hwb" ? (1.0, 100.0, 100.0) : (1.0, 1.0, 1.0)
    names = Dict{String,Any}(keys[1] => x * scale[1], keys[2] => y * scale[2], keys[3] => z * scale[3], "alpha" => a)
  end
  space = "srgb"
  if name == "color"
    isempty(ws) && return nothing
    space = popfirst!(ws)
  end
  cut = findfirst(==("/"), ws)
  comps = cut === nothing ? ws : ws[1:cut-1]
  # The old way has the alpha as a fourth number
  al = cut !== nothing && cut < length(ws) ? ws[cut+1] : length(comps) == 4 ? pop!(comps) : "1"
  length(comps) == 3 || return nothing
  # A channel: `full` is what 100% of it is, and `turn` is true for a hue
  chan(t, full; turn=false) = begin
    t == "none" && return 0.0
    endswith(t, '%') && (x = tryparse(Float64, chop(t))) !== nothing && return x / 100 * full
    turn && (x = angle(t)) !== nothing && return rad2deg(x)
    (x = tryparse(Float64, t)) !== nothing && return x
    x = math(t, PLAIN; names)
    x isa Float64 ? x : nothing
  end
  a = chan(al, 1.0)
  a === nothing && return nothing
  rgb = if name in ("rgb", "rgba")
    v = (chan(comps[1], 255.0), chan(comps[2], 255.0), chan(comps[3], 255.0))
    any(isnothing, v) ? nothing : v ./ 255
  elseif name in ("hsl", "hsla", "hwb")
    # A plain number is a percent here
    v = (chan(comps[1], 360.0; turn=true), chan(comps[2], 100.0), chan(comps[3], 100.0))
    any(isnothing, v) ? nothing : (name == "hwb" ? hwb_rgb : hsl_rgb)(v[1], clamp(v[2] / 100, 0, 1), clamp(v[3] / 100, 0, 1))
  elseif name in ("lab", "oklab")
    v = (chan(comps[1], name == "lab" ? 100.0 : 1.0), chan(comps[2], name == "lab" ? 125.0 : 0.4), chan(comps[3], name == "lab" ? 125.0 : 0.4))
    any(isnothing, v) ? nothing : from_space(name, v...)
  elseif name in ("lch", "oklch")
    v = (chan(comps[1], name == "lch" ? 100.0 : 1.0), chan(comps[2], name == "lch" ? 150.0 : 0.4), chan(comps[3], 360.0; turn=true))
    any(isnothing, v) ? nothing : from_space(name, v...)
  else
    v = (chan(comps[1], 1.0), chan(comps[2], 1.0), chan(comps[3], 1.0))
    any(isnothing, v) ? nothing : from_space(space, v...)
  end
  rgb === nothing ? nothing : argb(255rgb[1], 255rgb[2], 255rgb[3], a)
end

# Each way to write a colour with a word and brackets: its space, and the names of its channels
const SPACES = Dict("rgb" => ("srgb", ("r", "g", "b")), "rgba" => ("srgb", ("r", "g", "b")), "hsl" => ("hsl", ("h", "s", "l")), "hsla" => ("hsl", ("h", "s", "l")),
                    "hwb" => ("hwb", ("h", "w", "b")), "lab" => ("lab", ("l", "a", "b")), "lch" => ("lch", ("l", "c", "h")),
                    "oklab" => ("oklab", ("l", "a", "b")), "oklch" => ("oklch", ("l", "c", "h")))

"""
The colour that `v` writes, or nothing: a name, #rgb, #rrggbb, rgb(), hsl(),
hwb(), lab(), lch(), oklab(), oklch(), color(), color-mix(), light-dark(), or
one of these worked out from another (`rgb(from red r g b / 50%)`).
`currentcolor` is the symbol `:current`. With `loose`, as in a tag's
`bgcolor`, the hex digits need no # before them.
"""
colour(v::AbstractString; loose=false) = begin
  v = lowercase(strip(v))
  haskey(NIGHT, v) && DARK_SCHEME[] && return NIGHT[v]
  haskey(COLOURS, v) && return COLOURS[v]
  v == "currentcolor" && return :current
  startswith(v, '#') && return hex(SubString(v, 2))
  m = match(r"^([a-z-]+)\((.*)\)$"s, v)
  m !== nothing && return functional(m[1], m[2])
  loose && length(v) in (3, 6) ? hex(v) : nothing
end

"A colour for a style: the element's own text colour is `CURRENT` until it's known"
paint(v) = (x = colour(v); x === :current ? CURRENT : x)

# --- the parts of a style that hold several things ----------------------------------------

"One step of a `transform`: a move by `x` and `y`, or a turn, a stretch or a slant with the numbers `n`"
struct Turn
  kind::Symbol            # :move, :spin or :matrix
  x::Len
  y::Len
  n::NTuple{6,Float64}    # of a matrix: a, b, c, d, e, f, as CSS's matrix() has them. Of a spin: the angle in radians, then zeros.
end

"One shadow of a box or of text. The colour is `CURRENT` for the element's own."
struct Shade
  dx::Float64
  dy::Float64
  blur::Float64
  spread::Float64
  color::UInt32
  inset::Bool
end

"One step of a `filter`, like blur(4px) or brightness(1.2)"
struct Effect
  kind::Symbol
  x::Float64
  y::Float64
  z::Float64
  color::UInt32
end

"How big a track of a grid can be: a length, a share of what's left (`fr`), or as its content asks"
struct Size
  kind::Symbol     # :length, :fr, :auto, :min_content, :max_content or :fit (fit-content, no more than `len`)
  len::Len
  fr::Float64
end
struct Track
  min::Size
  max::Size
end
const ANY_TRACK = Track(Size(:auto, ZERO, 0.0), Size(:auto, ZERO, 0.0))

"The columns or the rows that a grid's style gives it"
mutable struct Template
  tracks::Vector{Track}             # the tracks, up to a `repeat(auto-fill, ...)`
  again::Vector{Track}              # the tracks that are there as often as fits
  after::Vector{Track}              # the tracks after those
  fit::Bool                         # with `auto-fit`, a track that's there again and has nothing in it takes no room
  names::Dict{String,Vector{Int}}   # the lines that have each name
end
const NO_TEMPLATE = Template(Track[], Track[], Track[], false, Dict{String,Vector{Int}}())
Base.:(==)(a::Template, b::Template) = a === b || (a.fit == b.fit && a.tracks == b.tracks && a.again == b.again && a.after == b.after && a.names == b.names)

const NO_STRINGS = String[]
const NO_TURNS = Turn[]
const NO_SHADES = Shade[]
const NO_EFFECTS = Effect[]
const NO_TRACKS = Track[]
const NO_AREAS = Vector{String}[]
# Persistent/layered variable map for `Style.vars`: avoids copying hundreds of `:root` custom properties
# on every descendant that sets 1-4 `--tw-*` / `cursor` / SVG variables.
mutable struct VarDict <: AbstractDict{String,String}
  small::Vector{Pair{String,Union{String,Nothing}}}
  big::Union{Nothing,Dict{String,Union{String,Nothing}}}
  parent::Union{Nothing,VarDict}
  depth::Int
end
VarDict() = VarDict(Pair{String,Union{String,Nothing}}[], nothing, nothing, 0)

function Base.get(d::VarDict, k::AbstractString, default)
  cur = d
  while true
    b = cur.big
    if b !== nothing
      v = get(b, k, missing)
      if v !== missing
        return v === nothing ? default : (v::String)
      end
    else
      sm = cur.small
      @inbounds for i in 1:length(sm)
        p = sm[i]
        if p.first == k
          v = p.second
          return v === nothing ? default : (v::String)
        end
      end
    end
    p = cur.parent
    p === nothing && return default
    cur = p
  end
end

Base.haskey(d::VarDict, k::AbstractString) = get(d, k, missing) !== missing
Base.getindex(d::VarDict, k::AbstractString) = (v = get(d, k, missing); v === missing ? throw(KeyError(k)) : v::String)

function _vardict_set!(d::VarDict, k::String, v::Union{String,Nothing})
  b = d.big
  if b !== nothing
    b[k] = v
    return d
  end
  sm = d.small
  @inbounds for i in 1:length(sm)
    if sm[i].first == k
      sm[i] = k => v
      return d
    end
  end
  if length(sm) >= 12
    nb = Dict{String,Union{String,Nothing}}()
    sizehint!(nb, 24)
    @inbounds for p in sm
      nb[p.first] = p.second
    end
    nb[k] = v
    empty!(sm)
    d.big = nb
  else
    push!(sm, k => v)
  end
  d
end

Base.setindex!(d::VarDict, v::AbstractString, k::AbstractString) = _vardict_set!(d, String(k), String(v))

function Base.delete!(d::VarDict, k::AbstractString)
  if d.parent !== nothing && haskey(d.parent, k)
    return _vardict_set!(d, String(k), nothing)
  end
  b = d.big
  if b !== nothing
    delete!(b, k)
  else
    sm = d.small
    @inbounds for i in 1:length(sm)
      if sm[i].first == k
        deleteat!(sm, i)
        break
      end
    end
  end
  d
end

function _vardict_flatten(d::VarDict)
  out = Dict{String,String}()
  chain = VarDict[]
  cur = d
  while cur !== nothing
    push!(chain, cur)
    cur = cur.parent
  end
  for i in length(chain):-1:1
    c = chain[i]
    if c.big !== nothing
      for (k, v) in c.big
        v === nothing ? delete!(out, k) : (out[k] = v)
      end
    else
      for (k, v) in c.small
        v === nothing ? delete!(out, k) : (out[k] = v)
      end
    end
  end
  out
end

function Base.copy(d::VarDict)
  if d.parent === nothing && d.big === nothing && isempty(d.small)
    return VarDict()
  end
  if d.depth < 8 && (d.big !== nothing || length(d.small) >= 4)
    return VarDict(Pair{String,Union{String,Nothing}}[], nothing, d, d.depth + 1)
  end
  # Flatten ONLY the small delta chain above the nearest large (`big !== nothing`) base,
  # so `:root`'s large custom-property Dict is never copied on deep descendants.
  chain = VarDict[]
  cur = d
  base = nothing
  while cur !== nothing
    if cur.big !== nothing
      base = cur
      break
    end
    push!(chain, cur)
    cur = cur.parent
  end
  if isempty(chain)
    return VarDict(Pair{String,Union{String,Nothing}}[], nothing, d, d.depth + 1)
  end
  out = Pair{String,Union{String,Nothing}}[]
  for i in length(chain):-1:1
    @inbounds for (k, v) in chain[i].small
      replaced = false
      for j in 1:length(out)
        if out[j].first == k
          out[j] = k => v
          replaced = true
          break
        end
      end
      replaced || push!(out, k => v)
    end
  end
  bdepth = base === nothing ? 0 : base.depth + 1
  if length(out) > 12
    nb = Dict{String,Union{String,Nothing}}()
    sizehint!(nb, length(out) + 8)
    for (k, v) in out
      nb[k] = v
    end
    return VarDict(Pair{String,Union{String,Nothing}}[], nb, base, bdepth)
  end
  VarDict(out, nothing, base, bdepth)
end

function Base.merge(a::Dict{String,String}, b::VarDict)
  flat = copy(a)
  for (k, v) in _vardict_flatten(b)
    flat[k] = v
  end
  nb = Dict{String,Union{String,Nothing}}()
  sizehint!(nb, length(flat))
  for (k, v) in flat
    nb[k] = v
  end
  VarDict(Pair{String,Union{String,Nothing}}[], nb, nothing, 0)
end

Base.isempty(d::VarDict) = (d.parent === nothing && d.big === nothing && isempty(d.small)) || isempty(_vardict_flatten(d))
Base.length(d::VarDict) = (d.parent === nothing && d.big === nothing) ? length(d.small) : length(_vardict_flatten(d))
function Base.iterate(d::VarDict)
  flat = _vardict_flatten(d)
  res = iterate(flat)
  res === nothing ? nothing : (res[1], (flat, res[2]))
end
function Base.iterate(::VarDict, state)
  flat, st = state
  res = iterate(flat, st)
  res === nothing ? nothing : (res[1], (flat, res[2]))
end

const NO_VARS = VarDict()
const ONE_REPEAT = [(:repeat, :repeat)]
const ONE_PLACE = [(ZERO, ZERO)]
const ONE_SIZE = Any[:auto]
const ONE_CLIP = [:border]
const ONE_ORIGIN = [:padding]
# No z-index
const NO_Z = typemin(Int)

# --- a style ------------------------------------------------------------------------------

const Sides{T} = NTuple{4,T}   # the top, the right, the bottom and the left
sides(x) = (x, x, x, x)

"How an element looks. Fields are grouped by alignment so `sizeof(Style)` stays below Julia's 2032-byte GC small-pool cutoff. What a child gets from its parent is listed in `INHERITED`."
Base.@kwdef mutable struct Style
  # --- 8-byte aligned fields (non-inherited) ---
  display::Symbol = :inline
  position::Symbol = :static                    # :static, :relative, :absolute, :fixed or :sticky
  float::Symbol = :none
  clear::Symbol = :none
  opacity::Float64 = 1.0
  overflow::Symbol = :visible
  width::Len = AUTO
  height::Len = AUTO
  minwidth::Len = AUTO                          # `auto` is nothing, but for a thing in a flex box, where it's as narrow as the content can be
  minheight::Len = AUTO
  maxwidth::Len = AUTO                          # `auto` for none
  maxheight::Len = AUTO
  aspect::Tuple{Float64,Bool} = (NaN, false)    # the width over the height, and whether a picture's own shape comes first
  margin::Sides{Len} = sides(ZERO)
  padding::Sides{Len} = sides(ZERO)
  border::Sides{Len} = sides(Len(3))            # how thick each line is. It's nothing while its style is :none.
  borderstyle::Sides{Symbol} = sides(:none)
  bordercolor::Sides{UInt32} = sides(CURRENT)
  borderimage::String = ""
  radius::Sides{Len} = sides(ZERO)              # of the top left corner, the top right, the bottom right and the bottom left: how far across
  radiusv::Sides{Len} = sides(ZERO)             # and how far down
  inset::Sides{Len} = sides(AUTO)               # top, right, bottom and left, for an element with a position
  zindex::Int = NO_Z
  image::Vector{String} = NO_STRINGS            # the background's pictures, the top one first: each a `url(...)` or a gradient, as it's written
  repeat::Vector{Tuple{Symbol,Symbol}} = ONE_REPEAT   # for each picture, across and down: :repeat, :no_repeat, :space or :round
  bgposition::Vector{Tuple{Len,Len}} = ONE_PLACE
  bgsize::Vector{Any} = ONE_SIZE                # for each: :auto, :cover, :contain, or the width and the height
  bgclip::Vector{Symbol} = ONE_CLIP             # for each: :border, :padding, :content or :text
  bgorigin::Vector{Symbol} = ONE_ORIGIN
  valign::Tuple{Symbol,Len} = (:baseline, ZERO)
  decostyle::Symbol = :solid
  decothick::Len = AUTO
  tablelayout::Symbol = :auto
  shadow::Vector{Shade} = NO_SHADES
  outline::Len = Len(3)                         # the line round the box, outside its border
  outlinestyle::Symbol = :none
  outlineoffset::Len = ZERO
  # A flex box and what's in one
  flexdir::Symbol = :row
  flexwrap::Symbol = :nowrap
  justify::Symbol = :normal                     # justify-content
  alignitems::Symbol = :normal
  aligncontent::Symbol = :normal
  justifyitems::Symbol = :normal
  alignself::Symbol = :auto
  justifyself::Symbol = :auto
  grow::Float64 = 0.0
  shrink::Float64 = 1.0
  basis::Len = AUTO
  order::Int = 0
  gap::Tuple{Len,Len} = (AUTO, AUTO)            # between rows and between columns. `auto` is the usual gap.
  # A grid and what's in one
  gridcols::Template = NO_TEMPLATE
  gridrows::Template = NO_TEMPLATE
  autocols::Vector{Track} = NO_TRACKS
  autorows::Vector{Track} = NO_TRACKS
  autoflow::Symbol = :row                       # :row, :column, :row_dense or :column_dense
  gridareas::Vector{Vector{String}} = NO_AREAS
  gridplace::Sides{Any} = sides(:auto)          # the row it starts at, the column it starts at, the row it ends at and the column: a line, (:span, n), a name or :auto
  # Columns of text
  colcount::Int = 0
  colwidth::Len = AUTO
  colrule::Len = Len(3)
  colrulestyle::Symbol = :none
  # A picture's place in its box
  objectfit::Symbol = :fill
  objectat::Tuple{Len,Len} = (percent(0.5), percent(0.5))
  # What changes how the box is drawn
  transform::Vector{Turn} = NO_TURNS
  translate::Vector{Turn} = NO_TURNS
  rotate::Vector{Turn} = NO_TURNS
  scale::Vector{Turn} = NO_TURNS
  origin::Tuple{Len,Len} = (percent(0.5), percent(0.5))
  filter::Vector{Effect} = NO_EFFECTS
  blend::Symbol = :normal
  clippath::String = ""
  mask::String = ""
  # What a part of an element (`::before`) holds, and the counters
  content::String = ""
  counterreset::String = ""
  counterincrement::String = ""
  counterset::String = ""
  textoverflow::Symbol = :clip
  lineclamp::Int = 0
  appearance::Symbol = :auto
  container::Symbol = :none                     # :none, :inline_size or :size: rules can ask how big it is
  containername::String = ""
  # --- 8-byte aligned fields (inherited) ---
  family::Vector{String} = NO_STRINGS
  size::Float64 = 16.0
  sizeword::Int = 4                             # which word the size comes from, 1 for xx-small to 8 for xxx-large, or 0 for none
  weight::Int = 400
  stretch::Float64 = 100.0                      # how wide its letters are, in percent of the font's normal width: `font-stretch`
  lineheight::Tuple{Symbol,Float64} = (:normal, 0.0)   # :normal, :number (so many font sizes) or :px
  align::Symbol = :start                        # :start, :end, :left, :right, :center, :justify, and :wk_left, :wk_center, :wk_right, which move blocks too
  alignlast::Symbol = :auto
  direction::Symbol = :ltr
  textcase::Symbol = :none                      # text-transform
  letterspacing::Len = ZERO
  wordspacing::Len = ZERO
  whitespace::Symbol = :normal                  # :normal, :nowrap, :pre, :pre_wrap or :pre_line
  textwrap::Symbol = :auto                      # :auto, :balance for lines of about one length, or :pretty for lines that WebKit picks for the whole paragraph
  tabsize::Float64 = 8.0
  indent::Len = ZERO
  wrap::Symbol = :normal                        # :normal, :break_word (a long word breaks to fit), :anywhere (and its box can be that narrow) or :all (any word breaks)
  cellspacing::Tuple{Float64,Float64} = (0.0, 0.0)
  listtype::Symbol = :disc
  listtext::String = ""                         # what a list item shows before it, when the page gives the words
  listimage::String = ""
  quotes::String = "auto"
  textshadow::Vector{Shade} = NO_SHADES
  stroke::Len = ZERO                            # the line round each letter
  underoffset::Len = AUTO
  rendering::Symbol = :auto                     # :auto or :pixelated: how a picture is made bigger
  linestyle::Symbol = :solid
  linethick::Float64 = 0.0                      # 0 for as thick as the font says
  vars::VarDict = NO_VARS                       # the page's variables (`--x`), and how an SVG shape is drawn (`fill`, `stroke`)
  # --- 4-byte aligned fields (packed together) ---
  background::UInt32 = 0x00000000
  decocolor::UInt32 = CURRENT
  outlinecolor::UInt32 = CURRENT
  colrulecolor::UInt32 = CURRENT
  color::UInt32 = 0xff000000
  strokecolor::UInt32 = CURRENT
  textfill::UInt32 = CURRENT                    # the colour inside each letter, when it isn't the text's colour
  accent::UInt32 = 0x00000000                   # the colour of a ticked box, or nothing for the system's
  linecolor::UInt32 = 0xff000000
  # --- 1-byte aligned fields (packed together) ---
  decoration::UInt8 = 0x00                      # the lines that this element asks for: 1 under, 2 through, 4 over
  lines::UInt8 = 0x00                           # the lines that its text is drawn with, from this element and the ones round it
  borderbox::Bool = false                       # the width and the height are of the border, not of the content
  loose::Tuple{Bool,Bool} = (false, false)      # its top and its bottom margin are the ones that a browser gives its tag, which a page with no doctype drops at the edge of a cell
  isolate::Bool = false
  visible::Bool = true
  sizefixed::Bool = false                       # the size comes from a length like 16px or 1rem, given here or in a parent
  italic::Bool = false
  smallcaps::Bool = false
  collapse::Bool = false                        # the borders of a table's cells are one line
  emptycells::Bool = true
  listinside::Bool = false
  captionbottom::Bool = false
end

const INHERITED = (:visible, :color, :family, :size, :sizeword, :sizefixed, :weight, :italic, :stretch, :smallcaps, :lineheight, :align, :alignlast, :direction, :textcase,
                   :letterspacing, :wordspacing, :whitespace, :textwrap, :tabsize, :indent, :wrap, :collapse, :cellspacing, :emptycells, :listtype,
                   :listtext, :listimage, :listinside, :captionbottom, :quotes, :textshadow, :stroke, :strokecolor, :textfill, :underoffset,
                   :rendering, :accent, :lines, :linecolor, :linestyle, :linethick, :vars)
const DEFAULT = Style()

# The style that a child of an element with the style `parent` starts with. It's written out field by field, which is much
# quicker than a loop over the names of the fields.
@eval begin
  "The style that a child of an element with the style `parent` starts with"
  child(parent::Style) = begin
    s = Style()
    $((:(s.$f = parent.$f) for f in INHERITED)...)
    s
  end
end

"How thick the border of side `i` is, in px"
border(s::Style, i) = s.borderstyle[i] in (:none, :hidden) ? 0.0 : s.border[i].px

"How tall a line of text is, for a font whose own line is `normal` px tall"
lineheight(s::Style, normal) = s.lineheight[1] == :normal ? Float64(normal) : s.lineheight[1] == :number ? s.lineheight[2] * s.size : s.lineheight[2]

# --- what each property takes -------------------------------------------------------------

const PARENT_DEP = Set(["box-shadow", "text-shadow", "filter", "tab-size", "font-size", "font-weight"])
const STYLE_FIELDS = fieldnames(Style)
const FIELD_IDS = Dict{Symbol,Int}(f => i for (i, f) in enumerate(STYLE_FIELDS))

struct Prop
  field::Symbol
  fid::Int           # 1..fieldcount(Style) for zero-dispatch binary-search field access
  side::Int          # which of the four sides, or 0 for the whole field
  inherited::Bool    # true when `field in INHERITED`
  parent_dep::Bool   # true when `read` depends on `parent::Style`
  read::Function     # (value in lower case, value, Context, parent's Style) → what the field takes, or nothing
  get::Function      # (Style) → what the field holds
  set::Function      # (Style, value) → gives the field the value
end

const PROPS = Dict{String,Prop}()
# A function for each field that reads it, and one that gives it a value: these are quicker than a field that's named when the page is read
const GETTERS = Dict{Symbol,Function}(f => @eval(s::Style -> s.$f) for f in STYLE_FIELDS)
const SETTERS = Dict{Symbol,Function}(f => @eval((s::Style, v) -> (s.$f = v)) for f in STYLE_FIELDS)
prop!(read, name, field, side=0) = PROPS[name] = Prop(field, FIELD_IDS[field], side, field in INHERITED, name in PARENT_DEP, read, GETTERS[field], SETTERS[field])
"A property that takes one of `words`. Each is the symbol of its name, or what it's paired with."
words!(name, field, words...) = begin
  table = Dict{String,Any}(w isa Pair ? w : w => Symbol(replace(w, '-' => '_')) for w in words)
  prop!((v, _, _, _) -> get(table, v, nothing), name, field)
end

"`v` cut at its spaces, with what's in brackets or quotes kept whole"
terms(v) = filter(!isempty, strip.(pieces(replace(v, r"\s+" => " "), ' ')))

const SIDE_NAMES = ("top", "right", "bottom", "left")
const DISPLAYS = Dict("inline" => :inline, "block" => :block, "inline-block" => :inline_block, "none" => :none, "list-item" => :list_item,
  "table" => :table, "inline-table" => :inline_table, "table-row" => :table_row, "table-cell" => :table_cell, "table-row-group" => :table_row_group,
  "table-header-group" => :table_header_group, "table-footer-group" => :table_footer_group, "table-column" => :table_column,
  "table-column-group" => :table_column_group, "table-caption" => :table_caption, "flex" => :flex, "inline-flex" => :inline_flex,
  "grid" => :grid, "inline-grid" => :inline_grid, "flow-root" => :flow_root, "contents" => :contents, "-webkit-box" => :old_box,
  "-webkit-inline-box" => :inline_flex, "-webkit-flex" => :flex, "-webkit-inline-flex" => :inline_flex, "-ms-flexbox" => :flex, "-ms-grid" => :grid,
  "block flow" => :block, "inline flow" => :inline, "block flow-root" => :flow_root, "inline flow-root" => :inline_block, "block flex" => :flex,
  "inline flex" => :inline_flex, "block grid" => :grid, "inline grid" => :inline_grid, "ruby" => :inline, "ruby-text" => :inline, "math" => :inline,
  "run-in" => :inline)
prop!((v, _, _, _) -> get(DISPLAYS, v, nothing), "display", :display)
words!("position", :position, "static", "relative", "absolute", "fixed", "sticky", "-webkit-sticky" => :sticky)
words!("float", :float, "none", "left", "right", "inline-start" => :left, "inline-end" => :right)
words!("clear", :clear, "none", "left", "right", "both", "inline-start" => :left, "inline-end" => :right)
# What overflows is cut off when it's cut off across or down: `overflow: hidden auto` says each
prop!("overflow", :overflow) do v, _, _, _
  ws = split(v)
  (isempty(ws) || length(ws) > 2 || !all(w -> w in ("visible", "hidden", "clip", "scroll", "auto", "overlay"), ws)) && return nothing
  all(==("visible"), ws) ? :visible : any(w -> w in ("hidden", "scroll", "auto", "overlay"), ws) ? :hidden : :clip
end
words!("box-sizing", :borderbox, "border-box" => true, "content-box" => false)
words!("visibility", :visible, "visible" => true, "hidden" => false, "collapse" => false)
words!("table-layout", :tablelayout, "auto", "fixed")
words!("font-style", :italic, "normal" => false, "italic" => true, "oblique" => true)
words!("text-align", :align, "start", "end", "left", "right", "center", "justify", "-webkit-left" => :wk_left, "-webkit-right" => :wk_right,
       "-webkit-center" => :wk_center, "-moz-center" => :wk_center, "-moz-left" => :wk_left, "-moz-right" => :wk_right, "match-parent" => :start,
       "-webkit-match-parent" => :start, "justify-all" => :justify)
words!("text-align-last", :alignlast, "auto", "start", "end", "left", "right", "center", "justify")
words!("direction", :direction, "ltr", "rtl")
words!("text-transform", :textcase, "none", "uppercase", "lowercase", "capitalize", "full-width" => :none, "full-size-kana" => :none)
words!("white-space", :whitespace, "normal", "nowrap", "pre", "pre-wrap", "pre-line", "break-spaces" => :pre_wrap, "-webkit-nowrap" => :nowrap)
words!("white-space-collapse", :whitespace, "collapse" => :normal, "preserve" => :pre_wrap, "preserve-breaks" => :pre_line, "break-spaces" => :pre_wrap,
       "preserve-spaces" => :pre_wrap)
words!("text-wrap-style", :textwrap, "auto", "balance", "pretty", "stable" => :auto)
words!("border-collapse", :collapse, "collapse" => true, "separate" => false)
words!("empty-cells", :emptycells, "show" => true, "hide" => false)
words!("list-style-position", :listinside, "inside" => true, "outside" => false)
words!("caption-side", :captionbottom, "bottom" => true, "top" => false, "block-end" => true, "block-start" => false)
const LIST_TYPES = Dict{String,Symbol}(w => Symbol(replace(w, '-' => '_')) for w in
  ("disc", "circle", "square", "decimal", "none", "lower-alpha", "upper-alpha", "lower-roman", "upper-roman", "lower-greek", "decimal-leading-zero",
   "disclosure-open", "disclosure-closed"))
merge!(LIST_TYPES, Dict("lower-latin" => :lower_alpha, "upper-latin" => :upper_alpha))
prop!("list-style-type", :listtype) do v, _, _, _
  haskey(LIST_TYPES, v) && return LIST_TYPES[v]
  # Words in quotes are shown as they are. Any other way to count is 1, 2, 3.
  startswith(v, '"') || startswith(v, '\'') ? :text : occursin(r"^[a-z-]+$", v) ? :decimal : nothing
end
words!("overflow-wrap", :wrap, "normal", "break-word", "anywhere")
words!("word-wrap", :wrap, "normal", "break-word", "anywhere")
words!("word-break", :wrap, "normal", "break-all" => :all, "break-word" => :anywhere, "keep-all" => :normal, "auto-phrase" => :normal)
words!("line-break", :wrap, "anywhere" => :anywhere)
words!("flex-direction", :flexdir, "row", "row-reverse", "column", "column-reverse")
words!("flex-wrap", :flexwrap, "nowrap", "wrap", "wrap-reverse")
words!("object-fit", :objectfit, "fill", "contain", "cover", "none", "scale-down")
words!("text-overflow", :textoverflow, "clip", "ellipsis")
words!("isolation", :isolate, "isolate" => true, "auto" => false)
words!("image-rendering", :rendering, "auto", "pixelated", "crisp-edges" => :pixelated, "-webkit-optimize-contrast" => :auto, "smooth" => :auto,
       "high-quality" => :auto, "optimizequality" => :auto, "optimizespeed" => :pixelated)
words!("mix-blend-mode", :blend, "normal", "multiply", "screen", "overlay", "darken", "lighten", "color-dodge", "color-burn", "hard-light", "soft-light",
       "difference", "exclusion", "hue", "saturation", "color", "luminosity", "plus-lighter" => :plus, "plus-darker" => :multiply)
words!("text-decoration-style", :decostyle, "solid", "double", "dotted", "dashed", "wavy")
words!("column-rule-style", :colrulestyle, "none", "hidden" => :none, "solid", "dashed", "dotted", "double", "groove" => :solid, "ridge" => :solid,
       "inset" => :solid, "outset" => :solid)
words!("container-type", :container, "normal" => :none, "size", "inline-size", "scroll-state" => :none)
words!("grid-auto-flow", :autoflow, "row", "column", "dense" => :row_dense, "row dense" => :row_dense, "column dense" => :column_dense,
       "dense row" => :row_dense, "dense column" => :column_dense)
prop!((v, _, _, _) -> v == "none" ? :none : occursin(r"^[a-z-]+$", v) ? :auto : nothing, "appearance", :appearance)
prop!((v, raw, _, _) -> v == "none" ? "" : String(strip(raw)), "container-name", :containername)

prop!((v, _, c, _) -> (x = endswith(v, '%') ? (y = tryparse(Float64, chop(v)); y === nothing ? nothing : y / 100) : number(v, c)) === nothing ? nothing : clamp(x, 0, 1), "opacity", :opacity)
prop!((v, _, c, _) -> v == "auto" ? NO_Z : (x = number(v, c)) === nothing ? nothing : round(Int, x), "z-index", :zindex)
prop!((v, _, c, _) -> (x = number(v, c)) === nothing ? nothing : round(Int, x), "order", :order)
prop!((v, _, c, _) -> (x = number(v, c)) === nothing || x < 0 ? nothing : x, "flex-grow", :grow)
prop!((v, _, c, _) -> (x = number(v, c)) === nothing || x < 0 ? nothing : x, "flex-shrink", :shrink)

# The words that a width can be in place of a length
const WIDTH_WORDS = Dict("min-content" => :min_content, "max-content" => :max_content, "fit-content" => :fit_content, "-webkit-fit-content" => :fit_content,
                         "-moz-fit-content" => :fit_content, "-webkit-min-content" => :min_content, "-webkit-max-content" => :max_content,
                         "-moz-min-content" => :min_content, "-moz-max-content" => :max_content, "stretch" => :stretch, "-webkit-fill-available" => :stretch,
                         "-moz-available" => :stretch, "fill-available" => :stretch, "intrinsic" => :max_content, "min-intrinsic" => :min_content)
"A width: a length, `auto`, or a word like `min-content`. `fit-content(200px)` is the length with the word."
extent(v, c) = begin
  haskey(WIDTH_WORDS, v) && return word(WIDTH_WORDS[v])
  if startswith(v, "fit-content(") && endswith(v, ")")
    l = size_len(v[13:end-1], c)
    return l === nothing ? nothing : Len(l.px, l.pct, l.em, false, :fit_limit, nothing)
  end
  box_len(v, c)
end
prop!((v, _, c, _) -> extent(v, c), "width", :width)
# A height that's a word is as tall as the content, which `auto` is too
prop!((v, _, c, _) -> haskey(WIDTH_WORDS, v) || startswith(v, "fit-content(") ? AUTO : box_len(v, c), "height", :height)
prop!((v, _, c, _) -> v == "auto" ? AUTO : extent(v, c), "min-width", :minwidth)
prop!((v, _, c, _) -> v == "auto" || haskey(WIDTH_WORDS, v) ? AUTO : size_len(v, c), "min-height", :minheight)
prop!((v, _, c, _) -> v == "none" ? AUTO : extent(v, c), "max-width", :maxwidth)
prop!((v, _, c, _) -> v == "none" || haskey(WIDTH_WORDS, v) ? AUTO : size_len(v, c), "max-height", :maxheight)
prop!((v, _, c, _) -> v == "content" ? word(:content) : extent(v, c), "flex-basis", :basis)
prop!("aspect-ratio", :aspect) do v, _, c, _
  v == "auto" && return (NaN, false)
  own = occursin(r"(^|\s)auto(\s|$)", v)
  parts = split(strip(replace(v, r"(^|\s)auto(\s|$)" => " ")), '/')
  a = number(strip(parts[1]), c)
  b = length(parts) > 1 ? number(strip(parts[2]), c) : 1.0
  a === nothing || b === nothing || a <= 0 || b <= 0 ? nothing : (a / b, own)
end

const THICK = Dict("thin" => Len(1), "medium" => Len(3), "thick" => Len(5))
const LINES = Dict(w => Symbol(w) for w in ("none", "hidden", "solid", "dashed", "dotted", "double", "groove", "ridge", "inset", "outset"))
thick(v, c) = haskey(THICK, v) ? THICK[v] : size_len(v, c; percent=false)
for (i, side) in enumerate(SIDE_NAMES)
  prop!((v, _, c, _) -> len(v, c), "margin-$side", :margin, i)
  prop!((v, _, c, _) -> size_len(v, c), "padding-$side", :padding, i)
  prop!((v, _, c, _) -> thick(v, c), "border-$side-width", :border, i)
  prop!((v, _, _, _) -> get(LINES, v, nothing), "border-$side-style", :borderstyle, i)
  prop!((v, _, _, _) -> paint(v), "border-$side-color", :bordercolor, i)
  prop!((v, _, c, _) -> len(v, c), side, :inset, i)
end
for (i, corner) in enumerate(("top-left", "top-right", "bottom-right", "bottom-left"))
  prop!((v, _, c, _) -> size_len(v, c), "border-$corner-radius-x", :radius, i)
  prop!((v, _, c, _) -> size_len(v, c), "border-$corner-radius-y", :radiusv, i)
end
prop!((v, raw, _, _) -> v == "none" ? "" : String(strip(raw)), "border-image", :borderimage)
prop!((v, raw, _, _) -> v == "none" ? "" : String(strip(raw)), "border-image-source", :borderimage)
prop!((v, _, c, _) -> thick(v, c), "outline-width", :outline)
prop!((v, _, _, _) -> v == "auto" ? :solid : get(LINES, v, nothing), "outline-style", :outlinestyle)
prop!((v, _, _, _) -> v == "invert" ? CURRENT : paint(v), "outline-color", :outlinecolor)
prop!((v, _, c, _) -> (l = len(v, c; percent=false)) === nothing || l.auto ? nothing : l, "outline-offset", :outlineoffset)
prop!((v, _, c, _) -> thick(v, c), "column-rule-width", :colrule)
prop!((v, _, _, _) -> paint(v), "column-rule-color", :colrulecolor)
prop!((v, _, c, _) -> v == "auto" ? 0 : (x = number(v, c)) === nothing || x < 1 ? nothing : round(Int, x), "column-count", :colcount)
prop!((v, _, c, _) -> v == "auto" ? AUTO : size_len(v, c; percent=false), "column-width", :colwidth)
prop!((v, _, c, _) -> v == "normal" ? AUTO : size_len(v, c), "row-gap", :gap, 1)
prop!((v, _, c, _) -> v == "normal" ? AUTO : size_len(v, c), "column-gap", :gap, 2)

prop!((v, _, _, s) -> (x = colour(v)) === :current ? s.color : x, "color", :color)
prop!((v, _, _, _) -> paint(v), "background-color", :background)
prop!((v, _, _, _) -> v == "auto" ? 0x00000000 : paint(v), "accent-color", :accent)
prop!((v, _, _, _) -> paint(v), "text-decoration-color", :decocolor)
prop!((v, _, c, _) -> v in ("auto", "from-font") ? AUTO : size_len(v, c), "text-decoration-thickness", :decothick)
prop!((v, _, c, _) -> v == "auto" ? AUTO : (l = len(v, c)) === nothing ? nothing : l, "text-underline-offset", :underoffset)
prop!((v, _, _, _) -> paint(v), "-webkit-text-fill-color", :textfill)
prop!((v, _, _, _) -> paint(v), "-webkit-text-stroke-color", :strokecolor)
prop!((v, _, c, _) -> thick(v, c), "-webkit-text-stroke-width", :stroke)

"Each part of `v` between two commas that are in no brackets, as `one` reads it, or nothing when it reads one of them as nothing"
several(one, v) = begin
  out = [one(strip(p)) for p in pieces(v, ',')]
  isempty(out) || any(isnothing, out) ? nothing : out
end

"True for a picture that CSS can write: an address or a gradient"
picture(v) = startswith(v, "url(") || occursin("gradient(", v) || startswith(v, "image-set(") || startswith(v, "-webkit-image-set(") || startswith(v, "image(")
prop!("background-image", :image) do v, raw, _, _
  found = several(p -> lowercase(p) == "none" ? "" : picture(lowercase(p)) ? String(p) : nothing, raw)
  found === nothing ? nothing : all(isempty, found) ? NO_STRINGS : Vector{String}(found)
end
const REPEATS = Dict("repeat" => :repeat, "no-repeat" => :no_repeat, "space" => :space, "round" => :round)
prop!("background-repeat", :repeat) do v, _, _, _
  found = several(v) do p
    p == "repeat-x" && return (:repeat, :no_repeat)
    p == "repeat-y" && return (:no_repeat, :repeat)
    ws = split(p)
    length(ws) in (1, 2) && all(w -> haskey(REPEATS, w), ws) ? (REPEATS[ws[1]], REPEATS[ws[end]]) : nothing
  end
  found === nothing ? nothing : Vector{Tuple{Symbol,Symbol}}(found)
end

"Where a picture goes in a box, as `center top` or `right 10px bottom 20%` writes it: how far across and how far down"
place(v, c) = begin
  ws = split(v)
  isempty(ws) && return nothing
  edge(w) = w == "center" ? percent(0.5) : w in ("left", "top") ? ZERO : w in ("right", "bottom") ? percent(1) : nothing
  x = y = nothing
  if length(ws) <= 2
    length(ws) == 1 && (ws = ws[1] in ("top", "bottom") ? ["center", ws[1]] : [ws[1], "center"])
    (ws[1] in ("top", "bottom") || ws[2] in ("left", "right")) && (ws = reverse(ws))
    x = something(edge(ws[1]), Some(len(ws[1], c)))
    y = something(edge(ws[2]), Some(len(ws[2], c)))
  else
    # A side with how far in from it: `right 10px bottom 20%`
    i = 1
    while i <= length(ws)
      w = ws[i]
      off = i < length(ws) && edge(ws[i+1]) === nothing ? len(ws[i+1], c) : nothing
      at = edge(w)
      at === nothing && return nothing
      off === nothing || (at = w in ("right", "bottom") ? percent(1) - off : off; i += 1)
      w in ("left", "right") ? (x = at) : w in ("top", "bottom") ? (y = at) : x === nothing ? (x = at) : (y = at)
      i += 1
    end
    x === nothing && (x = percent(0.5))
    y === nothing && (y = percent(0.5))
  end
  x === nothing || y === nothing || x.auto || y.auto ? nothing : (x, y)
end
prop!((v, _, c, _) -> (found = several(p -> place(p, c), v); found === nothing ? nothing : Vector{Tuple{Len,Len}}(found)), "background-position", :bgposition)
prop!((v, _, c, _) -> place(v, c), "object-position", :objectat)
prop!("transform-origin", :origin) do v, _, c, _
  ws = split(v)
  place(join(ws[1:min(2, length(ws))], " "), c)
end
prop!("background-size", :bgsize) do v, _, c, _
  found = several(v) do p
    p in ("cover", "contain", "auto") && return Symbol(p)
    ws = split(p)
    length(ws) in (1, 2) || return nothing
    w = len(ws[1], c)
    h = length(ws) == 2 ? len(ws[2], c) : AUTO
    w === nothing || h === nothing ? nothing : (w, h)
  end
  found === nothing ? nothing : Vector{Any}(found)
end
const BOXES = Dict("border-box" => :border, "padding-box" => :padding, "content-box" => :content, "text" => :text)
prop!((v, _, _, _) -> (found = several(p -> get(BOXES, p, nothing), v); found === nothing ? nothing : Vector{Symbol}(found)), "background-clip", :bgclip)
prop!((v, _, _, _) -> (found = several(p -> get(BOXES, p, nothing), v); found === nothing ? nothing : Vector{Symbol}(found)), "background-origin", :bgorigin)

prop!("vertical-align", :valign) do v, _, c, _
  v in ("baseline", "top", "middle", "bottom", "sub", "super", "text-top", "text-bottom") && return (Symbol(replace(v, '-' => '_')), ZERO)
  v == "-webkit-baseline-middle" && return (:middle, ZERO)
  l = len(v, c)
  l === nothing || l.auto ? nothing : (:length, l)
end
prop!("text-decoration-line", :decoration) do v, _, _, _
  v == "none" && return 0x00
  bits = 0x00
  for w in split(v)
    bits |= w == "underline" ? 0x01 : w == "line-through" ? 0x02 : w == "overline" ? 0x04 : w in ("blink", "spelling-error", "grammar-error") ? 0x00 : return nothing
  end
  bits
end

"The shadows that `v` writes for a box or for text, where an em is `size` px"
shades(v, c, size) = begin
  lowercase(strip(v)) == "none" && return NO_SHADES
  found = several(v) do one
    nums = Float64[]
    color = CURRENT
    inset = false
    for w in terms(one)
      lw = lowercase(w)
      if lw == "inset"
        inset = true
      elseif (l = len(lw, c; percent=false)) !== nothing && !l.auto
        push!(nums, px(flat(l, size)))
      elseif (x = paint(lw)) !== nothing
        color = x
      else
        return nothing
      end
    end
    length(nums) in 2:4 ? Shade(nums[1], nums[2], max(0.0, get(nums, 3, 0.0)), get(nums, 4, 0.0), color, inset) : nothing
  end
  found === nothing ? nothing : Vector{Shade}(found)
end
prop!((v, raw, c, parent) -> shades(raw, c, parent.size), "box-shadow", :shadow)
prop!((v, raw, c, parent) -> shades(raw, c, parent.size), "text-shadow", :textshadow)

"The words in the brackets of each function of `v`, like `rotate(45deg) scale(2, 3)`: its name, and what's between its commas or spaces"
calls(v) = begin
  out = Tuple{String,Vector{String}}[]
  upto = 0
  for m in eachmatch(r"([a-zA-Z0-9-]+)\(", v)
    # A function in the brackets of another is part of it
    m.offset <= upto && continue
    open = m.offset + ncodeunits(m.match) - 1
    stop = closing(v, open, '(', ')')
    stop > lastindex(v) && break
    upto = stop
    inside = SubString(v, open + 1, prevind(v, stop))
    args = occursin(',', inside) ? [String(strip(a)) for a in pieces(inside, ',')] : [String(a) for a in terms(inside)]
    push!(out, (lowercase(m[1]), args))
  end
  out
end

matrix(a, b, c, d, e, f) = Turn(:matrix, ZERO, ZERO, (a, b, c, d, e, f))
"A turn by `r` radians. It keeps the angle, so that an animation can turn a box all the way round."
spin(r) = Turn(:spin, ZERO, ZERO, (Float64(r), 0.0, 0.0, 0.0, 0.0, 0.0))

"The steps of a `transform`, or nothing when one can't be read. One that turns out of the page is drawn as flat as it would look from the front."
turns(v, c) = begin
  lowercase(strip(v)) == "none" && return NO_TURNS
  out = Turn[]
  l(a) = (x = len(lowercase(a), c; bare=true); x === nothing || x.auto ? nothing : x)
  n(a) = number(lowercase(a), c)
  an(a) = (x = angle(a); x !== nothing ? x : (y = math(a, c); y isa Float64 ? y : nothing))
  for (name, args) in calls(v)
    isempty(args) && return nothing
    step = if name == "translate" || name == "translate3d"
      x, y = l(args[1]), length(args) > 1 ? l(args[2]) : ZERO
      x === nothing || y === nothing ? nothing : Turn(:move, x, y, (0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    elseif name == "translatex"
      (x = l(args[1])) === nothing ? nothing : Turn(:move, x, ZERO, (0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    elseif name == "translatey"
      (y = l(args[1])) === nothing ? nothing : Turn(:move, ZERO, y, (0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    elseif name == "scale" || name == "scale3d"
      a = endswith(args[1], '%') ? something(tryparse(Float64, chop(args[1])), NaN) / 100 : n(args[1])
      b = length(args) > 1 ? (endswith(args[2], '%') ? something(tryparse(Float64, chop(args[2])), NaN) / 100 : n(args[2])) : a
      a === nothing || b === nothing ? nothing : matrix(a, 0.0, 0.0, b, 0.0, 0.0)
    elseif name == "scalex"
      (a = n(args[1])) === nothing ? nothing : matrix(a, 0.0, 0.0, 1.0, 0.0, 0.0)
    elseif name == "scaley"
      (a = n(args[1])) === nothing ? nothing : matrix(1.0, 0.0, 0.0, a, 0.0, 0.0)
    elseif name in ("rotate", "rotatez")
      (r = an(args[1])) === nothing ? nothing : spin(r)
    elseif name == "rotate3d" && length(args) == 4
      r = an(args[4])
      axis = (n(args[1]), n(args[2]), n(args[3]))
      r === nothing || any(isnothing, axis) ? nothing : axis[3] != 0 && axis[1] == 0 && axis[2] == 0 ? spin(r * sign(axis[3])) :
        matrix(axis[2] != 0 ? cos(r) : 1.0, 0.0, 0.0, axis[1] != 0 ? cos(r) : 1.0, 0.0, 0.0)
    elseif name == "rotatex"
      (r = an(args[1])) === nothing ? nothing : matrix(1.0, 0.0, 0.0, cos(r), 0.0, 0.0)
    elseif name == "rotatey"
      (r = an(args[1])) === nothing ? nothing : matrix(cos(r), 0.0, 0.0, 1.0, 0.0, 0.0)
    elseif name == "skew"
      a, b = an(args[1]), length(args) > 1 ? an(args[2]) : 0.0
      a === nothing || b === nothing ? nothing : matrix(1.0, tan(b), tan(a), 1.0, 0.0, 0.0)
    elseif name == "skewx"
      (a = an(args[1])) === nothing ? nothing : matrix(1.0, 0.0, tan(a), 1.0, 0.0, 0.0)
    elseif name == "skewy"
      (a = an(args[1])) === nothing ? nothing : matrix(1.0, tan(a), 0.0, 1.0, 0.0, 0.0)
    elseif name == "matrix" && length(args) == 6
      m = map(n, args)
      any(isnothing, m) ? nothing : matrix(m...)
    elseif name == "matrix3d" && length(args) == 16
      m = map(n, args)
      any(isnothing, m) ? nothing : matrix(m[1], m[2], m[5], m[6], m[13], m[14])
    elseif name in ("translatez", "scalez", "perspective")
      continue
    else
      nothing
    end
    step === nothing && return nothing
    push!(out, step)
  end
  out
end
prop!((v, raw, c, _) -> turns(raw, c), "transform", :transform)
prop!("translate", :translate) do v, _, c, _
  v == "none" && return NO_TURNS
  ws = split(v)
  turns("translate(" * join(ws[1:min(2, length(ws))], ", ") * ")", c)
end
prop!("rotate", :rotate) do v, _, c, _
  v == "none" && return NO_TURNS
  ws = split(v)
  length(ws) == 1 ? turns("rotate($(ws[1]))", c) : length(ws) == 2 && ws[1] in ("x", "y", "z") ? turns("rotate$(ws[1])($(ws[2]))", c) :
  length(ws) == 2 && ws[2] in ("x", "y", "z") ? turns("rotate$(ws[2])($(ws[1]))", c) : length(ws) == 4 ? turns("rotate3d(" * join(ws, ", ") * ")", c) : nothing
end
prop!("scale", :scale) do v, _, c, _
  v == "none" && return NO_TURNS
  ws = split(v)
  turns("scale(" * join(ws[1:min(2, length(ws))], ", ") * ")", c)
end

prop!("filter", :filter) do v, raw, c, parent
  v == "none" && return NO_EFFECTS
  out = Effect[]
  for (name, args) in calls(raw)
    amount(default) = isempty(args) ? default : endswith(args[1], '%') ? something(tryparse(Float64, chop(args[1])), NaN) / 100 : something(number(lowercase(args[1]), c), NaN)
    e = if name == "blur"
      l = isempty(args) ? ZERO : len(lowercase(args[1]), c; percent=false)
      l === nothing ? nothing : Effect(:blur, px(flat(l, parent.size)), 0.0, 0.0, 0x00000000)
    elseif name in ("brightness", "contrast", "grayscale", "invert", "opacity", "saturate", "sepia")
      x = amount(1.0)
      isnan(x) ? nothing : Effect(Symbol(name), max(0.0, x), 0.0, 0.0, 0x00000000)
    elseif name == "hue-rotate"
      r = isempty(args) ? 0.0 : angle(args[1])
      r === nothing ? nothing : Effect(:hue, r, 0.0, 0.0, 0x00000000)
    elseif name == "drop-shadow"
      found = shades(join(args, " "), c, parent.size)
      found === nothing || isempty(found) ? nothing : Effect(:shadow, found[1].dx, found[1].dy, found[1].blur, found[1].color)
    elseif name == "url"
      continue
    else
      nothing
    end
    e === nothing && return nothing
    push!(out, e)
  end
  out
end
prop!((v, raw, _, _) -> v == "none" ? "" : String(strip(raw)), "clip-path", :clippath)
prop!("mask-image", :mask) do v, raw, _, _
  v == "none" && return ""
  first = strip(pieces(raw, ',')[1])
  picture(lowercase(first)) ? String(first) : nothing
end

prop!((v, raw, _, _) -> String(strip(raw)), "content", :content)
prop!((v, raw, _, _) -> v == "none" ? "" : String(strip(raw)), "counter-reset", :counterreset)
prop!((v, raw, _, _) -> v == "none" ? "" : String(strip(raw)), "counter-increment", :counterincrement)
prop!((v, raw, _, _) -> v == "none" ? "" : String(strip(raw)), "counter-set", :counterset)
prop!((v, raw, _, _) -> String(strip(raw)), "quotes", :quotes)
prop!((v, raw, _, _) -> v == "none" ? "" : startswith(v, "url(") ? String(strip(raw)) : nothing, "list-style-image", :listimage)
prop!((v, _, c, _) -> v == "none" ? 0 : (x = number(v, c)) === nothing || x < 1 ? nothing : round(Int, x), "-webkit-line-clamp", :lineclamp)
prop!((v, _, c, _) -> v == "none" ? 0 : (x = number(first(split(v)), c)) === nothing || x < 1 ? nothing : round(Int, x), "line-clamp", :lineclamp)
prop!("tab-size", :tabsize) do v, _, c, parent
  (x = number(v, c)) !== nothing && return max(0.0, x)
  l = size_len(v, c; percent=false)
  l === nothing ? nothing : px(flat(l, parent.size)) / max(1.0, parent.size / 4)
end
prop!("font-variant-caps", :smallcaps) do v, _, _, _
  v in ("small-caps", "all-small-caps", "petite-caps", "all-petite-caps") ? true : v in ("normal", "unicase", "titling-caps") ? false : nothing
end
prop!((v, _, _, _) -> occursin("small-caps", v) ? true : false, "font-variant", :smallcaps)

const GENERIC = ("serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui", "ui-sans-serif", "ui-serif", "ui-monospace", "ui-rounded", "math",
                 "emoji", "fangsong")
prop!("font-family", :family) do v, raw, _, _
  names = [String(strip(strip(n), ['"', '\''])) for n in pieces(raw, ',')]
  names = filter(!isempty, map(n -> lowercase(n) in GENERIC ? lowercase(n) : n, names))
  isempty(names) ? nothing : names
end
const SIZES = Dict("xx-small" => 9.0, "x-small" => 10.0, "small" => 13.0, "medium" => 16.0, "large" => 18.0, "x-large" => 24.0, "xx-large" => 32.0,
                   "xxx-large" => 48.0, "-webkit-xxx-large" => 48.0)
const SIZE_WORDS = ("xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large")
# What each of those words is in px, as WebKit has them: for most fonts, and for `monospace`, which is drawn smaller
const WORD_SIZES = (9.0, 10.0, 13.0, 16.0, 18.0, 24.0, 32.0, 48.0)
const MONO_SIZES = (9.0, 10.0, 12.0, 13.0, 16.0, 20.0, 26.0, 39.0)

"""
How the font size `v` of an element whose parent has the style `parent` is
given: which word it comes from (0 for none), and whether it comes from a
length like 16px. A size in em or percent, or `larger`, is as fixed as its
parent's. That's what decides whether `monospace` is drawn smaller.
"""
size_kind(v, parent) = begin
  v in ("inherit", "unset", "math") && return (parent.sizeword, parent.sizefixed)
  v in ("initial", "revert", "revert-layer") && return (4, false)
  v == "-webkit-xxx-large" && return (8, false)
  i = findfirst(==(v), SIZE_WORDS)
  i === nothing || return (i, false)
  v in ("larger", "smaller") || occursin(r"^[0-9.]+(em|ex|ch|%)$", v) ? (0, parent.sizefixed) : (0, true)
end

"True for text whose only font is `monospace`"
monospaced(s) = length(s.family) == 1 && s.family[1] == "monospace"
prop!("font-size", :size) do v, _, c, parent
  haskey(SIZES, v) && return SIZES[v]
  v == "smaller" && return parent.size / 1.2
  v == "larger" && return parent.size * 1.2
  v == "math" && return parent.size
  l = size_len(v, c)
  l === nothing ? nothing : px(flat(l, parent.size), parent.size)
end
# The words of `font-stretch`, and the percent of a normal width that each is
const STRETCHES = Dict("ultra-condensed" => 50.0, "extra-condensed" => 62.5, "condensed" => 75.0, "semi-condensed" => 87.5, "normal" => 100.0,
                       "semi-expanded" => 112.5, "expanded" => 125.0, "extra-expanded" => 150.0, "ultra-expanded" => 200.0)
"The percent of a normal width that `font-stretch: v` says, or nothing"
stretch(v, c=PLAIN) = haskey(STRETCHES, v) ? STRETCHES[v] : endswith(v, '%') && (x = number(chop(v), c)) !== nothing && x >= 0 ? Float64(x) : nothing
prop!((v, _, c, _) -> stretch(v, c), "font-width", :stretch)
prop!("font-weight", :weight) do v, _, c, parent
  v == "normal" ? 400 : v == "bold" ? 700 : v == "bolder" ? (parent.weight < 400 ? 400 : parent.weight < 600 ? 700 : 900) :
  v == "lighter" ? (parent.weight < 600 ? 100 : parent.weight < 800 ? 400 : 700) :
  (x = number(v, c)) !== nothing && 1 <= x <= 1000 ? round(Int, x) : nothing
end
prop!("line-height", :lineheight) do v, _, c, _
  v == "normal" && return (:normal, 0.0)
  (x = number(v, c)) !== nothing && return x >= 0 ? (:number, x) : nothing
  l = size_len(v, c)
  # A percent or an em is of this element's font size, which isn't known yet
  l === nothing ? nothing : l.math !== nothing ? (:px, px(l, 16.0)) : l.pct != 0 || l.em != 0 ? (:em, l.pct + l.em + l.px / 16) : (:px, l.px)
end
spacing(v, c) = v == "normal" ? ZERO : (l = len(v, c)) === nothing || l.auto ? nothing : ispercent(l) ? ZERO : l
prop!((v, _, c, _) -> spacing(v, c), "letter-spacing", :letterspacing)
prop!((v, _, c, _) -> spacing(v, c), "word-spacing", :wordspacing)
prop!((v, _, c, _) -> (l = len(first(terms(v)), c)) === nothing || l.auto ? nothing : l, "text-indent", :indent)
prop!("border-spacing", :cellspacing) do v, _, c, _
  ls = [size_len(w, c; percent=false) for w in split(v)]
  (isempty(ls) || length(ls) > 2 || any(isnothing, ls)) && return nothing
  (ls[1].px, ls[end].px)
end

# How a thing is placed in the room that it has, as `justify-content`, `align-items` and the rest say
const PLACES = Dict("normal" => :normal, "auto" => :auto, "stretch" => :stretch, "center" => :center, "start" => :start, "end" => :end,
                    "flex-start" => :flex_start, "flex-end" => :flex_end, "self-start" => :start, "self-end" => :end, "left" => :start, "right" => :end,
                    "baseline" => :baseline, "space-between" => :space_between, "space-around" => :space_around, "space-evenly" => :space_evenly,
                    "anchor-center" => :center)
placing(v) = begin
  v = strip(replace(v, r"\b(safe|unsafe|legacy|first|last)\b" => ""))
  get(PLACES, v, nothing)
end
for (name, field) in (("justify-content", :justify), ("align-items", :alignitems), ("align-content", :aligncontent), ("justify-items", :justifyitems),
                      ("align-self", :alignself), ("justify-self", :justifyself))
  prop!((v, _, _, _) -> placing(v), name, field)
end

# --- grids --------------------------------------------------------------------------------

"How big a track of a grid can be, as `1fr`, `200px`, `auto` or `min-content` writes it, or nothing"
track_size(v, c) = begin
  v == "auto" && return Size(:auto, ZERO, 0.0)
  v == "min-content" && return Size(:min_content, ZERO, 0.0)
  v == "max-content" && return Size(:max_content, ZERO, 0.0)
  if (m = match(r"^([0-9.]+)fr$", v)) !== nothing
    x = tryparse(Float64, m[1])
    return x === nothing ? nothing : Size(:fr, ZERO, x)
  end
  l = size_len(v, c)
  l === nothing ? nothing : Size(:length, l, 0.0)
end

"The track that `v` writes: one size, `minmax(a, b)` or `fit-content(a)`, or nothing"
track(v, c) = begin
  v = lowercase(strip(v))
  if startswith(v, "minmax(") && endswith(v, ")")
    parts = pieces(v[8:end-1], ',')
    length(parts) == 2 || return nothing
    lo, hi = track_size(strip(parts[1]), c), track_size(strip(parts[2]), c)
    (lo === nothing || hi === nothing) && return nothing
    # A share of what's left is no least size
    lo.kind == :fr && (lo = Size(:auto, ZERO, 0.0))
    return Track(lo, hi)
  elseif startswith(v, "fit-content(") && endswith(v, ")")
    l = size_len(v[13:end-1], c)
    return l === nothing ? nothing : Track(Size(:auto, ZERO, 0.0), Size(:fit, l, 0.0))
  end
  s = track_size(v, c)
  s === nothing ? nothing : s.kind == :fr ? Track(Size(:auto, ZERO, 0.0), s) : Track(s, s)
end

"The tracks that a list like `100px 1fr minmax(0, 2fr)` writes, with no names, or nothing"
track_list(v, c) = begin
  out = Track[]
  for w in terms(v)
    startswith(w, '[') && continue
    t = track(w, c)
    t === nothing && return nothing
    push!(out, t)
  end
  out
end

"The columns or the rows that `grid-template-columns: v` writes, or nothing"
template(v, c) = begin
  lowercase(strip(v)) in ("none", "subgrid", "masonry") && return NO_TEMPLATE
  tracks, again, after = Track[], Track[], Track[]
  names = Dict{String,Vector{Int}}()
  fit = false
  into = tracks
  name!(w) = for n in split(strip(w, ['[', ']']))
    # A name after the tracks that repeat is counted from the end, which isn't known here
    into === tracks && push!(get!(() -> Int[], names, String(n)), length(tracks) + 1)
  end
  for w in terms(v)
    lw = lowercase(w)
    if startswith(w, '[')
      name!(w)
    elseif startswith(lw, "repeat(") && endswith(lw, ")")
      parts = pieces(w[8:end-1], ',')
      length(parts) >= 2 || return nothing
      count = lowercase(strip(parts[1]))
      inner = join(parts[2:end], ",")
      if count in ("auto-fill", "auto-fit")
        found = track_list(inner, c)
        (found === nothing || !isempty(again)) && return nothing
        again = found
        fit = count == "auto-fit"
        into = after
      else
        n = tryparse(Int, count)
        (n === nothing || n < 1) && return nothing
        for _ in 1:min(n, 1000), x in terms(inner)
          if startswith(x, '[')
            name!(x)
          else
            t = track(x, c)
            t === nothing && return nothing
            push!(into, t)
          end
        end
      end
    elseif lw == "subgrid"
      continue
    else
      t = track(w, c)
      t === nothing && return nothing
      push!(into, t)
    end
  end
  Template(tracks, again, after, fit, names)
end
prop!((v, raw, c, _) -> template(raw, c), "grid-template-columns", :gridcols)
prop!((v, raw, c, _) -> template(raw, c), "grid-template-rows", :gridrows)
prop!((v, raw, c, _) -> track_list(raw, c), "grid-auto-columns", :autocols)
prop!((v, raw, c, _) -> track_list(raw, c), "grid-auto-rows", :autorows)
prop!("grid-template-areas", :gridareas) do v, raw, _, _
  v == "none" && return NO_AREAS
  rows = [String.(split(m[1])) for m in eachmatch(r"[\"']([^\"']*)[\"']", raw)]
  isempty(rows) || any(r -> length(r) != length(rows[1]), rows) ? nothing : rows
end
"Where a thing of a grid starts or ends: a line, `(:span, n)`, a name or :auto"
grid_line(v, raw) = begin
  v == "auto" && return :auto
  ws = split(v)
  if ws[1] == "span"
    n = findfirst(w -> tryparse(Int, w) !== nothing, ws)
    return (:span, n === nothing ? 1 : max(1, Base.parse(Int, ws[n])))
  end
  n = findfirst(w -> tryparse(Int, w) !== nothing, ws)
  n !== nothing && return (x = Base.parse(Int, ws[n]); x == 0 ? nothing : x)
  occursin(r"^[-_a-z0-9]+$"i, strip(raw)) ? String(strip(raw)) : nothing
end
for (i, name) in enumerate(("grid-row-start", "grid-column-start", "grid-row-end", "grid-column-end"))
  prop!((v, raw, _, _) -> grid_line(v, raw), name, :gridplace, i)
end

# --- properties that stand for several ----------------------------------------------------

"One to four values as the four sides: `1px 2px` is the top and bottom, then the right and left"
four(ws) = length(ws) == 1 ? (ws[1], ws[1], ws[1], ws[1]) : length(ws) == 2 ? (ws[1], ws[2], ws[1], ws[2]) :
           length(ws) == 3 ? (ws[1], ws[2], ws[3], ws[2]) : length(ws) == 4 ? (ws[1], ws[2], ws[3], ws[4]) : nothing

"The width, the style and the colour that a `border` value writes, each as it's written, or nothing"
border_parts(v) = begin
  width = style = color = nothing
  for w in terms(v)
    lw = lowercase(w)
    if haskey(LINES, lw) || lw == "auto"
      style === nothing || return nothing
      style = lw
    elseif haskey(THICK, lw) || occursin(r"^[0-9.]", lw) || occursin(r"^(calc|min|max|clamp)\(", lw)
      width === nothing || return nothing
      width = lw
    elseif colour(lw) !== nothing
      color === nothing || return nothing
      color = lw
    else
      return nothing
    end
  end
  (something(width, "medium"), something(style, "none"), something(color, "currentcolor"))
end

"`v` with a space on each side of each `/` that's in no brackets and no quotes: the `/` of an address stays as it is"
slashes(v) = begin
  out = IOBuffer()
  depth = 0
  quoted = '\0'
  for ch in v
    quoted != '\0' ? (ch == quoted && (quoted = '\0')) : ch in ('"', '\'') ? (quoted = ch) : ch == '(' ? (depth += 1) : ch == ')' ? (depth -= 1) : nothing
    ch == '/' && depth <= 0 && quoted == '\0' ? print(out, " / ") : print(out, ch)
  end
  String(take!(out))
end

"What one picture of a `background` value writes: its colour, picture, repeat, place, size, and the boxes that it starts from and is cut to. Each is as it's written, or nothing."
background_layer(value) = begin
  color = image = repeat = size = nothing
  place, boxes = String[], String[]
  ws = terms(slashes(value))
  i = 1
  while i <= length(ws)
    w = ws[i]
    lw = lowercase(w)
    if lw == "/"
      j = i + 1
      while j <= length(ws) && j <= i + 2 && (lowercase(ws[j]) in ("cover", "contain", "auto") || occursin(r"^[0-9.]|^(calc|min|max|clamp)\(", lowercase(ws[j]))) j += 1 end
      size = join(ws[i+1:j-1], " ")
      i = j - 1
    elseif picture(lw)
      image = w
    elseif lw in ("repeat", "no-repeat", "repeat-x", "repeat-y", "space", "round")
      repeat = repeat === nothing ? lw : repeat * " " * lw
    elseif lw in ("left", "right", "top", "bottom", "center") || occursin(r"^-?[0-9.]|^(calc|min|max|clamp)\(", lw)
      push!(place, lw)
    elseif lw in ("border-box", "padding-box", "content-box", "text")
      push!(boxes, lw)
    elseif lw in ("scroll", "fixed", "local", "none")
    elseif colour(lw) !== nothing
      color = lw
    else
      return nothing
    end
    i += 1
  end
  (color, image, repeat, isempty(place) ? nothing : join(place, " "), size, isempty(boxes) ? nothing : boxes[1], isempty(boxes) ? nothing : boxes[end])
end

# The sides that the words of a page that's read from left to right, top to bottom, stand for
const FLOW_SIDES = Dict("block-start" => "top", "block-end" => "bottom", "inline-start" => "left", "inline-end" => "right")
const FLOW_CORNERS = Dict("start-start" => "top-left", "start-end" => "top-right", "end-start" => "bottom-left", "end-end" => "bottom-right")
const FLOW_SIZES = Dict("inline-size" => "width", "block-size" => "height", "min-inline-size" => "min-width", "min-block-size" => "min-height",
                        "max-inline-size" => "max-width", "max-block-size" => "max-height", "overflow-inline" => "overflow", "overflow-block" => "overflow",
                        "grid-row-gap" => "row-gap", "grid-column-gap" => "column-gap", "-webkit-appearance" => "appearance", "-moz-appearance" => "appearance",
                        "-webkit-background-clip" => "background-clip", "-webkit-mask-image" => "mask-image", "text-wrap-mode" => "text-wrap-mode",
                        "-webkit-box-flex" => "flex-grow", "-webkit-text-decoration-color" => "text-decoration-color", "font-stretch" => "font-width")

const CSS_WIDE = ("inherit", "initial", "unset", "revert", "revert-layer")

"The longer names that the property `name` stands for, each with its value, or nothing when it stands for itself"
expand(name, value) = begin
  out = Pair{String,String}[]
  if name in ("margin", "padding", "inset")
    vs = four(terms(value))
    vs === nothing && return out
    for (side, v) in zip(SIDE_NAMES, vs)
      push!(out, (name == "inset" ? side : "$name-$side") => v)
    end
  elseif name in ("border-width", "border-style", "border-color")
    vs = four(terms(value))
    vs === nothing && return out
    kind = name[8:end]
    for (side, v) in zip(SIDE_NAMES, vs)
      push!(out, "border-$side-$kind" => v)
    end
  elseif name == "border" || name in ("border-top", "border-right", "border-bottom", "border-left")
    lv = lowercase(strip(value))
    if lv in CSS_WIDE
      for side in (name == "border" ? SIDE_NAMES : (name[8:end],)), kind in ("width", "style", "color")
        push!(out, "border-$side-$kind" => lv)
      end
      name == "border" && push!(out, "border-image" => lv)
      return out
    end
    parts = border_parts(value)
    parts === nothing && return out
    for side in (name == "border" ? SIDE_NAMES : (name[8:end],)), (kind, v) in zip(("width", "style", "color"), parts)
      push!(out, "border-$side-$kind" => v)
    end
    name == "border" && push!(out, "border-image" => "none")
  elseif (m = match(r"^(margin|padding|inset|border)-(inline|block)(?:-(start|end))?(?:-(width|style|color))?$", name)) !== nothing
    # What's said of the start and the end of a line or a block is said of a side
    what, axis, edge, kind = m[1], m[2], m[3], m[4]
    names = edge === nothing ? (axis == "inline" ? ("left", "right") : ("top", "bottom")) : (FLOW_SIDES["$axis-$edge"],)
    full(side) = what == "inset" ? side : kind === nothing ? "$what-$side" : "$what-$side-$kind"
    if what == "border" && kind === nothing
      foreach(side -> push!(out, "border-$side" => value), names)
    else
      ws = terms(value)
      (isempty(ws) || length(ws) > length(names)) && return out
      for (i, side) in enumerate(names)
        push!(out, full(side) => ws[min(i, length(ws))])
      end
    end
  elseif name in ("border-radius", "-webkit-border-radius", "-moz-border-radius")
    halves = split(value, '/')
    hs = four(terms(halves[1]))
    vs = length(halves) > 1 ? four(terms(halves[2])) : hs
    (hs === nothing || vs === nothing) && return out
    for (corner, h, v) in zip(("top-left", "top-right", "bottom-right", "bottom-left"), hs, vs)
      push!(out, "border-$corner-radius-x" => h, "border-$corner-radius-y" => v)
    end
  elseif (m = match(r"^border-(top-left|top-right|bottom-right|bottom-left|start-start|start-end|end-start|end-end)-radius$", name)) !== nothing
    corner = get(FLOW_CORNERS, m[1], m[1])
    ws = terms(value)
    isempty(ws) && return out
    push!(out, "border-$corner-radius-x" => ws[1], "border-$corner-radius-y" => ws[end])
  elseif name == "outline"
    lv = lowercase(strip(value))
    if lv in CSS_WIDE
      push!(out, "outline-width" => lv, "outline-style" => lv, "outline-color" => lv)
      return out
    end
    parts = border_parts(value)
    parts === nothing && return out
    push!(out, "outline-width" => parts[1], "outline-style" => parts[2], "outline-color" => parts[3])
  elseif name == "column-rule"
    lv = lowercase(strip(value))
    if lv in CSS_WIDE
      push!(out, "column-rule-width" => lv, "column-rule-style" => lv, "column-rule-color" => lv)
      return out
    end
    parts = border_parts(value)
    parts === nothing && return out
    push!(out, "column-rule-width" => parts[1], "column-rule-style" => parts[2], "column-rule-color" => parts[3])
  elseif name == "columns"
    push!(out, "column-count" => "auto", "column-width" => "auto")
    for w in terms(value)
      lowercase(w) == "auto" || push!(out, (occursin(r"^[0-9]+$", w) ? "column-count" : "column-width") => w)
    end
  elseif name == "background"
    lv = lowercase(strip(value))
    if lv in CSS_WIDE
      push!(out, "background-color" => lv, "background-image" => lv, "background-repeat" => lv,
            "background-position" => lv, "background-size" => lv, "background-origin" => lv, "background-clip" => lv)
      return out
    end
    layers = [background_layer(p) for p in pieces(value, ',')]
    (isempty(layers) || any(isnothing, layers)) && return out
    col(i, default) = join((something(l[i], default) for l in layers), ", ")
    push!(out, "background-color" => something(layers[end][1], "transparent"), "background-image" => col(2, "none"), "background-repeat" => col(3, "repeat"),
          "background-position" => col(4, "0% 0%"), "background-size" => col(5, "auto"), "background-origin" => col(6, "padding-box"),
          "background-clip" => col(7, "border-box"))
  elseif name == "font"
    lv = lowercase(strip(value))
    if lv in CSS_WIDE
      push!(out, "font-style" => lv, "font-weight" => lv, "font-variant-caps" => lv, "font-width" => lv,
            "font-size" => lv, "line-height" => lv, "font-family" => lv)
      return out
    end
    if lv in ("caption", "icon", "menu", "message-box", "small-caption", "status-bar")
      push!(out, "font-style" => "normal", "font-weight" => "normal", "font-size" => "13px", "line-height" => "normal", "font-family" => "system-ui")
      return out
    end
    ws = terms(value)
    i = 1
    style, weight, caps, width = "normal", "normal", "normal", "normal"
    while i <= length(ws) && !occursin(r"^[0-9.]|^(calc|min|max|clamp|var)\(", lowercase(ws[i])) && !haskey(SIZES, lowercase(ws[i])) && !(lowercase(ws[i]) in ("smaller", "larger"))
      w = lowercase(ws[i])
      w in ("italic", "oblique") ? (style = w) : w in ("bold", "bolder", "lighter") ? (weight = w) : w == "small-caps" ? (caps = w) :
      haskey(STRETCHES, w) ? (width = w) : nothing
      i += 1
    end
    # A weight like 600 looks like a size: it's a weight when a size comes after it
    if i < length(ws) && occursin(r"^[1-9]\d{0,2}$", ws[i]) && (occursin(r"^[0-9.]|^(calc|min|max|clamp)\(", lowercase(ws[i+1])) || haskey(SIZES, lowercase(ws[i+1])))
      weight = ws[i]
      i += 1
    end
    i < length(ws) || return out   # a size and a family are both needed
    size = split(ws[i], '/')
    height = length(size) > 1 ? size[2] : "normal"
    # The line height can stand apart: `12px / 1.5`
    i + 2 <= length(ws) && ws[i+1] == "/" && ((height, i) = (ws[i+2], i + 2))
    push!(out, "font-style" => style, "font-weight" => weight, "font-variant-caps" => caps, "font-width" => width, "font-size" => size[1], "line-height" => height,
          "font-family" => join(ws[i+1:end], " "))
  elseif name == "list-style"
    lv = lowercase(strip(value))
    if lv in CSS_WIDE
      push!(out, "list-style-type" => lv, "list-style-position" => lv, "list-style-image" => lv)
      return out
    end
    for w in terms(value)
      lw = lowercase(w)
      lw in ("inside", "outside") ? push!(out, "list-style-position" => lw) : startswith(lw, "url(") ? push!(out, "list-style-image" => w) :
      lw == "none" ? push!(out, "list-style-type" => "none", "list-style-image" => "none") : push!(out, "list-style-type" => w)
    end
  elseif name in ("text-decoration", "-webkit-text-decoration")
    lv = lowercase(strip(value))
    if lv in CSS_WIDE
      push!(out, "text-decoration-line" => lv, "text-decoration-style" => lv, "text-decoration-color" => lv, "text-decoration-thickness" => lv)
      return out
    end
    lines = String[]
    push!(out, "text-decoration-style" => "solid", "text-decoration-color" => "currentcolor", "text-decoration-thickness" => "auto")
    for w in terms(value)
      lw = lowercase(w)
      lw in ("none", "underline", "line-through", "overline", "blink") ? push!(lines, lw) :
      lw in ("solid", "double", "dotted", "dashed", "wavy") ? push!(out, "text-decoration-style" => lw) :
      lw in ("auto", "from-font") || occursin(r"^[0-9.]", lw) ? push!(out, "text-decoration-thickness" => lw) :
      colour(lw) !== nothing ? push!(out, "text-decoration-color" => lw) : nothing
    end
    push!(out, "text-decoration-line" => (isempty(lines) ? "none" : join(lines, " ")))
  elseif name == "flex"
    ws = terms(lowercase(value))
    if length(ws) == 1 && ws[1] in CSS_WIDE && ws[1] != "initial"
      push!(out, "flex-grow" => ws[1], "flex-shrink" => ws[1], "flex-basis" => ws[1])
      return out
    end
    grow, shrink, basis = "1", "1", "0%"
    if ws == ["none"]
      grow, shrink, basis = "0", "0", "auto"
    elseif ws == ["auto"]
      basis = "auto"
    elseif ws == ["initial"]
      grow, basis = "0", "auto"
    else
      nums = [w for w in ws if tryparse(Float64, w) !== nothing]
      rest = [w for w in ws if tryparse(Float64, w) === nothing]
      (length(rest) > 1 || length(nums) > 3 || isempty(ws)) && return out
      length(nums) >= 1 && (grow = nums[1])
      length(nums) >= 2 && (shrink = nums[2])
      # A third number is a basis with no unit, which only 0 can be
      length(nums) == 3 && (basis = nums[3] * "px")
      isempty(rest) || (basis = rest[1])
    end
    push!(out, "flex-grow" => grow, "flex-shrink" => shrink, "flex-basis" => basis)
  elseif name == "flex-flow"
    lv = lowercase(strip(value))
    if lv in CSS_WIDE
      push!(out, "flex-direction" => lv, "flex-wrap" => lv)
      return out
    end
    for w in terms(lv)
      push!(out, (w in ("nowrap", "wrap", "wrap-reverse") ? "flex-wrap" : "flex-direction") => w)
    end
  elseif name in ("gap", "grid-gap")
    ws = terms(value)
    length(ws) in (1, 2) || return out
    push!(out, "row-gap" => ws[1], "column-gap" => ws[end])
  elseif name in ("place-content", "place-items", "place-self")
    ws = terms(replace(lowercase(value), r"\b(first|last|safe|unsafe)\s+" => ""))
    length(ws) in (1, 2) || return out
    kind = name[7:end]
    push!(out, "align-$kind" => ws[1], "justify-$kind" => ws[end])
  elseif name in ("grid-row", "grid-column")
    parts = [strip(p) for p in split(value, '/')]
    length(parts) in (1, 2) || return out
    # With one name, the thing ends where the area of that name ends
    stop = length(parts) == 2 ? parts[2] : occursin(r"^[-_a-z]+$"i, parts[1]) && !(lowercase(parts[1]) in ("auto", "span")) ? parts[1] : "auto"
    push!(out, "$name-start" => parts[1], "$name-end" => stop)
  elseif name == "grid-area"
    parts = [String(strip(p)) for p in split(value, '/')]
    length(parts) in 1:4 || return out
    named(p) = occursin(r"^[-_a-z]+$"i, p) && !(lowercase(p) in ("auto", "span"))
    col = length(parts) >= 2 ? parts[2] : named(parts[1]) ? parts[1] : "auto"
    rowend = length(parts) >= 3 ? parts[3] : named(parts[1]) ? parts[1] : "auto"
    colend = length(parts) == 4 ? parts[4] : named(col) ? col : "auto"
    push!(out, "grid-row-start" => parts[1], "grid-column-start" => col, "grid-row-end" => rowend, "grid-column-end" => colend)
  elseif name in ("grid-template", "grid")
    lv = lowercase(strip(value))
    if lv == "none"
      push!(out, "grid-template-rows" => "none", "grid-template-columns" => "none", "grid-template-areas" => "none")
    elseif occursin('"', value) || occursin('\'', value)
      # Each row is its areas in quotes, with how tall it is after them. The columns come after a `/`.
      halves = pieces(value, '/')
      rows, areas = String[], String[]
      for w in terms(halves[1])
        if startswith(w, '"') || startswith(w, '\'')
          length(areas) > length(rows) && push!(rows, "auto")
          push!(areas, w)
        elseif !startswith(w, '[')
          push!(rows, w)
        end
      end
      length(areas) > length(rows) && push!(rows, "auto")
      push!(out, "grid-template-areas" => join(areas, " "), "grid-template-rows" => join(rows, " "))
      length(halves) > 1 && push!(out, "grid-template-columns" => String(strip(halves[2])))
    else
      halves = [String(strip(p)) for p in pieces(value, '/')]
      length(halves) == 2 || return out
      flow(h) = occursin(r"\bauto-flow\b", lowercase(h))
      tracks(h) = String(strip(replace(h, r"\b(auto-flow|dense)\b"i => "")))
      if flow(halves[1])
        push!(out, "grid-auto-flow" => (occursin("dense", lowercase(halves[1])) ? "row dense" : "row"), "grid-template-columns" => halves[2])
        isempty(tracks(halves[1])) || push!(out, "grid-auto-rows" => tracks(halves[1]))
      elseif flow(halves[2])
        push!(out, "grid-auto-flow" => (occursin("dense", lowercase(halves[2])) ? "column dense" : "column"), "grid-template-rows" => halves[1])
        isempty(tracks(halves[2])) || push!(out, "grid-auto-columns" => tracks(halves[2]))
      else
        push!(out, "grid-template-rows" => halves[1], "grid-template-columns" => halves[2])
      end
    end
  elseif name in ("mask", "-webkit-mask")
    found = [w for w in terms(pieces(value, ',')[1]) if picture(lowercase(w))]
    push!(out, "mask-image" => (isempty(found) ? "none" : found[1]))
  elseif name == "container"
    parts = [strip(p) for p in split(value, '/')]
    push!(out, "container-name" => parts[1])
    length(parts) > 1 && push!(out, "container-type" => parts[2])
  elseif name == "-webkit-text-stroke"
    for w in terms(value)
      push!(out, (colour(lowercase(w)) !== nothing ? "-webkit-text-stroke-color" : "-webkit-text-stroke-width") => w)
    end
  elseif name == "text-wrap"
    # What the shorthand leaves out goes back to its first value, so `text-wrap: wrap` ends `pretty`
    v = lowercase(strip(value))
    if v in ("inherit", "initial", "unset", "revert", "revert-layer")
      push!(out, "text-wrap-mode" => v, "text-wrap-style" => v)
    else
      mode, how = "wrap", "auto"
      for w in terms(v)
        w in ("wrap", "nowrap") ? (mode = w) : (how = w)
      end
      push!(out, "text-wrap-mode" => mode, "text-wrap-style" => how)
    end
  elseif name == "-webkit-box-orient"
    push!(out, "flex-direction" => (lowercase(strip(value)) == "vertical" ? "column" : "row"))
  elseif name == "-webkit-box-pack"
    v = lowercase(strip(value))
    push!(out, "justify-content" => (v == "justify" ? "space-between" : v == "end" ? "flex-end" : v == "center" ? "center" : "flex-start"))
  elseif name == "-webkit-box-align"
    v = lowercase(strip(value))
    push!(out, "align-items" => (v == "end" ? "flex-end" : v == "start" ? "flex-start" : v in ("center", "baseline", "stretch") ? v : "stretch"))
  elseif haskey(FLOW_SIZES, name) && FLOW_SIZES[name] != name
    push!(out, FLOW_SIZES[name] => value)
  elseif name in ("-webkit-box-sizing", "-moz-box-sizing")
    push!(out, "box-sizing" => value)
  elseif name in ("-webkit-box-shadow", "-moz-box-shadow")
    push!(out, "box-shadow" => value)
  else
    return nothing
  end
  out
end

# How an SVG shape is drawn. A style keeps these with its variables: a child has its parent's.
const SHAPE = Set(["fill", "fill-opacity", "fill-rule", "stroke", "stroke-width", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "stroke-dasharray",
                   "stroke-dashoffset", "stroke-opacity", "stop-color", "stop-opacity", "clip-rule", "text-anchor", "dominant-baseline", "alignment-baseline",
                   "paint-order", "vector-effect", "shape-rendering", "marker-start", "marker-mid", "marker-end", "flood-color", "flood-opacity"])

const MASK_VARS = Set(["mask-size", "mask-position", "mask-repeat"])

# What's understood and changes nothing in a page that's drawn once: no mouse, no time, no printer
const UNUSED = Set(["pointer-events", "user-select", "resize", "caret-color", "touch-action", "will-change", "transition", "transition-property",
                    "transition-duration", "transition-timing-function", "transition-delay", "transition-behavior", "animation", "animation-name",
                    "animation-duration", "animation-timing-function", "animation-delay", "animation-iteration-count", "animation-direction",
                    "animation-fill-mode", "animation-play-state", "animation-composition", "animation-timeline", "scroll-behavior", "scroll-snap-type",
                    "scroll-snap-align", "scroll-snap-stop", "scroll-margin", "scroll-margin-top", "scroll-padding", "scroll-padding-top", "scrollbar-width",
                    "scrollbar-color", "scrollbar-gutter", "overscroll-behavior", "overscroll-behavior-x", "overscroll-behavior-y", "contain",
                    "content-visibility", "contain-intrinsic-size", "backface-visibility", "perspective", "perspective-origin", "transform-style",
                    "transform-box", "font-kerning", "font-feature-settings", "font-variation-settings", "font-optical-sizing", "font-synthesis",
                    "font-display", "font-size-adjust", "font-variant-numeric", "font-variant-ligatures", "font-variant-east-asian",
                    "font-variant-alternates", "font-variant-position", "font-palette", "font-language-override", "text-rendering", "-webkit-font-smoothing",
                    "-moz-osx-font-smoothing", "text-size-adjust", "-webkit-tap-highlight-color", "-webkit-touch-callout", "hyphens", "hyphenate-character",
                    "orphans", "widows", "page-break-before", "page-break-after", "page-break-inside", "break-before", "break-after", "break-inside",
                    "unicode-bidi", "writing-mode", "text-orientation", "text-underline-position", "text-decoration-skip-ink", "text-decoration-skip",
                    "hanging-punctuation", "color-scheme", "forced-color-adjust", "print-color-adjust", "-webkit-print-color-adjust",
                    "background-attachment", "background-blend-mode", "backdrop-filter", "mask-mode",
                    "mask-type", "mask-clip", "mask-origin", "mask-composite", "shape-outside", "shape-margin", "shape-image-threshold", "zoom",
                    "box-decoration-break", "math-style", "math-depth", "view-transition-name", "anchor-name", "position-anchor", "position-area",
                    "field-sizing", "interpolate-size", "overflow-anchor", "overflow-clip-margin", "text-emphasis", "text-emphasis-style",
                    "text-emphasis-color", "text-emphasis-position", "ruby-position", "ruby-align", "column-fill", "column-span", "border-image-slice",
                    "border-image-width", "border-image-outset", "border-image-repeat", "image-orientation", "speak", "speak-as", "timeline-scope",
                    "view-timeline", "scroll-timeline", "offset", "offset-path", "offset-distance", "offset-rotate", "text-justify", "text-combine-upright",
                    "initial-letter", "line-height-step", "block-ellipsis", "text-box", "text-box-trim", "text-box-edge", "text-spacing-trim", "text-autospace",
                    "white-space-trim", "counter-style", "user-drag", "app-region", "all"])

"True when `name: value` is a declaration that's understood: what an @supports asks"
known(name, value) = begin
  startswith(name, "--") && return true
  p = get(PROPS, name, nothing)
  if p !== nothing
    v = lowercase(strip(value))
    return v in ("inherit", "initial", "unset", "revert", "revert-layer") || occursin("var(", v) || try p.read(v, value, PLAIN, DEFAULT) !== nothing catch; false end
  end
  longer = expand(name, value)
  longer !== nothing && return !isempty(longer) && all(((n, v),) -> n == name || known(n, v), longer)
  (name == "cursor" || name in SHAPE || name in MASK_VARS || name in UNUSED) && return true
  m = match(r"^-(?:webkit|moz|ms|o)-(.+)$", name)
  m !== nothing && known(m[1], value)
end

function _gen_get_side(lo::Int, hi::Int)
  if lo == hi
    f = STYLE_FIELDS[lo]
    T = fieldtype(Style, lo)
    return T <: Tuple ? :(return side == 0 ? s.$f : s.$f[side]) : :(return s.$f)
  end
  mid = (lo + hi) >> 1
  :(if fid <= $mid; $(_gen_get_side(lo, mid)) else $(_gen_get_side(mid + 1, hi)) end)
end

function _gen_set_side(lo::Int, hi::Int)
  if lo == hi
    f = STYLE_FIELDS[lo]
    T = fieldtype(Style, lo)
    return T <: Tuple ? :(side == 0 ? (s.$f = v) : (s.$f = Base.setindex(s.$f, v, side)); return nothing) : :(s.$f = v; return nothing)
  end
  mid = (lo + hi) >> 1
  :(if fid <= $mid; $(_gen_set_side(lo, mid)) else $(_gen_set_side(mid + 1, hi)) end)
end

@eval function get_side(s::Style, p::Prop)
  fid = p.fid
  side = p.side
  $(_gen_get_side(1, length(STYLE_FIELDS)))
end

@eval function set_side!(s::Style, p::Prop, @nospecialize(v))
  fid = p.fid
  side = p.side
  $(_gen_set_side(1, length(STYLE_FIELDS)))
end

"""
`value` with each `var(--x)` as what the variable holds, and each `env(...)`
as nothing: no screen of a page that's drawn has a part cut off. `vars(name)`
gives the value of a variable, or nothing. It's nothing when a variable that
it needs has no value and no stand-in.
"""
substitute(value::AbstractString, vars::Function, depth=0) = begin
  depth > 32 && return nothing
  out = String(value)
  while true
    m = match(r"\b(var|env)\(", out)
    m === nothing && return out
    open = m.offset + ncodeunits(m.match) - 1
    stop = closing(out, open, '(', ')')
    stop > lastindex(out) && return nothing
    inside = SubString(out, open + 1, prevind(out, stop))
    comma = nothing
    level = 0
    for (i, ch) in pairs(inside)
      ch == '(' ? (level += 1) : ch == ')' ? (level -= 1) : nothing
      ch == ',' && level == 0 && (comma = i; break)
    end
    name = strip(comma === nothing ? inside : SubString(inside, firstindex(inside), prevind(inside, comma)))
    spare = comma === nothing ? nothing : strip(SubString(inside, nextind(inside, comma)))
    found = m[1] == "var" ? vars(String(name)) : nothing
    with = found !== nothing ? substitute(found, vars, depth + 1) : spare !== nothing ? substitute(spare, vars, depth + 1) : m[1] == "env" ? "0px" : nothing
    with === nothing && return nothing
    out = out[1:prevind(out, m.offset)] * with * out[nextind(out, stop):end]
  end
end

"Zero-allocation lowercase + strip when `s` is already trimmed lowercase ASCII"
@inline function lower_strip(s::AbstractString)
  b = codeunits(s)
  n = length(b)
  n == 0 && return s
  @inbounds begin
    if b[1] <= 0x20 || b[n] <= 0x20
      return lowercase(strip(s))
    end
    for i in 1:n
      c = b[i]
      if (c >= 0x41 && c <= 0x5a) || c >= 0x80
        return lowercase(strip(s))
      end
    end
  end
  s
end

const EXPAND_CACHE = Dict{Tuple{String,String},Union{Nothing,Vector{Pair{String,String}}}}()
@inline function expand_cached(name::AbstractString, value::AbstractString)
  key = (String(name), String(value))
  res = get(EXPAND_CACHE, key, missing)
  res !== missing && return res
  got = expand(name, value)
  length(EXPAND_CACHE) >= 4096 && empty!(EXPAND_CACHE)
  EXPAND_CACHE[key] = got
  got
end

const PROP_VALUE_CACHES = Dict{Tuple{Float64,Float64,Bool,Float64,Bool},Dict{Tuple{String,String},Any}}()
prop_value_cache(c::Context) = begin
  key = (c.wide, c.root, c.quirks, c.high, DARK_SCHEME[])
  vc = get(PROP_VALUE_CACHES, key, nothing)
  if vc === nothing
    length(PROP_VALUE_CACHES) >= 16 && empty!(PROP_VALUE_CACHES)
    vc = Dict{Tuple{String,String},Any}()
    PROP_VALUE_CACHES[key] = vc
  end
  vc
end

"Give the style `s` what `name: value` declares. A value that the property can't take changes nothing."
set!(s::Style, name::AbstractString, value::AbstractString, c::Context, parent::Style, vcache::Union{Dict{Tuple{String,String},Any},Nothing}=nothing) = begin
  startswith(name, "--") && return nothing
  if occursin("var(", value) || occursin("env(", value)
    vars = s.vars
    value = substitute(value, n -> get(vars, n, nothing))
    value === nothing && return nothing
  end
  # Direct zero-dispatch fast paths for ubiquitous Tailwind/reset declarations
  if name == "box-sizing"
    if value == "border-box"
      s.borderbox = true; return nothing
    elseif value == "content-box"
      s.borderbox = false; return nothing
    end
  elseif name == "margin" && value == "0"
    s.margin = sides(ZERO); return nothing
  elseif name == "padding" && value == "0"
    s.padding = sides(ZERO); return nothing
  elseif name == "border" && value == "0 solid"
    s.border = sides(ZERO); s.borderstyle = sides(:solid); s.bordercolor = sides(CURRENT); return nothing
  elseif name == "list-style-type" && occursin(r"^\s*[\"']", value)
    # The words that stand for the bullet
    s.listtype, s.listtext = :text, String(strip(strip(value), ['"', '\'']))
    return nothing
  end
  p = get(PROPS, name, nothing)
  if p === nothing
    if name == "all"
      # Every property starts again, but the variables stay
      v = lower_strip(value)
      v in ("initial", "unset", "inherit") || return nothing
      from = v == "initial" ? DEFAULT : v == "unset" ? child(parent) : parent
      for f in fieldnames(Style)
        f in (:vars, :direction) || setfield!(s, f, getfield(from, f))
      end
      return nothing
    elseif name in UNUSED
      return nothing
    elseif name in ("overflow-x", "overflow-y")
      # What's cut off across or down is cut off: `clip` clips without creating a scroll container (so `position: sticky` still sticks to the viewport)
      v = lower_strip(value)
      v in ("hidden", "scroll", "auto", "overlay") ? (s.overflow = :hidden) :
      v == "clip" ? (s.overflow == :visible && (s.overflow = :clip)) :
      v == "inherit" ? (s.overflow = parent.overflow) : nothing
      return nothing
    elseif name == "text-wrap-mode"
      v = lower_strip(value)
      s.whitespace = v == "nowrap" ? (s.whitespace in (:pre, :pre_wrap) ? :pre : :nowrap) : v == "wrap" ? (s.whitespace == :nowrap ? :normal : s.whitespace == :pre ? :pre_wrap : s.whitespace) : s.whitespace
      return nothing
    elseif name in ("background-position-x", "background-position-y")
      l = (w = lower_strip(first(pieces(value, ',')))) in ("left", "top") ? ZERO : w in ("right", "bottom") ? percent(1) : w == "center" ? percent(0.5) : len(w, c)
      (l === nothing || l.auto) && return nothing
      s.bgposition = [name[end] == 'x' ? (l, at[2]) : (at[1], l) for at in s.bgposition]
      return nothing
    end
    longer = expand_cached(name, value)
    if longer === nothing
      if name == "cursor"
        v = lower_strip(value)
        want = v == "inherit" ? get(parent.vars, "cursor", nothing) :
               v in ("initial", "unset", "revert", "revert-layer") ? nothing : String(v)
        if get(s.vars, "cursor", nothing) != want
          s.vars === parent.vars && (s.vars = copy(s.vars))
          want === nothing ? delete!(s.vars, "cursor") : (s.vars["cursor"] = want)
        end
        return nothing
      elseif name in SHAPE || name in MASK_VARS
        v = lower_strip(value)
        want = v == "inherit" ? get(parent.vars, name, nothing) :
               v in ("initial", "unset", "revert", "revert-layer") ? nothing : String(strip(value))
        if get(s.vars, name, nothing) != want
          s.vars === parent.vars && (s.vars = copy(s.vars))
          want === nothing ? delete!(s.vars, name) : (s.vars[name] = want)
        end
        return nothing
      end
      # A name with a browser's own start, like -webkit-transform, is the name without it
      startswith(name, '-') && (m = match(r"^-(?:webkit|moz|ms|o)-(.+)$", name)) !== nothing && set!(s, m[1], value, c, parent, vcache)
      return nothing
    end
    for (n, v) in longer
      set!(s, n, v, c, parent, vcache)
    end
    return nothing
  end
  v = lower_strip(value)
  # The words that every property takes all start with one of three letters
  wide = !isempty(v) && (v[1] == 'i' || v[1] == 'u' || v[1] == 'r')
  got = if wide && v == "inherit"
    get_side(parent, p)
  elseif wide && (v == "initial" || v == "unset" || v == "revert" || v == "revert-layer")
    get_side(p.inherited && v != "initial" ? parent : DEFAULT, p)
  elseif vcache !== nothing && !p.parent_dep && !occursin("cq", v)
    ck = (String(name), String(value))
    hit = get(vcache, ck, missing)
    if hit !== missing
      hit
    else
      res = p.read(v, value, c, parent)
      length(vcache) >= 8192 && empty!(vcache)
      vcache[ck] = res
      res
    end
  else
    p.read(v, value, c, parent)
  end
  got === nothing || set_side!(s, p, got)
  name == "font-size" && got !== nothing && ((s.sizeword, s.sizefixed) = size_kind(v, parent))
  nothing
end

"Width of the '0' glyph for `s` at `size` px, for CSS `ch` units"
ch_width(s::Style, size::Float64) = begin
  size > 0 || return 0.0
  w = Fonts.drawn(Fonts.font(s.family, size, s.weight, s.italic, s.stretch), '0')[3]
  w > 0 ? w : 0.5 * size
end

"Build a temporary background `Style` for painting `s.mask` with its `mask-size`, `mask-position`, and `mask-repeat`"
function mask_style(s::Style)
  rep = Tuple{Symbol,Symbol}[(:no_repeat, :no_repeat)]
  pos = Tuple{Len,Len}[(ZERO, ZERO)]
  sz = Any[(Len(0, 1, 0, false), Len(0, 1, 0, false))]
  c = Context(0.0, s.size, false, 0.0)
  msz = get(s.vars, "mask-size", nothing)
  if msz !== nothing
    got = PROPS["background-size"].read(lower_strip(msz), msz, c, DEFAULT)
    got === nothing || (sz = Any[x isa Tuple ? (flat(x[1], s.size), flat(x[2], s.size)) : x for x in got])
  end
  mpos = get(s.vars, "mask-position", nothing)
  if mpos !== nothing
    got = PROPS["background-position"].read(lower_strip(mpos), mpos, c, DEFAULT)
    got === nothing || (pos = Tuple{Len,Len}[(flat(at[1], s.size), flat(at[2], s.size)) for at in got])
  end
  mrep = get(s.vars, "mask-repeat", nothing)
  if mrep !== nothing
    got = PROPS["background-repeat"].read(lower_strip(mrep), mrep, c, DEFAULT)
    got === nothing || (rep = got)
  end
  Style(image=[s.mask], repeat=rep, bgposition=pos, bgsize=sz, size=s.size)
end

# Turn the ems and chs of the plain lengths of a style into px: written out field by field, which is quicker than a loop over the names
@eval flatten!(s::Style, size, ch=0.5 * size) = begin
  $((:(s.$f = flat(s.$f, size, ch)) for f in (:width, :height, :minwidth, :minheight, :maxwidth, :maxheight, :indent, :letterspacing, :wordspacing, :basis, :outline,
                                              :outlineoffset, :colwidth, :colrule, :decothick, :underoffset, :stroke))...)
  $((:(s.$f = map(l -> flat(l, size, ch), s.$f)) for f in (:margin, :padding, :border, :radius, :radiusv, :inset))...)
  nothing
end

const BLOCKS = Dict(:inline => :block, :inline_block => :block, :table_cell => :block, :table_row => :block, :table_row_group => :block,
                    :table_header_group => :block, :table_footer_group => :block, :table_caption => :block, :table_column => :block,
                    :table_column_group => :block, :inline_table => :table, :inline_flex => :flex, :inline_grid => :grid)

"Turn the ems of the lengths of `s` into px, now that its font size is known, and work out what follows from its other values"
settle!(s::Style, parent::Style, tag="") = begin
  # A table takes no centring from a tag's `align` round it: what's in it starts at the left again
  tag == "table" && s.align in (:wk_left, :wk_center, :wk_right) && (s.align = :start)
  # A browser draws `monospace` smaller, 13 px where other text is 16, unless the page gave the size as a length. A size that
  # comes from a word is that word's size for the font. Another is made smaller, or bigger again, when the font changes.
  if !s.sizefixed
    mono = monospaced(s)
    s.sizeword > 0 ? (s.size = (mono ? MONO_SIZES : WORD_SIZES)[s.sizeword]) :
    mono != monospaced(parent) && (s.size = mono ? s.size * 13 / 16 : s.size * 16 / 13)
  end
  size = s.size
  ch_val = NaN
  ch() = isnan(ch_val) ? (ch_val = ch_width(s, size)) : ch_val
  f(l::Len) = flat(l, size, ch)
  flatten!(s, size, ch)
  s.gap = map(f, s.gap)
  s.origin = map(f, s.origin)
  s.objectat = map(f, s.objectat)
  s.bgposition === ONE_PLACE || (s.bgposition = [map(f, at) for at in s.bgposition])
  s.bgsize === ONE_SIZE || (s.bgsize = Any[x isa Tuple ? map(f, x) : x for x in s.bgsize])
  s.valign = (s.valign[1], f(s.valign[2]))
  s.lineheight[1] == :em && (s.lineheight = (:px, s.lineheight[2] * size))
  for name in (:transform, :translate)
    ts = getfield(s, name)
    isempty(ts) || any(t -> needs_flat(t.x) || needs_flat(t.y), ts) && setfield!(s, name, [Turn(t.kind, f(t.x), f(t.y), t.n) for t in ts])
  end
  fs(x::Size) = needs_flat(x.len) ? Size(x.kind, f(x.len), x.fr) : x
  ft(ts) = isempty(ts) ? ts : [Track(fs(t.min), fs(t.max)) for t in ts]
  for name in (:gridcols, :gridrows)
    t = getfield(s, name)
    t === NO_TEMPLATE || setfield!(s, name, Template(ft(t.tracks), ft(t.again), ft(t.after), t.fit, t.names))
  end
  s.autocols = ft(s.autocols)
  s.autorows = ft(s.autorows)
  # The colours that are the text's own
  s.bordercolor = map(c -> c == CURRENT ? s.color : c, s.bordercolor)
  s.background == CURRENT && (s.background = s.color)
  s.outlinecolor == CURRENT && (s.outlinecolor = s.color)
  s.colrulecolor == CURRENT && (s.colrulecolor = s.color)
  # The old kind of flex box. One that cuts its text off after some lines is a plain block.
  s.display == :old_box && (s.display = s.lineclamp > 0 ? :block : :flex)
  # A float and an element with a place of its own are blocks, and so is a thing in a flex box or a grid
  inside = parent.display in (:flex, :inline_flex, :grid, :inline_grid)
  if s.display != :none && (s.float != :none || s.position in (:absolute, :fixed) || inside)
    (s.position in (:absolute, :fixed) || inside) && (s.float = :none)
    s.display = get(BLOCKS, s.display, s.display)
  end
  # The lines under and through text go on through the text of what's in the element, but not into a box of its own
  apart = s.display in (:inline_block, :inline_table, :inline_flex, :inline_grid) || s.float != :none || s.position in (:absolute, :fixed)
  s.lines = (apart ? 0x00 : parent.lines) | s.decoration
  if s.decoration != 0
    s.linecolor = s.decocolor == CURRENT ? s.color : s.decocolor
    s.linestyle = s.decostyle
    s.linethick = isauto(s.decothick) ? 0.0 : px(s.decothick, size)
  end
  s
end

# --- what a browser gives each tag --------------------------------------------------------

const BROWSER = sheet("""
html, body, div, p, h1, h2, h3, h4, h5, h6, address, blockquote, center, dl, dt, dd, ol, ul, menu, dir, pre, listing, xmp, plaintext, hr, form,
fieldset, legend, article, aside, footer, header, main, nav, section, figure, figcaption, details, summary, hgroup, optgroup, search { display: block }
head, meta, title, link, style, script, base, template, area, param, datalist, noembed, noframes, map, source, track, rp, dialog:not([open]),
audio:not([controls]), input[type=hidden], [popover], [hidden] { display: none }
html { color: canvastext }
body { margin: 8px }
p, dl { margin: 1em 0 }
blockquote, figure { margin: 1em 40px }
h1 { font-size: 2em; margin: 0.67em 0; font-weight: bold }
h2 { font-size: 1.5em; margin: 0.83em 0; font-weight: bold }
h3 { font-size: 1.17em; margin: 1em 0; font-weight: bold }
h4 { margin: 1.33em 0; font-weight: bold }
h5 { font-size: 0.83em; margin: 1.67em 0; font-weight: bold }
h6 { font-size: 0.67em; margin: 2.33em 0; font-weight: bold }
b, strong, th { font-weight: bold }
i, em, cite, var, address, dfn { font-style: italic }
u, ins { text-decoration: underline }
s, strike, del { text-decoration: line-through }
abbr[title], acronym[title] { text-decoration: underline dotted }
a:any-link { color: -webkit-link; text-decoration: underline }
big { font-size: larger }
small { font-size: smaller }
sub { vertical-align: sub; font-size: smaller }
sup { vertical-align: super; font-size: smaller }
pre, listing, xmp, plaintext { white-space: pre; margin: 1em 0; font-family: monospace }
code, kbd, samp, tt { font-family: monospace }
pre code, pre kbd, pre samp, pre tt { font-size: 1em }
center { text-align: -webkit-center }
hr { border: 1px inset gray; margin: 0.5em auto; overflow: hidden }
ul, menu, dir { list-style-type: disc; margin: 1em 0; padding-left: 40px }
ol { list-style-type: decimal; margin: 1em 0; padding-left: 40px }
li { display: list-item }
ul ul, ol ul { list-style-type: circle }
ul ul ul, ul ol ul, ol ul ul, ol ol ul { list-style-type: square }
ul ul, ul ol, ol ul, ol ol { margin-top: 0; margin-bottom: 0 }
dd { margin-left: 40px }
table { display: table; border-collapse: separate; border-spacing: 2px; border-color: gray; box-sizing: border-box; text-indent: 0 }
thead { display: table-header-group; vertical-align: middle; border-color: inherit }
tbody { display: table-row-group; vertical-align: middle; border-color: inherit }
tfoot { display: table-footer-group; vertical-align: middle; border-color: inherit }
tr { display: table-row; vertical-align: inherit; border-color: inherit }
td, th { display: table-cell; vertical-align: inherit; padding: 1px }
th { text-align: center }
caption { display: table-caption; text-align: center }
col { display: table-column }
colgroup { display: table-column-group }
img, input, button, select, textarea, svg, video, canvas, iframe, object, embed, audio, progress, meter, marquee { display: inline-block }
button, input[type=submit], input[type=button], input[type=reset] { padding: 2px 8px 3px; border: 0 solid #c8c8c8; border-radius: 5px; background-color: light-dark(#e9e9eb, #2f2f2f);
  color: light-dark(buttontext, #dfdfdf); font: 11px system-ui; text-align: center; text-indent: 0; letter-spacing: normal; text-transform: none; box-sizing: border-box }
input[type=submit], input[type=button], input[type=reset] { white-space: pre }
input { padding: 3px 6px; border: 1px solid #c8c8c8; border-radius: 5px; font: 11px system-ui; width: 141px; background-color: light-dark(field, #1e1e1e); color: light-dark(fieldtext, #fff); white-space: pre;
  overflow: hidden; text-indent: 0; letter-spacing: normal; text-transform: none; text-align: start }
input[type=submit], input[type=button], input[type=reset], input[type=image] { width: auto; overflow: visible }
input[type=checkbox], input[type=radio] { width: 12px; height: 12px; margin: 3px 3px 3px 4px; padding: 0; border: 0; background: none; box-sizing: border-box }
input[type=range] { width: 129px; height: 16px; margin: 2px; padding: 0; border: 0; background: none }
input[type=color] { width: 44px; height: 23px; padding: 1px 2px; box-sizing: border-box }
input[type=file] { border: 0; padding: 0; background: none; width: 238px }
input[type=image] { border: 0; padding: 0; background: none }
textarea { padding: 2px; border: 1px solid #c8c8c8; border-radius: 5px; font: 11px monospace; background-color: light-dark(field, #1e1e1e); color: light-dark(fieldtext, #fff); white-space: pre-wrap;
  overflow-wrap: break-word; overflow: hidden; text-indent: 0; letter-spacing: normal; text-transform: none; text-align: start; vertical-align: text-bottom }
select { padding: 3px 26px 4px 12px; border: 0 solid #c8c8c8; border-radius: 5px; font: 11px system-ui; background-color: light-dark(#e9e9eb, #2f2f2f); color: light-dark(fieldtext, #dfdfdf); white-space: pre;
  overflow: hidden; text-indent: 0; letter-spacing: normal; text-transform: none; text-align: start; box-sizing: border-box; line-height: 13px }
select[multiple], select[size] { padding: 2px; border-width: 1px; background-color: light-dark(field, #1e1e1e); white-space: pre }
fieldset { border: 2px groove gray; margin: 0 2px; padding: 0.35em 0.75em 0.625em; min-width: min-content }
legend { padding: 0 2px; width: fit-content }
mark { background-color: yellow; color: black }
nobr { white-space: nowrap }
svg { overflow: hidden }
iframe { border: 2px inset gray }
progress { width: 10em }
meter { width: 5em }
progress, meter { height: 1em; vertical-align: -0.2em; box-sizing: border-box }
details > summary { display: list-item; list-style: disclosure-closed inside }
details[open] > summary { list-style-type: disclosure-open }
details:not([open]) > :not(summary) { display: none }
dialog { position: absolute; left: 0; right: 0; width: fit-content; height: fit-content; margin: auto; border: 3px solid; padding: 1em; background-color: canvas; color: canvastext }
slot { display: contents }
q::before { content: open-quote }
q::after { content: close-quote }
ruby { display: inline-flex; flex-direction: column-reverse; align-items: center; text-indent: 0; line-height: 1 }
rt { display: block; font-size: 50%; line-height: 1; text-align: center; white-space: nowrap }
bdo[dir=rtl] { direction: rtl }
math { display: inline-block; font-family: math, serif; white-space: nowrap; text-indent: 0; letter-spacing: normal; line-height: normal }
mi { font-style: italic }
mfrac { display: inline-flex; flex-direction: column; align-items: center; vertical-align: middle; padding: 0 2px }
mfrac > :first-child { border-bottom: 1px solid; padding: 0 2px }
msup > :nth-child(2), msubsup > :nth-child(3), mover > :nth-child(2) { vertical-align: super; font-size: 70% }
msub > :nth-child(2), msubsup > :nth-child(2), munder > :nth-child(2) { vertical-align: sub; font-size: 70% }
msqrt::before { content: "√" }
msqrt { border-top: 1px solid }
mtable { display: inline-table; vertical-align: middle }
mtr { display: table-row }
mtd { display: table-cell; padding: 0.2em 0.4em; text-align: center }
annotation, annotation-xml { display: none }
""")

# In a page with no doctype, a table doesn't take its text's size and weight from what it's in
const QUIRKS = sheet("table { font-size: medium; font-weight: normal; font-style: normal; white-space: normal; line-height: normal; text-align: start }")

# The tags whose margins a page with no doctype drops at the top of the page and at the edges of a cell
const LOOSE = Set(["p", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "menu", "dir", "dl", "pre", "listing", "plaintext", "xmp"])

# --- what a tag says about its looks ------------------------------------------------------

const FONT_SIZES = ("x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large")
const ALIGNS = Dict("left" => "-webkit-left", "right" => "-webkit-right", "center" => "-webkit-center", "middle" => "-webkit-center", "justify" => "justify")

"The length that a tag writes like `width=600` or `width=\"50%\"`, as CSS writes it, or nothing"
measure(v; zero=true) = begin
  m = match(r"^\s*([0-9]*\.?[0-9]+)\s*(%)?", v)
  m === nothing && return nothing
  !zero && Base.parse(Float64, m[1]) == 0 && return nothing
  m[1] * (m[2] === nothing ? "px" : "%")
end

"The table that the cell or the row `e` is in"
table_of(e::Element) = begin
  p = e.parent
  while p !== nothing && p.tag != "table"
    p = p.parent
  end
  p
end

"How thick the `border` of a table's tag says its border is, in px. A border with no number is 1 px."
border_attr(table::Element) = begin
  haskey(table.attrs, "border") || return 0.0
  m = match(r"^\s*([0-9]*\.?[0-9]+)", table.attrs["border"])
  m === nothing ? 1.0 : Base.parse(Float64, m[1])
end

"The address in a tag's `background`, as CSS writes a picture"
url(v) = "url(\"" * replace(strip(v), '"' => "%22") * "\")"

# The tags of an SVG drawing. What one says of how it's drawn (`fill="red"`) is a style that any CSS wins over.
const SVG_TAGS = Set(["svg", "g", "path", "rect", "circle", "ellipse", "line", "polyline", "polygon", "text", "tspan", "textpath", "use", "defs", "symbol",
                      "lineargradient", "radialgradient", "stop", "clippath", "mask", "pattern", "image", "marker", "switch", "foreignobject"])
const SVG_LOOKS = Set(["opacity", "display", "visibility", "color", "font-size", "font-family", "font-weight", "font-style", "letter-spacing", "word-spacing",
                       "text-decoration", "clip-path", "mask", "filter"])
const ALIGN_TAGS = Set(["p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "center"])
const MEDIA_TAGS = Set(["video", "canvas", "iframe", "embed", "object"])
const ROW_TAGS = Set(["tr", "thead", "tbody", "tfoot"])
const LIST_TAGS = Set(["ul", "ol", "li"])
const LIST_KINDS = Dict("1" => "decimal", "a" => "lower-alpha", "A" => "upper-alpha", "i" => "lower-roman", "I" => "upper-roman")

"Append what the tag of `e` says about how it looks to `out`, which any CSS for the element wins over"
hints!(out::Vector{Pair{String,String}}, e::Element) = begin
  empty!(out)
  tag = e.tag
  isempty(e.attrs) && tag != "textarea" && tag != "td" && tag != "th" && return out
  a(name) = strip(get(e.attrs, name, ""))
  has(name) = haskey(e.attrs, name)
  say(name, v) = v === nothing || isempty(v) || push!(out, name => v)
  if has("dir")
    d = lower_strip(a("dir"))
    (d == "ltr" || d == "rtl") && say("direction", d)
  end
  if tag in ALIGN_TAGS
    if has("align")
      al = lower_strip(a("align"))
      haskey(ALIGNS, al) && say("text-align", ALIGNS[al])
    end
  elseif tag in SVG_TAGS
    # A length of an SVG has px when it has no unit
    lenient(v) = occursin(r"^[0-9.]+$", v) ? v * "px" : v
    if tag == "svg"
      has("width") && say("width", lenient(a("width")))
      has("height") && say("height", lenient(a("height")))
    end
    for (name, v) in e.attrs
      (name in SHAPE || name in SVG_LOOKS) && say(name, name == "font-size" ? lenient(strip(v)) : strip(v))
    end
  elseif tag == "body"
    has("bgcolor") && say("background-color", a("bgcolor"))
    has("text") && say("color", a("text"))
    has("background") && !isempty(a("background")) && say("background-image", url(a("background")))
    for (attr, sides) in (("marginwidth", ("left", "right")), ("leftmargin", ("left",)), ("rightmargin", ("right",)),
                          ("marginheight", ("top", "bottom")), ("topmargin", ("top",)), ("bottommargin", ("bottom",)))
      has(attr) && foreach(side -> say("margin-$side", measure(a(attr))), sides)
    end
  elseif tag == "table"
    has("width") && say("width", measure(a("width"); zero=false))
    has("height") && say("height", measure(a("height")))
    has("bgcolor") && say("background-color", a("bgcolor"))
    has("background") && !isempty(a("background")) && say("background-image", url(a("background")))
    if has("border")
      n = border_attr(e)
      say("border-width", "$(n)px")
      say("border-style", n > 0 ? "outset" : "none")
    end
    has("bordercolor") && say("border-color", a("bordercolor"))
    has("cellspacing") && say("border-spacing", measure(a("cellspacing")))
    if has("align")
      align = lower_strip(a("align"))
      align in ("left", "right") && say("float", align)
      align == "center" && (say("margin-left", "auto"); say("margin-right", "auto"))
    end
    has("hspace") && (say("margin-left", measure(a("hspace"))); say("margin-right", measure(a("hspace"))))
    has("vspace") && (say("margin-top", measure(a("vspace"))); say("margin-bottom", measure(a("vspace"))))
  elseif tag == "td" || tag == "th"
    has("width") && say("width", measure(a("width"); zero=false))
    has("height") && say("height", measure(a("height"); zero=false))
    has("bgcolor") && say("background-color", a("bgcolor"))
    has("background") && !isempty(a("background")) && say("background-image", url(a("background")))
    if has("align")
      al = lower_strip(a("align"))
      haskey(ALIGNS, al) && say("text-align", ALIGNS[al])
    end
    if has("valign")
      va = lower_strip(a("valign"))
      va in ("top", "middle", "bottom", "baseline") && say("vertical-align", va)
    end
    has("nowrap") && say("white-space", "nowrap")
    table = table_of(e)
    if table !== nothing
      haskey(table.attrs, "cellpadding") && say("padding", measure(table.attrs["cellpadding"]))
      # A table with a border draws a line round each of its cells
      if border_attr(table) > 0
        say("border-width", "1px")
        say("border-style", "inset")
        say("border-color", get(table.attrs, "bordercolor", "gray"))
      end
    end
  elseif tag in ROW_TAGS
    has("bgcolor") && say("background-color", a("bgcolor"))
    if has("align")
      al = lower_strip(a("align"))
      haskey(ALIGNS, al) && say("text-align", ALIGNS[al])
    end
    if has("valign")
      va = lower_strip(a("valign"))
      va in ("top", "middle", "bottom", "baseline") && say("vertical-align", va)
    end
    tag == "tr" && has("height") && say("height", measure(a("height"); zero=false))
  elseif tag == "col" || tag == "colgroup"
    has("width") && say("width", measure(a("width"); zero=false))
  elseif tag == "img" || (tag == "input" && has("type") && lower_strip(a("type")) == "image")
    has("width") && say("width", measure(a("width")))
    has("height") && say("height", measure(a("height")))
    if has("border") && (w = measure(a("border"))) !== nothing
      say("border-width", w)
      say("border-style", "solid")
    end
    if has("align")
      align = lower_strip(a("align"))
      align in ("left", "right") && say("float", align)
      align in ("top", "middle", "bottom", "texttop") && say("vertical-align", align == "texttop" ? "text-top" : align)
      align in ("absmiddle", "abscenter") && say("vertical-align", "middle")
    end
    has("hspace") && (say("margin-left", measure(a("hspace"))); say("margin-right", measure(a("hspace"))))
    has("vspace") && (say("margin-top", measure(a("vspace"))); say("margin-bottom", measure(a("vspace"))))
  elseif tag in MEDIA_TAGS
    has("width") && say("width", measure(a("width")))
    has("height") && say("height", measure(a("height")))
    tag == "iframe" && has("frameborder") && a("frameborder") in ("0", "no") && say("border-style", "none")
  elseif tag == "font"
    has("color") && say("color", a("color"))
    has("face") && say("font-family", a("face"))
    if has("size") && (m = match(r"^([+-]?)(\d+)", a("size"))) !== nothing
      n = Base.parse(Int, m[2])
      n = m[1] == "+" ? 3 + n : m[1] == "-" ? 3 - n : n
      say("font-size", FONT_SIZES[clamp(n, 1, 7)])
    end
  elseif tag == "hr"
    has("width") && say("width", measure(a("width")))
    has("size") && say("height", measure(a("size")))
    if has("color")
      say("border-color", a("color"))
      say("background-color", a("color"))
      say("border-style", "solid")
    end
    if has("align")
      align = lower_strip(a("align"))
      align == "left" && (say("margin-left", "0"); say("margin-right", "auto"))
      align == "right" && (say("margin-left", "auto"); say("margin-right", "0"))
    end
  elseif tag in LIST_TAGS
    if has("type")
      kind = a("type")
      say("list-style-type", get(LIST_KINDS, kind, lowercase(kind)))
    end
  elseif tag == "br"
    if has("clear")
      clear = lower_strip(a("clear"))
      say("clear", clear == "all" ? "both" : clear)
    end
  elseif tag == "textarea"
    cols = has("cols") ? something(tryparse(Int, a("cols")), 20) : 20
    rows = has("rows") ? something(tryparse(Int, a("rows")), 2) : 2
    # As wide as so many letters and the bar that scrolls it, and as tall as so many lines
    say("width", "calc($(round(0.6 * cols, digits=2))em + 18px)")
    say("height", "$(round(rows * 13 / 11, digits=3))em")
  elseif tag == "input" && has("size") && (n = tryparse(Int, a("size"))) !== nothing && n > 0
    say("width", "$(round(0.55 * n + 0.6, digits=2))em")
  end
  out
end
hints(e::Element) = hints!(Pair{String,String}[], e)

# --- the style of each element ------------------------------------------------------------

"The rules of a page, and which of them can be for an element, by what the last part of its selector asks"
struct Index
  ids::Dict{String,Vector{Rule}}
  classes::Dict{String,Vector{Rule}}
  tags::Dict{String,Vector{Rule}}
  attrs::Dict{String,Vector{Rule}}
  roots::Vector{Rule}
  universal::Vector{Rule}   # bare `*` / `*::before` / `*::after` rules (always match every element without calling `matches`)
  hosts::Vector{Rule}       # `:host` / `:host(...)` rules (only tested on shadow hosts, never on light DOM)
  rest::Vector{Rule}
end

function _push_unique_rule!(bucket::Vector{Rule}, r::Rule)
  (!isempty(bucket) && bucket[end] === r) || any(x -> x === r, bucket) || push!(bucket, r)
end

function _index_branch_bucket(s::Index, sp)
  !isempty(sp.id) && return get!(() -> Rule[], s.ids, sp.id)
  !isempty(sp.classes) && return get!(() -> Rule[], s.classes, sp.classes[1])
  !isempty(sp.tag) && return get!(() -> Rule[], s.tags, sp.tag)
  !isempty(sp.attrs) && return get!(() -> Rule[], s.attrs, sp.attrs[1][1])
  nothing
end

Index(rules) = begin
  s = Index(Dict{String,Vector{Rule}}(), Dict{String,Vector{Rule}}(), Dict{String,Vector{Rule}}(), Dict{String,Vector{Rule}}(), Rule[], Rule[], Rule[], Rule[])
  for r in rules
    p = r.selector.pseudo
    (p == :none || p == :before || p == :after || p == :marker) || continue
    part = r.selector.parts[1]
    any(x -> x[1] == :never, part.pseudos) && continue
    if any(x -> x[1] == :host, part.pseudos)
      push!(s.hosts, r)
      continue
    end
    if !isempty(part.id)
      push!(get!(() -> Rule[], s.ids, part.id), r)
    elseif !isempty(part.classes)
      push!(get!(() -> Rule[], s.classes, part.classes[1]), r)
    elseif !isempty(part.tag)
      push!(get!(() -> Rule[], s.tags, part.tag), r)
    elseif !isempty(part.attrs)
      push!(get!(() -> Rule[], s.attrs, part.attrs[1][1]), r)
    elseif any(x -> x[1] == :root, part.pseudos)
      push!(s.roots, r)
    elseif length(r.selector.parts) == 1 && isempty(part.pseudos)
      push!(s.universal, r)
    else
      # Try to index `:is(...)` / `:where(...)` rules into concrete buckets when every branch has a key
      indexed = false
      for (pk, pv) in part.pseudos
        if (pk == :is || pk == :where) && pv isa Vector{Selector} && !isempty(pv)
          all_ok = true
          for sel in pv
            sp = sel.parts[1]
            if isempty(sp.id) && isempty(sp.classes) && isempty(sp.tag) && isempty(sp.attrs)
              all_ok = false
              break
            end
          end
          if all_ok
            for sel in pv
              b = _index_branch_bucket(s, sel.parts[1])
              b !== nothing && _push_unique_rule!(b, r)
            end
            indexed = true
            break
          end
        end
      end
      indexed || push!(s.rest, r)
    end
  end
  s
end

@inline function try_rules(f, rules::Vector{Rule}, e::Element, anc_bits::Bloom, parent_bits::Bloom, state_bits::UInt8)
  @inbounds for r in rules
    sel = r.selector
    ((sel.state_mask & state_bits) == sel.state_mask) &&
    bloom_has(parent_bits, sel.parent_mask) &&
    bloom_has(anc_bits, sel.anc_mask) &&
    matches(sel, e) && f(r)
  end
  nothing
end

"Call `f` with each rule of `s` that's for the element `e`, or for a part of it"
each_rule(f, s::Index, e::Element, anc_bits::Bloom=BLOOM_ALL, parent_bits::Bloom=BLOOM_ALL, state_bits::UInt8=UInt8(0x0f)) = begin
  if !isempty(s.ids)
    id = attr(e, "id")
    if !isempty(id)
      rules = get(s.ids, id, nothing)
      rules === nothing || try_rules(f, rules, e, anc_bits, parent_bits, state_bits)
    end
  end
  if !isempty(s.classes)
    cls = attr(e, "class")
    if !isempty(cls)
      each_token(cls) do k
        rules = get(s.classes, k, nothing)
        rules === nothing || try_rules(f, rules, e, anc_bits, parent_bits, state_bits)
      end
    end
  end
  if !isempty(s.tags)
    rules = get(s.tags, e.tag, nothing)
    rules === nothing || try_rules(f, rules, e, anc_bits, parent_bits, state_bits)
  end
  if !isempty(s.attrs) && !isempty(e.attrs)
    for k in keys(e.attrs)
      rules = get(s.attrs, k, nothing)
      rules === nothing || try_rules(f, rules, e, anc_bits, parent_bits, state_bits)
    end
  end
  if e.parent === nothing && !isempty(s.roots)
    try_rules(f, s.roots, e, anc_bits, parent_bits, state_bits)
  end
  if !isempty(s.universal)
    @inbounds for r in s.universal
      f(r)
    end
  end
  !isempty(s.rest) && try_rules(f, s.rest, e, anc_bits, parent_bits, state_bits)
  nothing
end

const BROWSER_INDEX = Index(BROWSER)
const QUIRKS_INDEX = Index(QUIRKS)

"The style of each element of a page, and of the parts of an element that the page's CSS makes"
mutable struct Look
  styles::IdDict{Element,Style}
  before::IdDict{Element,Style}
  after::IdDict{Element,Style}
  marker::IdDict{Element,Style}
  sheet::Stylesheet
  contained::Bool                # some rule asks how big the box that an element is in is (@container)
  until::Float64                 # how many seconds after the page was first shown its last animation stops: Inf for one that never does, 0 with none
end
Base.getindex(l::Look, e::Element) = l.styles[e]
Base.haskey(l::Look, e::Element) = haskey(l.styles, e)
Base.get(l::Look, e::Element, default) = get(l.styles, e, default)

# One declaration that's for an element: whether it's !important, where it's from (0 the browser, 1 the tag, 2 the page, 3 the
# element's own style, 4 an animation), its layer, how specific its rule is, its order, and what it declares
const Found = Tuple{Bool,Int,Int,NTuple{3,Int},Int,String,String}

# --- what moves ---------------------------------------------------------------------------

"One animation that an element's style names"
struct Motion
  name::String       # of its @keyframes
  long::Float64      # how many seconds one run takes
  delay::Float64     # how many seconds it waits before the first run
  count::Float64     # how many runs: Inf for one that never stops
  way::Symbol        # :normal, :reverse, :alternate or :alternate_reverse
  fill::Symbol       # :none, :forwards, :backwards or :both: whether it shows before its first run and after its last
  ease::String       # how it speeds up and slows down between two steps, as CSS writes it
  paused::Bool
end

"One change of an element's style that takes time: a `transition`"
struct Run
  field::Symbol      # the part of the style that changes
  from::Any
  to::Any
  start::Float64     # how many seconds after the page was first shown the change was seen
  long::Float64      # how many seconds it takes
  delay::Float64     # how many seconds it waits first
  ease::String       # how it speeds up and slows down, as CSS writes it
  name::String       # the property, as CSS names it
end
const NO_RUNS = Run[]

"What a clock keeps of an element from one time that its styles are worked out to the next"
struct Shown
  style::Any         # the element's style as it is with no change under way
  runs::Vector{Run}  # the changes that are under way
  busy::Bool         # an animation of the element was running
end

"""
What a page that changes with time keeps from one layout to the next: when
each of its animations started, and each element's style the last time, with
the changes of it that take time (`transition`). A page that's laid out again
and again as time passes is given the same clock each time. So an animation
that an element gets later starts then, and a style that changes takes the
time that its `transition` says.

The styles of a page can be worked out several times for one layout. What
the clock keeps changes only when `commit!` is called, after the last time.
`events!` gives what ended since it was last asked, for a page's scripts.
"""
mutable struct Clock
  began::IdDict{Any,Dict{String,Tuple{Float64,Bool}}}   # for an element, or an element and its part: when each of its animations was first seen, and whether its end was told
  shown::IdDict{Any,Shown}
  ended::Vector{Tuple{Any,String,String,Float64}}       # what ended: the element, "animationend" or "transitionend", the animation's or the property's name, and how long it took
  nextbegan::IdDict{Any,Dict{String,Tuple{Float64,Bool}}}   # what these three will be once the styles that are being worked out are the page's
  nextshown::IdDict{Any,Shown}
  nextended::Vector{Tuple{Any,String,String,Float64}}
end
Clock() = Clock(IdDict{Any,Dict{String,Tuple{Float64,Bool}}}(), IdDict{Any,Shown}(), Tuple{Any,String,String,Float64}[],
                IdDict{Any,Dict{String,Tuple{Float64,Bool}}}(), IdDict{Any,Shown}(), Tuple{Any,String,String,Float64}[])

"Start to work the styles out again: what the last time noted and didn't commit is dropped"
again!(k::Clock) = (empty!(k.nextbegan); empty!(k.nextshown); empty!(k.nextended); delete!(PENDING_MEMO, k); delete!(PENDING_CONTAINERS, k); delete!(PENDING_ANIMS, k); k)

"""
When the animation `name` of `who` started: now, `at` seconds after the page
was first shown, unless the clock has met it before. With `over`, the
animation has ended, and that's noted for `events!` the first time.
"""
started!(k::Clock, who, name, at; over=NaN) = begin
  start, told = get(get(k.began, who, NO_STARTS), name, (Float64(at), false))
  if !isnan(over) && !told
    told = true
    push!(k.nextended, (who, "animationend", String(name), Float64(over)))
  end
  get!(() -> Dict{String,Tuple{Float64,Bool}}(), k.nextbegan, who)[name] = (start, told)
  start
end
const NO_STARTS = Dict{String,Tuple{Float64,Bool}}()

"The styles that were just worked out are the page's: keep what they noted. An animation that the page has no more is forgotten, so one that comes back starts again."
commit!(k::Clock) = begin
  k.began, k.nextbegan = k.nextbegan, IdDict{Any,Dict{String,Tuple{Float64,Bool}}}()
  k.shown, k.nextshown = k.nextshown, IdDict{Any,Shown}()
  act = Pair{Any,Shown}[]
  for (who, sh) in k.shown
    (sh.busy || !isempty(sh.runs)) && push!(act, who => sh)
  end
  ACTIVE_SHOWN[k] = act
  append!(k.ended, k.nextended)
  empty!(k.nextended)
  pa = pop!(PENDING_ANIMS, k, nothing)
  if pa === nothing || isempty(pa)
    delete!(ACTIVE_ANIMS, k)
  else
    ACTIVE_ANIMS[k] = pa
  end
  memo = pop!(PENDING_MEMO, k, nothing)
  if memo !== nothing
    STYLE_MEMO[k] = memo
    if haskey(PENDING_CONTAINERS, k)
      pc = pop!(PENDING_CONTAINERS, k)
      if pc === nothing
        delete!(MEMO_CONTAINERS, k)
      else
        MEMO_CONTAINERS[k] = pc
      end
    else
      delete!(MEMO_CONTAINERS, k)
    end
    st = get(TRACKED_DIRTY, memo.root, nothing)
    if st !== nothing
      st.all = false
      empty!(st.els)
      empty!(st.subtrees)
    end
    ss = get(TRACKED_SELF, memo.root, nothing)
    ss === nothing || empty!(ss)
    sa = get(TRACKED_ATTRS, memo.root, nothing)
    sa === nothing || empty!(sa)
    sc = get(TRACKED_CHILDREN, memo.root, nothing)
    sc === nothing || empty!(sc)
  else
    delete!(STYLE_MEMO, k)
    delete!(MEMO_CONTAINERS, k)
  end
  k
end

"What ended since this was last asked: for each, the element, \"animationend\" or \"transitionend\", the animation's or the property's name, and how many seconds it took"
events!(k::Clock) = (out = copy(k.ended); empty!(k.ended); out)

const WAYS = Dict("normal" => :normal, "reverse" => :reverse, "alternate" => :alternate, "alternate-reverse" => :alternate_reverse)
const FILLS = Dict("none" => :none, "forwards" => :forwards, "backwards" => :backwards, "both" => :both)
const EASES = Dict("ease" => (0.25, 0.1, 0.25, 1.0), "ease-in" => (0.42, 0.0, 1.0, 1.0), "ease-out" => (0.0, 0.0, 0.58, 1.0), "ease-in-out" => (0.42, 0.0, 0.58, 1.0))
const NO_MOTIONS = Motion[]

const TIME_CTX = Context(0.0, 16.0, false, 0.0)

"How many seconds a time like `1.5s`, `200ms`, or `calc(min(2, 4) * 35ms)` is, or nothing"
seconds(v) = begin
  m = match(r"^([+-]?(?:[0-9]*\.)?[0-9]+)(s|ms)$", v)
  m !== nothing && return Base.parse(Float64, m[1]) / (m[2] == "ms" ? 1000 : 1)
  occursin(r"^(?:calc|min|max|clamp)\(", v) || return nothing
  has_time = false
  norm = replace(v, r"([+-]?(?:[0-9]*\.)?[0-9]+)(ms|s)\b" => s -> begin
    has_time = true
    endswith(s, "ms") ? string(Base.parse(Float64, s[1:end-2]) / 1000) : s[1:end-1]
  end)
  has_time || return nothing
  res = math(norm, TIME_CTX)
  res isa Float64 && isfinite(res) ? res : nothing
end

iseasing(w) = haskey(EASES, w) || w in ("linear", "step-start", "step-end") || occursin(r"^(cubic-bezier|steps|linear)\(", w)

"The animations that the declarations `found` give an element. `vars` holds the element's variables."
motions(found::Vector{Found}, vars) = begin
  names, longs, delays, counts = String[], Float64[], Float64[], Float64[]
  ways, fills, eases, states = Symbol[], Symbol[], String[], Bool[]
  list(v) = [String(strip(p)) for p in pieces(v, ',')]
  for x in found
    name = x[6]
    startswith(name, "-webkit-animation") && (name = name[9:end])
    startswith(name, "animation") || continue
    value = x[7]
    occursin("var(", value) && (value = substitute(value, n -> get(vars, n, nothing)))
    value === nothing && continue
    if name == "animation"
      foreach(empty!, (names, longs, delays, counts, ways, fills, eases, states))
      for one in list(value)
        who, times, count, way, fill, ease, paused = "none", Float64[], 1.0, :normal, :none, "ease", false
        named = false
        for word in terms(one)
          w = lowercase(word)
          if (t = seconds(w)) !== nothing
            push!(times, t)
          elseif w == "infinite"
            count = Inf
          elseif occursin(r"^[0-9.]+$", w) && (n = tryparse(Float64, w)) !== nothing
            count = n
          elseif iseasing(w)
            ease = w
          elseif haskey(WAYS, w)
            way = WAYS[w]
          elseif haskey(FILLS, w) && (w != "none" || named)
            fill = FILLS[w]
          elseif w in ("running", "paused")
            paused = w == "paused"
          elseif !named
            who, named = String(strip(word, ['"', '\''])), true
          end
        end
        push!(names, who); push!(longs, get(times, 1, 0.0)); push!(delays, get(times, 2, 0.0)); push!(counts, count)
        push!(ways, way); push!(fills, fill); push!(eases, ease); push!(states, paused)
      end
    elseif name == "animation-name"
      names = [String(strip(n, ['"', '\''])) for n in list(value)]
    elseif name == "animation-duration"
      longs = [something(seconds(lowercase(v)), 0.0) for v in list(value)]
    elseif name == "animation-delay"
      delays = [something(seconds(lowercase(v)), 0.0) for v in list(value)]
    elseif name == "animation-iteration-count"
      counts = [lowercase(v) == "infinite" ? Inf : max(0.0, something(tryparse(Float64, v), 1.0)) for v in list(value)]
    elseif name == "animation-direction"
      ways = [get(WAYS, lowercase(v), :normal) for v in list(value)]
    elseif name == "animation-fill-mode"
      fills = [get(FILLS, lowercase(v), :none) for v in list(value)]
    elseif name == "animation-timing-function"
      eases = [lowercase(v) for v in list(value)]
    elseif name == "animation-play-state"
      states = [lowercase(v) == "paused" for v in list(value)]
    end
  end
  isempty(names) && return NO_MOTIONS
  pick(v, i, default) = isempty(v) ? default : v[mod1(i, length(v))]
  [Motion(n, pick(longs, i, 0.0), pick(delays, i, 0.0), pick(counts, i, 1.0), pick(ways, i, :normal), pick(fills, i, :none), pick(eases, i, "ease"), pick(states, i, false))
   for (i, n) in enumerate(names) if lowercase(n) != "none"]
end

"How far along a curve of CSS's `cubic-bezier(x1, y1, x2, y2)` is, `x` of the way through its time"
bezier(x1, y1, x2, y2, x) = begin
  (x <= 0 || x >= 1) && return clamp(x, 0.0, 1.0)
  at(a, b, t) = 3 * a * t * (1 - t)^2 + 3 * b * t^2 * (1 - t) + t^3
  lo, hi = 0.0, 1.0
  for _ in 1:40
    mid = (lo + hi) / 2
    at(x1, x2, mid) < x ? (lo = mid) : (hi = mid)
  end
  at(y1, y2, (lo + hi) / 2)
end

"How far a change has got, `x` of the way through its time, when it speeds up and slows down as `how` says: `ease`, `steps(4)` and the like"
eased(how::AbstractString, x) = begin
  how == "linear" && return x
  curve = get(EASES, how, nothing)
  curve === nothing || return bezier(curve..., x)
  how == "step-start" && return 1.0
  how == "step-end" && return x >= 1 ? 1.0 : 0.0
  if (m = match(r"^cubic-bezier\(([^)]*)\)$", how)) !== nothing
    n = [tryparse(Float64, strip(p)) for p in split(m[1], ',')]
    return length(n) == 4 && !any(isnothing, n) ? bezier(clamp(n[1], 0, 1), n[2], clamp(n[3], 0, 1), n[4], x) : x
  elseif (m = match(r"^steps\(\s*([0-9]+)\s*(?:,\s*([a-z-]+)\s*)?\)$", how)) !== nothing
    n = max(1, Base.parse(Int, m[1]))
    x >= 1 && return 1.0
    done = floor(x * n)
    jump = something(m[2], "end")
    return jump in ("start", "jump-start") ? (done + 1) / n : jump == "jump-none" ? (n == 1 ? 0.0 : done / (n - 1)) : jump == "jump-both" ? (done + 1) / (n + 1) : done / n
  elseif (m = match(r"^linear\(([^)]*)\)$", how)) !== nothing
    # The points of a line with corners: each is how far the change has got, and where in the time that is
    points = Tuple{Float64,Float64}[]
    parts = [split(strip(p)) for p in split(m[1], ',')]
    for (i, p) in enumerate(parts)
      y = isempty(p) ? nothing : tryparse(Float64, p[1])
      y === nothing && return x
      at = length(p) > 1 && endswith(p[2], '%') ? something(tryparse(Float64, chop(p[2])), NaN) / 100 : i == 1 ? 0.0 : i == length(parts) ? 1.0 : NaN
      push!(points, (at, y))
    end
    isempty(points) && return x
    # A point with no place is spread evenly between the ones that have a place
    i = 1
    while i <= length(points)
      if isnan(points[i][1])
        j = something(findnext(p -> !isnan(p[1]), points, i), length(points))
        from = points[i-1][1]
        to = isnan(points[j][1]) ? 1.0 : points[j][1]
        for k in i:j-1
          points[k] = (from + (to - from) * (k - i + 1) / (j - i + 1), points[k][2])
        end
        i = j
      end
      i += 1
    end
    j = something(findfirst(p -> p[1] >= x, points), length(points))
    j == 1 && return points[1][2]
    (x0, y0), (x1, y1) = points[j-1], points[j]
    return x1 > x0 ? y0 + (y1 - y0) * (x - x0) / (x1 - x0) : y1
  end
  x
end

# --- a value between two ------------------------------------------------------------------

between(a::Float64, b::Float64, t) = a + (b - a) * t

"""
The value that's `t` of the way from `a` to `b`: 0 gives `a` and 1 gives `b`.
Two numbers, two lengths, two colours, two shadows and two transforms have
values between them. Anything else is `a` for the first half and `b` after.
"""
mix(a, b, t) = a === b || t < 0.5 ? a : b
mix(a::Float64, b::Float64, t) = a == b ? a : isfinite(a) && isfinite(b) ? between(a, b, t) : t < 0.5 ? a : b
mix(a::Int, b::Int, t) = a == b || a == NO_Z || b == NO_Z ? (t < 0.5 ? a : b) : round(Int, between(Float64(a), Float64(b), t))
simple(l::Len) = !l.auto && l.how == :length && l.math === nothing
mix(a::Len, b::Len, t) = a === b ? a : simple(a) && simple(b) ? Len(between(a.px, b.px, t), between(a.pct, b.pct, t), between(a.em, b.em, t), false, :length, nothing) : t < 0.5 ? a : b
mix(a::Size, b::Size, t) = a == b ? a : a.kind == b.kind ?
  (a.kind == :fr ? Size(:fr, ZERO, between(a.fr, b.fr, t)) : a.kind == :length ? Size(:length, mix(a.len, b.len, t), 0.0) : a) :
  (t < 0.5 ? a : b)
mix(a::Track, b::Track, t) = Track(mix(a.min, b.min, t), mix(a.max, b.max, t))
mix(a::Template, b::Template, t) =
  a === b ? a :
  (length(a.tracks) == length(b.tracks) && isempty(a.again) && isempty(b.again) && isempty(a.after) && isempty(b.after)) ?
    Template(Track[mix(x, y, t) for (x, y) in zip(a.tracks, b.tracks)], a.again, a.after, a.fit, t < 0.5 ? a.names : b.names) :
  (t < 0.5 ? a : b)
mix(a::UInt32, b::UInt32, t) = begin
  (a == b || a == CURRENT || b == CURRENT) && return t < 0.5 ? a : b
  part(x, k) = Float64((x >> k) & 0xff)
  αa, αb = part(a, 24) / 255, part(b, 24) / 255
  α = between(αa, αb, t)
  α <= 0 && return 0x00000000
  # A colour that's see-through pulls the other less far towards itself
  one(k) = round(UInt32, clamp((part(a, k) * αa * (1 - t) + part(b, k) * αb * t) / α, 0.0, 255.0))
  round(UInt32, clamp(α, 0.0, 1.0) * 255) << 24 | one(16) << 16 | one(8) << 8 | one(0)
end
mix(a::Tuple, b::Tuple, t) = begin
  a === b && return a
  # A word in it, like the `px` of a line height, says what its numbers mean: with two words, there's nothing between
  (length(a) != length(b) || any(i -> a[i] isa Union{Symbol,Bool,AbstractString} && a[i] != b[i], eachindex(a))) && return t < 0.5 ? a : b
  map((x, y) -> mix(x, y, t), a, b)
end
mix(a::Vector{T}, b::Vector{T}, t) where T<:Union{Tuple,Len} = a === b ? a : length(a) == length(b) ? T[mix(x, y, t) for (x, y) in zip(a, b)] : t < 0.5 ? a : b
mix(a::Vector{Any}, b::Vector{Any}, t) = a === b ? a : length(a) == length(b) ? Any[mix(x, y, t) for (x, y) in zip(a, b)] : t < 0.5 ? a : b

mix(a::Shade, b::Shade, t) = Shade(between(a.dx, b.dx, t), between(a.dy, b.dy, t), between(a.blur, b.blur, t), between(a.spread, b.spread, t), mix(a.color, b.color, t), a.inset)
mix(a::Vector{Shade}, b::Vector{Shade}, t) = begin
  a === b && return a
  n = max(length(a), length(b))
  # A shadow that only one of them has comes out of nothing
  one(v, other, i) = i <= length(v) ? v[i] : Shade(0.0, 0.0, 0.0, 0.0, 0x00000000, other[i].inset)
  pairs = [(one(a, b, i), one(b, a, i)) for i in 1:n]
  any(p -> p[1].inset != p[2].inset, pairs) ? (t < 0.5 ? a : b) : Shade[mix(x, y, t) for (x, y) in pairs]
end

"The step of a filter that changes nothing, of the kind of `e`"
still(e::Effect) = Effect(e.kind, e.kind in (:brightness, :contrast, :opacity, :saturate) ? 1.0 : 0.0, 0.0, 0.0, 0x00000000)
mix(a::Effect, b::Effect, t) = Effect(a.kind, between(a.x, b.x, t), between(a.y, b.y, t), between(a.z, b.z, t), mix(a.color, b.color, t))
mix(a::Vector{Effect}, b::Vector{Effect}, t) = begin
  a === b && return a
  isempty(a) && return Effect[mix(still(y), y, t) for y in b]
  isempty(b) && return Effect[mix(x, still(x), t) for x in a]
  length(a) == length(b) && all(i -> a[i].kind == b[i].kind, eachindex(a)) ? Effect[mix(x, y, t) for (x, y) in zip(a, b)] : t < 0.5 ? a : b
end

const SAME_TURN = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)
"The step of a transform that changes nothing, of the kind of `t`"
still(t::Turn) = Turn(t.kind, ZERO, ZERO, t.kind == :matrix ? SAME_TURN : (0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
mix(a::Turn, b::Turn, t) = Turn(a.kind, mix(a.x, b.x, t), mix(a.y, b.y, t), map((x, y) -> between(x, y, t), a.n, b.n))

"The six numbers of the matrix of one step of a transform that has no percent in it"
six(t::Turn) = t.kind == :move ? (1.0, 0.0, 0.0, 1.0, t.x.px, t.y.px) : t.kind == :spin ? (cos(t.n[1]), sin(t.n[1]), -sin(t.n[1]), cos(t.n[1]), 0.0, 0.0) : t.n
after(m, n) = (m[1] * n[1] + m[3] * n[2], m[2] * n[1] + m[4] * n[2], m[1] * n[3] + m[3] * n[4], m[2] * n[3] + m[4] * n[4],
               m[1] * n[5] + m[3] * n[6] + m[5], m[2] * n[5] + m[4] * n[6] + m[6])

"What a matrix does, apart: how far it moves, how much it stretches across and down, how far it slants and how far it turns"
parts(m) = begin
  a, b, c, d = m[1:4]
  sx = hypot(a, b)
  sx == 0 || (a /= sx; b /= sx)
  slant = a * c + b * d
  c -= a * slant
  d -= b * slant
  sy = hypot(c, d)
  sy == 0 || (c /= sy; d /= sy; slant /= sy)
  a * d < b * c && (a = -a; b = -b; slant = -slant; sx = -sx)
  (m[5], m[6], sx, sy, slant, atan(b, a))
end

mix(a::Vector{Turn}, b::Vector{Turn}, t) = begin
  a === b && return a
  isempty(a) && return Turn[mix(still(y), y, t) for y in b]
  isempty(b) && return Turn[mix(x, still(x), t) for x in a]
  length(a) == length(b) && all(i -> a[i].kind == b[i].kind, eachindex(a)) && return Turn[mix(x, y, t) for (x, y) in zip(a, b)]
  # Two lists of other steps: each as one matrix, and between what the two matrices do. That needs lengths in px.
  whole(v) = all(s -> s.kind != :move || (simple(s.x) && simple(s.y) && s.x.pct == 0 && s.y.pct == 0 && s.x.em == 0 && s.y.em == 0), v)
  (whole(a) && whole(b)) || return t < 0.5 ? a : b
  pa, pb = parts(foldl(after, six.(a); init=SAME_TURN)), parts(foldl(after, six.(b); init=SAME_TURN))
  turn = pb[6] - pa[6]
  turn > π ? (turn -= 2π) : turn < -π ? (turn += 2π) : nothing   # the short way round
  x, y, sx, sy, slant = (between(pa[i], pb[i], t) for i in 1:5)
  r = pa[6] + turn * t
  m = after(after((cos(r), sin(r), -sin(r), cos(r), x, y), (1.0, 0.0, slant, 1.0, 0.0, 0.0)), (sx, 0.0, 0.0, sy, 0.0, 0.0))
  Turn[Turn(:matrix, ZERO, ZERO, m)]
end

@eval Base.copy(s::Style) = Style($((:(getfield(s, $(QuoteNode(f)))) for f in fieldnames(Style))...))
@eval mix!(s::Style, a::Style, b::Style, t) = begin
  $((:(s.$f = mix(a.$f, b.$f, t)) for f in fieldnames(Style))...)
  s
end

"Each property that `name: value` stands for, with its value: the four sides of a `margin`, and the like"
longhands!(out, name, value) = begin
  if !haskey(PROPS, name)
    longer = expand(name, value)
    if longer !== nothing
      foreach(((n, v),) -> longhands!(out, n, v), longer)
      return out
    end
    m = match(r"^-(?:webkit|moz|ms|o)-(.+)$", name)
    m === nothing || return longhands!(out, m[1], value)
  end
  push!(out, String(name) => String(value))
  out
end

"""
Give `s` the look that the steps of a @keyframes make of it, `p` of the way
through one run: 0 at its start and 1 at its end. A property that a step says
nothing of goes from the step before that says it to the next that does, and
from or to what `s` has when there's none. `how` is how the change speeds up
and slows down between two steps.
"""
pose!(s::Style, steps, p, how, c::Context, parent::Style) = begin
  said = Dict{String,Vector{Tuple{Float64,String,String}}}()   # for each property: where it's said, its value there, and how it goes on from there
  order = String[]
  vars = s.vars
  for (at, declared) in steps
    own = how
    for d in declared
      d.name == "animation-timing-function" && (own = lowercase(strip(d.value)))
    end
    for d in declared
      (d.name == "animation-timing-function" || startswith(d.name, "--")) && continue
      value = occursin("var(", d.value) ? substitute(d.value, n -> get(vars, n, nothing)) : d.value
      value === nothing && continue
      for (name, v) in longhands!(Pair{String,String}[], d.name, value)
        list = get!(() -> (push!(order, name); Tuple{Float64,String,String}[]), said, name)
        i = findfirst(x -> x[1] == at, list)
        i === nothing ? push!(list, (at, v, own)) : (list[i] = (at, v, own))
      end
    end
  end
  # The properties that are between the same two steps go together
  groups = Dict{Tuple{Float64,Float64,String},Vector{Tuple{String,Union{String,Nothing},Union{String,Nothing}}}}()
  spans = Tuple{Float64,Float64,String}[]
  for name in order
    list = said[name]
    i, j = findlast(x -> x[1] <= p, list), findfirst(x -> x[1] > p, list)
    span = (i === nothing ? 0.0 : list[i][1], j === nothing ? 1.0 : list[j][1], i === nothing ? how : list[i][3])
    push!(get!(() -> (push!(spans, span); valtype(groups)()), groups, span), (name, i === nothing ? nothing : list[i][2], j === nothing ? nothing : list[j][2]))
  end
  for span in spans
    a, b = copy(s), copy(s)
    for (name, from, to) in groups[span]
      from === nothing || set!(a, name, from, c, parent)
      to === nothing || set!(b, name, to, c, parent)
    end
    mix!(s, a, b, span[2] > span[1] ? eased(span[3], (p - span[1]) / (span[2] - span[1])) : 0.0)
  end
  s
end

"How far through a run the animation `m` is, `t` seconds after it started, or nothing when it shows nothing then"
progress(m::Motion, t) = begin
  t -= m.delay
  whole = m.long <= 0 ? 0.0 : m.long * m.count
  run, p = if t < 0
    m.fill in (:backwards, :both) || return nothing
    (0.0, 0.0)
  elseif t >= whole || m.long <= 0
    m.fill in (:forwards, :both) || return nothing
    isfinite(m.count) || return nothing
    # It stays as its last run ended
    m.count == 0 ? (0.0, 0.0) : isinteger(m.count) ? (m.count - 1, 1.0) : (floor(m.count), m.count - floor(m.count))
  else
    n = t / m.long
    (floor(n), n - floor(n))
  end
  back = m.way == :reverse || (m.way == :alternate && isodd(Int(run))) || (m.way == :alternate_reverse && iseven(Int(run)))
  back ? 1 - p : p
end

"""
Give `s` what its animations make of it `at` seconds after the page was first
shown, and say when the last of them stops: Inf for one that never does, and
0 with none. With no time, an animation that ends and stays is shown as it
ends, and the others show nothing: that's the page as it comes to rest.
`start(name, over)` gives when an animation of the element started, and is
told how many seconds the animation took once it's over: NaN before that.
"""
move!(s::Style, found::Vector{Found}, frames, c::Context, parent::Style, at, start) = begin
  until = 0.0
  for m in motions(found, s.vars)
    steps = get(frames, m.name, nothing)
    steps === nothing && continue
    began = start(m.name, NaN)
    stops = began + m.delay + m.long * m.count
    m.paused || m.long <= 0 || (until = max(until, stops))
    # An animation that's over is noted, for the page's scripts
    at === nothing || m.paused || m.long <= 0 || at < stops || start(m.name, m.long * m.count)
    p = progress(m, at === nothing ? Inf : m.paused ? 0.0 : at - began)
    p === nothing || pose!(s, steps, p, m.ease, c, parent)
  end
  until
end

# --- changes that take time ---------------------------------------------------------------

"What a `transition` says of one property: how long a change of it takes"
struct Glide
  what::String       # the property, or "all"
  long::Float64
  delay::Float64
  ease::String
end
const NO_GLIDES = Glide[]

"The transitions that the declarations `found` give an element. `vars` holds the element's variables."
glides(found::Vector{Found}, vars) = begin
  whats, longs, delays, eases = String[], Float64[], Float64[], String[]
  said = false
  list(v) = [String(strip(p)) for p in pieces(v, ',')]
  for x in found
    name = x[6]
    (startswith(name, "transition") || startswith(name, "-webkit-transition")) || continue
    name[1] == '-' && (name = name[9:end])
    value = x[7]
    occursin("var(", value) && (value = substitute(value, n -> get(vars, n, nothing)))
    value === nothing && continue
    said = true
    if name == "transition"
      foreach(empty!, (whats, longs, delays, eases))
      for one in list(value)
        what, times, ease = "all", Float64[], "ease"
        for word in terms(one)
          w = lowercase(word)
          (t = seconds(w)) !== nothing ? push!(times, t) : iseasing(w) ? (ease = w) : (what = w)
        end
        push!(whats, what); push!(longs, get(times, 1, 0.0)); push!(delays, get(times, 2, 0.0)); push!(eases, ease)
      end
    elseif name == "transition-property"
      whats = lowercase.(list(value))
    elseif name == "transition-duration"
      longs = [something(seconds(lowercase(v)), 0.0) for v in list(value)]
    elseif name == "transition-delay"
      delays = [something(seconds(lowercase(v)), 0.0) for v in list(value)]
    elseif name == "transition-timing-function"
      eases = [lowercase(v) for v in list(value)]
    end
  end
  said || return NO_GLIDES
  isempty(whats) && push!(whats, "all")
  pick(v, i, default) = isempty(v) ? default : v[mod1(i, length(v))]
  [Glide(w, pick(longs, i, 0.0), pick(delays, i, 0.0), pick(eases, i, "ease")) for (i, w) in enumerate(whats) if w != "none"]
end

# The parts of a style that a property with several parts changes, where `expand` can't say
const SEVERAL = Dict("background" => [:background, :image, :bgposition, :bgsize], "border" => [:border, :bordercolor], "border-color" => [:bordercolor],
                     "border-width" => [:border], "border-radius" => [:radius, :radiusv], "outline" => [:outline, :outlinecolor, :outlineoffset],
                     "font" => [:size, :weight, :lineheight], "flex" => [:grow, :shrink, :basis], "text-decoration" => [:decocolor, :decothick],
                     "inset" => [:inset], "margin" => [:margin], "padding" => [:padding], "gap" => [:gap])
const EVERY_PART = Symbol[f for f in fieldnames(Style) if f != :vars]
const PARTS = Dict{String,Vector{Symbol}}()

"The parts of a style that the property `name` changes: all of them for `all`"
parts_of(name::AbstractString) = name == "all" ? EVERY_PART : begin
  length(PARTS) > 512 && empty!(PARTS)
  get!(PARTS, name) do
    haskey(PROPS, name) && return Symbol[PROPS[name].field]
    haskey(SEVERAL, name) && return SEVERAL[name]
    longer = try longhands!(Pair{String,String}[], name, "initial") catch; Pair{String,String}[] end
    unique!(Symbol[PROPS[n].field for (n, _) in longer if haskey(PROPS, n)])
  end
end

"The name that CSS has for the part `field` of a style, for the side of it that differs between `old` and `new`"
property(field::Symbol, old, new) = begin
  side = old isa Tuple && new isa Tuple && length(old) == length(new) ? something(findfirst(i -> !same(old[i], new[i]), eachindex(old)), 0) : 0
  names = sort!([n for (n, p) in PROPS if p.field == field && (p.side == 0 || p.side == side) && n[1] != '-']; by=n -> (length(n), n))
  isempty(names) ? String(field) : names[1]
end

same(a, b) = a === b || isequal(a, b)

@eval function styles_equal(a::Style, b::Style)
  a === b && return true
  $((:(same(a.$f, b.$f) || return false) for f in fieldnames(Style) if f != :vars)...)
  true
end

const USED_VARS_CACHE = IdDict{Vector{Rule},Set{String}}()
const INLINE_USED_VARS = WeakKeyDict{Element,Set{String}}()
const EMPTY_STR_SET = Set{String}()
const CURRENT_USED_VARS = Ref{Set{String}}(EMPTY_STR_SET)
const CURRENT_INLINE_VARS = Ref{Set{String}}(EMPTY_STR_SET)

function scan_vars!(out::Set{String}, s::AbstractString)
  occursin("var(", s) || return false
  added = false
  i = 1
  n = lastindex(s)
  while i <= n
    r = findnext("var(", s, i)
    r === nothing && break
    j = nextind(s, last(r))
    while j <= n && (s[j] == ' ' || s[j] == '\t' || s[j] == '\n' || s[j] == '\r')
      j = nextind(s, j)
    end
    k = j
    while k <= n
      c = s[k]
      (c == ',' || c == ')' || c == ' ' || c == '\t' || c == '\n' || c == '\r') && break
      k = nextind(s, k)
    end
    if k > j
      nm = String(SubString(s, j, prevind(s, k)))
      if startswith(nm, "--") && !(nm in out)
        push!(out, nm)
        added = true
      end
    end
    i = k
  end
  added
end

function get_used_vars(idx::Index, css::Stylesheet)
  hit = get(USED_VARS_CACHE, idx.rest, nothing)
  hit !== nothing && return hit
  out = Set{String}()
  scan_rules(rules::Vector{Rule}) = begin
    @inbounds for r in rules
      for d in r.prop_decls
        scan_vars!(out, d.value)
      end
      for d in r.var_decls
        scan_vars!(out, d.value)
      end
    end
  end
  for v in values(idx.ids); scan_rules(v); end
  for v in values(idx.classes); scan_rules(v); end
  for v in values(idx.tags); scan_rules(v); end
  for v in values(idx.attrs); scan_rules(v); end
  scan_rules(idx.roots)
  scan_rules(idx.rest)
  sidx = get(STARTING_INDEX_CACHE, idx.rest, nothing)
  if sidx !== nothing
    for v in values(sidx.ids); scan_rules(v); end
    for v in values(sidx.classes); scan_rules(v); end
    for v in values(sidx.tags); scan_rules(v); end
    for v in values(sidx.attrs); scan_rules(v); end
    scan_rules(sidx.roots)
    scan_rules(sidx.rest)
  end
  for stops in values(css.frames)
    for (_, decls) in stops
      for d in decls
        scan_vars!(out, d.value)
      end
    end
  end
  length(USED_VARS_CACHE) >= 64 && empty!(USED_VARS_CACHE)
  USED_VARS_CACHE[idx.rest] = out
  out
end

function _var_used(k::String, used::Set{String}, inline_used::Set{String})
  !startswith(k, "--") || k in used || k in inline_used
end

function vars_equal_used(a::VarDict, b::VarDict, used::Set{String}, inline_used::Set{String})
  a === b && return true
  if a.parent === b.parent
    # Fast path: both fork from the exact same parent VarDict; only compare their local delta keys!
    if a.big !== nothing
      for (k, _) in a.big
        _var_used(k, used, inline_used) && get(a, k, nothing) != get(b, k, nothing) && return false
      end
    else
      @inbounds for p in a.small
        k = p.first
        _var_used(k, used, inline_used) && get(a, k, nothing) != get(b, k, nothing) && return false
      end
    end
    if b.big !== nothing
      for (k, _) in b.big
        _var_used(k, used, inline_used) && get(a, k, nothing) != get(b, k, nothing) && return false
      end
    else
      @inbounds for p in b.small
        k = p.first
        _var_used(k, used, inline_used) && get(a, k, nothing) != get(b, k, nothing) && return false
      end
    end
    return true
  end
  fa = _vardict_flatten(a)
  fb = _vardict_flatten(b)
  for (k, v) in fa
    if _var_used(k, used, inline_used) && get(fb, k, nothing) != v
      return false
    end
  end
  for (k, _) in fb
    if _var_used(k, used, inline_used) && !haskey(fa, k)
      return false
    end
  end
  true
end

@eval function inherited_equal(a::Style, b::Style)
  a === b && return true
  a.display == b.display || return false
  $((:(same(a.$f, b.$f) || return false) for f in INHERITED if f != :vars)...)
  vars_equal_used(a.vars, b.vars, CURRENT_USED_VARS[], CURRENT_INLINE_VARS[])
end

const INHERIT_NON_INH = WeakKeyDict{Element,Bool}()
const LAST_STYLES_CHANGED = Ref{Bool}(true)
const LAST_CLEAN_ROOTS = Base.IdSet{Element}()

@inline same_opt_style(a::Union{Style,Nothing}, b::Union{Style,Nothing}) =
  a === b || (a !== nothing && b !== nothing && styles_equal(a, b))

"The value of a change, `t` seconds after it started to move. It stays at its last value once its time is over, which a page that drew no frame since may not know."
value(r::Run, t) = t <= 0 ? r.from : t >= r.long ? r.to : r.field == :visible ? (r.from || r.to) : mix(r.from, r.to, eased(r.ease, t / r.long))

# The parts of a style that are the colour of the text when nothing else is said, and whether the value `v` of one is that colour
const FOLLOWERS = (:bordercolor, :outlinecolor, :colrulecolor)
follows(v, color) = v isa Tuple ? all(x -> x == color, v) : v == color

# What says that every inherited part of a parent's style may be moving: the parent has an animation
const EVERY = Symbol[:every]

"""
Give `s`, the style that was just worked out for `who`, the changes of it that
take time, `at` seconds after the page was first shown. A part of the style
that isn't what the clock `k` saw the last time starts to change when a
`transition` of the element is for it, from what it looks like now. `found`
holds the element's declarations, and `parent` is its parent's style as it
looks now. `moving` names the parts of the parent's style that are changing:
what an element only has from its parent is no change of its own. `busy` says
that an animation of the element runs.

Gives the parts that are changing for what's in the element, and when the last
of the changes ends.
"""
change!(k::Clock, s::Style, parent::Style, found::Vector{Found}, who, moving, busy::Bool, at; starting::Union{Shown,Nothing}=nothing) = begin
  before = starting !== nothing ? starting : get(k.shown, who, nothing)
  runs = before === nothing ? NO_RUNS : before.runs
  # Fast path: when no transition is already running and the computed Style is identical to last frame, skip transition scanning completely!
  if before !== nothing && isempty(runs) && styles_equal(before.style::Style, s)
    going = busy ? EVERY : moving
    k.nextshown[who] = Shown(s, NO_RUNS, busy)
    return (going, 0.0)
  end
  has_trans = false
  @inbounds for x in found
    nm = x[6]
    if ncodeunits(nm) >= 10 && ((codeunit(nm, 1) == UInt8('t') && startswith(nm, "transition")) || (codeunit(nm, 1) == UInt8('-') && startswith(nm, "-webkit-transition")))
      has_trans = true
      break
    end
  end
  specs = has_trans ? glides(found, s.vars) : NO_GLIDES
  if before !== nothing && before.style !== s && !(isempty(specs) && isempty(runs))
    old = before.style::Style
    # What an animation changes is no change that takes time: not while it runs, and not at the layout that first sees it over
    still = busy || before.busy
    kept = Run[]
    # A change that's under way goes on while what it goes to is still the style
    pinned = PIN_TRANSITIONS[]
    unp = pinned ? get!(() -> IdDict{Any,Bool}(), UNPAINTED_RUNS, k) : get(UNPAINTED_RUNS, k, nothing)
    was_unp = unp !== nothing && haskey(unp, who)
    for r in runs
      if same(r.to, getfield(s, r.field))
        push!(kept, was_unp ? Run(r.field, r.from, r.to, at, r.long, r.delay, r.ease, r.name) : r)
      end
    end
    if !pinned && was_unp
      delete!(unp, who)
    end
    if !still && !isempty(specs)
      seen = Set{Symbol}()
      for spec in Iterators.reverse(specs), f in parts_of(spec.what)
        f in seen && continue   # of two that are for one property, the later one counts
        push!(seen, f)
        from, to = getfield(old, f), getfield(s, f)
        same(from, to) && continue
        # What the element only has from its parent changes with the parent
        f in INHERITED && (moving === EVERY || f in moving) && same(to, getfield(parent, f)) && continue
        # A border or a line in the colour of the text changes with the text
        f in FOLLOWERS && s.color != old.color && follows(to, s.color) && follows(from, old.color) && continue
        i = findfirst(r -> r.field == f, runs)
        i === nothing || same(runs[i].to, to) && continue
        spec.long > 0 || continue
        # Two values with nothing between them change at once. Whether an element shows is the one that waits.
        f == :visible || (mid = mix(from, to, 0.5); !same(mid, from) && !same(mid, to)) || continue
        i === nothing || (from = value(runs[i], at - runs[i].start - runs[i].delay))
        push!(kept, Run(f, from, to, at, spec.long, spec.delay, spec.ease, property(f, from, to)))
        pinned && (unp[who] = true)
      end
    end
    runs = kept
  end
  until = 0.0
  target = s
  going = moving
  if !isempty(runs)
    target = copy(s)
    going = moving === EVERY ? EVERY : Symbol[moving; [r.field for r in runs]]
    left = Run[]
    for r in runs
      t = at - r.start - r.delay
      if t >= r.long
        push!(k.nextended, (who, "transitionend", r.name, r.long))
      else
        v = value(r, t)
        setfield!(s, r.field, r.field == :opacity ? clamp(Float64(v), 0.0, 1.0) : v)
        until = max(until, r.start + r.delay + r.long)
        push!(left, r)
      end
    end
    runs = left
    # A border or a line in the colour of the text has the colour that the text has now
    if s.color != target.color
      for f in FOLLOWERS
        v = getfield(target, f)
        follows(v, target.color) && setfield!(s, f, v isa Tuple ? map(_ -> s.color, v) : s.color)
      end
    end
  end
  busy && (going = EVERY)
  k.nextshown[who] = Shown(target, runs, busy)
  (going, until)
end
const PIN_TRANSITIONS = ScopedValue(false)
const UNPAINTED_RUNS = WeakKeyDict{Clock,IdDict{Any,Bool}}()

"Anchor any transitions started during synchronous JS layout queries to the first real painted frame `now`"
function anchor_unpainted!(k::Clock, now::Float64)
  unp = get(UNPAINTED_RUNS, k, nothing)
  (unp === nothing || isempty(unp)) && return 0.0
  max_until = 0.0
  for who in keys(unp)
    sh = get(k.shown, who, nothing)
    (sh === nothing || isempty(sh.runs)) && continue
    new_runs = Run[Run(r.field, r.from, r.to, now, r.long, r.delay, r.ease, r.name) for r in sh.runs]
    for r in new_runs
      max_until = max(max_until, r.start + r.delay + r.long)
    end
    k.shown[who] = Shown(sh.style, new_runs, sh.busy)
  end
  empty!(unp)
  max_until
end

"Shift any `Run`s started at `began_at` forward to `done_at` so Frame 1 layout time isn't eaten out of the animation"
function shift_new_runs!(k::Clock, began_at::Float64, done_at::Float64)
  done_at <= began_at && return 0.0
  max_until = 0.0
  for (who, sh) in k.shown
    isempty(sh.runs) && continue
    any_new = false
    for r in sh.runs
      abs(r.start - began_at) < 1e-6 && (any_new = true; break)
    end
    any_new || continue
    new_runs = Run[abs(r.start - began_at) < 1e-6 ? Run(r.field, r.from, r.to, done_at, r.long, r.delay, r.ease, r.name) : r for r in sh.runs]
    for r in new_runs
      max_until = max(max_until, r.start + r.delay + r.long)
    end
    k.shown[who] = Shown(sh.style, new_runs, sh.busy)
  end
  max_until
end
const NOT_MOVING = Symbol[]

"The faces of a font that an @font-face of the page gives the family `name`: for each, what it says"
faces_of(sheet::Stylesheet, name) = [f for f in sheet.faces if lowercase(strip(strip(get(f, "font-family", "")), ['"', '\''])) == lowercase(name)]

"The first and the last weight that an @font-face says its font is for"
weights(v) = begin
  ws = [w == "normal" ? 400 : w == "bold" ? 700 : something(tryparse(Float64, w), 400.0) for w in split(lowercase(v))]
  isempty(ws) ? (400, 400) : (round(Int, minimum(ws)), round(Int, maximum(ws)))
end

"The narrowest and the widest that an @font-face's `font-stretch`, like `75% 100%` or `condensed`, says that it's for, in percent of a normal width"
stretches(v) = begin
  ws = Float64[x for x in (stretch(w) for w in split(lowercase(v))) if x !== nothing]
  isempty(ws) ? (100.0, 100.0) : (minimum(ws), maximum(ws))
end

"The ranges of letters that an @font-face's `unicode-range` names"
ranges(v) = begin
  out = UnitRange{UInt32}[]
  for part in split(v, ',')
    m = match(r"^u\+([0-9a-f?]+)(?:-([0-9a-f]+))?$", lowercase(strip(part)))
    m === nothing && continue
    lo = tryparse(UInt32, replace(m[1], '?' => '0'), base=16)
    hi = m[2] !== nothing ? tryparse(UInt32, m[2], base=16) : tryparse(UInt32, replace(m[1], '?' => 'f'), base=16)
    lo === nothing || hi === nothing || push!(out, lo:hi)
  end
  out
end

"""
The name that text.jl knows the page's font `name` by, when the page gives it
with @font-face and one of its files can be read, or `name`. `load(address)`
gives the bytes of a file.
"""
web_family(sheet::Stylesheet, name, load) = begin
  found = faces_of(sheet, name)
  isempty(found) && return name
  described = map(found) do f
    sources = Any[]
    for src in pieces(get(f, "src", ""), ',')
      src = strip(src)
      if (m = match(r"^local\(\s*[\"']?([^\"')]*)[\"']?\s*\)"i, src)) !== nothing
        push!(sources, String(strip(m[1])))
      elseif (m = match(r"^url\(\s*(?:\"([^\"]*)\"|'([^']*)'|([^)]*?))\s*\)(?:\s*format\(\s*[\"']?([^\"')]*)[\"']?\s*\))?"i, src)) !== nothing
        kind = lowercase(something(m[4], ""))
        address = String(strip(something(m[1], m[2], m[3])))
        # Skia reads no font of these kinds
        (kind in ("embedded-opentype", "svg") || occursin(r"\.(eot|svg)([?#]|$)"i, address)) && continue
        push!(sources, () -> load(address))
      end
    end
    (weights(get(f, "font-weight", "400")), occursin(r"italic|oblique", lowercase(get(f, "font-style", "normal"))), ranges(get(f, "unicode-range", "")), sources,
     get(f, "src", ""), stretches(get(f, "font-stretch", get(f, "font-width", "normal"))))
  end
  key = "web:" * string(hash((lowercase(name), [(d[1], d[2], d[5], d[6]) for d in described])), base=16)
  Fonts.web!(key, [(d[1], d[2], d[3], d[4], d[6]) for d in described]) ? key : name
end

"""
What the declarations `found` of an element say its `color-scheme` is, or
nothing when they say nothing of it: then it has its parent's. The one that
wins is the one that would win in `apply!`.
"""
said_scheme(found) = begin
  best = nothing
  for x in found
    x[6] == "color-scheme" || continue
    (best === nothing || x[1:5] >= best[1:5]) && (best = x)
  end
  best === nothing && return nothing
  v = lowercase(strip(best[7]))
  v in ("inherit", "unset", "revert", "revert-layer") || occursin("var(", v) ? nothing : v == "initial" ? "normal" : String(v)
end

"""
True when an element whose `color-scheme` is `v`, like `light dark`, has the
dark colours, on a screen that's in dark mode when `dark`. One that can be
light or dark follows the screen, and one that's only dark is always dark.
"""
dark_scheme(v, dark) = (words = split(v); "dark" in words && (dark || !("light" in words)))

"What the page's `<meta name=\"color-scheme\">` says its colour scheme is, or \"normal\""
page_scheme(doc::Document) = begin
  for head in doc.root.children
    (head isa Element && head.tag == "head") || continue
    for m in head.children
      m isa Element && m.tag == "meta" && lowercase(strip(attr(m, "name"))) == "color-scheme" && return lowercase(strip(attr(m, "content")))
    end
  end
  "normal"
end

"""
The style of each element of `doc`, on a page `wide` px wide in a window
`high` px high. `extra` is CSS that the page didn't write, which goes after
the page's own. `load(address)` gives the bytes or the text of a sheet or a
font that the page names, or nothing. `base` is the address of the page.
`containers` gives how wide and how high the box of an element is, and its
names, for the rules that ask (@container): without it, no such rule is for
anything.

`at` is how many seconds ago the page was first shown: each element looks as
its animations make it then, and `look.until` says when the last of them
stops. With no time, the page is as it comes to rest. `clock` is a `Clock`
for a page whose styles are worked out again and again as time passes: with
one, a style that changes takes the time that its `transition` says. With
`commit=false`, the clock keeps nothing of these styles until `commit!` is
called: for the styles of one layout that are worked out several times.
"""
struct CachedSheet
  css::Stylesheet
  index::Index
  contained::Bool
  imports::Vector{Tuple{String,Union{Nothing,WeakRef},UInt64}}
end
const SHEET_CACHE = Dict{Tuple{String,String,Float64,Float64,Bool,Bool,Vector{Tuple{String,String}}},CachedSheet}()
const SINGLE_SHEET_CACHE = Dict{Tuple{String,String,String,Float64,Float64,Bool,Bool},Tuple{Stylesheet,Vector{Tuple{String,Union{Nothing,WeakRef},UInt64}}}}()
const STARTING_INDEX_CACHE = IdDict{Vector{Rule},Index}()

function imports_valid(imports::Vector{Tuple{String,Union{Nothing,WeakRef},UInt64}}, load)
  for (addr, prev_ref, prev_h) in imports
    got = try load(addr) catch; nothing end
    prev_val = prev_ref === nothing ? nothing : prev_ref.value
    if prev_ref !== nothing && prev_val !== nothing && got === prev_val
      continue
    elseif got === nothing
      prev_ref === nothing && continue
      return false
    elseif prev_ref === nothing || hash(got) != prev_h
      return false
    end
  end
  true
end

function parsed_single_sheet(words::String, m::String, from::String, wide::Float64, high::Float64, load)
  # Only `@import` rules consult `(wide, high, DARK, REDUCED_MOTION)` during parsing; separate parsing from viewport size so window resize never re-parses CSS
  has_import = occursin("@import", words) || occursin("@IMPORT", words)
  skey = has_import ? (words, m, from, wide, high, DARK[], REDUCED_MOTION[]) : (words, m, from, -1.0, -1.0, false, false)
  hit = get(SINGLE_SHEET_CACHE, skey, nothing)
  if hit !== nothing && imports_valid(hit[2], load)
    return hit
  end
  raw_imports = Tuple{String,Union{Nothing,WeakRef},UInt64}[]
  text(address) = begin
    found = load(address)
    push!(raw_imports, (address, found === nothing ? nothing : WeakRef(found), found === nothing ? UInt64(0) : hash(found)))
    found === nothing ? nothing : found isa AbstractString ? String(found) : String(copy(found))
  end
  single = Stylesheet(load=text, supports=known)
  single.wide, single.high = wide, high
  read!(single, words; media=isempty(strip(m)) ? String[] : [m], base=from)
  # Drop the loader closure and raw import cache so SINGLE_SHEET_CACHE never pins Pictures/Files
  single.load = _ -> nothing
  empty!(single.imports)
  length(SINGLE_SHEET_CACHE) >= 128 && empty!(SINGLE_SHEET_CACHE)
  res = (single, raw_imports)
  SINGLE_SHEET_CACHE[skey] = res
  res
end

"Look up or parse a list of `(css_text, media)` sheets and build its media-filtered selector index"
cached_sheet_list(sheets::Vector{Tuple{String,String}}, wide::Float64, high::Float64, extra::AbstractString, from::AbstractString, load) = begin
  key = (String(from), String(extra), wide, high, DARK[], REDUCED_MOTION[], sheets)
  entry = get(SHEET_CACHE, key, nothing)
  if entry !== nothing && imports_valid(entry.imports, load)
    return entry
  end
  raw_imports = Tuple{String,Union{Nothing,WeakRef},UInt64}[]
  css = Stylesheet(load=address -> nothing, supports=known)
  css.wide, css.high = wide, high
  from_s = String(from)
  for (words, m) in sheets
    single, imp = parsed_single_sheet(words, m, from_s, wide, high, load)
    merge_sheet!(css, single)
    isempty(imp) || append!(raw_imports, imp)
  end
  isempty(extra) || read!(css, extra)
  media_ok = Dict{String,Bool}()
  rules = filter(r -> isempty(r.media) || all(q -> get!(() -> media(q, wide, high), media_ok, q), r.media), css.rules)
  idx = Index(rules)
  raw_start = starting_rules(css)
  if !isempty(raw_start)
    srules = filter(r -> isempty(r.media) || all(q -> get!(() -> media(q, wide, high), media_ok, q), r.media), raw_start)
    if !isempty(srules)
      length(STARTING_INDEX_CACHE) >= 64 && empty!(STARTING_INDEX_CACHE)
      STARTING_INDEX_CACHE[idx.rest] = Index(srules)
    end
  end
  contained = any(r -> !isempty(r.container) || any(d -> d.name == "container-type" || d.name == "container", r.prop_decls), rules)
  entry = CachedSheet(css, idx, contained, raw_imports)
  length(SHEET_CACHE) >= 32 && empty!(SHEET_CACHE)
  SHEET_CACHE[(String(from), String(extra), wide, high, DARK[], REDUCED_MOTION[], copy(sheets))] = entry
  entry
end

"Look up or parse the page's stylesheets and build its media-filtered selector index"
cached_sheet(doc::Document, wide::Float64, high::Float64, extra::AbstractString, from::AbstractString, load) =
  cached_sheet_list(doc.sheets, wide, high, extra, from, load)

"Collect `<style>` and `<link rel=stylesheet>` sheets inside a shadow root `sr`"
function collect_shadow_sheets(sr::Element)
  out = Tuple{String,String}[]
  walk(sr) do e
    if e.tag == "style"
      push!(out, (text(e), attr(e, "media")))
    elseif e.tag == "link" && occursin(r"\bstylesheet\b"i, attr(e, "rel")) && !isempty(strip(attr(e, "href")))
      push!(out, ("@import url(\"" * replace(strip(attr(e, "href")), '"' => "%22") * "\");", attr(e, "media")))
    end
  end
  ad = shadow_adopted(sr)
  isempty(ad) || push!(out, (ad, ""))
  out
end

@inline function found_lt(a::Found, b::Found)
  a[1] != b[1] && return a[1] < b[1]
  a[2] != b[2] && return a[2] < b[2]
  a[3] != b[3] && return a[3] < b[3]
  a[4] != b[4] && return a[4] < b[4]
  a[5] < b[5]
end

@inline rank_layer(layer::Int, important::Bool) = important ? (layer == 0 ? -typemax(Int) : -layer) : (layer == 0 ? typemax(Int) : layer)

# Concrete environment for style resolution (avoids mutually-recursive closure `Core.Box` boxing)
mutable struct StyleEnv{L,C,A,K}
  wide::Float64
  high::Float64
  quirks::Bool
  css::Stylesheet
  page::Index
  look::Look
  containers::C
  at::A
  clock::K
  timed::Bool
  prefers::Bool
  load::L
  from::String
  families::Dict{String,String}
  rootsize::Float64
  root_dark::Bool
  animated::Bool
  found::Vector{Found}
  var_found::Vector{Found}
  var_rules::Vector{Tuple{Rule,Int}}
  pseudo_found::Vector{Found}
  pseudo_vars::Vector{Found}
  hints_buf::Vector{Pair{String,String}}
  before_rules::Vector{Tuple{Rule,Int}}
  after_rules::Vector{Tuple{Rule,Int}}
  marker_rules::Vector{Tuple{Rule,Int}}
  has_before_content::Bool
  has_after_content::Bool
  own_vars::Dict{String,String}
  made_vars::Dict{String,Union{String,Nothing}}
  busy_vars::Set{String}
  rule_vars_noop::IdDict{VarDict,IdDict{Rule,Bool}}
end

@inline function env_family(env::StyleEnv, name::String)
  get!(env.families, name) do
    web_family(env.css, name, address -> env.load(resolve(env.from, address)))
  end
end

function container_dims(containers, e::Element, wide::Float64, high::Float64; self::Bool=false)
  containers === nothing && return (wide, high)
  cw, ch = NaN, NaN
  p = self ? e : e.parent
  while p !== nothing
    box = get(containers, p, nothing)
    if box !== nothing
      isnan(cw) && isfinite(box[1]) && (cw = box[1])
      isnan(ch) && isfinite(box[2]) && (ch = box[2])
      !isnan(cw) && !isnan(ch) && break
    end
    p = p.parent
  end
  (isnan(cw) ? wide : cw, isnan(ch) ? high : ch)
end

function env_inside(env::StyleEnv, r::Rule, e::Element)
  containers = env.containers
  containers === nothing && return false
  for q in r.container
    name = container_name(q)
    p = e.parent
    matched = false
    while p !== nothing
      box = get(containers, p, nothing)
      if box !== nothing && (isempty(name) || name in split(box[3]))
        matched = container(q, box[1], box[2])
        break
      end
      p = p.parent
    end
    matched || return false
  end
  true
end

@inline function add_found!(into::Vector{Found}, origin::Int, layer::Int, weight::NTuple{3,Int}, order::Int, name::String, value::String, important::Bool)
  push!(into, (important, origin, rank_layer(layer, important), weight, order, name, value))
end

function collect_rules!(env::StyleEnv, index::Index, origin::Int, e::Element, anc_bits::Bloom, parent_bits::Bloom, state_bits::UInt8)
  each_rule(index, e, anc_bits, parent_bits, state_bits) do r
    isempty(r.container) || env_inside(env, r, e) || return
    p = r.selector.pseudo
    if p == :none
      w = r.selector.weight
      ord = r.order
      lay = r.layer
      @inbounds for d in r.prop_decls
        add_found!(env.found, origin, lay, w, ord, d.name, d.value, d.important)
      end
      if !isempty(r.var_decls)
        any(x -> x[1] === r, env.var_rules) || push!(env.var_rules, (r, origin))
      end
    elseif p == :before
      any(x -> x[1] === r, env.before_rules) || push!(env.before_rules, (r, origin))
      r.has_content && (env.has_before_content = true)
    elseif p == :after
      any(x -> x[1] === r, env.after_rules) || push!(env.after_rules, (r, origin))
      r.has_content && (env.has_after_content = true)
    elseif p == :marker
      any(x -> x[1] === r, env.marker_rules) || push!(env.marker_rules, (r, origin))
    end
  end
end

function is_rule_vars_noop(env::StyleEnv, before::VarDict, r::Rule)
  inner = get!(env.rule_vars_noop, before) do
    IdDict{Rule,Bool}()
  end
  hit = get(inner, r, nothing)
  hit !== nothing && return hit::Bool
  noop = true
  @inbounds for d in r.var_decls
    val = d.value
    prev = get(before, d.name, nothing)
    if val == "initial"
      prev !== nothing && (noop = false; break)
    elseif val == "inherit" || val == "unset" || val == "revert"
      continue
    elseif prev != val || occursin("var(", val) || (ncodeunits(val) <= 10 && lower_strip(val) in ("inherit", "unset", "revert", "initial"))
      noop = false
      break
    end
  end
  inner[r] = noop
  noop
end

function resolve_vars!(env::StyleEnv, s::Style, var_found::Vector{Found}, var_rules::Union{Vector{Tuple{Rule,Int}},Nothing}=nothing)
  has_rules = var_rules !== nothing && !isempty(var_rules)
  if !has_rules && isempty(var_found)
    return nothing
  end
  before = s.vars
  # Fast pointer-identity check when only a single rule with `--*` vars matched (e.g., Tailwind v4 `* { --tw-*: ... }`)
  if has_rules && isempty(var_found) && length(var_rules) == 1 && is_rule_vars_noop(env, before, var_rules[1][1])
    return nothing
  end
  if has_rules
    @inbounds for (r, origin) in var_rules
      w = r.selector.weight
      ord = r.order
      lay = r.layer
      for d in r.var_decls
        add_found!(var_found, origin, lay, w, ord, d.name, d.value, d.important)
      end
    end
  end
  vars_dirty = false
  @inbounds for x in var_found
    val = x[7]
    prev = get(before, x[6], nothing)
    if val == "initial"
      prev !== nothing && (vars_dirty = true; break)
    elseif val == "inherit" || val == "unset" || val == "revert"
      continue
    elseif prev != val || occursin("var(", val) || (ncodeunits(val) <= 10 && lower_strip(val) in ("inherit", "unset", "revert", "initial"))
      vars_dirty = true
      break
    end
  end
  vars_dirty || return nothing
  sort!(var_found; alg=length(var_found) <= 32 ? InsertionSort : MergeSort, lt=found_lt)
  own_vars = env.own_vars
  made_vars = env.made_vars
  busy_vars = env.busy_vars
  empty!(own_vars)
  @inbounds for x in var_found
    own_vars[x[6]] = x[7]
  end
  empty!(made_vars)
  empty!(busy_vars)
  value(name) = begin
    haskey(own_vars, name) || return get(before, name, nothing)
    haskey(made_vars, name) && return made_vars[name]
    name in busy_vars && return nothing   # it needs itself
    push!(busy_vars, name)
    raw = own_vars[name]
    lw = ncodeunits(raw) <= 10 ? lower_strip(raw) : ""
    v = lw in ("inherit", "unset", "revert") ? get(before, name, nothing) : lw == "initial" ? nothing :
        occursin("var(", raw) ? substitute(raw, value) : raw
    delete!(busy_vars, name)
    made_vars[name] = v
  end
  vars = before
  for name in keys(own_vars)
    v = value(name)
    prev = get(before, name, nothing)
    if v != prev
      vars === before && (vars = copy(before))
      v === nothing ? delete!(vars, name) : (vars[name] = v)
    end
  end
  s.vars = vars
  nothing
end

struct CompositedAnim
  base::Style
  motions::Vector{Tuple{Motion,Vector{Tuple{Float64,Vector{Declaration}}},Float64}}
  ctx::Context
  parent::Style
  has_transform::Bool
  has_opacity::Bool
  has_filter::Bool
end

const ACTIVE_ANIMS = WeakKeyDict{Clock,IdDict{Any,Union{CompositedAnim,Nothing}}}()
const PENDING_ANIMS = WeakKeyDict{Clock,IdDict{Any,Union{CompositedAnim,Nothing}}}()

function run_move!(env::StyleEnv, s::Style, found::Vector{Found}, c::Context, parent::Style, who, allow_composite::Bool=true)
  base_before = (allow_composite && env.clock !== nothing && env.at !== nothing && who isa Element) ? copy(s) : nothing
  start(name, over) = env.clock === nothing ? 0.0 : started!(env.clock, who, name, something(env.at, 0.0); over)
  stops = move!(s, found, env.css.frames, c, parent, env.at, start)
  env.look.until = max(env.look.until, stops)
  if env.at !== nothing && env.at < stops
    env.animated = true
    if env.clock !== nothing
      pa = get!(() -> IdDict{Any,Union{CompositedAnim,Nothing}}(), PENDING_ANIMS, env.clock)
      if base_before === nothing
        pa[who] = nothing
      else
        ok = true
        has_tr = false; has_op = false; has_flt = false
        ms = Tuple{Motion,Vector{Tuple{Float64,Vector{Declaration}}},Float64}[]
        began_map = get(env.clock.nextbegan, who, NO_STARTS)
        for m in motions(found, base_before.vars)
          steps = get(env.css.frames, m.name, nothing)
          steps === nothing && continue
          for (_, decls) in steps
            for d in decls
              dn = d.name
              if dn == "animation-timing-function"
                continue
              elseif dn in ("transform", "rotate", "scale", "translate", "transform-origin")
                has_tr = true
              elseif dn == "opacity"
                has_op = true
              elseif dn == "filter"
                has_flt = true
              else
                ok = false; break
              end
            end
            ok || break
          end
          ok || break
          began = get(began_map, m.name, (Float64(env.at), false))[1]
          push!(ms, (m, steps, began))
        end
        pa[who] = (ok && !isempty(ms)) ? CompositedAnim(base_before, ms, c, parent, has_tr, has_op, has_flt) : nothing
      end
    end
  end
  nothing
end

function apply_style!(env::StyleEnv, s::Style, found::Vector{Found}, var_found::Vector{Found}, c::Context, parent::Style, who, var_rules::Union{Vector{Tuple{Rule,Int}},Nothing}=nothing)
  sort!(found; alg=length(found) <= 32 ? InsertionSort : MergeSort, lt=found_lt)
  # `revert` takes away what the page says of a property, so that the browser's own stays
  has_revert = false
  has_anim = false
  has_frames = !isempty(env.css.frames)
  @inbounds for x in found
    name = x[6]
    val = x[7]
    if has_frames && !has_anim && (name == "animation" || name == "animation-name") && val != "none"
      has_anim = true
    end
    if !has_revert && ncodeunits(val) >= 6 && (codeunit(val, 1) == UInt8('r') || codeunit(val, 1) == UInt8('R') || codeunit(val, 1) <= 0x20) && lower_strip(val) == "revert"
      has_revert = true
    end
  end
  if has_revert
    for name in unique(x[6] for x in found if lower_strip(x[7]) == "revert")
      last = findlast(x -> x[6] == name, found)
      lower_strip(found[last][7]) == "revert" && filter!(x -> !(x[6] == name && x[2] >= 2), found)
    end
  end
  # Custom properties first, since regular properties can use `var(--x)`
  resolve_vars!(env, s, var_found, var_rules)
  top = bottom = false
  normal = true
  vcache = prop_value_cache(c)
  @inbounds for (important, origin, _, _, _, name, value) in found
    # What an animation makes of the element goes over what isn't !important
    if normal && important
      normal = false
      has_anim && run_move!(env, s, found, c, parent, who, false)
    end
    # Whether the margins that win are the browser's own
    if ncodeunits(name) >= 6 && codeunit(name, 1) == UInt8('m') && startswith(name, "margin")
      (name == "margin" || name == "margin-top" || name == "margin-block" || name == "margin-block-start") && (top = origin == 0)
      (name == "margin" || name == "margin-bottom" || name == "margin-block" || name == "margin-block-end") && (bottom = origin == 0)
    end
    # A tag's own lengths and colours are read more loosely than CSS
    if origin == 1
      if (name == "background-color" || name == "color" || name == "border-color") && !(colour(value) isa UInt32)
        x = colour(value; loose=true)
        x isa UInt32 || continue
        value = "#" * string(x & 0x00ffffff, base=16, pad=6)
      end
    end
    set!(s, name, value, c, parent, vcache)
  end
  normal && has_anim && run_move!(env, s, found, c, parent, who)
  (top, bottom)
end

function apply_pseudo!(env::StyleEnv, part::Symbol, rules_list::Vector{Tuple{Rule,Int}}, e::Element, s::Style, c::Context, moving)
  pf = env.pseudo_found
  pv = env.pseudo_vars
  empty!(pf)
  empty!(pv)
  @inbounds for (r, origin) in rules_list
    w = r.selector.weight
    ord = r.order
    lay = r.layer
    for d in r.prop_decls
      add_found!(pf, origin, lay, w, ord, d.name, d.value, d.important)
    end
    if !isempty(r.var_decls)
      for d in r.var_decls
        add_found!(pv, origin, lay, w, ord, d.name, d.value, d.important)
      end
    end
  end
  ps = child(s)
  env.animated = false
  apply_style!(env, ps, pf, pv, c, s, (e, part))
  isempty(env.css.faces) || ps.family === s.family || (ps.family = String[env_family(env, name) for name in ps.family])
  settle!(ps, s)
  if env.timed
    _, stops = change!(env.clock, ps, s, pf, (e, part), moving, env.animated, env.at)
    env.look.until = max(env.look.until, stops)
  end
  if part == :marker
    env.look.marker[e] = ps
  elseif !(lower_strip(ps.content) in ("", "none", "normal")) && ps.display != :none
    (part == :before ? env.look.before : env.look.after)[e] = ps
  end
  nothing
end

@inline function elem_state_bits(e::Element, hov, act, foc)::UInt8
  b = UInt8(0)
  hov !== nothing && has_descendant(e, hov) && (b |= STATE_HOVER)
  act !== nothing && has_descendant(e, act) && (b |= STATE_ACTIVE)
  if foc !== nothing
    e === foc && (b |= STATE_FOCUS | STATE_FOCUS_WITHIN)
    (b & STATE_FOCUS_WITHIN) == 0 && has_descendant(e, foc) && (b |= STATE_FOCUS_WITHIN)
  end
  b
end

# --- incremental subtree style cache (for tracked live documents) -------------------------

mutable struct DirtyState
  all::Bool
  els::Base.IdSet{Element}
  subtrees::Base.IdSet{Element}
end
DirtyState() = DirtyState(true, Base.IdSet{Element}(), Base.IdSet{Element}())

const TRACKED_DIRTY = WeakKeyDict{Element,DirtyState}()
const TRACKED_SELF = WeakKeyDict{Element,Base.IdSet{Element}}()
const TRACKED_ATTRS = WeakKeyDict{Element,Vector{Tuple{Element,String}}}()
const TRACKED_CHILDREN = WeakKeyDict{Element,Base.IdSet{Element}}()
const DOM_EPOCH = Ref(0)

"Opt document root `root` into incremental style caching (all DOM mutations must report via `dirty_el!`/`dirty_subtree!`/`dirty_all!`)"
track!(root::Element) = (get!(TRACKED_DIRTY, root) do; DirtyState(); end; nothing)

"Stop tracking `root` and drop any pending dirty element sets so `root` cannot be retained by WeakKeyDict value->key cycles"
untrack!(root::Element) = begin
  delete!(TRACKED_DIRTY, root)
  delete!(TRACKED_SELF, root)
  delete!(TRACKED_ATTRS, root)
  delete!(TRACKED_CHILDREN, root)
  empty!(LAST_CLEAN_ROOTS)
  nothing
end

@inline function dirty_shadow_host!(root::Element, e::Element)
  h = enclosing_shadow_host(e)
  h === nothing || dirty_subtree!(root, h)
  nothing
end

"Mark element `e` as having mutated attributes/text under tracked `root`"
@inline function dirty_el!(root::Element, e::Element)
  DOM_EPOCH[] += 1
  st = get(TRACKED_DIRTY, root, nothing)
  (st === nothing || st.all) && return nothing
  push!(st.els, e)
  dirty_shadow_host!(root, e)
  nothing
end

"Mark only element `e` itself (not its untouched children) under tracked `root`"
@inline function dirty_self!(root::Element, e::Element)
  DOM_EPOCH[] += 1
  st = get(TRACKED_DIRTY, root, nothing)
  (st === nothing || st.all) && return nothing
  push!(get!(() -> Base.IdSet{Element}(), TRACKED_SELF, root), e)
  dirty_shadow_host!(root, e)
  nothing
end

"Mark parent `p` and its direct children (without forcing untouched grandchild subtrees unless a positional/sibling ancestor selector watches them)"
@inline function dirty_children!(root::Element, p::Element)
  DOM_EPOCH[] += 1
  st = get(TRACKED_DIRTY, root, nothing)
  (st === nothing || st.all) && return nothing
  push!(get!(() -> Base.IdSet{Element}(), TRACKED_CHILDREN, root), p)
  dirty_shadow_host!(root, p)
  nothing
end

"Mark attribute `attr_name` mutation on element `e` under tracked `root`"
@inline function dirty_attr!(root::Element, e::Element, attr_name::String)
  DOM_EPOCH[] += 1
  st = get(TRACKED_DIRTY, root, nothing)
  (st === nothing || st.all) && return nothing
  if attr_name == "class" || attr_name == "id"
    push!(st.els, e)
  else
    if attr_name == "style"
      sv = get(e.attrs, "style", "")
      if !isempty(sv) && occursin("var(", sv)
        iv = get!(() -> Set{String}(), INLINE_USED_VARS, root)
        if scan_vars!(iv, sv)
          st.all = true
          return nothing
        end
      end
    end
    push!(get!(() -> Tuple{Element,String}[], TRACKED_ATTRS, root), (e, attr_name))
  end
  dirty_shadow_host!(root, e)
  nothing
end

"Mark element `e` and its entire subtree as structurally mutated under tracked `root`"
@inline function dirty_subtree!(root::Element, e::Element)
  DOM_EPOCH[] += 1
  st = get(TRACKED_DIRTY, root, nothing)
  (st === nothing || st.all) && return nothing
  push!(st.subtrees, e)
  dirty_shadow_host!(root, e)
  nothing
end

"Invalidate all cached styles under tracked `root`"
@inline function dirty_all!(root::Element)
  DOM_EPOCH[] += 1
  st = get(TRACKED_DIRTY, root, nothing)
  st === nothing && return nothing
  st.all = true
  empty!(st.els)
  empty!(st.subtrees)
  ss = get(TRACKED_SELF, root, nothing)
  ss === nothing || empty!(ss)
  sa = get(TRACKED_ATTRS, root, nothing)
  sa === nothing || empty!(sa)
  sc = get(TRACKED_CHILDREN, root, nothing)
  sc === nothing || empty!(sc)
  nothing
end

mutable struct WatchSpec
  tags::Set{String}
  classes::Set{String}
  ids::Set{String}
  attrs::Set{String}
  any::Bool
end
WatchSpec() = WatchSpec(Set{String}(), Set{String}(), Set{String}(), Set{String}(), false)

const ANC_ATTRS_CACHE = IdDict{Vector{Rule},Dict{String,Tuple{WatchSpec,Bool}}}()

function collect_part_attrs!(out::Set{String}, p)
  for a in p.attrs
    push!(out, a[1])
  end
  for (kind, arg) in p.pseudos
    if kind == :is || kind == :where || kind == :not
      for s in arg
        for sp in s.parts
          collect_part_attrs!(out, sp)
        end
      end
    elseif kind == :has
      for x in arg
        for sp in x[2].parts
          collect_part_attrs!(out, sp)
        end
      end
    end
  end
  nothing
end

function get_anc_attrs(idx::Index)
  hit = get(ANC_ATTRS_CACHE, idx.rest, nothing)
  hit !== nothing && return hit
  out = Dict{String,Tuple{WatchSpec,Bool}}()
  tmp = Set{String}()
  scan(rules::Vector{Rule}) = begin
    @inbounds for r in rules
      parts = r.selector.parts
      length(parts) <= 1 && continue
      empty!(tmp)
      for i in 2:length(parts)
        collect_part_attrs!(tmp, parts[i])
      end
      isempty(tmp) && continue
      has_sib = any(c -> c == '+' || c == '~', r.selector.links)
      subj = parts[1]
      for k in tmp
        entry = get(out, k, nothing)
        if entry === nothing
          ws = WatchSpec()
          record_part_watch!(ws, subj)
          out[k] = (ws, has_sib)
        else
          ws, old_sib = entry
          record_part_watch!(ws, subj)
          (has_sib && !old_sib) && (out[k] = (ws, true))
        end
      end
    end
  end
  for v in values(idx.ids); scan(v); end
  for v in values(idx.classes); scan(v); end
  for v in values(idx.tags); scan(v); end
  for v in values(idx.attrs); scan(v); end
  scan(idx.roots)
  scan(idx.rest)
  length(ANC_ATTRS_CACHE) >= 64 && empty!(ANC_ATTRS_CACHE)
  ANC_ATTRS_CACHE[idx.rest] = out
  out
end

struct AncWatch
  state::WatchSpec
  has::WatchSpec
end

const ANC_WATCH_CACHE = IdDict{Vector{Rule},AncWatch}()

function compound_has_state(p)
  @inbounds for (kind, arg) in p.pseudos
    if kind == :hover || kind == :active || kind == :focus || kind == :focus_visible || kind == :focus_within
      return true
    elseif kind == :is || kind == :where || kind == :not
      for s in arg
        for sp in s.parts
          compound_has_state(sp) && return true
        end
      end
    elseif kind == :has
      for x in arg
        for sp in x[2].parts
          compound_has_state(sp) && return true
        end
      end
    end
  end
  false
end

function compound_has_has(p)
  @inbounds for (kind, arg) in p.pseudos
    if kind == :has
      return true
    elseif kind == :is || kind == :where || kind == :not
      for s in arg
        for sp in s.parts
          compound_has_has(sp) && return true
        end
      end
    end
  end
  false
end

function record_part_watch!(spec::WatchSpec, p)
  spec.any && return nothing
  if !isempty(p.id)
    push!(spec.ids, p.id)
    return nothing
  elseif !isempty(p.classes)
    push!(spec.classes, p.classes[1])
    return nothing
  elseif !isempty(p.tag)
    push!(spec.tags, p.tag)
    return nothing
  elseif !isempty(p.attrs)
    push!(spec.attrs, p.attrs[1][1])
    return nothing
  end
  # Try extracting exact keys from :is(...) / :where(...) branches
  for (kind, arg) in p.pseudos
    if (kind == :is || kind == :where) && !isempty(arg)
      all_keyed = true
      for s in arg
        sp = s.parts[1]
        if isempty(sp.id) && isempty(sp.classes) && isempty(sp.tag) && isempty(sp.attrs)
          all_keyed = false
          break
        end
      end
      if all_keyed
        for s in arg
          record_part_watch!(spec, s.parts[1])
        end
        return nothing
      end
    end
  end
  spec.any = true
  nothing
end

function get_anc_watch(idx::Index)
  hit = get(ANC_WATCH_CACHE, idx.rest, nothing)
  hit !== nothing && return hit
  state = WatchSpec()
  has = WatchSpec()
  scan_rules(rules::Vector{Rule}) = begin
    @inbounds for r in rules
      parts = r.selector.parts
      length(parts) <= 1 && continue
      for i in 2:length(parts)
        p = parts[i]
        isempty(p.pseudos) && continue
        if !state.any && compound_has_state(p)
          record_part_watch!(state, p)
        end
        if !has.any && compound_has_has(p)
          record_part_watch!(has, p)
        end
      end
    end
  end
  for v in values(idx.ids); scan_rules(v); end
  for v in values(idx.classes); scan_rules(v); end
  for v in values(idx.tags); scan_rules(v); end
  for v in values(idx.attrs); scan_rules(v); end
  scan_rules(idx.roots)
  scan_rules(idx.rest)
  w = AncWatch(state, has)
  length(ANC_WATCH_CACHE) >= 64 && empty!(ANC_WATCH_CACHE)
  ANC_WATCH_CACHE[idx.rest] = w
  w
end

@inline function matches_watch(e::Element, spec::WatchSpec)
  spec.any && return true
  !isempty(spec.tags) && (e.tag in spec.tags) && return true
  if !isempty(e.attrs)
    if !isempty(spec.ids)
      id = get(e.attrs, "id", "")
      !isempty(id) && (id in spec.ids) && return true
    end
    if !isempty(spec.classes)
      cls = get(e.attrs, "class", "")
      if !isempty(cls)
        hit = false
        each_token(cls) do tok
          tok in spec.classes && (hit = true)
        end
        hit && return true
      end
    end
    if !isempty(spec.attrs)
      for k in keys(e.attrs)
        k in spec.attrs && return true
      end
    end
  end
  false
end

struct MemoNode
  style::Style
  parent::Style
  scheme::String
  here::String
  before::Union{Style,Nothing}
  after::Union{Style,Nothing}
  marker::Union{Style,Nothing}
end

struct StyleMemo
  root::Element
  sheet::Stylesheet
  wide::Float64
  high::Float64
  dark::Bool
  quirks::Bool
  page_scheme::String
  rootsize::Float64
  root_dark::Bool
  hov::Union{Element,Nothing}
  act::Union{Element,Nothing}
  foc::Union{Element,Nothing}
  foc_vis::Bool
  nodes::IdDict{Element,MemoNode}
end

const STYLE_MEMO = WeakKeyDict{Clock,StyleMemo}()
const PENDING_MEMO = WeakKeyDict{Clock,StyleMemo}()
const MEMO_CONTAINERS = WeakKeyDict{Clock,IdDict{Any,Tuple{Float64,Float64,String}}}()
const PENDING_CONTAINERS = WeakKeyDict{Clock,Union{Nothing,IdDict{Any,Tuple{Float64,Float64,String}}}}()
const ACTIVE_SHOWN = WeakKeyDict{Clock,Vector{Pair{Any,Shown}}}()

"Release all style memo, container, and animation caches associated with `k`"
forget_clock!(k::Clock) = begin
  delete!(STYLE_MEMO, k)
  delete!(PENDING_MEMO, k)
  delete!(MEMO_CONTAINERS, k)
  delete!(PENDING_CONTAINERS, k)
  delete!(ACTIVE_SHOWN, k)
  delete!(ACTIVE_ANIMS, k)
  delete!(PENDING_ANIMS, k)
  empty!(LAST_CLEAN_ROOTS)
  nothing
end

active_shown(k::Clock) = get(ACTIVE_SHOWN, k, Pair{Any,Shown}[])

last_containers(k::Clock) = get(MEMO_CONTAINERS, k, nothing)

function same_containers(a, b)
  a === b && return true
  (a === nothing || b === nothing) && return false
  length(a) == length(b) || return false
  for (k, v) in a
    bv = get(b, k, nothing)
    (bv !== nothing && isequal(v, bv)) || return false
  end
  true
end

function dirty_containers!(ds::Base.IdSet{Element}, prev_c, curr_c)
  same_containers(prev_c, curr_c) && return nothing
  if prev_c !== nothing
    for (el, pv) in prev_c
      el isa Element || continue
      cv = curr_c === nothing ? nothing : get(curr_c, el, nothing)
      (cv !== nothing && isequal(pv, cv)) || push!(ds, el)
    end
  end
  if curr_c !== nothing
    for (el, cv) in curr_c
      el isa Element || continue
      pv = prev_c === nothing ? nothing : get(prev_c, el, nothing)
      (pv !== nothing && isequal(pv, cv)) || push!(ds, el)
    end
  end
  nothing
end

struct IncrementalCtx
  prev::Union{StyleMemo,Nothing}
  next_nodes::IdDict{Element,MemoNode}
  dirty_subtrees::Base.IdSet{Element}
  dirty_self::Base.IdSet{Element}
end

function mark_with_siblings!(dirty_subtrees::Base.IdSet{Element}, e::Element)
  push!(dirty_subtrees, e)
  p = e.parent
  p === nothing && return nothing
  found = false
  @inbounds for k in p.children
    if !found
      k === e && (found = true)
    elseif k isa Element
      push!(dirty_subtrees, k)
    end
  end
  nothing
end

function mark_ancestors!(dirty_self::Base.IdSet{Element}, dirty_subtrees::Base.IdSet{Element}, e::Element, watch::AncWatch, check_state::Bool)
  a = e.parent
  while a !== nothing
    push!(dirty_self, a)
    if (check_state && matches_watch(a, watch.state)) || matches_watch(a, watch.has)
      mark_with_siblings!(dirty_subtrees, a)
    end
    a = a.parent
  end
  nothing
end

const POS_WATCH_CACHE = IdDict{Vector{Rule},WatchSpec}()
const POS_PSEUDOS = Set{Symbol}([:first_child, :last_child, :nth_child, :nth_last_child, :only_child,
                                 :first_of_type, :last_of_type, :nth_of_type, :nth_last_of_type, :only_of_type, :empty])

function compound_has_pos(p)
  @inbounds for (kind, arg) in p.pseudos
    if kind in POS_PSEUDOS
      return true
    elseif kind == :is || kind == :where || kind == :not
      for s in arg
        for sp in s.parts
          compound_has_pos(sp) && return true
        end
      end
    end
  end
  false
end

function get_pos_watch(idx::Index)
  hit = get(POS_WATCH_CACHE, idx.rest, nothing)
  hit !== nothing && return hit
  spec = WatchSpec()
  scan_rules(rules::Vector{Rule}) = begin
    @inbounds for r in rules
      parts = r.selector.parts
      length(parts) <= 1 && continue
      links = r.selector.links
      for i in 2:length(parts)
        p = parts[i]
        has_sib = i <= length(links) && (links[i] == '+' || links[i] == '~')
        if has_sib || (!isempty(p.pseudos) && compound_has_pos(p))
          record_part_watch!(spec, p)
          spec.any && return nothing
        end
      end
    end
  end
  for v in values(idx.ids); scan_rules(v); end
  for v in values(idx.classes); scan_rules(v); end
  for v in values(idx.tags); scan_rules(v); end
  for v in values(idx.attrs); scan_rules(v); end
  scan_rules(idx.roots)
  scan_rules(idx.rest)
  length(POS_WATCH_CACHE) >= 64 && empty!(POS_WATCH_CACHE)
  POS_WATCH_CACHE[idx.rest] = spec
  spec
end

function build_dirty_sets(st::DirtyState, prev::StyleMemo, clock::Clock, watch::AncWatch, hov, act, foc,
                          self_els::Union{Base.IdSet{Element},Nothing}=nothing,
                          attr_edits::Union{Vector{Tuple{Element,String}},Nothing}=nothing,
                          anc_attrs::Union{Dict{String,Tuple{WatchSpec,Bool}},Nothing}=nothing,
                          child_parents::Union{Base.IdSet{Element},Nothing}=nothing,
                          pos_watch::Union{WatchSpec,Nothing}=nothing)
  dirty_subtrees = Base.IdSet{Element}()
  dirty_self = Base.IdSet{Element}()
  for e in st.subtrees
    push!(dirty_subtrees, e)
    mark_ancestors!(dirty_self, dirty_subtrees, e, watch, false)
  end
  for e in st.els
    mark_with_siblings!(dirty_subtrees, e)
    mark_ancestors!(dirty_self, dirty_subtrees, e, watch, false)
  end
  if self_els !== nothing
    for e in self_els
      push!(dirty_self, e)
      mark_ancestors!(dirty_self, dirty_subtrees, e, watch, false)
    end
  end
  if child_parents !== nothing
    for p in child_parents
      push!(dirty_self, p)
      mark_ancestors!(dirty_self, dirty_subtrees, p, watch, false)
      for k in p.children
        k isa Element || continue
        if pos_watch !== nothing && matches_watch(k, pos_watch)
          push!(dirty_subtrees, k)
        else
          push!(dirty_self, k)
        end
      end
    end
  end
  if attr_edits !== nothing
    for (e, k) in attr_edits
      push!(dirty_self, e)
      entry = anc_attrs !== nothing ? get(anc_attrs, k, nothing) : nothing
      if entry !== nothing
        wspec, has_sib = entry
        if wspec.any
          mark_with_siblings!(dirty_subtrees, e)
        else
          mark_matching_spec!(dirty_self, e, wspec)
          if has_sib && e.parent !== nothing
            found = false
            for sib in e.parent.children
              if !found
                sib === e && (found = true)
              elseif sib isa Element
                mark_matching_spec!(dirty_self, sib, wspec)
              end
            end
          end
        end
      end
      mark_ancestors!(dirty_self, dirty_subtrees, e, watch, false)
    end
  end
  if hov !== prev.hov
    if prev.hov !== nothing
      mark_with_siblings!(dirty_subtrees, prev.hov)
      mark_ancestors!(dirty_self, dirty_subtrees, prev.hov, watch, true)
    end
    if hov !== nothing
      mark_with_siblings!(dirty_subtrees, hov)
      mark_ancestors!(dirty_self, dirty_subtrees, hov, watch, true)
    end
  end
  if act !== prev.act
    if prev.act !== nothing
      mark_with_siblings!(dirty_subtrees, prev.act)
      mark_ancestors!(dirty_self, dirty_subtrees, prev.act, watch, true)
    end
    if act !== nothing
      mark_with_siblings!(dirty_subtrees, act)
      mark_ancestors!(dirty_self, dirty_subtrees, act, watch, true)
    end
  end
  if foc !== prev.foc || FOCUSED_VISIBLE[] != prev.foc_vis
    if prev.foc !== nothing
      mark_with_siblings!(dirty_subtrees, prev.foc)
      mark_ancestors!(dirty_self, dirty_subtrees, prev.foc, watch, true)
    end
    if foc !== nothing
      mark_with_siblings!(dirty_subtrees, foc)
      mark_ancestors!(dirty_self, dirty_subtrees, foc, watch, true)
    end
  end
  # Any element with active CSS animations or transitions must always be evaluated fresh
  for who in keys(clock.began)
    el = who isa Element ? who : (who isa Tuple && who[1] isa Element ? who[1] : nothing)
    if el !== nothing
      push!(dirty_self, el)
      a = el.parent
      while a !== nothing
        push!(dirty_self, a)
        a = a.parent
      end
    end
  end
  for (who, sh) in clock.shown
    if !isempty(sh.runs) || sh.busy
      el = who isa Element ? who : (who isa Tuple && who[1] isa Element ? who[1] : nothing)
      if el !== nothing
        push!(dirty_self, el)
        a = el.parent
        while a !== nothing
          push!(dirty_self, a)
          a = a.parent
        end
      end
    end
  end
  (dirty_subtrees, dirty_self)
end

function reuse_node!(look::Look, prev_nodes::IdDict{Element,MemoNode}, next_nodes::IdDict{Element,MemoNode}, timed::Bool, clock, e::Element, mn::MemoNode)
  look.styles[e] = mn.style
  mn.style.container != :none && (look.contained = true)
  next_nodes[e] = mn
  mn.before === nothing || (look.before[e] = mn.before)
  mn.after === nothing || (look.after[e] = mn.after)
  mn.marker === nothing || (look.marker[e] = mn.marker)
  if timed && clock !== nothing
    sh = get(clock.shown, e, nothing)
    sh === nothing || (clock.nextshown[e] = sh)
    if mn.before !== nothing
      shb = get(clock.shown, (e, :before), nothing)
      shb === nothing || (clock.nextshown[(e, :before)] = shb)
    end
    if mn.after !== nothing
      sha = get(clock.shown, (e, :after), nothing)
      sha === nothing || (clock.nextshown[(e, :after)] = sha)
    end
    if mn.marker !== nothing
      shm = get(clock.shown, (e, :marker), nothing)
      shm === nothing || (clock.nextshown[(e, :marker)] = shm)
    end
  end
  if !isempty(e.children)
    @inbounds for k in e.children
      if k isa Element
        kmn = get(prev_nodes, k, nothing)
        kmn === nothing || reuse_node!(look, prev_nodes, next_nodes, timed, clock, k, kmn)
      end
    end
  end
  sr = shadow(e)
  if sr !== nothing && !isempty(sr.children)
    @inbounds for k in sr.children
      if k isa Element
        kmn = get(prev_nodes, k, nothing)
        kmn === nothing || reuse_node!(look, prev_nodes, next_nodes, timed, clock, k, kmn)
      end
    end
  end
  nothing
end

"Compute `@starting-style` baseline `Shown` for a newly-rendered element `e`, or `nothing` if no `@starting-style` rule matches"
function starting_before_style!(env::StyleEnv, e::Element, s::Style, parent::Style, c::Context, anc_bits::Bloom, parent_bits::Bloom, state_bits::UInt8)
  s.display == :none && return nothing
  prev_shown = get(env.clock.shown, e, nothing)
  (prev_shown === nothing || (prev_shown.style::Style).display == :none) || return nothing
  sidx = get(STARTING_INDEX_CACHE, env.page.rest, nothing)
  sidx === nothing && return nothing
  start_found = Found[]
  start_var_rules = Tuple{Rule,Int}[]
  each_rule(sidx, e, anc_bits, parent_bits, state_bits) do r
    isempty(r.container) || env_inside(env, r, e) || return
    r.selector.pseudo == :none || return
    w = r.selector.weight
    ord = r.order
    lay = r.layer
    @inbounds for d in r.prop_decls
      add_found!(start_found, 2, lay, w, ord, d.name, d.value, d.important)
    end
    isempty(r.var_decls) || push!(start_var_rules, (r, 2))
  end
  (isempty(start_found) && isempty(start_var_rules)) && return nothing
  all_found = vcat(env.found, start_found)
  all_var_rules = isempty(start_var_rules) ? env.var_rules : vcat(env.var_rules, start_var_rules)
  start_s = child(parent)
  saved_until, saved_anim = env.look.until, env.animated
  apply_style!(env, start_s, all_found, env.var_found, c, parent, e, all_var_rules)
  env.look.until, env.animated = saved_until, saved_anim
  settle!(start_s, parent, e.tag)
  Shown(start_s, NO_RUNS, false)
end

function sheet_diff_spec(prev::Stylesheet, css::Stylesheet)
  prev.faces == css.faces || return nothing
  prev.props == css.props || return nothing
  prev.frames == css.frames || return nothing
  prev.layers == css.layers || return nothing
  pr = prev.rules
  nr = css.rules
  np, nn = length(pr), length(nr)
  @inline same_rule(a::Rule, b::Rule) = a.selector === b.selector && a.declarations === b.declarations && a.layer == b.layer && a.media === b.media && a.container === b.container
  lo = 1
  minn = min(np, nn)
  while lo <= minn && same_rule(pr[lo], nr[lo])
    lo += 1
  end
  hip, hin = np, nn
  while hip >= lo && hin >= lo && same_rule(pr[hip], nr[hin])
    hip -= 1
    hin -= 1
  end
  psr = starting_rules(prev)
  nsr = starting_rules(css)
  length(psr) == length(nsr) || return nothing
  @inbounds for i in eachindex(psr)
    same_rule(psr[i], nsr[i]) || return nothing
  end
  diff_count = max(0, hip - lo + 1) + max(0, hin - lo + 1)
  diff_count > 32 && return nothing
  spec = WatchSpec()
  @inbounds for i in lo:hip
    record_part_watch!(spec, pr[i].selector.parts[1])
    spec.any && return nothing
  end
  @inbounds for i in lo:hin
    record_part_watch!(spec, nr[i].selector.parts[1])
    spec.any && return nothing
  end
  spec
end

function mark_matching_spec!(dirty_self::Base.IdSet{Element}, e::Element, spec::WatchSpec)
  if matches_watch(e, spec)
    push!(dirty_self, e)
    a = e.parent
    while a !== nothing
      push!(dirty_self, a)
      a = a.parent
    end
  end
  if !isempty(e.children)
    @inbounds for k in e.children
      k isa Element && mark_matching_spec!(dirty_self, k, spec)
    end
  end
  nothing
end

function has_non_inherited_inherit(found::Vector{Found})
  @inbounds for f in found
    val = f[7]
    nc = ncodeunits(val)
    nc >= 7 || continue
    b1 = codeunit(val, 1)
    if b1 == UInt8('i') || b1 == UInt8('I') || b1 == UInt8(' ') || b1 == UInt8('\t')
      if lower_strip(val) == "inherit"
        nm = f[6]
        p = get(PROPS, nm, nothing)
        if p === nothing
          (nm == "all" || nm == "overflow-x" || nm == "overflow-y") && return true
        elseif !p.inherited
          return true
        end
      end
    end
  end
  false
end

function collect_host_rules!(env::StyleEnv, index::Index, origin::Int, e::Element, anc_bits::Bloom, parent_bits::Bloom, state_bits::UInt8)
  isempty(index.hosts) && return nothing
  prev = CURRENT_HOST[]
  CURRENT_HOST[] = e
  try
    try_rules(index.hosts, e, anc_bits, parent_bits, state_bits) do r
      isempty(r.container) || env_inside(env, r, e) || return
      p = r.selector.pseudo
      if p == :none
        w = r.selector.weight
        ord = r.order
        lay = r.layer
        @inbounds for d in r.prop_decls
          add_found!(env.found, origin, lay, w, ord, d.name, d.value, d.important)
        end
        if !isempty(r.var_decls)
          push!(env.var_rules, (r, origin))
        end
      elseif p == :before
        push!(env.before_rules, (r, origin))
        r.has_content && (env.has_before_content = true)
      elseif p == :after
        push!(env.after_rules, (r, origin))
        r.has_content && (env.has_after_content = true)
      end
    end
  finally
    CURRENT_HOST[] = prev
  end
end

function finish_el!(env::StyleEnv, e::Element, s::Style, parent::Style, c::Context, moving_in, scheme_in::String, here::String, anc_bits::Bloom, parent_bits::Bloom, state_bits::UInt8, inc, force_subtree::Bool, scached=nothing)
  env.animated = false
  top, bottom = apply_style!(env, s, env.found, env.var_found, c, parent, e, env.var_rules)
  isempty(env.css.faces) || s.family === parent.family || (s.family = String[env_family(env, name) for name in s.family])
  settle!(s, parent, e.tag)
  e.tag in LOOSE && (s.loose = (top, bottom))
  next_moving = if env.timed
    starting = starting_before_style!(env, e, s, parent, c, anc_bits, parent_bits, state_bits)
    going, stops = change!(env.clock, s, parent, env.found, e, moving_in, env.animated, env.at; starting)
    env.look.until = max(env.look.until, stops)
    going
  else
    moving_in
  end
  e.parent === nothing && (env.rootsize = s.size)
  if has_non_inherited_inherit(env.found)
    INHERIT_NON_INH[e] = true
  else
    delete!(INHERIT_NON_INH, e)
  end
  prev_mn = (inc !== nothing && inc.prev !== nothing) ? get(inc.prev.nodes, e, nothing) : nothing
  reused_style = false
  if prev_mn !== nothing && next_moving === NOT_MOVING && !env.animated
    if prev_mn.here == here && styles_equal(s, prev_mn.style) && vars_equal_used(s.vars, prev_mn.style.vars, CURRENT_USED_VARS[], CURRENT_INLINE_VARS[])
      reused_style = true
      if !force_subtree && !(e in inc.dirty_subtrees)
        s = prev_mn.style
        if env.timed
          env.clock.nextshown[e] = Shown(s, NO_RUNS, false)
        end
      end
    end
  end
  env.look.styles[e] = s
  s.container != :none && (env.look.contained = true)
  pc = (env.containers !== nothing && s.container != :none) ? let (pw, ph) = container_dims(env.containers, e, env.wide, env.high; self=true); Context(env.wide, env.rootsize, env.quirks, env.high, pw, ph) end : c
  env.has_before_content && apply_pseudo!(env, :before, env.before_rules, e, s, pc, next_moving)
  env.has_after_content && apply_pseudo!(env, :after, env.after_rules, e, s, pc, next_moving)
  isempty(env.marker_rules) || apply_pseudo!(env, :marker, env.marker_rules, e, s, pc, next_moving)
  bef = get(env.look.before, e, nothing)
  aft = get(env.look.after, e, nothing)
  mrk = get(env.look.marker, e, nothing)
  if inc !== nothing && inc.prev !== nothing && !LAST_STYLES_CHANGED[]
    if !reused_style || prev_mn === nothing || !same_opt_style(bef, prev_mn.before) || !same_opt_style(aft, prev_mn.after) || !same_opt_style(mrk, prev_mn.marker)
      LAST_STYLES_CHANGED[] = true
    end
  end
  if inc !== nothing
    inc.next_nodes[e] = MemoNode(s, parent, scheme_in, here, bef, aft, mrk)
  end
  if !isempty(e.children)
    eb = element_bloom(e)
    child_bits = anc_bits | eb
    child_force = force_subtree || (inc !== nothing && (e in inc.dirty_subtrees))
    for k in e.children
      k isa Element && visit_el!(env, k, s, next_moving, here, child_bits, eb, inc, child_force)
    end
  end
  sr = shadow(e)
  if sr !== nothing && !isempty(sr.children)
    if scached === nothing
      ssheets = collect_shadow_sheets(sr)
      scached = cached_sheet_list(ssheets, env.wide, env.high, "", env.from, env.load)
    end
    senv = StyleEnv(
      env.wide, env.high, env.quirks, scached.css, scached.index, env.look,
      env.containers, env.at, env.clock, env.timed, env.prefers,
      env.load, env.from, Dict{String,String}(), env.rootsize, env.root_dark, false,
      Found[], Found[], Tuple{Rule,Int}[], Found[], Found[], Pair{String,String}[],
      Tuple{Rule,Int}[], Tuple{Rule,Int}[], Tuple{Rule,Int}[],
      false, false,
      Dict{String,String}(), Dict{String,Union{String,Nothing}}(), Set{String}(),
      IdDict{VarDict,IdDict{Rule,Bool}}(),
    )
    for k in sr.children
      k isa Element && visit_el!(senv, k, s, next_moving, here, BLOOM_ZERO, BLOOM_ZERO, inc, true)
    end
  end
  nothing
end

function visit_el!(env::StyleEnv, e::Element, parent::Style, moving, scheme::String, anc_bits::Bloom, parent_bits::Bloom, inc=nothing, force_subtree::Bool=false)
  e.tag == "#comment" && return nothing
  if inc !== nothing && inc.prev !== nothing && !force_subtree && moving === NOT_MOVING && (e.parent === nothing || env.rootsize == inc.prev.rootsize)
    if !(e in inc.dirty_subtrees) && !(e in inc.dirty_self)
      mn = get(inc.prev.nodes, e, nothing)
      if mn !== nothing && mn.scheme == scheme &&
         (e.parent === nothing || mn.parent === parent || (!haskey(INHERIT_NON_INH, e) && inherited_equal(mn.parent, parent)))
        if e.parent === nothing
          env.rootsize = inc.prev.rootsize
          env.root_dark = inc.prev.root_dark
        end
        push!(LAST_CLEAN_ROOTS, e)
        reuse_node!(env.look, inc.prev.nodes, inc.next_nodes, env.timed, env.clock, e, mn)
        return nothing
      end
    end
  end
  cwide, chigh = container_dims(env.containers, e, env.wide, env.high)
  c = Context(env.wide, env.rootsize, env.quirks, env.high, cwide, chigh)
  s = child(parent)
  empty!(env.found)
  empty!(env.var_found)
  empty!(env.var_rules)
  empty!(env.before_rules)
  empty!(env.after_rules)
  empty!(env.marker_rules)
  env.has_before_content = false
  env.has_after_content = false
  hov, act, foc = HOVERED[], ACTIVED[], FOCUSED[]
  state_bits = (hov === nothing && act === nothing && foc === nothing) ? UInt8(0) : elem_state_bits(e, hov, act, foc)
  collect_rules!(env, BROWSER_INDEX, 0, e, anc_bits, parent_bits, state_bits)
  env.quirks && collect_rules!(env, QUIRKS_INDEX, 0, e, anc_bits, parent_bits, state_bits)
  hints!(env.hints_buf, e)
  if !isempty(env.hints_buf)
    @inbounds for (i, (name, value)) in enumerate(env.hints_buf)
      add_found!(env.found, 1, 0, (0, 0, 0), i, name, value, false)
    end
  end
  sr = shadow(e)
  scached = nothing
  if sr !== nothing
    ssheets = collect_shadow_sheets(sr)
    scached = cached_sheet_list(ssheets, env.wide, env.high, "", env.from, env.load)
    collect_host_rules!(env, scached.index, 1, e, anc_bits, parent_bits, state_bits)
  end
  collect_rules!(env, env.page, 2, e, anc_bits, parent_bits, state_bits)
  style_attr = attr(e, "style")
  if !isempty(style_attr)
    occursin("var(", style_attr) && CURRENT_INLINE_VARS[] !== EMPTY_STR_SET && scan_vars!(CURRENT_INLINE_VARS[], style_attr)
    for (i, d) in enumerate(declarations(style_attr))
      if startswith(d.name, "--")
        add_found!(env.var_found, 3, 0, (0, 0, 0), i, d.name, d.value, d.important)
      else
        add_found!(env.found, 3, 0, (0, 0, 0), i, d.name, d.value, d.important)
      end
    end
  end
  if e.parent === nothing && !isempty(env.css.props)
    # A variable that the page gives a first value has it from the top of the page down
    s.vars = merge(env.css.props, s.vars)
  end
  # The element's colour scheme, which what's in it has too unless it says another
  here = something(said_scheme(env.found), scheme)
  dark = dark_scheme(here, env.prefers)
  e.parent === nothing && (env.root_dark = dark)
  if dark == DARK_SCHEME[]
    finish_el!(env, e, s, parent, c, moving, scheme, here, anc_bits, parent_bits, state_bits, inc, force_subtree, scached)
  else
    with(() -> finish_el!(env, e, s, parent, c, moving, scheme, here, anc_bits, parent_bits, state_bits, inc, force_subtree, scached), DARK_SCHEME => dark)
  end
  nothing
end

styles(doc::Document, wide; extra="", high=800, load=address -> nothing, base="", containers=nothing, at=nothing, clock=nothing, commit=true) = begin
  clock === nothing || again!(clock)
  from = isempty(doc.base) ? String(base) : resolve(base, doc.base)
  cached = cached_sheet(doc, Float64(wide), Float64(high), extra, from, load)
  css = cached.css
  page = cached.index
  look = Look(IdDict{Element,Style}(), IdDict{Element,Style}(), IdDict{Element,Style}(), IdDict{Element,Style}(), css, cached.contained, 0.0)
  pscheme = page_scheme(doc)
  hov, act, foc = HOVERED[], ACTIVED[], FOCUSED[]
  tracked_st = clock !== nothing ? get(TRACKED_DIRTY, doc.root, nothing) : nothing
  CURRENT_USED_VARS[] = tracked_st !== nothing ? get_used_vars(page, css) : EMPTY_STR_SET
  CURRENT_INLINE_VARS[] = tracked_st !== nothing ? get!(() -> Set{String}(), INLINE_USED_VARS, doc.root) : EMPTY_STR_SET
  LAST_STYLES_CHANGED[] = true
  empty!(LAST_CLEAN_ROOTS)
  inc = if tracked_st !== nothing
    prev = get(STYLE_MEMO, clock, nothing)
    base_reuse = prev !== nothing && !tracked_st.all &&
                 prev.root === doc.root &&
                 prev.wide == Float64(wide) && prev.high == Float64(high) &&
                 prev.dark == DARK[] && prev.quirks == (doc.mode == :quirks) &&
                 prev.page_scheme == pscheme &&
                 (length(tracked_st.els) + length(tracked_st.subtrees) <= 256)
    diff_spec = if base_reuse && prev.sheet !== css
      sheet_diff_spec(prev.sheet, css)
    else
      nothing
    end
    can_reuse = base_reuse && (prev.sheet === css || diff_spec !== nothing)
    if can_reuse
      LAST_STYLES_CHANGED[] = false
      watch = get_anc_watch(page)
      self_els = get(TRACKED_SELF, doc.root, nothing)
      attr_edits = get(TRACKED_ATTRS, doc.root, nothing)
      anc_attrs = (attr_edits !== nothing && !isempty(attr_edits)) ? get_anc_attrs(page) : nothing
      child_parents = get(TRACKED_CHILDREN, doc.root, nothing)
      pos_watch = (child_parents !== nothing && !isempty(child_parents)) ? get_pos_watch(page) : nothing
      ds, dself = build_dirty_sets(tracked_st, prev, clock, watch, hov, act, foc, self_els, attr_edits, anc_attrs, child_parents, pos_watch)
      dirty_containers!(ds, get(MEMO_CONTAINERS, clock, nothing), containers)
      diff_spec !== nothing && mark_matching_spec!(dself, doc.root, diff_spec)
      IncrementalCtx(prev, IdDict{Element,MemoNode}(), ds, dself)
    else
      IncrementalCtx(nothing, IdDict{Element,MemoNode}(), Base.IdSet{Element}(), Base.IdSet{Element}())
    end
  else
    nothing
  end
  env = StyleEnv(
    Float64(wide), Float64(high), doc.mode == :quirks, css, page, look,
    containers, at, clock, clock !== nothing && at !== nothing, DARK[],
    load, from, Dict{String,String}(), 16.0, false, false,
    Found[], Found[], Tuple{Rule,Int}[], Found[], Found[], Pair{String,String}[],
    Tuple{Rule,Int}[], Tuple{Rule,Int}[], Tuple{Rule,Int}[],
    false, false,
    Dict{String,String}(), Dict{String,Union{String,Nothing}}(), Set{String}(),
    IdDict{VarDict,IdDict{Rule,Bool}}(),
  )
  visit_el!(env, doc.root, Style(), NOT_MOVING, pscheme, BLOOM_ZERO, BLOOM_ZERO, inc, false)
  if inc !== nothing && inc.prev !== nothing && (look.until > 0.0 || length(inc.next_nodes) != length(inc.prev.nodes))
    LAST_STYLES_CHANGED[] = true
  end
  if inc !== nothing && clock !== nothing
    PENDING_MEMO[clock] = StyleMemo(doc.root, css, Float64(wide), Float64(high), DARK[], doc.mode == :quirks, pscheme, env.rootsize, env.root_dark, hov, act, foc, FOCUSED_VISIBLE[], inc.next_nodes)
    PENDING_CONTAINERS[clock] = containers === nothing ? nothing : copy(containers)
  end
  # What the page's <html> or <body> says of what overflows is for the window, which shows all of the page here
  top = look.styles[doc.root]
  if top.overflow == :visible && haskey(look.styles, doc.body)
    bs = look.styles[doc.body]
    if bs.overflow != :visible
      bs = copy(bs)
      bs.overflow = :visible
      look.styles[doc.body] = bs
    end
  end
  if top.overflow != :visible
    top = copy(top)
    top.overflow = :visible
    look.styles[doc.root] = top
  end
  # Where a page whose colour scheme is dark gives no background, it's dark, as the window is in a browser
  if env.root_dark && alpha(top.background) == 0 && isempty(top.image)
    body = get(look.styles, doc.body, nothing)
    if body === nothing || (alpha(body.background) == 0 && isempty(body.image))
      top = copy(top)
      top.background = DARK_CANVAS
      look.styles[doc.root] = top
    end
  end
  clock === nothing || !commit || commit!(clock)
  look
end
