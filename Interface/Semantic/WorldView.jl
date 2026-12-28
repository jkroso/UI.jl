@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl" Keys KeyPress MouseMove Typed onkey onmouse onscroll ontype flt
@use "github.com/jkroso/MiniFB.jl/skia" gpus srgb text measure_text rounded_rectangle
@use Skia
@use GLFW
@use "github.com/jkroso/Font.jl" ["units" px pt]
@use "../Geometric"...
@use "../Specific"...
@use "../abstract" SemanticUI describe focus theme handled sized carry! window_of onblur
@use "../draw" draw cursor rect redraw_in! MouseScroll Pinch onpinch
@use "./STLViewer" show! load! density smooth
@use "./World" World Shape Part Coat Camera Place Vec Tile Detail place bounds triangles moved
@use "./Solid" Solid Solids floor_under roof_over out_of clearance
@use "../fonts" skia_font
@use "./WorldGL" Drawer render! readback depth free! dot3 cross3 unit3 look perspective

# A 3D world that the graphics card draws, as a game does: a town to walk
# round, say, with the sun on it and the sky round it.
#
#     WorldView("district.glb")
#     WorldView(world)          # a World that code makes, from World.jl
#
# Click it to look round, as in a game: the pointer hides, and each move of
# the mouse turns your head. Esc gives the pointer back, and so does another
# window or another part of the page that takes the keyboard. While the mouse
# turns your head, scrolling flies you forwards or back.
#
# Once a click has given it the keyboard, W, A, S and D, or the arrow keys,
# move you forwards, left, back and right, and ⇧ makes you go faster. V changes
# between walking and flying. You start flying.
#
# - As you walk, your eyes are 1.62 m over your feet. You fall onto what's
#   under you, you walk up steps 0.6 m high or less, and walls stop you. Space
#   jumps.
# - As you fly, W and S take you the way you look, up or down as well. E or
#   space take you straight up and Q down, and you go faster the higher you are. The ground, roofs and walls stop you, and you slide along
#   them.
#
# Hold ⌥ and drag to turn round the part of the world that you pressed. Hold ⌘
# and scroll, or pinch, to go towards the part under the mouse, or away from
# it. Hold ⇧ and drag, or drag with the middle button, to move across the view.
# Click it twice to go back to where you started. Each of these flies you.
#
# A world can have places that keys take you to (see `Spot` in World.jl), as 2
# takes you to a street of a town. The same key again takes you to the next
# place of that kind. You walk or fly there, as the place says.
#
# What stops you is the world's triangles and its fences (see World.jl), which
# another thread sorts by where they are (see Solid.jl) each time the world
# changes. Until that's done, you fly through everything, and as you walk you
# stand still.
#
# A big world can come in tiles (see `Tile` in World.jl). Each tile near where
# you are, or near the point you look at, has its detail made on another
# thread, nearest first, and drawn once it's ready. Until then, and once you're
# far away again, the tile's plain parts stand in for it. Only the tiles in
# view are drawn.
#
# A world with parts that move, like boats on a canal (see `life` in World.jl),
# plays as soon as it shows: its clock goes on while the view is on the screen.
# `play!(view, false)` stops the clock, so nothing moves, and `play!(view)`
# starts it again.
#
# Code that makes the world again, as a number that it's made from changes,
# gives the new one with `show!(view, world)`. You stay where you were. A shape
# that the new world has too isn't sent to the graphics card again.
#
# A file with a camera starts where the camera is. Without one, the view
# starts from the south west, a little above, with all of the world in sight.
#
# How it's drawn: a window that's on the screen draws with OpenGL, and the
# view draws its world with the same OpenGL context, into a framebuffer of its
# own (see WorldGL.jl). Skia copies that into the window's picture on the
# graphics card, so no pixels come back to the CPU. A window that isn't on the
# screen, like a test's, draws with the CPU. Then the view draws its world with
# an OpenGL context of its own, and reads the pixels back.

const CGL = "/System/Library/Frameworks/OpenGL.framework/OpenGL"
current_context() = Sys.isapple() ? ccall((:CGLGetCurrentContext, CGL), Ptr{Cvoid}, ()) : C_NULL
use_context(c) = Sys.isapple() ? ccall((:CGLSetCurrentContext, CGL), Int32, (Ptr{Cvoid},), c) : Int32(0)

"Run `f` with the OpenGL context `c` as the current one, then make the one before current again"
within(f, c) = begin
  was = current_context()
  was == c || use_context(c)
  x = f()
  was == c || use_context(was)
  x
end

const OWN = Ref{Ptr{Cvoid}}(C_NULL)

"An OpenGL context of the views' own, for a window that draws with the CPU, or C_NULL when macOS can't make one"
own_context() = begin
  Sys.isapple() || return C_NULL
  OWN[] == C_NULL || return OWN[]
  attrs = Int32[99, 0x4100, 73, 96, 0]   # OpenGL 4.1, on the graphics card, which can be one that shows no screen
  pix, n = Ref{Ptr{Cvoid}}(C_NULL), Ref{Int32}(0)
  ccall((:CGLChoosePixelFormat, CGL), Int32, (Ptr{Int32}, Ref{Ptr{Cvoid}}, Ref{Int32}), attrs, pix, n) == 0 && pix[] != C_NULL || return C_NULL
  ctx = Ref{Ptr{Cvoid}}(C_NULL)
  ccall((:CGLCreateContext, CGL), Int32, (Ptr{Cvoid}, Ptr{Cvoid}, Ref{Ptr{Cvoid}}), pix[], C_NULL, ctx)
  ccall((:CGLReleasePixelFormat, CGL), Cvoid, (Ptr{Cvoid},), pix[])
  OWN[] = ctx[]
end

