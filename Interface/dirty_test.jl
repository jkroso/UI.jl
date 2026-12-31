@use Test: @test, @testset
@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/Font.jl/units" px
@use "github.com/jkroso/MiniFB.jl" Window MouseMove onmouse onscroll
@use "github.com/jkroso/MiniFB.jl/skia" rectangle copy_sampling
@use Colors: RGB, RGBA
@use Skia
@use GeometryBasics: Vec2
@use Random: Xoshiro
@use "./abstract" SemanticUI WrapMode TextAlign describe inputs reuse! skipping paint_key paint_bounds paint_dirty reads_under add_child! detach! mixin!
@use "./Geometric"...
@use "./Specific" ConcreteRect
@use "./draw" frame draw scene frame_stats popup! popups close_popup!

@def mutable struct DirtyApp <: SemanticUI
  accent::RGB{Float64} = RGB(0.2, 0.5, 0.9)
  scroll::Scroll = Scroll(width(grow=GrowType.Grow), height(grow=GrowType.Grow), scrollbar=ScrollbarMode.never)
  overlay::Bool = false
end

describe(a::DirtyApp) = begin
  items = [Box(width(grow=GrowType.Grow), height(30px),
               background(i == 2 ? a.accent : iseven(i) ? RGB(0.92, 0.92, 0.95) : RGB(0.82, 0.86, 0.92)),
               Text("Row $i", size=14px, color=RGB(0.1, 0.1, 0.1))) for i in 1:25]
  content = reuse!(a.scroll, Column(width(grow=GrowType.Grow), Alignment.Start, items...))
  body = Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), background(RGB(1.0, 1.0, 1.0)), content)
  a.overlay || return body
  topbar = Row(width(grow=GrowType.Grow), height(36px), Alignment.Center,
               background(RGBA(0.95, 0.95, 0.98, 0.75)),
               Text("Floating TopBar", size=13px, color=RGB(0.05, 0.05, 0.05)))
  Stack(width(grow=GrowType.Grow), height(grow=GrowType.Grow), Alignment.Start, body, topbar)
end

full_frame(w) = begin
  old = skipping[]
  skipping[] = false
  try
    copy(frame(w))
  finally
    skipping[] = old
  end
end

@testset "Dirty-rect repaint and scroll-blit match full redraw bit-for-bit" begin
  app = DirtyApp()
  w = Window(app, size=(300px, 240px))
  # Initial full paint
  p0 = copy(frame(w))
  @test p0 == full_frame(w)
  # Re-warm retained snapshot
  frame(w)

  # 1) Idle frame: zero dirty rects, pixels unchanged
  p_idle = copy(frame(w))
  @test frame_stats(w).dirty_rects == 0 && !frame_stats(w).scroll_blitted
  @test p_idle == p0

  # 2) Local mutation: change row 2 accent color
  app.accent = RGB(0.9, 0.3, 0.2)
  p_dirty = copy(frame(w))
  @test frame_stats(w).dirty_rects == 1 && frame_stats(w).dirty_area < 0.2 && !frame_stats(w).scroll_blitted
  @test p_dirty == full_frame(w)
  frame(w)

  # 3) Scroll down by 40px (scroll-blit)
  app.scroll.offset = 40px
  p_down = copy(frame(w))
  @test frame_stats(w).scroll_blitted && frame_stats(w).dirty_area < 0.25
  @test p_down == full_frame(w)
  frame(w)

  # 4) Scroll back up by 25px (scroll-blit)
  app.scroll.offset = 15px
  p_up = copy(frame(w))
  @test frame_stats(w).scroll_blitted && frame_stats(w).dirty_area < 0.2
  @test p_up == full_frame(w)
  frame(w)

  # 5) Scroll with translucent floating TopBar overlay over Scroll
  app.overlay = true
  frame(w)
  frame(w)
  app.scroll.offset = 75px
  p_ov_down = copy(frame(w))
  @test frame_stats(w).scroll_blitted && frame_stats(w).dirty_area < 0.45
  @test p_ov_down == full_frame(w)
  frame(w)
  app.scroll.offset = 35px
  p_ov_up = copy(frame(w))
  @test frame_stats(w).scroll_blitted && frame_stats(w).dirty_area < 0.45
  @test p_ov_up == full_frame(w)
