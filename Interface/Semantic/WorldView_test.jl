@use Test: @test
@use "github.com/jkroso/MiniFB.jl" Window Keys KeyPress KeyRelease MouseMove onkey onmouse onscroll
@use "github.com/jkroso/Font.jl/units" px
@use "../Geometric"...
@use "../draw" frame rect MouseScroll
@use "../testing"...
@use GeometryBasics: Vec2
@use "./World" World Shape Part Coat Place Vec place bounds triangles Camera Spot Tile Detail
@use "./WorldView" WorldView show! gaze target carry! play! has_life waiting solid
@use "./WorldView" => view
@use "./Solid" Solid floor_under roof_over out_of clearance
@use "./WorldGL" dot3
@use "./GLTF" => GLTF

# A field 200 m across, with a block 20 m square and 30 tall in its middle and three trees round it
square(a, b, z) = Vec[(a[1], a[2], z), (b[1], a[2], z), (b[1], b[2], z), (a[1], a[2], z), (b[1], b[2], z), (a[1], b[2], z)]
block(lo, hi) = begin
  c = [(x, y, z) for z in (lo[3], hi[3]), y in (lo[2], hi[2]), x in (lo[1], hi[1])]
  sides = [(1, 3, 4, 2), (5, 6, 8, 7), (1, 2, 6, 5), (3, 7, 8, 4), (1, 5, 7, 3), (2, 4, 8, 6)]
  Vec[Float32.(c[i]) for (a, b, d, e) in sides for i in (a, b, d, a, d, e)]
end

const field = Shape(square((-100f0, -100f0), (100f0, 100f0), 0f0))
const tower = Shape(block((-10, -10, 0), (10, 10, 30)))
const tree = Shape(block((-2, -2, 0), (2, 2, 8)))
const world = World([Part(field, Coat(colour=(0.3, 0.45, 0.2), rough=0.9)),
                     Part(tower, Coat(colour=(0.8, 0.75, 0.7), rough=0.6)),
                     Part(tree, Coat(colour=(0.2, 0.35, 0.15)), at=[place((40, 0, 0)), place((-40, 30, 0), turn=30, scale=1.5), place((0, -50, 0))])])

# The box round a world counts each place of a part that's drawn at many
let (lo, hi) = bounds(world)
  @test lo == (-100f0, -100f0, 0f0)
  @test hi == (100f0, 100f0, 30f0)
  @test triangles(world) == 2 + 12 + 3 * 12
end

const out = get(ENV, "WORLD_PICTURES", mktempdir())

let v = WorldView(world, fill=true), w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(480px, 320px))
  frame(w)
  @test v.home !== nothing
  save_png(joinpath(out, "world.png"), w)
  p = pixels(joinpath(out, "world.png"))
  rows, cols = size(p)
  rgb(x) = (Int(x >> 16 & 0xff), Int(x >> 8 & 0xff), Int(x & 0xff))
  # The field is green
  field = rgb(p[rows * 3 ÷ 4, cols ÷ 2])
  @test field[2] > field[1] && field[2] > field[3]
  # Looking level, the sky is at the top, and it's blue
  v.pitch = 5.0
  save_png(joinpath(out, "level.png"), w)
  sky = rgb(pixels(joinpath(out, "level.png"))[3, cols ÷ 2])
  @test sky[3] > sky[2] > sky[1]
end

"Where the point `p` of the world shows in the window, in px from its top left, in the last picture"
shows(v, p) = begin
  _, _, area, seen = v.last
  q = seen * Float32[p..., 1]
  ((q[1] / q[4] + 1) / 2 * area.width.value + area.left.value, (1 - q[2] / q[4]) / 2 * area.height.value + area.top.value)
end

"Drag from `from` to `to` in four steps, with the keys in `mods` held"
drag!(w, from, to, mods...; button=Keys.mouse_left) = begin
  move!(w, from)
  holding(w, mods) do
    w.keys |= button
    onkey(w, KeyPress{button}(0, w))
    for k in 1:4
      at = Vec2{px}(px(from[1] + (to[1] - from[1]) * k / 4), px(from[2] + (to[2] - from[2]) * k / 4))
      onmouse(w, MouseMove(at, w))
      w.mouse = at
    end
    w.keys ⊻= button
    onkey(w, KeyRelease{button}(0, w))
  end
  frame(w)
end

