# Runs the scripts of a page, and gives them the page: `document`, its
# elements, events and timers.
#
#     doc = document(html)
#     s = Scripts(doc; load, base)     # a JavaScript world for the page, with `window` and `document` in it
#     start!(s)                        # run each <script> of the page in its order, then say that the page is read
#     s.changed                        # a script has changed the tree of `doc` since this was last set to false
#     step!(s)                         # run the timers that are due. Gives how many seconds until the next, or nothing.
#     click!(s, element, x, y)         # tell the scripts of a click. False when a script said to do no more.
#     fire!(s, element, "input")       # tell them of any other event
#     s.log                            # what the scripts printed, and the errors that they threw
#     evaluate(s, "document.title")    # run more JavaScript in the page
#     close(s)
#
# The tree stays what dom.jl made: the same `Element` and `Text` objects that
# the styles and the layout read. A script holds a node as a number, and the
# functions under "what a script can ask" read and change the node of a number.
# window.jl, which is JavaScript, makes the objects that a script sees from
# those functions.
#
# A script that throws stops, and the page goes on: what it threw is in
# `s.log` as an `:error`. `say(level, text)` is called with each line too.
#
# `load(address)` gives the bytes or the text of a file that the page names, or
# nothing: a script with a `src`, and what a script asks for with `fetch` or
# XMLHttpRequest. Nothing is asked of the web here. For a file that's on its
# way, `load` gives `:waiting`: `step!` asks again, and the script that waits
# for it goes on when it has come.
#
# What the scripts see of the window, they ask of four functions that the
# caller can set: `s.window()` is its size, `s.scroll()` is how far down the
# page its top is, and `s.scroll(y)` moves it there. `s.go(address)` goes to
# another page, as when a script sets `location.href` or sends a form. With
# none, the page stays and the log says so. `s.focused(element)` is told which
# element a script gave the keyboard. `allowed(address)` says whether a
# script may read the file at an address with `fetch` or XMLHttpRequest: a
# browser lets a script read another site's file only when that site agrees.
# With none, a script reads whatever `load` gives.
#
# A `<script type="module">` runs too, with the modules that it imports, and
# so does `import()`. The page's `<script type="importmap">` says where a
# name like `three` is. Modules wait for their files, and run after the
# page's other scripts, in the page's order: see "modules" below and
# module.jl. The page is ready (`DOMContentLoaded`) once they've run. A
# module may take 30 seconds when it first runs, since that's often where it
# builds what the page shows.
#
# What a script can't do here:
#
# - `document.write`. The page is read before its first script runs, so a
#   script in the <head> sees the whole page.
# - Send anything: `fetch` and XMLHttpRequest only get, through `load`, and a
#   form that sends with "post" goes nowhere.
# - Workers, WebSocket, shadow trees and custom elements. A <canvas> draws in 2D
#   (context.jl) and with WebGL (gl.jl), but not with WebGPU.
# - `getComputedStyle` knows only what `computed` gives: see live.jl.
#
# A list like `childNodes` or `children` is the nodes as they were when it was
# asked for. It doesn't change when the page does.
#
# The page that the scripts changed is laid out by live.jl, which gives this
# file the three things that need a layout: `place`, `at` and `computed`.

@use Random: RandomDevice
@use Base64: base64decode, base64encode
@use "./app_name" APP
@use "./jsc" => JS
@use "./jsc" Context Object ScriptError Raw
@use "./dom" Node Element Text Document document attr text VOID RAW shadow shadow_host set_shadow! set_shadow_adopted! attr_order
@use "./css" selectors matches resolve media DARK REDUCED_MOTION declarations
@use "./style" dirty_el! dirty_self! dirty_attr! dirty_subtree! dirty_children!
using Base.ScopedValues: with
@use "./form" sent
@use "./window" WINDOW
@use "./context" => Drawing
@use "./canvas" => CanvasMod
@use "./module" Converted script_of wrapped LOADER
@use "./gl" giveback!
@use "./video" => Film

"The modules of a page: where its import map says each name is, and each module that was asked for"
mutable struct Modules
  imports::Vector{Pair{String,String}}                           # a name, or the start of an address, and the address that it's at
  scopes::Vector{Pair{String,Vector{Pair{String,String}}}}       # the same for the modules whose address starts with the first
  made::Dict{String,Any}         # each module by its address: (its Converted, the addresses that it imports, its own address), or the error that stopped it
  defined::Set{String}           # the modules that the page has the function of
  named::IdDict{Element,String}  # the address that each <script type="module"> with no file is known by
  limit::Any                     # how many seconds the page's other scripts may run, or nothing for no limit
end
Modules(limit=nothing) = Modules(Pair{String,String}[], Pair{String,Vector{Pair{String,String}}}[], Dict{String,Any}(), Set{String}(), IdDict{Element,String}(), limit)

# How many seconds a module may take when it first runs. A module often builds what the page shows then, like a scene
# of three.js, which can take longer than the page's other scripts may.
const MODULE_LIMIT = 30

"The scripts of a page, and what they need of it"
mutable struct Scripts
  js::Context
  doc::Document
  nodes::Dict{Int,Node}          # the nodes that a script may hold, by number
  numbers::IdDict{Node,Int}
  last::Int                      # the last number that was given
  kept::Int                      # how many nodes had a number after the last sweep
  changed::Bool                  # a script changed the tree since the page was laid out
  log::Vector{Tuple{Symbol,String}}
  say::Function                  # called with the level and the text of each line of the log
  load::Function
  base::String                   # the address of the page
  place::Function                # the rectangles of an element's box on the page: (left, top, wide, tall) each
  at::Function                   # the element at a point of the page, or nothing
  computed::Function             # what the page's CSS gives an element for a property, as CSS writes it, or nothing
  window::Function               # how wide and how high the window that the page is seen through is, and maybe a third value: true when the screen is in dark mode
  hooks::Dict{String,Object}     # the functions of window.jl that Julia calls
  ran::IdDict{Element,Bool}      # the <script> elements that have run
  contents::IdDict{Element,Element}   # what's in each <template>: a fragment that's kept apart from the page
  selectors::Dict{String,Any}    # each selector that a script has used, read
  started::Float64
  scroll::Function               # `scroll()` is how far down the page the top of the window is, and `scroll(y)` moves it there
  go::Any                        # `go(address)` goes to another page, or nothing when the page can go nowhere
  focused::Function              # told the element that has the keyboard now, or nothing
  allowed::Function              # true when a script may read what's at an address, with `fetch` or XMLHttpRequest
  pending::Vector{Element}       # the <script> elements whose file is on its way
  modules::Modules
  unready::Bool                  # the page waits for its modules before it says that it's ready
  full_changed::Bool             # true when any non-compositor DOM mutation occurred since last layout
  composited::Vector{Element}    # elements whose inline style only changed transform/opacity
end

const VISUAL_DIRTY = WeakKeyDict{Scripts,Bool}()