end

@def mutable struct BlinkBox <: SemanticUI
  on::Bool = true
end
describe(::BlinkBox) = Box(width(100px), height(60px), background(RGB(0.95, 0.95, 0.95)))
paint_key(b::BlinkBox, ::ConcreteRect) = b.on
paint_dirty(::BlinkBox, ui::ConcreteRect, prev, cur) = [(Float64(ui.left.value) + 18.0, Float64(ui.top.value) + 8.0, 8.0, 24.0)]
draw(ctx, size, ui::ConcreteRect, b::BlinkBox) = b.on && rectangle(ctx, ui.left + 20px, ui.top + 10px, 2px, 20px, background=RGB(0.0, 0.0, 0.0), border=0px)

@testset "Custom paint_key and paint_dirty match full redraw bit-for-bit" begin
  b = BlinkBox(on=true)
  w = Window(Box(width(100px), height(60px), b), size=(100px, 60px))
  frame(w)
  b.on = false
  p_off = copy(frame(w))
  @test frame_stats(w).dirty_rects == 1 && frame_stats(w).dirty_area < 0.1
  @test p_off == full_frame(w)
  frame(w)
  b.on = true
  p_on = copy(frame(w))
  @test frame_stats(w).dirty_rects == 1 && frame_stats(w).dirty_area < 0.1
  @test p_on == full_frame(w)
end

# A lens that shows what's 10px above it. It paints at the foot of the window, wherever its own box is.
@def mutable struct Periscope <: SemanticUI
  painted::Int = 0
end
describe(::Periscope) = Box(width(1px), height(1px))
paint_bounds(::Periscope, ui::ConcreteRect) = (20.0, 140.0, 100.0, 40.0)
paint_key(::Periscope, ::ConcreteRect) = nothing
reads_under(::Periscope) = 10
draw(ctx, size, ui::ConcreteRect, s::Periscope) = begin
  s.painted += 1
  surface = Skia.sk_canvas_get_surface(ctx)
  image = Skia.sk_surface_make_image_snapshot(surface)
  from, to = Ref(Skia.sk_rect_t(20, 130, 120, 170)), Ref(Skia.sk_rect_t(20, 140, 120, 180))
  Skia.sk_canvas_draw_image_rect(ctx, image, from, to, copy_sampling, C_NULL, Skia.SRC_RECT_CONSTRAINT_FAST)
  Skia.sk_image_unref(image)
end

@def mutable struct ScopeApp <: SemanticUI
  colours::Vector{RGB{Float64}} = [RGB(0.9, 0.9, i / 10) for i in 1:10]
  scope::Periscope = Periscope()
end
describe(a::ScopeApp) =
  Stack(width(grow=GrowType.Grow), height(grow=GrowType.Grow), Alignment.Start,
    Column(width(grow=GrowType.Grow), [Box(width(grow=GrowType.Grow), height(20px), background(c)) for c in a.colours]...),
    a.scope)

@testset "What reads the pixels under it is painted again when they are, and only then" begin
  app = ScopeApp()
  w = Window(app, size=(200px, 200px))
  frame(w); frame(w)
  n = app.scope.painted
  frame(w)
  @test app.scope.painted == n && frame_stats(w).dirty_rects == 0
  # A row far from it changes
  app.colours[2] = RGB(0.1, 0.2, 0.3)
  shown = copy(frame(w))
  @test app.scope.painted == n && frame_stats(w).dirty_area < 0.2
  @test shown == full_frame(w)
  # Then one that it reads, just above it, and one behind it
  for i in (7, 8, 9)
    frame(w)
    n = app.scope.painted
    app.colours[i] = RGB(0.8, 0.1, 0.1i)
    shown = copy(frame(w))
    @test app.scope.painted == n + 1 && frame_stats(w).dirty_area < 0.5
    @test shown == full_frame(w)
  end