near(a, b; atol=1) = all(abs.(a .- b) .<= atol)
far(a, b) = sqrt(dot3(a .- b, a .- b))

"Draw the view's world, and wait for another thread to sort what you can't go through in it"
sorted!(w, v) = (frame(w); wait(v.sorting[2]); frame(w); v)

# What you can't go through: the floor under a point, the roof over it, and where a ball goes to touch nothing
let s = Solid(world)
  @test floor_under(s, (50, 50, 5)) == 0                  # the field
  @test floor_under(s, (0, 0, 40)) == 30                  # the tower's top
  @test floor_under(s, (0, 0, -1)) == -Inf32              # nothing under the field
  @test roof_over(s, (0, 0, 10)) == 30
  @test roof_over(s, (50, 50, 1)) == Inf32
  # A ball in the tower's east wall goes out of it the shortest way, and a level one along the ground
  @test near(out_of(s, (10.1, 0, 15), 0.3), (10.3, 0, 15), atol=0.01)
  @test near(out_of(s, (10.1, 3, 0.2), 0.3; level=true), (10.3, 3, 0.2), atol=0.01)
  # A ball on the field rises off it
  @test near(out_of(s, (50, 50, 0.1), 0.3), (50, 50, 0.3), atol=0.01)
  # A tree drawn at many places stops you at each of them
  @test floor_under(s, (40, 0, 20)) == 8 && floor_under(s, (0, -50, 20)) == 8
  # How far a point is from the nearest surface, up to a limit
  @test clearance(s, (10.5, 0, 15), 2) ≈ 0.5 && clearance(s, (50, 50, 1.62), 2) ≈ 1.62 && clearance(s, (50, 50, 1.62), 1) == 1
end

# Nothing by you is cut open: 0.4 m from a red wall, 20 m up and facing it, in a field 2 km across, you see the wall,
# not the field beyond it, though nothing nearer than a fifth of your height over the ground would be drawn
let wall = Vec[(10, y, z) for (y, z) in ((-20, 0), (20, 0), (20, 40), (-20, 0), (20, 40), (-20, 40))],
    big = Shape(square((-1000f0, -1000f0), (1000f0, 1000f0), 0f0))
  v = WorldView(World([Part(big, Coat(colour=(0.3, 0.45, 0.2), rough=0.9)), Part(Shape(wall), Coat(colour=(0.9, 0.03, 0.03)))]), fill=true)
  w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(480px, 320px))
  sorted!(w, v)
  v.eye, v.yaw, v.pitch = (10.4f0, 0f0, 20f0), 270.0, 0.0
  frame(w)
  save_png(joinpath(out, "wall.png"), w)
  p = pixels(joinpath(out, "wall.png"))
  c = p[size(p, 1) ÷ 2, size(p, 2) ÷ 2]
  @test Int(c >> 16 & 0xff) > Int(c >> 8 & 0xff) + 50
end

# A triangle too big for the squares, like a meadow's, is looked at everywhere. A fence stops you but isn't drawn.
let meadow = Shape(square((-5000f0, -5000f0), (5000f0, 5000f0), 0f0)), rail = Shape(block((-1, -100, 0), (1, 100, 1.1)))
  s = Solid(World([Part(meadow)], fences=[rail]))
  @test length(s.wide) == 2 && floor_under(s, (3000, -4000, 2)) == 0
  @test near(out_of(s, (1.2, 40, 0.9), 0.3; level=true), (1.3, 40, 0.9), atol=0.01)
end

