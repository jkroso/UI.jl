# A page whose scripts run.
#
#     l = live(html; wide=700, load, base)    # read the page and run its scripts
#     p = page!(l)              # the page, laid out as it is now. It's laid out again only after a script changed it.
#     draw(canvas, p)           # as any page of main.jl
#     step!(l)                  # run the timers that are due. Gives how many seconds until the next, or nothing.
#     click!(l, x, y)           # a click at a point of the page. False when a script said to do no more with it.
#     move!(l, x, y; dx, dy)    # the mouse is at a point of the page now, after it moved by (dx, dy)
#     press!(l, x, y), release!(l, x, y)   # the mouse button goes down there, and comes up
#     wheel!(l, x, y, dx, dy)   # the wheel scrolls there. False when a script said not to scroll the page.
#     locked(l), unlock!(l)     # a script has the mouse to itself (requestPointerLock), and Esc takes it back
#     scroll!(l, 400)           # the top of the window is 400 px down the page
#     focus!(l, element)        # give an element the keyboard. `l.focused` is the element that has it.
#     input!(l, element, "text")           # type into a field
#     key!(l, "keydown", "Enter")          # a key goes down, or comes up with "keyup"
#     key!(l, "keydown", "w"; code="KeyW", repeat=true)   # where the key is, and whether it goes down again as it's held
#     submit!(l, form)          # send a form
#     refresh!(l)               # a file that the page waited for has come: lay the page out again with it
#     resize!(l, 500)           # the page is 500 px wide now
#     l.scripts.log             # what the scripts printed, and the errors that they threw
#     evaluate(l, "document.title")
#     close(l)
#
# `live` takes what `page` takes, and `limit`: how many seconds a script may
# run before it's stopped. `say(level, text)` is called with each line that a
# script prints. `go(address)` is called when the page asks to go to another
# page: a script set `location.href`, or a form was sent. `allowed(address)`
# says whether a script may read the file at an address: see script.jl.
#
# With `high`, the page is seen through a window that high, and it scrolls:
# `l.scroll` is how far down the page the top of the window is, in px before
# the zoom. A point that `click!` and the others take is a point of the page,
# as `link(p, x, y)` takes it, wherever the page is scrolled to.
#
# The scripts run in script.jl. This file lays the page out for them: a script
# that asks where an element is (`getBoundingClientRect`, `offsetWidth`) gets
# the answer from a layout of the page as it is at that moment.
#
# An animation of the page's CSS runs too, and a style that a script changes
# takes the time that its `transition` says. While something moves, `page!`
# lays the page out again each time, as it is at that moment, and `moving(p)`
# is true of the page that it gives. `step!` tells the scripts what has ended
# (`animationend`, `transitionend`).
#
# All of a page is laid out again after any change. A script that changes the
# page and then asks for a size, again and again in one loop, makes that many
# layouts.
#
# Use a live page from the main task only: see jsc.jl.

@use "./dom" Element Document document attr walk
@use "./css" HOVERED ACTIVED FOCUSED FOCUSED_VISIBLE REDUCED_MOTION declarations
using Base.ScopedValues: ScopedValue, with
@use "./box" Box
@use "./style" => StyleMod
@use "./style" alpha Clock events! px isauto NO_Z
@use "./paint" => Paint
@use "./svg" => SvgMod
@use "./script" => JS
@use "./script" Scripts ScriptError
@use "./main" Page Pictures page moving due retry! forget_page! release
@use "./embed" => Embed
@use "./files" => FilesMod
@use "./url" resolve

"A page whose scripts run"
mutable struct Live
  doc::Document
  scripts::Scripts
  options::NamedTuple        # what `page` takes
  pictures::Pictures
  page::Union{Page,Nothing}  # the page as it was last laid out
  places::IdDict{Element,Vector{Tuple{Float64,Float64,Float64,Float64,Bool}}}   # where the box of each element is in that page, in px before the zoom, and whether it's fixed in the window
  boxes::IdDict{Element,Box}                          # and the first box of each element
  scroll::Float64                                     # how far down the page the top of the window is, in px before the zoom
  focused::Union{Element,Nothing}                     # the element that has the keyboard
  focus_visible::Bool                                 # true when focus came from keyboard/non-pointer interaction (:focus-visible)
  over::Union{Element,Nothing}                        # the element that the mouse is over
  pressed::Union{Element,Nothing}                     # the element that the mouse button is pressed on (:active)
  dirty::Bool                                         # hover/active/focus changed since the last layout
  places_stale::Bool                                  # composited transform moved a box; relayout before getBoundingClientRect/hit-test
  rest::Float64                                       # until when a page that moves isn't laid out again only because time passed
end

# With scripts, what's for a reader with none isn't part of the page
const WITH_SCRIPTS = "\nnoscript { display: none !important }\n"

"""
Read the page that `html` writes and run its scripts. Takes what `page`
takes. `limit` is how many seconds a script may run before it's stopped, and
`say(level, text)` is called with each line that a script prints.
"""
live(html::AbstractString; wide=700, zoom=1.0, load=src -> nothing, pictures=Pictures(load), css="", fit=false, widest=2000, high=nothing, base="",
     limit=10, say=(level, text) -> nothing, go=nothing, allowed=address -> true, dark=false, has_parent::Bool=false, on_post_parent=nothing) = begin
  doc = document(html; comments=true)
  StyleMod.track!(doc.root)
  options = (; wide, zoom, load, css=css * WITH_SCRIPTS, fit, widest, high, base, clock=Clock(), dark)
  l = Live(doc, Scripts(doc; load, pictures, base, say, limit, go, allowed, has_parent), options, pictures, nothing, IdDict{Element,Vector{Tuple{Float64,Float64,Float64,Float64,Bool}}}(), IdDict{Element,Box}(),
           0.0, nothing, true, nothing, nothing, false, false, 0.0)
  s = l.scripts
  s.scroll = (y...) -> isempty(y) ? l.scroll : scroll!(l, y[1])
  s.focused = e -> (l.focused === e || (l.focused = e; l.dirty = true); nothing)
  s.place = e -> begin
    p = page!(l; need_places=true, place_target=e, tick=false)
    fill_places!(l)
    vh = l.options.high === nothing ? NaN : Float64(l.options.high / l.options.zoom)
    sdy = Paint.sticky_shift(p.list, e, l.scroll, vh)
    [(q[1], q[5] ? q[2] + l.scroll : q[2] + sdy, q[3], q[4]) for q in get(l.places, e, Tuple{Float64,Float64,Float64,Float64,Bool}[])]
  end
  s.at = (x, y) -> at(l, x, y)
  s.computed = (e, name) -> computed(l, e, name)
  s.window = () -> (Float64(l.options.wide / l.options.zoom), Float64(something(l.options.high, 800) / l.options.zoom), l.options.dark)
  on_post_parent === nothing || (JS.ON_POST_PARENT[s] = on_post_parent)
  wl = WeakRef(l)
  JS.ON_POST_FRAME[s] = (frame_el, data_json, target_origin) -> begin
    lv = wl.value
    lv isa Live || return nothing
    q = get!(() -> Tuple{Element,String,String}[], FRAME_TO_CHILD, lv)
    push!(q, (frame_el, data_json, target_origin))
    nothing
  end
  JS.start!(s)
  l
end

# --- live <iframe> subframes --------------------------------------------------------------

const FRAME_DEPTH = ScopedValue(0)
const MAX_FRAME_DEPTH = 2

mutable struct FrameEntry
  src::String
  live::Live
  last_list::Any
end

const LIVE_FRAMES = WeakKeyDict{Live,IdDict{Element,FrameEntry}}()
const FRAME_TO_PARENT = WeakKeyDict{Live,Vector{Tuple{Element,String,String}}}()  # (iframe_el, data_json, origin)
const FRAME_TO_CHILD = WeakKeyDict{Live,Vector{Tuple{Element,String,String}}}()   # (iframe_el, data_json, target_origin)
const NO_IFRAMES = WeakKeyDict{Live,Bool}()                                       # true when last DOM walk found zero <iframe> elements

