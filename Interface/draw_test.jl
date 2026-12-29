@use Test: @test
@use "github.com/jkroso/Prospects.jl" @def
@use "./abstract" SemanticUI describe
@use "./Geometric"...
@use "./Specific"...
@use "./draw" inside hittest

# The middle of this 400×300 box is (200, 150) and the biggest circle in it has a
# radius of 150, so a wedge's radii of 0.2 and 0.6 are 30px and 90px
const quarter = Wedge(width(400px), height(300px), inner=0.2, outer=0.6, start=0, sweep=90)
let wedge = describe(quarter, (400px, 300px))
  @test inside(wedge, (250px, 100px))      # up and to the right: in the slice
  @test !inside(wedge, (150px, 100px))     # up and to the left: outside its angles
  @test !inside(wedge, (210px, 140px))     # too near the middle
  @test !inside(wedge, (300px, 20px))      # too far out, though still in its box
end

# Its angles can wrap past 12 o'clock
const top = Wedge(width(400px), height(300px), outer=1.0, start=315, sweep=90)
let wedge = describe(top, (400px, 300px))
  @test inside(wedge, (180px, 50px)) && inside(wedge, (220px, 50px))
  @test !inside(wedge, (200px, 250px))
end

# Wedges stacked in one box each get the clicks on their own slice
@def mutable struct Slice <: SemanticUI
  start::Float64 = 0.0
end
describe(s::Slice) = Wedge(width(grow=GrowType.Grow), height(grow=GrowType.Grow), start=s.start, sweep=180)
const left, right = Slice(start=180), Slice(start=0)
const pie = Stack(width(200px), height(200px), right, left)
let scene = describe(pie, (200px, 200px))
  @test hittest(scene, (150px, 100px)) === right
  @test hittest(scene, (50px, 100px)) === left
end

# A shadow is drawn outside its box only. This box is see-through, at 30–70px each way,
# and its shadow is 10px lower, so only the 10px below the box are black
@use "./draw" draw
@use "github.com/jkroso/MiniFB.jl/skia" drawing
const lifted = Box(width(100px), height(100px), padding(30px), Box(width(40px), height(40px), shadow(0, 10, 0, "black")))
let pixels = drawing(draw, (100px, 100px), describe(lifted, (100px, 100px)), scale=(1f0, 1f0))
  drawn(x, y) = reinterpret(UInt32, pixels[y, x]) != 0
  @test drawn(50, 75)        # below the box
  @test !drawn(50, 50)       # inside the box
  @test !drawn(50, 85)       # past the end of the shadow
  @test !drawn(25, 75)       # left of it
end

# A blur takes the shadow further out, and `spread` further still
let soft = Box(width(100px), height(100px), padding(30px), Box(width(40px), height(40px), shadow(0, 0, 8, "black", spread=4px)))
  pixels = drawing(draw, (100px, 100px), describe(soft, (100px, 100px)), scale=(1f0, 1f0))
  shade(x, y) = reinterpret(UInt32, pixels[y, x]) >> 24
  @test shade(50, 72) > shade(50, 76) > 0
  @test shade(50, 50) == 0
end

# An inside shadow is drawn in its box only, over the box's colour. This white box is at 30–70px
# each way, and its shadow is 10px lower, so only the top 10px of the box are black
let sunk(sh) = begin
    box = Box(width(100px), height(100px), padding(30px), Box(width(40px), height(40px), background("white"), sh))
    reinterpret.(UInt32, drawing(draw, (100px, 100px), describe(box, (100px, 100px)), scale=(1f0, 1f0)))
  end
  black, white = 0xff000000, 0xffffffff
  pixels = sunk(shadow(0, 10, 0, "black", inset=true))
  @test pixels[35, 50] == black      # under the top edge
  @test pixels[45, 50] == white      # past the end of the shadow
  @test pixels[65, 50] == white      # the bottom edge casts none
  @test pixels[25, 50] == 0          # above the box
  @test pixels[75, 50] == 0          # below it
  # `spread` takes the shadow further in from every edge
  pixels = sunk(shadow(0, 0, 0, "black", inset=true, spread=5px))
  @test pixels[50, 33] == pixels[50, 68] == pixels[33, 50] == pixels[68, 50] == black
  @test pixels[50, 38] == pixels[50, 50] == white
  # A blur fades it towards the middle of the box
  pixels = sunk(shadow(0, 0, 12, "black", inset=true))
  light(y, x) = pixels[y, x] & 0xff
  @test light(32, 50) < light(38, 50) < light(50, 50)
  @test pixels[25, 50] == 0
end

# A box with even corners gets its inside shadow by a quicker way than one with uneven
# corners. The two look the same: here one corner differs by too little to see.
let sunk(r, spread) = begin
    box = Box(width(400px), height(300px), padding(60px),
              Box(width(280px), height(180px), r, background("white"), shadow(3, 5, 36, "black", spread=spread, inset=true)))
    reinterpret.(UInt32, drawing(draw, (400px, 300px), describe(box, (400px, 300px)), scale=(2f0, 2f0)))
  end
  for spread in (0px, 6px, -6px)
    quick, slow = sunk(radius(9px), spread), sunk(radius(9px, 9px, 9px, 9.001px), spread)
    @test any(p -> p & 0xff < 0x80, quick)
    @test maximum(abs(Int(a & 0xff) - Int(b & 0xff)) for (a, b) in zip(quick, slow)) <= 3
    @test maximum(abs(Int(a >> 24) - Int(b >> 24)) for (a, b) in zip(quick, slow)) <= 3
  end