const VISUAL_ATTRS = Set{String}([
  "src", "href", "value", "checked", "disabled", "selected", "open", "hidden", "placeholder",
  "type", "rows", "cols", "width", "height", "colspan", "rowspan", "dir", "align", "valign",
  "size", "viewbox", "d", "fill", "stroke", "cx", "cy", "r", "rx", "ry", "x", "y", "x1", "y1",
  "x2", "y2", "points", "transform", "stroke-width", "stroke-linecap", "stroke-linejoin",
  "stroke-dasharray", "stroke-dashoffset", "opacity", "fill-opacity", "stroke-opacity",
  "clip-path", "preserveaspectratio", "alt", "start", "reversed", "media", "rel", "poster",
  "controls", "loop", "autoplay", "muted", "content", "name",
])

const VISUAL_TAGS = Set{String}([
  "style", "link", "svg", "path", "circle", "rect", "line", "polyline", "polygon", "ellipse",
  "g", "defs", "use", "clippath", "mask", "lineargradient", "radialgradient", "stop", "text",
  "tspan", "input", "textarea", "select", "option", "img", "video", "canvas", "iframe",
  "meta", "base",
])

const SVG_PAINT_ATTRS = Set{String}([
  "d", "pathlength", "stroke-dashoffset", "stroke-dasharray", "stroke-width", "stroke", "fill",
  "fill-opacity", "stroke-opacity", "opacity", "transform", "cx", "cy", "r", "rx", "ry",
  "x", "y", "x1", "y1", "x2", "y2", "points", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
  "fill-rule", "clip-rule", "offset", "stop-color", "stop-opacity",
])
const SVG_ATTR_DIRTY = WeakKeyDict{Scripts,Vector{Tuple{Element,String,Union{String,Nothing}}}}()

function enclosing_svg(e::Element)
  p = e.parent
  for _ in 1:12
    p === nothing && return nothing
    p.tag == "svg" && return p
    p = p.parent
  end
  nothing
end

# No more lines than this are kept in the log: a script in a loop can print for ever
const LINES = 1000
# How many ms pass before a file that's on its way is asked for again
const PATIENCE = 50.0

"""
A JavaScript world for the page of `doc`. `load(address)` gives the bytes or
the text of a file, or nothing. `base` is the address of the page. `limit` is
how many seconds a script may run before it's stopped.
"""
const HAS_PARENT = WeakKeyDict{Scripts,Bool}()
const ON_POST_PARENT = WeakKeyDict{Scripts,Function}()
const ON_POST_FRAME = WeakKeyDict{Scripts,Function}()

Scripts(doc::Document; load=address -> nothing, pictures=nothing, base="", say=(level, text) -> nothing, limit=10,
        place=e -> NTuple{4,Float64}[], at=(x, y) -> nothing, computed=(e, name) -> nothing, window=() -> (1024.0, 768.0),
        scroll=(y...) -> 0.0, go=nothing, focused=e -> nothing, allowed=address -> true, has_parent::Bool=false) = begin
  s = Scripts(Context(; limit), doc, Dict{Int,Node}(), IdDict{Node,Int}(), 0, 0, false, Tuple{Symbol,String}[], say, load, String(base),
              place, at, computed, window, Dict{String,Object}(), IdDict{Element,Bool}(), IdDict{Element,Element}(), Dict{String,Any}(), time(),
              scroll, go, focused, allowed, Element[], Modules(limit), false, false, Element[])
  has_parent && (HAS_PARENT[s] = true)
  apart!(s, doc.root)
  made = JS.evaluate(s.js, WINDOW; name="window.js")(natives(s, pictures), snapshot(s, Node[doc.root]))
  s.kept = length(s.nodes)
  JS.evaluate(s.js, LOADER; name="modules.js")(Dict{String,Any}(
    # What `import()` asks: the address of the module, once it's there with what it imports, false while a file is on its way
    "gather" => (name, from) -> begin
      address = module_address(s, name, from)
      address === nothing && error("No module is named $name")
      got = gather!(s, address)
      got === :waiting ? false : got === true ? address : error(got)
    end,
    "resolve" => (name, from) -> something(module_address(s, name, from), name)))
  for name in ("tick", "waiting", "click", "fire", "crossing", "script", "ready", "alive", "rejected", "focus", "input", "submit", "locked", "unlock", "flush", "select", "deliverMessage")
    s.hooks[name] = made[name]
  end
  JS.unhandled!(s.js, s.hooks["rejected"])
  # A <canvas> that a script can draw on: see context.jl
  s.hooks["ending"] = Drawing.start!(s.js; node=id -> element(s, id), load=address -> s.load(resolve(home(s), address)), pictures, now=() -> time() - s.started, changed=() -> (s.changed = true; s.full_changed = true; VISUAL_DIRTY[s] = true))
  s
end

Base.close(s::Scripts) = begin
  for n in values(s.nodes)
    n isa Element && n.tag == "canvas" && CanvasMod.forget!(n)
  end
  delete!(HAS_PARENT, s)
  delete!(ON_POST_PARENT, s)
  delete!(ON_POST_FRAME, s)
  delete!(VISUAL_DIRTY, s)
  delete!(SVG_ATTR_DIRTY, s)
  empty!(s.hooks)
  empty!(s.nodes)
  empty!(s.numbers)
  empty!(s.ran)
  empty!(s.contents)
  empty!(s.selectors)
  empty!(s.pending)
  empty!(s.composited)
  s.scroll = (y...) -> 0.0
  s.focused = _ -> nothing
  s.place = _ -> NTuple{4,Float64}[]
  s.at = (_, _) -> nothing
  s.computed = (_, _) -> nothing
  s.window = () -> (1024.0, 768.0)
  s.load = _ -> nothing
  s.go = nothing
  close(s.js)
  giveback!()
  nothing
end
Base.isopen(s::Scripts) = isopen(s.js)

"Add a line to the log of `s`"
note!(s::Scripts, level::Symbol, text::AbstractString) = begin
  length(s.log) >= LINES && popfirst!(s.log)
  push!(s.log, (level, String(text)))
  s.say(level, String(text))
  nothing
end

"""
Do `f`, which runs a script. What the script throws goes in the log, and
`default` is given. A script that used WebGL made its OpenGL context current,
and the one that was current before comes back.
"""
guarded(f, s::Scripts, default=nothing) =
  try
    f()
  catch e
    e isa ScriptError || rethrow()
    note!(s, :error, sprint(showerror, e))
    default
  finally
    giveback!()
  end

# --- nodes and their numbers --------------------------------------------------------------

number(s::Scripts, ::Nothing) = 0
number(s::Scripts, n::Node) = get!(s.numbers, n) do
  s.nodes[s.last += 1] = n
  s.last
end

node(s::Scripts, id) = get(() -> error("the node is gone"), s.nodes, Int(id))
element(s::Scripts, id) = (n = node(s, id); n isa Element ? n : error("the node is not an element"))

iscomment(n::Node) = n isa Element && n.tag == "#comment"
isfragment(n::Node) = n isa Element && n.tag == "#fragment"
kind(n::Node) = n isa Text ? 3 : iscomment(n) ? 8 : isfragment(n) ? 11 : 1

"The address of the page, which the addresses in it are from"
home(s::Scripts) = isempty(s.doc.base) ? s.base : resolve(s.base, s.doc.base)

"True when `n` is in the page, and not in a tree that only a script holds"
connected(s::Scripts, n::Node) = begin
  while true
    if n.parent !== nothing
      n = n.parent
    elseif n isa Element && (h = shadow_host(n)) !== nothing
      n = h
    else
      break
    end
  end
  n === s.doc.root
