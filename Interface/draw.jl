@use "github.com/jkroso/Prospects.jl" Field @def
@use "github.com/jkroso/MiniFB.jl/skia"... SkiaFont font_metrics text_bounds sk_color invalidate_surface! with_fill_paint
@use "github.com/jkroso/MiniFB.jl"... int KeyEvent flt onscroll onfiledrop on_time wake!
@use "github.com/jkroso/MiniFB.jl" => MiniFB
@use "github.com/jkroso/Font.jl" cap_height ["units" px absolute]
@use GeometryBasics: Vec2
@use Colors: @colorant_str, RGBA, Colorant, alpha, red, green, blue
@use Skia
@use "./abstract" edits epoch ambient timed! theme with_theme Theme describe Root UITree SemanticUI GeometricUI ConcreteUI WrapMode mixin! window_of scale same semantic_parent handled sized focus tabstop tabbed! skipping paint_key paint_bounds paint_dirty paint_key_pure reads_under
@use "./Geometric"...
@use "./Specific"... position! shadow_reach paint_reach
@use "./fonts" skia_font
@use "./window" onpinch watch_pinch! watch_swipes! watch_drops! scrolled_by_wheel
@use "./image" image_source has_image

"Draw the lines a container puts between its children, centred in each gap"
function draw_between(ctx, ui::ConcreteRect)
  from = ui.from
  border = from.border.between
  (border.width > 0px && length(ui.children) > 1) || return
  for i in 2:length(ui.children)
    prev, child = ui.children[i-1], ui.children[i]
    if from isa Row
      x = (prev.left + prev.width + child.left) / 2
      stroke_line(ctx, (x, ui.top), (x, ui.top + ui.height), border)
    else
      y = (prev.top + prev.height + child.top) / 2
      stroke_line(ctx, (ui.left, y), (ui.left + ui.width, y), border)
    end
  end
end

"Run `f` with the canvas clipped to the given rect, then restore."
function with_clip(f, ctx, left::px, top::px, w::px, h::px)
  Skia.sk_canvas_save(ctx)
  rect = Ref(Skia.sk_rect_t(flt(left), flt(top), flt(left + w), flt(top + h)))
  Skia.sk_canvas_clip_rect_with_operation(ctx, rect, Skia.SK_CLIP_OP_INTERSECT, false)
  try
    f()
  finally
    Skia.sk_canvas_restore(ctx)
  end
end

"Run `f` with the canvas clipped to the given rect with its corners rounded by `r`, then restore."
function with_round_clip(f, ctx, left::px, top::px, w::px, h::px, r::px)
  Skia.sk_canvas_save(ctx)
  path = Skia.sk_path_new()
  rect = Ref(Skia.sk_rect_t(flt(left), flt(top), flt(left + w), flt(top + h)))
  Skia.sk_path_add_rounded_rect(path, rect, flt(r), flt(r), Skia.SK_PATH_DIRECTION_CW)
  Skia.sk_canvas_clip_path_with_operation(ctx, path, Skia.SK_CLIP_OP_INTERSECT, true)
  try
    f()
  finally
    Skia.sk_canvas_restore(ctx)
    Skia.sk_path_delete(path)
  end
end

const _custom_draw_cache = Dict{DataType,Bool}()
const _custom_draw_world = Ref(UInt(0))
const _default_draw_method = Ref{Any}(nothing)

has_custom_draw(@nospecialize(src)) = begin
  T = typeof(src)
  w = Base.get_world_counter()
  if _custom_draw_world[] != w
    empty!(_custom_draw_cache)
    _custom_draw_world[] = w
    _default_draw_method[] = which(draw, Tuple{Any,Any,ConcreteRect,Any})
  end
  hit = get(_custom_draw_cache, T, nothing)
  hit !== nothing && return hit
  def = _default_draw_method[]
  res = which(draw, Tuple{Any,Any,ConcreteRect,T}) !== def
  _custom_draw_cache[T] = res
  res
end

"True iff drawing `ui` is a no-op given the canvas's current clip. Lets us
skip the entire subtree of an off-screen child without any rasterization
work. Outside a clip context this always returns false."
@inline function quick_reject(ctx, ui::ConcreteUI)
  if ui isa ConcreteRect
    src = ui.from.from
    if src !== nothing && has_custom_draw(src)
      # Zero-area custom-draw nodes (e.g. colour/palette state markers) must not be skipped
      (ui.width <= 0px || ui.height <= 0px) && return false
      pb = paint_bounds(src, ui)
      if pb !== nothing
        rect = Ref(Skia.sk_rect_t(Float32(pb[1]), Float32(pb[2]),
                                   Float32(pb[1] + pb[3]), Float32(pb[2] + pb[4])))
        # That's only what the node draws itself, which can be a line down one edge of it. What's in the node is looked at below.
        Skia.sk_canvas_quick_reject_rect(ctx, rect) || return false
      end
    end
  end
  l, t, r, b = paint_reach(ui)
  rect = Ref(Skia.sk_rect_t(flt(ui.left - l), flt(ui.top - t),
                             flt(ui.left + ui.width + r), flt(ui.top + ui.height + b)))
  Skia.sk_canvas_quick_reject_rect(ctx, rect)
end

"A Skia path around a node's shape: its slice if it's a Wedge, or its box with `grow` added to each side"
function outline(ui::ConcreteRect, grow=0px)
  from = ui.from
  from isa Wedge && return wedge_path(wedge_circle(ui)..., from.inner, from.outer, from.start, from.sweep)
  (;tl, tr, br, bl) = from.radius
  box_path(ui.left - grow, ui.top - grow, ui.width + 2grow, ui.height + 2grow,
           grown(tl, grow), grown(tr, grow), grown(br, grow), grown(bl, grow))
end

"A corner's radius once its box has `grow` added to each side. Like CSS, a square corner stays square."
grown(r, grow) = r > 0px ? max(0px, r + grow) : 0px

"A Skia path around a box. Each corner has its own radius, in the order top left, top right, bottom right, bottom left."
function box_path(left, top, w, h, tl, tr, br, bl)
  p = Skia.sk_path_new()
  if tl == tr == br == bl
    rect = Ref(Skia.sk_rect_t(flt(left), flt(top), flt(left + w), flt(top + h)))
    Skia.sk_path_add_rounded_rect(p, rect, flt(tl), flt(tl), Skia.SK_PATH_DIRECTION_CW)
    return p
  end
  # A corner can't be rounder than half of the box's shorter side
  most = max(0px, min(w, h) / 2)
  tl, tr, br, bl = min(tl, most), min(tr, most), min(br, most), min(bl, most)
  right, bottom = left + w, top + h
  # A quarter circle of radius `r` round the middle of a corner. Skia measures angles clockwise from 3 o'clock.
  corner(cx, cy, r, from) = begin
    oval = Ref(Skia.sk_rect_t(flt(cx - r), flt(cy - r), flt(cx + r), flt(cy + r)))
    r > 0px ? Skia.sk_path_arc_to_with_oval(p, oval, Float32(from), 90f0, false) : Skia.sk_path_line_to(p, flt(cx), flt(cy))
  end
  Skia.sk_path_move_to(p, flt(left + tl), flt(top))
  corner(right - tr, top + tr, tr, -90)
  corner(right - br, bottom - br, br, 0)
  corner(left + bl, bottom - bl, bl, 90)
  corner(left + tl, top + tl, tl, 180)
  Skia.sk_path_close(p)
  p
end

"True when a box's four corners have one radius, which is the shape Skia draws quickest"
even(r::Radius) = r.tl == r.tr == r.br == r.bl

"Fill a Skia path with a colour"
function fill_path(ctx, p, color)
  with_fill_paint(color, true) do paint
    Skia.sk_canvas_draw_path(ctx, p, paint)
  end
end

"""
Draw a line along a Skia path in the style of a border's side: solid, dashed
or dotted, `width` wide. The line is centred on the path.
"""
function stroke_path(ctx, p, side::BorderSide, width=side.width)
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_paint_set_color(paint, sk_color(side.color))
  Skia.sk_paint_set_style(paint, Skia.sk_paint_style_t(1))
  Skia.sk_paint_set_stroke_width(paint, flt(width))
  effect = C_NULL
  if side.style == BorderStyle.dashed
    effect = Skia.sk_path_effect_create_dash(Float32[3flt(width), 3flt(width)], Cint(2), 0f0)
  elseif side.style == BorderStyle.dotted
    # A round end on a dash with no length makes a dot as wide as the line
    Skia.sk_paint_set_stroke_cap(paint, Skia.SK_STROKE_CAP_ROUND)
    effect = Skia.sk_path_effect_create_dash(Float32[0f0, 2flt(width)], Cint(2), 0f0)
  end
  effect == C_NULL || Skia.sk_paint_set_path_effect(paint, effect)
  Skia.sk_canvas_draw_path(ctx, p, paint)
  effect == C_NULL || Skia.sk_path_effect_unref(effect)
  Skia.sk_paint_delete(paint)
end

"Draw a straight line in the style of a border's side. A double one is two thin lines with a gap between them."
function stroke_line(ctx, from, to, side::BorderSide)
  along(shift, width) = begin
    p = Skia.sk_path_new()
    # `shift` moves the line sideways: across a line that goes down, and down a line that goes across
    dx, dy = from[1] == to[1] ? (shift, 0px) : (0px, shift)
    Skia.sk_path_move_to(p, flt(from[1] + dx), flt(from[2] + dy))
    Skia.sk_path_line_to(p, flt(to[1] + dx), flt(to[2] + dy))
    stroke_path(ctx, p, side, width)
    Skia.sk_path_delete(p)
  end
  if side.style == BorderStyle.double
    along(-side.width / 3, side.width / 3)
    along(side.width / 3, side.width / 3)
  else
    along(0px, side.width)
  end
end

"""
Draw the shadow a node casts: its shape, moved, grown by `spread` and blurred.
The node's own shape is cut out of it, so a see-through background doesn't
show the shadow behind it.
"""
function draw_shadow(ctx, ui::ConcreteRect, s::Shadow)
  Skia.sk_canvas_save(ctx)
  shape = outline(ui)
  Skia.sk_canvas_clip_path_with_operation(ctx, shape, Skia.SK_CLIP_OP_DIFFERENCE, true)
  Skia.sk_path_delete(shape)
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_paint_set_color(paint, sk_color(s.color))
  blur = C_NULL
  if s.blur > 0px
    blur = Skia.sk_maskfilter_new_blur_with_flags(Skia.SK_BLUR_STYLE_NORMAL, flt(s.blur / 2), true)
    Skia.sk_paint_set_maskfilter(paint, blur)
  end
  Skia.sk_canvas_translate(ctx, flt(s.x), flt(s.y))
  from, grow = ui.from, s.spread
  if !(from isa Wedge) && even(from.radius)
    # Skia blurs only the corners and edges of a rounded box and stretches them.
    # It blurs the whole area of a path, which took 12ms for a table's shadow.
    rect = Ref(Skia.sk_rect_t(flt(ui.left - grow), flt(ui.top - grow),
                              flt(ui.left + ui.width + grow), flt(ui.top + ui.height + grow)))
    r = flt(grown(from.radius.tl, grow))
    Skia.sk_canvas_draw_round_rect(ctx, rect, r, r, paint)
  else
    cast = outline(ui, grow)
    Skia.sk_canvas_draw_path(ctx, cast, paint)
    Skia.sk_path_delete(cast)
  end
  blur == C_NULL || Skia.sk_maskfilter_unref(blur)
  Skia.sk_paint_delete(paint)
  Skia.sk_canvas_restore(ctx)
end

"""
Draw the shadow that a node's edge casts inside it. What casts it is all that's
outside the node's shape, moved and blurred, and only the part that falls in
the node shows. `spread` takes the edge that casts it further in.
"""
function draw_inset_shadow(ctx, ui::ConcreteRect, s::Shadow)
  Skia.sk_canvas_save(ctx)
  shape = outline(ui)
  Skia.sk_canvas_clip_path_with_operation(ctx, shape, Skia.SK_CLIP_OP_INTERSECT, true)
  Skia.sk_path_delete(shape)
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  blur = C_NULL
  if s.blur > 0px
    blur = Skia.sk_maskfilter_new_blur_with_flags(Skia.SK_BLUR_STYLE_NORMAL, flt(s.blur / 2), true)
    Skia.sk_paint_set_maskfilter(paint, blur)
  end
  from, shrink = ui.from, s.spread
  if !(from isa Wedge) && even(from.radius)
    # Skia blurs a rounded box quicker than it blurs a path: see `draw_shadow`. So fill the
    # node with the shadow's colour on a layer of its own, and rub out of it a blurred box
    # the shape of the floor that the shadow doesn't reach. examples/29_soft_calendar.jl has
    # 11 of these shadows. While its parts move, a frame of its window draws in 2.4–4ms this
    # way, and in 4.7–6.8ms when each is drawn as a path, as below.
    box = Ref(Skia.sk_rect_t(flt(ui.left), flt(ui.top), flt(ui.left + ui.width), flt(ui.top + ui.height)))
    Skia.sk_canvas_save_layer(ctx, box, C_NULL)
    Skia.sk_canvas_draw_color(ctx, sk_color(s.color), Skia.SK_BLEND_MODE_SRC)
    if ui.width > 2shrink && ui.height > 2shrink
      Skia.sk_paint_set_color(paint, 0xff000000)
      Skia.sk_paint_set_blend_mode(paint, Skia.SK_BLEND_MODE_DSTOUT)
      Skia.sk_canvas_translate(ctx, flt(s.x), flt(s.y))
      floor = Ref(Skia.sk_rect_t(flt(ui.left + shrink), flt(ui.top + shrink),
                                 flt(ui.left + ui.width - shrink), flt(ui.top + ui.height - shrink)))
      r = flt(grown(from.radius.tl, -shrink))
      Skia.sk_canvas_draw_round_rect(ctx, floor, r, r, paint)
    end
    Skia.sk_canvas_restore(ctx)
  else
    Skia.sk_paint_set_color(paint, sk_color(s.color))
    Skia.sk_canvas_translate(ctx, flt(s.x), flt(s.y))
    # A box that reaches past the node on every side, with the node's shape cut out of it
    cast = outline(ui, -shrink)
    reach = abs(s.x) + abs(s.y) + abs(shrink) + 2s.blur + 2px
    around = Ref(Skia.sk_rect_t(flt(ui.left - reach), flt(ui.top - reach),
                                flt(ui.left + ui.width + reach), flt(ui.top + ui.height + reach)))
    Skia.sk_path_add_rect(cast, around, Skia.SK_PATH_DIRECTION_CW)
    Skia.sk_path_set_filltype(cast, Skia.SK_PATH_FILLTYPE_EVENODD)
    Skia.sk_canvas_draw_path(ctx, cast, paint)
    Skia.sk_path_delete(cast)
  end
  blur == C_NULL || Skia.sk_maskfilter_unref(blur)
  Skia.sk_paint_delete(paint)
  Skia.sk_canvas_restore(ctx)
end

"""
Where a Scroll's scrollbar track and thumb sit, or `nothing` when the content
fits and no scrollbar is needed.
"""
function scrollbar_geometry(ui::ConcreteRect, scroll::Scroll)
  viewport = ui.height
  content = scroll.content_height
  content > viewport || return nothing
  w = scroll.scrollbar_width
  margin = 4px
  track_x = ui.left + ui.width - w - scroll.scrollbar_inset
  track_y = ui.top + margin
  track_h = ui.height - 2margin
  thumb_h = max(24px, track_h * (viewport / content))
  range = max(1px, content - viewport)
  ratio = clamp(scroll.offset / range, 0.0, 1.0)
  thumb_y = track_y + (track_h - thumb_h) * ratio
  (x=track_x, y=track_y, width=w, height=track_h, thumb_y=thumb_y, thumb_h=thumb_h, range=range)
end

scrollbar_visible(scroll::Scroll) =
  scroll.scrollbar == ScrollbarMode.always ||
  (scroll.scrollbar == ScrollbarMode.hover && (scroll.hover || scroll.dragging))

"Scale a colour's opacity, keeping it within 0–1"
fade(c::Colorant, k) = RGBA(red(c), green(c), blue(c), clamp(alpha(c) * k, 0, 1))

function draw_scrollbar(ctx, ui::ConcreteRect, scroll::Scroll)
  scrollbar_visible(scroll) || return
  g = scrollbar_geometry(ui, scroll)
  g === nothing && return
  alpha(scroll.scrollbar_track) > 0 &&
    rounded_rectangle(ctx, g.x, g.y, g.width, g.height, g.width/2, background=scroll.scrollbar_track)
  k = scroll.dragging ? 1.6 : scroll.thumb_hover ? 1.3 : 1.0
  rounded_rectangle(ctx, g.x, g.thumb_y, g.width, g.thumb_h, g.width/2, background=fade(scroll.scrollbar_color, k))
end

"""
Borders are drawn inside the element's bounds, after its children so a child's
background can't cover them. When all four sides match they follow the corner
radii. Otherwise each side is drawn as its own straight edge. A side can be
`:solid`, `:dashed`, `:dotted` or `:double`.
"""
function draw_border(ctx, ui::ConcreteRect)
  (;border, radius) = ui.from
  sides = (border.top, border.right, border.bottom, border.left)
  all(isempty, sides) && return
  side = border.top
  if all(==(side), sides)
    bw = side.width
    # A line `width` wide that runs round the box `inset` from its edge
    ring(inset, width) = begin
      p = outline(ui, -inset)
      stroke_path(ctx, p, side, width)
      Skia.sk_path_delete(p)
    end
    if side.style == BorderStyle.double
      ring(bw / 6, bw / 3)
      ring(5bw / 6, bw / 3)
    elseif side.style == BorderStyle.solid && even(radius)
      rounded_rectangle(ctx, ui.origin .+ bw/2, ui.size .- bw, max(0px, radius.tl - bw/2), color=side.color, stroke_width=bw)
    else
      ring(bw / 2, bw)
    end
  else
    (;left, top, width, height) = ui
    edge(x, y, w, h, side) = begin
      isempty(side) && return
      side.style == BorderStyle.solid && return rounded_rectangle(ctx, x, y, w, h, 0px, background=side.color)
      # A line along the middle of the side
      w > h ? stroke_line(ctx, (x, y + h/2), (x + w, y + h/2), side) : stroke_line(ctx, (x + w/2, y), (x + w/2, y + h), side)
    end
    edge(left, top, width, border.top.width, border.top)
    edge(left, top + height - border.bottom.width, width, border.bottom.width, border.bottom)
    edge(left, top, border.left.width, height, border.left)
    edge(left + width - border.right.width, top, border.right.width, height, border.right)
  end
end