end

# A box with even corners casts its shadow by a quicker way than one with uneven
# corners. The two look the same: here one corner differs by too little to see.
let cast(r, spread) = begin
    box = Box(width(400px), height(300px), padding(60px),
              Box(width(280px), height(180px), r, shadow(3, 5, 36, "black", spread=spread)))
    reinterpret.(UInt32, drawing(draw, (400px, 300px), describe(box, (400px, 300px)), scale=(2f0, 2f0)))
  end
  for spread in (0px, 6px, -6px)
    quick, slow = cast(radius(9px), spread), cast(radius(9px, 9px, 9px, 9.001px), spread)
    @test any(!=(0), quick)
    @test maximum(abs(Int(a >> 24) - Int(b >> 24)) for (a, b) in zip(quick, slow)) <= 2
  end
end

# A box that's turned, grown or faded is drawn that way, with what's in it, and its layout stays as it was.
# This black bar is 80×20px in the middle of a 100×100px box.
bar(; kw...) = Box(width(100px), height(100px), Box(width(80px), height(20px), background("black"); kw...))
let paint(ui) = drawing(draw, (100px, 100px), describe(ui, (100px, 100px)), scale=(1f0, 1f0)),
    shade(pixels, x, y) = reinterpret(UInt32, pixels[y, x]) >> 24
  flat = paint(bar())
  @test shade(flat, 15, 50) == 255 && shade(flat, 50, 20) == 0
  # Turned a quarter of the way round its middle, it stands upright
  upright = paint(bar(rotate=90))
  @test shade(upright, 50, 20) == 255 && shade(upright, 15, 50) == 0
  # Half as big, from the middle of its left edge, it ends halfway along
  half = paint(bar(scale=0.5, origin=(0.0, 0.5)))
  @test shade(half, 15, 50) == 255 && shade(half, 55, 50) == 0 && shade(half, 15, 44) == 0
  # Faded to half, it's half as dark, and at nothing it isn't drawn
  @test 120 <= shade(paint(bar(opacity=0.5)), 50, 50) <= 135
  @test shade(paint(bar(opacity=0.0)), 50, 50) == 0
  # The layout is as it was
  @test describe(bar(rotate=90, scale=0.5), (100px, 100px)).children[1].width == 80px
end

# A node that `describe` makes afresh on each frame, like the arrow of a dropdown, is the same node
# from one frame to the next. Without that, the cursor resting on it asks for a new frame for ever.
@use "./abstract" GeometricUI handled
@use "./draw" update_hover! ishovered emit
@use "./Semantic/Dropdown" Dropdown
@use "./Semantic/Icon" Icon
@use "./Semantic/Button" Button
@use "github.com/jkroso/MiniFB.jl" Window KeyPress Keys MouseMove onkey onmouse
@def mutable struct Page <: SemanticUI end
describe(p::Page) = Column(width(grow=GrowType.Grow), height(grow=GrowType.Grow), Alignment.Start, p.children...)
let w = Window(Page(Dropdown(options=["a", "b"]), Dropdown(options=["c", "d"])), size=(300px, 100px))
  scene() = describe(convert(GeometricUI, w.ui), (300px, 100px))
  arrow, other, label = (282px, 18px), (282px, 54px), (50px, 18px)
  @test hittest(scene(), arrow) isa Icon
  @test update_hover!(w, scene(), arrow)          # the cursor arrives
  @test !update_hover!(w, scene(), arrow)         # and stays
  @test !update_hover!(w, scene(), arrow)
  @test ishovered(hittest(scene(), arrow))        # this frame's arrow is the one the cursor is over
  @test !ishovered(hittest(scene(), other))       # the other dropdown's arrow isn't
  @test update_hover!(w, scene(), other)          # moving to that one is a change
  @test update_hover!(w, scene(), label)
  @test !update_hover!(w, scene(), label)
end

# When the mouse leaves the window nothing in it is hovered, on the next frames too, until it's back
@use "github.com/jkroso/MiniFB.jl" onmouseleave
@use GeometryBasics: Vec2
@use "./draw" frame
@def mutable struct Leaf <: SemanticUI end
describe(::Leaf) = Box(width(100px), height(40px))
let leaf = Leaf(), w = Window(Page(leaf), size=(300px, 100px))
  frame(w)
  go(pos) = (onmouse(w, MouseMove(Vec2{px}(pos...), w)); w.mouse = Vec2{px}(pos...); frame(w))
  go((50px, 20px))
  @test ishovered(leaf)
  onmouseleave(w)
  @test !ishovered(leaf)
  frame(w)
  @test !ishovered(leaf) && w.mouse == Vec2{px}(50px, 20px)
  go((-5px, 20px))                                # macOS can still say where it is outside
  @test !ishovered(leaf)
  go((50px, 20px))
  @test ishovered(leaf)
  # Back with a click and no move before it, as when the click brings the window to the front
  onmouseleave(w)
  onkey(w, KeyPress{Keys.mouse_left}(0, w)); frame(w)
  @test ishovered(leaf)
end

# A tool, like a button that it draws over the app, says the cursor first where it wants one,
# and leaves the rest of the window to the app
@use "./draw" set_tool! clear_tool! tool_cursor _cursor_shape
struct HandTool end
tool_cursor(::HandTool, w, pos) = pos[1] < 100px ? :hand : nothing
let w = Window(Page(), size=(300px, 100px))
  scene() = describe(convert(GeometricUI, w.ui), (300px, 100px))
  shape(pos) = (update_hover!(w, scene(), pos); get(_cursor_shape, objectid(w), :arrow))
  @test shape((50px, 50px)) == :arrow
  set_tool!(w, HandTool())
  @test shape((50px, 50px)) == :hand
  @test shape((200px, 50px)) == :arrow
  clear_tool!(w)
  @test shape((50px, 50px)) == :arrow