function frame_origin(url::AbstractString)
  m = match(r"^https?://[^/?#]+"i, url)
  m === nothing ? "null" : lowercase(m.match)
end

function frame_size(l::Live, el::Element)
  fill_boxes!(l)
  b = get(l.boxes, el, nothing)
  if b !== nothing
    iw = b.width - b.border[2] - b.border[4] - b.padding[2] - b.padding[4]
    ih = b.height - b.border[1] - b.border[3] - b.padding[1] - b.padding[3]
    iw > 1 && ih > 1 && return (round(Int, iw), round(Int, ih))
  end
  w = something(tryparse(Float64, strip(attr(el, "width"))), 300.0)
  h = something(tryparse(Float64, strip(attr(el, "height"))), 150.0)
  (max(1, round(Int, w)), max(1, round(Int, h)))
end

function deliver_frame_messages!(l::Live)
  delivered = false
  pq = get(FRAME_TO_PARENT, l, nothing)
  if pq !== nothing && !isempty(pq)
    msgs = copy(pq); empty!(pq)
    for (el, data_json, orig) in msgs
      isopen(l) || break
      JS.deliver_message!(l.scripts, data_json, orig, el)
      delivered = true
    end
  end
  cq = get(FRAME_TO_CHILD, l, nothing)
  if cq !== nothing && !isempty(cq)
    frames = get(LIVE_FRAMES, l, nothing)
    remaining = Tuple{Element,String,String}[]
    p_orig = frame_origin(JS.home(l.scripts))
    msgs = copy(cq); empty!(cq)
    for item in msgs
      el, data_json, _ = item
      fe = frames === nothing ? nothing : get(frames, el, nothing)
      if fe !== nothing && isopen(fe.live)
        JS.deliver_message!(fe.live.scripts, data_json, p_orig, nothing)
        delivered = true
      else
        # Keep queued until child frame finishes loading
        length(remaining) < 64 && push!(remaining, item)
      end
    end
    isempty(remaining) || append!(cq, remaining)
  end
  delivered
end

function sync_frames!(l::Live)
  (FRAME_DEPTH[] >= MAX_FRAME_DEPTH || !isopen(l)) && return false
  # Fast path: skip full DOM walk when no <iframe> existed and no script mutated the DOM since
  if !l.scripts.changed && !l.scripts.full_changed && get(NO_IFRAMES, l, false)
    return false
  end
  # Collect connected <iframe> elements
  seen_els = Element[]
  walk(l.doc.root) do e
    e.tag == "iframe" && push!(seen_els, e)
  end
  frames = get(LIVE_FRAMES, l, nothing)
  changed = false
  if frames !== nothing
    for el in collect(keys(frames))
      if !(el in seen_els)
        fe = pop!(frames, el)
        delete!(Paint.FRAME_LISTS, el)
        close(fe.live)
        changed = true
      end
    end
  end
  if isempty(seen_els)
    NO_IFRAMES[l] = true
    return changed
  end
  delete!(NO_IFRAMES, l)
  base_url = JS.home(l.scripts)
  parent_files = FilesMod.files_of(l.options.load)
  for el in seen_els
    raw_src = strip(attr(el, "src"))
    srcdoc = attr(el, "srcdoc")
    is_srcdoc = isempty(raw_src) && !isempty(srcdoc)
    if !is_srcdoc
      (isempty(raw_src) || startswith(lowercase(raw_src), "about:") || startswith(lowercase(raw_src), "javascript:")) && continue
      Embed.video(raw_src) !== nothing && continue
    end
    resolved = is_srcdoc ? base_url : resolve(base_url, raw_src)
    key_src = is_srcdoc ? "srcdoc:" * string(hash(srcdoc), base=16) : resolved
    frames = get!(() -> IdDict{Element,FrameEntry}(), LIVE_FRAMES, l)
    fe = get(frames, el, nothing)
    w, h = frame_size(l, el)
    if fe !== nothing && fe.src == key_src
      if w != fe.live.options.wide || h != fe.live.options.high
        resize!(fe.live, w; high=h)
        cp = page!(fe.live)
        if cp.list !== fe.last_list
          fe.last_list = cp.list
          Paint.FRAME_LISTS[el] = cp.list
          changed = true
        end
      end
      continue
    end
    # Fetch HTML if needed
    html_str = if is_srcdoc
      srcdoc
    else
      raw = l.options.load(resolved)
      (raw === :waiting || raw === nothing) && continue
      raw isa AbstractString ? String(raw) : FilesMod.text(Vector{UInt8}(raw))
    end
    # Replace old frame if src changed
    if fe !== nothing
      delete!(Paint.FRAME_LISTS, el)
      close(fe.live)
      delete!(frames, el)
    end
    child_load = parent_files !== nothing ? FilesMod.loader(parent_files, resolved) : l.options.load
    child_allowed = parent_files !== nothing ? (a -> FilesMod.readable(parent_files, a, resolved)) : l.scripts.allowed
    c_orig = frame_origin(resolved)
    wl_up = WeakRef(l)
    post_up = (data_json, target_origin) -> begin
      lv = wl_up.value
      lv isa Live || return nothing
      q = get!(() -> Tuple{Element,String,String}[], FRAME_TO_PARENT, lv)
      push!(q, (el, data_json, c_orig))
      nothing
    end
    child = with(FRAME_DEPTH => FRAME_DEPTH[] + 1) do
      live(html_str; wide=w, high=h, load=child_load, base=resolved, allowed=child_allowed, dark=l.options.dark, has_parent=true, on_post_parent=post_up)
    end
    cp = with(FRAME_DEPTH => FRAME_DEPTH[] + 1) do
      page!(child)
    end
    frames[el] = FrameEntry(key_src, child, cp.list)
    Paint.FRAME_LISTS[el] = cp.list
    JS.fire!(l.scripts, el, "load", Dict{String,Any}("bubbles" => false, "cancelable" => false))
    changed = true
  end
  changed
end

Base.close(l::Live) = begin
  frames = pop!(LIVE_FRAMES, l, nothing)
  if frames !== nothing
    for (el, fe) in frames
      delete!(Paint.FRAME_LISTS, el)
      close(fe.live)
    end
  end
  delete!(FRAME_TO_PARENT, l)
  delete!(FRAME_TO_CHILD, l)
  delete!(NO_IFRAMES, l)
  delete!(STYLE_SNAP, l)
  delete!(STALE_EL, l)
  StyleMod.untrack!(l.doc.root)
  StyleMod.forget_clock!(l.options.clock)
  forget_page!(l.options.clock)
  release(l.pictures)
  empty!(l.places)
  empty!(l.boxes)
  l.page = nothing
  l.focused = l.over = l.pressed = nothing
  close(l.scripts)
end
Base.isopen(l::Live) = isopen(l.scripts)

function collect_subtree!(out::Base.IdSet{Element}, e::Element)
  push!(out, e)
  for c in e.children
    c isa Element && collect_subtree!(out, c)
  end
  nothing
end

function shift_places!(l::Live, p::Page, root_el::Element, dx::Float64, dy::Float64)
  sub = Base.IdSet{Element}()
  collect_subtree!(sub, root_el)
  places = p.list.places
  @inbounds for i in eachindex(places)
    q = places[i]
    if q.element in sub
      places[i] = (element=q.element, left=q.left + dx, top=q.top + dy, wide=q.wide, tall=q.tall, fixed=q.fixed)
    end
  end
  if !isempty(l.places)
    for el in sub
      qs = get(l.places, el, nothing)
      qs === nothing && continue
      @inbounds for i in eachindex(qs)
        q = qs[i]
        qs[i] = (q[1] + dx, q[2] + dy, q[3], q[4], q[5])
      end
    end
  end
  if !isempty(p.list.fields)
    for el in sub
      fw = get(p.list.fields, el, nothing)
      fw === nothing && continue
      p.list.fields[el] = [(before=w.before, top=w.top + dy, tall=w.tall, edges=w.edges .+ dx, letters=w.letters, from=w.from, seen=w.seen) for w in fw]
    end
  end
  nothing