end

"Where `n` is among the children of its parent"
index(n::Node) = findfirst(c -> c === n, n.parent.children)

"Take `n` out of its parent"
detach!(n::Node) = begin
  n.parent === nothing && return n
  deleteat!(n.parent.children, index(n))
  n.parent = nothing
  n
end

"A copy of `n`, and of what's in it when `deep`"
clone(s::Scripts, n::Text, deep) = Text(n.text, nothing)
clone(s::Scripts, e::Element, deep) = begin
  made = Element(e.tag, copy(e.attrs))
  deep && for c in e.children
    k = clone(s, c, true)
    k.parent = made
    push!(made.children, k)
  end
  deep && haskey(s.contents, e) && (s.contents[made] = clone(s, s.contents[e], true))
  made
end

"""
Take what's in each <template> under `n` out of the tree, into a fragment of
its own. As in a browser, it's no part of the page: a script gets it from the
template's `content`, and no search of the page finds it.
"""
apart!(s::Scripts, n::Node) = begin
  n isa Element || return n
  if n.tag == "template" && !isempty(n.children)
    refill!(get!(() -> Element("#fragment"), s.contents, n), copy(n.children))
    empty!(n.children)
    apart!(s, s.contents[n])
  else
    foreach(c -> apart!(s, c), n.children)
  end
  n
end

"-1 when `a` is before `b` in the page, 1 when it's after, and 0 when they aren't in one tree"
order(a::Node, b::Node) = begin
  trail(n) = begin
    steps = Int[]
    while n.parent !== nothing
      pushfirst!(steps, index(n))
      n = n.parent
    end
    (n, steps)
  end
  (ra, ta), (rb, tb) = trail(a), trail(b)
  ra === rb ? cmp(ta, tb) : 0
end

# --- HTML from a tree, and a tree from HTML -----------------------------------------------

escaped(s, quotes) = replace(s, '&' => "&amp;", '<' => "&lt;", '>' => "&gt;", (quotes ? ('"' => "&quot;",) : ())...)

"Write the HTML of `n`. What's in a <template> is written from its fragment."
html(io::IO, s::Scripts, n::Text) = print(io, n.parent !== nothing && n.parent.tag in RAW ? n.text : escaped(n.text, false))
html(io::IO, s::Scripts, e::Element) = begin
  iscomment(e) && return print(io, "<!--", attr(e, "data"), "-->")
  isfragment(e) && return inner(io, s, e)
  print(io, '<', e.tag)
  for (name, value) in e.attrs
    print(io, ' ', name, "=\"", escaped(value, true), '"')
  end
  print(io, '>')
  e.tag in VOID && return
  inner(io, s, e)
  print(io, "</", e.tag, '>')
end
inner(io::IO, s::Scripts, e::Element) = foreach(c -> html(io, s, c), get(s.contents, e, e).children)

# What the HTML of a part of a table (or RCDATA element) has to be in, to be read as that part
const AROUND = Dict("table" => ("<table>", 1), "thead" => ("<table><thead>", 2), "tbody" => ("<table><tbody>", 2), "tfoot" => ("<table><tfoot>", 2),
                    "tr" => ("<table><tbody><tr>", 3), "colgroup" => ("<table><colgroup>", 2),
                    "textarea" => ("<textarea>", 1), "title" => ("<title>", 1))
const RAWTEXT_TAGS = ("script", "style", "xmp", "iframe", "noembed", "noframes", "plaintext")

"The tag of the <svg> or <math> that `e` is in, or that it is, or nothing"
foreign(e) = (while e isa Element; e.tag in ("svg", "math") && return e.tag; e = e.parent end; nothing)

"The nodes that `html` writes, as it would be read in the element `inside` (`nothing` is the body). They're in no tree."
parsed(s::Scripts, html::AbstractString, inside::Union{Element,Nothing}) = begin
  if inside !== nothing && inside.tag in RAWTEXT_TAGS
    return isempty(html) ? Node[] : Node[Text(String(html), nothing)]
  end
  open, deep = get(AROUND, inside === nothing ? "body" : inside.tag, ("", 0))
  # In an <svg> or a <math>, a tag that ends with `/>` has nothing in it. The reader knows that only inside one.
  outer = foreign(inside)
  outer === nothing || ((open, deep) = ("<$outer>", 1))
  doc = document((s.doc.mode == :quirks ? "" : "<!DOCTYPE html>") * "<body>" * open * html; comments=true)
  from = doc.body
  for _ in 1:deep
    i = findfirst(c -> c isa Element && c.tag != "#comment", from.children)
    i === nothing && break
    from = from.children[i]
  end
  nodes = copy(from.children)
  empty!(from.children)
  foreach(n -> n.parent = nothing, nodes)
  foreach(n -> apart!(s, n), nodes)
  nodes
end

"Put the nodes `new` in `e`, in place of what's in it"
refill!(e::Element, new) = begin
  foreach(c -> c.parent = nothing, e.children)
  empty!(e.children)
  for n in new
    n.parent = e
    push!(e.children, n)
  end
  e
end

# --- selectors ----------------------------------------------------------------------------

"The selectors that `text` writes. A selector that can't be read is an error, which the script can catch."
selected(s::Scripts, text::AbstractString) = get!(s.selectors, text) do
  found = selectors(text)
  found === nothing && error("'$text' is not a valid selector")
  # A part of an element, like ::before, is no element
  filter(x -> x.pseudo == :none, found)
end

fits(sels, e::Element) = any(x -> matches(x, e), sels)

"The numbers of the elements under `top` that `ok` is true of, in the page's order: all of them, or only the first"
under(ok, s::Scripts, top::Element, all::Bool; self=false) = begin
  found = Int[]
  visit(e) = begin
    for c in e.children
      c isa Element || continue
      ok(c) && push!(found, number(s, c))
      (!all && !isempty(found)) && return
      visit(c)
      (!all && !isempty(found)) && return
    end
  end
  self && ok(top) && push!(found, number(s, top))
  (all || isempty(found)) && visit(top)
  found
end

"The element that the number `id` means for a search: the whole page when it's 0"
top(s::Scripts, id) = id == 0 ? (s.doc.root, true) : (element(s, id), false)

"Register `n` under an explicit `id` chosen by JavaScript"
register!(s::Scripts, id::Int, n::Node) = (s.nodes[id] = n; s.numbers[n] = id; n)

"Flush any buffered DOM mutations from JavaScript into `s.doc`"
flush!(s::Scripts) = (isopen(s) && haskey(s.hooks, "flush") && guarded(() -> s.hooks["flush"](), s); nothing)

# --- snapshot & batched mutation replay ---------------------------------------------------

const OP_CREATE_EL = Int32(1)
const OP_CREATE_TEXT = Int32(2)
const OP_CREATE_COMMENT = Int32(3)
const OP_CREATE_FRAG = Int32(4)
const OP_INSERT = Int32(5)
const OP_REMOVE = Int32(6)
const OP_SET_ATTR = Int32(7)
const OP_REMOVE_ATTR = Int32(8)
const OP_SET_DATA = Int32(9)
const OP_SET_TEXT = Int32(10)
const OP_SET_CONTENT = Int32(11)

