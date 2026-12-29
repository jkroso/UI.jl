@use Test: @test
@use "github.com/jkroso/Font.jl/units" px
@use "github.com/jkroso/MiniFB.jl" Window KeyPress Keys Typed onkey ontype
@use "github.com/jkroso/Prospects.jl" @def
@use "../abstract" SemanticUI describe integrate focus handled
@use "../Geometric"...
@use "../draw" frame clipboard clipboard! emit
@use "./TextInput" TextInput text_view width_to
@use "./TextInput" => TextInputs
@use "../testing" save_png pixels
@use GeometryBasics: Vec2

# A layout is made once. A semantic node around the field has it described again on each frame.
@def mutable struct Form <: SemanticUI end
describe(f::Form) = Box(width(140px), height(40px), f.firstchild)

let input = TextInput(), w = Window(Form(input), size=(140px, 40px))
  frame(w)
  focus(input)
  press(k, mods...) = (foreach(m -> w.keys |= m, mods); onkey(w, KeyPress{k}(0, w)); foreach(m -> w.keys ⊻= m, mods); frame(w))
  type(s) = (foreach(c -> ontype(w, Typed(c, w)), s); frame(w))

  # It takes the characters the keyboard types, whatever they are
  type("Is it é?")
  @test integrate(input) == "Is it é?"
  # A window that isn't open types what a US keyboard would
  press(Keys.slash, Keys.shft)
  @test input.text == "Is it é??"
  press(Keys.backspace)
  @test input.text == "Is it é?"

  # Home and End, and Option with an arrow to move by a word
  press(Keys.home); type("> ")
  @test input.text == "> Is it é?"
  press(Keys._end); press(Keys.left, Keys.opt, Keys.shft)
  @test (input.anchor, input.cursor) == (10, 8)

  # Copy, cut and paste
  press(Keys.c, Keys.cmd)
  @test clipboard(w) == "é?"
  press(Keys.a, Keys.cmd); press(Keys.x, Keys.cmd)
  @test input.text == "" && clipboard(w) == "> Is it é?"
  clipboard!(w, "two\nlines"); press(Keys.v, Keys.cmd)
  @test input.text == "two lines"

  # Text that's longer than the field moves left to keep the caret in view
  @test input.scroll == 0px
  type(" and a good deal more text than fits")
  view = text_view(input)
  @test input.scroll > 0px
  @test 0px <= width_to(input, input.cursor) - input.scroll <= view.width
  press(Keys.home)
  @test input.scroll == 0px

  # A click puts the caret under the mouse. A second click selects the word there.
  click(x) = (w.mouse = Vec2{px}(px(x), 20px); onkey(w, KeyPress{Keys.mouse_left}(0, w)); frame(w))
  click(view.left.value + width_to(input, 5).value + 1)
  @test (input.anchor, input.cursor) == (5, 5)
  click(view.left.value + width_to(input, 5).value + 1)
  @test (input.anchor, input.cursor) == (4, 9)      # "lines"

  # ⌘D selects the word that the caret is in or beside, and again leaves it selected
  press(Keys.home); press(Keys.right)
  press(Keys.d, Keys.cmd)
  @test (input.anchor, input.cursor) == (0, 3)      # "two"
  press(Keys.d, Keys.cmd)
  @test (input.anchor, input.cursor) == (0, 3)
  # An empty field lets it go on up
  w.keys |= Keys.cmd
  @test emit(input, KeyPress{Keys.d}(0, w)) === handled
  @test emit(TextInput(), KeyPress{Keys.d}(0, w)) === nothing
  w.keys ⊻= Keys.cmd

  # It keeps the keys it uses, and lets the others go on up
  @test emit(input, KeyPress{Keys.left}(0, w)) === handled
  @test emit(input, KeyPress{Keys.enter}(0, w)) === nothing
  @test emit(input, KeyPress{Keys.up}(0, w)) === nothing
  # ⌫ at the start of the field has nothing to take away, so it goes on up too
  press(Keys.home)
  @test emit(input, KeyPress{Keys.backspace}(0, w)) === nothing
  @test emit(input, KeyPress{Keys.right}(0, w)) === handled
  @test emit(input, KeyPress{Keys.backspace}(0, w)) === handled
end