@def mutable struct WorldView <: SemanticUI
  world::Any = ""                 # the World it shows, or a sentence that says why there isn't one
  path::String = ""               # the file it reads its world from, or "" for one that code gives
  height::px = 400px              # of the view. It's as wide as it's given room for.
  fill::Bool = false              # it takes all the room that it's given and has no frame, for when it's all that a window shows
  # Where you are, and the way you look
  eye::Vec = (0f0, 0f0, 0f0)
  yaw::Float64 = 0.0              # degrees from north (the way y points) round to the east (the way x points)
  pitch::Float64 = 30.0           # degrees below the horizon
  fov::Float64 = 45.0             # degrees that the view shows from its bottom to its top
  home::Any = nothing             # where you started, which two clicks go back to
  # What it remembers between frames
  box::Any = nothing              # the lowest and highest corners of the world
  read::Float64 = -1.0            # when the file had last changed, the last time it was read
  grab::Any = nothing             # where the mouse was on the last move of a drag
  pivot::Vec = (0f0, 0f0, 0f0)    # the point that a drag turns round
  clicked::Float64 = 0.0          # when it was last clicked, to tell a double click
  moving::Bool = false            # a key that moves you is down, or you're falling
  stepped::Float64 = 0.0          # when you were last moved
  walking::Bool = false           # you walk on what's under you, rather than fly
  feet::Float32 = 0f0             # how high your feet are, as you walk
  rise::Float32 = 0f0             # how fast you go up, in m/s, or down when it's less than 0
  standing::Bool = false          # your feet are on something
  pull::Float32 = 9.81f0          # how much faster you fall each second, in m/s
  locked::Any = nothing           # while the mouse turns your head: where the hidden pointer is kept, and its window
  solid::Any = nothing            # the world that's sorted last, and what you can't go through in it
  sorting::Any = nothing          # the world that's being sorted, and the task that sorts it
  made::Dict{Int,Task} = Dict{Int,Task}()    # for each tile with its detail, the task that makes it
  walls::Dict{Int,Task} = Dict{Int,Task}()   # and the task that sorts what stops you in that detail
  made_for::Any = nothing         # the world whose tiles those are
  playing::Bool = true            # the parts of the world that move, move
  went::Dict{Char,Int} = Dict{Char,Int}()   # how many times each key of a place has taken you there
  clock::Float64 = 0.0            # how many seconds the world has played
  ticked::Float64 = 0.0           # when the clock last went on, or 0 before the first frame
  note::String = ""               # a line that shows over the world for a few seconds
  noted::Float64 = 0.0            # when it started to show
  drawers::IdDict{Any,Drawer} = IdDict{Any,Drawer}()   # what it draws with in each OpenGL context: a window's, or :own
  kept::Bool = false              # it lets go of its drawers when it goes
  last::Any = nothing             # the context, drawer, area and matrix of the last picture
end

"`WorldView(\"town.glb\")` shows the world in that file. A path that isn't absolute starts from the folder that Julia is in now."
WorldView(path::AbstractString; kwargs...) = WorldView(; path=abspath(path), kwargs...)
WorldView(world::World; kwargs...) = show!(WorldView(; kwargs...), world)

"Show `world` in place of the one that `v` shows. You stay where you are."
show!(v::WorldView, world::World) = (v.world = world; v.box = bounds(world); v.path = ""; v)

"True when the world of `v` has parts that move"
has_life(v::WorldView) = v.world isa World && (v.world.life !== nothing || !isempty(v.world.tiles))

"Start the clock of the world of `v`, so its parts move, or stop it with `on` false"
play!(v::WorldView, on::Bool=true) = (v.playing = on; redraw_in!(v, 0); v)

"""
The parts of `world` that move, where they are now. While the world plays,
each frame moves its clock on as far as the time since the last frame, and asks
for the next frame. A frame that comes after a long wait moves the clock a
tenth of a second, so nothing jumps.
"""
moving!(v::WorldView, world::World) = begin
  lives = [d.life for d in details(v) if d.life !== nothing]
  world.life === nothing && isempty(lives) && return ()
  now = time()
  if v.playing
    v.ticked > 0 && (v.clock += clamp(now - v.ticked, 0.0, 0.1))
    redraw_in!(v, 1 / 60)
  end
  v.ticked = now
  out = world.life === nothing ? Part[] : collect(Part, world.life(v.clock))
  for l in lives; append!(out, l(v.clock)) end
  out
end

"Read the file, if it hasn't been read or has changed since"
load!(v::WorldView) = begin
  isempty(v.path) && return v.world
  changed = mtime(v.path)
  changed == v.read && return v.world
  v.read = changed
  v.world = changed == 0 ? "There's no file at $(v.path)" : try World(v.path) catch err; "This file can't be read: $(sprint(showerror, err))" end
  v.world isa World && (v.box = bounds(v.world))
  v.world
end

# --- where you are ---------------------------------------------------------------

"The way that you look"
gaze(v::WorldView) = Vec((sind(v.yaw) * cosd(v.pitch), cosd(v.yaw) * cosd(v.pitch), -sind(v.pitch)))
"The way to your right, which is level"
right(v::WorldView) = Vec((cosd(v.yaw), -sind(v.yaw), 0))
"The way that's up in the view"
up(v::WorldView) = cross3(right(v), gaze(v))

"Look the way `g`"
face!(v::WorldView, g) = (v.yaw = Float64(mod(atand(g[1], g[2]), 360)); v.pitch = -Float64(asind(clamp(g[3], -1, 1))); v)