"Serialize `nodes` and their descendants (including `<template>` fragments) into `[nums, strs]` for JS hydration"
snapshot(s::Scripts, nodes::AbstractVector{<:Node}) = begin
  nums = Int[]
  strs = String[]
  emit(n::Node, parent_id::Int) = begin
    id = number(s, n)
    k = kind(n)
    if k == 1
      e = n::Element
      cid = e.tag == "template" && haskey(s.contents, e) ? number(s, s.contents[e]) : 0
      push!(nums, id, 1, parent_id, length(e.attrs), cid)
      push!(strs, e.tag)
      ord = attr_order(e)
      if ord === nothing
        for (ak, av) in e.attrs
          push!(strs, ak, av)
        end
      else
        emitted = 0
        for ak in ord
          av = get(e.attrs, ak, nothing)
          av === nothing && continue
          push!(strs, ak, av)
          emitted += 1
        end
        if emitted < length(e.attrs)
          for (ak, av) in e.attrs
            ak in ord || push!(strs, ak, av)
          end
        end
      end
      for c in e.children
        emit(c, id)
      end
      cid != 0 && emit(s.contents[e], 0)
    elseif k == 3
      push!(nums, id, 3, parent_id)
      push!(strs, (n::Text).text)
    elseif k == 8
      push!(nums, id, 8, parent_id)
      push!(strs, attr(n::Element, "data"))
    else
      push!(nums, id, 11, parent_id)
      for c in (n::Element).children
        emit(c, id)
      end
    end
  end
  for n in nodes
    emit(n, 0)
  end
  Any[nums, strs]
end

"True when `old_s -> new_s` inline style mutation ONLY updates `transform`, `transform-origin`, `opacity`, `filter`, and/or `will-change` (eligible for compositor fast path)"
function compositor_only_style(old_s::String, new_s::String)
  old_s == new_s && return true
  old_decls = isempty(old_s) ? () : declarations(old_s)
  new_decls = isempty(new_s) ? () : declarations(new_s)
  old_other = Dict{String,Tuple{String,Bool}}()
  old_has_tr = false; old_has_op = false; old_has_to = false; old_has_flt = false
  for d in old_decls
    if d.name == "transform"
      old_has_tr = true
    elseif d.name == "opacity"
      old_has_op = true
    elseif d.name == "transform-origin"
      old_has_to = true
    elseif d.name == "filter"
      old_has_flt = true
    elseif d.name == "will-change"
      continue
    else
      old_other[d.name] = (d.value, d.important)
    end
  end
  new_other = Dict{String,Tuple{String,Bool}}()
  new_has_tr = false; new_has_op = false; new_has_to = false; new_has_flt = false
  for d in new_decls
    if d.name == "transform"
      (d.important || occursin("var(", d.value) || occursin("env(", d.value) || occursin("em", d.value)) && return false
      new_has_tr = true
    elseif d.name == "opacity"
      (d.important || occursin("var(", d.value) || occursin("env(", d.value)) && return false
      new_has_op = true
    elseif d.name == "transform-origin"
      (d.important || occursin("var(", d.value) || occursin("env(", d.value) || occursin("em", d.value)) && return false
      new_has_to = true
    elseif d.name == "filter"
      (d.important || occursin("var(", d.value) || occursin("env(", d.value) || occursin("em", d.value)) && return false
      new_has_flt = true
    elseif d.name == "will-change"
      continue
    else
      new_other[d.name] = (d.value, d.important)
    end
  end
  # If transform, opacity, filter, or transform-origin was removed, fall back to full layout so stylesheet rules take back over cleanly
  ((old_has_tr && !new_has_tr) || (old_has_op && !new_has_op) || (old_has_to && !new_has_to) || (old_has_flt && !new_has_flt)) && return false
  old_other == new_other
end

"Replay a batch of JS DOM mutations (`ops` as Int32Array, `n` words, `strs` as JS Array of strings) onto `s`"
replay!(s::Scripts, c::Context, a) = begin
  n = Int(JS.number(c, a[2]))
  n <= 0 && return nothing
  m = JS.bytes(c, a[1])
  m === nothing && return nothing
  ops = Ptr{Int32}(m[1])
  strs = a[3]
  si = Cuint(0)
  nextstr() = begin
    v = ccall((:JSObjectGetPropertyAtIndex, JS.LIB), JS.Handle, (JS.Handle, JS.Handle, Cuint, Ptr{JS.Handle}), c.ref, strs, si, C_NULL)
    si += Cuint(1)
    JS.text(c, v)
  end
  i = 1
  @inbounds while i <= n
    op = unsafe_load(ops, i); i += 1
    if op == OP_CREATE_EL
      id = Int(unsafe_load(ops, i)); i += 1
      register!(s, id, Element(nextstr()))
    elseif op == OP_CREATE_TEXT
      id = Int(unsafe_load(ops, i)); i += 1
      register!(s, id, Text(nextstr(), nothing))
    elseif op == OP_CREATE_COMMENT
      id = Int(unsafe_load(ops, i)); i += 1
      register!(s, id, Element("#comment", Dict("data" => nextstr())))
    elseif op == OP_CREATE_FRAG
      id = Int(unsafe_load(ops, i)); i += 1
      register!(s, id, Element("#fragment"))
    elseif op == OP_INSERT
      pid = Int(unsafe_load(ops, i)); cid = Int(unsafe_load(ops, i + 1)); bid = Int(unsafe_load(ops, i + 2)); i += 3
      p = element(s, pid)
      ch = node(s, cid)
      old_p = ch.parent
      was = !s.full_changed && old_p !== nothing && connected(s, ch)
      old_p isa Element && dirty_subtree!(s.doc.root, old_p)
      detach!(ch)
      ch.parent = p
      if bid == 0
        if p === s.doc.body
          prev_last = findlast(k -> k isa Element, p.children)
          push!(p.children, ch)
          dirty_self!(s.doc.root, p)
          prev_last === nothing || dirty_subtree!(s.doc.root, p.children[prev_last]::Element)
          ch isa Element && dirty_subtree!(s.doc.root, ch)
        else
          push!(p.children, ch)
          dirty_subtree!(s.doc.root, p)
        end
      else
        b = node(s, bid)
        idx = something(findfirst(k -> k === b, p.children), length(p.children) + 1)
        insert!(p.children, idx, ch)
        if p === s.doc.body
          dirty_children!(s.doc.root, p)
          ch isa Element && dirty_subtree!(s.doc.root, ch)
        else
          dirty_subtree!(s.doc.root, p)
        end
      end
      if was || s.full_changed || connected(s, p)
        s.changed = true
        s.full_changed = true
        VISUAL_DIRTY[s] = true
      end
    elseif op == OP_REMOVE
      cid = Int(unsafe_load(ops, i)); i += 1
      ch = node(s, cid)
      old_p = ch.parent
      was = old_p !== nothing && (!s.full_changed || !get(VISUAL_DIRTY, s, false)) && connected(s, ch)
      was_body_tail = old_p === s.doc.body && !isempty(old_p.children) && old_p.children[end] === ch
      detach!(ch)
      if was_body_tail
        dirty_self!(s.doc.root, old_p)
        new_last = findlast(k -> k isa Element, old_p.children)
        new_last === nothing || dirty_subtree!(s.doc.root, old_p.children[new_last]::Element)
      elseif old_p === s.doc.body
        dirty_children!(s.doc.root, old_p)
      elseif old_p isa Element
        dirty_subtree!(s.doc.root, old_p)
      end
      if was
        s.changed = true
        s.full_changed = true
        VISUAL_DIRTY[s] = true
      end
    elseif op == OP_SET_ATTR
      id = Int(unsafe_load(ops, i)); i += 1
      e = element(s, id)
      k = nextstr()
      new_val = nextstr()
      prev_val = get(e.attrs, k, nothing)
      if prev_val !== nothing && prev_val == new_val
        continue
      end
      old_val = prev_val === nothing ? "" : prev_val
      e.attrs[k] = new_val
      dirty_attr!(s.doc.root, e, k)
      if connected(s, e)
        if k == "style" && !s.full_changed && compositor_only_style(old_val, new_val)
          s.changed = true
          any(x -> x === e, s.composited) || push!(s.composited, e)
        elseif !s.full_changed && k in SVG_PAINT_ATTRS && enclosing_svg(e) !== nothing
          s.changed = true
          push!(get!(() -> Tuple{Element,String,Union{String,Nothing}}[], SVG_ATTR_DIRTY, s), (e, k, new_val))
        else
          s.changed = true
          s.full_changed = true
          (k in VISUAL_ATTRS || e.tag in VISUAL_TAGS) && (VISUAL_DIRTY[s] = true)
        end
      end
    elseif op == OP_REMOVE_ATTR
      id = Int(unsafe_load(ops, i)); i += 1
      e = element(s, id)
      ak = nextstr()
      haskey(e.attrs, ak) || continue
      delete!(e.attrs, ak)
      dirty_attr!(s.doc.root, e, ak)
      if connected(s, e)
        if !s.full_changed && ak in SVG_PAINT_ATTRS && enclosing_svg(e) !== nothing
          s.changed = true
          push!(get!(() -> Tuple{Element,String,Union{String,Nothing}}[], SVG_ATTR_DIRTY, s), (e, ak, nothing))
        else
          s.changed = true
          s.full_changed = true
          (ak in VISUAL_ATTRS || e.tag in VISUAL_TAGS) && (VISUAL_DIRTY[s] = true)
        end
      end
    elseif op == OP_SET_DATA
      id = Int(unsafe_load(ops, i)); i += 1
      nd = node(s, id)
      v = nextstr()
      if nd isa Text && nd.text == v
        continue
      end
      nd isa Text ? (nd.text = v) : (nd.attrs["data"] = v)
      nd.parent isa Element && dirty_el!(s.doc.root, nd.parent)
      if connected(s, nd)
        s.changed = true
        s.full_changed = true
        VISUAL_DIRTY[s] = true
      end
    elseif op == OP_SET_TEXT
      id = Int(unsafe_load(ops, i)); tid = Int(unsafe_load(ops, i + 1)); i += 2
      e = element(s, id)
      foreach(k -> k.parent = nothing, e.children)
      empty!(e.children)
      if tid != 0
        t = Text(nextstr(), e)
        register!(s, tid, t)
        push!(e.children, t)
      end
      dirty_subtree!(s.doc.root, e)
      if connected(s, e)
        s.changed = true
        s.full_changed = true
        VISUAL_DIRTY[s] = true
      end
    elseif op == OP_SET_CONTENT
      tid = Int(unsafe_load(ops, i)); fid = Int(unsafe_load(ops, i + 1)); i += 2
      s.contents[element(s, tid)] = element(s, fid)
    end
  end
  nothing