end

# A window that paints only what changed shows exactly what one that paints everything does. Make the
# same changes to two copies of a page, one with skipping and one without, and compare their pixels.
# Most of the page is out of sight, and what comes into sight has to be painted whole.
@def mutable struct Leaf <: SemanticUI
  text::String = ""
  tall::Bool = false
  lifted::Bool = false    # it has a shadow, which reaches past its box and the one around it
  above::Bool = false     # it has a tag that's drawn over what's near it
  inner::Bool = false     # it has a Scroll of its own
  turned::Bool = false    # it's drawn turned a little
end
inputs(l::Leaf) = (l.text, l.tall, l.lifted, l.above, l.inner, l.turned)
describe(l::Leaf) = begin
  row = Row(width(grow=GrowType.Grow), height(min=l.tall ? 44px : 22px), padding(4px), Alignment.Center,
            background("white"), Text(l.text, size=12px))
  l.lifted && mixin!(row, shadow(0px, 3px, 6px))
  l.turned && (row.rotate = 2.0)
  l.above && mixin!(row, Box(width(max=1px), height(max=1px), Alignment.Start, clip=true,
                             Box(width(min=30px), height(min=16px), background("orange"), above=true, offset_y=8px)))
  l.inner && mixin!(row, Scroll(width(40px), height(20px), Column((Box(width(40px), height(9px), background(c)) for c in ("red", "green", "blue", "grey"))...)))
  Box(width(grow=GrowType.Grow), padding(6px, 2px), row)
end
paint_key(l::Leaf, ::ConcreteRect) = l.tall
draw(ctx, size, ui::ConcreteRect, l::Leaf) = l.tall && rectangle(ctx, ui.left + 1px, ui.top + 3px, 3px, ui.height - 6px, background=RGB(0.8, 0.2, 0.2))

@def mutable struct LeafPage <: SemanticUI
  # No scrollbar: Skia blends the edge of its round end a little differently when only a part of it is painted
  scroll::Scroll = Scroll(width(grow=GrowType.Grow), height(grow=GrowType.Grow), scrollbar=ScrollbarMode.never)
  bar::px = 20px
end
describe(p::LeafPage) = Column(width(grow=GrowType.Grow), height(grow=GrowType.Grow), Alignment.Start, background("whitesmoke"),
  Box(width(grow=GrowType.Grow), height(p.bar), background("steelblue")),
  reuse!(p.scroll, Column(width(grow=GrowType.Grow), p.children...)))

"""
Make one change, picked by `rng`, to the page in `w`. A page with a leaf that's turned, or one
with something above the rest, is painted whole, so only a page with `odd` leaves gets those.
"""
change_leaf!(rng, w, page, odd) = begin
  leaves = collect(page.children)
  leaf = rand(rng, leaves)
  kind = rand(rng, odd ? (1:13) : [1, 2, 4, 6, 7, 8, 9, 10, 11, 12, 13])
  kind == 1 ? (leaf.text = join(rand(rng, ["quick", "brown", "fox", "jumps"], 3), " ")) :
  kind == 2 ? (leaf.tall = !leaf.tall) :
  kind == 3 ? (leaf.above = !leaf.above) :
  kind == 4 ? (leaf.inner = !leaf.inner) :
  kind == 5 ? (leaf.turned = !leaf.turned) :
  kind == 6 ? (page.bar = rand(rng, 10:10:60) * 1px) :
  kind == 7 ? add_child!(page, Leaf(text="new")) :
  kind == 8 ? detach!(leaf) :
  kind == 9 ? (leaf.lifted = !leaf.lifted) :
  onscroll(w, Vec2{px}(0px, rand(rng, (-3, -1, -0.5, 0.5, 1, 3)) * 1px), false)