end

# Known cursor shapes and common aliases resolve to canonical MiniFB cursor symbols, and unknown shapes fall back to :arrow
@use "./draw" set_cursor! cursor_shapes cursor_shape
let w = Window(Page(), size=(100px, 100px))
  for sym in (:arrow, :hand, :pointer, :grab, :grabbing, :ibeam, :crosshair,
              :resize_x, :ew, :ew_resize, :resize_y, :ns, :ns_resize,
              :resize_nwse, :nwse_resize, :resize_nesw, :nesw_resize,
              :resize_all, :move, :not_allowed)
    @test haskey(cursor_shapes, sym)
    set_cursor!(w, sym)
    @test get(_cursor_shape, objectid(w), :arrow) == sym
    @test cursor_shape(sym) === cursor_shapes[sym]
    @test cursor_shape(sym) isa Symbol
  end
  @test cursor_shape(:pointer) === :hand
  @test cursor_shape(:resize_x) === :ew_resize
  @test cursor_shape(:resize_y) === :ns_resize
  @test cursor_shape(:move) === :resize_all
  set_cursor!(w, :unknown_cursor_xyz)
  @test get(_cursor_shape, objectid(w), :arrow) == :arrow
  @test cursor_shape(:unknown_cursor_xyz) === :arrow
end

# A node is told of a press that a node under it took, and not of one that came up to it
@use "./draw" ontaken frame
@use "github.com/jkroso/MiniFB.jl" KeyRelease
const taken = Any[]
@def mutable struct Pad <: SemanticUI
  clicks::Int = 0
  stops::Bool = false
end
describe(p::Pad) = Row(width(grow=GrowType.Grow), height(grow=GrowType.Grow), p.children...)
onkey(p::Pad, ::KeyPress{Keys.mouse_left}) = (p.clicks += 1; p.stops ? handled : nothing)
@def mutable struct Top <: SemanticUI end
describe(t::Top) = Row(width(grow=GrowType.Grow), height(grow=GrowType.Grow), t.children...)
ontaken(::Top, target, ::KeyPress{Keys.mouse_left}) = push!(taken, target)
let inner = Pad(), mid = Pad(inner), w = Window(Top(mid), size=(100px, 100px))
  frame(w)
  press() = (w.mouse = typeof(w.mouse)(50px, 50px); onkey(w, KeyPress{Keys.mouse_left}(0, w)); onkey(w, KeyRelease{Keys.mouse_left}(0, w)))
  press()
  @test (inner.clicks, mid.clicks) == (1, 1) && isempty(taken)
  mid.stops = true
  press()
  @test (inner.clicks, mid.clicks) == (2, 2) && taken == Any[inner]
end

# An event goes up through the semantic nodes until a handler returns `handled`
@def mutable struct Clickable <: SemanticUI
  clicks::Int = 0
  stops::Bool = false
end
describe(c::Clickable) = Row(width(grow=GrowType.Grow), c.children...)
onkey(c::Clickable, ::KeyPress{Keys.mouse_left}) = (c.clicks += 1; c.stops ? handled : nothing)
let w = Window(Box(), size=(100px, 100px)), click = KeyPress{Keys.mouse_left}(0, w)
  outer = Clickable(Clickable(Clickable()))
  middle = outer.firstchild
  @test emit(middle.firstchild, click) === nothing
  @test (middle.firstchild.clicks, middle.clicks, outer.clicks) == (1, 1, 1)
  middle.stops = true
  @test emit(middle.firstchild, click) === handled
  @test (middle.firstchild.clicks, middle.clicks, outer.clicks) == (2, 2, 1)
  # A button with an `onclick` keeps its click, and acts when the mouse button comes up. One without lets it go on up.
  pressed = Ref(0)
  row = Clickable(Button("Delete", onclick=_ -> pressed[] += 1), Button("Label"))
  @test emit(row.children[1], click) === handled
  @test (pressed[], row.clicks) == (0, 0)
  emit(row.children[2], click)
  @test row.clicks == 1
end

# `rect` tells a node where the last layout put it. A component that's put straight into a layout finds its window too.
@use "./draw" rect frame scene
@use "./Semantic/Checkbox" Checkbox
let box = Checkbox(), w = Window(Column(width(200px), height(100px), padding(10px), Alignment.Start, Box(height(30px)), box), size=(200px, 100px))
  @test rect(box) === nothing        # nothing is laid out yet
  frame(w)
  @test rect(box).top == 40px && rect(box).left == 10px
  @test scene(w).width == 200px
end

# A Scroll that `describe` makes anew on each frame stays where it was scrolled to
@use "github.com/jkroso/MiniFB.jl" onscroll
@use GeometryBasics: Vec2
@def mutable struct Feed <: SemanticUI end
tall() = Column(width(grow=GrowType.Grow), (Box(height(50px)) for _ in 1:20)...)
describe(f::Feed) = Row(width(grow=GrowType.Grow), height(grow=GrowType.Grow),
                        Scroll(width(grow=GrowType.Grow), height(grow=GrowType.Grow), tall()),
                        Scroll(width(grow=GrowType.Grow), height(grow=GrowType.Grow), tall()))