end

# --- what a script can ask ----------------------------------------------------------------

"The Julia functions that window.jl calls, by name. Each takes and gives numbers, strings and lists of them."
natives(s::Scripts, pictures=nothing) = begin
  Dict{String,Any}(
    "app" => APP[],
    "root" => () -> number(s, s.doc.root),
    "quirks" => () -> s.doc.mode == :quirks,
    "flush" => Raw((c, a) -> replay!(s, c, a)),

    "html" => Raw((c, a) -> sprint(inner, s, element(s, Int(JS.number(c, a[1]))))),
    "outer" => Raw((c, a) -> sprint(html, s, element(s, Int(JS.number(c, a[1]))))),
    "setHTML" => Raw((c, a) -> begin
      e = element(s, Int(JS.number(c, a[1])))
      new = parsed(s, JS.text(c, a[2]), e)
      refill!(e, new)
      dirty_subtree!(s.doc.root, e)
      if connected(s, e)
        s.changed = true
        s.full_changed = true
        VISUAL_DIRTY[s] = true
      end
      snapshot(s, new)
    end),
    "parse" => Raw((c, a) -> begin
      inside = Int(JS.number(c, a[1]))
      fragment = Element("#fragment")
      refill!(fragment, parsed(s, JS.text(c, a[2]), inside == 0 ? nothing : element(s, inside)))
      snapshot(s, Node[fragment])
    end),

    "query" => Raw((c, a) -> begin
      sels = selected(s, JS.text(c, a[2]))
      from, self = top(s, Int(JS.number(c, a[1])))
      under(e -> fits(sels, e), s, from, JS.flag(c, a[3]); self)
    end),
    "matches" => Raw((c, a) -> fits(selected(s, JS.text(c, a[2])), element(s, Int(JS.number(c, a[1]))))),
    "closest" => Raw((c, a) -> begin
      sels = selected(s, JS.text(c, a[2]))
      e = element(s, Int(JS.number(c, a[1])))
      while e !== nothing && !isfragment(e)
        fits(sels, e) && return number(s, e)
        e = e.parent
      end
      0
    end),

    "rects" => Raw((c, a) -> begin
      e = node(s, Int(JS.number(c, a[1])))
      out = Float64[]
      e isa Element && connected(s, e) && foreach(r -> append!(out, r), s.place(e))
      out
    end),
    "hit" => Raw((c, a) -> number(s, s.at(JS.number(c, a[1]), JS.number(c, a[2])))),
    "window" => () -> (w = s.window(); [w[1], w[2]]),
    "computed" => Raw((c, a) -> (e = element(s, Int(JS.number(c, a[1]))); connected(s, e) ? s.computed(e, JS.text(c, a[2])) : nothing)),
    "media" => query -> (w = s.window(); with(() -> media(query, w[1], w[2]), DARK => length(w) > 2 && w[3] === true, REDUCED_MOTION => false)),
    "scroll" => Raw((c, a) -> Float64(s.scroll())),
    "scrollTo" => Raw((c, a) -> (s.scroll(JS.number(c, a[1])); nothing)),
    "go" => address -> (go!(s, resolve(home(s), address)); nothing),
    "send" => (form, by) -> (send!(s, element(s, form), by == 0 ? nothing : element(s, by)); nothing),
    "focused" => Raw((c, a) -> (id = Int(JS.number(c, a[1])); s.focused(id == 0 ? nothing : element(s, id)); nothing)),

    "log" => (level, line) -> note!(s, Symbol(level), line),
    # A file that's on its way is false, and one that can't be had, or that a script of this page may not read, is nothing
    "load" => address -> begin
      found = loaded(s, address)
      found === :waiting ? false : found === nothing || s.allowed(resolve(home(s), address)) ? found : nothing
    end,
    "loadImage" => address -> begin
      src = strip(String(address))
      isempty(src) && return nothing
      startswith(lowercase(src), "data:") && return true
      resolved = resolve(home(s), src)
      found = s.load(resolved)
      found === :waiting ? false : found === nothing ? nothing : true
    end,
    "loadMedia" => (id, address) -> begin
      src = strip(String(address))
      isempty(src) && return nothing
      m = match(r"^(.*)#t=([0-9.]+)", src)
      clean = m === nothing ? src : String(m[1])
      resolved = startswith(lowercase(clean), "data:") ? clean : resolve(home(s), clean)
      # The layout keeps nothing for a video whose file hasn't come yet, so only a video that was read is taken from there
      v = if pictures !== nothing && get(pictures.films, resolved, nothing) !== nothing
        pictures.films[resolved]
      else
        found = if startswith(lowercase(clean), "data:")
          dm = match(r"^data:[^,]*?(;base64)?,(.*)$"is, clean)
          dm === nothing ? nothing : try
            dm[1] === nothing ? Vector{UInt8}(dm[2]) : base64decode(replace(dm[2], r"\s" => ""))
          catch; nothing end
        else
          s.load(resolved)
        end
        found === :waiting && return false
        found === nothing && return nothing
        vid = Film.video(Vector{UInt8}(found), resolved)
        pictures !== nothing && (pictures.films[resolved] = vid)
        vid
      end
      v === nothing && return nothing
      e = element(s, Int(id))
      p = Film.play(e)
      p.from = m === nothing ? 0.0 : min(something(tryparse(Float64, m[2]), 0.0), v.long)
      p.long = v.long
      Float64[v.long, v.wide, v.high]
    end,
    "mediaPlay" => id -> begin
      e = element(s, Int(id))
      Film.play!(Film.play(e), time() - s.started, haskey(e.attrs, "loop"))
      s.changed = true; s.full_changed = true; VISUAL_DIRTY[s] = true
      nothing
    end,
    "mediaPause" => id -> begin
      e = element(s, Int(id))
      Film.pause!(Film.play(e), time() - s.started, haskey(e.attrs, "loop"))
      s.changed = true; s.full_changed = true; VISUAL_DIRTY[s] = true
      nothing
    end,
    "mediaSeek" => (id, t) -> begin
      e = element(s, Int(id))
      Film.seek!(Film.play(e), time() - s.started, Float64(t), haskey(e.attrs, "loop"))
      s.changed = true; s.full_changed = true; VISUAL_DIRTY[s] = true
      nothing
    end,
    "mediaSpot" => id -> begin
      e = element(s, Int(id))
      t, going = Film.spot(Film.play(e), time() - s.started, haskey(e.attrs, "loop"))
      Float64[t, going ? 1.0 : 0.0]
    end,
    "fetch" => (address, headers, method="GET", body=nothing) -> begin
      resolved = resolve(home(s), address)
      hdrs = headers isa AbstractVector ? String[string(h) for h in headers] : String[]
      m = uppercase(String(method))
      b = body === nothing ? nothing : String(body)
      pack(found) = begin
        d = Dict{String,Any}("text" => found.text, "type" => found.type, "url" => found.url, "status" => found.status)
        if hasproperty(found, :bytes) && found.bytes isa AbstractVector{UInt8} && !isempty(found.bytes)
          bs = found.bytes
          if !isvalid(String, bs) || UInt8(0) in bs || startswith(lowercase(String(found.type)), "model/") ||
             lowercase(String(found.type)) in ("application/octet-stream", "application/wasm")
            d["b64"] = base64encode(bs)
            d["text"] = ""
          end
        end
        d
      end
      if applicable(s.load, resolved, hdrs, m, b)
        found = s.load(resolved, hdrs, m, b)
        found === :waiting && return false
        found === nothing && return nothing
        return pack(found)
      end
      if m == "GET" && b === nothing && applicable(s.load, resolved, hdrs)
        found = s.load(resolved, hdrs)
        found === :waiting && return false
        found === nothing && return nothing
        return pack(found)
      end
      (m != "GET" && m != "HEAD") && return nothing
      raw = s.load(resolved)
      raw === :waiting && return false
      (raw === nothing || !s.allowed(resolved)) && return nothing
      if raw isa AbstractVector{UInt8} && (!isvalid(String, raw) || UInt8(0) in raw)
        return Dict{String,Any}("text" => "", "b64" => base64encode(raw), "type" => "", "url" => resolved, "status" => 200)
      end
      found = raw isa AbstractVector{UInt8} ? String(copy(raw)) : String(raw)
      Dict{String,Any}("text" => found, "type" => "", "url" => resolved, "status" => 200)
    end,
    "resolve" => address -> isempty(address) ? home(s) : resolve(home(s), address),
    "join" => (base, address) -> resolve(base, address),
    "now" => Raw((c, a) -> 1000.0 * (time() - s.started)),
    "run" => id -> (run!(s, element(s, id)); nothing),
    "attachShadow" => (host_id, root_id) -> begin
      h = element(s, host_id)
      r = element(s, root_id)
      set_shadow!(h, r)
      if connected(s, h)
        s.changed = true
        s.full_changed = true
        dirty_subtree!(s.doc.root, h)
      end
      nothing
    end,
    "setShadowAdopted" => (root_id, css_text) -> begin
      r = element(s, root_id)
      set_shadow_adopted!(r, String(css_text))
      h = shadow_host(r)
      if h !== nothing && connected(s, h)
        s.changed = true
        s.full_changed = true
        dirty_subtree!(s.doc.root, h)
      end
      nothing
    end,
    "hasParent" => () -> get(HAS_PARENT, s, false),
    "postParent" => (data_json, target_origin) -> begin
      cb = get(ON_POST_PARENT, s, nothing)
      cb === nothing || cb(String(data_json), String(target_origin))
      nothing
    end,
    "postFrame" => (frame_id, data_json, target_origin) -> begin
      cb = get(ON_POST_FRAME, s, nothing)
      cb === nothing || cb(element(s, frame_id), String(data_json), String(target_origin))
      nothing
    end,
    "random" => n -> Int.(rand(RandomDevice(), UInt8, Int(n))),
  )