let v = WorldView(world, fill=true), w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(480px, 320px))
  frame(w)
  # The point under the mouse is on the surface there: here, the middle of the tower's top
  at = shows(v, (0, 0, 30))
  @test near(target(v, at), (0, 0, 30), atol=0.5)
  # Where there's only sky, it's on the ground in that way
  @test target(v, (240, 2))[3] ≈ 0 atol=1e-3
  sorted!(w, v)
  # A drag with ⌥ held turns you round the point that you pressed: it stays where it shows, and you're as far from it
  yaw, pitch, gap = v.yaw, v.pitch, far(v.eye, (0, 0, 30))
  drag!(w, at, at .+ (80, 40), Keys.opt)
  @test v.yaw ≈ mod(yaw + 20, 360) && v.pitch ≈ pitch + 10
  @test far(v.eye, (0, 0, 30)) ≈ gap rtol=1e-4
  @test near(shows(v, (0, 0, 30)), at)
  # With ⇧ held, the point that you pressed follows the mouse
  at = shows(v, (0, 0, 30))
  drag!(w, at, at .+ (40, 20), Keys.shft)
  @test near(shows(v, (0, 0, 30)), at .+ (40, 20))
  # A click hides the pointer, and then each move of the mouse turns your head where you stand
  eye, yaw, pitch = v.eye, v.yaw, v.pitch
  click!(w, (240, 160))
  @test v.locked !== nothing && v.locked[1] == (240px, 160px)
  onmouse(w, MouseMove(Vec2{px}(280px, 150px), w))
  @test v.eye == eye && v.yaw ≈ mod(yaw + 40 * view.LOOK, 360) && v.pitch ≈ pitch - 10 * view.LOOK
  # The pointer is kept where it was hidden, so the next move turns you by as much again
  onmouse(w, MouseMove(Vec2{px}(280px, 150px), w))
  @test v.yaw ≈ mod(yaw + 80 * view.LOOK, 360)
  # Scrolling flies you forwards, the way you look
  g = gaze(v)
  onscroll(w, Vec2{px}(0px, 5px))
  @test dot3(v.eye .- eye, g) > 0
  # Esc gives the pointer back. The next click hides it again, and the one after it goes back to where you started.
  press!(w, Keys.escape)
  @test v.locked === nothing
  v.clicked = 0.0
  # Scrolling with ⌘ held goes towards the point under the mouse, which stays under it
  at = shows(v, (0, 0, 30))
  move!(w, at)
  gap = far(v.eye, (0, 0, 30))
  holding(() -> onscroll(w, Vec2{px}(0px, 7px)), w, (Keys.cmd,))
  frame(w)
  @test far(v.eye, (0, 0, 30)) ≈ gap / exp(0.7) rtol=1e-3
  @test near(shows(v, (0, 0, 30)), at)
  # A flick of the trackpad out stops ten times the world's size from its middle, where the view still draws
  for _ in 1:60; holding(() -> onscroll(w, Vec2{px}(0px, -3px)), w, (Keys.cmd,)) end
  frame(w)
  @test far(v.eye, (0, 0, 15)) ≈ 10 * far((-100, -100, 0), (100, 100, 30)) rtol=1e-3
  # Two clicks go back to where you started
  click!(w, (240, 160)); click!(w, (240, 160))
  @test (v.eye, v.yaw, v.pitch, v.fov) == v.home
  # A view that loses the keyboard gives the pointer back
  @test v.locked !== nothing
  view.onblur(v, v)
  @test v.locked === nothing
  # Once a click has given it the keyboard, W flies you the way you look, down as well, and faster the higher you are
  eye, g = v.eye, gaze(v)
  w.keys |= Keys.w
  onkey(w, KeyPress{Keys.w}(0, w))
  v.stepped = time() - 0.05
  frame(w)
  w.keys ⊻= Keys.w
  onkey(w, KeyRelease{Keys.w}(0, w))
  moved = v.eye .- eye
  @test moved[3] < 0 && dot3(moved, g) / far(v.eye, eye) ≈ 1
  @test far(v.eye, eye) ≈ view.SPEED * eye[3] * 0.05 rtol=0.2
  frame(w)
  @test !v.moving
  # ⌘W isn't flying: it's left for the window, which closes
  @test onkey(v, KeyPress{Keys.w}(0, (keys=Keys.cmd,))) === nothing
  # A new world shows from where you are
  eye = v.eye
  show!(v, World([Part(field), Part(tower)]))
  frame(w)
  @test v.eye == eye && v.box[2][3] == 30
  # A view made again, as when code runs again, carries on where the last one was, with what it drew with
  again = WorldView(world, fill=true)
  carry!(again, v)
  @test again.eye == v.eye && again.home == v.home && !isempty(again.drawers) && isempty(v.drawers)
end

"Hold `keys` while `secs` seconds pass, a tenth of a second for each frame"
pass!(w, v, secs, keys...) = begin
  foreach(k -> (w.keys |= k; onkey(w, KeyPress{k}(0, w))), keys)
  for _ in 1:round(Int, secs / 0.1)
    v.stepped = time() - 0.1
    frame(w)
  end
  foreach(k -> (w.keys ⊻= k; onkey(w, KeyRelease{k}(0, w))), keys)
  frame(w)
end

