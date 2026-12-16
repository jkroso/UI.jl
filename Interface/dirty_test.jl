@use Test: @test, @testset
@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/Font.jl/units" px
@use "github.com/jkroso/MiniFB.jl" Window
@use "github.com/jkroso/MiniFB.jl/skia" rectangle
@use Colors: RGB, RGBA
@use "./abstract" SemanticUI describe reuse! skipping paint_key paint_dirty
@use "./Geometric"...
@use "./Specific" ConcreteRect
@use "./draw" frame draw scene frame_stats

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