"Start where the world's camera is, or where all of the world is in sight"
first_view!(v::WorldView, world::World) = begin
  c = world.camera
  if c === nothing
    lo, hi = v.box
    middle, reach = (lo .+ hi) ./ 2, sqrt(sum(abs2, hi .- lo)) / 2
    v.yaw, v.pitch = 45.0, 30.0
    v.eye = Vec(middle .- gaze(v) .* (reach / sind(v.fov / 2)))
  else
    v.eye = c.eye
    face!(v, c.gaze)
    c.fov > 0 && (v.fov = Float64(rad2deg(c.fov)))
  end
  v.home = (v.eye, v.yaw, v.pitch, v.fov)
  v
end

"Go back to where you started, flying"
reset!(v::WorldView) = ((v.eye, v.yaw, v.pitch, v.fov) = v.home; v.walking = false; v)

# --- what stops you ------------------------------------------------------------

"""
What you can't go through in the world that `v` shows, or nothing until it's
ready. Another thread sorts each new world, and meanwhile the last one sorted
stops you.
"""
solid(v::WorldView) = begin
  world = v.world
  world isa World || return nothing
  if v.sorting === nothing || v.sorting[1] !== world
    v.sorting = (world, errormonitor(Threads.@spawn Solid(world)))
  end
  task = v.sorting[2]
  if istaskdone(task) && !istaskfailed(task) && (v.solid === nothing || v.solid[1] !== world)
    v.solid = (world, fetch(task))
  end
  v.solid === nothing && return nothing
  isempty(v.walls) && return v.solid[2]
  Solids([v.solid[2]; [fetch(t) for t in values(v.walls) if ready(t)]])
end

# --- tiles ---------------------------------------------------------------------

ready(t::Task) = istaskdone(t) && !istaskfailed(t)

"""
The point of the ground that you look at, or nothing when it's too far off to
matter: looking down, where your gaze meets the ground, if that's within three
times `reach`; looking level from low down, half of `reach` ahead.
"""
looked_at(v::WorldView, reach) = begin
  g, ground = gaze(v), v.box[1][3]
  up = v.eye[3] - ground
  if g[3] < -0.03f0
    t = up / -g[3]
    t > 2.9f0 * reach ? nothing : v.eye .+ g .* t
  else
    up > 0.9f0 * reach ? nothing : v.eye .+ unit3((g[1], g[2], 0f0)) .* (0.5f0 * reach)
  end
end

"How far the point `p` is from the box of tile `t`, seen from above"
apart(t::Tile, p) = hypot(max(t.box[1] - p[1], 0f0, p[1] - t.box[3]), max(t.box[2] - p[2], 0f0, p[2] - t.box[4]))

"""
Make the detail of each tile that wants it, six at a time and nearest first,
and let go of the detail of tiles that you've gone far from. A tile wants its
detail while you look at a point within its reach, or you're within 0.6 of its
reach, less as you go up. It lets it go only once you're half as far again.
The detail shows as soon as it's made. What stops you in it is sorted once all
the detail that's wanted shows, or at once for the tile that you're over.
"""
tiles!(v::WorldView, world::World) = begin
  isempty(world.tiles) && return
  if v.made_for !== world
    empty!(v.made)
    empty!(v.walls)
    v.made_for = world
  end
  ground = v.box[1][3]
  up = max(0f0, v.eye[3] - ground - 40f0)
  wants = Tuple{Float32,Int}[]
  focus = Dict{Float32,Any}()   # the point looked at for each reach, as most tiles share one
  for (k, t) in enumerate(world.tiles)
    f = get!(() -> looked_at(v, t.reach), focus, t.reach)
    df = f === nothing ? Inf32 : apart(t, f)
    dc = hypot(apart(t, v.eye), up)
    if haskey(v.made, k)
      df > 1.5f0 * t.reach && dc > 1.1f0 * t.reach && (delete!(v.made, k); delete!(v.walls, k))
    elseif df < t.reach || dc < 0.58f0 * t.reach
      push!(wants, (min(df, dc), k))
    end
  end
  busy = count(t -> !istaskdone(t), values(v.made))
  for (_, k) in sort!(wants)
    busy >= 6 && break
    t = world.tiles[k]
    v.made[k] = errormonitor(Threads.@spawn t.near()::Detail)
    busy += 1
  end
  for (k, made) in v.made
    haskey(v.walls, k) && continue
    (busy == 0 || over(v.eye, world.tiles[k])) || continue
    v.walls[k] = errormonitor(Threads.@spawn (d = fetch(made); Solid(d.parts, d.fences)))
  end
  # Look again soon while detail is being made, or what stops you in it sorted
  (busy > 0 || any(!istaskdone, values(v.walls))) && redraw_in!(v, 0.05)
end

"Is the point `p` over the tile `t`?"
over(p, t::Tile) = t.box[1] <= p[1] <= t.box[3] && t.box[2] <= p[2] <= t.box[4]

"The detail of the tiles that have it ready"
details(v::WorldView) = (fetch(t) for t in values(v.made) if ready(t))

"""
The parts to draw: the world's own, and each tile's in view, in detail where
it's ready. A tile is in view when its box, made 40 m bigger for the shadows it
casts, is inside the view `seen`.
"""
shown(v::WorldView, world::World, seen) = begin
  isempty(world.tiles) && return world.parts
  out = copy(world.parts)
  for (k, t) in enumerate(world.tiles)
    task = get(v.made, k, nothing)
    z0, z1 = t.heights
    in_view(seen, t.box, z0 - 1f0, z1 + 25f0) || continue
    append!(out, task !== nothing && ready(task) ? fetch(task).parts : t.far)
  end
  out
end

"Is any of the box from (x0, y0, z0) to (x1, y1, z1), and 40 m round it, in the view `seen`?"
in_view(seen, (x0, y0, x1, y1), z0, z1) = begin
  m = 40f0
  cs = [seen * Float32[x, y, z, 1] for x in (x0 - m, x1 + m), y in (y0 - m, y1 + m), z in (z0, z1)]
  for (i, sg) in ((1, 1), (1, -1), (2, 1), (2, -1), (3, 1))
    all(c -> sg * c[i] > c[4], cs) && return false
  end
  true