const sampling = Skia.sk_sampling_options_t(0, false, Skia.sk_cubic_resampler_t(0f0, 0f0),
                                            Skia.SK_FILTER_MODE_LINEAR, Skia.SK_MIPMAP_MODE_LINEAR)

"Draw an Image's pixels stretched over its box, clipped to its corner radius"
function draw_image(ctx, ui::ConcreteRect, img::Image)
  isempty(img.src) && return
  src = image_source(img.src)
  srcrect = Ref(Skia.sk_rect_t(0f0, 0f0, Float32(src.width), Float32(src.height)))
  dst = Ref(Skia.sk_rect_t(flt(ui.left), flt(ui.top), flt(ui.left + ui.width), flt(ui.top + ui.height)))
  opts = Ref(sampling)
  Skia.sk_canvas_save(ctx)
  (;tl, tr, br, bl) = img.radius
  if max(tl, tr, br, bl) > 0px
    p = outline(ui)
    Skia.sk_canvas_clip_path_with_operation(ctx, p, Skia.SK_CLIP_OP_INTERSECT, true)
    Skia.sk_path_delete(p)
  end
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_canvas_draw_image_rect(ctx, src.raw, srcrect, dst, opts, paint, Skia.SRC_RECT_CONSTRAINT_FAST)
  Skia.sk_paint_delete(paint)
  Skia.sk_canvas_restore(ctx)
end

"The centre of a Wedge's box and the radius of the biggest circle that fits in it"
wedge_circle(ui::ConcreteRect) = begin
  (;padding) = ui.from
  w, h = ui.width - padding.width, ui.height - padding.height
  (ui.left + padding.left + w/2, ui.top + padding.top + h/2, min(w, h)/2)
end

"A Skia path around a slice of a ring in a circle of radius `r`. `inner` and `outer` are fractions of `r`. Angles are clockwise from 12 o'clock."
function wedge_path(cx, cy, r, inner, outer, start, sweep)
  r0, r1 = inner * r, outer * r
  p = Skia.sk_path_new()
  oval(r) = Ref(Skia.sk_rect_t(flt(cx - r), flt(cy - r), flt(cx + r), flt(cy + r)))
  if sweep >= 360
    Skia.sk_path_add_circle(p, flt(cx), flt(cy), flt(r1), Skia.SK_PATH_DIRECTION_CW)
    r0 > 0px && Skia.sk_path_add_circle(p, flt(cx), flt(cy), flt(r0), Skia.SK_PATH_DIRECTION_CCW)
  else
    # Skia measures angles from 3 o'clock
    a, s = Float32(start - 90), Float32(sweep)
    Skia.sk_path_arc_to_with_oval(p, oval(r1), a, s, true)
    if r0 > 0px
      Skia.sk_path_arc_to_with_oval(p, oval(r0), a + s, -s, false)
    else
      Skia.sk_path_line_to(p, flt(cx), flt(cy))
    end
    Skia.sk_path_close(p)
  end
  p
end

function draw_wedge(ctx, ui::ConcreteRect, w::Wedge)
  p = outline(ui)
  if alpha(w.background.color) > 0
    with_fill_paint(w.background.color, true) do paint
      Skia.sk_canvas_draw_path(ctx, p, paint)
    end
  end
  isempty(w.border.top) || stroke_path(ctx, p, w.border.top)
  Skia.sk_path_delete(p)
end

"True when `pos`, which is inside `ui`'s box, is on the shape that `from` draws there"
on_shape(from, ui, pos) = true
on_shape(w::Wedge, ui::ConcreteRect, (x, y)) = begin
  cx, cy, r = wedge_circle(ui)
  # As fractions of the radius, like `inner` and `outer`
  dx, dy = (x - cx) / r, (y - cy) / r
  w.inner <= hypot(dx, dy) <= w.outer || return false
  w.sweep >= 360 || mod(atand(dx, -dy) - w.start, 360) <= w.sweep
end

function draw_children(ctx, ui::ConcreteRect)
  for child in ui.children
    # A child that's above the rest waits until the rest is drawn, out of the clip that it's in now
    if is_above(child)
      list = above_list(ctx)
      list === nothing || (push!(list, child); continue)
    end
    quick_reject(ctx, child) && continue
    draw(ctx, child.size, child)
  end
end

"True when a container is drawn turned, grown or faded: see `Container`"
transformed(c::Container) = c.rotate != 0 || c.scale != 1 || c.opacity < 1
transformed(_) = false

"True for a rectangle whose container says `above`: see `Container`"
is_above(ui::ConcreteRect) = ui.from isa Container && ui.from.above
is_above(_) = false

"""
For each canvas that a task is drawing on, the rectangles that are above the
rest, which wait until the rest is drawn. The first `draw` on a canvas draws
them at its end, in the order they came.
"""
above_stack() = get!(() -> Tuple{Any,Vector{ConcreteRect}}[], task_local_storage(), :ui_above)::Vector{Tuple{Any,Vector{ConcreteRect}}}

"The list of rectangles above the rest on the canvas `ctx`, or nothing when no `draw` on it keeps one"
above_list(ctx) = begin
  stack = above_stack()
  isempty(stack) || last(stack)[1] !== ctx ? nothing : last(stack)[2]
end

draw(ctx, size, ui::ConcreteRect) = begin
  stack = above_stack()
  (isempty(stack) || last(stack)[1] !== ctx) || return draw_here(ctx, size, ui)
  list = ConcreteRect[]
  push!(stack, (ctx, list))
  try
    draw_here(ctx, size, ui)
    # One above the rest can have another in it, which goes on the end of the list
    i = 0
    while i < length(list)
      i += 1
      quick_reject(ctx, list[i]) || draw_here(ctx, list[i].size, list[i])
    end
  finally
    pop!(stack)
  end
  nothing
end

"Draw a container where it was laid out, turned, grown and faded as it says"
draw_here(ctx, size, ui::ConcreteRect) = begin
  from = ui.from
  transformed(from) || return draw_rect(ctx, size, ui)
  from.opacity <= 0 && return nothing
  saved = Skia.sk_canvas_get_save_count(ctx)
  Skia.sk_canvas_save(ctx)
  ox, oy = flt(ui.left + ui.width * from.origin[1]), flt(ui.top + ui.height * from.origin[2])
  Skia.sk_canvas_translate(ctx, ox, oy)
  from.rotate == 0 || Skia.sk_canvas_rotate_radians(ctx, Float32(deg2rad(from.rotate)))
  from.scale == 1 || Skia.sk_canvas_scale(ctx, Float32(from.scale), Float32(from.scale))
  Skia.sk_canvas_translate(ctx, -ox, -oy)
  # The container and all that's in it are drawn as one picture, which is then laid on the canvas faded
  from.opacity < 1 && Skia.sk_canvas_save_layer_alpha(ctx, C_NULL, UInt8(round(255 * from.opacity)))
  try
    draw_rect(ctx, size, ui)
  finally
    Skia.sk_canvas_restore_to_count(ctx, saved)
  end
end

"Optional scoped hooks called before and after drawing a container whose `from.from` is `source`."
draw_enter(ctx, ui::ConcreteRect, source) = nothing
draw_exit(ctx, ui::ConcreteRect, source, saved) = nothing

"Draw a container and what's in it where it was laid out"
draw_rect(ctx, size, ui::ConcreteRect) = begin
  src = ui.from.from
  saved = src === nothing ? nothing : draw_enter(ctx, ui, src)
  if saved === nothing
    draw_rect_body(ctx, size, ui)
  else
    try
      draw_rect_body(ctx, size, ui)
    finally
      draw_exit(ctx, ui, src, saved)
    end
  end
end

draw_rect_body(ctx, size, ui::ConcreteRect) = begin
  from = ui.from
  (;background, radius) = from
  sunk = from.shadow.inset && !isempty(from.shadow)
  isempty(from.shadow) || sunk || draw_shadow(ctx, ui, from.shadow)
  if from isa Wedge
    draw_wedge(ctx, ui, from)
  elseif alpha(background.color) > 0
    if even(radius)
      rounded_rectangle(ctx, ui.origin, ui.size, radius.tl, background=background.color)
    else
      shape = outline(ui)
      fill_path(ctx, shape, background.color)
      Skia.sk_path_delete(shape)
    end
  end
  from isa Image && draw_image(ctx, ui, from)
  sunk && draw_inset_shadow(ctx, ui, from.shadow)
  if from isa Scroll
    with_clip(() -> draw_children(ctx, ui), ctx, ui.left, ui.top, ui.width, ui.height)
  elseif from.clip
    with_clip(ctx, ui.left, ui.top, ui.width, ui.height) do
      draw_children(ctx, ui)
      draw_between(ctx, ui)
    end
  elseif from.clip_x
    # Cut off at the left and right edges only
    with_clip(ctx, ui.left, ui.top - 10000px, ui.width, ui.height + 20000px) do
      draw_children(ctx, ui)
      draw_between(ctx, ui)
    end
  else
    draw_children(ctx, ui)
    draw_between(ctx, ui)
  end
  from isa Wedge || draw_border(ctx, ui)
  from isa Scroll && draw_scrollbar(ctx, ui, from)
  from.from !== nothing && draw(ctx, size, ui, from.from)
end

draw(ctx, size, ui::ConcreteRect, source) = nothing

draw(ctx, _, ui::ConcreteText) = begin
  f = font(ui.from)
  caph = px(font_metrics(f).capHeight)                   # match Specific's layout sizing
  leading = absolute(ui.from.lineheight, ui.from.size)   # spacing between subsequent baselines
  align = ui.from.align
  for (i, line) in enumerate(ui.lines)
    s = String(line)
    x = ui.left
    if align != TextAlign.Left
      # Use Skia's tight visual bounds so glyphs with uneven side bearings
      # (e.g. "1") visually centre rather than centring their advance box.
      b = text_bounds(f, s)
      visual_w = px(b.right - b.left)
      slack = ui.width - visual_w
      offset = align == TextAlign.Center ? slack/2 : slack
      x += offset - px(b.left)
    end
    y = ui.top + caph + (i - 1) * leading
    text(ctx, (x, y), f, ui.from.color, s)
  end
end

"Offset all positions in a ConcreteUI tree"
offset!(ui::ConcreteRect, dx::px, dy::px) = begin
  ui.left += dx
  ui.top += dy
  for child in ui.children
    offset!(child, dx, dy)
  end
end
offset!(ui::ConcreteText, dx::px, dy::px) = begin
  ui.left += dx
  ui.top += dy
end

# --- popups ------------------------------------------------------------------
#
# A popup floats over the app: a menu, a tooltip, a list of suggestions. What it
# shows is an ordinary node. It's laid out, drawn and given events the way the
# app's own nodes are, so a component in a popup works as it does anywhere else.

@def mutable struct Popup
  key::Symbol = :popup
  content::Any = nothing                       # a semantic node, or a layout
  anchor::NTuple{4,px} = (0px, 0px, 0px, 0px)  # the rectangle it's put beside: left, top, width, height
  target::Any = nothing                        # the node that the anchor follows, or nothing for an anchor that stays where it is
  placement::Symbol = :below
  gap::px = 0px
  width::Union{Nothing,px} = nothing
  input::Bool = true
  modal::Bool = true
  onaway::Any = nothing     # what a click outside a popup that isn't modal, and outside its anchor, calls
  onclose::Any = nothing
  theme::Theme = theme()
  scene::Union{Nothing,ConcreteRect} = nothing   # where its last layout put it
end

const _popups = Dict{UInt, Vector{Popup}}()

"The popups a window is showing, in the order they opened"
popups(w) = get(_popups, objectid(w), ())

"A length in px, from a plain number or from a length in any unit"
inpx(x) = x isa px ? x : x isa Union{Integer,AbstractFloat} ? px(x) : convert(px, x)

"An anchor as a rectangle: left, top, width, height. A place is a rectangle with no size."
box(r::ConcreteRect) = (r.left, r.top, r.width, r.height)
box(r::NTuple{4,Any}) = (inpx(r[1]), inpx(r[2]), inpx(r[3]), inpx(r[4]))
box(r::Union{Tuple{Any,Any},Vec2}) = (inpx(r[1]), inpx(r[2]), 0px, 0px)

"""
Show `content` floating over the app in `window`. `content` is a semantic node
or a layout. It gets clicks, mouse moves and key presses like any other node,
and key presses go to it before they go to the node that has the keyboard. A
click outside it, or Escape, closes it and calls `onclose()`. When one popup
opens another, as a form does with a field's list, a click in the form closes
the list and goes on to what's under it. A click on what the list hangs off only
closes the list.

`anchor` is what it's put beside: a place `(x, y)`, a rectangle
`(left, top, width, height)`, what `rect(node)` returns, or a node. Without one
it's put at the mouse. A popup beside a node follows the node when it moves, as
it does when the page it's on scrolls. It closes, and calls `onclose()`, when
the node goes out of sight. `placement` says where:

- `:below`: under the anchor, with their left edges in line. A menu goes here.
- `:below_end`: under the anchor, with their right edges in line, for a menu
  from something at the right of a window.
- `:bottom`, `:top`, `:left`, `:right`: on that side of the anchor, centred on it.

`width` lays it out that wide. Without it, it's as wide as its content.
`input=false` makes it something to look at only, like a tooltip: the mouse
goes through it and it never closes by itself. `modal=false` makes it a list
that goes with a text field, like the things that a search found: it takes the
mouse while the mouse is over it, and no more. The keys still go to the node
that has the keyboard, a click outside it goes to the app, and the app closes
it with `close_popup!`. `onaway()` is called for a click outside such a list and
outside its anchor, before the click goes where it's going, so the app can close
the list then. A window shows one popup for each `key`, so a new one
takes the place of the last one with its `key`.

    onkey(b::MoreButton, e::KeyPress{Keys.mouse_left}) = popup!(e.window, Settings(), anchor=rect(b), gap=4px)
"""
popup!(window, @nospecialize(content); @nospecialize(anchor=window.mouse), placement=:below, gap=0px, width=nothing, key=:popup, input=true, modal=true,
       @nospecialize(onclose=nothing), @nospecialize(onaway=nothing), theme=theme()) = begin
  close_popup!(window, key)
  # A node of its own finds its window through a root, as the app's nodes do
  content isa UITree && content.parent === nothing && Root(content, window=window)
  target = anchor isa SemanticUI ? anchor : nothing
  if target !== nothing
    r = rect(target)
    anchor = r === nothing ? (0px, 0px) : r
  end
  popup = Popup(key=key, content=content, anchor=box(anchor), target=target, placement=placement, gap=gap, width=width,
                input=input, modal=modal, onclose=onclose, onaway=onaway, theme=theme)
  push!(get!(Vector{Popup}, _popups, objectid(window)), popup)
  popup
end

"Take away the popup that was shown with `key`. Its `onclose` isn't called: that's for when the user closes it."
close_popup!(window, key::Symbol=:popup) = begin
  list = get(_popups, objectid(window), nothing)
  list === nothing || filter!(p -> p.key != key, list)
  nothing
end

"Close a popup because the user clicked outside it or pressed Escape, and tell it so"
dismiss!(window, popup::Popup) = begin
  filter!(p -> p !== popup, _popups[objectid(window)])
  popup.onclose === nothing || popup.onclose()
  nothing
end

"True when `pos` is in the rectangle `(left, top, width, height)`"
in_box((left, top, w, h), pos) = left <= pos[1] <= left + w && top <= pos[2] <= top + h

"Tell each popup that isn't modal about a click outside it and its anchor, when it asked to know"
tell_away!(w, pos) = for p in collect(popups(w))
  p.onaway === nothing || p.modal || p.scene === nothing || inside(p.scene, pos) || in_box(p.anchor, pos) || p.onaway()
end

"""
Close the modal popups that opened over `popup`, because the user clicked in
`popup`: a field's list over the form that the field is in. Returns true when
the click is on what one of them hangs off, which is a click to close it and no
more.
"""
close_over!(w, popup::Popup, pos) = begin
  popup.modal || return false   # a list that goes with a field, or a message, isn't what opened them
  ps = collect(popups(w))
  i = findfirst(p -> p === popup, ps)
  over = filter(p -> p.input && p.modal, ps[i+1:end])
  for p in over
    dismiss!(w, p)
    # The keyboard isn't left in a field of a popup that's gone
    if popup.content isa UITree && w.focus !== nothing && within(w.focus, p.content)
      focus(popup.content)
    end
  end
  any(p -> in_box(p.anchor, pos), over)
end

"True when `node` is `top` or under it"
within(node, top) = begin
  while node !== nothing
    node === top && return true
    node = hasproperty(node, :parent) ? node.parent : nothing
  end
  false
end

"True when the middle of `node`, which `r` is the rectangle of, is in sight: nothing covers it and it isn't scrolled away"
insight(scene::ConcreteRect, node, r::ConcreteRect) = begin
  hit = hittest(scene, Vec2{px}(r.left + r.width / 2, r.top + r.height / 2))
  while hit !== nothing
    (hit === node || same(hit, node)) && return true
    hit = semantic_parent(hit)
  end
  false
end

"""
Move each popup that's beside a node to where the node is in `scene`, the
layout of this frame. A popup whose node is gone or out of sight closes.
"""
follow!(w, scene::ConcreteRect) = begin
  ps = popups(w)
  isempty(ps) && return
  tracked = [p for p in ps if p.target !== nothing]
  isempty(tracked) && return
  id = objectid(w)
  for popup in tracked
    r = rect(popup.target)
    if r === nothing || !insight(scene, popup.target, r)
      dismiss!(w, popup)
      # What opened it may draw itself another way now that it's closed
      _soon[id] = 0.0
    else
      popup.anchor = box(r)
    end
  end
  # These rectangles were looked up before the popups were put in place, so look them up again when next asked
  mark_rects_dirty!(id)
end

const other_side = Dict(:bottom => :top, :top => :bottom, :left => :right, :right => :left)

"""
Tell a popup's content which side of its anchor it's on: `:bottom`, `:top`,
`:left`, `:right`, `:below` or `:below_end`. A tooltip points its arrow from there. Your own
popup can do the same with a method for its node: `placed!(list::Suggestions, side) = (list.side = side)`.
"""
placed!(content, side) = nothing

