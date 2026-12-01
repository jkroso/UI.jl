@use Test: @test, @testset
@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/Font.jl/units" px
@use "github.com/jkroso/MiniFB.jl" Window KeyPress KeyRelease MouseMove Keys onkey onmouse
@use GeometryBasics: Vec2
@use "../Geometric"...
@use "../abstract" SemanticUI describe
@use "../draw" frame rect
@use "./ElasticSlider" ElasticSlider rail STRETCH LINGER

"A component at the top of the window, so the slider is described again on each frame, as it is in an app"
@def mutable struct Holder <: SemanticUI
  slider::Any = nothing
end
describe(h::Holder) = Box(width(grow=GrowType.Grow), padding(30px, 20px), h.slider)

open_slider(s; h=100px) = (win = Window(Holder(slider=s), size=(340px, h)); frame(win); frame(win); win)
middle(s) = (r = rail(s); (r.top + r.height / 2).value)
along(s, f) = (r = rail(s); (r.left + r.width * f).value)
press(win, x, y) = (win.mouse = Vec2{px}(px(x), px(y)); win.keys |= Keys.mouse_left; onkey(win, KeyPress{Keys.mouse_left}(0, win)); frame(win))
move(win, x, y) = (win.mouse = Vec2{px}(px(x), px(y)); onmouse(win, MouseMove(Vec2{px}(px(x), px(y)), win)); frame(win))
release(win) = (win.keys ⊻= Keys.mouse_left; onkey(win, KeyRelease{Keys.mouse_left}(0, win)); frame(win))
key(win, k, held...) = (foreach(h -> win.keys |= h, held); onkey(win, KeyPress{k}(0, win)); foreach(h -> win.keys ⊻= h, held); frame(win))
"Draw frames for `seconds`, as a window on the screen does while something moves"
settle(win, seconds) = (t = time(); while time() - t < seconds; sleep(1/60); frame(win) end)
"Where the thumb shows, in percent of the track"
thumb_at(s) = s.pos.x + s.lag.x

@testset "The track is in by half a thumb from each end, and the value is at its right" begin
  s = ElasticSlider(value=0.5)
  win = open_slider(s)
  r = rail(s)
  @test r.left == 30px + 12px
  @test r.height == 8px
  # Without a label the readout is at the right of the track
  @test r.left + r.width + 12px < 340px - 30px
  # With a label, the track has the whole width, and the label and readout are over it
  s = ElasticSlider(value=0.5, label="Volume")
  win = open_slider(s, h=120px)
  r = rail(s)
  @test r.left + r.width == 340px - 30px - 12px
  @test r.top > rect(s).top + 20px
end

@testset "A press on the track moves the thumb there. A press on the thumb takes hold of it where it is." begin
  commits = Ref(0)
  s = ElasticSlider(value=0.5, step=0.01, oncommit=_ -> commits[] += 1)
  win = open_slider(s)
  y = middle(s)
  press(win, along(s, 0.2), y)
  @test s.value == 0.2
  # The thumb glides over, so it isn't there at once
  @test thumb_at(s) > 20
  release(win)
  @test commits[] == 1
  settle(win, 0.4)
  @test thumb_at(s) ≈ 20 atol=0.01
  # Taken 6px right of its middle, it stays 6px left of the pointer
  press(win, along(s, 0.2) + 6, y)
  @test s.value == 0.2
  move(win, along(s, 0.5) + 6, y)
  @test s.value == 0.5
  release(win)
  @test commits[] == 2
end

@testset "Pulled past an end, the track stretches less and less, and springs back when it's let go" begin
  s = ElasticSlider(value=0.9)
  win = open_slider(s)
  y = middle(s)
  right = along(s, 1.0)
  press(win, along(s, 0.9), y)
  move(win, right + 40, y)
  @test s.value == 1.0
  a = s.over.x
  move(win, right + 200, y)
  b = s.over.x
  @test 0 < a < b < STRETCH
  # Pulled five times as far, it stretches less than twice as far
  @test b < 2a
  # Past the start it stretches the other way
  move(win, along(s, 0.0) - 40, y)
  @test s.value == 0.0 && s.over.x ≈ -a
  release(win)
  @test s.over.moving
  settle(win, 1.6)
  @test s.over.x == 0 && !s.over.moving
end

@testset "A mark is a detent: the thumb holds it while the pointer is within a few pixels" begin
  s = ElasticSlider(value=0.2, marks=[0.5])
  win = open_slider(s)
  y = middle(s)
  press(win, along(s, 0.2), y)
  move(win, along(s, 0.5) - 5, y)
  @test s.value == 0.5
  move(win, along(s, 0.5) + 5, y)
  @test s.value == 0.5
  @test haskey(s.pops, 0.5)
  move(win, along(s, 0.5) + 12, y)
  @test s.value > 0.5
  release(win)
end

@testset "The tag over the thumb shows while it's held, and for a moment after" begin
  s = ElasticSlider(value=0.5)
  win = open_slider(s)
  y = middle(s)
  @test s.tag_opacity == 0
  press(win, along(s, 0.5), y)
  settle(win, 0.3)
  @test s.tag_opacity == 1
  # The thumb swells under the pointer
  @test s.grow.x ≈ 1.28 atol=0.01
  release(win)
  settle(win, LINGER - 0.25)
  @test s.tag_opacity == 1
  settle(win, 0.6)
  @test s.tag_opacity == 0 && s.grow.x == 1
end

@testset "Keys step it, and at an end a key stretches the track toward it" begin
  changes = Ref(0)
  s = ElasticSlider(value=50, min=0, max=100, step=1, onchange=_ -> changes[] += 1)
  win = open_slider(s)
  y = middle(s)
  press(win, along(s, 0.5), y); release(win)
  key(win, Keys.right)
  @test s.value == 51
  key(win, Keys.left, Keys.shft)
  @test s.value == 41
  key(win, Keys.pagedown)
  @test s.value == 31
  key(win, Keys._end)
  @test s.value == 100
  @test changes[] == 4
  key(win, Keys.right)
  @test s.value == 100 && changes[] == 4
  @test s.over.moving && s.over.v > 0
  key(win, Keys.home)
  @test s.value == 0
end

@testset "A disabled slider doesn't move" begin
  s = ElasticSlider(value=0.5, disabled=true)
  win = open_slider(s)
  press(win, along(s, 0.1), middle(s))
  @test s.value == 0.5 && s.drag === nothing
  release(win)
end

@testset "A click on a mark's label goes to its value" begin
  s = ElasticSlider(value=0, max=100, step=1, marks=Any[0, 50 => "Half", 100 => "All"])
  win = open_slider(s, h=130px)
  r = rect(s)
  # The labels are under the part that takes the pointer, which is 1.5 thumbs tall
  press(win, along(s, 0.5), middle(s) + 18 + 9)
  @test s.value == 50
  release(win)
end

@testset "A value that the app sets glides there" begin
  s = ElasticSlider(value=0.1)
  win = open_slider(s)
  s.value = 0.9
  frame(win)
  @test 10 < thumb_at(s) < 90
  settle(win, 0.5)
  @test thumb_at(s) ≈ 90 atol=0.01
end