end

const BALL = 0.4f0   # metres from your eyes to the nearest that a wall comes, as you fly
const ROAM = 10f0    # how far from the middle of the world you can go, in times the world's size across

"""
`p`, or the point nearest it that's no further from the middle of the world
than `ROAM` times the world's size. Each scroll out takes you some times as far,
so with no end a flick of the trackpad took you millions of km away. There the
way you look was lost in the size of where you are, and the view couldn't draw.
"""
in_reach(v::WorldView, p) = begin
  v.box === nothing && return Vec(p)
  lo, hi = v.box
  middle = (lo .+ hi) ./ 2
  most = ROAM * max(sqrt(dot3(hi .- lo, hi .- lo)), 1f0)
  o = Vec(p) .- middle
  d = sqrt(dot3(o, o))
  d <= most ? Vec(p) : Vec(middle .+ o .* (most / d))
end

"""
Fly in a line to `to`, or as near as the ground and walls let you, sliding
along them. You go in steps of a fifth of a metre, so you don't pass through
something thin. You can't go further from the world than `in_reach` lets you.
"""
go!(v::WorldView, to) = begin
  to = in_reach(v, to)
  s = solid(v)
  s === nothing && return (v.eye = Vec(to); v)
  d = Vec(to) .- v.eye
  n = clamp(ceil(Int, sqrt(dot3(d, d)) / (BALL / 2)), 1, 4000)
  c = v.eye
  for _ in 1:n
    c = out_of(s, c .+ d ./ n, BALL)
  end
  v.eye = c
  v
end

"How high your eyes are over what's under them, or over the bottom of the world"
over_ground(v::WorldView) = begin
  s = solid(v)
  g = s === nothing ? -Inf32 : floor_under(s, v.eye)
  v.eye[3] - max(g, v.box[1][3])
end

# --- walking and flying ------------------------------------------------------------

const SPEED = 0.8                    # of your height over the ground each second, as you fly
const EYE = 1.62f0                   # metres from your feet to your eyes, as you walk
const STEP = 0.6f0                   # the highest step that you walk up
const BODY = (0.9f0, 1.2f0, 1.5f0)   # how high over your feet the middles of the balls that walls stop are
const GIRTH = 0.3f0                  # their radius: you're 1.8 m tall and 0.6 m across
const WALK, RUN = 1.6, 5.5           # how fast you walk, and with ⇧ held, in m/s
const JUMP = 3.6f0                   # how fast a jump starts you up, in m/s
const GRAVITY = 9.81f0

"""
Fly `ahead` the way you look, up or down as well, `across` to the side, and up
by `rise`: each -1, 0 or 1, for `dt` seconds
"""
fly!(v::WorldView, ahead, across, rise, fast, dt) = begin
  speed = max(5.0, SPEED * over_ground(v)) * (fast ? 4 : 1)
  go!(v, v.eye .+ (gaze(v) .* ahead .+ right(v) .* across .+ (0f0, 0f0, 1f0) .* rise) .* Float32(speed * dt))
end

"""
Walk `ahead` and `across`, each -1, 0 or 1, for `dt` seconds, and fall or
climb onto what's under you
"""
walk!(v::WorldView, ahead, across, fast, dt) = begin
  s = solid(v)
  (s === nothing || waiting(v)) && return v
  x, y = v.eye[1], v.eye[2]
  way = Vec((sind(v.yaw), cosd(v.yaw), 0)) .* ahead .+ right(v) .* across
  len = hypot(way[1], way[2])
  if len > 0
    d = way ./ max(len, 1f0) .* Float32((fast ? RUN : WALK) * dt)
    n = ceil(Int, hypot(d[1], d[2]) / (GIRTH / 2))
    for _ in 1:n
      x, y = x + d[1] / n, y + d[2] / n
      for _ in 1:2, h in BODY
        c = out_of(s, (x, y, v.feet + h), GIRTH; level=true)
        x, y = c[1], c[2]
      end
    end
  end
  ground = floor_under(s, (x, y, v.feet + STEP))
  ground = isfinite(ground) ? ground : v.box[1][3]
  # Up a step, or down one, without a fall
  v.standing && v.feet - ground < STEP && (v.feet = ground)
  v.rise -= v.pull * Float32(dt)
  v.feet += v.rise * Float32(dt)
  if v.feet <= ground
    v.feet, v.rise, v.standing, v.pull = ground, 0f0, true, GRAVITY
  elseif v.feet - ground > STEP
    v.standing = false
  end
  # A roof over you stops a jump
  if v.rise > 0
    top = v.feet + BODY[end] + GIRTH
    roof = roof_over(s, (x, y, v.feet + BODY[end]))
    top > roof && (v.feet -= top - roof; v.rise = 0f0)
  end
  v.eye = Vec((x, y, v.feet + EYE))
  v
end

"True while the tile that you're over is having its detail made or sorted, so you don't fall through what it's yet to have"
waiting(v::WorldView) = begin
  world = v.world
  world isa World || return false
  any(enumerate(world.tiles)) do (k, t)
    over(v.eye, t) || return false
    task = get(v.walls, k, nothing)
    task === nothing || !ready(task)
  end
end

"Walk on what's under you, which you fall onto. From high up, the fall takes a second."
land!(v::WorldView) = begin
  v.walking, v.feet, v.rise, v.standing = true, v.eye[3] - EYE, 0f0, false
  s = solid(v)
  ground = s === nothing ? -Inf32 : floor_under(s, (v.eye[1], v.eye[2], v.feet + STEP))
  v.pull = isfinite(ground) ? max(GRAVITY, 2 * (v.feet - ground)) : GRAVITY
  note!(v, "Walking. Press V to fly.")
  start!(v)