# As you walk, you fall onto what's under you, walk up steps, walls stop you, and space jumps
let steps = [Part(Shape(block((x, -5, 0), (x + 1, 5, h)))) for (x, h) in ((-25, 0.3), (-24, 0.6), (-23, 0.9))]
  ground = World([Part(field); steps; Part(Shape(block((-22, -5, 0), (-15, 5, 0.9)))); Part(Shape(block((-15, -5, 0), (-14, 5, 2.9))))])
  v = WorldView(ground, fill=true)
  w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(480px, 320px))
  sorted!(w, v)
  v.eye, v.yaw, v.pitch = (-40f0, 0f0, 60f0), 90.0, 0.0
  click!(w, (240, 160))
  # V walks you: from high up you fall to the ground in about a second, and your eyes are 1.62 m over it
  press!(w, Keys.v)
  @test v.walking
  pass!(w, v, 1.5)
  @test v.standing && v.eye[3] ≈ 1.62f0 && v.eye[1] == -40
  @test !v.moving
  # Walking east, you go up the three steps, and the wall stops you
  pass!(w, v, 6, Keys.w, Keys.shft)
  @test v.eye[1] ≈ -15 - view.GIRTH atol=0.02
  @test v.feet ≈ 0.9f0 && v.eye[3] ≈ 0.9f0 + 1.62f0
  # Space jumps, and you land where you were
  press!(w, Keys.space)
  v.stepped = time() - 0.1
  frame(w)
  @test v.feet > 1
  pass!(w, v, 1.5)
  @test v.feet ≈ 0.9f0 && v.standing
  # Back down the steps, west, you come to the ground again
  v.yaw = 270.0
  pass!(w, v, 3, Keys.w, Keys.shft)
  @test v.feet == 0 && v.eye[1] < -27
  # V flies you. Q takes you down, and the ground stops you before your eyes reach it.
  press!(w, Keys.v)
  @test !v.walking
  pass!(w, v, 2, Keys.q)
  @test v.eye[3] ≈ view.BALL atol=0.01
  # Flying east, low down, you slide up the steps as they come, and the wall stops you
  v.yaw = 90.0
  pass!(w, v, 4, Keys.w)
  @test v.eye[1] ≈ -15 - view.BALL atol=0.02
end

# Keys take you to a world's places. 1 flies you to a place over the tower, and 1 again to the next one of its kind.
# G walks you on the tower's roof, with a narrow lens. A key with ⌘ held, or that's no place's key, does nothing.
let asked = Int[], digit(c) = getproperty(Keys, Symbol(c))
  over(n, _) = (push!(asked, n); (Camera(Vec((0, -60 - 10n, 40)), Vec((0, 0.6, -0.8)), 0f0), false))
  roof(n, _) = (Camera(Vec((0, 0, 35)), Vec((1, 0, 0)), 0.3f0), true)
  v = WorldView(World(world.parts, spots=[Spot('1', "Over the tower", over), Spot('g', "On the roof", roof)]), fill=true)
  w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(480px, 320px))
  sorted!(w, v)
  click!(w, (240, 160))
  fov = v.fov
  press!(w, digit('1'))
  @test v.eye == Vec((0, -60, 40)) && !v.walking && all(gaze(v) .≈ Vec((0, 0.6, -0.8)))
  @test v.note == "Over the tower. Press 1 again for the next."
  press!(w, digit('1'))
  @test v.eye == Vec((0, -70, 40)) && asked == [0, 1] && v.note == "Over the tower"
  press!(w, Keys.g)
  @test v.walking && v.fov ≈ rad2deg(0.3)
  pass!(w, v, 1.5)
  @test v.standing && v.feet ≈ 30 && v.eye[1:2] == (0, 0)
  press!(w, digit('1'))
  @test v.fov == fov && !v.walking
  press!(w, digit('2'))
  press!(w, digit('1'), Keys.cmd)
  @test asked == [0, 1, 2] && v.eye == Vec((0, -80, 40))
end