let w = Window(Feed(), size=(200px, 100px))
  scrolls() = Tuple(c.from for c in scene(w).children)
  frame(w)
  first_frame = scrolls()
  w.mouse = Vec2{px}(150px, 50px)             # over the Scroll on the right
  onscroll(w, Vec2{px}(0px, -2px))
  frame(w)
  @test scrolls()[2] !== first_frame[2]        # each frame has Scrolls of its own
  @test scrolls()[2].offset == 60px
  @test scrolls()[1].offset == 0px             # and the two don't share a place
  @test scrolls()[2].content_height == 1000px
end

# The wheel moves the Scroll under the mouse. When that Scroll is at its end, a
# new run of the wheel moves the Scroll round it.
@def mutable struct Nest <: SemanticUI end
describe(n::Nest) = Scroll(width(grow=GrowType.Grow), height(grow=GrowType.Grow),
                           Column(width(grow=GrowType.Grow),
                                  Scroll(width(grow=GrowType.Grow), height(80px), key=:inner, tall()),
                                  tall()))
let w = Window(Nest(), size=(200px, 100px))
  frame(w)
  outer() = scene(w).from
  inner() = scene(w).children[1].children[1].from
  w.mouse = Vec2{px}(100px, 40px)              # over the Scroll that's inside
  onscroll(w, Vec2{px}(0px, -1px))
  frame(w)
  @test inner().offset == 30px && outer().offset == 0px
  # The same run of the wheel stays with the inner Scroll when it gets to its end
  foreach(_ -> onscroll(w, Vec2{px}(0px, -100px)), 1:3)
  frame(w)
  @test inner().offset == 920px && outer().offset == 0px
  # ... and a new run moves the outer one
  sleep(0.25)
  onscroll(w, Vec2{px}(0px, -1px))
  frame(w)
  @test inner().offset == 920px && outer().offset == 30px
  # The other way, the inner Scroll has somewhere to go, so it moves
  sleep(0.25)
  w.mouse = Vec2{px}(100px, 40px)
  onscroll(w, Vec2{px}(0px, 1px))
  frame(w)
  @test inner().offset == 890px && outer().offset == 30px
end

# A Scroll that's drawn over another one takes the wheel, as it takes a click. The
# one under it doesn't move, even when the one on top is at its end.
@def mutable struct Layers <: SemanticUI end
describe(::Layers) = Stack(width(grow=GrowType.Grow), height(grow=GrowType.Grow), Alignment.Start,
                           Scroll(width(grow=GrowType.Grow), height(grow=GrowType.Grow), key=:under, tall()),
                           Row(width(grow=GrowType.Grow), height(grow=GrowType.Grow), Alignment.Start, padding(100px, 0px, 0px, 20px),
                               Scroll(width(100px), height(80px), key=:over, tall())))
@use "./draw" find_scroll_at
let w = Window(Layers(), size=(200px, 200px))
  frame(w)
  under() = scene(w).children[1].from
  over() = scene(w).children[2].children[1].from
  under().offset = 100px                       # the one under can move both ways
  w.mouse = Vec2{px}(60px, 140px)              # over the one on top
  @test find_scroll_at(scene(w), w.mouse).from === over()
  onscroll(w, Vec2{px}(0px, -1px))
  frame(w)
  @test over().offset == 30px && under().offset == 100px
  sleep(0.25)
  onscroll(w, Vec2{px}(0px, 2px))             # a new run, up past the top of the one on top
  frame(w)
  @test over().offset == 0px && under().offset == 100px
  # Beside the one on top, the wheel moves the one under
  sleep(0.25)
  w.mouse = Vec2{px}(160px, 140px)
  onscroll(w, Vec2{px}(0px, -1px))
  frame(w)
  @test over().offset == 0px && under().offset == 130px
end

# A node hears if a mouse wheel or two fingers on the trackpad sent a scroll
@use "./draw" MouseScroll
@def mutable struct Wheel <: SemanticUI
  heard::Vector{Bool} = Bool[]
end
describe(::Wheel) = Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow))
onscroll(n::Wheel, e::MouseScroll) = (push!(n.heard, e.wheel); handled)
let node = Wheel(), w = Window(node, size=(100px, 100px))
  frame(w)
  w.mouse = Vec2{px}(50px, 50px)
  onscroll(w, Vec2{px}(0px, 1px), true)
  onscroll(w, Vec2{px}(0px, 1px), false)
  # macOS says which sent a scroll. With no scroll from macOS, as here, it's two fingers.
  onscroll(w, Vec2{px}(0px, 1px))
  @test node.heard == [true, false, false]
end

# Each corner of a box has its own radius. Here the two at the top are round and the two at the bottom are square.
paint(ui, size=(40px, 40px)) = drawing(draw, size, describe(ui, size), scale=(1f0, 1f0))
inked(pixels, x, y) = reinterpret(UInt32, pixels[y, x]) >> 24 > 0x80
let pixels = paint(Box(width(40px), height(40px), radius(20px, 0px), background("black")))
  @test !inked(pixels, 2, 2) && !inked(pixels, 39, 2)       # the top corners are cut off
  @test inked(pixels, 2, 39) && inked(pixels, 39, 39)       # the bottom ones aren't
  @test inked(pixels, 20, 2)
end