"""
Lay a popup out and put it beside its anchor, inside a window of `size`. One
that has no room on its side of the anchor goes on the other side, when it has
room there. Then it moves along the anchor until it's inside the window.
"""
place!(popup::Popup, size) = begin
  geo = with_theme(() -> convert(GeometricUI, popup.content), popup.theme)
  ui = describe(geo, (something(popup.width, 9999px), 9999px))
  left, top, w, h = popup.anchor
  gap = popup.gap
  side = popup.placement
  room(side) = side == :bottom ? size[2] - top - h - gap : side == :top ? top - gap :
               side == :right  ? size[1] - left - w - gap : left - gap
  if haskey(other_side, side)
    need = side in (:top, :bottom) ? ui.height : ui.width
    room(side) < need <= room(other_side[side]) && (side = other_side[side])
  end
  x, y = side == :below  ? (left, top + h + gap) :
         side == :below_end ? (left + w - ui.width, top + h + gap) :
         side == :bottom ? (left + w/2 - ui.width/2, top + h + gap) :
         side == :top    ? (left + w/2 - ui.width/2, top - ui.height - gap) :
         side == :right  ? (left + w + gap, top + h/2 - ui.height/2) :
         side == :left   ? (left - ui.width - gap, top + h/2 - ui.height/2) :
                           error("unknown placement: $(popup.placement)")
  # One that's above or below its anchor moves in from the sides of the window. One that's too wide starts at the left.
  if side in (:below, :below_end, :bottom, :top)
    x = clamp(x, 4px, max(4px, size[1] - ui.width - 4px))
  else
    y = clamp(y, 4px, max(4px, size[2] - ui.height - 4px))
  end
  # A menu that would run off the bottom of the window moves up
  side in (:below, :below_end) && (y = clamp(y, min(y, 4px), max(4px, size[2] - ui.height - 4px)))
  placed!(popup.content, side)
  offset!(ui, x, y)
  popup.scene = ui
end

"The popup that takes the mouse at `pos`: the one on top of those under it"
popup_at(w, pos) = begin
  for popup in Iterators.reverse(popups(w))
    popup.input && popup.scene !== nothing && inside(popup.scene, pos) && return popup
  end
  nothing
end

"The popup that key presses go to first, and that a click outside closes: the last one opened that takes input and is modal"
key_popup(w) = begin
  for popup in Iterators.reverse(popups(w))
    popup.input && popup.modal && return popup
  end
  nothing
end

# --- menus -------------------------------------------------------------------

"""
A list of choices that floats over the app. `show_menu!` makes one. The mouse
or the up and down arrows highlight a choice, and a click or Return picks it.
"""
@def mutable struct MenuList <: SemanticUI
  items::Vector{String} = String[]
  onselect::Any = nothing
  item_height::px = 32px
  dividers::Bool = false
  lift::Float64 = 1.0
  families::Vector{String} = String[]   # the font of each item, like each font's own in a font picker. Empty uses the theme's.
  room::px = 0px           # how tall it can be. A menu with more items than fit scrolls. 0 is as tall as its items.
  scroll::Any = nothing    # the Scroll of a menu that scrolls, from its last frame
  active::Int = 0          # the item that's highlighted, or 0
  by_mouse::Bool = false   # the mouse highlighted it, so it's plain again when the mouse leaves
end

"One choice in a `MenuList`"
@def mutable struct MenuRow <: SemanticUI
  list::Any = nothing
  index::Int = 0
end

"The item that shows as highlighted, or 0"
highlighted(list::MenuList) = list.by_mouse && !ishovered(list) ? 0 : list.active

describe(list::MenuList) = begin
  t = theme(list)
  # A faint shadow, so that the menu's own border still marks its edge. A bigger `lift` makes it darker, wider and lower.
  column = Column(width(grow=GrowType.Grow), radius(6px), background(t.surface), border(1px, :solid, t.line),
                  shadow(0px, 2px * list.lift, (5 + 5list.lift) * 1px, RGBA(0, 0, 0, clamp(0.05 + 0.05list.lift, 0, 0.5))))
  rows = [MenuRow(list=list, index=i) for i in eachindex(list.items)]
  # A menu with more items than it has room for shows some of them, and scrolls to the rest
  if list.room > 0px && list.item_height * length(rows) + 2px > list.room
    list.scroll = Scroll(width(grow=GrowType.Grow), height(list.room - 2px), key=:items,
                         Column(width(grow=GrowType.Grow), rows...))
    list.dividers && mixin!(list.scroll.firstchild, border(1px, :solid, fade(t.line, 0.6), between=true)[:between])
    return mixin!(column, list.scroll)
  end
  list.scroll = nothing
  list.dividers && mixin!(column, border(1px, :solid, fade(t.line, 0.6), between=true)[:between])
  foreach(row -> mixin!(column, row), rows)
  column
end

describe(row::MenuRow) = begin
  list = row.list
  t = theme(row)
  k = scale(t)
  inset = 4px * k   # between the highlight of an item and the edges of the item, the same on every side
  # The words of an item that's too wide for the menu stop at its edge
  item = Row(width(grow=GrowType.Grow), height(grow=GrowType.Grow), radius(4px), padding(0px, 0px, 0px, 14px * k - inset), clip_x=true,
             Box(offset_y=-1px * k, Text(list.items[row.index]; size=sized(13pt, t), wrap=WrapMode.none,
                                         family_of(list.families, row.index, t)...)))
  row.index == highlighted(list) && mixin!(item, background(t.select))
  Row(width(grow=GrowType.Grow), height(list.item_height), padding(inset), item)
end

"The font of item `i`, as a keyword for `Text`, when a list of fonts gives it one"
family_of(families, i, t) = i <= length(families) && !isempty(families[i]) ? (family=families[i],) : ()

"Pick item `i`: close the menu, then tell `onselect`"
choose!(list::MenuList, i::Int) = begin
  w = window_of(list)
  w === nothing || close_popup!(w, :menu)
  list.onselect === nothing || list.onselect(i)
  nothing
end

"Move the highlight up or down by one item. It goes round from the last item to the first."
step!(list::MenuList, by::Int) = begin
  n = length(list.items)
  n == 0 && return
  at = highlighted(list)
  list.active = at == 0 ? (by > 0 ? 1 : n) : mod1(at + by, n)
  list.by_mouse = false
  # In a menu that scrolls, the item stays in sight
  list.scroll === nothing || scroll_into_view!(list.scroll, list.item_height * (list.active - 1), list.item_height * list.active)
  nothing
end

cursor(::MenuRow) = :hand
onmouse(row::MenuRow, ::MouseMove) = (row.list.active = row.index; row.list.by_mouse = true; nothing)
onkey(row::MenuRow, ::KeyPress{Keys.mouse_left}) = (choose!(row.list, row.index); handled)
onkey(list::MenuList, ::KeyPress{Keys.down}) = (step!(list, 1); handled)
onkey(list::MenuList, ::KeyPress{Keys.up}) = (step!(list, -1); handled)
onkey(list::MenuList, ::KeyPress{Keys.enter}) = (i = highlighted(list); i > 0 && choose!(list, i); handled)

"""
Show a floating menu in a window, with its top left corner at `(x, y)`. When an
item is picked, `onselect` is called with its place in `items`. It's called
with 0 when the menu closes with nothing picked: after a click outside it, or
Escape. The up and down arrows move the highlight and Return picks.

Its text is the size the theme asks for, so give it an `item_height` that
fits: 32px with the usual size. `dividers=true` draws a faint line between
each item and the next. `families` gives each item a font of its own, like
the font itself for each name in a font picker. `lift` is how high the menu seems to float: a bigger
number gives it a darker, wider shadow.

`under` is a node to hang the menu from, `gap` under its bottom edge, in place
of `(x, y)`. The menu then follows the node when it moves, as it does when the
page it's on scrolls, and closes when the node goes out of sight.

A menu that's taller than the window shows as many items as fit, and scrolls
to the rest. It hangs under its node when a few items fit there, and goes
above it when they don't and there's more room above.
"""
show_menu!(window, items::Vector{String}, x, y, w; item_height=32px, @nospecialize(onselect=nothing), theme=theme(), dividers=false, lift=1.0,
           @nospecialize(under=nothing), gap=0px, families=String[]) = begin
  list = MenuList(items=items, onselect=onselect, item_height=item_height, dividers=dividers, lift=lift, families=families)
  r = under === nothing ? nothing : rect(under)
  _, top, _, high = r === nothing ? box((x, y, w, 0px)) : box(r)
  g = under === nothing ? 0px : gap
  placement = :below
  if item_height * length(items) + 2px > window.size[2] - 2MENU_EDGE
    below, above = window.size[2] - top - high - g - MENU_EDGE, top - g - MENU_EDGE
    # It hangs down when it has room there for a few items, as a menu is expected to
    placement, list.room = below >= above || below >= MENU_FEW * item_height ? (:below, below) : (:top, above)
  end
  popup!(window, list, anchor=under === nothing ? (x, y, w, 0px) : under, gap=g, width=w, key=:menu, theme=theme,
         placement=placement, onclose=() -> onselect === nothing || onselect(0))
end

const MENU_EDGE = 4px   # the least room between a menu that scrolls and the top or bottom of its window
const MENU_FEW = 6      # a menu that scrolls goes under its node when this many of its items fit there

"Hide the floating menu"
hide_menu!(window) = close_popup!(window, :menu)

# --- tooltips ----------------------------------------------------------------

const bubble_colour = colorant"rgb(50,50,50)"
const ARROW = 5px   # how far a tooltip's arrow sticks out, and half how wide it is
const ARROW_BEND = 3px   # how round the corners are where a card's arrow meets its box
const TIP_BEND = 1.5px   # how round the tip of a card's arrow is

"""
A box with an arrow that points at what it's about. A tooltip is a dark one. A
popover, such as a colour picker that drops down from a swatch, is a card with
a line round it: give it the card's colour as `fill` and its edge's as `line`.
The line goes round the box and the arrow as one shape, and the arrow's base
curves into the box's edge. Its content draws no edge of its own, as a
ColorPicker with `card=false` doesn't.

    popup!(w, Bubble(content=ColorPicker(card=false), target=swatch, fill=t.surface, line=t.line, corner=8px, arrow=8px),
           anchor=swatch, placement=:bottom, gap=11px)
"""
@def mutable struct Bubble <: SemanticUI
  content::Any = nothing
  placement::Symbol = :bottom
  target::Any = (0px, 0px, 0px, 0px)   # what it points at: a rectangle, or a node that it follows
  fill::Colorant = bubble_colour       # the colour of the box and its arrow
  line::Union{Nothing,Colorant} = nothing   # the colour of a 1px line round the box and its arrow, or nothing for no line
  corner::px = 6px                     # how round the box's corners are
  arrow::px = ARROW                    # how far the arrow sticks out, and half how wide it is
  shade::Shadow = shadow(1px, 1px, 0px, RGBA(0, 0, 0, 0.15))
end

"The rectangle that the tooltip `b` points at, where it is in this frame"
target_box(b::Bubble) = begin
  b.target isa SemanticUI || return b.target
  r = rect(b.target)
  r === nothing ? (0px, 0px, 0px, 0px) : box(r)
end

placed!(b::Bubble, side) = (b.placement = side; nothing)

# A card's line is drawn round it and its arrow together (see `draw_card`). A border would take room in the box.
describe(b::Bubble) = Box(radius(b.corner), background(b.fill), b.shade, b.content)

"""
Where on the edge of the bubble `ui` the middle of its arrow is. It's in line
with the middle of the bubble's target, even when the bubble has moved in
from the edge of the window. It keeps clear of the rounded corners, and a
bubble that's too small for that has it in its middle.
"""
arrow_point(b::Bubble, ui) = begin
  (;left, top, width, height) = ui
  x, y, w, h = target_box(b)
  clear = b.corner + b.arrow + (b.line === nothing ? 0px : ARROW_BEND)
  mx, my = min(clear, width / 2), min(clear, height / 2)
  (clamp(x + w/2, left + mx, left + width - mx), clamp(y + h/2, top + my, top + height - my))
end

draw(ctx, size, ui::ConcreteRect, b::Bubble) = b.line === nothing ? draw_arrow(ctx, ui, b) : draw_card(ctx, ui, b)

"""
A tooltip's arrow: a triangle of its colour, out from the edge of its box. Its base goes
1px into the box. When the box's edge is between two pixels, the box covers half of the
pixel there and the arrow the other half, and the page showed through the pair of them.
"""
draw_arrow(ctx, ui, b::Bubble) = begin
  (;left, top, width, height) = ui
  a, d = b.arrow, 1px
  cx, cy = arrow_point(b, ui)
  path(ctx, close=true, background=b.fill) do p
    if b.placement == :bottom
      move_to(p, (cx - a, top + d)); line_to(p, (cx - a, top)); line_to(p, (cx, top - a)); line_to(p, (cx + a, top)); line_to(p, (cx + a, top + d))
    elseif b.placement == :top
      bottom = top + height
      move_to(p, (cx - a, bottom - d)); line_to(p, (cx - a, bottom)); line_to(p, (cx, bottom + a)); line_to(p, (cx + a, bottom)); line_to(p, (cx + a, bottom - d))
    elseif b.placement == :right
      move_to(p, (left + d, cy - a)); line_to(p, (left, cy - a)); line_to(p, (left - a, cy)); line_to(p, (left, cy + a)); line_to(p, (left + d, cy + a))
    else
      right = left + width
      move_to(p, (right - d, cy - a)); line_to(p, (right, cy - a)); line_to(p, (right + a, cy)); line_to(p, (right, cy + a)); line_to(p, (right - d, cy + a))
    end
  end
end

"""
A Skia path round the box `ui` of the card `b` and its arrow, as one shape, `inset` inside
their edge. The arrow's base curves into the box's edge, and its tip is a little round.
"""
card_outline(b::Bubble, ui, inset) = begin
  (;left, top, width, height) = ui
  l, t, r, d = left + inset, top + inset, left + width - inset, top + height - inset
  corner = max(0px, b.corner - inset)
  cx, cy = arrow_point(b, ui)
  p = Skia.sk_path_new()
  # A line toward `p1`, then a curve of `radius` round the corner at `p1` toward `p2`
  bend(p1, p2, radius) = Skia.sk_path_arc_to_with_points(p, flt(p1[1]), flt(p1[2]), flt(p2[1]), flt(p2[2]), flt(radius))
  # The arrow on the side that goes along `along` through `mid`, sticking out along `out`
  arrow(mid, along, out) = begin
    from, tip, to = mid .- along .* b.arrow, mid .+ out .* b.arrow, mid .+ along .* b.arrow
    bend(from, tip, ARROW_BEND); bend(tip, to, TIP_BEND); bend(to, to .+ along .* b.arrow, ARROW_BEND)
  end
  # Clockwise from the top left corner. The arrow is on the side of the box that faces what it points at.
  Skia.sk_path_move_to(p, flt(l + corner), flt(t))
  b.placement == :bottom && arrow((cx, t), (1, 0), (0, -1))
  bend((r, t), (r, d), corner)
  b.placement == :left && arrow((r, cy), (0, 1), (1, 0))
  bend((r, d), (l, d), corner)
  b.placement == :top && arrow((cx, d), (-1, 0), (0, 1))
  bend((l, d), (l, t), corner)
  b.placement == :right && arrow((l, cy), (0, -1), (-1, 0))
  bend((l, t), (l + corner, t), corner)
  Skia.sk_path_close(p)
  p
end

"""
A card's arrow, and one line round the card and its arrow together. The box's background
has filled the box already, so only the arrow is filled in, and the 1px of the box at its
base, as a tooltip's arrow is (see `draw_arrow`). It's clear of the rest of what's in the box.
"""
draw_card(ctx, ui, b::Bubble) = begin
  (;left, top, width, height) = ui
  cx, cy = arrow_point(b, ui)
  half, out = b.arrow + ARROW_BEND + 1px, b.arrow + 1px   # half how wide the arrow's base is with its bends, and how far it sticks out
  strip = b.placement == :bottom ? (cx - half, top - out, 2half, out + 1px) :
          b.placement == :top ? (cx - half, top + height - 1px, 2half, out + 1px) :
          b.placement == :right ? (left - out, cy - half, out + 1px, 2half) :
                                  (left + width - 1px, cy - half, out + 1px, 2half)
  shape = card_outline(b, ui, 0px)
  with_clip(() -> fill_path(ctx, shape, b.fill), ctx, strip...)
  Skia.sk_path_delete(shape)
  # The line runs along the middle of the edge's outer pixel, as a border's does
  edge = card_outline(b, ui, 0.5px)
  stroke_path(ctx, edge, BorderSide(1px, BorderStyle.solid, b.line))
  Skia.sk_path_delete(edge)
end

"""
Show a tooltip beside the rectangle at `(x, y)` that's `w` wide and `h` tall.
`content` is the layout to show in it. `placement` is the side of the
rectangle it goes on: `:bottom`, `:top`, `:left` or `:right`. The mouse goes
through a tooltip, and the next mouse move takes it away.
"""
show_tooltip!(window, content, x, y, w, h; placement=:bottom, gap=4px) =
  popup!(window, Bubble(content=content, placement=placement, target=box((x, y, w, h))), anchor=(x, y, w, h),
         placement=placement, gap=gap, key=:tooltip, input=false)

"""
Show a tooltip beside `node`. It goes where `node` is in each frame, so it's
in the right place when the node changes its size, as one can when the mouse
comes over it. It closes when the node goes out of sight.
"""
show_tooltip!(window, content, node::SemanticUI; placement=:bottom, gap=4px) =
  popup!(window, Bubble(content=content, placement=placement, target=node), anchor=node,
         placement=placement, gap=gap, key=:tooltip, input=false)

hide_tooltip!(window) = close_popup!(window, :tooltip)

Base.setproperty!(w::AbstractWindow, ::Field{:ui}, node::UITree) = begin
  Root(node, window=w)
  setfield!(w, :ui, node)
end

Window(child::UITree; kwargs...) = begin
  w = Window(; kwargs...)
  w.ui = child
  w
end

ui(window) = window.ui

const _scenes = Dict{UInt, ConcreteRect}()

"The layout a window last drew: the rectangle of its whole app, with a rectangle in it for each element. `nothing` before the first frame."
scene(w::AbstractWindow) = get(_scenes, objectid(w), nothing)

# Each window's list of where its last layout put each semantic node. It's kept
# across frames and only refilled (reusing the backing IdDict) when the scene
# tree or popups changed and `rect` is actually asked for.
mutable struct RectIndex
  dict::IdDict{SemanticUI,ConcreteRect}
  dirty::Bool
  has_popups::Bool
end

const _rects = Dict{UInt, RectIndex}()

mark_rects_dirty!(id::UInt) = begin
  ri = get(_rects, id, nothing)
  ri === nothing || (ri.dirty = true)
  nothing
end

index_rects!(index::IdDict{SemanticUI,ConcreteRect}, ui::ConcreteRect) = begin
  from = ui.from
  source = from isa GeometricUI ? from.from : nothing
  source isa SemanticUI && get!(index, source, ui)
  for child in ui.children
    child isa ConcreteRect && index_rects!(index, child)
  end
  index
end