# A world with life: a red box that goes east 10 m each second. It moves while the world plays, and stops while it's paused.
let red = Shape(block((-3, -3, 0), (3, 3, 6))), at = Place[], asked = Float64[]
  life(t) = (push!(asked, t); empty!(at); push!(at, place((10t, 0, 0))); [Part(red, Coat(colour=(0.9, 0.03, 0.03)), at, Vec[])])
  v = WorldView(World([Part(field, Coat(colour=(0.3, 0.45, 0.2), rough=0.9))], life=life), fill=true)
  w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(480px, 320px))
  frame(w)
  @test has_life(v) && v.playing && asked == [0.0]
  sleep(0.05)
  frame(w)
  @test 0.04 < v.clock <= 0.1 && asked[end] == v.clock
  # Paused, the clock stands still, and the box is where it says
  play!(v, false)
  v.clock = 2.0
  v.eye, v.yaw, v.pitch = (20f0, -60f0, 40f0), 0.0, 35.0
  frame(w)
  sleep(0.05)
  save_png(joinpath(out, "life.png"), w)
  @test v.clock == 2.0 && asked[end] == 2.0
  p = pixels(joinpath(out, "life.png"))
  k = size(p, 2) / 480
  rgb(x) = (Int(x >> 16 & 0xff), Int(x >> 8 & 0xff), Int(x & 0xff))
  colour(q) = (s = shows(v, q); rgb(p[round(Int, s[2] * k), round(Int, s[1] * k)]))
  box, grass = colour((20, 0, 3)), colour((0, 0, 0))
  @test box[1] > 2box[2] && grass[2] > grass[1]
  # Played again, it goes on from there
  play!(v)
  frame(w)
  sleep(0.05)
  frame(w)
  @test 2.0 < v.clock < 2.2
  # A new view of the world, as a page described again makes, keeps the clock
  v2 = WorldView(v.world)
  carry!(v2, v)
  @test v2.clock == v.clock && v2.playing
end

# Water mirrors what stands over it: a red tower north of a pool shows in the pool, and the pool elsewhere is dark
let water = Part(Shape(square((-100f0, -100f0), (100f0, 0f0), 0.5f0)), Coat(colour=(0.02, 0.034, 0.028), water=true)),
    red = Part(Shape(block((-10, 5, 0), (10, 25, 40))), Coat(colour=(0.9, 0.03, 0.03)))
  v = WorldView(World([Part(field, Coat(colour=(0.3, 0.45, 0.2), rough=0.9)), water, red]), fill=true)
  w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(480px, 320px))
  frame(w)
  v.eye, v.yaw, v.pitch = (0f0, -80f0, 10f0), 0.0, 12.0
  frame(w)
  save_png(joinpath(out, "water.png"), w)
  p = pixels(joinpath(out, "water.png"))
  k = size(p, 2) / 480
  rgb(x) = (Int(x >> 16 & 0xff), Int(x >> 8 & 0xff), Int(x & 0xff))
  colour(q) = (s = shows(v, q); rgb(p[round(Int, s[2] * k), round(Int, s[1] * k)]))
  # the eye's ray to the tower's mirror image at (0, 5, -19) meets the water 52 m south of its edge
  mirrored, plain = colour((0, -52.2, 0.5)), colour((16, -52.2, 0.5))
  @test mirrored[1] > mirrored[2] + 10 && plain[1] < plain[3]
end

# Grass grows on a lawn whose coat has blades, near the eye only
let grass = joinpath(out, "grass.png")
  save_png(grass, Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), background("seagreen")), size=(16px, 16px)))
  seen(blades, z) = begin
    lawn = Coat(pattern=read(grass), size=2f0, top=true, blades=blades)
    v = WorldView(World([Part(field, lawn)]), fill=true)
    w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(320px, 200px))
    sorted!(w, v)
    v.eye, v.yaw, v.pitch = (0f0, 0f0, Float32(z)), 0.0, 30.0
    frame(w); frame(w)
    file = joinpath(out, "blades-$blades-$z.png")
    save_png(file, w)
    pixels(file)
  end
  differ(a, b) = count(i -> sum(abs(Int(a[i] >> s & 0xff) - Int(b[i] >> s & 0xff)) for s in (0, 8, 16)) > 24, eachindex(a)) / length(a)
  @test differ(seen(true, 1.6), seen(false, 1.6)) > 0.05
  @test differ(seen(true, 60), seen(false, 60)) == 0
end

