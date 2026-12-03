# What a 3D world holds, for WorldView to draw: shapes, what each is made of,
# how many of each and where, and the sun and the sky round them.
#
# A world is plain data, so code can make one again whenever a number that it
# comes from changes:
#
#     box = Shape(points, triangles=order)          # corners, three numbers for each triangle
#     wood = Coat(colour=(0.5, 0.3, 0.15), rough=0.7)
#     World([Part(box, wood), Part(box, wood, at=[place((10, 0, 0)), place((20, 0, 0), turn=45)])])
#
# z is up. The units are the world's own, metres for a town. A part with no
# places is drawn once, where its shape is. A part with places is drawn once at
# each, which is how a town has 10,000 trees from one tree.
#
# `World("district.glb")` reads a glTF file: its triangles, materials and
# pictures, its sun, its sky and its camera.

@use "./GLTF" => GLTF

const Vec = NTuple{3,Float32}
const UV = NTuple{2,Float32}

"""
Where a shape goes and how it's turned and sized: the shape's x, y and z
axes as they are in the world, then where its origin goes. Twelve numbers.
"""
const Place = NTuple{12,Float32}

"""
The fronts of shops, along a strip whose picture is 24 m wide and a storey
high (as a strip whose places go from 0 to 1 every 24 m, and from 0 at its top
to 1 at its foot). Each 6 m bay has one of eight fronts, and behind its glass a
room that you look into as you go by: walls, a ceiling of lamps, a floor, a
back wall and goods on display a metre in.

`mask` holds the eight fronts in two rows of four: red where the fascia is in
the trade's colour, green for sign plates and cladding, blue for letters, and
clear for glass. Black is the frame. `rooms` holds four back walls, and `goods`
four displays on a clear ground, each a bay wide and a storey high. `frame` and
`fascia` are the trade's colours, and `storey` how high a room is in metres.
"""
Base.@kwdef struct Shopfront
  mask::Vector{UInt8}
  rooms::Vector{UInt8}
  goods::Vector{UInt8}
  frame::Vec = (0.02f0, 0.02f0, 0.02f0)
  fascia::Vec = (0.6f0, 0.2f0, 0.05f0)
  storey::Float32 = 3.55f0
end

"""
What a surface is made of. `colour` and `glow` are amounts of light from 0 to
1, not a screen's numbers. A picture is the bytes of a PNG, a JPEG or a WebP,
laid on by the shape's `places` and repeated past its edges. `surface` is a
picture of how rough the surface is, in its green, and how much a metal, in
its blue, as a glTF file has it.

A `pattern` is laid on by where each point is in the world, from above and
from the sides at once, so it needs no places: a lawn, paving, a wall's
render. One repeat of it covers `size` metres. Its alpha is how rough the
surface is there. `relief` is a picture of the pattern's bumps, laid on in the
same way: the way the surface faces in its red, green and blue (as a normal
map has it), and how deep in a crevice in its alpha. With `top` they're laid
on from above only, as for the ground. `patches` makes bigger patches of
colour, as a lawn has, lusher in some and drier in others, as much as 1.

`cutout` cuts a shape round its picture: where the picture's alpha is less, the
surface isn't there, as round the leaves on a card of them. `through` is how
much sunlight comes through from behind, as through leaves. A surface with
`through` faces the way its normals say from both of its sides.

A coat of `water` makes a level sheet of water, at the height of its shape's
first point: it mirrors the world through ripples that move with the world's
clock, and its `colour` shows where it reflects less, as when you look straight
down into it. Its `relief` is the picture of the ripples.

A coat that has `sway` leans each copy of its part in the wind, about the
copy's foot, by as much as that many radians, as a tree's crown does.

A coat with `blades` grows grass near the eye, when it's the highest surface
there: blades a few centimetres high that take their colours from its
`pattern`, and sway.

A coat with a `shopfront` draws shops' fronts and the rooms behind their glass
in place of a picture: see `Shopfront`.
"""
Base.@kwdef struct Coat
  colour::Vec = (0.8f0, 0.8f0, 0.8f0)
  rough::Float32 = 0.8f0
  metal::Float32 = 0f0
  glow::Vec = (0f0, 0f0, 0f0)
  picture::Vector{UInt8} = UInt8[]
  surface::Vector{UInt8} = UInt8[]
  pattern::Vector{UInt8} = UInt8[]
  relief::Vector{UInt8} = UInt8[]
  size::Float32 = 1f0
  top::Bool = false
  patches::Float32 = 0f0
  cutout::Float32 = 0f0
  through::Float32 = 0f0
  water::Bool = false
  blades::Bool = false
  sway::Float32 = 0f0
  shopfront::Union{Nothing,Shopfront} = nothing