"""
Where the last layout put `node`: the rectangle that its `describe` came out
as, with `left`, `top`, `width` and `height`, and the rectangles of its
geometry in `children`. It's `nothing` when `node` isn't in a window, or wasn't
in the last frame. Use it in an event handler to learn where a click landed in
the node, or where to put a menu:

    onkey(d::Dropdown, e::KeyPress{Keys.mouse_left}) = (r = rect(d); show_menu!(e.window, d.options, r.left, r.top + r.height, r.width))
"""
rect(node::SemanticUI) = begin
  w = window_of(node)
  w === nothing && return nothing
  ri = get!(_rects, objectid(w)) do
    RectIndex(IdDict{SemanticUI,ConcreteRect}(), true, false)
  end
  if ri.dirty
    empty!(ri.dict)
    s = scene(w)
    s === nothing || index_rects!(ri.dict, s)
    ps = popups(w)
    ri.has_popups = !isempty(ps)
    for popup in ps
      popup.scene === nothing || index_rects!(ri.dict, popup.scene)
    end
    ri.dirty = false
  end
  index = ri.dict
  found = get(index, node, nothing)
  (found !== nothing || getfield(node, :slot) == 0) && return found
  # `node` was made by a `describe` on an earlier frame. This frame's one is where it is now.
  for (other, r) in index
    same(other, node) && return r
  end
  nothing
end

# Each window keeps the layout it resolved last: the geometric tree it came from,
# the size, how many changes had been made to layouts by then, and the result.
# `frame` uses it again when the app returns the same geometric tree, the window
# is the same size and no layout has been changed since. Then only `position!`
# runs, to move what a Scroll has scrolled. An app whose `describe` makes a new
# geometric tree on each frame never has a layout to use again.
const _layout_cache = Dict{UInt, Tuple{UInt, Vec2{px}, Int, ConcreteRect}}()

"""
Forget the layout that was kept for a window. A window notices a change to a
layout by itself, so this is only for a change it can't see, like a font
registered under a name that's already in use.
"""
invalidate_layout!(w::AbstractWindow) = (delete!(_layout_cache, objectid(w)); epoch[] += 1; nothing)

scroll_offsets_unchanged(ws) = begin
  @inbounds for d in ws.dynamic
    d.kind == DYN_SCROLL || continue
    si = d.snap.scroll_info
    si === nothing && return false
    Float64(flt((d.ui.from::Scroll).offset)) == si[1] || return false
  end
  true
end

resolve_layout(geo::Container, size, window_id::UInt) = begin
  cached = get(_layout_cache, window_id, nothing)
  if cached !== nothing && cached[1] == objectid(geo) && cached[2] == size && cached[3] == edits[]
    cui = cached[4]
    ws = get(_snaps, window_id, nothing)
    (ws !== nothing && ws.scene === cui && scroll_offsets_unchanged(ws)) || position!(geo, cui)
    return cui
  end
  cui = describe(geo, size)
  _layout_cache[window_id] = (objectid(geo), size, edits[], cui)
  cui
end

# Tools like the layout inspector that share the window with the app. Each
# window can have one. The tool decides how much room the app gets, draws
# itself after the app, and sees input before the app does. What it draws
# with `draw_tool_under` goes under the window's popups, and what it draws
# with `draw_tool` goes over them.
const _tools = Dict{UInt, Any}()

"How much of the window `tool` leaves for the app"
app_size(tool, size) = size
"Draw `tool` over the app's `scene`, and over the window's popups"
draw_tool(ctx, window, tool, scene) = nothing
"Draw what `tool` shows on the app's `scene` that the window's popups should cover, like a mark on a part of the app"
draw_tool_under(ctx, window, tool, scene) = nothing
"Give `tool` first look at an input event. Return true if it used the event."
tool_input(tool, window, event) = false
"The mouse cursor that `tool` wants at the point `pos` of the window, as `cursor` gives for a node, or `nothing` to leave it to the app"
tool_cursor(tool, window, pos) = nothing
"True when `tool` will draw overlays on `window` in this frame. Tools that are attached permanently but idle can return `false` to allow dirty-rect repainting."
tool_draws(::Nothing, window) = false
tool_draws(tool, window) = true

"""
The size the app in `node`'s window is laid out at, or `nothing` when `node`
isn't shown in a window. Use it in `describe` to switch layouts by width.
"""
viewport(node::UITree) = begin
  w = window_of(node)
  w === nothing && return nothing
  app_size(get(_tools, objectid(w), nothing), w.size)
end

set_tool!(w::AbstractWindow, tool) = (_tools[objectid(w)] = tool; invalidate_layout!(w))
clear_tool!(w::AbstractWindow) = (delete!(_tools, objectid(w)); invalidate_layout!(w))
window_tool(w::AbstractWindow) = get(_tools, objectid(w), nothing)

# A window draws only when something happens to it. A node that changes with
# time, like one that animates, asks for the next frame on each frame until it
# stops changing. The window then wakes that soon, and when the node stops
# asking, it goes back to the wake it had.
#
# A node whose `draw` changes with time while its size stays the same, like a
# ring that turns, asks to be painted again instead: see `repaint_in!`. When
# the window wakes for that alone, it paints those nodes where the last frame
# put them, and doesn't describe or lay out anything.
const _soon = Dict{UInt, Float64}()
const _hurried = Dict{UInt, Tuple{Float64,Float64}}()   # the wake the window had, and the wake it was given
const _repaint = Dict{UInt, Vector{SemanticUI}}()       # the nodes that asked to be painted again
const _paint_soon = Dict{UInt, Float64}()               # how soon the first of them asked
const _turn_soon = Dict{UInt, Float64}()                # how soon the tasks of the main thread asked for a turn
const _turns = Dict{UInt, Float64}()                    # how often the last frame that described the window asked for turns
const _full_at = Dict{UInt, Float64}()                  # the `time()` when the window must be described again
const _started = Dict{UInt, Float64}()                  # the `time()` when its last frame started

"Ask the window that shows `node` to draw again within `seconds`"
redraw_in!(node::UITree, seconds) = begin
  # A `describe` that asks for another frame changes with time, so it can't be skipped on that frame
  timed!()
  w = window_of(node)
  w === nothing && return
  id = objectid(w)
  _soon[id] = min(get(_soon, id, Inf), Float64(seconds))
  nothing
end

"""
Ask the window that shows `node` to paint it again within `seconds`, where the
last frame put it. For a node whose `draw` changes with time while its size
stays the same, like a ring that turns. The window doesn't describe or lay out
anything for it, so this costs little. Call it from the node's `draw`, and the
node goes on changing for as long as the window shows it.
"""
repaint_in!(node::SemanticUI, seconds) = begin
  w = window_of(node)
  w === nothing && return
  id = objectid(w)
  asked = get!(() -> SemanticUI[], _repaint, id)
  any(n -> n === node, asked) || push!(asked, node)
  _paint_soon[id] = min(get(_paint_soon, id, Inf), Float64(seconds))
  nothing
end

"""
Wake the window that shows `node` within `seconds`, so that the tasks of the
main thread get a turn, as one that reads what another program prints needs.
The window draws nothing new for it unless the app says it's `outdated`. Asked
in `describe`, it goes on waking that often till a frame describes the window
again: the frames between only paint, and `describe` doesn't run in them.
"""
wake_in!(node::UITree, seconds) = begin
  # What the tasks change, the `describe` that asks reads, so it can't be skipped when the window is described
  timed!()
  w = window_of(node)
  w === nothing && return
  id = objectid(w)
  _turn_soon[id] = min(get(_turn_soon, id, Inf), Float64(seconds))
  nothing
end

"""
True when the app `ui` has changed in a way that its window doesn't show yet,
though no input came, and nothing asked for a frame or called `stale!`: as
when a task has read more of what another program prints. A window asks this
before a frame that would only paint what asked with `repaint_in!`, and when
it's true, it describes, lays out and draws all of itself.
"""
outdated(ui) = false

"""
Make the window wake as soon as a node asked it to in this frame, or give it
back its own wake. `painted` says the frame only painted again what asked to
be: what was asked of a frame before it still stands.
"""
hurry!(w::AbstractWindow, painted::Bool=false) = begin
  id = objectid(w)
  start = get(_started, id, time())
  soon = pop!(_soon, id, nothing)
  paint = pop!(_paint_soon, id, nothing)
  turn = pop!(_turn_soon, id, nothing)
  if painted
    kept = get(_turns, id, nothing)
    turn = turn === nothing ? kept : kept === nothing ? turn : min(turn, kept)
  else
    turn === nothing ? delete!(_turns, id) : (_turns[id] = turn)
  end
  last = get(_hurried, id, nothing)
  # The app may set the wake on each frame. If it didn't, the wake is still the one given last frame.
  had = last !== nothing && w.wake == last[2] ? last[1] : w.wake
  # When the window must next be described: the app's own wake, or what a node asked for
  full = painted ? get(_full_at, id, Inf) : had > 0 ? start + had : Inf
  soon === nothing || (full = min(full, start + soon))
  full == Inf ? delete!(_full_at, id) : (_full_at[id] = full)
  if soon !== nothing || paint !== nothing || turn !== nothing || painted && full < Inf
    next = min(full, paint === nothing ? Inf : start + paint, turn === nothing ? Inf : start + turn)
    # MiniFB reads a wake of 0 as "wait for input", so a node that asks for a frame at once gets one a moment later
    w.wake = max(next - start, 0.001)
    _hurried[id] = (had, w.wake)
  elseif last !== nothing
    delete!(_hurried, id)
    w.wake == last[2] && (w.wake = last[1])
  end
end

"How long each stage of a window's last frame took, in milliseconds"
@def mutable struct FrameStats
  describe::Float64 = 0.0
  layout::Float64 = 0.0
  draw::Float64 = 0.0
  elements::Int = 0
  dirty_rects::Int = -1
  dirty_area::Float64 = 1.0
  scroll_blitted::Bool = false
  painted::Bool = false   # it only painted again what asked with `repaint_in!`
end

const _stats = Dict{UInt, FrameStats}()

"Timings for the most recent frame drawn in `w`"
frame_stats(w::AbstractWindow) = get!(FrameStats, _stats, objectid(w))

count_elements(ui::ConcreteRect) = begin
  ui.elements > 0 && return ui.elements
  # A loop rather than `sum`, so a trimmed app only needs the count_elements methods
  n = 1
  for child in ui.children
    n += count_elements(child)
  end
  n
end
count_elements(::ConcreteUI) = 1

# --- dirty-rect scene diffing and scroll-blit planning -----------------------

const Rect4 = NTuple{4,Float64}

mutable struct NodeSnap
  bounds::Rect4       # effective visual bounds (clipped to ancestor clips)
  rect::Rect4         # layout rect (left, top, width, height)
  self_sig::UInt      # hash of this node's own visual properties (excluding Scroll offset/scrollbar)
  tree_sig::UInt      # subtree visual hash, or 0 if any node inside has custom_key === :always
  rel_sig::UInt       # translation-invariant subtree visual hash (for O(1) scroll-blit matching), or 0 if :always
  transparent::Bool   # true if container paints nothing of its own (no bg, border, shadow, image, wedge, custom draw)
  cacheable::Bool     # true if subtree has no custom-draw/Scroll/Image nodes and can be reused O(1) when ConcreteRect is reused
  unseen::Bool        # true if it's out of sight, so nothing is kept of what's in it: see `out_of_sight`
  custom_key::Any     # paint_key result (:always, value, or nothing)
  scroll_info::Union{Nothing,Tuple{Float64,Float64,Float64,Bool,UInt}}  # (offset, content_h, viewport, bar_vis, bar_sig)
  children::Vector{NodeSnap}
end

const EMPTY_SNAPS = NodeSnap[]
const EMPTY_RECTS = Rect4[]
const SnapCache = IdDict{ConcreteUI,Tuple{Rect4,NodeSnap,Bool,Bool}}

const DYN_CUSTOM = UInt8(1)
const DYN_SCROLL = UInt8(2)
const DYN_IMAGE = UInt8(3)

struct DynamicNode
  kind::UInt8
  ui::ConcreteRect
  snap::NodeSnap
  clip::Rect4
  paint_bounds::Union{Nothing,Rect4}
end

# What a popup looked like on the last frame. `plain` is false when something in it is turned, scaled or
# above the rest, and so can paint outside of the bounds that are kept for it.
struct PopupSnap
  popup::Popup
  root::NodeSnap
  dynamic::Vector{DynamicNode}
  plain::Bool
end

# The scrolls whose pixels can be moved, or nothing while a popup is over the app: its pixels would move too
const ScrollBlits = Vector{Tuple{ConcreteRect,NTuple{6,Float64}}}

mutable struct WindowSnap
  size::Tuple{Float64,Float64}
  popups::Vector{PopupSnap}
  had_tool::Bool
  has_above::Bool
  has_transform::Bool
  scene::ConcreteRect
  elements::Int
  fast_mutated::Bool
  dynamic::Vector{DynamicNode}
  root::NodeSnap
  cache::SnapCache
  spare::SnapCache
end

const _snaps = Dict{UInt,WindowSnap}()
const _empty_snap_cache = SnapCache()

@inline intersect_rect(a::Rect4, b::Rect4)::Rect4 = begin
  x0 = max(a[1], b[1])
  y0 = max(a[2], b[2])
  x1 = min(a[1] + a[3], b[1] + b[3])
  y1 = min(a[2] + a[4], b[2] + b[4])
  (x0, y0, max(0.0, x1 - x0), max(0.0, y1 - y0))
end

@inline expand_rect(r::Rect4, pad::Float64)::Rect4 =
  (r[3] <= 0.0 || r[4] <= 0.0) ? r : (r[1] - pad, r[2] - pad, r[3] + 2pad, r[4] + 2pad)

@inline union_rect(a::Rect4, b::Rect4)::Rect4 = begin
  x0 = min(a[1], b[1])
  y0 = min(a[2], b[2])
  x1 = max(a[1] + a[3], b[1] + b[3])
  y1 = max(a[2] + a[4], b[2] + b[4])
  (x0, y0, x1 - x0, y1 - y0)
end

@inline rects_overlap(a::Rect4, b::Rect4, pad::Float64=2.0) =
  a[1] - pad <= b[1] + b[3] && b[1] - pad <= a[1] + a[3] &&
  a[2] - pad <= b[2] + b[4] && b[2] - pad <= a[2] + a[4]

@inline qpx(x::Float64) = round(Int64, x * 64.0)

@inline hash_side(s::BorderSide, h::UInt) =
  isempty(s) ? h : hash(s.width, hash(s.style, hash(sk_color(s.color), h)))

@inline hash_container_style(from::Container) = begin
  bg = sk_color(from.background.color)
  h = hash(bg, hash(from.opacity, hash(from.clip, hash(from.clip_x, hash(from.above)))))
  b = from.border
  if !(isempty(b.top) && isempty(b.right) && isempty(b.bottom) && isempty(b.left) && isempty(b.between))
    h = hash_side(b.top, hash_side(b.right, hash_side(b.bottom, hash_side(b.left, hash_side(b.between, h)))))
  end
  rad = from.radius
  if rad.tl != 0px || rad.tr != 0px || rad.br != 0px || rad.bl != 0px
    h = hash(rad.tl, hash(rad.tr, hash(rad.br, hash(rad.bl, h))))
  end
  sh = from.shadow
  if !isempty(sh)
    h = hash(sh.x, hash(sh.y, hash(sh.blur, hash(sh.spread, hash(sk_color(sh.color), hash(sh.inset, h))))))
  end
  h
end

snap_text(ui::ConcreteText, clip::Rect4) = begin
  f = ui.from
  r = (Float64(flt(ui.left)), Float64(flt(ui.top)), Float64(flt(ui.width)), Float64(flt(ui.height)))
  # Expand slightly for glyph overhang/antialiasing
  b = intersect_rect((r[1] - 2.0, r[2] - 2.0, r[3] + 4.0, r[4] + 4.0), clip)
  h = hash(ui.lines, hash(f.size, hash(f.family, hash(f.subfamily, hash(sk_color(f.color), hash(f.align, hash(f.lineheight)))))))
  th = hash(b, hash(r, h))
  th == UInt(0) && (th = UInt(1))
  rh = hash(qpx(r[3]), hash(qpx(r[4]), h))
  rh == UInt(0) && (rh = UInt(1))
  (NodeSnap(b, r, h, th, rh, false, true, false, nothing, nothing, EMPTY_SNAPS), false, false)
end

# How far outside its clip a node has to be, past its shadow, to be out of sight. Skia blends the pixels along an edge.
const SIGHT_EDGE = 4.0

"""
True when `draw` leaves out `ui` and all that's in it, because all of it is outside `clip`: see
`quick_reject`. A node that draws itself, or that has something above the rest or a Scroll in it,
is always looked at.
"""
@inline out_of_sight(ui::ConcreteRect, r::Rect4, clip::Rect4) = begin
  ui.level && ui.still || return false
  src = ui.from.from
  src !== nothing && has_custom_draw(src) && return false
  outside(r, paint_reach(ui), clip)
end
@inline out_of_sight(ui::ConcreteText, r::Rect4, clip::Rect4) = outside(r, paint_reach(ui), clip)

@inline outside(r::Rect4, (left, top, right, bottom), clip::Rect4) =
  r[1] + r[3] + flt(right) + SIGHT_EDGE < clip[1] || r[1] - flt(left) - SIGHT_EDGE > clip[1] + clip[3] ||
  r[2] + r[4] + flt(bottom) + SIGHT_EDGE < clip[2] || r[2] - flt(top) - SIGHT_EDGE > clip[2] + clip[4]

"What's kept of a node that's out of sight: where it is, and that it paints nothing. What's in it isn't looked at."
snap_unseen(r::Rect4) = begin
  h = hash(qpx(r[3]), hash(qpx(r[4]), 0x756e7365656e0001))
  h == UInt(0) && (h = UInt(1))
  NodeSnap((r[1], r[2], 0.0, 0.0), r, h, h, h, true, true, true, nothing, nothing, EMPTY_SNAPS)
end

# `cull` is false in a container that's drawn turned or grown, where a node isn't drawn where it was laid out
snap_node(ui::ConcreteText, clip::Rect4, win::Rect4, prev_cache::SnapCache, next_cache::SnapCache, dyn::Vector{DynamicNode}, cull::Bool) = begin
  r = (Float64(flt(ui.left)), Float64(flt(ui.top)), Float64(flt(ui.width)), Float64(flt(ui.height)))
  cull && out_of_sight(ui, r, clip) ? (snap_unseen(r), false, false) : snap_text(ui, clip)
end