# A dashed border has gaps along it, and a solid one has none
runs(pixels, y, xs) = count(i -> inked(pixels, xs[i], y) != inked(pixels, xs[i+1], y), 1:length(xs)-1)
let dashed = paint(Box(width(40px), height(40px), border(2px, :dashed, "black"))),
    dotted = paint(Box(width(40px), height(40px), border(2px, :dotted, "black"))),
    solid = paint(Box(width(40px), height(40px), border(2px, :solid, "black")))
  @test runs(solid, 1, 5:35) == 0
  @test runs(dashed, 1, 5:35) >= 4
  @test runs(dotted, 1, 5:35) > runs(dashed, 1, 5:35)
end

# A double border is two lines with a gap between them
let pixels = paint(Box(width(40px), height(40px), border(9px, :double, "black")))
  @test inked(pixels, 20, 2) && !inked(pixels, 20, 5) && inked(pixels, 20, 8) && !inked(pixels, 20, 12)
end

# A Text's `weight` picks how heavy its letters are, and a `subfamily` wins over it
@use "./Specific" text_width style
let plain = Text("mmmmmmmm", family="Helvetica"), bold = Text("mmmmmmmm", family="Helvetica", weight=700)
  @test style(plain) == "" && style(bold) == "Bold"
  @test text_width(bold, bold.content) > text_width(plain, plain.content)
  @test style(Text("m", weight=700, subfamily="Light")) == "Light"
end