end

"Fast path: update `Move` and `Layer` paint items in-place when only inline `transform`/`opacity` changed"
function try_composite!(l::Live)
  p = l.page
  p === nothing && return false
  comp = p.list.composited
  z = l.options.zoom
  ctx = StyleMod.Context(Float64(l.options.wide / z), 16.0, l.doc.mode == :quirks, Float64(something(l.options.high, 800) / z))
  for e in l.scripts.composited
    entry = get(comp, e, nothing)
    entry === nothing && return false
    mv, lay, b, x, y = entry
    tr_val = nothing
    op_val = nothing
    to_val = nothing
    flt_val = nothing
    for d in declarations(attr(e, "style"))
      if d.name == "transform"
        tr_val = d.value
      elseif d.name == "opacity"
        op_val = d.value
      elseif d.name == "transform-origin"
        to_val = d.value
      elseif d.name == "filter"
        flt_val = d.value
      end
    end
    if to_val !== nothing
      StyleMod.set!(b.style, "transform-origin", to_val, ctx, StyleMod.DEFAULT)
    end
    if tr_val !== nothing
      if mv === nothing
        # If there was no Move item and the new transform is still `none`, it's a no-op
        if strip(lowercase(tr_val)) == "none" && isempty(b.style.transform)
          # no-op
        else
          return false
        end
      else
        old_m = mv.m
        StyleMod.set!(b.style, "transform", tr_val, ctx, StyleMod.DEFAULT)
        new_m = Paint.matrix(b.style, x, y, b.width, b.height)
        mv.m = new_m
        if old_m[1] == 1.0 && old_m[2] == 0.0 && old_m[3] == 0.0 && old_m[4] == 1.0 &&
           new_m[1] == 1.0 && new_m[2] == 0.0 && new_m[3] == 0.0 && new_m[4] == 1.0
          dx = new_m[5] - old_m[5]
          dy = new_m[6] - old_m[6]
          (dx != 0.0 || dy != 0.0) && shift_places!(l, p, e, dx, dy)
        else
          mark_place_stale!(l, e)
        end
      end
    elseif to_val !== nothing && mv !== nothing
      old_m = mv.m
      new_m = Paint.matrix(b.style, x, y, b.width, b.height)
      mv.m = new_m
      if old_m[1] == 1.0 && old_m[2] == 0.0 && old_m[3] == 0.0 && old_m[4] == 1.0 &&
         new_m[1] == 1.0 && new_m[2] == 0.0 && new_m[3] == 0.0 && new_m[4] == 1.0
        dx = new_m[5] - old_m[5]
        dy = new_m[6] - old_m[6]
        (dx != 0.0 || dy != 0.0) && shift_places!(l, p, e, dx, dy)
      else
        mark_place_stale!(l, e)
      end
    end
    if op_val !== nothing
      op = tryparse(Float64, strip(op_val))
      op === nothing && return false
      op = clamp(op, 0.0, 1.0)
      if lay === nothing
        (op == 1.0 && b.style.opacity == 1.0) || return false
      else
        b.style.opacity = op
        lay.opacity = op
      end
    end
    if flt_val !== nothing
      if lay === nothing
        (strip(lowercase(flt_val)) == "none" && isempty(b.style.filter)) || return false
      else
        StyleMod.set!(b.style, "filter", flt_val, ctx, StyleMod.DEFAULT)
        lay.effects = b.style.filter
      end
    end
  end
  svg_dirty = get(JS.SVG_ATTR_DIRTY, l.scripts, nothing)
  if svg_dirty !== nothing && !isempty(svg_dirty)
    svg_look = get(Paint.SVG_LOOK, p.list, nothing)
    svg_look === nothing && return false
    for (el, k, val) in svg_dirty
      st = get(svg_look, el, nothing)
      st === nothing && return false
      SvgMod.bump_svg!(el)
      if val === nothing
        if haskey(st.vars, k)
          st.vars = copy(st.vars)
          delete!(st.vars, k)
        end
      else
        if get(st.vars, k, nothing) != val
          st.vars = copy(st.vars)
          st.vars[k] = val
        end
        if k == "opacity"
          op = tryparse(Float64, strip(val))
          op === nothing && return false
          st.opacity = clamp(op, 0.0, 1.0)
        end
      end
    end
  end
  true
end

"Fast path: advance active CSS `opacity`/`transform`/`filter` transitions and `@keyframes` animations in-place on `Move`/`Layer` handles at 60 FPS"
function try_composite_transitions!(l::Live, now::Float64)
  p = l.page
  (p === nothing || p.at === nothing || !isempty(p.held)) && return false
  k = l.options.clock
  act_shown = StyleMod.active_shown(k)
  isempty(act_shown) && return false
  comp = p.list.composited
  anims = get(StyleMod.ACTIVE_ANIMS, k, nothing)
  active_comp = 0
  # Validate that every active transition and @keyframes animation can be composited cleanly
  for (who, sh) in act_shown
    if sh.busy
      anims === nothing && return false
      ca = get(anims, who, nothing)
      ca isa StyleMod.CompositedAnim || return false
      for (m, _, began) in ca.motions
        stops = began + m.delay + m.long * m.count
        (!m.paused && m.long > 0 && now >= stops) && return false
      end
      entry = get(comp, who, nothing)
      entry === nothing && return false
      mv, lay, _, _, _ = entry
      ca.has_transform && mv === nothing && return false
      (ca.has_opacity || ca.has_filter) && lay === nothing && return false
      active_comp += 1
    end
    isempty(sh.runs) && continue
    who isa Element || return false
    entry = get(comp, who, nothing)
    has_ot = false
    for r in sh.runs
      t = now - r.start - r.delay
      if r.field == :opacity || r.field == :transform || r.field == :filter
        has_ot = true
      elseif r.field in (:background, :color, :bordercolor, :outlinecolor)
        # Pure color fade alongside an opacity/transform animation: let the compositor keep 60 FPS until it settles
        t >= r.long && return false
      else
        return false
      end
    end
    has_ot || continue
    if entry === nothing
      # Still waiting in delay period at opacity == 0 (skipped by paint.jl `s.opacity <= 0`)
      still_hidden = any(r -> r.field == :opacity && (now - r.start - r.delay) <= 0.0 && r.from == 0.0, sh.runs)
      still_hidden || return false
      active_comp += 1
      continue
    end
    mv, lay, _, _, _ = entry
    for r in sh.runs
      r.field == :transform && mv === nothing && return false
      (r.field == :opacity || r.field == :filter) && lay === nothing && return false
    end
    active_comp += 1
  end
  active_comp > 0 || return false
  # Apply all composited runs & @keyframes in-place, retiring finished runs cleanly without mid-animation relayouts
  max_until = 0.0
  retired_any = false
  for (who, sh) in act_shown
    if sh.busy
      ca = anims[who]::StyleMod.CompositedAnim
      mv, lay, b, x, y = comp[who]
      tmp = copy(ca.base)
      for (m, steps, began) in ca.motions
        m.paused || m.long <= 0 || (max_until = max(max_until, began + m.delay + m.long * m.count))
        pr = StyleMod.progress(m, m.paused ? 0.0 : now - began)
        pr === nothing || StyleMod.pose!(tmp, steps, pr, m.ease, ca.ctx, ca.parent)
      end
      if ca.has_transform
        b.style.transform = tmp.transform
        b.style.translate = tmp.translate
        b.style.rotate = tmp.rotate
        b.style.scale = tmp.scale
        b.style.origin = tmp.origin
        mv.m = Paint.matrix(b.style, x, y, b.width, b.height)
        who isa Element && mark_place_stale!(l, who)
      end
      if ca.has_opacity
        op = clamp(tmp.opacity, 0.0, 1.0)
        b.style.opacity = op
        lay.opacity = op
      end
      if ca.has_filter
        b.style.filter = tmp.filter
        lay.effects = tmp.filter
      end
    end
    isempty(sh.runs) && continue
    entry = get(comp, who, nothing)
    still = StyleMod.Run[]
    for r in sh.runs
      t = now - r.start - r.delay
      finished = t >= r.long
      if entry !== nothing && (r.field == :opacity || r.field == :transform || r.field == :filter)
        mv, lay, b, x, y = entry
        v = finished ? r.to : StyleMod.value(r, t)
        if r.field == :opacity
          op = clamp(Float64(v), 0.0, 1.0)
          b.style.opacity = op
          lay.opacity = op
        elseif r.field == :transform
          b.style.transform = v
          mv.m = Paint.matrix(b.style, x, y, b.width, b.height)
          who isa Element && mark_place_stale!(l, who)
        elseif r.field == :filter
          b.style.filter = v
          lay.effects = v
        end
      end
      if finished
        push!(k.ended, (who, "transitionend", r.name, r.long))
      else
        push!(still, r)
        max_until = max(max_until, r.start + r.delay + r.long)
      end
    end
    if length(still) != length(sh.runs)
      k.shown[who] = StyleMod.Shown(sh.style, still, sh.busy)
      who isa Element && StyleMod.dirty_self!(l.doc.root, who)
      retired_any = true
    end
  end
  if retired_any
    act = Pair{Any,StyleMod.Shown}[]
    for (who, sh) in k.shown
      (sh.busy || !isempty(sh.runs)) && push!(act, who => sh)
    end
    StyleMod.ACTIVE_SHOWN[k] = act
  end
  if max_until == 0.0
    l.page = Page(p.wide, p.tall, p.zoom, p.list, p.links, p.words, p.pictures, p.root, now, 0.0, p.held, Inf)
  end
  true