"""
Call `f` with the container `from`, once its kind is known. Its border, its shadow and the like
are then read in place. Without that each read makes a copy on the heap, and a frame reads them
all. The usual kinds are tried in turn, so what else `f` hands on isn't copied for the call either.
"""
macro by_kind(from, f)
  c, body = f.args[1], f.args[2]
  known = foldr((:Box, :Row, :Column, :Stack, :Scroll), init=body) do T, rest
    Expr(:if, :($c isa $T), body, rest)
  end
  esc(:(let $c = $from; $known end))
end

snap_node(ui::ConcreteRect, clip::Rect4, win::Rect4, prev_cache::SnapCache, next_cache::SnapCache, dyn::Vector{DynamicNode}, cull::Bool) =
  @by_kind(ui.from, from -> snap_rect(from, ui, clip, win, prev_cache, next_cache, dyn, cull))::Tuple{NodeSnap,Bool,Bool}

snap_rect(from::Container, ui::ConcreteRect, clip::Rect4, win::Rect4, prev_cache::SnapCache, next_cache::SnapCache, dyn::Vector{DynamicNode}, cull::Bool) = begin
  has_above = from.above
  r = (Float64(flt(ui.left)), Float64(flt(ui.top)), Float64(flt(ui.width)), Float64(flt(ui.height)))
  cull && out_of_sight(ui, r, clip) && return (snap_unseen(r), false, false)
  if ui.reused && !has_above
    hit = get(prev_cache, ui, nothing)
    if hit !== nothing && hit[2].cacheable && hit[1] == clip && hit[2].rect == r
      next_cache[ui] = hit
      return (hit[2], hit[3], hit[4])
    end
  end
  has_transform = from.rotate != 0 || from.scale != 1
  cull &= !has_transform
  sl, st, sr, sb = shadow_reach(from)
  raw_b = (r[1] - Float64(flt(sl)), r[2] - Float64(flt(st)),
           r[3] + Float64(flt(sl + sr)), r[4] + Float64(flt(st + sb)))
  is_img, is_scroll = from isa Image, from isa Scroll
  # True for a container that paints nothing of its own, whatever its custom `draw` paints
  bare = !is_img && !is_scroll && !(from isa Wedge) && alpha(from.background.color) == 0 && isempty(from.shadow) &&
         isempty(from.border.top) && isempty(from.border.right) &&
         isempty(from.border.bottom) && isempty(from.border.left) && isempty(from.border.between)
  src = from.from
  custom_key = nothing
  node_has_custom = false
  custom_pb = nothing
  if src !== nothing && has_custom_draw(src)
    node_has_custom = !paint_key_pure(src)
    pk = paint_key(src, ui)
    if pk === :none
      custom_key = nothing
    else
      custom_key = pk
      pb = paint_bounds(src, ui)
      if pb !== nothing
        pb4 = (Float64(pb[1]), Float64(pb[2]), Float64(pb[3]), Float64(pb[4]))
        custom_pb = pb4
        raw_b = !bare && raw_b[3] > 0.0 && raw_b[4] > 0.0 ? union_rect(raw_b, pb4) : pb4
      end
    end
  end
  eff_clip = has_above ? win : clip
  b = intersect_rect(raw_b, eff_clip)
  h = hash_container_style(from)
  node_cacheable = !node_has_custom && !has_above
  if is_img
    node_cacheable = false
    img = isempty(from.src) ? nothing : (has_image(from.src) || isfile(from.src) ? image_source(from.src) : nothing)
    h = hash(from.src, hash(img === nothing ? UInt(0) : objectid(img), h))
  elseif from isa Wedge
    h = hash((from.inner, from.outer, from.start, from.sweep), h)
  end
  scroll_info = nothing
  if is_scroll
    node_cacheable = false
    vis = scrollbar_visible(from)
    geom = vis ? scrollbar_geometry(ui, from) : nothing
    bar_sig = hash((vis, from.dragging, from.thumb_hover, sk_color(from.scrollbar_color), sk_color(from.scrollbar_track), geom))
    scroll_info = (Float64(flt(from.offset)), Float64(flt(from.content_height)), Float64(flt(from.viewport)), vis, bar_sig)
  end
  child_clip = if is_scroll || from.clip
    intersect_rect(r, eff_clip)
  elseif from.clip_x
    intersect_rect((r[1], eff_clip[2], r[3], eff_clip[4]), eff_clip)
  else
    eff_clip
  end
  n = length(ui.children)
  kids = n == 0 ? EMPTY_SNAPS : Vector{NodeSnap}(undef, n)
  has_always = custom_key === :always
  ck_h = custom_key === :always ? UInt(0) : hash(custom_key)
  si_h = scroll_info === nothing ? UInt(0) : hash(scroll_info)
  th = hash(b, hash(r, hash(h, hash(ck_h, si_h))))
  rh = hash(qpx(r[3]), hash(qpx(r[4]), hash(h, hash(ck_h, si_h))))
  @inbounds for i in 1:n
    ks, ka, kt = snap_node(ui.children[i], child_clip, win, prev_cache, next_cache, dyn, cull)
    kids[i] = ks
    has_above |= ka
    has_transform |= kt
    node_cacheable &= ks.cacheable
    if ks.tree_sig == UInt(0)
      has_always = true
    else
      th = hash(ks.tree_sig, th)
      rh = hash(qpx(ks.rect[1] - r[1]), hash(qpx(ks.rect[2] - r[2]), hash(ks.rel_sig, rh)))
    end
  end
  tree_sig = has_always ? UInt(0) : (th == UInt(0) ? UInt(1) : th)
  rel_sig = has_always ? UInt(0) : (rh == UInt(0) ? UInt(1) : rh)
  snap = NodeSnap(b, r, h, tree_sig, rel_sig, bare && custom_key === nothing, node_cacheable, false, custom_key, scroll_info, kids)
  if node_has_custom
    push!(dyn, DynamicNode(DYN_CUSTOM, ui, snap, eff_clip, custom_pb))
  end
  if is_scroll
    push!(dyn, DynamicNode(DYN_SCROLL, ui, snap, eff_clip, nothing))
  end
  if is_img
    push!(dyn, DynamicNode(DYN_IMAGE, ui, snap, eff_clip, nothing))
  end
  if node_cacheable && ui.from.from isa SemanticUI
    next_cache[ui] = (clip, snap, has_above, has_transform)
  end
  (snap, has_above, has_transform)
end

push_dirty!(dirty::Vector{Rect4}, r::Rect4, clip::Rect4) = begin
  c = intersect_rect(expand_rect(r, 1.0), clip)
  (c[3] > 0.0 && c[4] > 0.0) && push!(dirty, c)
  nothing
end

"Collect shifted leaf/block snaps inside a Scroll container, unwrapping single-child transparent wrapper boxes."
unwrap_scroll_content(snap::NodeSnap, ui::ConcreteUI) = begin
  s, u = snap, ui
  while length(s.children) == 1 && u isa ConcreteRect && length(u.children) == 1 &&
        s.custom_key === nothing && alpha(u.from.background.color) == 0 &&
        isempty(u.from.border.top) && isempty(u.from.border.right) &&
        isempty(u.from.border.bottom) && isempty(u.from.border.left) &&
        isempty(u.from.border.between) && isempty(u.from.shadow)
    s = @inbounds s.children[1]
    u = @inbounds u.children[1]
  end
  (s, u)
end

@inline is_vertical_group(k::NodeSnap) =
  k.transparent && length(k.children) > 1 &&
  @inbounds(k.children[2].rect[2] >= k.children[1].rect[2] + k.children[1].rect[4] - 1.0)

"Where a node and all that's in it paint. What's in it can reach past its box, as a shadow does."
reach(snap::NodeSnap)::Rect4 = begin
  r = snap.bounds
  for kid in snap.children
    k = reach(kid)
    (k[3] > 0.0 && k[4] > 0.0) || continue
    r = r[3] > 0.0 && r[4] > 0.0 ? union_rect(r, k) : k
  end
  r
end

"True when a node paints something between `top` and `bot`"
paints_in(snap::NodeSnap, top::Float64, bot::Float64) = begin
  _, y, w, h = reach(snap)
  w > 0.0 && h > 0.0 && y < bot && y + h > top
end

"Collect visible scroll items that are or paint in `[top, bot]`, descending through transparent vertical multi-child wrappers (e.g. a single CodeBlock wrapping visible lines) without splitting horizontal rows."
collect_scroll_items!(out::Vector{NodeSnap}, snap::NodeSnap, top::Float64, bot::Float64) = begin
  for k in snap.children
    y0, y1 = k.rect[2], k.rect[2] + k.rect[4]
    (y1 <= top || y0 >= bot) && !paints_in(k, top, bot) && continue
    if is_vertical_group(k)
      collect_scroll_items!(out, k, top, bot)
    else
      push!(out, k)
    end
  end
  out
end

"""
True when `cur` looks as `prev` did, moved down by `dy`, wherever both were in sight. As a long
block scrolls, other parts of it are out of sight, and nothing is known of those. One that was out
of sight on either frame only has to stay out of the pixels that a scroll-blit keeps, which are
between `top` and `bot` now.
"""
same_moved(prev::NodeSnap, cur::NodeSnap, dy::Float64, top::Float64, bot::Float64) = begin
  (prev.rect[1] == cur.rect[1] && abs(prev.rect[2] + dy - cur.rect[2]) < 1e-3) || return false
  cur.rel_sig != UInt(0) && cur.rel_sig == prev.rel_sig && return true
  (qpx(prev.rect[3]) == qpx(cur.rect[3]) && qpx(prev.rect[4]) == qpx(cur.rect[4])) || return false
  prev.unseen && return !paints_in(cur, top, bot)
  cur.unseen && return !paints_in(prev, top - dy, bot - dy)
  (prev.self_sig == cur.self_sig && cur.custom_key !== :always && prev.custom_key == cur.custom_key &&
   prev.scroll_info == cur.scroll_info && length(prev.children) == length(cur.children)) || return false
  @inbounds for i in eachindex(cur.children)
    same_moved(prev.children[i], cur.children[i], dy, top, bot) || return false
  end
  true
end

"""
Add to `out` what has to be painted again of `cur`, which was `prev` before it
moved down by `dy`. Where only a part of it looks different, like a button
under the mouse or a ring that turns, that's the part and not all of `cur`.
"""
moved_dirty!(out::Vector{Rect4}, prev::NodeSnap, cur::NodeSnap, dy::Float64, top::Float64, bot::Float64) = begin
  same_moved(prev, cur, dy, top, bot) && return out
  if prev.rect[1] == cur.rect[1] && abs(prev.rect[2] + dy - cur.rect[2]) < 1e-3 && prev.rect[3] == cur.rect[3] && prev.rect[4] == cur.rect[4] &&
     !prev.unseen && !cur.unseen && prev.self_sig == cur.self_sig && cur.custom_key !== :always && prev.custom_key == cur.custom_key &&
     prev.scroll_info == cur.scroll_info && length(prev.children) == length(cur.children)
    @inbounds for i in eachindex(cur.children)
      moved_dirty!(out, prev.children[i], cur.children[i], dy, top, bot)
    end
  else
    x, y, w, h = reach(prev)
    w > 0.0 && h > 0.0 && push!(out, (x, y + dy, w, h))
    push!(out, reach(cur))
  end
  out
end

"Attempt a pixel-exact vertical scroll-blit for a `Scroll` node whose offset changed by `dy`."
try_scroll_blit!(dirty::Vector{Rect4}, scroll_blits::Union{Nothing,ScrollBlits},
                 prev::NodeSnap, cur::NodeSnap, cur_ui::ConcreteRect, clip::Rect4) = begin
  scroll_blits !== nothing && isempty(scroll_blits) || return false
  (prev.scroll_info !== nothing && cur.scroll_info !== nothing) || return false
  (prev.rect == cur.rect && prev.bounds == cur.bounds && prev.self_sig == cur.self_sig) || return false
  (prev.custom_key === nothing && cur.custom_key === nothing) || return false
  # Scroll container must be clipped to its viewport and unobscured by clipping mismatch
  vx, vy, vw, vh = cur.rect
  (vw > 32.0 && vh > 32.0) || return false
  (intersect_rect(cur.rect, clip) == cur.rect) || return false
  dy = prev.scroll_info[1] - cur.scroll_info[1]   # scrolling down => offset grows => dy < 0 (content moves up)
  (abs(dy) >= 1.0 && abs(dy) < vh * 0.85) || return false
  (length(prev.children) == 1 && length(cur.children) == 1 && length(cur_ui.children) == 1) || return false
  # Unwrap transparent layout wrappers to reach the list of scrolled blocks (e.g., Document)
  ps, _ = unwrap_scroll_content(prev.children[1], cur_ui.children[1])
  cs, cu = unwrap_scroll_content(cur.children[1], cur_ui.children[1])
  # Check that wrapper itself has same visual properties and same horizontal box
  (ps.self_sig == cs.self_sig && ps.rect[1] == cs.rect[1] && ps.rect[3] == cs.rect[3]) || return false
  # Check wrapper custom_draw (e.g., Document caret/selection/line numbers)
  extra_dirty = Rect4[]
  if cs.custom_key === :always || ps.custom_key === :always
    return false
  elseif cs.custom_key != ps.custom_key
    src = cu isa ConcreteRect ? cu.from.from : nothing
    src === nothing && return false
    sub = paint_dirty(src, cu, ps.custom_key, cs.custom_key)
    sub === nothing && return false
    for sr in sub
      push!(extra_dirty, sr)
    end
  end
  # Verify retained overlap band: every item in `cur_items` intersecting overlap matches a `prev_items` item at y - dy
  ov_top = vy + max(0.0, dy)
  ov_bot = vy + vh + min(0.0, dy)
  ov_h = ov_bot - ov_top
  ov_h > 0.0 || return false
  src_top, src_bot = ov_top - dy, ov_bot - dy
  c_kids = collect_scroll_items!(NodeSnap[], cs, ov_top, ov_bot)
  p_kids = collect_scroll_items!(NodeSnap[], ps, src_top, src_bot)
  p_matched = falses(length(p_kids))
  j_hint = 1
  for ck in c_kids
    target_y = ck.rect[2] - dy
    pair = 0      # the item that was where `ck` is now, less the scroll
    for idx in j_hint:length(p_kids)
      pk = @inbounds p_kids[idx]
      if same_moved(pk, ck, dy, ov_top, ov_bot)
        pair = idx
        break
      end
      pair == 0 && pk.rect[1] == ck.rect[1] && abs(pk.rect[2] - target_y) < 1e-3 && (pair = idx)
      pk.rect[2] > target_y + 1.0 && break
    end
    if pair == 0
      push!(extra_dirty, reach(ck))
    else
      moved_dirty!(extra_dirty, @inbounds(p_kids[pair]), ck, dy, ov_top, ov_bot)
      @inbounds p_matched[pair] = true
      j_hint = pair + 1
    end
  end
  # Also dirty shifted positions of any old overlap blocks that disappeared
  for idx in eachindex(p_kids)
    @inbounds p_matched[idx] && continue
    x, y, w, h = reach(@inbounds p_kids[idx])
    (w > 0.0 && h > 0.0) && push!(extra_dirty, (x, y + dy, w, h))
  end
  # Moving the pixels has to save more than it costs
  band = (vx, ov_top, vw, ov_h)
  again = sum(r -> (c = intersect_rect(r, band); max(0.0, c[3]) * max(0.0, c[4])), extra_dirty; init=0.0)
  again <= 0.6 * vw * ov_h || return false
  push!(scroll_blits, (cur_ui, (vx, vy, vw, vh, 0.0, dy)))
  # Scrollbar strip (whenever scrollbar was or is visible)
  if prev.scroll_info[4] || cur.scroll_info[4]
    sw = Float64(flt(cur_ui.from.scrollbar_width + cur_ui.from.scrollbar_inset)) + 4.0
    push_dirty!(dirty, (vx + vw - sw, vy, sw, vh), cur.rect)
  end
  for r in extra_dirty
    push_dirty!(dirty, r, cur.rect)
  end
  true
end

diff_snaps!(dirty::Vector{Rect4}, scroll_blits::Union{Nothing,ScrollBlits},
            prev::NodeSnap, cur::NodeSnap, cur_ui::ConcreteUI, clip::Rect4, trust_dyn_sig::Bool=true) = begin
  # Fast O(1) skip for completely unchanged subtrees (skip only cacheable subtrees if prev was fast-mutated)
  if (trust_dyn_sig || (prev.cacheable && cur.cacheable)) &&
     cur.tree_sig != UInt(0) && cur.tree_sig == prev.tree_sig &&
     cur.bounds == prev.bounds && cur.rect == prev.rect && cur.scroll_info == prev.scroll_info
    return nothing
  end
  # Check Scroll scroll-blit fast path before generic container diff
  if cur_ui isa ConcreteRect && cur_ui.from isa Scroll &&
     prev.scroll_info !== nothing && cur.scroll_info !== nothing &&
     prev.scroll_info[1] != cur.scroll_info[1]
    try_scroll_blit!(dirty, scroll_blits, prev, cur, cur_ui, clip) && return nothing
  end
  # If this node's own visual properties or box changed, dirty old + new bounds
  if cur.rect != prev.rect || cur.bounds != prev.bounds || cur.self_sig != prev.self_sig
    push_dirty!(dirty, prev.bounds, clip)
    push_dirty!(dirty, cur.bounds, clip)
    # No need to also diff children if both old and new full bounds are already dirtied and cover children,
    # EXCEPT children outside `bounds` (unclipped containers) still need diffing when not clipped.
    if cur_ui isa ConcreteRect && (cur_ui.from isa Scroll || cur_ui.from.clip)
      return nothing
    end
  elseif cur.scroll_info != prev.scroll_info
    # Scrollbar state changed (e.g. hover/drag/content height) without scroll-blit
    if cur_ui isa ConcreteRect && cur_ui.from isa Scroll
      vx, vy, vw, vh = cur.rect
      sw = Float64(flt(cur_ui.from.scrollbar_width + cur_ui.from.scrollbar_inset)) + 4.0
      push_dirty!(dirty, (vx + vw - sw, vy, sw, vh), clip)
    else
      push_dirty!(dirty, prev.bounds, clip)
      push_dirty!(dirty, cur.bounds, clip)
    end
  end
  # Custom draw check
  if cur.custom_key === :always || prev.custom_key === :always
    push_dirty!(dirty, prev.bounds, clip)
    push_dirty!(dirty, cur.bounds, clip)
  elseif cur.custom_key != prev.custom_key
    src = cur_ui isa ConcreteRect ? cur_ui.from.from : nothing
    sub = src !== nothing ? paint_dirty(src, cur_ui, prev.custom_key, cur.custom_key) : nothing
    if sub !== nothing
      for sr in sub
        push_dirty!(dirty, sr, clip)
      end
    else
      push_dirty!(dirty, prev.bounds, clip)
      push_dirty!(dirty, cur.bounds, clip)
    end
  end
  # Diff children
  cur_ui isa ConcreteRect || return nothing
  child_clip = if cur_ui.from isa Scroll || cur_ui.from.clip
    intersect_rect(cur.rect, clip)
  elseif cur_ui.from.clip_x
    intersect_rect((cur.rect[1], clip[2], cur.rect[3], clip[4]), clip)
  else
    clip
  end
  pk, ck = prev.children, cur.children
  np, nc = length(pk), length(ck)
  if np == nc
    @inbounds for i in 1:nc
      diff_snaps!(dirty, scroll_blits, pk[i], ck[i], cur_ui.children[i], child_clip, trust_dyn_sig)
    end
  else
    # Match unchanged prefix and suffix, dirty the middle span
    head = 0
    lim = min(np, nc)
    while head < lim
      p, c = @inbounds(pk[head + 1]), @inbounds(ck[head + 1])
      (c.tree_sig != UInt(0) && c.tree_sig == p.tree_sig && c.bounds == p.bounds && c.rect == p.rect && c.scroll_info == p.scroll_info) || break
      head += 1
    end
    tail = 0
    while head + tail < lim
      p, c = @inbounds(pk[np - tail]), @inbounds(ck[nc - tail])
      (c.tree_sig != UInt(0) && c.tree_sig == p.tree_sig && c.bounds == p.bounds && c.rect == p.rect && c.scroll_info == p.scroll_info) || break
      tail += 1
    end
    for i in (head + 1):(np - tail)
      push_dirty!(dirty, reach(@inbounds pk[i]), child_clip)
    end
    for i in (head + 1):(nc - tail)
      push_dirty!(dirty, reach(@inbounds ck[i]), child_clip)
    end
  end
  nothing