end

"Fly, from where you are"
take_off!(v::WorldView) = (v.walking || return v; v.walking = false; v.rise = 0f0; note!(v, "Flying. Press V to walk."); v)

"Start to move you each frame, until no key that moves you is down and you're not falling"
start!(v::WorldView) = (v.moving || (v.stepped = time()); v.moving = true; redraw_in!(v, 0); handled)

"""
Move you by how long it's been since the last frame, as the keys that move you
say, and as you fall
"""
step!(v::WorldView) = begin
  v.moving || return
  w = window_of(v)
  w === nothing && return (v.moving = false)
  # A key held with ⌘, ⌥ or ⌃ is a shortcut, not a move
  free = held(w) in (Keys(0), Keys.shft)
  down(ks...) = free && any(k -> k in w.keys, ks)
  ahead = down(Keys.w, Keys.up) - down(Keys.s, Keys.down)
  across = down(Keys.d, Keys.right) - down(Keys.a, Keys.left)
  now = time()
  dt = clamp(now - v.stepped, 0, 0.1)
  v.stepped = now
  fast = Keys.shft in w.keys
  if v.walking
    walk!(v, ahead, across, fast, dt)
    v.moving = ahead != 0 || across != 0 || !v.standing || solid(v) === nothing
  else
    rise = down(Keys.e, Keys.space) - down(Keys.q)
    fly!(v, ahead, across, rise, fast, dt)
    v.moving = !(ahead == across == rise == 0)
  end
  v.moving && redraw_in!(v, 0)
end

"Show `line` over the world for a few seconds"
note!(v::WorldView, line) = (v.note = line; v.noted = time(); redraw_in!(v, 0); v)

"""
How to draw the world `w` × `h` pixels: the matrix from the world to the view,
and the part of the world that the sun's map of shadows covers
"""
camera(v::WorldView, w, h) = begin
  lo, hi = v.box
  g = gaze(v)
  corners = ((x, y, z) for x in (lo[1], hi[1]), y in (lo[2], hi[2]), z in (lo[3], hi[3]))
  far = maximum(c -> sqrt(dot3(c .- v.eye, c .- v.eye)), corners) * 1.02f0 + 1f0
  # Nothing nearer than `near` is drawn. The further out it is, the less far things flicker, as the depth's numbers
  # have room for them: a fifth of your height over what's under you, and less than half as far as the nearest
  # surface to you, so a step or a wall by you isn't cut open
  near = clamp(0.2f0 * over_ground(v), 0.04f0, max(0.04f0, far * 2f-3))
  s = solid(v)
  s === nothing || (near = max(0.04f0, min(near, 0.45f0 * clearance(s, v.eye, 2 * near))))
  seen = perspective(deg2rad(v.fov), w / h, near, far) * look(v.eye, v.eye .+ g)
  # The sun's map covers the ground round the point you look at, as far across as you see there
  t = g[3] < -0.02f0 ? min((lo[3] - v.eye[3]) / g[3], far / 2) : min(far / 2, 300f0)
  focus = Vec(v.eye .+ g .* t)
  reach = Float32(min(t * tand(v.fov / 2) * max(w / h, 1) * 1.6 + 5, sqrt(sum(abs2, hi .- lo)) * 0.6 + 5))
  seen, focus, reach
end

# --- drawing -------------------------------------------------------------------

const GONE = Tuple{Any,Drawer}[]   # the drawers of views that have gone, to let go of in their own context
const GOING = Threads.SpinLock()

gone!(v::WorldView) = (lock(GOING); for (k, d) in v.drawers; push!(GONE, (k, d)) end; unlock(GOING))

"Is `key` a window's way of drawing that's still open, or the views' own context?"
alive(key) = key === :own || any(g -> g === key, values(gpus))

"Let go of the drawers of views that have gone, that drew in the context of `key`, which is the current one"
sweep!(key) = begin
  lock(GOING)
  mine = [d for (k, d) in GONE if k === key]
  # A window that has closed took its context's drawers with it
  filter!(((k, _),) -> k !== key && alive(k), GONE)
  unlock(GOING)
  foreach(free!, mine)
end

"What `v` draws with in the context of `key`, which is the current one"
drawer!(v::WorldView, key) = begin
  filter!(((k, _),) -> alive(k), v.drawers)
  v.kept || (finalizer(gone!, v); v.kept = true)
  get!(Drawer, v.drawers, key)
end

"How the window of the canvas `ctx` draws on the graphics card with OpenGL, or nothing when it draws with the CPU or Metal"
gpu_of(ctx) = begin
  surface = Skia.sk_canvas_get_surface(ctx)
  surface == C_NULL && return nothing
  for g in values(gpus); g.backend === :gl && g.surface == surface && return g end
  nothing
end

"How high the surface under the eye is, or -Inf before the world's solid is sorted"
under(v::WorldView) = (s = solid(v); s === nothing ? -Inf32 : floor_under(s, v.eye))

