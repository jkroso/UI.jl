@use Test: @test
@use "./testing" pixels difference

# The first four examples each save a picture of themselves beside their code. Run each one and
# compare its new picture with the one that's kept. A change to the layout or the drawing that
# moves or recolours something shows up here. If the change is one you want, run the example by
# itself to keep its new picture: `julia --project=. examples/02_styling.jl`.
for name in ("01_layout_basics", "02_styling", "03_flex_layout", "04_text_wrapping")
  file = joinpath(@__DIR__, "..", "examples", name * ".jl")
  picture = joinpath(@__DIR__, "..", "examples", name * ".png")
  kept = read(picture)
  was = pixels(picture)
  example = Module(Symbol(name))
  Core.eval(example, :(using Kip))
  redirect_stdout(devnull) do       # the examples print what they lay out
    Base.include(example, file)     # this saves the new picture over the kept one
  end
  now = pixels(picture)
  write(picture, kept)              # put the kept one back, whatever the result
  changed = difference(was, now)
  changed > 0.001 && @info "$name.png changed" pixels_changed="$(round(100changed, digits=2))%"
  @test changed <= 0.001
end

# The calendar example is worked through its window, which is never opened. Its days, and the
# words on its switch, are made new on each frame, so they're clicked by where they are: the
# days are above the strip that shows an event, and the switch is beside the settings button.
@use Test: @testset
@use "github.com/jkroso/MiniFB.jl" Window Keys KeyPress KeyRelease onkey
@use "github.com/jkroso/Font.jl/units" px
@use "./Geometric" Box Shadow
@use "./draw" frame rect
@use "./abstract" focus
@use "./testing" click! press! move!
@use "../examples/29_soft_calendar.jl" calendar moving event ROW BELOW CHOICE
@use Dates: Date

@testset "29_soft_calendar" begin
  c = calendar()
  settings, add, strip = c.children
  w = Window(c, size=(540px, 675px))
  "Draw frames until every part has stopped moving"
  settle() = begin
    stop = time() + 5
    while (frame(w); moving(c)) && time() < stop
      sleep(0.005)
    end
    @test !moving(c)
  end
  day(col, week=1) = (s = rect(strip); (s.left + (rect(add).left + rect(add).width - s.left) / 7 * (col - 0.5),
                                         s.top - 17px - BELOW - ROW * (week - 0.5)))
  choice(month) = (b = rect(settings); (rect(strip).left + 3px + CHOICE[1] * (month ? 1.5 : 0.5), b.top + b.height / 2))
  frame(w)
  h = rect(c).children[1].height
  @test c.day == Date(2026, 12, 25) && event(c).title == "Christmas dinner"

  # A click on a day picks it, and the strip shows what's planned for it
  click!(w, day(3))
  @test c.day == Date(2026, 12, 23) && moving(c)
  settle()
  @test event(c).title == "Flight to Tbilisi"
  click!(w, day(7)); settle()
  @test c.day == Date(2026, 12, 27) && event(c) === nothing

  # A click on the strip shows the day's next event, and the plus button plans a new one
  click!(w, day(3)); settle()
  click!(w, strip); settle()
  @test event(c).title == "Dinner with family"
  click!(w, strip); settle()
  @test event(c).title == "Flight to Tbilisi"
  click!(w, add); settle()
  @test length(c.plans[c.day]) == 3 && event(c).title == "New event"

  # The plus button goes in while the mouse button is down on it, and comes out when it's let go.
  # Part of the way, it has both the shadow that it casts on the page and the ones inside it.
  shades(node) = begin
    found = Shadow[]
    walk(r) = (r.from isa Box && !isempty(r.from.shadow) && push!(found, r.from.shadow); hasproperty(r, :children) && foreach(walk, r.children))
    walk(rect(node))
    found
  end
  until(done) = (stop = time() + 5; while !done() && time() < stop; frame(w); sleep(0.005); end; @test done())
  frame(w)
  @test add.down == 0 && count(s -> !s.inset, shades(add)) == 2 && count(s -> s.inset, shades(add)) == 1
  planned = length(c.plans[c.day])
  move!(w, add)
  w.keys |= Keys.mouse_left; onkey(w, KeyPress{Keys.mouse_left}(0, w)); frame(w)
  @test 0 < add.down < 1 && count(s -> !s.inset, shades(add)) == 2 && count(s -> s.inset, shades(add)) == 3
  until(() -> add.down == 1)
  frame(w)
  @test all(s -> s.inset, shades(add)) && length(shades(add)) == 2
  w.keys ⊻= Keys.mouse_left; onkey(w, KeyRelease{Keys.mouse_left}(0, w)); frame(w)
  @test length(c.plans[c.day]) == planned + 1
  until(() -> add.down == 0)
  settle()

  # Month opens the tray to the 5 weeks of December, which makes the card 4 weeks taller
  click!(w, choice(true))
  @test c.month
  settle()
  @test rect(c).children[1].height ≈ h + 4ROW
  # With the month open, the week of the 7th is 3 weeks above the last week but one
  click!(w, day(1, 4)); settle()
  @test c.day == Date(2026, 12, 7)
  # A pale day of the next month goes to that month, which shows 5 weeks too
  click!(w, day(5, 1)); settle()
  @test c.day == Date(2027, 1, 1)
  click!(w, choice(false)); settle()
  @test !c.month && rect(c).children[1].height ≈ h

  # The arrow keys move by a day and by a week, once the calendar has the keyboard, as it has when the example runs
  focus(c)
  press!(w, Keys.left); settle()
  @test c.day == Date(2026, 12, 31)
  press!(w, Keys.up); settle()
  @test c.day == Date(2026, 12, 24)
  press!(w, Keys.right); press!(w, Keys.down); settle()
  @test c.day == Date(2027, 1, 1)
  close(w)
end