end

@testset "Random changes to a page that scrolls match full redraw bit-for-bit" begin
  "Draw a page after each of 150 changes. Gives each frame's pixels, and how many frames painted only a part."
  drawn(seed, skip) = begin
    rng = Xoshiro(seed)
    page = LeafPage([Leaf(text="Leaf $i") for i in 1:40]...)
    w = Window(page, size=(220px, 260px))
    skipping[] = skip
    try
      frame(w)
      onmouse(w, MouseMove(Vec2{px}(100px, 150px), w)); w.mouse = Vec2{px}(100px, 150px)
      parts = 0
      shots = map(1:150) do _
        change_leaf!(rng, w, page, seed > 3)
        shot = copy(frame(w))
        parts += 0 <= frame_stats(w).dirty_rects
        shot
      end
      shots, parts
    finally
      skipping[] = true
    end
  end
  for seed in 1:4
    (shots, parts), (full, _) = drawn(seed, true), drawn(seed, false)
    @test parts > (seed > 3 ? 0 : 50)
    @test findfirst(i -> shots[i] != full[i], eachindex(full)) === nothing
  end
end

# A part of a line can paint outside of the line. A scroll moves the pixels that stay in sight, so it has to
# notice a line outside of them that starts or stops painting on them.
@def mutable struct Line <: SemanticUI
  i::Int = 0
  look::Symbol = :plain
end
inputs(l::Line) = (l.i, l.look)
describe(l::Line) = begin
  bar = Box(width(180px), height(20px), background(isodd(l.i) ? "white" : "lightyellow"))
  l.look === :shadow && mixin!(bar, shadow(0px, 0px, 0px, spread=30px))
  l.look === :flag && mixin!(bar, Box(width(30px), height(10px), background("red"), offset_y=-24px))
  bar
end
@def mutable struct LinePage <: SemanticUI
  scroll::Scroll = Scroll(width(200px), height(200px), scrollbar=ScrollbarMode.never)
  block::Bool = false     # the lines are in one side of a row, so the page scrolls as one long block
end
describe(p::LinePage) = begin
  lines = Column(p.children...)
  Column(width(grow=GrowType.Grow), height(grow=GrowType.Grow), Alignment.Start,
    reuse!(p.scroll, p.block ? Row(Alignment.Start, lines, Box(width(10px), height(800px), background("green"))) : lines))
end

@testset "A scroll repaints what a line outside of it paints on it" begin
  "Scroll by `dy` as line `n` changes its look. Gives the pixels, and whether some were moved."
  scrolled(skip, block, n, was, look, from, dy) = begin
    page = LinePage([Line(i=i) for i in 1:40]..., block=block)
    line = collect(page.children)[n]; line.look = was
    w = Window(page, size=(220px, 220px))
    skipping[] = skip
    try
      frame(w); page.scroll.state.offset = from; frame(w)
      page.scroll.state.offset = from + dy; line.look = look
      copy(frame(w)), frame_stats(w).scroll_blitted
    finally
      skipping[] = true
    end
  end
  # 200px are in sight, so line 16 is just below them at 90px, and line 5 is just above them at 105px
  for block in (false, true), change in ((16, :plain, :shadow, 90px, 4px), (5, :shadow, :plain, 105px, 4px),
                                         (16, :flag, :flag, 92px, 10px), (16, :flag, :flag, 102px, -10px))
    (part, moved), (full, _) = scrolled(true, block, change...), scrolled(false, block, change...)
    @test part == full
    @test block || moved
  end
end

# A dot that's painted on each frame, at the side of a block that's as tall as the window
@def mutable struct Pulse <: SemanticUI
  beats::Int = 0