"Draw the world in the window's own OpenGL context, and give Skia the picture as an image on the graphics card"
on_card(v::WorldView, g, world, area, w, h, moving) = begin
  ctx = current_context()
  sweep!(g)
  d = drawer!(v, g)
  seen, focus, reach = camera(v, w, h)
  render!(d, world, seen, v.eye, w, h; focus, reach, moving, parts=shown(v, world, seen), clock=v.clock, under=under(v))
  # Skia must set all of its OpenGL state again, since the world was drawn with other state
  Skia.gr_direct_context_reset(g.context)
  v.last = (ctx, d, area, seen)
  info = Ref(Skia.gr_gl_framebufferinfo_t(d.one, 0x8058, false))   # 0x8058 is GL_RGBA8
  target = Skia.gr_backendrendertarget_new_gl(Cint(w), Cint(h), Cint(0), Cint(0), info)
  surface = Skia.sk_surface_new_backend_render_target(g.context, target, Skia.GR_SURFACE_ORIGIN_BOTTOM_LEFT,
                                                       Skia.SK_COLOR_TYPE_RGBA_8888, srgb[], C_NULL)
  image = surface == C_NULL ? C_NULL : Skia.sk_surface_make_image_snapshot(surface)
  surface == C_NULL || Skia.sk_surface_unref(surface)
  Skia.gr_backendrendertarget_delete(target)
  image
end

"Draw the world in the views' own OpenGL context, and read the picture back as pixels"
read_back(v::WorldView, world, area, w, h, moving) = begin
  own = own_context()
  own == C_NULL && return C_NULL
  seen, focus, reach = camera(v, w, h)
  pixels = within(own) do
    sweep!(:own)
    d = drawer!(v, :own)
    render!(d, world, seen, v.eye, w, h; focus, reach, moving, parts=shown(v, world, seen), clock=v.clock, under=under(v))
    v.last = (own, d, area, seen)
    readback(d)
  end
  info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_BGRA_8888, Skia.SK_ALPHA_TYPE_PREMUL, w, h))
  GC.@preserve info pixels begin
    data = Skia.sk_data_new_with_copy(pointer(pixels), UInt64(4w * h))
    image = Skia.sk_image_new_raster_data(info, data, Csize_t(4w))
    Skia.sk_data_unref(data)
  end
  image
end

const BIGGEST = 8192   # pixels across the picture. The graphics card makes no bigger framebuffer.

describe(v::WorldView) = begin
  t = theme(v)
  world = load!(v)
  world isa World && v.home === nothing && first_view!(v, world)
  grow = GrowType.Grow
  # One that fills its room has no line round it and no round corners, since the window's edges are its edges
  frame = v.fill ? (height(grow=grow),) : (radius(8px), border(1px, :solid, t.line))
  Column(width(grow=grow), frame..., background(t.surface), clip=true,
    Box(width(grow=grow), v.fill ? height(grow=grow) : height(v.height), padding(16px),
      (world isa World ? () : (Text(String(world), size=sized(12pt, t), color=t.dim),))...))
end

draw(ctx, size, ui::ConcreteRect, v::WorldView) = begin
  world = v.world
  world isa World || return
  solid(v)   # sorted from the first frame, so it's ready when you move
  tiles!(v, world)
  # Each frame moves you while a key that moves you is down. A frame can draw a view without describing it again.
  step!(v)
  watch!(v)
  area = ui.children[1]
  k = density(ctx)
  w, h = min(round(Int, area.width.value * k), BIGGEST), min(round(Int, area.height.value * k), BIGGEST)
  (w > 0 && h > 0) || return
  g = gpu_of(ctx)
  moving = moving!(v, world)
  image = g === nothing ? C_NULL : on_card(v, g, world, area, w, h, moving)
  image == C_NULL && (image = read_back(v, world, area, w, h, moving))
  image == C_NULL && return
  from = Ref(Skia.sk_rect_t(0f0, 0f0, Float32(w), Float32(h)))
  to = Ref(Skia.sk_rect_t(flt(area.left), flt(area.top), flt(area.left + area.width), flt(area.top + area.height)))
  # The picture stops inside the view's border and its round corners
  inset, corner = v.fill ? (0px, 0px) : (1px, 7px)
  edge = Ref(Skia.sk_rect_t(flt(ui.left + inset), flt(ui.top + inset), flt(ui.left + ui.width - inset), flt(ui.top + ui.height - inset)))
  clip = Skia.sk_path_new()
  Skia.sk_path_add_rounded_rect(clip, edge, flt(corner), flt(corner), Skia.SK_PATH_DIRECTION_CW)
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_canvas_save(ctx)
  Skia.sk_canvas_clip_path_with_operation(ctx, clip, Skia.SK_CLIP_OP_INTERSECT, true)
  Skia.sk_canvas_draw_image_rect(ctx, image, from, to, Ref(smooth), paint, Skia.SRC_RECT_CONSTRAINT_FAST)
  draw_note(ctx, v, area)
  Skia.sk_canvas_restore(ctx)
  Skia.sk_paint_delete(paint)
  Skia.sk_path_delete(clip)
  Skia.sk_image_unref(image)
end

"The note at the top left of the view, for a few seconds after it changed"
draw_note(ctx, v::WorldView, area) = begin
  left = v.noted + 3 - time()
  (isempty(v.note) || left <= 0) && return
  redraw_in!(v, left)
  font = skia_font(theme(v).family, 13px)
  w, h = measure_text(font, v.note)
  x, y = flt(area.left) + 12, flt(area.top) + 12
  rounded_rectangle(ctx, x, y, w + 20, h + 12, 7, background="rgba(0,0,0,0.55)")
  text(ctx, (x + 10, y + 6 + h * 0.78), font, "white", v.note)
end

# A view made again, as by code that runs again, carries on where the last one was, with what it sent to the graphics card
carry!(new::WorldView, old::WorldView) = begin
  old.home === nothing && return
  new.eye, new.yaw, new.pitch, new.fov, new.home = old.eye, old.yaw, old.pitch, old.fov, old.home
  new.walking, new.feet, new.rise, new.standing, new.pull = old.walking, old.feet, old.rise, old.standing, old.pull
  new.solid, new.sorting, new.locked = old.solid, old.sorting, old.locked
  new.playing, new.clock, new.ticked = old.playing, old.clock, old.ticked
  old.locked = nothing
  for (k, d) in old.drawers; get!(new.drawers, k, d) end
  empty!(old.drawers)
  nothing