end

"Merge overlapping dirty rectangles and cap at 4 disjoint rects."
merge_dirty(dirty::Vector{Rect4}, W::Float64, H::Float64) = begin
  isempty(dirty) && return dirty
  win = (0.0, 0.0, W, H)
  out = Rect4[]
  for raw in dirty
    r = intersect_rect(expand_rect(raw, 2.0), win)
    (r[3] > 0.0 && r[4] > 0.0) || continue
    merged = true
    while merged
      merged = false
      for i in eachindex(out)
        o = @inbounds out[i]
        if rects_overlap(o, r, 2.0)
          u = union_rect(o, r)
          # Never merge L-shaped / perpendicular rects whose bounding union blows up empty area
          if u[3] * u[4] <= o[3] * o[4] + r[3] * r[4] + 2048.0
            r = u
            deleteat!(out, i)
            merged = true
            break
          end
        end
      end
    end
    push!(out, r)
  end
  while length(out) > 4
    # Merge the pair whose union adds the least area
    best_i, best_j, best_cost = 1, 2, Inf
    for i in 1:length(out)-1, j in i+1:length(out)
      u = union_rect(@inbounds(out[i]), @inbounds(out[j]))
      cost = u[3] * u[4] - out[i][3] * out[i][4] - out[j][3] * out[j][4]
      if cost < best_cost
        best_i, best_j, best_cost = i, j, cost
      end
    end
    out[best_i] = union_rect(out[best_i], out[best_j])
    deleteat!(out, best_j)
  end
  out
end

node_paints(ui::ConcreteText, ::NodeSnap) = true
node_paints(ui::ConcreteRect, snap::NodeSnap) = begin
  f = ui.from
  alpha(f.background.color) > 0 && return true
  (!isempty(f.border.top) || !isempty(f.border.right) || !isempty(f.border.bottom) ||
   !isempty(f.border.left) || !isempty(f.border.between)) && return true
  isempty(f.shadow) || return true
  (f isa Image || f isa Wedge) && return true
  snap.custom_key !== nothing && return true
  f isa Scroll && snap.scroll_info !== nothing && snap.scroll_info[4] && return true
  false
end

"Collect painted bounds (and opacity flag) of all nodes drawn after `target` in painter's order that intersect `viewport`."
collect_post_overlays!(out::Vector{Tuple{Rect4,Bool}}, ui::ConcreteUI, snap::NodeSnap, target::ConcreteRect,
                       viewport::Rect4, seen::Base.RefValue{Bool}) = begin
  if ui === target
    seen[] = true
    return nothing
  end
  if seen[] && node_paints(ui, snap)
    b = intersect_rect(snap.bounds, viewport)
    if b[3] > 0.0 && b[4] > 0.0
      opaque = ui isa ConcreteRect && alpha(ui.from.background.color) >= 1.0 &&
               ui.from.opacity >= 1.0 && ui.from.radius.tl == 0px && ui.from.radius.tr == 0px &&
               ui.from.radius.br == 0px && ui.from.radius.bl == 0px && snap.rect == snap.bounds
      push!(out, (b, opaque))
    end
  end
  # A node that's out of sight has nothing kept of what's in it
  if ui isa ConcreteRect && length(snap.children) == length(ui.children)
    @inbounds for i in eachindex(ui.children)
      collect_post_overlays!(out, ui.children[i], snap.children[i], target, viewport, seen)
    end
  end
  nothing
end

"Trim a scroll-blit region around opaque side panels and top/bottom overlays, and dirty any floating overlays drawn over the scroll."
finalize_scroll_blit!(dirty::Vector{Rect4}, scene::ConcreteRect, cur_root::NodeSnap,
                      target::ConcreteRect, sb::NTuple{6,Float64}, win::Rect4) = begin
  vx, vy, vw, vh, _, dy = sb
  vrect = (vx, vy, vw, vh)
  overlays = Tuple{Rect4,Bool}[]
  collect_post_overlays!(overlays, scene, cur_root, target, vrect, Ref(false))
  # Pass 1: trim opaque full-height side panels (e.g. OutlinePane, Sidebar) out of the blitted width;
  # since they are opaque and untouched by the blit, they do NOT need to be dirtied.
  bx, bright = vx, vx + vw
  for (ov, opaque) in overlays
    opaque || continue
    (ov[2] <= vy + 1.0 && ov[2] + ov[4] >= vy + vh - 1.0) || continue
    if ov[1] <= bx + 1.0 && (ov[1] + ov[3]) - vx <= vw * 0.45
      bx = max(bx, ov[1] + ov[3])
    elseif ov[1] + ov[3] >= bright - 1.0 && (vx + vw) - ov[1] <= vw * 0.45
      bright = min(bright, ov[1])
    end
  end
  bw = bright - bx
  if bw <= 32.0
    push_dirty!(dirty, vrect, win)
    return nothing
  end
  # Pass 2: trim top/bottom edge overlays that intersect [bx, bright]
  by, bbot = vy, vy + vh
  for (ov, _) in overlays
    (ov[1] + ov[3] <= bx || ov[1] >= bright) && continue
    if ov[2] <= by + 2.0 && (ov[2] + ov[4]) - vy <= vh * 0.25
      by = max(by, ov[2] + ov[4] + 1.0)
    elseif ov[2] + ov[4] >= bbot - 2.0 && (vy + vh) - ov[2] <= vh * 0.35
      bbot = min(bbot, ov[2] - 1.0)
    end
  end
  bh = bbot - by
  if bh <= abs(dy) + 32.0
    push_dirty!(dirty, vrect, win)
    return nothing
  end
  band = (bx, by, bw, bh)
  # Any pre-existing dirty rect from changed/disappeared overlays over `band` also gets copied by `dy`
  n_existing = length(dirty)
  for i in 1:n_existing
    d = @inbounds dirty[i]
    iv = intersect_rect(d, band)
    (iv[3] > 0.0 && iv[4] > 0.0) || continue
    push_dirty!(dirty, (iv[1], iv[2] + dy, iv[3], iv[4]), band)
  end
  by > vy && push_dirty!(dirty, (bx, vy, bw, by - vy), (bx, vy, bw, vh))
  bbot < vy + vh && push_dirty!(dirty, (bx, bbot, bw, (vy + vh) - bbot), (bx, vy, bw, vh))
  # Exposed strip at the entering edge of the trimmed band
  if dy < 0.0
    push_dirty!(dirty, (bx, bbot + dy - 2.0, bw, -dy + 2.0), (bx, vy, bw, vh))
  else
    push_dirty!(dirty, (bx, by, bw, dy + 2.0), (bx, vy, bw, vh))
  end
  # Any non-edge overlays intersecting the blitted band must be repainted at both their spot and their shifted spot
  for (ov, _) in overlays
    iv = intersect_rect(ov, band)
    (iv[3] > 0.0 && iv[4] > 0.0) || continue
    push_dirty!(dirty, iv, (bx, vy, bw, vh))
    push_dirty!(dirty, (iv[1], iv[2] + dy, iv[3], iv[4]), (bx, vy, bw, vh))
  end
  (bx, by, bw, bh, 0.0, dy)
end

"O(dynamic leaves) fast-path dirty planner when `prev.scene === scene` (idle, caret blink, hover-unchanged)."
dynamic_dirty!(prev::WindowSnap) = begin
  # Pass 1: verify no Scroll offset/size, Image handle, or custom paint_bounds changed (any of those needs full snap/diff)
  dyn = prev.dynamic
  n = length(dyn)
  new_keys = Vector{Any}(undef, n)
  changed = false
  @inbounds for k in 1:n
    d = dyn[k]
    if d.kind == DYN_SCROLL
      from = d.ui.from::Scroll
      old_si = d.snap.scroll_info
      off = Float64(flt(from.offset))
      ch = Float64(flt(from.content_height))
      vp = Float64(flt(from.viewport))
      (old_si !== nothing && old_si[1] == off && old_si[2] == ch && old_si[3] == vp) || return nothing
      vis = scrollbar_visible(from)
      geom = vis ? scrollbar_geometry(d.ui, from) : nothing
      bar_sig = hash((vis, from.dragging, from.thumb_hover, sk_color(from.scrollbar_color), sk_color(from.scrollbar_track), geom))
      if vis != old_si[4] || bar_sig != old_si[5]
        new_keys[k] = (off, ch, vp, vis, bar_sig)
        changed = true
      else
        new_keys[k] = old_si
      end
    elseif d.kind == DYN_IMAGE
      from = d.ui.from::Image
      img = isempty(from.src) ? nothing : (has_image(from.src) || isfile(from.src) ? image_source(from.src) : nothing)
      h = hash(from.src, hash(img === nothing ? UInt(0) : objectid(img), hash_container_style(from)))
      h == d.snap.self_sig || return nothing
      new_keys[k] = nothing
    else
      src = d.ui.from.from
      pk = paint_key(src, d.ui)
      new_pk = pk === :none ? nothing : pk
      old_pk = d.snap.custom_key
      if new_pk !== :always && new_pk !== nothing && new_pk != old_pk
        pb = paint_bounds(src, d.ui)
        pb4 = pb === nothing ? nothing : (Float64(pb[1]), Float64(pb[2]), Float64(pb[3]), Float64(pb[4]))
        pb4 == d.paint_bounds || return nothing
      end
      new_keys[k] = new_pk
      if new_pk === :always || old_pk === :always || new_pk != old_pk
        changed = true
      end
    end
  end
  changed || return EMPTY_RECTS
  dirty = Rect4[]
  @inbounds for k in 1:n
    d = dyn[k]
    if d.kind == DYN_SCROLL
      new_si = new_keys[k]
      if new_si != d.snap.scroll_info
        from = d.ui.from::Scroll
        vx, vy, vw, vh = d.snap.rect
        sw = Float64(flt(from.scrollbar_width + from.scrollbar_inset)) + 4.0
        push_dirty!(dirty, (vx + vw - sw, vy, sw, vh), d.clip)
        d.snap.scroll_info = new_si
        prev.fast_mutated = true
      end
    elseif d.kind == DYN_CUSTOM
      new_pk = new_keys[k]
      old_pk = d.snap.custom_key
      if new_pk === :always || old_pk === :always
        push_dirty!(dirty, d.snap.bounds, d.clip)
        d.snap.custom_key = new_pk
        prev.fast_mutated = true
      elseif new_pk != old_pk
        src = d.ui.from.from
        sub = paint_dirty(src, d.ui, old_pk, new_pk)
        if sub !== nothing
          for sr in sub
            push_dirty!(dirty, sr, d.clip)
          end
        else
          push_dirty!(dirty, d.snap.bounds, d.clip)
        end
        d.snap.custom_key = new_pk
        prev.fast_mutated = true
      end
    end
  end
  dirty
end

PopupSnap(popup::Popup, win::Rect4) = begin
  dynamic = DynamicNode[]
  root, has_above, has_transform = snap_node(popup.scene, win, win, _empty_snap_cache, SnapCache(), dynamic, true)
  PopupSnap(popup, root, dynamic, !has_above && !has_transform)
end

"""
Add to `dirty` what the popups changed since the last frame: all of one that opened or closed, and
the parts that differ of one that stayed. False when only painting the whole window will do.
"""
diff_popups!(dirty::Vector{Rect4}, prev::Vector{PopupSnap}, cur::Vector{PopupSnap}, win::Rect4) = begin
  for i in 1:max(length(prev), length(cur))
    p, c = get(prev, i, nothing), get(cur, i, nothing)
    if p !== nothing && c !== nothing && p.popup === c.popup
      c.root.tree_sig != UInt(0) && c.root.tree_sig == p.root.tree_sig && c.root.bounds == p.root.bounds && continue
      p.plain && c.plain || return false
      diff_snaps!(dirty, nothing, p.root, c.root, c.popup.scene, win)
    else
      for one in (p, c)
        one === nothing && continue
        one.plain || return false
        push_dirty!(dirty, reach(one.root), win)
      end
    end
  end
  true
end

plan_paint!(window::AbstractWindow, id::UInt, size, scene::ConcreteRect, shown::Vector{Popup}, tool) = begin
  W, H = Float64(flt(size[1])), Float64(flt(size[2]))
  win = (0.0, 0.0, W, H)
  if !skipping[]
    delete!(_snaps, id)
    return (nothing, nothing, count_elements(scene))
  end
  prev = get(_snaps, id, nothing)
  had_tool = tool_draws(tool, window)
  over = isempty(shown) && prev !== nothing && isempty(prev.popups) ? prev.popups :
         PopupSnap[PopupSnap(popup, win) for popup in shown]
  if prev !== nothing && prev.scene === scene && prev.size == (W, H) && !had_tool && !prev.had_tool
    dirty = dynamic_dirty!(prev)
    if dirty !== nothing
      # A popup has its own layout. Opening or moving it needn't rescan the app behind it.
      if !isempty(over) || !isempty(prev.popups)
        before, prev.popups = prev.popups, over
        dirty === EMPTY_RECTS && (dirty = Rect4[])
        diff_popups!(dirty, before, over, win) || return (nothing, nothing, prev.elements)
      end
      isempty(dirty) && return (dirty, nothing, prev.elements)
      (prev.has_above || prev.has_transform) && return (nothing, nothing, prev.elements)
      return paint_regions(add_readers!(dirty, prev), nothing, W, H, prev.elements)
    end
  end
  prev_cache = prev === nothing ? _empty_snap_cache : prev.cache
  next_cache = prev === nothing ? SnapCache() : empty!(prev.spare)
  dyn = DynamicNode[]
  cur_root, has_above, has_transform = snap_node(scene, win, win, prev_cache, next_cache, dyn, true)
  elems = (prev !== nothing && prev.scene === scene) ? prev.elements : count_elements(scene)
  trust_dyn_sig = prev === nothing ? true : !prev.fast_mutated
  _snaps[id] = WindowSnap((W, H), over, had_tool, has_above, has_transform, scene, elems, false, dyn, cur_root, next_cache, prev === nothing ? SnapCache() : prev_cache)
  if prev === nothing || prev.size != (W, H) ||
     had_tool || prev.had_tool ||
     has_above || prev.has_above || has_transform || prev.has_transform
    return (nothing, nothing, elems)
  end
  dirty = Rect4[]
  scroll_blits = isempty(over) && isempty(prev.popups) ? ScrollBlits() : nothing
  diff_snaps!(dirty, scroll_blits, prev.root, cur_root, scene, win, trust_dyn_sig)
  diff_popups!(dirty, prev.popups, over, win) || return (nothing, nothing, elems)
  sb = if scroll_blits === nothing || isempty(scroll_blits)
    nothing
  else
    target_ui, raw_sb = scroll_blits[1]
    finalize_scroll_blit!(dirty, scene, cur_root, target_ui, raw_sb, win)
  end
  paint_regions(add_readers!(dirty, _snaps[id]), sb, W, H, elems)
end

"""
Add to `dirty` all of each node that reads the pixels under it, like frosted glass, when
something that it reads is painted again. The room round it that it reads goes with it, so that it
reads what's under it and not what the last frame painted over that.
"""
add_readers!(dirty::Vector{Rect4}, snap::WindowSnap) = begin
  isempty(dirty) && return dirty
  areas = Rect4[]
  collect_readers!(areas, snap.dynamic)
  foreach(popup -> collect_readers!(areas, popup.dynamic), snap.popups)
  # One that's added can be what another reads
  while (i = findfirst(a -> any(r -> rects_overlap(r, a, 4.0), dirty), areas)) !== nothing
    push!(dirty, popat!(areas, i))
  end
  dirty
end

collect_readers!(areas, dynamic) = for d in dynamic
  d.kind == DYN_CUSTOM || continue
  far = reads_under(d.ui.from.from)
  far === nothing || push!(areas, intersect_rect(expand_rect(d.snap.bounds, Float64(far)), d.clip))
end

paint_regions(dirty, sb, W, H, elems) = begin
  merged = merge_dirty(dirty, W, H)
  if sb === nothing && !isempty(merged)
    area = sum(r -> r[3] * r[4], merged)
    area > 0.65 * W * H && return (nothing, nothing, elems)
  end
  (merged, sb, elems)
end

"""
True when the window `w` can paint again only what asked with `repaint_in!`:
it woke for that alone, it shows the layout of its last frame, and its app
isn't `outdated`. A frame that a node asked for, or the window's own wake,
isn't due yet.
"""
paints_only(w::Window, id::UInt, now::Float64) = begin
  on_time(w) || return false
  snap = get(_snaps, id, nothing)
  (snap === nothing || get(_scenes, id, nothing) !== snap.scene) && return false
  snap.size == (Float64(flt(w.size[1])), Float64(flt(w.size[2]))) || return false
  # The timer that woke the window can come a moment early, and a frame that's due then is due now
  now < get(_full_at, id, Inf) - 0.002 || return false
  !Base.invokelatest(outdated, ui(w))
end

requested!(dirty, dynamic, asked) = begin
  for d in dynamic
    d.kind == DYN_CUSTOM && any(n -> n === d.ui.from.from, asked) && push_dirty!(dirty, d.snap.bounds, d.clip)
  end