end
describe(::Pulse) = Box(width(20px), height(20px))
draw(ctx, size, ui::ConcreteRect, p::Pulse) = rectangle(ctx, ui.left, ui.top, 20px, 20px, background=RGB((p.beats += 1; p.beats % 7) / 7, 0.5, 0.2), border=0px)

@testset "A scroll paints only the part of a block that changes on its own" begin
  scrolled(skip) = begin
    page = Scroll(width(200px), height(200px), scrollbar=ScrollbarMode.never,
      Column((Row(width(200px), height(400px), Alignment.Start, background(c), Text("Block $c", size=14px), Pulse()) for c in ("pink", "tan", "lightblue"))...))
    w = Window(Box(width(220px), height(220px), background("white"), page), size=(220px, 220px))
    skipping[] = skip
    try
      map((0px, 30px, 60px, 45px, 390px, 410px)) do at
        page.state.offset = at
        copy(frame(w)), frame_stats(w).scroll_blitted, frame_stats(w).dirty_area
      end
    finally
      skipping[] = true
    end
  end
  part, full = scrolled(true), scrolled(false)
  @test all(i -> part[i][1] == full[i][1], eachindex(full))
  @test all(i -> part[i][2] && part[i][3] < 0.3, (2, 3, 4, 6))
  @test !part[5][2]        # nothing of the frame before is still in sight
end

# A menu or a tooltip over the page doesn't make the window paint all of itself on each frame
@testset "Popups paint only what changed" begin
  "Draw a page as `steps` change it. Gives each frame's pixels, and the share of the window that each painted."
  popup_frames(skip, steps) = begin
    page = LeafPage([Leaf(text="Leaf $i") for i in 1:40]...)
    w = Window(page, size=(220px, 260px))
    skipping[] = skip
    try
      frame(w)
      shots = map(steps) do step
        step(w, page)
        copy(frame(w)), frame_stats(w).dirty_area
      end
      first.(shots), last.(shots)
    finally
      skipping[] = true
    end
  end
  list(color) = Column(width(80px), background("white"), (Box(width(80px), height(20px), background(c)) for c in ("pink", color, "tan"))...)
  still(w, page) = nothing
  steps = [
    (w, page) -> popup!(w, list("red"), anchor=(60px, 60px, 20px, 20px), key=:list),
    still,
    (w, page) -> first(popups(w)).content = list("blue"),
    (w, page) -> collect(page.children)[3].text = "under the list",
    (w, page) -> onscroll(w, Vec2{px}(0px, -1px), false),
    (w, page) -> popup!(w, Box(width(30px), height(30px), background("green")), anchor=(100px, 90px, 10px, 10px), key=:over, modal=false),
    (w, page) -> close_popup!(w, :list),
    still,
    (w, page) -> close_popup!(w, :over),
    still]
  (part, areas), (full, _) = popup_frames(true, steps), popup_frames(false, steps)
  @test findfirst(i -> part[i] != full[i], eachindex(full)) === nothing
  @test all(areas[[2, 8, 10]] .== 0)          # nothing changed
  @test all(0 .< areas[[1, 3, 4, 6, 7, 9]] .< 0.3)   # a part did
  @test areas[3] < areas[1]                   # one row of the list, and not all of it
end

@testset "a popup moves over an unchanged layout" begin
  w = Window(Box(width(220px), height(120px), background("white")), size=(220px, 120px))
  blank = copy(frame(w))
  popup!(w, Box(width(30px), height(20px), background("green")), anchor=(20px, 20px))
  first_frame = copy(frame(w))
  layout = scene(w)
  first(popups(w)).anchor = (120px, 60px, 0px, 0px)
  moved = copy(frame(w))
  @test scene(w) === layout
  @test 0 < frame_stats(w).dirty_area < 0.2
  @test moved != first_frame
  close_popup!(w, :popup)
  @test frame(w) == blank
  popup!(w, Box(width(30px), height(20px), background("green")), anchor=(120px, 60px))
  @test moved == full_frame(w)