end

"The text of the file at `address`, which is from the page's address, or nothing. It's `:waiting` for a file that's on its way."
loaded(s::Scripts, address::AbstractString) = begin
  if startswith(lowercase(address), "data:")
    m = match(r"^data:[^,]*?(;base64)?,(.*)$"is, address)
    m === nothing && return nothing
    return try
      if m[1] !== nothing
        String(base64decode(replace(m[2], r"\s" => "")))
      else
        # Percent-decode UTF-8 bytes
        raw = m[2]
        bytes = UInt8[]
        i = 1
        n = ncodeunits(raw)
        while i <= n
          if codeunit(raw, i) == UInt8('%') && i + 2 <= n
            b = tryparse(UInt8, raw[i+1:i+2], base=16)
            if b !== nothing
              push!(bytes, b)
              i += 3
              continue
            end
          end
          push!(bytes, codeunit(raw, i))
          i += 1
        end
        String(bytes)
      end
    catch
      nothing
    end
  end
  found = s.load(resolve(home(s), address))
  found === nothing || found === :waiting ? found : found isa AbstractString ? String(found) : String(copy(found))
end

"Go to the page at `address`, as a link does. With nowhere to go, the page stays and the log says so."
go!(s::Scripts, address::AbstractString) =
  s.go === nothing ? note!(s, :warn, "The page asked to go to $address, which does nothing here") : (s.go(String(address)); nothing)