end

const STALE_EL = WeakKeyDict{Live,Base.IdSet{Element}}()

function mark_place_stale!(l::Live, e::Element)
  l.places_stale = true
  push!(get!(() -> Base.IdSet{Element}(), STALE_EL, l), e)
  nothing
end

function is_place_stale(l::Live, e::Element)
  l.places_stale || return false
  st = get(STALE_EL, l, nothing)
  (st === nothing || isempty(st)) && return true
  a = e
  while a !== nothing
    a in st && return true
    a = a.parent
  end
  false
end

"True when every active CSS animation on `l` is an infinite/keyframe animation strictly outside the visible viewport"
function all_animations_offscreen(l::Live)
  l.options.high === nothing && return false
  p = l.page
  (p === nothing || !isempty(p.held)) && return false
  act = StyleMod.active_shown(l.options.clock)
  isempty(act) && return false
  fill_places!(l)
  vh = Float64(l.options.high / l.options.zoom)
  top = l.scroll - 100.0
  bot = l.scroll + vh + 100.0
  for (who, sh) in act
    isempty(sh.runs) || return false
    who isa Element || return false
    qs = get(l.places, who, nothing)
    (qs === nothing || isempty(qs)) && return false
    for q in qs
      q[5] && return false
      (q[2] + q[4] >= top && q[2] <= bot) && return false
    end
  end
  true
end

"True when `l` has visible active CSS/video motion that requires scheduling another frame"
active_motion(l::Live) = l.page !== nothing && moving(l.page) && !all_animations_offscreen(l)

const COLOR_TRANSITION_FIELDS = (:color, :background, :bordercolor, :outlinecolor)

function has_blocking_css_runs(clock::Clock, now::Float64)
  for (_, sh) in StyleMod.active_shown(clock)
    for r in sh.runs
      if !(r.field in COLOR_TRANSITION_FIELDS) || (now - r.start - r.delay >= r.long)
        return true
      end
    end
  end
  false
end

"Bumped whenever a compositor fast path mutates a display list in place without allocating a new `Page`"
const COMPOSITE_GEN = Ref{Int}(0)

"The page of `l`, laid out as its tree is now"
page!(l::Live; need_places::Bool=false, place_target::Union{Element,Nothing}=nothing, tick::Bool=true) = begin
  s = l.scripts
  JS.flush!(s)
  now = time() - s.started
  # Anchor any transitions started during synchronous JS layout queries to the first real painted frame
  if tick && l.page !== nothing
    new_until = StyleMod.anchor_unpainted!(l.options.clock, now)
    if new_until > 0.0
      p0 = l.page
      l.page = Page(p0.wide, p0.tall, p0.zoom, p0.list, p0.links, p0.words, p0.pictures, p0.root, now, max(p0.until, new_until), p0.held, now)
    end
  end
  svg_dirty = get(JS.SVG_ATTR_DIRTY, s, nothing)
  has_svg_dirty = svg_dirty !== nothing && !isempty(svg_dirty)
  # Compositor fast path: update transform/opacity/filter/SVG presentation attrs in-place without restyling or relayout (also handles pure translates when need_places=true via shift_places!)
  if l.page !== nothing && s.changed && !s.full_changed && !l.dirty && (!isempty(s.composited) || has_svg_dirty)
    has_css_runs = tick && due(l.page, now) && time() >= l.rest && has_blocking_css_runs(l.options.clock, now)
    if !has_css_runs && try_composite!(l)
      COMPOSITE_GEN[] += 1
      s.changed = false
      empty!(s.composited)
      has_svg_dirty && empty!(svg_dirty)
      if tick && !need_places && due(l.page, now)
        try_composite_transitions!(l, now)
      end
      stale_hit = need_places && (place_target !== nothing ? is_place_stale(l, place_target) : l.places_stale)
      if !stale_hit
        return l.page
      end
    end
  end
  # Compositor fast path for pure CSS opacity/transform transitions (60 FPS without relayout)
  if tick && !need_places && l.page !== nothing && !s.changed && !l.dirty && due(l.page, now)
    if try_composite_transitions!(l, now)
      COMPOSITE_GEN[] += 1
      return l.page
    end
  end
  stale_hit = need_places && (place_target !== nothing ? is_place_stale(l, place_target) : l.places_stale)
  # A page that moves is laid out again as time passes (skipping purely offscreen keyframe animations).
  tick_due = l.page !== nothing && tick && due(l.page, now) && time() >= l.rest && !all_animations_offscreen(l)
  (l.page === nothing || s.changed || l.dirty || stale_hit || tick_due) || return l.page
  # Style-only no-op fast path: when only hover/active/focus or non-visual attributes changed, check incremental styles first and skip boxes/layout/paint if no style changed
  doc_rebuilt = nothing
  if l.page !== nothing && !get(JS.VISUAL_DIRTY, s, true) && !stale_hit && !moving(l.page) && isempty(l.options.clock.began)
    doc0 = if s.changed || s.full_changed
      root0 = l.doc.root
      i0 = findfirst(c -> c isa Element && c.tag == "body", root0.children)
      Document(root0, i0 === nothing ? l.doc.body : root0.children[i0], l.doc.mode)
    else
      l.doc
    end
    doc_rebuilt = doc0
    z0 = l.options.zoom
    inner0 = Float64(l.options.wide / z0)
    seen0 = l.options.high === nothing ? 800.0 : Float64(l.options.high / z0)
    sheets0 = address -> startswith(lowercase(address), "data:") ? nothing : l.pictures.load(address)
    with(HOVERED => l.over, ACTIVED => l.pressed, FOCUSED => l.focused, FOCUSED_VISIBLE => l.focus_visible, REDUCED_MOTION => false, StyleMod.DARK => l.options.dark, StyleMod.PIN_TRANSITIONS => !tick) do
      StyleMod.styles(doc0, inner0; extra=l.options.css, high=seen0, load=sheets0, base=String(l.options.base), containers=StyleMod.last_containers(l.options.clock), at=now, clock=l.options.clock, commit=false)
    end
    if !StyleMod.LAST_STYLES_CHANGED[]
      StyleMod.commit!(l.options.clock)
      l.doc = s.doc = doc0
      s.changed = false
      s.full_changed = false
      empty!(s.composited)
      has_svg_dirty && empty!(svg_dirty)
      l.dirty = false
      JS.VISUAL_DIRTY[s] = false
      return l.page
    end
  end
  began = time()
  dom_changed = s.changed || s.full_changed
  dom_changed && delete!(NO_IFRAMES, l)
  s.changed = false
  s.full_changed = false
  empty!(s.composited)
  has_svg_dirty && empty!(svg_dirty)
  l.dirty = false
  l.places_stale = false
  st_el = get(STALE_EL, l, nothing)
  st_el === nothing || empty!(st_el)
  JS.VISUAL_DIRTY[s] = false
  # A script can add a <style> or a <base>, and can put another <body> in the page; skip DOM walk when nothing in the DOM changed
  if doc_rebuilt !== nothing
    l.doc = s.doc = doc_rebuilt
  elseif dom_changed || l.page === nothing
    root = l.doc.root
    i = findfirst(c -> c isa Element && c.tag == "body", root.children)
    l.doc = s.doc = Document(root, i === nothing ? l.doc.body : root.children[i], l.doc.mode)
  end
  # The page's time is the scripts' time: what `performance.now()` gives a script
  p = l.page = with(HOVERED => l.over, ACTIVED => l.pressed, FOCUSED => l.focused, FOCUSED_VISIBLE => l.focus_visible, REDUCED_MOTION => false, StyleMod.PIN_TRANSITIONS => !tick) do
    page(l.doc; l.options..., pictures=l.pictures, at=now)
  end
  # Anchor newly-started transitions on a real painted frame to presentation time so Frame 1 layout time doesn't eat into short fades/springs
  if tick && moving(p)
    done_at = time() - s.started
    shifted_until = StyleMod.shift_new_runs!(l.options.clock, now, done_at)
    if shifted_until > 0.0
      p = l.page = Page(p.wide, p.tall, p.zoom, p.list, p.links, p.words, p.pictures, p.root, done_at, max(p.until, shifted_until), p.held, done_at)
    end
  end
  empty!(l.places)
  empty!(l.boxes)
  if tick && FRAME_DEPTH[] < MAX_FRAME_DEPTH && sync_frames!(l)
    # Child iframe mounted/resized: rebuild parent paint list immediately so Subframe appears on this frame
    l.dirty = true
    p = l.page = with(HOVERED => l.over, ACTIVED => l.pressed, FOCUSED => l.focused, FOCUSED_VISIBLE => l.focus_visible, REDUCED_MOTION => false, StyleMod.PIN_TRANSITIONS => !tick) do
      page(l.doc; l.options..., pictures=l.pictures, at=now)
    end
    l.dirty = false
    empty!(l.places)
    empty!(l.boxes)
  end
  elapsed = time() - began
  l.rest = time() + (tick ? max(1 / 60, elapsed > 0.12 ? 0.5 * elapsed : 0.0) : 1 / 60)
  p