end

# --- the point under the mouse ------------------------------------------------------

"""
The point of the world that shows at `at` in the window, in the last picture.
Where there's only sky, it's where the line from the eye meets the ground, or
as far off as the middle of the world when the line goes up.
"""
target(v::WorldView, at) = begin
  v.box === nothing && return v.pivot
  lo, hi = v.box
  v.last === nothing && return Vec((lo .+ hi) ./ 2)
  ctx, d, area, seen = v.last
  x, y = (at[1] - area.left).value / area.width.value, (at[2] - area.top).value / area.height.value
  z = within(() -> depth(d, floor(Int, x * d.size[1]), floor(Int, y * d.size[2])), ctx)
  unseen = inv(seen)
  unproject(z) = (p = unseen * Float32[2x - 1, 1 - 2y, 2z - 1, 1]; Vec(Tuple(p[1:3] ./ p[4])))
  z < 1 && return unproject(z)
  way = unit3(unproject(1f0) .- v.eye)
  t = way[3] < -1f-3 ? (lo[3] - v.eye[3]) / way[3] : sqrt(sum(abs2, (lo .+ hi) ./ 2 .- v.eye))
  Vec(v.eye .+ way .* t)
end

"`a` turned by `φ` degrees round the line through the origin that goes the way `r`"
rotate(a, r, φ) = begin
  s, c = sincosd(φ)
  Vec(a .* c .+ cross3(r, a) .* s .+ r .* (dot3(r, a) * (1 - c)))
end

"""
Go round the point `p` by `yaw` degrees, and higher over it by `pitch`, still
looking at it from as far. It stays where it shows.
"""
turn!(v::WorldView, yaw, pitch, p) = begin
  pitch = clamp(v.pitch + pitch, -89.0, 89.0) - v.pitch
  o = v.eye .- p
  s, c = sincosd(yaw)
  o = Vec((o[1] * c + o[2] * s, -o[1] * s + o[2] * c, o[3]))
  v.yaw = mod(v.yaw + yaw, 360)
  v.pitch += pitch
  go!(v, p .+ rotate(o, right(v), -pitch))
end

"Turn your head where you stand"
look!(v::WorldView, yaw, pitch) = (v.yaw = mod(v.yaw + yaw, 360); v.pitch = clamp(v.pitch + pitch, -89.0, 89.0); v)

"Go `by` times nearer to the point under `at` in the window. It stays under the mouse."
zoom!(v::WorldView, by, at) = begin
  q = target(v, at)
  o = v.eye .- q
  far = sqrt(dot3(o, o))
  far > 0 || return v
  go!(v, q .+ o .* (max(far / by, 0.5f0) / far))
end

"Move across the view so the point that you pressed follows the mouse, `dx` px right and `dy` down"
pan!(v::WorldView, dx, dy) = begin
  v.last === nothing && return v
  area = v.last[3]
  far = max(dot3(v.pivot .- v.eye, gaze(v)), 1f0)
  k = far / (area.height.value / 2 / tand(v.fov / 2))
  go!(v, v.eye .- right(v) .* Float32(dx * k) .+ up(v) .* Float32(dy * k))
end

# --- the mouse and the keys ------------------------------------------------------

cursor(::WorldView) = :hand

const MODIFIERS = Keys.cmd | Keys.shft | Keys.opt | Keys.ctrl
"The modifier keys that are down in the window `w`, and no other keys or buttons"
held(w) = w.keys & MODIFIERS

const LOOK = 0.126   # degrees that you turn for each px that the mouse moves, while it turns your head

"""
Hide the pointer, and turn your head as the mouse moves. The hidden pointer is
kept at the middle of the view, so that each move says how far the mouse went.
"""
lock!(v::WorldView, w) = begin
  r = rect(v)
  (r === nothing || v.locked !== nothing) && return v
  v.locked = ((r.left + r.width / 2, r.top + r.height / 2), w)
  isempty(w.glfw) || GLFW.SetInputMode(w.glfw[1], GLFW.CURSOR, GLFW.CURSOR_DISABLED)
  keep!(v)
  note!(v, "The mouse turns your head. Press Esc to get the pointer back.")
end

"Put the hidden pointer back where it's kept"
keep!(v::WorldView) = begin
  v.locked === nothing && return v
  (x, y), w = v.locked
  isempty(w.glfw) || GLFW.SetCursorPos(w.glfw[1], Float64(flt(x)), Float64(flt(y)))
  v
end

"Show the pointer again, where it was kept, and stop turning your head as the mouse moves"
unlock!(v::WorldView) = begin
  v.locked === nothing && return v
  w = v.locked[2]
  v.locked = nothing
  isempty(w.glfw) || GLFW.SetInputMode(w.glfw[1], GLFW.CURSOR, GLFW.CURSOR_NORMAL)
  v
end

"While the mouse turns your head, let go of it once the window isn't the front one"
watch!(v::WorldView) = begin
  v.locked === nothing && return
  w = v.locked[2]
  if !isempty(w.glfw) && GLFW.GetWindowAttrib(w.glfw[1], GLFW.FOCUSED) == 0
    unlock!(v)
    v.moving = false
  else
    redraw_in!(v, 0.25)
  end
end

# A view that loses the keyboard gives the pointer back, and stops moving you
onblur(v::WorldView, from) = (from === v && (unlock!(v); v.moving = false); nothing)

