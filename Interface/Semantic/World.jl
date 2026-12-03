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
What a surface is made of. `colour` and `glow` are amounts of light from 0 to
1, not a screen's numbers. A picture is the bytes of a PNG or a JPEG, laid on
by the shape's `places` and repeated past its edges. `surface` is a picture
of how rough the surface is, in its green, and how much a metal, in its blue,
as a glTF file has it.
"""
Base.@kwdef struct Coat
  colour::Vec = (0.8f0, 0.8f0, 0.8f0)
  rough::Float32 = 0.8f0
  metal::Float32 = 0f0
  glow::Vec = (0f0, 0f0, 0f0)
  picture::Vector{UInt8} = UInt8[]
  surface::Vector{UInt8} = UInt8[]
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
"""
struct World
  parts::Vector{Part}
  sun::Vec
  sunlight::Vec
  sky::Vector{UInt8}
  camera::Union{Nothing,Camera}
  fences::Vector{Shape}
  life::Any
end

const NOON = (0.3f0, -0.45f0, 0.84f0)

World(parts::Vector{Part}; sun=NOON, sunlight=(3f0, 2.9f0, 2.7f0), sky=UInt8[], camera=nothing, fences=Shape[], life=nothing) =
  World(parts, Vec(sun ./ sqrt(sum(abs2, sun))), Vec(sunlight), sky, camera, fences, life)

"The lowest and highest corner of the box that holds all of `w`"
bounds(w::World) = begin
  lo, hi = (Inf32, Inf32, Inf32), (-Inf32, -Inf32, -Inf32)
  for part in w.parts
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
  World(parts, Vec(sun), Vec(sunlight), picture(g.sky), camera, Shape[], nothing)
end