end

# A box that's outside of the part that's painted can hold something that reaches into it
@testset "What reaches out of its box is painted with what's beside it" begin
  cell(content) = Box(width(40px), height(30px), content)
  "Draw something that's too wide for its cell, then the same with a popup over the end of it"
  drawn_cell(skip, content, x) = begin
    w = Window(Row(width(220px), height(120px), Alignment.Start, background("white"), Box(width(80px)), cell(content)), size=(220px, 120px))
    skipping[] = skip
    try
      frame(w)
      popup!(w, Box(width(10px), height(6px), background("green")), anchor=(x, 6px, 0px, 0px))
      opened = copy(frame(w)); area = frame_stats(w).dirty_area
      close_popup!(w, :popup)
      opened, copy(frame(w)), area
    finally
      skipping[] = true
    end
  end
  name(align) = Text("a long file name", size=12px, wrap=WrapMode.none, align=align)
  for (content, x) in ((() -> Box(width(90px), height(12px), background("gold")), 140px),
                       (() -> name(TextAlign.Left), 140px), (() -> name(TextAlign.Center), 130px),
                       (() -> name(TextAlign.Center), 60px), (() -> name(TextAlign.Right), 50px))
    part, full = drawn_cell(true, content(), x), drawn_cell(false, content(), x)
    @test part[1] == full[1] && part[2] == full[2]
    @test part[3] < 0.2
  end
end

@testset "What reaches into sight is painted when its box is out of sight" begin
  lines = Column((Box(width(100px), height(20px), Box(width(100px), height(20px), background(c), offset_y=15px)) for c in ("red", "blue", "gold", "tan"))...)
  scroll = Scroll(width(100px), height(40px), scrollbar=ScrollbarMode.never, lines)
  w = Window(Box(width(100px), height(40px), scroll), size=(100px, 40px))
  frame(w); scroll.state.offset = 22px
  img = copy(frame(w))
  @test RGB(img[4, 100]) == RGB(1, 0, 0)     # the first line ends at 20px, and what's in it at 35px
  @test img == full_frame(w)
end

# A list that draws a line down its left edge itself, and says that it paints only there
@def mutable struct LinedList <: SemanticUI
  lit::Int = 0
  shade::RGB{Float64} = RGB(1.0, 1.0, 1.0)
end
describe(l::LinedList) =
  Column(width(200px), Alignment.Start, background(l.shade),
         (Row(width(200px), height(24px), padding(4px, 0px, 0px, 60px),
              Text("Row $i", size=14px, color=i == l.lit ? RGB(0.9, 0.1, 0.1) : RGB(0.4, 0.4, 0.4))) for i in 1:5)...)
draw(ctx, size, ui::ConcreteRect, ::LinedList) = rectangle(ctx, ui.left + 4px, ui.top, 2px, ui.height, background=RGB(0.1, 0.1, 0.1), border=0px)
paint_key(::LinedList, ui::ConcreteRect) = :line
paint_bounds(::LinedList, ui::ConcreteRect) = (Float64(ui.left.value), Float64(ui.top.value), 10.0, Float64(ui.height.value))

@def mutable struct ListPage <: SemanticUI
  list::LinedList = LinedList()
end
describe(p::ListPage) = Box(width(220px), height(140px), background("white"), p.list)

@testset "What's in a node is painted when it's outside of what the node draws itself" begin
  list = LinedList()
  w = Window(ListPage(list=list), size=(220px, 140px))
  frame(w)
  for lit in (2, 3, 0)   # as the mouse goes from row to row, and away
    list.lit = lit
    part = copy(frame(w))
    @test 0 < frame_stats(w).dirty_area < 0.3   # the words that changed, and not the whole window
    @test part == full_frame(w)
    frame(w)
  end
end