end

"""
Paint the nodes that asked with `repaint_in!` again, where the last frame put
them, and nothing else of the window. Where a popup or the tool is over one,
it's painted over it again.
"""
repaint!(window::Window, id::UInt) = begin
  t0 = time_ns()
  snap = _snaps[id]
  scene = snap.scene
  asked = pop!(_repaint, id, SemanticUI[])
  dirty = Rect4[]
  requested!(dirty, snap.dynamic, asked)
  full = !isempty(dirty) && snap.has_transform
  for popup in snap.popups
    n = length(dirty)
    requested!(dirty, popup.dynamic, asked)
    full |= !popup.plain && length(dirty) > n
  end
  full ? (dirty = nothing) : add_readers!(dirty, snap)
  t = get(_tools, id, nothing)
  shown = Popup[p for p in popups(window) if p.scene !== nothing]
  pixels = drawing(window, scene; dirty=dirty, scroll_blit=nothing) do ctx, size, scene
    draw(ctx, size, scene)
    t === nothing || draw_tool_under(ctx, window, t, scene)
    for popup in shown
      draw(ctx, popup.scene.size, popup.scene)
    end
    t === nothing || draw_tool(ctx, window, t, scene)
  end
  stats = frame_stats(window)
  stats.describe = stats.layout = 0.0
  stats.draw = (time_ns() - t0) / 1e6
  W, H = snap.size
  stats.dirty_rects = dirty === nothing ? -1 : length(dirty)
  stats.dirty_area = dirty === nothing ? 1.0 : (W * H > 0 ? sum(r -> r[3] * r[4], dirty; init=0.0) / (W * H) : 0.0)
  stats.scroll_blitted = false
  stats.painted = true
  hurry!(window, true)
  pixels
end

frame(window::Window) = begin
  id = objectid(window)
  now = time()
  paints = paints_only(window, id, now)
  _started[id] = now
  paints && return repaint!(window, id)
  # The nodes that asked to be painted again were the last frame's. Those that this one paints ask again.
  delete!(_repaint, id)
  stats = frame_stats(window)
  t = get(_tools, id, nothing)
  t0 = time_ns()
  geo = convert(GeometricUI, ui(window))
  t1 = time_ns()
  scene = resolve_layout(geo, app_size(t, window.size), id)
  t2 = time_ns()
  prev_scene = get(_scenes, id, nothing)
  _scenes[id] = scene
  ri = get(_rects, id, nothing)
  ps = popups(window)
  if ri !== nothing && (prev_scene !== scene || ri.has_popups || !isempty(ps))
    ri.dirty = true
  end
  follow!(window, scene)
  # A copy, since a popup can open or close while the frame draws, as one from a background task can.
  # One that opens then has no place yet, so it waits for the next frame.
  shown = isempty(ps) ? Popup[] : collect(Popup, ps)
  for popup in shown
    place!(popup, scene.size)
  end
  if ri !== nothing && !isempty(shown)
    ri.dirty = true
  end
  update_hover!(window, scene)
  dirty, scroll_blit, elems = plan_paint!(window, id, window.size, scene, shown, t)
  pixels = drawing(window, scene; dirty=dirty, scroll_blit=scroll_blit) do ctx, size, scene
    draw(ctx, size, scene)
    t === nothing || draw_tool_under(ctx, window, t, scene)
    for popup in shown
      draw(ctx, popup.scene.size, popup.scene)
    end
    t === nothing || draw_tool(ctx, window, t, scene)
  end
  # A popup that opened while the frame drew shows on the next frame, which comes at once
  any(p -> p.scene === nothing, popups(window)) && (_soon[id] = min(get(_soon, id, Inf), 0.001))
  stats.describe = (t1 - t0) / 1e6
  stats.layout = (t2 - t1) / 1e6
  stats.draw = (time_ns() - t2) / 1e6
  stats.elements = elems
  W, H = Float64(flt(window.size[1])), Float64(flt(window.size[2]))
  stats.dirty_rects = dirty === nothing ? -1 : length(dirty)
  stats.dirty_area = dirty === nothing ? 1.0 : (W * H > 0 ? sum(r -> r[3] * r[4], dirty; init=0.0) / (W * H) : 0.0)
  stats.scroll_blitted = scroll_blit !== nothing
  stats.painted = false
  hurry!(window)
  pixels
end

Base.display(w::Window) = open(w)

"""
MiniFB calls `onopen(window)` once the window is open. UI.jl passes it on to
`onopen(ui, window)`, so each app can do what its window needs then, like
`hide_titlebar!`, without replacing what another app loaded alongside it does.
"""
onopen(w::Window) = (watch_pinch!(w); watch_swipes!(w); watch_drops!(w); onopen(w.ui, w))
onopen(ui, w::Window) = nothing

"""
MiniFB calls `onclose(window)` once the window has closed. UI.jl forgets what
it kept for the window, then passes it on to `onclose(ui, window)`, so an app
with more than one window knows which of them are still open.
"""
onclose(w::Window) = begin
  # Each of these is kept by the window's id, and a window that's made later can get the same id
  id = objectid(w)
  delete!(_popups, id)
  delete!(_scenes, id)
  delete!(_snaps, id)
  delete!(_rects, id)
  delete!(_layout_cache, id)
  delete!(_tools, id)
  delete!(_soon, id)
  delete!(_hurried, id)
  delete!(_repaint, id)
  delete!(_paint_soon, id)
  delete!(_turn_soon, id)
  delete!(_turns, id)
  delete!(_full_at, id)
  delete!(_started, id)
  delete!(_stats, id)
  delete!(_hovered, id)
  delete!(_mouse_away, id)
  delete!(_cursor_shape, id)
  delete!(_captured, id)
  delete!(_last_press, id)
  delete!(_clicks, id)
  delete!(_scroll_drag, id)
  delete!(_hovered_scroll, id)
  delete!(_wheel, id)
  drop_buffer!(w)
  onclose(w.ui, w)
end
onclose(ui, w::Window) = nothing

"""
MiniFB calls `onfiledrop(window, paths)` when files from the Finder are dropped
on the window. UI.jl passes it on to `onfiledrop(ui, window, paths)`, so an app
can take the files. `window.mouse` is where they were dropped.
"""
onfiledrop(w::Window, paths) = (sync_mouse!(w); onfiledrop(w.ui, w, paths))
onfiledrop(ui, w::Window, paths) = nothing

"Walk the from chain to find the SemanticUI that produced this concrete node"
semantic_source(ui::Union{ConcreteRect,ConcreteText}) = begin
  from = ui.from
  while from !== nothing
    from isa SemanticUI && return from
    from = hasproperty(from, :from) ? from.from : nothing
  end
  nothing
end

inside(ui::ConcreteUI, (x, y)) =
  ui.left <= x <= ui.left + ui.width && ui.top <= y <= ui.top + ui.height && on_shape(ui.from, ui, (x, y))

"Find the deepest SemanticUI node under the given position. A container that's above the rest has the first claim."
hittest(ui::ConcreteRect, pos) = something(hit_above(ui, pos), hit_in(ui, pos), Some(nothing))
hittest(::ConcreteText, pos) = nothing

"The deepest SemanticUI node under `pos` in `ui`, with no first claim for a container that's above the rest"
hit_in(ui::ConcreteRect, pos) = begin
  inside(ui, pos) || return nothing
  # Later children draw on top, so they get first claim on the cursor
  for child in Iterators.reverse(ui.children)
    result = hit_in(child, pos)
    result !== nothing && return result
  end
  semantic_source(ui)
end
hit_in(ui, pos) = hittest(ui, pos)

"""
The deepest SemanticUI node under `pos` in a container in `ui` that's above
the rest, or nothing. The one drawn last is on top, so it's asked first.
"""
hit_above(ui::ConcreteRect, pos) = begin
  ui.level && return nothing
  for child in Iterators.reverse(ui.children)
    child isa ConcreteRect || continue
    result = hit_above(child, pos)
    result !== nothing && return result
  end
  is_above(ui) ? hit_in(ui, pos) : nothing
end

"""
Find the SemanticUI node under the mouse cursor, or under `pos`. Inside a
`MouseMove` handler, pass the event's position: the window records where the
mouse is only after the handler returns.
"""
hittest(w::Window, pos=w.mouse) = begin
  scene = get(_scenes, objectid(w), nothing)
  scene === nothing && return nothing
  hittest(w, scene, pos)
end

"The semantic node at `pos` in a window whose app is laid out as `scene`. A popup is on top of the app."
hittest(w::Window, scene::ConcreteRect, pos) = begin
  popup = popup_at(w, pos)
  popup === nothing ? hittest(scene, pos) : hittest(popup.scene, pos)
end

"""
The scroll wheel turned, or two fingers moved on the trackpad, while the mouse
was over a node. `delta` is how far, across then up. `wheel` is true when a
mouse wheel that turns in steps sent it, and false when two fingers on a
trackpad or a Magic Mouse did. A node that wants it defines
`onscroll(node, e::MouseScroll)` and returns `handled`. If no node does, the
Scroll under the mouse scrolls.
"""
struct MouseScroll
  delta::Vec2{px}
  window::AbstractWindow
  wheel::Bool
end
MouseScroll(delta, window) = MouseScroll(delta, window, false)

"""
Two fingers moved apart or together on the trackpad while the mouse was over a
node. `scale` is how much bigger the fingers ask for since the last `Pinch`:
1.05 is 5% bigger and 0.95 is 5% smaller. A whole pinch is many of them. A node
that wants it defines `onpinch(node, e::Pinch)` and returns `handled`.
"""
struct Pinch
  scale::Float64
  window::AbstractWindow
end

"""
Give an event to `target`, then to each semantic node above it in turn. A
handler that returns `handled` keeps the event from the nodes above, and `emit`
then returns `handled` too.
"""
emit(@nospecialize(target::SemanticUI), @nospecialize(event)) = begin
  node = target
  while node !== nothing
    on(node, event) === handled && return handled
    node = semantic_parent(node)
  end
  nothing
end

"""
A node under `node` took the press `e` of a mouse button, so `node` never got
the press. `target` is the node under the mouse. Each node above the one that
took the press is told this way. A node that must know of each press on a part
of it defines a method: an editor does, to hide its caret when a button in its
page is pressed.
"""
ontaken(node, target, e) = nothing

"Give the press `e` of a mouse button to `target` and the nodes above it, as `emit` does, and tell the nodes above the one that takes it"
press(@nospecialize(target::SemanticUI), @nospecialize(e)) = begin
  node = target
  while node !== nothing
    took = on(node, e) === handled
    node = semantic_parent(node)
    took || continue
    while node !== nothing
      ontaken(node, target, e)
      node = semantic_parent(node)
    end
    return handled
  end
  nothing
end

on(target::SemanticUI, e::KeyEvent) = onkey(target, e)
on(target::SemanticUI, e::MouseMove) = onmouse(target, e)
on(target::SemanticUI, e::Typed) = ontype(target, e)
on(target::SemanticUI, e::MouseScroll) = onscroll(target, e)
on(target::SemanticUI, e::Pinch) = onpinch(target, e)

"""
What a component sends to the nodes above it when what it holds has changed,
and whatever keeps that should write it down: a page that keeps a block's
state in its text, or an app that keeps it in a file. With `now`, the change
can't wait for a quiet moment. `changed!` sends it, and a node that keeps
state defines `onchanged(node, e::Changed)` and returns `handled`.
"""
struct Changed
  now::Bool
end

onchanged(target, e::Changed) = nothing
on(target::SemanticUI, e::Changed) = onchanged(target, e)

"""
Tell the nodes above `node` that what it holds has changed and should be
written down. Call it when a click, a drag or a run of typing has made a
change that's worth keeping. With `now`, it's written before this returns.
"""
changed!(node::SemanticUI; now::Bool=false) = emit(node, Changed(now))

"A pinch goes to the node under the mouse, then up through the nodes above it"
onpinch(w::Window, scale::Real) = begin
  popup = popup_at(w, w.mouse)
  target = popup === nothing ? hittest(w) : hittest(popup.scene, w.mouse)
  target === nothing ? nothing : emit(target, Pinch(Float64(scale), w))
end

"A typed character goes to the node that has the keyboard, then up through the nodes above it"
ontype(w::Window, e::Typed) = begin
  t = get(_tools, objectid(w), nothing)
  t !== nothing && tool_input(t, w, e) && return
  # A popup sees what's typed first, as it does a key, unless a field in it has the keyboard. A menu takes it,
  # so that no letter goes into the text behind.
  popup = key_popup(w)
  if popup !== nothing && popup.content isa SemanticUI
    p = w.focus
    while p !== nothing && p !== popup.content
      p = hasproperty(p, :parent) ? p.parent : nothing
    end
    p === nothing && emit(popup.content, e) === handled && return
  end
  w.focus === nothing || emit(w.focus, e)
end

# What each key types on a US keyboard, alone and with Shift
const us_keys = Dict{Keys,Tuple{Char,Char}}()
for c in 'a':'z'; us_keys[getproperty(Keys, Symbol(c))] = (c, uppercase(c)) end
for (d, shifted) in zip(0:9, ")!@#\$%^&*(")
  us_keys[getproperty(Keys, Symbol(d))] = (Char('0' + d), shifted)
  us_keys[getproperty(Keys, Symbol(:num, d))] = (Char('0' + d), Char('0' + d))
end
for (key, chars) in (:space => "  ", :tilde => "`~", :minus => "-_", :equal => "=+", :left_bracket => "[{", :right_bracket => "]}",
                     :semicolon => ";:", :apostrophe => "'\"", :comma => ",<", :period => ".>", :slash => "/?", :backslash => "\\|",
                     :plus => "++", :times => "**")
  us_keys[getproperty(Keys, key)] = (chars[1], chars[2])
end

"What a key press types on a US keyboard, or `nothing` if it types nothing"
us_char(::Any, w) = nothing
us_char(::KeyPress{K}, w) where K = begin
  (Keys.cmd in w.keys || Keys.ctrl in w.keys) && return nothing
  chars = get(us_keys, K, nothing)
  chars === nothing ? nothing : chars[Keys.shft in w.keys ? 2 : 1]
end

# A window that isn't open has no clipboard to ask, so this stands in for it. Tests use it.
const pasteboard = Ref("")

"The text on the system's clipboard"
clipboard(w::AbstractWindow) = !isopen(w) ? pasteboard[] : MiniFB.clipboard(w)

"Put `text` on the system's clipboard"
clipboard!(w::AbstractWindow, text::AbstractString) = begin
  if !isopen(w)
    pasteboard[] = String(text)
  else
    MiniFB.clipboard!(w, String(text))
  end
  nothing
end

# Hover tracking. After each layout and each mouse move the window records
# which semantic nodes sit under the cursor: the deepest one and all of its
# semantic ancestors. `describe` methods ask `ishovered(self)` to pick a hover
# style, the same way Clay's `Clay_Hovered()` works.
const _hovered = Dict{UInt, Vector{SemanticUI}}()

hover_chain(@nospecialize(target)) = begin
  chain = SemanticUI[]
  node = target
  while node !== nothing && !(node isa Root)
    push!(chain, node)
    node = semantic_parent(node)
  end
  chain
end

hovered_in(@nospecialize(node::SemanticUI), list) = begin
  @inbounds for i in eachindex(list)
    same(list[i], node) && return true
  end
  false
end

# What a window adds to the inputs of a node that says what its `describe` reads: whether the mouse
# is over it, whether it has the keyboard, and the size the app is laid out at
ambient(@nospecialize(node::SemanticUI)) = begin
  w = window_of(node)
  w === nothing && return UInt(0)
  id = objectid(w)
  hov = get(_hovered, id, nothing)
  hovered = hov !== nothing && hovered_in(node, hov)
  t = get(_tools, id, nothing)
  sz = t === nothing ? w.size : app_size(t, w.size)
  hash(hovered, hash(w.focus === node, hash(sz)))
end

"True when the cursor is over `node` or one of its descendants"
ishovered(@nospecialize(node::SemanticUI)) = begin
  w = window_of(node)
  w === nothing && return false
  hov = get(_hovered, objectid(w), nothing)
  hov !== nothing && hovered_in(node, hov)
end

"""
The mouse cursor to show over a node: `:arrow`, `:hand`, `:ibeam`, `:crosshair`,
`:resize_x`, `:resize_y`, `:resize_nwse`, `:resize_nesw`, `:resize_all`,
`:not_allowed`, or `nothing` to leave it to the node's parent. Common aliases
like `:pointer`, `:grab`, `:grabbing`, `:move`, `:ew`, `:ns`, `:ew_resize`, and
`:ns_resize` are also accepted; unknown shapes fall back to `:arrow`.
"""
cursor(::SemanticUI) = nothing

const cursor_shapes = Dict{Symbol,Symbol}(
  :arrow => :arrow,
  :hand => :hand,
  :pointer => :hand,
  :grab => :hand,
  :grabbing => :hand,
  :ibeam => :ibeam,
  :crosshair => :crosshair,
  :resize_x => :ew_resize,
  :ew => :ew_resize,
  :ew_resize => :ew_resize,
  :resize_y => :ns_resize,
  :ns => :ns_resize,
  :ns_resize => :ns_resize,
  :resize_nwse => :nwse_resize,
  :nwse_resize => :nwse_resize,
  :resize_nesw => :nesw_resize,
  :nesw_resize => :nesw_resize,
  :resize_all => :resize_all,
  :move => :resize_all,
  :not_allowed => :not_allowed,
)
const _cursor_shape = Dict{UInt, Symbol}()

cursor_shape(shape::Symbol) = get(cursor_shapes, shape, :arrow)

set_cursor!(w::Window, shape::Symbol) = begin
  resolved = haskey(cursor_shapes, shape) ? shape : :arrow
  get(_cursor_shape, objectid(w), :arrow) == resolved && return
  _cursor_shape[objectid(w)] = resolved
  isopen(w) && (w.cursor = cursor_shape(resolved))
end

# The windows that the mouse has left. `w.mouse` is still where it was last seen,
# since a popup opens there, but nothing under that point is hovered.
const _mouse_away = Set{UInt}()

"The mouse left the window, so nothing in it is hovered until it comes back"
onmouseleave(w::Window) = begin
  id = objectid(w)
  push!(_mouse_away, id)
  hide_tooltip!(w)
  scene = get(_scenes, id, nothing)
  scene === nothing && return
  update_scroll_hover!(w, scene, Vec2{px}(-1px, -1px))
  update_hover!(w, scene)
  nothing
end