# A menu is an ordinary node in a popup. A click on an item picks it, and a click outside closes it.
@use "./draw" show_menu! popup! popups hide_menu! show_tooltip! close_popup! arrow_point
@use "./abstract" focus
"Something to click in a popup"
@def mutable struct Hit <: SemanticUI end
describe(::Hit) = Box(width(grow=GrowType.Grow), height(30px))
const hits = Int[]
onkey(::Hit, ::KeyPress{Keys.mouse_left}) = (push!(hits, 1); handled)
@use "./Semantic/Menu" Menu Item onselect
let picked = Int[], w = Window(Page(Dropdown(options=["a", "b"])), size=(300px, 200px))
  mouse(x, y) = (pos = Vec2{px}(px(x), px(y)); onmouse(w, MouseMove(pos, w)); w.mouse = pos; frame(w))
  click(x, y) = (mouse(x, y); onkey(w, KeyPress{Keys.mouse_left}(0, w)); frame(w))
  press(k) = (onkey(w, KeyPress{k}(0, w)); frame(w))
  open() = (show_menu!(w, ["Cut", "Copy", "Paste"], 100px, 50px, 120px, onselect=i -> push!(picked, i)); frame(w))
  frame(w)
  open()
  menu = only(popups(w)).scene
  @test (menu.left, menu.top, menu.width) == (100px, 50px, 120px)
  click(110, 50 + 1 + 32 + 16)                       # the middle of the second item
  @test picked == [2] && isempty(popups(w))
  open(); click(20, 150)                             # outside the menu
  @test picked == [2, 0] && isempty(popups(w))
  # The arrow keys move the highlight, Return picks, and Escape closes
  open(); press(Keys.down); press(Keys.down); press(Keys.down); press(Keys.up); press(Keys.enter)
  @test picked == [2, 0, 2]
  open(); press(Keys.up); press(Keys.enter)          # up from nothing goes to the last item
  @test picked == [2, 0, 2, 3]
  open(); press(Keys.escape)
  @test picked == [2, 0, 2, 3, 0] && isempty(popups(w))

  # A dropdown opens its menu under itself, and the menu's click doesn't reach the app behind it
  dropdown = w.ui.firstchild
  click(50, 18)
  @test dropdown.open
  menu = only(popups(w)).scene
  @test menu.top == rect(dropdown).top + rect(dropdown).height + 2px
  press(Keys.down); press(Keys.down); press(Keys.enter)
  @test dropdown.selected == 2 && !dropdown.open

  # The menu stays under the dropdown when the dropdown moves, and closes when the dropdown is gone
  click(50, 18)
  spacer = Box(height(30px))
  w.ui.firstchild = spacer; spacer.nextsibling = dropdown; dropdown.prevsibling = spacer; setfield!(spacer, :parent, w.ui)
  frame(w)
  @test rect(dropdown).top == 30px
  @test only(popups(w)).scene.top == rect(dropdown).top + rect(dropdown).height + 2px
  w.ui.firstchild = spacer; spacer.nextsibling = nothing
  frame(w)
  @test isempty(popups(w)) && !dropdown.open
  w.ui.firstchild = dropdown; dropdown.prevsibling = nothing; frame(w)

  # A menu near the bottom of the window moves up to stay in it
  show_menu!(w, ["One", "Two", "Three"], 100px, 190px, 120px); frame(w)
  bottom = only(popups(w)).scene
  @test bottom.top + bottom.height <= 200px
  hide_menu!(w)

  # A menu that's taller than the window stays in it, on the side with more room, and scrolls to the rest
  many = ["Item $i" for i in 1:30]
  show_menu!(w, many, 100px, 30px, 120px); frame(w)
  tall = only(popups(w)).scene
  @test tall.top == 30px && tall.top + tall.height <= 200px
  mouse(150, 100)
  onscroll(w, Vec2{px}(0px, -2px)); frame(w)
  list = only(popups(w)).content
  @test list.scroll.offset == 60px
  frame(w); frame(w)
  @test list.scroll.offset == 60px   # it stays scrolled
  hide_menu!(w)
  show_menu!(w, many, 100px, 170px, 120px); frame(w)
  above = only(popups(w)).scene
  @test above.top >= 4px && above.top + above.height <= 170px
  hide_menu!(w)
  show_menu!(w, many, 100px, 1px, 120px); frame(w)   # 6 items have room under it, so it goes there though there's none above
  @test only(popups(w)).scene.top == 1px
  hide_menu!(w)
  show_menu!(w, many, 100px, 170px, 120px); frame(w)
  list = only(popups(w)).content
  foreach(_ -> press(Keys.down), 1:12)
  @test list.active == 12 && list.scroll.offset >= 12 * 32px - list.scroll.viewport   # the arrows keep the item in sight
  hide_menu!(w)
  # The words of an item that's too long stop at the edge of the menu
  show_menu!(w, ["A name that is much too long for a menu this narrow"], 100px, 30px, 120px); frame(w)
  narrow = only(popups(w)).scene
  @test narrow.width == 120px
  hide_menu!(w)

  # A tooltip is beside its target, the mouse goes through it, and the next mouse move takes it away
  show_tooltip!(w, Box(padding(8px, 5px), Text("Save")), 100px, 100px, 40px, 20px, placement=:bottom); frame(w)
  tip = only(popups(w)).scene
  @test tip.top == 124px && tip.left + tip.width / 2 == 120px
  @test hittest(w, Vec2{px}(120px, 130px)) isa Page        # the page behind it, not the tooltip
  mouse(10, 150)
  @test isempty(popups(w))

  # A popup that isn't modal takes the mouse over it and no more: a click outside goes to the app, and it stays open
  popup!(w, Hit(), anchor=(100px, 100px, 40px, 20px), placement=:bottom, width=80px, key=:found, modal=false); frame(w)
  found = only(popups(w)).scene
  click(found.left.value + 5, found.top.value + 5)
  @test hits == [1] && length(popups(w)) == 1
  click(50, 18)                                      # on the dropdown behind it, which opens its menu
  @test dropdown.open && any(p -> p.key == :found, popups(w))
  press(Keys.escape)                                 # closes the menu, and not the list
  @test !dropdown.open && only(popups(w)).key == :found
  close_popup!(w, :found); frame(w)
  # It's told about a click outside it, but not about one on it or on its anchor
  away = Ref(0)
  popup!(w, Hit(), anchor=(100px, 100px, 40px, 20px), placement=:bottom, width=80px, key=:found, modal=false, onaway=() -> away[] += 1); frame(w)
  click(found.left.value + 5, found.top.value + 5); click(110, 110)
  @test away[] == 0
  click(20, 190)
  @test away[] == 1 && length(popups(w)) == 1
  close_popup!(w, :found); empty!(hits); frame(w)

  # A list that opened over a form closes on a click in the form, which goes on to what's under it. The form stays
  closed = Symbol[]
  form() = popup!(w, Hit(), anchor=(10px, 10px), width=200px, key=:form, onclose=() -> push!(closed, :form))
  list() = (popup!(w, Hit(), anchor=(20px, 20px, 30px, 10px), gap=20px, width=60px, key=:list, onclose=() -> push!(closed, :list)); frame(w))
  form(); list()
  focus(popups(w)[2].content)
  click(180, 25)
  @test closed == [:list] && only(popups(w)).key == :form && hits == [1]
  @test w.focus === only(popups(w)).content          # the keyboard isn't left in the list that's gone
  # A click on what the list hangs off only closes it
  list(); click(25, 25)
  @test closed == [:list, :list] && only(popups(w)).key == :form && hits == [1]
  # A click in the list leaves both, and one outside both closes both
  list(); click(25, 60)
  @test length(popups(w)) == 2 && hits == [1, 1]
  click(280, 190)
  @test isempty(popups(w)) && closed[3:end] == [:form, :list]
  empty!(hits)
  # One that's put below the right end of its anchor ends where the anchor ends
  popup!(w, Box(width(90px), height(20px)), anchor=(100px, 100px, 40px, 20px), placement=:below_end, gap=2px, key=:end, modal=false); frame(w)
  ends = only(popups(w)).scene
  @test ends.left + ends.width == 140px && ends.top == 122px
  close_popup!(w, :end); frame(w)

  # A tooltip beside something at the edge of the window moves in to stay whole, on the left and on the right
  words = Box(padding(8px, 5px), Text("Count things on the plan"))
  show_tooltip!(w, words, 2px, 100px, 20px, 20px, placement=:bottom); frame(w)
  @test only(popups(w)).scene.left == 4px
  show_tooltip!(w, words, 280px, 100px, 20px, 20px, placement=:bottom); frame(w)
  tip = only(popups(w)).scene
  @test tip.left + tip.width == 296px
  # One with no room under its target goes over it, and comes back under a target at the top
  show_tooltip!(w, words, 100px, 180px, 40px, 16px, placement=:bottom); frame(w)
  tip = only(popups(w))
  @test tip.scene.top + tip.scene.height == 176px && tip.content.placement == :top
  show_tooltip!(w, words, 100px, 2px, 40px, 16px, placement=:top); frame(w)
  tip = only(popups(w))
  @test tip.scene.top == 22px && tip.content.placement == :bottom
  # One at the side of its target moves in from the top of the window
  show_tooltip!(w, words, 100px, 0px, 40px, 10px, placement=:right); frame(w)
  @test only(popups(w)).scene.top == 4px
  # The arrow of one beside its target is in line with the target's middle, which is the tooltip's middle
  show_tooltip!(w, Box(padding(8px, 5px), Text("Show transcription", size=12px)), 100px, 100px, 24px, 24px, placement=:right); frame(w)
  tip = only(popups(w))
  @test tip.scene.height < 22px   # too short to keep the arrow clear of its corners
  @test arrow_point(tip.content, tip.scene)[2] == 112px
  @test tip.scene.top + tip.scene.height / 2 == 112px
  mouse(10, 150)
