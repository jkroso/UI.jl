@use Test: @test, @testset
@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/Font.jl/units" px
@use "github.com/jkroso/MiniFB.jl" Window
@use "github.com/jkroso/MiniFB.jl" => MiniFB
@use "github.com/jkroso/MiniFB.jl/skia" rectangle
@use Colors: RGB
@use "./abstract" SemanticUI describe inputs paint_key skipping
@use "./Geometric"...
@use "./Specific" ConcreteRect
@use "./draw" frame draw frame_stats redraw_in! repaint_in! wake_in! outdated popup! close_popup!

# A square that changes colour each time it's painted, and asks to be painted again, as a ring that turns does
@def mutable struct Blinker <: SemanticUI
  painted::Int = 0
end
describe(::Blinker) = Box(width(20px), height(20px))
draw(ctx, size, ui::ConcreteRect, b::Blinker) = begin
  b.painted += 1
  rectangle(ctx, ui.left, ui.top, ui.width, ui.height, background=isodd(b.painted) ? RGB(0.9, 0.2, 0.2) : RGB(0.2, 0.2, 0.9), border=0px)
  repaint_in!(b, 0.05)
end

@def mutable struct Board <: SemanticUI
  blinker::Blinker = Blinker()
  shows::Bool = true      # whether the blinker is on the board
  described::Int = 0
  news::Bool = false      # what the board shows is out of date: see `outdated`
  again::Float64 = -1     # when it's 0 or more, the board asks for a frame that soon
  turns::Bool = false     # it asks for turns of the main thread, as a task that reads a program needs
end
describe(b::Board) = begin
  b.described += 1
  b.again >= 0 && redraw_in!(b, b.again)
  b.turns && wake_in!(b, 0.05)
  Column(width(200px), height(100px), background(RGB(1.0, 1.0, 1.0)), Text("Board"), (b.shows ? (b.blinker,) : ())...)
end
outdated(b::Board) = b.news

"Draw a frame of window `w` as the loop does when the wake time of the window has passed, and nothing else happened"
on_time(w) = begin
  id = objectid(w)
  push!(MiniFB.timed, id)
  try copy(frame(w)) finally delete!(MiniFB.timed, id) end
end

"What a frame that describes and paints everything shows now"
whole(w) = begin
  old = skipping[]
  skipping[] = false
  try copy(frame(w)) finally skipping[] = old end
end

@testset "a node that asks to be painted again is painted on its own, without the window being described" begin
  board = Board()
  w = Window(board, size=(200px, 100px))
  frame(w)
  @test board.described == 1 && board.blinker.painted == 1
  @test 0 < w.wake <= 0.05                  # the window wakes to paint the blinker again
  painted = on_time(w)
  @test board.described == 1                # nothing was described or laid out
  @test board.blinker.painted == 2
  @test frame_stats(w).painted && frame_stats(w).dirty_rects == 1 && frame_stats(w).dirty_area < 0.05
  @test 0 < w.wake <= 0.05                  # it goes on asking
  # The rest of the window is as it was, and the blinker has its new colour
  board.blinker.painted -= 1
  @test painted == whole(w)
  @test board.described == 2

  # A frame that the loop draws for another reason, like input, describes the window
  frame(w)
  @test board.described == 3 && !frame_stats(w).painted

  # An app that says it's out of date is described when the window wakes
  board.news = true
  on_time(w)
  @test board.described == 4 && !frame_stats(w).painted
  board.news = false

  # A frame that a node asked for is described when it's due, though the blinker asked to be painted then too
  board.again = 0.0
  frame(w)
  board.again = -1.0
  on_time(w)
  @test board.described == 6 && !frame_stats(w).painted

  # A frame that's asked for later doesn't stop the blinker turning till then
  board.again = 10.0
  frame(w)
  board.again = -1.0
  @test 0 < w.wake <= 0.05
  on_time(w)
  @test board.described == 7 && frame_stats(w).painted
  @test 0 < w.wake <= 0.05

  # A window that wakes for the turns of the main thread paints nothing, and stays awake while they're asked for
  board.shows = false
  board.turns = true
  frame(w)
  @test 0 < w.wake <= 0.05
  before = board.blinker.painted
  on_time(w)
  @test board.described == 8 && frame_stats(w).painted && frame_stats(w).dirty_rects == 0
  @test board.blinker.painted == before     # it isn't on the board
  @test 0 < w.wake <= 0.05                  # describe didn't run to ask again, and the window still wakes for the turns
  on_time(w)
  @test board.described == 8 && 0 < w.wake <= 0.05

  # With nothing that asks, the window waits for input again, as it did before it was opened
  board.turns = false
  frame(w)
  @test w.wake == 0.0
end

# A picture that fills the window and changes, as a 3D model that you turn does, while nothing is laid
# out again. So much of the window changes that all of it is drawn.
@def mutable struct Film <: SemanticUI
  shot::Int = 0
  painted::Int = 0
end
describe(::Film) = Box(width(200px), height(100px))
inputs(::Film) = ()
paint_key(f::Film, ui) = f.shot
draw(ctx, size, ui::ConcreteRect, f::Film) = begin
  f.painted += 1
  rectangle(ctx, ui.left, ui.top, ui.width, ui.height, background=RGB(0.2, 0.1f.shot, 0.9), border=0px)
end

@testset "a change of most of the window draws all of it" begin
  film = Film()
  w = Window(film, size=(200px, 100px))
  frame(w); frame(w)
  for i in 1:3
    film.shot, was = i, film.painted
    now = copy(frame(w))
    @test film.painted == was + 1 && frame_stats(w).dirty_rects == -1
    @test now == whole(w)
    frame(w)                # `whole` made the window forget what it showed, so this draws it all
  end
  was = film.painted
  frame(w)                  # a frame with nothing changed draws nothing
  @test film.painted == was && frame_stats(w).dirty_rects == 0
end

@testset "a popup can request a timed repaint without laying out the app" begin
  board = Board(shows=false)
  w = Window(board, size=(200px, 100px))
  blink = Blinker()
  popup!(w, blink, anchor=(60px, 40px))
  frame(w)
  @test blink.painted == 1
  painted = on_time(w)
  @test blink.painted == 2
  @test board.described == 1 && frame_stats(w).painted
  @test 0 < frame_stats(w).dirty_area < 0.05
  blink.painted = 1
  @test painted == whole(w)
  close_popup!(w, :popup)
  frame(w)
  on_time(w)
  @test blink.painted == 2
end