"""
Send the form `form`, as the button `by` does, or the Return key with nothing.
A form that sends with "get" is an address, and the page goes there. Nothing
can be sent any other way, so a form that sends with "post" goes nowhere.
"""
send!(s::Scripts, form::Element, by=nothing) = begin
  method, address = sent(form, by; base=home(s))
  method == "get" ? go!(s, address) : note!(s, :warn, "The page asked to send a form to $address, which this engine can't do")
end

# --- running the page's scripts -----------------------------------------------------------

# What a <script> says its type is, when it's JavaScript that runs here
const SCRIPT = ("", "text/javascript", "application/javascript", "text/ecmascript", "application/ecmascript", "application/x-javascript", "text/jscript",
                "text/javascript1.5", "text/livescript")

"Run the script of the <script> element `e`, once"
run!(s::Scripts, e::Element) = begin
  haskey(s.ran, e) && return
  s.ran[e] = true
  type = lowercase(strip(attr(e, "type")))
  type == "module" && return run_module!(s, e)
  type == "importmap" && return (mapped!(s, text(e)); nothing)
  type in SCRIPT || return   # data that the page keeps in a <script>, like JSON or a template
  haskey(e.attrs, "nomodule") && return   # it's for a browser that runs no modules
  src = strip(attr(e, "src"))
  code = isempty(src) ? text(e) : loaded(s, src)
  if code === :waiting
    # Its file is on its way. `step!` runs it when the file has come.
    delete!(s.ran, e)
    any(p -> p === e, s.pending) || push!(s.pending, e)
    return
  end
  id = number(s, e)
  if code === nothing
    note!(s, :error, "The script $src could not be loaded")
    guarded(() -> s.hooks["fire"](id, "error"), s)
    return
  end
  guarded(() -> s.hooks["script"](id), s)
  guarded(() -> JS.evaluate(s.js, code; name=isempty(src) ? "" : resolve(home(s), src)), s)
  flush!(s)
  guarded(() -> s.hooks["script"](0), s)
  isempty(src) || guarded(() -> s.hooks["fire"](id, "load"), s)
  nothing
end

"Run each <script> of the page, in the page's order, then tell the scripts that the page is read"
start!(s::Scripts) = begin
  found = Element[]
  visit(e) = for c in e.children
    c isa Element || continue
    c.tag == "script" ? push!(found, c) : visit(c)
  end
  visit(s.doc.root)
  # A script that an earlier script took out of the page doesn't run. Modules run after the rest.
  foreach(e -> connected(s, e) && !ismodule(e) && run!(s, e), found)
  foreach(e -> connected(s, e) && ismodule(e) && run!(s, e), found)
  # The page is ready once its modules have run
  any(ismodule, s.pending) ? (s.unready = true) : guarded(() -> s.hooks["ready"](), s)
  s
end

"""
Run the timers of the page that are due, and the scripts that wait for the
next frame. Gives how many seconds until the next timer is due, 0 when a
script waits for the next frame, or nothing when nothing waits.
"""
step!(s::Scripts) = begin
  # The scripts whose file was on its way run once it has come, in the order that the page asked for them
  if !isempty(s.pending)
    waited = copy(s.pending)
    empty!(s.pending)
    foreach(e -> connected(s, e) && run!(s, e), waited)
  end
  if s.unready && !any(ismodule, s.pending)
    s.unready = false
    guarded(() -> s.hooks["ready"](), s)
    flush!(s)
  end
  wait = guarded(() -> s.hooks["tick"](1000 * (time() - s.started)), s, -1.0)
  flush!(s)
  length(s.nodes) > 2 * s.kept + 2000 && sweep!(s)
  isempty(s.pending) || (wait = wait < 0 ? PATIENCE : min(wait, PATIENCE))
  wait < 0 ? nothing : wait / 1000
end

"How many seconds until the next timer of the page is due, 0 when a script waits for the next frame, or nothing when nothing waits"
waiting(s::Scripts) = begin
  wait = guarded(() -> s.hooks["waiting"](), s, -1.0)
  isempty(s.pending) || (wait = wait < 0 ? PATIENCE : min(wait, PATIENCE))
  wait < 0 ? nothing : wait / 1000
end

"""
Tell the page's scripts of a click on `e`, at the point `(x, y)` of the page.
False when a script said that the click should do no more, as for a link that
the script follows itself.
"""
click!(s::Scripts, e::Union{Element,Nothing}, x=0.0, y=0.0) = (r = guarded(() -> s.hooks["click"](number(s, e), x, y), s, true)::Bool; flush!(s); r)

"""
Give the keyboard to the element `e`, or take it from the element that has
it, with nothing. The page's scripts hear `focus` and `blur`.
"""
focus!(s::Scripts, e::Union{Element,Nothing}) = (r = guarded(() -> s.hooks["focus"](number(s, e)), s); flush!(s); r)

"Put the text `value` in the field `e`, as typing does. The page's scripts hear `input`."
input!(s::Scripts, e::Element, value::AbstractString) = (r = guarded(() -> s.hooks["input"](number(s, e), String(value)), s); flush!(s); r)

"""
Send the form `form`, as the button `by` does, or the Return key with nothing.
The page's scripts hear `submit` first, and the form goes nowhere when one of
them says to do no more.
"""
submit!(s::Scripts, form::Element, by::Union{Element,Nothing}=nothing) = (r = guarded(() -> s.hooks["submit"](number(s, form), number(s, by)), s); flush!(s); r)

"Tell the page's scripts of an event of the kind `type` on `e`, or on the window with nothing. `init` is what the event says, like `Dict(\"key\" => \"a\")`."
fire!(s::Scripts, e::Union{Element,Nothing}, type::AbstractString, init=Dict{String,Any}("bubbles" => true, "cancelable" => true)) =
  (r = guarded(() -> s.hooks["fire"](number(s, e), type, init), s, true)::Bool; flush!(s); r)

"Tell the page's scripts that the pointer moved from `old` to `next` (`pointerout`/`mouseout`/`pointerleave`/`mouseleave`/`pointerover`/`mouseover`/`pointerenter`/`mouseenter`)"
crossing!(s::Scripts, old::Union{Element,Nothing}, next::Union{Element,Nothing}, init=Dict{String,Any}("bubbles" => true, "cancelable" => true)) =
  (guarded(() -> s.hooks["crossing"](number(s, old), number(s, next), init), s); flush!(s); nothing)

"""
True while a script of the page has the mouse to itself, since it asked with
`requestPointerLock`. Each event of the mouse goes to the element that asked
then, and the page hears of no element that the mouse is over.
"""
locked(s::Scripts) = haskey(s.hooks, "locked") && guarded(() -> s.hooks["locked"](), s, 0) != 0

"Take the mouse back from the script that has it to itself, as Esc does. The page hears `pointerlockchange`."
unlock!(s::Scripts) = (haskey(s.hooks, "unlock") && (guarded(() -> s.hooks["unlock"](), s); flush!(s)); nothing)