# A click hides the pointer, and then the mouse turns your head. With ⌥ or ⇧ held, it starts a drag that turns you
# round the point that you pressed, or moves you across the view. Two clicks go back to where you started.
onkey(v::WorldView, e::KeyPress{Keys.mouse_left}) = begin
  focus(v)
  now = time()
  twice = now - v.clicked < 0.4
  v.clicked = now
  v.home === nothing && return handled
  twice && (reset!(v); return handled)
  if held(e.window) in (Keys.opt, Keys.shft)
    v.grab = e.window.mouse
    v.pivot = target(v, e.window.mouse)
  else
    lock!(v, e.window)
  end
  handled
end

onkey(v::WorldView, e::KeyPress{Keys.mouse_middle}) = (focus(v); v.grab = e.window.mouse; v.pivot = target(v, e.window.mouse); v.clicked = 0.0; handled)

onkey(v::WorldView, e::KeyPress{Keys.escape}) = v.locked === nothing ? nothing : (unlock!(v); handled)

# While the mouse turns your head, each move turns it. Otherwise a drag with ⌥ held turns you round the point you
# pressed, a quarter of a degree for each px, and with ⇧ held, or with the middle button, it moves you across the view.
onmouse(v::WorldView, e::MouseMove) = begin
  if v.locked !== nothing
    (x, y), _ = v.locked
    dx, dy = flt(e.position[1] - x), flt(e.position[2] - y)
    keep!(v)
    (dx == 0 && dy == 0) || look!(v, dx * LOOK, dy * LOOK)
    return handled
  end
  left, middle = Keys.mouse_left in e.window.keys, Keys.mouse_middle in e.window.keys
  ((left || middle) && v.grab !== nothing && v.home !== nothing) || (v.grab = nothing; return)
  dx, dy = (e.position[1] - v.grab[1]).value, (e.position[2] - v.grab[2]).value
  v.grab = e.position
  (dx == 0 && dy == 0) && return handled
  v.clicked = 0.0
  take_off!(v)
  middle || held(e.window) == Keys.shft ? pan!(v, dx, dy) : turn!(v, dx / 4, dy / 4, v.pivot)
  handled
end

# While the mouse turns your head, scrolling flies you forwards or back. Otherwise scrolling with ⌘ held goes
# nearer or further, and without ⌘ it scrolls the page that the view is on. A view that fills its room is on no
# page, so there a scroll with no key held goes nearer or further too.
onscroll(v::WorldView, e::MouseScroll) = begin
  v.home === nothing && return
  keys = held(e.window)
  if v.locked !== nothing && keys == Keys(0)
    take_off!(v)
    go!(v, v.eye .+ gaze(v) .* Float32(e.delta[2].value / 10 * max(3, 0.2 * over_ground(v))))
    return handled
  end
  primary = Sys.isapple() ? Keys.cmd : Keys.ctrl
  (keys == primary || (v.fill && keys == Keys(0))) || return
  take_off!(v)
  zoom!(v, exp(e.delta[2].value / 10), e.window.mouse)
  handled
end

onpinch(v::WorldView, e::Pinch) = (v.home === nothing || (take_off!(v); zoom!(v, e.scale, e.window.mouse)); handled)

"Start to move, unless a key like ⌘ is down, which makes the key a shortcut"
move_key(v::WorldView, e) = (v.home === nothing || !(held(e.window) in (Keys(0), Keys.shft))) ? nothing : start!(v)

for key in (:w, :a, :s, :d, :q, :e, :up, :down, :left, :right)
  @eval onkey(v::WorldView, e::KeyPress{Keys.$key}) = move_key(v, e)
end

# Space jumps as you walk, and takes you up as you fly
onkey(v::WorldView, e::KeyPress{Keys.space}) = begin
  (v.home === nothing || held(e.window) != Keys(0)) && return
  v.walking && v.standing && (v.rise = JUMP; v.standing = false)
  start!(v)
end

# V changes between walking and flying
onkey(v::WorldView, e::KeyPress{Keys.v}) = (v.home === nothing || held(e.window) != Keys(0)) ? nothing : (v.walking ? take_off!(v) : land!(v); handled)

"""
Go to the place in the world that key `k` takes you to, if there's one: the
next of its kind each time. You walk there or fly, as the place says. Until
the detail round a place you walk to is ready, you stand where you are.
"""
go_to!(v::WorldView, k::Char) = begin
  world = v.world
  (world isa World && v.home !== nothing) || return nothing
  i = findfirst(s -> s.key == k, world.spots)
  i === nothing && return nothing
  spot = world.spots[i]
  n = v.went[k] = get(v.went, k, -1) + 1
  c, walk = spot.go(n, v.clock)
  v.eye, v.grab = c.eye, nothing
  face!(v, c.gaze)
  v.fov = c.fov > 0 ? Float64(rad2deg(c.fov)) : v.home[4]
  v.walking, v.feet, v.rise, v.standing, v.pull = walk, c.eye[3] - EYE, 0f0, false, GRAVITY
  note!(v, n == 0 ? "$(spot.name). Press $k again for the next." : spot.name)
  walk && start!(v)
  handled
end

"The letter or digit that a key types, or nothing for a key like ⇧"
key_char(K) = (s = string(K)[6:end]; length(s) == 1 ? s[1] : nothing)

# A digit or letter with no ⌘, ⌥ or ⌃ held takes you to the place that it's the key of
onkey(v::WorldView, e::KeyPress{K}) where K = begin
  c = key_char(K)
  (c === nothing || held(e.window) != Keys(0)) && return nothing
  go_to!(v, c)
end

"True when `c` is the key of one of the places in the world of `v`"
is_spot_key(v::WorldView, c) = v.world isa World && any(s -> s.key == c, v.world.spots)

# The keys that move you, and the keys of places, aren't typed into the page that the view is on
ontype(v::WorldView, e::Typed) = lowercase(e.char) in "wasdqev " || is_spot_key(v, lowercase(e.char)) ? handled : nothing

export WorldView, World, show!, play!, has_life