update_hover!(w::Window, scene::ConcreteRect, pos=w.mouse) = begin
  id = objectid(w)
  chain = id in _mouse_away ? SemanticUI[] : hover_chain(hittest(w, scene, pos))
  old = get(_hovered, id, SemanticUI[])
  # A node can change its cursor while the mouse stays over it, e.g. when a key goes down.
  # An open menu is over the rest of the window: a hand over its items, and an arrow everywhere else.
  behind_popup = key_popup(w) !== nothing && popup_at(w, pos) === nothing
  # A tool draws over the app and its popups, and sees the mouse first, so it says the cursor first
  t = get(_tools, id, nothing)
  shape = t === nothing ? nothing : tool_cursor(t, w, pos)
  set_cursor!(w, shape !== nothing ? shape : behind_popup ? :arrow : something((cursor(n) for n in chain)..., :arrow))
  _hovered[id] = chain
  # A node that `describe` makes afresh on each frame is still the node it was
  length(chain) == length(old) && (isempty(chain) || same(chain[1], old[1])) && return false
  # The hover style changes the next frame, so make sure there is one
  isopen(w) && wake!()
  true
end

"Open a URL or file with the system's default application"
open_url(url::AbstractString) = begin
  if Sys.iswindows()
    # Windows itself takes any address. Its `cmd` would cut one at an &, and run what comes after as a command.
    wide(s) = push!(transcode(UInt16, String(s)), 0x0000)
    # The call can last as long as a window of Windows's own does, like its list of apps to choose from. So it has a
    # thread of its own, and the app's window goes on. The programs that Windows asks need COM on that thread.
    Threads.@spawn begin
      ready = @ccall "ole32".CoInitializeEx(C_NULL::Ptr{Cvoid}, 6::UInt32)::Int32
      @ccall gc_safe=true "shell32".ShellExecuteW(C_NULL::Ptr{Cvoid}, wide("open")::Ptr{UInt16}, wide(url)::Ptr{UInt16}, C_NULL::Ptr{UInt16}, C_NULL::Ptr{UInt16}, 1::Cint)::Ptr{Cvoid}
      ready >= 0 && @ccall "ole32".CoUninitialize()::Cvoid
    end
    return nothing
  end
  cmd = Sys.isapple() ? `open $url` : `xdg-open $url`
  run(pipeline(cmd, stdout=devnull, stderr=devnull), wait=false)
  nothing
end

const _captured = Dict{UInt, SemanticUI}()

is_mouse_button(::KeyPress{K}) where K =
  K == Keys.mouse_left || K == Keys.mouse_right || K == Keys.mouse_middle
is_mouse_button(_) = false

is_mouse_release(::KeyRelease{K}) where K =
  K == Keys.mouse_left || K == Keys.mouse_right || K == Keys.mouse_middle
is_mouse_release(_) = false

# For each window, the node that a click started on, until the mouse button comes up: see `click_starts!`
const _clicks = Dict{UInt, SemanticUI}()

"""
Give the release `e` of a mouse button to the node that the button went down on,
and to each node above it, as the moves of a drag go there. If none of them
takes it, it goes on to the node that has the keyboard and the nodes above that
one. No node gets it twice.
"""
route_release(w::Window, e) = begin
  id = objectid(w)
  pressed = pop!(_captured, id)
  seen = Base.IdSet{Any}()
  try
    for start in (pressed, w.focus)
      node = start
      while node isa SemanticUI && !(node in seen)
        push!(seen, node)
        on(node, e) === handled && return
        node = semantic_parent(node)
      end
    end
  finally
    delete!(_clicks, id)
  end
end

"""
A button acts when the mouse button comes up over it, not when it goes down, as
a Mac's buttons do. So you can still move off it to change your mind. Its
handler of the press calls `click_starts!`, and its handler of the release calls
`click_ends!` with what a click does:

    onkey(b::MyButton, e::KeyPress{Keys.mouse_left}) = (click_starts!(b, e); handled)
    onkey(b::MyButton, e::KeyRelease{Keys.mouse_left}) = click_ends!(() -> b.act(), b, e)

The release goes first to the node that the mouse button went down on, so the
button gets it even when another node has the keyboard.
"""
click_starts!(node::SemanticUI, e) = (_clicks[objectid(e.window)] = node; nothing)

"""
End the click that `click_starts!` began on `node`, as the mouse button comes
up: call `act()` if the mouse is still over `node`. Gives `handled` for the
release of a click on `node`, and `nothing` for any other release, which then
goes on to the nodes above.
"""
click_ends!(act, node::SemanticUI, e) = begin
  w = e.window
  id = objectid(w)
  get(_clicks, id, nothing) === node || return nothing
  delete!(_clicks, id)
  r = rect(node)
  r !== nothing && inside(r, w.mouse) && act()
  handled
end

# Scrollbar dragging, per window: the Scroll being dragged, the track it
# moves along, and how far below the thumb's top edge it was grabbed.
const _scroll_drag = Dict{UInt, NamedTuple}()

"The Scroll whose scrollbar thumb is under `pos`, along with its geometry"
thumb_at(rect::ConcreteRect, pos) = begin
  inside(rect, pos) || return nothing
  # Later children draw on top, so their thumbs come first
  for child in Iterators.reverse(rect.children)
    child isa ConcreteRect || continue
    found = thumb_at(child, pos)
    found === nothing || return found
  end
  rect.from isa Scroll || return nothing
  scrollbar_visible(rect.from) || return nothing
  g = scrollbar_geometry(rect, rect.from)
  g === nothing && return nothing
  (g.x - 4px <= pos[1] <= g.x + g.width + 4px && g.thumb_y <= pos[2] <= g.thumb_y + g.thumb_h) || return nothing
  (scroll=rect.from, geometry=g)
end

start_scroll_drag!(w::Window, scene, pos) = begin
  found = thumb_at(scene, pos)
  found === nothing && return false
  (;scroll, geometry) = found
  scroll.dragging = true
  _scroll_drag[objectid(w)] = (scroll=scroll, geometry=geometry, grab=pos[2] - geometry.thumb_y)
  true
end

drag_scroll!(w::Window, pos) = begin
  drag = get(_scroll_drag, objectid(w), nothing)
  drag === nothing && return false
  g = drag.geometry
  travel = max(1px, g.height - g.thumb_h)
  ratio = clamp((pos[2] - drag.grab - g.y) / travel, 0.0, 1.0)
  drag.scroll.offset = ratio * g.range
  true
end

end_scroll_drag!(w::Window) = begin
  drag = pop!(_scroll_drag, objectid(w), nothing)
  drag === nothing && return false
  drag.scroll.dragging = false
  true
end

"""
Read where the cursor is from the OS window. A click can arrive with no move before it,
like the click that brings an inactive window to the front, so the last move
event may be out of date.
"""
sync_mouse!(w::Window) = begin
  !isopen(w) && return
  pos = cursor_pos(w)
  pos == w.mouse && return
  w.mouse = pos
  scene = get(_scenes, objectid(w), nothing)
  scene === nothing || update_hover!(w, scene, pos)
end

# The last key or button that went down in each window, and its keycode
const _last_press = Dict{UInt, Tuple{Any,Int}}()

"""
The last key or mouse button that went down in window `w`, and its keycode, or
`nothing`. A node told that a key came up can tell a tap of that key alone from
a shortcut: in a shortcut another key went down after it, even one that a field
took. The keycode tells keys apart that `Keys` has one name for, as the Cmd at
the right of the space bar and the one at the left.
"""
last_press(w) = get(_last_press, objectid(w), nothing)

onkey(w::Window, e) = begin
  note_press!(w, e)
  route_key(w, e)
  # An open window is told what each key types. One that isn't open, as in a test, has no keyboard
  # to ask, so its keys type what they would on a US keyboard.
  if !isopen(w)
    char = us_char(e, w)
    char === nothing || ontype(w, Typed(char, w))
  end
  nothing
end

note_press!(w, e::KeyPress{K}) where K = (_last_press[objectid(w)] = (K, e.keycode); nothing)
note_press!(w, e) = nothing

"Give a key or mouse button event to the part of the window it's for"
route_key(w::Window, e) = begin
  id = objectid(w)
  if is_mouse_button(e)
    delete!(_mouse_away, id)     # a click can be the first sign that the mouse is back
    sync_mouse!(w)
  end
  t = get(_tools, id, nothing)
  t !== nothing && tool_input(t, w, e) && return
  if is_mouse_button(e)
    tell_away!(w, w.mouse)
    popup = popup_at(w, w.mouse)
    if popup !== nothing
      close_over!(w, popup, w.mouse) && return
      # A click in a popup goes to the node under it, and never to the app behind
      target = hittest(popup.scene, w.mouse)
      target === nothing || (_captured[id] = target; emit(target, e))
      return
    elseif key_popup(w) !== nothing
      # A click outside closes every popup that takes input, and the app doesn't see it
      foreach(p -> dismiss!(w, p), filter(p -> p.input && p.modal, collect(popups(w))))
      return
    end
  elseif e isa KeyPress
    # A popup sees a key before the node that has the keyboard, and Escape closes it
    popup = key_popup(w)
    if popup !== nothing
      popup.content isa SemanticUI && emit(popup.content, e) === handled && return
      e isa KeyPress{Keys.escape} && return dismiss!(w, popup)
    end
  end
  scene = get(_scenes, id, nothing)
  e isa KeyRelease{Keys.mouse_left} && end_scroll_drag!(w) && return
  if e isa KeyPress{Keys.mouse_left} && scene !== nothing && start_scroll_drag!(w, scene, w.mouse)
    return
  end
  if is_mouse_button(e)
    target = hittest(w)
    if target !== nothing
      _captured[id] = target
      press(target, e)
    end
  elseif is_mouse_release(e) && haskey(_captured, id)
    route_release(w, e)
  elseif w.focus !== nothing
    # A Tab that a field and the nodes above it have no use for goes on to the next field
    emit(w.focus, e) === handled || (e isa KeyPress{Keys.tab} && tabstop(w.focus) && tab!(w, Keys.shft in w.keys ? -1 : 1))
  elseif e isa KeyPress && scene !== nothing
    scroll_by_key!(w, scene, e)
  end
end

"Add the nodes that Tab stops at to `found`, in the order that the layout `ui` has them"
tabstops!(found, ui::ConcreteRect) = begin
  from = ui.from
  node = from isa GeometricUI ? from.from : nothing
  node isa SemanticUI && tabstop(node) && !any(n -> n === node, found) && push!(found, node)
  foreach(child -> tabstops!(found, child), ui.children)
  found
end
tabstops!(found, _) = found

"""
Give the keyboard to the tab stop after the one that has it, or with `by` -1 to
the one before. A popup that takes the keys keeps Tab among its own tab stops.
It returns `handled` when the keyboard moved. See `tabstop`.
"""
tab!(w::Window, by::Int=1) = begin
  popup = key_popup(w)
  scene = popup !== nothing && popup.scene !== nothing ? popup.scene : get(_scenes, objectid(w), nothing)
  scene === nothing && return nothing
  stops = tabstops!(SemanticUI[], scene)
  isempty(stops) && return nothing
  at = findfirst(n -> n === w.focus, stops)
  next = stops[at === nothing ? (by > 0 ? 1 : length(stops)) : mod1(at + by, length(stops))]
  next === w.focus && return nothing
  focus(next)
  tabbed!(next)
  handled
end

"Walk a concrete tree and return the deepest ConcreteRect whose
geometric source is a Scroll and that contains `pos`. A Scroll that's
drawn over another one is found first. Returns nothing
if the cursor isn't inside any scroll viewport. Bails on each
out-of-bounds rect immediately, so cost is O(depth + matching siblings)
not O(tree size)."
find_scroll_at(::Any, _) = nothing
find_scroll_at(rect::ConcreteRect, pos) = begin
  inside(rect, pos) || return nothing
  # Later children draw on top
  for child in Iterators.reverse(rect.children)
    found = find_scroll_at(child, pos)
    found === nothing || return found
  end
  rect.from isa Scroll ? rect : nothing
end

"The first Scroll in a concrete tree, searching breadth first"
first_scroll(rect::ConcreteRect) = begin
  queue = ConcreteUI[rect]
  while !isempty(queue)
    node = popfirst!(queue)
    node isa ConcreteRect || continue
    node.from isa Scroll && return node
    append!(queue, node.children)
  end
  nothing
end

scroll_step(rect, ::KeyPress{Keys.down}) = 50px
scroll_step(rect, ::KeyPress{Keys.up}) = -50px
scroll_step(rect, ::KeyPress{Keys.pagedown}) = rect.height - 40px
scroll_step(rect, ::KeyPress{Keys.pageup}) = 40px - rect.height
scroll_step(rect, ::KeyPress{Keys.space}) = rect.height - 40px
scroll_step(rect, ::KeyPress{Keys.home}) = px(-Inf)
scroll_step(rect, ::KeyPress{Keys._end}) = px(Inf)
scroll_step(rect, _) = nothing

"When nothing has keyboard focus, arrow and page keys scroll the Scroll under
the cursor, or the first one in the window."
scroll_by_key!(w::Window, scene, e) = begin
  rect = something(find_scroll_at(scene, w.mouse), first_scroll(scene), Some(nothing))
  rect === nothing && return
  step = scroll_step(rect, e)
  step === nothing && return
  scroll = rect.from::Scroll
  scroll.offset = clamp(scroll.offset + step, 0px, max(0px, scroll.content_height - rect.height))
end

# Per-window memo of which Scroll is currently hovered. Lets the
# mouse-move handler bail on the common case (cursor stays inside the
# same scroll, or stays outside all scrolls) without ever touching the
# tree past the find_scroll_at walk.
const _hovered_scroll = Dict{UInt, Scroll}()

update_scroll_hover!(w, scene::ConcreteRect, pos) = begin
  id = objectid(w)
  rect = find_scroll_at(scene, pos)
  current = rect === nothing ? nothing : rect.from::Scroll
  prev = get(_hovered_scroll, id, nothing)
  if prev !== nothing && (current === nothing || getfield(prev, :state) !== getfield(current, :state))
    prev.hover = false
    prev.thumb_hover = false
  end
  if current === nothing
    delete!(_hovered_scroll, id)
  else
    current.hover = true
    g = scrollbar_geometry(rect, current)
    current.thumb_hover = g !== nothing && g.x - 4px <= pos[1] && g.thumb_y <= pos[2] <= g.thumb_y + g.thumb_h
    _hovered_scroll[id] = current
  end
end

# macOS says if a mouse wheel or a trackpad sent the scroll. A test can say it with `wheel`.
onscroll(w::Window, delta::Vec2{px}) = onscroll(w, delta, scrolled_by_wheel())
onscroll(w::Window, delta::Vec2{px}, wheel::Bool) = begin
  id = objectid(w)
  t = get(_tools, id, nothing)
  t !== nothing && tool_input(t, w, delta) && return
  # The wheel is for the popup under the mouse, or for the app when there's none
  popup = popup_at(w, w.mouse)
  scene = popup === nothing ? get(_scenes, id, nothing) : popup.scene
  target = popup === nothing ? hittest(w) : hittest(scene, w.mouse)
  target !== nothing && emit(target, MouseScroll(delta, w, wheel)) === handled && return
  scene === nothing && return
  rects = scrolls_at(scene, w.mouse)
  step = -delta[2] * 30
  (isempty(rects) || step == 0px) && return
  room(rect) = max(0px, rect.from.content_height - rect.height)
  moves(rect) = step < 0px ? rect.from.offset > 0px : rect.from.offset < room(rect)
  # A run of the wheel stays with the Scroll it began in. A new run moves the
  # innermost Scroll that has somewhere to go, so a Scroll at its end lets the
  # one round it move.
  last = get(_wheel, id, nothing)
  i = last !== nothing && time() - last[2] < WHEEL_RUN ? findfirst(r -> getfield(r.from, :state) === last[1], rects) : nothing
  i === nothing && (i = something(findfirst(moves, rects), 1))
  rect = rects[i]
  scroll = rect.from::Scroll
  scroll.offset = clamp(scroll.offset + step, 0px, room(rect))
  _wheel[id] = (getfield(scroll, :state), time())
  nothing
end

# What the wheel last scrolled in each window, and when. A page that's moving
# doesn't stop when a smaller Scroll comes under the mouse.
const _wheel = Dict{UInt,Tuple{Any,Float64}}()
const WHEEL_RUN = 0.2   # seconds. Wheel events closer together than this are one run.

"""
Each Scroll under `pos`, the innermost first. Later children draw on top, so
when two children that overlap both have a Scroll under `pos`, only the one on
top's count: a list over a page takes the wheel, and the page under it doesn't.
"""
scrolls_at(::Any, pos, out=ConcreteRect[]) = out
scrolls_at(rect::ConcreteRect, pos, out=ConcreteRect[]) = begin
  inside(rect, pos) || return out
  for child in Iterators.reverse(rect.children)
    found = length(out)
    scrolls_at(child, pos, out)
    length(out) > found && break
  end
  rect.from isa Scroll && push!(out, rect)
  out
end

onmouse(w::Window, e::MouseMove) = begin
  id = objectid(w)
  x, y = e.position
  0px <= x < w.size[1] && 0px <= y < w.size[2] && delete!(_mouse_away, id)
  t = get(_tools, id, nothing)
  t !== nothing && tool_input(t, w, e) && return
  drag_scroll!(w, e.position) && return
  scene = get(_scenes, id, nothing)
  if scene !== nothing
    update_scroll_hover!(w, scene, e.position)
    update_hover!(w, scene, e.position)
  end
  # Hide tooltip before emit — if still hovered, Tooltip's onmouse will re-show it
  hide_tooltip!(w)
  popup = popup_at(w, e.position)
  if popup !== nothing
    target = hittest(popup.scene, e.position)
    target === nothing || emit(target, e)
    return
  end
  # While a menu is open the app behind it doesn't follow the mouse
  key_popup(w) === nothing || return
  captured = get(_captured, id, nothing)
  if captured !== nothing
    if Keys.mouse_left in w.keys || Keys.mouse_right in w.keys || Keys.mouse_middle in w.keys
      emit(captured, e)
      return
    end
    delete!(_captured, id)
  end
  target = hittest(w, e.position)
  if target !== nothing
    emit(target, e)
  elseif w.focus !== nothing
    emit(w.focus, e)
  end
end

export draw, ui, hittest, last_press, emit, handled, ontaken, rect, scene, clipboard, clipboard!, popup!, close_popup!, show_menu!, hide_menu!, show_tooltip!, hide_tooltip!, ishovered, cursor, open_url,
       invalidate_layout!, set_tool!, clear_tool!, window_tool, app_size, draw_tool, draw_tool_under, tool_draws, tool_input, tool_cursor, inside, offset!,
       frame_stats, FrameStats, semantic_source, viewport, redraw_in!, MouseScroll, Pinch, onpinch, placed!, click_starts!, click_ends!