end

"""
A shape made of triangles. `triangles` holds three corners for each, counted
from 1, or is empty when the points are already in threes. `normals` gives the
way the surface faces at each corner, for a curve that looks smooth. With none,
or (0, 0, 0) at a corner, each triangle looks flat. `places` are where each
corner is in the coat's picture, (0, 0) at its top left, and `tints` a colour
for each corner that the coat's colour is multiplied by.

A shape is kept on the graphics card while a world has it, so a world made
again with the same shape doesn't send it there again.
"""
mutable struct Shape
  points::Vector{Vec}
  normals::Vector{Vec}
  places::Vector{UV}
  tints::Vector{Vec}
  triangles::Vector{UInt32}
end

Shape(points::Vector{Vec}; normals=Vec[], places=UV[], tints=Vec[], triangles=UInt32[]) =
  Shape(points, normals, places, tints, triangles)

"How many triangles `s` has"
triangles(s::Shape) = (isempty(s.triangles) ? length(s.points) : length(s.triangles)) ÷ 3

"""
A shape in a coat, drawn once where it is, or once at each of `at`. `tints`
gives each of those a colour of its own, which the coat's is multiplied by.
"""
struct Part
  shape::Shape
  coat::Coat
  at::Vector{Place}
  tints::Vector{Vec}
end

Part(shape::Shape, coat::Coat=Coat(); at=Place[], tints=Vec[]) = Part(shape, coat, at, tints)

"""
`place(at; turn, scale)`: a shape moved to `at`, turned `turn` degrees round
the upright, and sized by `scale`, one number or one for each axis.
"""
place(at=(0, 0, 0); turn=0, scale=1) = begin
  sx, sy, sz = scale isa Number ? (scale, scale, scale) : scale
  s, c = sincosd(turn)
  Float32.((c * sx, s * sx, 0, -s * sy, c * sy, 0, 0, 0, sz, at[1], at[2], at[3]))
end

"Where the point `p` of a shape goes at `a`"
moved(a::Place, p) = (a[1] * p[1] + a[4] * p[2] + a[7] * p[3] + a[10],
                      a[2] * p[1] + a[5] * p[2] + a[8] * p[3] + a[11],
                      a[3] * p[1] + a[6] * p[2] + a[9] * p[3] + a[12])

"""
A camera of a world: where it is, the way it looks, and how much it sees from
the bottom of its view to the top, in radians
"""
struct Camera
  eye::Vec
  gaze::Vec
  fov::Float32
end

"""
A place in a world that a key takes you to, as 2 takes you to a street. `key`
is the key: a digit or a letter. `name` is what the line that shows there
calls it. `go(n, clock)` says where to go the time that the key is pressed
after `n` other times (so 0 the first time), when the world's clock says
`clock` seconds. It gives a Camera and whether you walk there. A camera of no
`fov` keeps the view's own. A key pressed again takes you to the next place of
the same kind: the next street, the next crane.
"""
struct Spot
  key::Char
  name::String
  go::Any
end

"What a tile has close to: its parts, the fences that you can't go through, and its life, as a World has them"
Base.@kwdef struct Detail
  parts::Vector{Part} = Part[]
  fences::Vector{Shape} = Shape[]
  life::Any = nothing
end

"""
A square of a world, from (x0, y0) to (x1, y1) seen from above, that's drawn
as its `far` parts until you come near it. Then WorldView calls `near()` on a
thread of its own, which gives the tile's `Detail`, and draws that in place of
`far` once it's ready. It lets the detail go once you're far away again.

The detail shows while the point that you look at is within `reach` of the
tile, or you are within 0.6 of `reach` (less as you go up). The far parts are
there from the start, so a tile is never empty while its detail is made.
`heights` is how low and high its far parts go, worked out when it's made, so
a new world costs the window no time.
"""
struct Tile
  box::NTuple{4,Float32}
  far::Vector{Part}
  near::Any
  reach::Float32
  heights::NTuple{2,Float32}
end

Tile(box, far::Vector{Part}, near; reach=450) = Tile(Float32.(box), far, near, Float32(reach), heights(far))

"How low and high the parts `ps` go, or (0, 0) for none"
heights(ps::Vector{Part}) = begin
  lo, hi = Inf32, -Inf32
  for part in ps, p in part.shape.points
    if isempty(part.at)
      lo, hi = min(lo, Float32(p[3])), max(hi, Float32(p[3]))
    else
      for a in part.at; z = Float32(moved(a, p)[3]); lo, hi = min(lo, z), max(hi, z) end
    end
  end
  lo > hi ? (0f0, 0f0) : (lo, hi)
end