end

"Populate `l.places` from `l.page` on demand (for `getBoundingClientRect`)"
function fill_places!(l::Live)
  (!isempty(l.places) || l.page === nothing) && return nothing
  for q in l.page.list.places
    push!(get!(() -> Tuple{Float64,Float64,Float64,Float64,Bool}[], l.places, q.element), (q.left, q.top, q.wide, q.tall, q.fixed))
  end
  nothing
end

function note_boxes!(boxes::IdDict{Element,Box}, b::Box)
  b.element === nothing || get!(boxes, b.element, b)
  for c in b.children
    note_boxes!(boxes, c)
  end
  for c in b.over
    note_boxes!(boxes, c)
  end
  nothing
end

"Populate `l.boxes` from `l.page` on demand (for `getComputedStyle`)"
function fill_boxes!(l::Live)
  (!isempty(l.boxes) || l.page === nothing) && return nothing
  note_boxes!(l.boxes, l.page.root)
  nothing
end

"The page as it was last laid out, which is what the window shows. It's laid out now only if it never was."
seen(l::Live) = l.page === nothing ? page!(l) : l.page

"""
The element at the point `(x, y)` of the page, in px before the zoom, or
nothing. Of the boxes there, it's the one that the page has last. A script
asks about the page as it is now. With `fresh=false`, it's the page as it
was last laid out: the mouse points at what the window shows.
"""
at(l::Live, x, y; fresh=true) = begin
  p = fresh ? page!(l; need_places=true, tick=false) : seen(l)
  places = p.list.places
  s = l.scroll
  vh = l.options.high === nothing ? NaN : Float64(l.options.high / l.options.zoom)
  i = findlast(q -> (dy = q.fixed ? s : Paint.sticky_shift(p.list, q.element, s, vh); py = y - dy; q.left <= x < q.left + q.wide && q.top <= py < q.top + q.tall), places)
  i === nothing ? nothing : places[i].element
end

rgb(c::UInt32) = begin
  r, g, b = (c >> 16) & 0xff, (c >> 8) & 0xff, c & 0xff
  alpha(c) == 1 ? "rgb($r, $g, $b)" : "rgba($r, $g, $b, $(round(alpha(c), digits=3)))"
end

pixels(x) = string(round(x, digits=3), "px") |> t -> replace(t, r"\.0px$" => "px")

"Multiply two 2D affine transforms `(a, b, c, d, e, f)`"
mul2d(m, n) = (m[1]*n[1] + m[3]*n[2], m[2]*n[1] + m[4]*n[2], m[1]*n[3] + m[3]*n[4], m[2]*n[3] + m[4]*n[4],
               m[1]*n[5] + m[3]*n[6] + m[5], m[2]*n[5] + m[4]*n[6] + m[6])

"Computed CSS `transform` matrix string for box `b`, or \"none\""
computed_transform(b::Box) = begin
  s = b.style
  isempty(s.translate) && isempty(s.rotate) && isempty(s.scale) && isempty(s.transform) && return "none"
  m = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)
  for list in (s.translate, s.rotate, s.scale, s.transform), t in list
    step = t.kind == :move ? (1.0, 0.0, 0.0, 1.0, px(t.x, b.width), px(t.y, b.height)) :
           t.kind == :spin ? (c = cos(t.n[1]); sn = sin(t.n[1]); (c, sn, -sn, c, 0.0, 0.0)) : t.n
    m = mul2d(m, step)
  end
  fmt(x) = (r = round(x; digits=6); isinteger(r) ? string(Int(r)) : string(r))
  "matrix($(fmt(m[1])), $(fmt(m[2])), $(fmt(m[3])), $(fmt(m[4])), $(fmt(m[5])), $(fmt(m[6])))"
end

"""
What the page's CSS gives the element `e` for the property `name`, as CSS
writes it, or nothing for a property that isn't known here. This is what
`getComputedStyle` in a script reads.
"""
const KNOWN_COMPUTED = Set{String}([
  "display", "position", "visibility", "opacity", "float", "clear", "color", "background-color",
  "font-size", "font-weight", "font-style", "font-family", "line-height", "text-align", "direction",
  "white-space", "box-sizing", "overflow", "overflow-x", "overflow-y", "z-index", "flex-direction",
  "flex-wrap", "justify-content", "align-items", "flex-grow", "flex-shrink", "cursor", "transform",
  "transform-origin", "width", "height", "top", "right", "bottom", "left",
  "border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius",
  "border-bottom-left-radius", "border-radius",
  "margin-top", "margin-right", "margin-bottom", "margin-left",
  "padding-top", "padding-right", "padding-bottom", "padding-left",
  "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
])