end

# A tooltip of a node goes under the node as it is in the frame that shows the tooltip.
# This one gets wider when the mouse is over it, on the frame after the mouse comes.
"Something that's wider with the mouse over it, and shows a tooltip"
@def mutable struct Widens <: SemanticUI end
describe(g::Widens) = Box(width(ishovered(g) ? 200px : 120px), height(20px))
onmouse(g::Widens, e::MouseMove) = show_tooltip!(e.window, Box(padding(8px, 5px), Text("Wide")), g, placement=:bottom)
let w = Window(Page(Widens()), size=(300px, 200px))
  frame(w)
  node = w.ui.firstchild
  @test rect(node).width == 120px
  pos = Vec2{px}(10px, 10px)
  onmouse(w, MouseMove(pos, w)); w.mouse = pos; frame(w)
  @test rect(node).width == 200px
  tip = only(popups(w))
  @test tip.scene.left + tip.scene.width / 2 == 100px
  @test arrow_point(tip.content, tip.scene)[1] == 100px
  close_popup!(w, :tooltip)
end

# A bubble can be a card with a line round it, as a popover is. The line goes round the box and
# its arrow as one shape: it leaves the box's top where the arrow starts, and goes along the arrow's sides.
@use "./draw" Bubble
@use Colors: @colorant_str
let card = Bubble(content=Box(width(60px), height(40px)), target=(40px, 0px, 20px, 10px), placement=:bottom,
                  fill=colorant"white", line=colorant"black", corner=8px, arrow=7px, shade=Shadow())
  # As tall as the card and its padding, so that the card isn't moved down to its middle
  pixels = paint(Box(width(100px), height(80px), padding(20px), card), (100px, 80px))
  # The pixel `x`, `y` is the one whose bottom right corner is at (x, y)
  opaque(x, y) = reinterpret(UInt32, pixels[y, x]) >> 24 > 0xc0
  white(x, y) = opaque(x, y) && reinterpret(UInt32, pixels[y, x]) & 0xff > 0xc0
  black(x, y) = opaque(x, y) && reinterpret(UInt32, pixels[y, x]) & 0xff < 0x40
  # A 1px line on a slant spreads over two pixels, so it's grey in each, and not quite opaque
  inked(x, y) = reinterpret(UInt32, pixels[y, x]) >> 24 > 0x80 && reinterpret(UInt32, pixels[y, x]) & 0xff < 0xa0
  # The box is at 20, 20 and 60 wide, so the arrow points up from its middle, to a tip at 50, 13
  @test arrow_point(card, (left=20px, top=20px, width=60px, height=40px))[1] == 50px
  @test white(50, 18) && white(51, 18)                     # inside the arrow
  @test !opaque(50, 12) && !opaque(40, 18)                 # past its tip, and beside it
  @test black(30, 21) && black(70, 21)                     # the line along the box's top
  @test white(50, 21)                                      # which leaves the top where the arrow is
  # Across the arrow, a little above the box: nothing, then its line, then white inside it
  row = [(opaque(x, 18), inked(x, 18)) for x in 40:50]
  @test !row[1][1] && any(last, row) && white(50, 18)
  @test findfirst(last, row) < findfirst(x -> white(x, 18), 40:50)
end

# A bubble's arrow meets its box with no gap, wherever in a pixel the box's edge is. The page
# showed through the pixel where they met when that edge was part of the way across it.
let alpha(pixels, x, y) = reinterpret(UInt32, pixels[y, x]) >> 24
  for at in (20px, 20.25px, 20.5px, 20.75px), line in (nothing, colorant"black")
    tip = Bubble(content=Box(width(40px), height(40px)), target=(0px, 35px, 10px, 10px), placement=:right,
                 fill=colorant"white", line=line, shade=Shadow())
    pixels = paint(Box(width(80px), height(80px), padding(at, 20px), tip), (80px, 80px))
    @test all(x -> alpha(pixels, x, 40) == 0xff, 19:24)   # from inside the arrow to inside the box
  end
end

# A `Menu` of `Item`s tells `onselect` which item was clicked
const chosen = Int[]
onselect(::Menu, i::Int) = push!(chosen, i)
let w = Window(Page(), size=(300px, 200px)), menu = Menu(Item("Cut"), Item("Copy"))
  frame(w)
  show_menu!(w, menu, 20px, 20px, 160px); frame(w)
  pos = Vec2{px}(60px, 20px + 4px + 1px + 32px + 10px)       # in the second item
  onmouse(w, MouseMove(pos, w)); w.mouse = pos; frame(w)
  onkey(w, KeyPress{Keys.mouse_left}(0, w))
  @test chosen == [2] && isempty(popups(w))
end

# Helvetica has no medium weight. Like CSS, 500 then gives its regular letters, not its bold ones.
let wide(weight) = text_width(Text("mmmmmmmm", family="Helvetica", weight=weight), "mmmmmmmm")
  @test wide(500) == wide(400) < wide(700)
end

# A window uses a layout again while nothing in it has changed, and notices a change by itself
@use "./draw" resolve_layout
let tree = Column(width(100px), height(100px), Alignment.Start, Box(height(20px)), Box(height(30px)))
  id = UInt(1)
  first_layout = resolve_layout(tree, Vec2{px}(100px, 100px), id)
  @test resolve_layout(tree, Vec2{px}(100px, 100px), id) === first_layout
  tree.children[1].height = height(40px)
  changed = resolve_layout(tree, Vec2{px}(100px, 100px), id)
  @test changed !== first_layout && changed.children[2].top == 40px