"""
Everything in a world. `sun` is the way to the sun, and `sunlight` how much red,
green and blue light it gives. A world with no sun, (0, 0, 0), is lit by its
sky alone. `sky` is a picture of the whole sky, twice as wide as tall: its top
row is straight up, its middle column the way that y points, and to its right
is x. With no picture, the sky is a plain blue one. `camera` is how the world
is seen at first, or nothing to see all of it. `fences` are shapes that you
can't walk or fly through, but that aren't drawn, like a rail along a quay that
keeps you out of the water.

`life` is for a world with parts that move, like boats on a canal: a function
that's given a time, in seconds since the world started, and gives the parts
that move as they are at that time. It's called for each frame while the world
plays (see WorldView), and with the same time again while it's paused. It can
give the same shapes each time, and they stay on the graphics card. The places
of its parts are sent each frame. You can't walk or fly through its parts.

`tiles` are for a world too big to have all of its detail at once, like a
town of 6,000 buildings: squares of it, each drawn plainly from afar, and in
full once you come near it (see `Tile`).

`spots` are places that keys take you to (see `Spot`).
"""
struct World
  parts::Vector{Part}
  sun::Vec
  sunlight::Vec
  sky::Vector{UInt8}
  camera::Union{Nothing,Camera}
  fences::Vector{Shape}
  life::Any
  tiles::Vector{Tile}
  spots::Vector{Spot}
end

const NOON = (0.3f0, -0.45f0, 0.84f0)

World(parts::Vector{Part}; sun=NOON, sunlight=(3f0, 2.9f0, 2.7f0), sky=UInt8[], camera=nothing, fences=Shape[], life=nothing, tiles=Tile[], spots=Spot[]) =
  World(parts, Vec(sun ./ sqrt(sum(abs2, sun))), Vec(sunlight), sky, camera, fences, life, collect(Tile, tiles), collect(Spot, spots))

"The lowest and highest corner of the box that holds all of `w`"
bounds(w::World) = begin
  lo, hi = (Inf32, Inf32, Inf32), (-Inf32, -Inf32, -Inf32)
  for part in Iterators.flatten((w.parts, (p for t in w.tiles for p in t.far)))
    isempty(part.shape.points) && continue
    plo = reduce((a, b) -> min.(a, b), part.shape.points)
    phi = reduce((a, b) -> max.(a, b), part.shape.points)
    if isempty(part.at)
      lo, hi = min.(lo, plo), max.(hi, phi)
    else
      for a in part.at, x in (plo[1], phi[1]), y in (plo[2], phi[2]), z in (plo[3], phi[3])
        p = moved(a, (x, y, z))
        lo, hi = min.(lo, p), max.(hi, p)
      end
    end
  end
  isfinite(lo[1]) ? (lo, hi) : ((0f0, 0f0, 0f0), (0f0, 0f0, 0f0))
end

"How many triangles `w` draws, counting each place of a part"
triangles(w::World) = sum((triangles(p.shape) * max(1, length(p.at)) for p in w.parts), init=0)

# --- a glTF file -----------------------------------------------------------------

"The world in the glTF file at `path`, or that `bytes` holds, as a .glb file has them"
World(path::AbstractString) = World(GLTF.model(path))
World(bytes::Vector{UInt8}) = World(GLTF.model(bytes))

World(g::GLTF.Model) = begin
  picture(n) = 1 <= n <= length(g.pictures) ? g.pictures[n] : UInt8[]
  # A part for each material, with the triangles that are made of it
  groups = Dict{Int32,Vector{Int}}()
  for (t, m) in enumerate(g.made_of); push!(get!(groups, m, Int[]), t) end
  parts = Part[]
  for m in sort!(collect(keys(groups)))
    ts = groups[m]
    corners = [3(t - 1) + k for t in ts for k in 1:3]
    pick(list) = isempty(list) ? similar(list, 0) : list[corners]
    mat = g.materials[m]
    coat = Coat(colour=mat.colour, rough=mat.rough, metal=mat.metal, glow=mat.glow,
                picture=picture(mat.base.image), surface=picture(mat.surface.image))
    push!(parts, Part(Shape(g.points[corners], normals=pick(g.normals), places=pick(g.places), tints=pick(g.tints)), coat))
  end
  camera = g.gaze == (0f0, 0f0, 0f0) ? nothing : Camera(g.eye, g.gaze, g.fov)
  sun = g.sunlight == (0f0, 0f0, 0f0) ? NOON : g.sun
  sunlight = g.sunlight == (0f0, 0f0, 0f0) ? (3f0, 2.9f0, 2.7f0) : g.sunlight
  World(parts, Vec(sun), Vec(sunlight), picture(g.sky), camera, Shape[], nothing, Tile[], Spot[])
end