const STYLE_SNAP = WeakKeyDict{Live,Tuple{Tuple{Int,UInt,UInt,UInt,Bool},StyleMod.Look}}()

const STYLE_ONLY_COMPUTED = Set{String}([
  "display", "position", "visibility", "opacity", "float", "clear", "color", "background-color",
  "font-size", "font-weight", "font-style", "font-family", "line-height", "text-align", "direction",
  "white-space", "box-sizing", "overflow", "overflow-x", "overflow-y", "z-index", "flex-direction",
  "flex-wrap", "justify-content", "align-items", "flex-grow", "flex-shrink", "cursor",
  "margin-top", "margin-right", "margin-bottom", "margin-left",
  "padding-top", "padding-right", "padding-bottom", "padding-left",
  "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
])

"Compute styles without full layout/paint or committing `clock`, cached by `DOM_EPOCH` + pseudo-state"
function style_snapshot(l::Live)
  sig = (StyleMod.DOM_EPOCH[], objectid(l.over), objectid(l.pressed), objectid(l.focused), l.focus_visible)
  hit = get(STYLE_SNAP, l, nothing)
  hit !== nothing && hit[1] == sig && return hit[2]
  root = l.doc.root
  i = findfirst(c -> c isa Element && c.tag == "body", root.children)
  doc = Document(root, i === nothing ? l.doc.body : root.children[i], l.doc.mode)
  z = l.options.zoom
  inner = Float64(l.options.wide / z)
  seen = l.options.high === nothing ? 800.0 : Float64(l.options.high / z)
  sheets = address -> startswith(lowercase(address), "data:") ? nothing : l.pictures.load(address)
  look = with(HOVERED => l.over, ACTIVED => l.pressed, FOCUSED => l.focused, FOCUSED_VISIBLE => l.focus_visible, REDUCED_MOTION => false, StyleMod.DARK => l.options.dark, StyleMod.PIN_TRANSITIONS => true) do
    StyleMod.styles(doc, inner; extra=l.options.css, high=seen, load=sheets, base=String(l.options.base), at=time() - l.scripts.started, clock=l.options.clock, commit=false)
  end
  STYLE_SNAP[l] = (sig, look)
  look
end

"Answer a style-only `getComputedStyle` property directly from `Style` without forcing full layout/paint, or `:layout` if layout is required"
function computed_from_style(s::StyleMod.Style, name::AbstractString)
  name == "display" ? replace(string(s.display), '_' => '-') :
  name == "position" ? string(s.position) :
  name == "visibility" ? (s.visible ? "visible" : "hidden") :
  name == "opacity" ? string(s.opacity) :
  name == "float" ? string(s.float) :
  name == "clear" ? string(s.clear) :
  name == "color" ? rgb(s.color) :
  name == "background-color" ? rgb(s.background) :
  name == "font-size" ? pixels(s.size) :
  name == "font-weight" ? string(s.weight) :
  name == "font-style" ? (s.italic ? "italic" : "normal") :
  name == "font-family" ? (isempty(s.family) ? "sans-serif" : join(s.family, ", ")) :
  name == "line-height" ? (s.lineheight[1] == :normal ? "normal" : pixels(s.lineheight[1] == :number ? s.lineheight[2] * s.size : s.lineheight[2])) :
  name == "text-align" ? string(s.align) :
  name == "direction" ? string(s.direction) :
  name == "white-space" ? replace(string(s.whitespace), '_' => '-') :
  name == "box-sizing" ? (s.borderbox ? "border-box" : "content-box") :
  name in ("overflow", "overflow-x", "overflow-y") ? string(s.overflow) :
  name == "z-index" ? (s.zindex == NO_Z ? "auto" : string(s.zindex)) :
  name == "flex-direction" ? replace(string(s.flexdir), '_' => '-') :
  name == "flex-wrap" ? replace(string(s.flexwrap), '_' => '-') :
  name == "justify-content" ? replace(string(s.justify), '_' => '-') :
  name == "align-items" ? replace(string(s.alignitems), '_' => '-') :
  name == "flex-grow" ? string(s.grow) :
  name == "flex-shrink" ? string(s.shrink) :
  name == "cursor" ? get(s.vars, "cursor", "auto") :
  (m = match(r"^(margin|padding|border)-(top|right|bottom|left)(-width)?$", name)) !== nothing && (m[1] == "border") == (m[3] !== nothing) ? begin
    idx = findfirst(==(m[2]), ("top", "right", "bottom", "left"))
    if m[1] == "border"
      pixels(s.borderstyle[idx] in (:none, :hidden) ? 0.0 : s.border[idx].px)
    else
      lv = (m[1] == "margin" ? s.margin : s.padding)[idx]
      (!isauto(lv) && !StyleMod.ispercent(lv) && lv.math === nothing) ? pixels(lv.px) : :layout
    end
  end : :layout
end

computed(l::Live, e::Element, name::AbstractString) = begin
  name in KNOWN_COMPUTED || return nothing
  # Fast path: when DOM/state is dirty and the requested property doesn't need layout, resolve style-only without full layout/paint or starting transitions early
  if (l.scripts.changed || l.dirty) && l.page !== nothing && (name in STYLE_ONLY_COMPUTED)
    look = style_snapshot(l)
    s = get(look.styles, e, nothing)
    s === nothing && return name == "display" ? "none" : nothing
    s.display == :none && return name == "display" ? "none" : nothing
    ans = computed_from_style(s, name)
    ans !== :layout && return ans
  end
  page!(l; tick=false)
  fill_boxes!(l)
  b = get(l.boxes, e, nothing)
  b === nothing && return name == "display" ? "none" : nothing
  s = b.style
  name == "display" ? replace(string(s.display), '_' => '-') :
  name == "position" ? string(s.position) :
  name == "visibility" ? (s.visible ? "visible" : "hidden") :
  name == "opacity" ? string(s.opacity) :
  name == "float" ? string(s.float) :
  name == "clear" ? string(s.clear) :
  name == "color" ? rgb(s.color) :
  name == "background-color" ? rgb(s.background) :
  name == "font-size" ? pixels(s.size) :
  name == "font-weight" ? string(s.weight) :
  name == "font-style" ? (s.italic ? "italic" : "normal") :
  name == "font-family" ? (isempty(s.family) ? "sans-serif" : join(s.family, ", ")) :
  name == "line-height" ? (s.lineheight[1] == :normal ? "normal" : pixels(s.lineheight[1] == :number ? s.lineheight[2] * s.size : s.lineheight[2])) :
  name == "text-align" ? string(s.align) :
  name == "direction" ? string(s.direction) :
  name == "white-space" ? replace(string(s.whitespace), '_' => '-') :
  name == "box-sizing" ? (s.borderbox ? "border-box" : "content-box") :
  name in ("overflow", "overflow-x", "overflow-y") ? string(s.overflow) :
  name == "z-index" ? (s.zindex == NO_Z ? "auto" : string(s.zindex)) :
  name == "flex-direction" ? replace(string(s.flexdir), '_' => '-') :
  name == "flex-wrap" ? replace(string(s.flexwrap), '_' => '-') :
  name == "justify-content" ? replace(string(s.justify), '_' => '-') :
  name == "align-items" ? replace(string(s.alignitems), '_' => '-') :
  name == "flex-grow" ? string(s.grow) :
  name == "flex-shrink" ? string(s.shrink) :
  name == "cursor" ? get(s.vars, "cursor", "auto") :
  name == "transform" ? computed_transform(b) :
  name == "transform-origin" ? "$(pixels(px(s.origin[1], b.width))) $(pixels(px(s.origin[2], b.height)))" :
  name == "width" ? pixels(b.width - b.padding[2] - b.padding[4] - b.border[2] - b.border[4]) :
  name == "height" ? pixels(b.height - b.padding[1] - b.padding[3] - b.border[1] - b.border[3]) :
  name == "top" ? (isauto(s.inset[1]) ? "auto" : pixels(px(s.inset[1], b.height))) :
  name == "right" ? (isauto(s.inset[2]) ? "auto" : pixels(px(s.inset[2], b.width))) :
  name == "bottom" ? (isauto(s.inset[3]) ? "auto" : pixels(px(s.inset[3], b.height))) :
  name == "left" ? (isauto(s.inset[4]) ? "auto" : pixels(px(s.inset[4], b.width))) :
  name == "border-top-left-radius" ? pixels(px(s.radius[1], b.width)) :
  name == "border-top-right-radius" ? pixels(px(s.radius[2], b.width)) :
  name == "border-bottom-right-radius" ? pixels(px(s.radius[3], b.width)) :
  name == "border-bottom-left-radius" ? pixels(px(s.radius[4], b.width)) :
  name == "border-radius" ? pixels(px(s.radius[1], b.width)) :
  (m = match(r"^(margin|padding|border)-(top|right|bottom|left)(-width)?$", name)) !== nothing && (m[1] == "border") == (m[3] !== nothing) ?
    pixels(getfield(b, Symbol(m[1]))[findfirst(==(m[2]), ("top", "right", "bottom", "left"))]) :
  nothing