end

# Files that are dropped on a window go to the app that the window shows
@use "github.com/jkroso/MiniFB.jl" onfiledrop
@def mutable struct Tray <: SemanticUI
  files::Vector{String} = String[]
end
describe(t::Tray) = Box(width(100px), height(100px))
onfiledrop(t::Tray, w::Window, paths) = append!(t.files, paths)
let tray = Tray(), w = Window(tray, size=(100px, 100px))
  frame(w)
  onfiledrop(w, ["/tmp/a.png", "/tmp/b.md"])
  @test tray.files == ["/tmp/a.png", "/tmp/b.md"]
  # An app that doesn't take files leaves them
  @test onfiledrop(Window(Box(width(10px)), size=(100px, 100px)), ["/tmp/a.png"]) === nothing
end

# A window that closes tells the app that it shows, and what was kept for the window is forgotten.
# A window that isn't on the screen is closed as soon as it's asked to close.
@use "github.com/jkroso/MiniFB.jl" onclose
@use "./draw" scene popups
@def mutable struct Shop <: SemanticUI
  closed::Int = 0
end
describe(s::Shop) = Box(width(100px), height(100px))
onclose(s::Shop, w::Window) = (s.closed += 1)
let shop = Shop(), w = Window(shop, size=(100px, 100px))
  frame(w)
  show_tooltip!(w, Box(padding(8px, 5px), Text("Open")), shop, placement=:bottom)
  frame(w)
  @test scene(w) !== nothing && !isempty(popups(w))
  @test !isopen(w)   # it was never on the screen
  close(w)
  @test shop.closed == 1
  @test scene(w) === nothing && isempty(popups(w))
end

# A popup that opens while the window draws, as one from a background task can, shows on the next frame.
# The frame drew the list of popups as it was then, so the new one had no place yet, and the frame threw.
"Something that opens a popup the first time it's drawn"
@def mutable struct Opener <: SemanticUI
  window::Any = nothing
  opened::Bool = false
end
describe(::Opener) = Box(width(100px), height(100px))
draw(ctx, size, ui::ConcreteRect, o::Opener) = begin
  o.opened || popup!(o.window, Box(width(20px), height(20px)), anchor=(10px, 10px), key=:late)
  o.opened = true
  nothing
end
let opener = Opener(), w = Window(opener, size=(100px, 100px))
  opener.window = w
  # The window keeps its list of popups from its first popup on, and the frame drew that list
  popup!(w, Box(width(20px), height(20px)), key=:first); close_popup!(w, :first)
  frame(w)
  @test opener.opened && only(popups(w)).key == :late
  @test 0 < w.wake <= 0.001                 # the window wakes at once to show it
  frame(w)
  @test only(popups(w)).scene !== nothing
end

# A node that asks for a frame at once gets one, also in a window that wakes by itself, as one with a blinking caret does.
# A wake of 0 means "wait for input" to MiniFB, so the window waited for the mouse to move.
@use "./draw" redraw_in!
"Something that asks for another frame at once, a set number of times"
@def mutable struct Hasty <: SemanticUI
  left::Int = 0
end
describe(h::Hasty) = (h.left > 0 && (h.left -= 1; redraw_in!(h, 0)); Box(width(20px), height(20px)))
let hasty = Hasty(left=2), w = Window(hasty, size=(100px, 100px))
  w.wake = 0.5
  frame(w)
  @test 0 < w.wake <= 0.001
  frame(w)
  @test 0 < w.wake <= 0.001
  frame(w)
  @test w.wake == 0.5                       # it stopped asking, so the window has its own wake again
  w.wake = 0.0; hasty.left = 1
  frame(w)
  @test 0 < w.wake <= 0.001
  frame(w)
  @test w.wake == 0.0
end

# A container that's above the rest is drawn over what comes after it, and the place that it's in doesn't cut it off.
# This black bar hangs from a place 1px big in the top half, 50px down, over the white bottom half. It gets the click there.
@def mutable struct HangingBar <: SemanticUI end
describe(::HangingBar) = Box(width(min=60px), height(min=20px), background("black"))
@def mutable struct BottomHalf <: SemanticUI end
describe(::BottomHalf) = Box(width(100px), height(50px), background("white"))
hanging(above) = Column(width(100px), height(100px), Alignment.Start,
  Box(width(100px), height(50px), Alignment.Start,
      Box(width(max=1px), height(max=1px), Alignment.Start, clip=true,
          Box(width(min=60px), height(min=20px), Alignment.Start, above=above, offset_y=50px, HangingBar()))),
  BottomHalf())
let colour(pixels, x, y) = reinterpret(UInt32, pixels[y, x]) & 0x00ffffff
  over, under = hanging(true), hanging(false)
  @test colour(paint(over, (100px, 100px)), 30, 60) == 0
  @test colour(paint(under, (100px, 100px)), 30, 60) == 0x00ffffff
  @test hittest(describe(over, (100px, 100px)), (30px, 60px)) isa HangingBar
  @test hittest(describe(under, (100px, 100px)), (30px, 60px)) isa BottomHalf
  # Past the end of the bar, the click is the bottom half's
  @test hittest(describe(over, (100px, 100px)), (80px, 60px)) isa BottomHalf
end