"Select the option `option` in the `<select>` `list`, keeping the JS DOM mirror in sync"
select!(s::Scripts, list::Element, option::Element) = (guarded(() -> s.hooks["select"](number(s, list), number(s, option)), s); flush!(s); nothing)

"Deliver an asynchronous `MessageEvent` (`postMessage`) from a parent or child frame"
deliver_message!(s::Scripts, data_json::AbstractString, origin::AbstractString, source::Union{Element,Nothing}=nothing) = begin
  isopen(s) || return nothing
  guarded(() -> s.hooks["deliverMessage"](String(data_json), String(origin), source === nothing ? 0 : number(s, source)), s)
  flush!(s)
  nothing
end

"Run `code` in the page, and give the value of its last statement. What the script throws is thrown here, as a `ScriptError`."
evaluate(s::Scripts, code::AbstractString; kw...) = begin
  try
    JS.evaluate(s.js, code; kw...)
  finally
    flush!(s)
  end
end

# --- modules ------------------------------------------------------------------------------

ismodule(e::Element) = lowercase(strip(attr(e, "type"))) == "module"

"Add what the import map `json` says to the page's map. A map that can't be read is left out, and the log says so."
mapped!(s::Scripts, json::AbstractString) = begin
  m = s.modules
  got = guarded(s) do
    JS.evaluate(s.js, "(m => [Object.entries(m.imports || {}), Object.entries(m.scopes || {}).map(([k, v]) => [k, Object.entries(v)])])(\n" * json * "\n)"; name="importmap")
  end
  got isa AbstractVector || return
  whole(k) = occursin(r"^(\.{0,2}/|[a-zA-Z][a-zA-Z0-9+.-]*:)", k) ? resolve(home(s), k) : String(k)
  entries(list) = [whole(String(k)) => resolve(home(s), String(v)) for (k, v) in list if v isa AbstractString]
  append!(m.imports, entries(got[1]))
  append!(m.scopes, [resolve(home(s), String(k)) => entries(v) for (k, v) in got[2]])
  # The longest start of an address is tried first
  sort!(m.scopes, by=p -> -length(p.first))
end

"What `map` says that `name` is: its address, the address that the longest start of it is at with the rest added, or nothing"
mapped(map::Vector{Pair{String,String}}, name::AbstractString) = begin
  best = nothing
  for (k, v) in map
    k == name && return v
    endswith(k, '/') && startswith(name, k) && (best === nothing || length(k) > length(best[1])) && (best = (k, v))
  end
  best === nothing ? nothing : best[2] * name[ncodeunits(best[1])+1:end]
end

"""
The address of the module that a module at the address `from` names `name`:
with the import map, or from `from` for a name like `./a.js`. Nothing for a
name that the import map doesn't know, like `three` with no map.
"""
module_address(s::Scripts, name::AbstractString, from::AbstractString) = begin
  name = String(strip(name))
  url = occursin(r"^\.{0,2}/", name) ? resolve(from, name) : occursin(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", name) ? name : nothing
  key = something(url, name)
  for (scope, map) in s.modules.scopes
    startswith(from, scope) || continue
    found = mapped(map, key)
    found === nothing || return found
  end
  found = mapped(s.modules.imports, key)
  found === nothing ? url : found
end

"""
Get the module at `address` and each module that it imports, and give the
page the function of each. `code` is the module's code, for one that's
written in the page, and `from` the address that it imports from. Gives true
once all are there, :waiting while a file is on its way, or the words of the
error that stopped one.
"""
gather!(s::Scripts, address::AbstractString; code=nothing, from=address) = begin
  m = s.modules
  queue, seen, waiting = String[address], Set{String}(), false
  while !isempty(queue)
    a = popfirst!(queue)
    (a in seen || a in m.defined) && continue
    push!(seen, a)
    if !haskey(m.made, a)
      text = a == address && code !== nothing ? code : loaded(s, a)
      text === :waiting && (waiting = true; continue)
      text === nothing && return (m.made[a] = "The module $a could not be loaded")
      here = a == address ? from : a
      c = script_of(text)
      imports = String[]
      for name in c.imports
        found = module_address(s, name, here)
        found === nothing && return (m.made[a] = "The module $a imports \"$name\", which the page's import map doesn't name")
        push!(imports, found)
      end
      m.made[a] = (c, imports, here)
    end
    made = m.made[a]
    made isa AbstractString && return made
    append!(queue, made[2])
  end
  waiting && return :waiting
  # The page gets the function of each module that's new. One with an `await` outside a function is an async function.
  for a in seen
    a in m.defined && continue
    c, imports, here = m.made[a]
    try
      JS.evaluate(s.js, wrapped(c, a, here, imports); name=here)
    catch e
      e isa ScriptError || rethrow()
      try
        JS.evaluate(s.js, wrapped(c, a, here, imports; async=true); name=here)
      catch
        return (m.made[a] = sprint(showerror, e))
      end
    end
    push!(m.defined, a)
  end
  true
end

"Run the module of the <script type=\"module\"> element `e`, once it and the modules that it imports are there"
run_module!(s::Scripts, e::Element) = begin
  src = strip(attr(e, "src"))
  address = if isempty(src)
    # A module that's written in the page is named by its place among them, and imports from the page's address
    get!(() -> home(s) * "#module" * string(length(s.modules.named) + 1), s.modules.named, e)
  else
    resolve(home(s), src)
  end
  got = isempty(src) ? gather!(s, address; code=text(e), from=home(s)) : gather!(s, address)
  # Modules run in the page's order, so one waits for those before it. Its files are asked for meanwhile.
  if got === :waiting || any(p -> p !== e && ismodule(p) && !haskey(s.ran, p), s.pending)
    delete!(s.ran, e)
    any(p -> p === e, s.pending) || push!(s.pending, e)
    return
  end
  id = number(s, e)
  if got !== true
    note!(s, :error, got)
    guarded(() -> s.hooks["fire"](id, "error"), s)
    return
  end
  longer = s.modules.limit !== nothing && s.modules.limit < MODULE_LIMIT
  longer && JS.limit!(s.js, MODULE_LIMIT)
  try
    guarded(() -> JS.evaluate(s.js, "globalThis[Symbol.for('ladder.modules')].run(" * repr(address) * ")"; name=address), s)
    flush!(s)
  finally
    longer && JS.limit!(s.js, s.modules.limit)
  end
  isempty(src) || guarded(() -> s.hooks["fire"](id, "load"), s)
  nothing
end

"Forget the number of each node that no script holds any more, so that Julia can free the nodes that left the page"
sweep!(s::Scripts) = begin
  flush!(s)
  JS.collect!(s.js)
  alive = guarded(() -> s.hooks["alive"](), s)
  alive === nothing && return
  keep = Set{Int}(Int(id) for id in alive)
  for (id, n) in s.nodes
    id in keep && continue
    delete!(s.nodes, id)
    delete!(s.numbers, n)
  end
  # Also drop dead <script> and <template> element keys so detached DOM subtrees can be GC'd
  filter!(kv -> haskey(s.numbers, kv.first), s.ran)
  filter!(kv -> haskey(s.numbers, kv.first), s.contents)
  s.kept = length(s.nodes)
  nothing
end

export Scripts, ScriptError, start!, step!, waiting, click!, fire!, crossing!, focus!, input!, submit!, select!, locked, unlock!, sweep!, evaluate