# Tab goes to the next field in the order that the layout has them, and ⇧Tab to the one before
@def mutable struct Fields <: SemanticUI end
describe(p::Fields) = Column(width(140px), height(80px), p.children...)
@def mutable struct Keeper <: SemanticUI end
describe(k::Keeper) = Box(k.firstchild)
onkey(::Keeper, ::KeyPress{Keys.tab}) = handled

let first = TextInput(text="one"), second = TextInput(text="two words"), kept = TextInput(), w = Window(Fields(first, second, Keeper(kept)), size=(140px, 80px))
  frame(w)
  press(k, mods...) = (foreach(m -> w.keys |= m, mods); onkey(w, KeyPress{k}(0, w)); foreach(m -> w.keys ⊻= m, mods); frame(w))
  focus(first)
  press(Keys.tab)
  @test w.focus === second
  # The text of the field that Tab came to is selected, so that typing replaces it
  @test (second.anchor, second.cursor) == (0, 9)
  ontype(w, Typed('x', w))
  @test second.text == "x"
  press(Keys.tab, Keys.shft)
  @test w.focus === first
  press(Keys.tab, Keys.shft)
  @test w.focus === kept          # from the first field, ⇧Tab goes round to the last
  # A node above a field can keep Tab for itself
  press(Keys.tab)
  @test w.focus === kept
  # Tab does nothing while no field has the keyboard
  w.focus = nothing
  press(Keys.tab)
  @test w.focus === nothing
end

# A field shows its selection only while it has the keyboard, and keeps it for when it comes back
let first = TextInput(text="one"), second = TextInput(text="two"), w = Window(Fields(first, second), size=(140px, 80px))
  top() = (path = joinpath(mktempdir(), "fields.png"); save_png(path, w); p = pixels(path); p[1:size(p, 1) ÷ 2, :])
  frame(w)
  focus(second); frame(w)
  plain = top()
  press(k) = (onkey(w, KeyPress{k}(0, w)); frame(w))
  press(Keys.tab)
  @test w.focus === first && (first.anchor, first.cursor) == (0, 3)
  @test top() != plain
  press(Keys.tab)
  @test w.focus === second && (first.anchor, first.cursor) == (0, 3)
  @test top() == plain
end

# Text can have a colour for each piece of it, as code has, and the caret and the selection work as they do in text of one colour
@use Colors: @colorant_str
let pieces = t -> [3 => colorant"rgb(220,0,0)", 1 => nothing, length(t) - 4 => colorant"rgb(0,0,220)"]
  input = TextInput(text="RED BLUE", font_size=20px, colours=pieces)
  w = Window(Form(input), size=(140px, 40px))
  frame(w)
  focus(input)
  picture = joinpath(mktempdir(), "pieces.png")
  save_png(picture, w)
  shot = pixels(picture)
  red(p) = (p >> 16) & 0xff > 150 && (p >> 8) & 0xff < 90 && p & 0xff < 90
  blue(p) = p & 0xff > 150 && (p >> 16) & 0xff < 90 && (p >> 8) & 0xff < 90
  # Where each piece is, in pixels: two to the point
  view = text_view(input)
  left(n) = round(Int, 2 * (view.left.value + width_to(input, n).value))
  @test count(red, shot[:, left(0):left(3)]) > 20
  @test count(blue, shot[:, left(0):left(3)]) == 0
  @test count(blue, shot[:, left(4):left(8)]) > 20
  @test count(red, shot[:, left(4):left(8)]) == 0
  # The field lays its text out as before, so a click finds the same place in it
  w.mouse = Vec2{px}(view.left + width_to(input, 5) + 1px, 20px); onkey(w, KeyPress{Keys.mouse_left}(0, w)); frame(w)
  @test input.cursor == 5
  # A field with no text shows its placeholder, and one with hidden text shows dots, in one colour
  input.text = ""
  @test !TextInputs.coloured(input)
end