end

"""
Run the timers of the page that are due, and the scripts that wait for the
next frame. Gives how many seconds until the next timer is due, 0 when a
script waits for the next frame, or nothing when nothing waits. Ask `page!`
after it for the page as the scripts left it.
"""
step!(l::Live) = begin
  tell!(l)
  deliver_frame_messages!(l)
  wait = JS.step!(l.scripts)
  deliver_frame_messages!(l)
  if FRAME_DEPTH[] < MAX_FRAME_DEPTH
    sync_frames!(l) && (l.dirty = true)
    frames = get(LIVE_FRAMES, l, nothing)
    if frames !== nothing && !isempty(frames)
      for (el, fe) in collect(frames)
        isopen(fe.live) || continue
        cw = with(FRAME_DEPTH => FRAME_DEPTH[] + 1) do
          step!(fe.live)
        end
        cp = with(FRAME_DEPTH => FRAME_DEPTH[] + 1) do
          page!(fe.live)
        end
        if cp.list !== fe.last_list
          fe.last_list = cp.list
          Paint.FRAME_LISTS[el] = cp.list
          l.dirty = true
        end
        if cw !== nothing
          wait = wait === nothing ? cw : min(wait, cw)
        end
      end
      deliver_frame_messages!(l) && (wait = wait === nothing ? 0.0 : min(wait, 0.0))
    end
  end
  wait
end

"Tell the page's scripts of each animation and each change of a style that has ended since they were last told: `animationend` and `transitionend`"
tell!(l::Live) = begin
  for (who, type, name, long) in events!(l.options.clock)
    who isa Element || continue   # a part of an element, like ::before, is no element
    # The event says what ended and how long it took: see context.jl
    JS.guarded(() -> l.scripts.hooks["ending"](type, name, long), l.scripts)
    JS.fire!(l.scripts, who, type, Dict{String,Any}("bubbles" => true, "cancelable" => false))
  end
  nothing
end

"How many seconds until the next timer of the page is due, 0 when a script waits for the next frame, or nothing when nothing waits"
waiting(l::Live) = begin
  wait = JS.waiting(l.scripts)
  pq = get(FRAME_TO_PARENT, l, nothing)
  cq = get(FRAME_TO_CHILD, l, nothing)
  ((pq !== nothing && !isempty(pq)) || (cq !== nothing && !isempty(cq))) && return 0.0
  frames = get(LIVE_FRAMES, l, nothing)
  if frames !== nothing
    for fe in values(frames)
      isopen(fe.live) || continue
      cw = waiting(fe.live)
      cw === nothing || (wait = wait === nothing ? cw : min(wait, cw))
    end
  end
  wait
end

"""
A click at the point `(x, y)` of the page, as `link(p, x, y)` takes it. The
page's scripts hear it on the element there. False when a script said that
the click should do no more: then the caller doesn't open the link there.
"""
click!(l::Live, x, y) = begin
  if l.focus_visible
    l.focus_visible = false
    l.dirty = true
  end
  z = l.options.zoom
  e = at(l, x / z, y / z; fresh=false)
  if e !== nothing && e.tag == "iframe"
    frames = get(LIVE_FRAMES, l, nothing)
    fe = frames === nothing ? nothing : get(frames, e, nothing)
    if fe !== nothing && isopen(fe.live)
      fill_places!(l)
      qs = get(l.places, e, nothing)
      if qs !== nothing && !isempty(qs)
        q = qs[1]
        fx = x / z - q[1]
        fy = y / z - (q[5] ? q[2] + l.scroll : q[2])
        ok = with(FRAME_DEPTH => FRAME_DEPTH[] + 1) do
          click!(fe.live, fx, fy)
        end
        cp = with(FRAME_DEPTH => FRAME_DEPTH[] + 1) do
          page!(fe.live)
        end
        if cp.list !== fe.last_list
          fe.last_list = cp.list
          Paint.FRAME_LISTS[e] = cp.list
          l.dirty = true
        end
        return ok
      end
    end
  end
  JS.click!(l.scripts, e, x / z, y / z - l.scroll)
end

"""
What an event of the mouse says to a script: where the mouse is in the
window, how far it moved since the last event (`dx` and `dy`, in px of the
page as it's drawn), and which buttons are down: 1 for the left one.
"""
mouse(l::Live, x, y; dx=0.0, dy=0.0, button=0, buttons=0) = begin
  z = l.options.zoom
  Dict{String,Any}("bubbles" => true, "cancelable" => true, "clientX" => x / z, "clientY" => y / z - l.scroll,
                   "movementX" => dx / z, "movementY" => dy / z, "button" => button, "buttons" => buttons)
end

"""
The mouse is at the point `(x, y)` of the page now, after it moved by `(dx,
dy)` px. The page's scripts hear `mousemove` on the element there, and
`mouseout` and `mouseover` when that's another element than before. With no
point, the mouse has left the page. While a script has the mouse to itself,
the element that asked hears each `mousemove`: see `locked`.
"""
move!(l::Live, x, y; dx=0.0, dy=0.0, buttons=0) = begin
  z = l.options.zoom
  e = at(l, x / z, y / z; fresh=false)
  if e !== l.over
    old = l.over
    l.over = e
    l.dirty = true
    JS.crossing!(l.scripts, old, e, mouse(l, x, y; buttons))
  end
  if e !== nothing
    init = mouse(l, x, y; dx, dy, buttons)
    JS.fire!(l.scripts, e, "pointermove", init)
    JS.fire!(l.scripts, e, "mousemove", init)
  end
  l
end
move!(l::Live) = begin
  if l.over !== nothing
    old = l.over
    l.over = nothing
    l.dirty = true
    JS.crossing!(l.scripts, old, nothing, Dict{String,Any}("bubbles" => true, "cancelable" => true))
  end
  l
end

"""
A mouse button goes down at the point `(x, y)` of the page. False when a script
said to do no more with it. `button` is which one, as a script counts them: 0
the left, 1 the middle. `buttons` is all that are down now: 1 the left, 4 the
middle.
"""
press!(l::Live, x, y; button=0, buttons=1) = begin
  if l.focus_visible
    l.focus_visible = false
    l.dirty = true
  end
  z = l.options.zoom
  e = at(l, x / z, y / z; fresh=false)
  if l.pressed !== e
    l.pressed = e
    l.dirty = true
  end
  init = mouse(l, x, y; button, buttons)
  ok = JS.fire!(l.scripts, e, "pointerdown", init)
  ok ? JS.fire!(l.scripts, e, "mousedown", init) : false