# A coat with sway leans each copy of its part in the wind, more as time goes on, and one without it stands still
let seen(sway, clock) = begin
    pole = Part(Shape(block((-0.5, -0.5, 0), (0.5, 0.5, 20))), Coat(colour=(0.9, 0.03, 0.03), sway=sway), [place((0, 0, 0)), place((6, 0, 0))], Vec[])
    v = WorldView(World([Part(field, Coat(colour=(0.3, 0.45, 0.2), rough=0.9)), pole]), fill=true)
    w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(240px, 240px))
    frame(w)
    v.eye, v.yaw, v.pitch, v.clock = (3f0, -40f0, 10f0), 0.0, 5.0, clock
    frame(w)
    file = joinpath(out, "sway-$sway-$clock.png")
    save_png(file, w)
    pixels(file)
  end
  @test seen(0.2, 0.0) != seen(0.2, 1.3)
  @test seen(0, 0.0) == seen(0, 1.3)
end

# A world with no life never asks for another frame
let v = WorldView(world, fill=true)
  frame(Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(200px, 100px)))
  @test !has_life(v) && v.clock == 0
end

# A glTF file's materials are parts, and its camera is where you start
let g = GLTF.Model([(0f0, 0f0, 0f0), (10f0, 0f0, 0f0), (0f0, 10f0, 0f0), (0f0, 0f0, 0f0), (0f0, -10f0, 0f0), (10f0, 0f0, 0f0)],
                   Vec[], NTuple{2,Float32}[], Vec[], Int32[1, 2], [GLTF.PLAIN, GLTF.PLAIN], Vector{UInt8}[])
  g.eye, g.gaze, g.fov = (0f0, -40f0, 5f0), (0f0, 1f0, 0f0), 0.6f0
  w = World(g)
  @test length(w.parts) == 2 && all(p -> length(p.shape.points) == 3, w.parts)
  v = WorldView(w, fill=true)
  frame(Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(300px, 200px)))
  @test v.eye == (0f0, -40f0, 5f0) && v.yaw ≈ 0 && v.pitch ≈ 0 && v.fov ≈ rad2deg(0.6)
end

# A file that's missing gives a sentence to show in place of the world
let v = WorldView(joinpath(out, "missing.glb"))
  frame(Window(Box(width(300px), v), size=(340px, 440px)))
  @test v.world isa String
end

# A world in two tiles. A tile's detail shows as soon as it's made. What stops you in it is sorted once all the
# detail that's wanted shows, but at once for the tile that you're over, so you can stand on it sooner
let go = Base.Event(),
    ground(x0, x1) = Part(Shape(square((x0, -100f0), (x1, 100f0), 0f0)), Coat(colour=(0.3, 0.45, 0.2), rough=0.9)),
    shed = Part(Shape(block((-30, -5, 0), (-20, 5, 4))), Coat(colour=(0.8, 0.2, 0.2), rough=0.6)),
    here = Tile((-100, -100, 0, 100), [ground(-100f0, 0f0)], () -> Detail(parts=[ground(-100f0, 0f0), shed]); reach=150),
    there = Tile((0, -100, 100, 100), [ground(0f0, 100f0)], () -> (wait(go); Detail(parts=[ground(0f0, 100f0)])); reach=150),
    tiled = World(Part[]; tiles=[here, there], camera=Camera(Vec((-50f0, 0f0, 1.7f0)), Vec((1f0, 0f0, 0f0)), 0.6f0)),
    v = WorldView(tiled, fill=true), w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), v), size=(320px, 200px))
  @test here.heights == (0f0, 0f0)
  @test Tile((0, 0, 1, 1), [shed], () -> Detail()).heights == (0f0, 4f0)
  until(f) = for _ in 1:500; frame(w); f() && return true; sleep(0.01) end
  @test until(() -> haskey(v.made, 1) && istaskdone(v.made[1]) && haskey(v.walls, 1) && istaskdone(v.walls[1]))
  # the tile that you're over has its detail and what stops you in it, while the other is still being made
  @test !istaskdone(v.made[2]) && !haskey(v.walls, 2)
  @test !waiting(v)
  @test floor_under(solid(v), (-25f0, 0f0, 10f0)) ≈ 4f0
  notify(go)
  @test until(() -> istaskdone(v.made[2]) && haskey(v.walls, 2) && istaskdone(v.walls[2]))
  # a new world lets go of the detail of the last one
  show!(v, World(Part[]; tiles=[Tile((-100, -100, 0, 100), [ground(-100f0, 0f0)], () -> Detail(parts=[ground(-100f0, 0f0)]); reach=150)]))
  frame(w)
  @test !haskey(v.made, 2) && !haskey(v.walls, 2)
end