# Cmd-Z takes back typing, a run at a time, and Cmd-Shift-Z puts it back. With none left, the node above gets the key
let above = String[], input = TextInput(text="Tap"), w = Window(Fields(input), size=(140px, 40px))
  @eval onkey(f::Fields, e::KeyPress{Keys.z}) = (push!($above, Keys.shft in e.window.keys ? "redo" : "undo"); handled)
  press(k, held...) = begin
    foreach(h -> w.keys |= h, held)
    invokelatest(onkey, w, KeyPress{k}(0, w))
    foreach(h -> w.keys ⊻= h, held)
  end
  cmd = TextInputs.command
  frame(w); focus(input)
  input.cursor = input.anchor = 3
  for c in " two"; ontype(w, Typed(c, w)) end
  press(Keys.backspace); press(Keys.backspace)
  @test input.text == "Tap t"
  press(Keys.z, cmd)
  @test input.text == "Tap two" && input.cursor == 7
  press(Keys.z, cmd)
  @test input.text == "Tap" && input.cursor == 3 && isempty(above)
  press(Keys.z, cmd)
  @test above == ["undo"] && input.text == "Tap"
  press(Keys.z, cmd, Keys.shft); press(Keys.z, cmd, Keys.shft); press(Keys.z, cmd, Keys.shft)
  @test input.text == "Tap t" && above == ["undo", "redo"]
  # Text the app has put in isn't typing, and nor is what it has saved
  input.text = "Sink"
  press(Keys.z, cmd)
  @test input.text == "Sink" && above[end] == "undo"
  input.cursor = input.anchor = 4
  ontype(w, Typed('s', w))
  TextInputs.forget_typing!(input)
  press(Keys.z, cmd)
  @test input.text == "Sinks" && length(above) == 4
  # Cmd-Shift-A isn't select all
  press(Keys.a, cmd, Keys.shft)
  @test input.anchor == input.cursor
  # The app may take a key before the field does
  input.pressed = (f, k, _) -> k == Keys.backspace ? handled : nothing
  press(Keys.backspace)
  @test input.text == "Sinks"
end

# Letters that are more than one character each: the caret goes past all of an emoji, or a letter and its accent
let family = "👨‍👩‍👧", input = TextInput(text="a$(family)e\u0301z"), w = Window(Form(input), size=(140px, 40px))
  frame(w); focus(input)
  press(k, mods...) = (foreach(m -> w.keys |= m, mods); onkey(w, KeyPress{k}(0, w)); foreach(m -> w.keys ⊻= m, mods); frame(w))
  press(Keys.home)
  stops = [(press(Keys.right); input.cursor) for _ in 1:4]
  @test stops == [1, 6, 8, 9]
  @test [(press(Keys.left); input.cursor) for _ in 1:4] == [6 + 2, 6, 1, 0]
  # A click just after the emoji puts the caret after it, and not among its characters
  if Sys.isapple()
    w.mouse = Vec2{px}(text_view(input).left + width_to(input, 6) + 1px, 20px); onkey(w, KeyPress{Keys.mouse_left}(0, w)); frame(w)
    @test input.cursor == 6
  else
    input.cursor = input.anchor = 6
  end
  press(Keys.backspace)
  @test input.text == "ae\u0301z" && input.cursor == 1
  press(Keys.delete)
  @test input.text == "az" && input.cursor == 1
end

# The caret and the selection are where the letters are drawn, which isn't where the letters before them end when they're alone
if Sys.isapple()
  let input = TextInput(text="AV"), w = Window(Form(input), size=(140px, 40px))
    frame(w)
    @test width_to(input, 2) < width_to(TextInput(text="A"), 1) + width_to(TextInput(text="V"), 1)
    # Arabic starts at the right. Its selection is drawn as wide as its letters are.
    input.text = "العربية"
    frame(w); focus(input)
    @test width_to(input, 0) > width_to(input, 3) > width_to(input, 7) == 0px
    picture() = (path = tempname() * ".png"; save_png(path, w); pixels(path))
    bare = picture()
    w.keys |= Keys.cmd; onkey(w, KeyPress{Keys.a}(0, w)); w.keys ⊻= Keys.cmd
    # The selection is behind all of its letters, from the first at the right to the last at the left, where the caret is in both
    changed = findall(>(0), vec(sum(picture() .!= bare, dims=1)))
    @test last(changed) - first(changed) >= 2 * width_to(input, 0).value - 4
  end
end

# An app can give the field a shorter text, or none, while its caret is still further along
let input = TextInput(text="a long text"), w = Window(Form(input), size=(140px, 40px))
  frame(w); focus(input)
  onkey(w, KeyPress{Keys._end}(0, w))
  input.text = "ab"
  frame(w)
  @test width_to(input, 11) == width_to(input, 2) > 0px
  input.text = ""
  frame(w)
  @test width_to(input, 11) == 0px
end