end
"A mouse button comes up at the point `(x, y)` of the page. `button` and `buttons` are as for `press!`."
release!(l::Live, x, y; button=0, buttons=0) = begin
  z = l.options.zoom
  e = at(l, x / z, y / z; fresh=false)
  if l.pressed !== nothing
    l.pressed = nothing
    l.dirty = true
  end
  init = mouse(l, x, y; button, buttons)
  JS.fire!(l.scripts, e, "pointerup", init)
  JS.fire!(l.scripts, e, "mouseup", init)
end

"""
The wheel or the trackpad scrolls by `(dx, dy)` px, as the page is drawn,
with the mouse at the point `(x, y)` of the page. More than 0 is down, and to
the right. The page's scripts hear `wheel` on the element there, with the
keys that were held: `ctrl` is true for a pinch, as a browser sends one. False
when a script said to do no more with it: then the page doesn't scroll.
"""
wheel!(l::Live, x, y, dx, dy; ctrl=false, meta=false, alt=false, shift=false) = begin
  z = l.options.zoom
  init = mouse(l, x, y)
  init["deltaX"], init["deltaY"], init["deltaMode"] = dx / z, dy / z, 0
  init["ctrlKey"], init["metaKey"], init["altKey"], init["shiftKey"] = ctrl, meta, alt, shift
  JS.fire!(l.scripts, at(l, x / z, y / z; fresh=false), "wheel", init)
end

"""
True while a script of the page has the mouse to itself, since it asked with
`requestPointerLock`, as a game does to turn its view with the mouse. Each
event of the mouse goes to the element that asked then. The caller hides the
pointer meanwhile, and says how far the mouse moves with `move!`.
"""
locked(l::Live) = JS.locked(l.scripts)

"Take the mouse back from the script that has it to itself, as Esc does"
unlock!(l::Live) = (JS.unlock!(l.scripts); l)

"How far down the page the top of the window can be: the page's height less the window's, in px before the zoom"
reach(l::Live) = l.options.high === nothing ? 0.0 : max(0.0, (seen(l).tall - l.options.high) / l.options.zoom)

"""
Put the top of the window `y` px down the page, in px before the zoom, or as
near that as the page goes. A page with no window doesn't scroll. The page's
scripts hear `scroll` when it moved.
"""
scroll!(l::Live, y) = begin
  to = clamp(Float64(y), 0.0, reach(l))
  to == l.scroll && return to
  l.scroll = to
  fire!(l, "scroll")
  to
end

"Give the keyboard to the element `e`, or take it from the element that has it, with nothing. `l.focused` is the element that has it."
focus!(l::Live, e::Union{Element,Nothing}) = (JS.focus!(l.scripts, e); l.focused)

"Put the text `value` in the field `e`, as typing does"
input!(l::Live, e::Element, value::AbstractString) = JS.input!(l.scripts, e, value)

"""
A key of the keyboard goes down (`type` is "keydown") or comes up ("keyup").
`key` is what it types, like "a" or "Enter". `code` says which key it is,
wherever the keyboard's layout puts what it types, like "KeyA" or "Digit1":
a game reads it to move with W, A, S and D. `repeat` is true when the key goes
down again because it's held. The element that has the keyboard hears it, or
the page's <body>. False when a script said to do no more with it.
"""
key!(l::Live, type::AbstractString, key::AbstractString; code=code_of(key), repeat=false, shift=false, ctrl=false, alt=false, meta=false) = begin
  if type == "keydown" && !l.focus_visible && !(key in ("Shift", "Control", "Alt", "Meta"))
    l.focus_visible = true
    l.dirty = true
  end
  JS.fire!(l.scripts, something(l.focused, l.doc.body), type,
           Dict{String,Any}("bubbles" => true, "cancelable" => true, "key" => key, "code" => code, "keyCode" => keycode(key), "repeat" => repeat,
                            "shiftKey" => shift, "ctrlKey" => ctrl, "altKey" => alt, "metaKey" => meta))
end

# The number that an old script knows a key by
const KEYCODES = Dict("Backspace" => 8, "Tab" => 9, "Enter" => 13, "Shift" => 16, "Control" => 17, "Alt" => 18, "Escape" => 27, " " => 32,
                      "PageUp" => 33, "PageDown" => 34, "End" => 35, "Home" => 36, "ArrowLeft" => 37, "ArrowUp" => 38, "ArrowRight" => 39,
                      "ArrowDown" => 40, "Delete" => 46, "Meta" => 91)
keycode(key::AbstractString) = get(() -> length(key) == 1 && isascii(key) ? Int(uppercase(only(key))) : 0, KEYCODES, key)

# What a script calls the keys of a US keyboard that type a sign, and the keys that are held with others
const SIGN_CODES = Dict('-' => "Minus", '=' => "Equal", '[' => "BracketLeft", ']' => "BracketRight", ';' => "Semicolon", '\'' => "Quote",
                        ',' => "Comma", '.' => "Period", '/' => "Slash", '\\' => "Backslash", '`' => "Backquote")
const HELD_CODES = Dict("Shift" => "ShiftLeft", "Control" => "ControlLeft", "Alt" => "AltLeft", "Meta" => "MetaLeft")

"The code of the key that types `key` by itself on a US keyboard, like \"KeyA\" for \"a\", \"Digit1\" for \"1\" and \"Space\" for \" \". A key with a name, like \"Enter\", is its code."
code_of(key::AbstractString) = begin
  length(key) == 1 || return get(HELD_CODES, key, key)
  c = only(key)
  'a' <= lowercase(c) <= 'z' ? "Key" * uppercase(key) : '0' <= c <= '9' ? "Digit" * key : c == ' ' ? "Space" : get(SIGN_CODES, c, "")
end

"Send the form `form`, as the button `by` does, or the Return key with nothing"
submit!(l::Live, form::Element, by::Union{Element,Nothing}=nothing) = JS.submit!(l.scripts, form, by)

"Select the option `option` in the `<select>` `list`"
select!(l::Live, list::Element, option::Element) = JS.select!(l.scripts, list, option)

"A file that the page waited for has come: a picture, a sheet or a font. The page is laid out again with it."
refresh!(l::Live) = begin
  retry!(l.pictures)
  StyleMod.dirty_all!(l.doc.root)
  l.page = nothing
  frames = get(LIVE_FRAMES, l, nothing)
  if frames !== nothing
    for fe in values(frames)
      isopen(fe.live) && refresh!(fe.live)
    end
  end
  l
end

"Tell the page's scripts of an event on the window, like \"resize\", or on the element `e`"
fire!(l::Live, type::AbstractString, e::Union{Element,Nothing}=nothing) = JS.fire!(l.scripts, e, type)

"Lay the page out `wide` px wide from now on, and tell its scripts that the window changed"
Base.resize!(l::Live, wide; high=l.options.high, zoom=l.options.zoom) = begin
  (wide == l.options.wide && high == l.options.high && zoom == l.options.zoom) && return l
  l.options = merge(l.options, (; wide, high, zoom))
  l.page = nothing
  fire!(l, "resize")
  l.scroll = min(l.scroll, reach(l))   # a page that's shorter now can't be scrolled as far
  l
end

"Lay the page out for a screen in dark mode from now on, or in light mode: see `page`'s `dark`"
dark!(l::Live, dark::Bool) = begin
  dark == l.options.dark && return l
  l.options = merge(l.options, (; dark))
  l.page = nothing
  l
end

"Run `code` in the page, and give the value of its last statement. What the script throws is thrown here, as a `ScriptError`."
evaluate(l::Live, code::AbstractString; kw...) = JS.evaluate(l.scripts, code; kw...)

export Live, ScriptError, live, page!, step!, dark!, waiting, click!, move!, press!, release!, wheel!, locked, unlock!, scroll!, focus!, input!, key!, submit!, select!, refresh!, fire!, evaluate
