@use Test: @test, @testset
@use "github.com/jkroso/Font.jl/units" px
@use "github.com/jkroso/MiniFB.jl" Window KeyPress KeyRelease MouseMove Keys onkey onmouse
@use GeometryBasics: Vec2
@use "../draw" frame
@use "./ColorPicker" ColorPicker areas
@use Colors: HSV

press(win, x, y) = (win.mouse = Vec2{px}(px(x), px(y)); win.keys |= Keys.mouse_left; onkey(win, KeyPress{Keys.mouse_left}(0, win)); frame(win))
move(win, x, y) = (win.mouse = Vec2{px}(px(x), px(y)); onmouse(win, MouseMove(Vec2{px}(px(x), px(y)), win)); frame(win))
release(win) = (win.keys ⊻= Keys.mouse_left; onkey(win, KeyRelease{Keys.mouse_left}(0, win)); frame(win))
"The place `fx` of the way across `r` and `fy` of the way down it"
spot(r, fx, fy) = ((r.left + r.width * fx).value, (r.top + r.height * fy).value)

@testset "A click or a drag that picks a colour calls onchange with the picker" begin
  picked = HSV[]
  cp = ColorPicker(color=HSV(225, 0.8, 0.8), onchange=p -> push!(picked, p.color))
  win = Window(cp, size=(260px, 340px))
  frame(win); frame(win)
  shade, bar = areas(cp)

  # A press in the square of shades picks the shade under it
  press(win, spot(shade, 0.25, 0.5)...)
  @test length(picked) == 1
  @test picked[1].s ≈ 0.25 atol=0.01
  @test picked[1].v ≈ 0.5 atol=0.01
  # Each move of the drag picks another
  move(win, spot(shade, 0.75, 0.25)...)
  @test length(picked) == 2
  @test picked[2].s ≈ 0.75 atol=0.01
  release(win)
  # A move after the button is let go picks nothing
  move(win, spot(shade, 0.5, 0.5)...)
  @test length(picked) == 2

  # The bar of hues changes the hue and keeps the shade
  press(win, spot(bar, 0.5, 0.5)...)
  @test length(picked) == 3
  @test picked[3].h ≈ 180 atol=2
  @test picked[3].s ≈ 0.75 atol=0.01
  release(win)

  # A press outside both picks nothing
  press(win, spot(bar, 0.5, 3.0)...)
  @test length(picked) == 3
  release(win)
end

@use "../draw" rect
@use "../abstract" describe
@use Colors: alpha
@testset "A picker with no card has no background or edge, and is the same size" begin
  with_card, bare = ColorPicker(), ColorPicker(card=false)
  a, b = Window(with_card, size=(260px, 340px)), Window(bare, size=(260px, 340px))
  frame(a); frame(b)
  @test (rect(bare).width, rect(bare).height) == (rect(with_card).width, rect(with_card).height)
  place(r) = (r.left, r.top, r.width, r.height)
  @test map(place, areas(bare)) == map(place, areas(with_card))
  # The edge and the background come from the card, so a picker without one leaves them to what it's in
  look = describe(bare)
  @test isempty(look.border.top) && alpha(look.background.color) == 0
  @test !isempty(describe(with_card).border.top)
end
