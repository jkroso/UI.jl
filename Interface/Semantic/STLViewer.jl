@use "github.com/jkroso/Prospects.jl" @def Field
@use "github.com/jkroso/MiniFB.jl" Keys KeyPress KeyRelease MouseMove onkey onmouse onscroll flt make_context_current
@use "github.com/jkroso/MiniFB.jl/skia" gpus srgb
@use Skia
@use "github.com/jkroso/Font.jl" ["units" px pt]
@use "../Geometric"...
@use "../Specific"...
@use "../abstract" SemanticUI WrapMode describe focus theme scale handled sized window_of
@use "../draw" draw cursor rect redraw_in! MouseScroll Pinch onpinch
@use Colors: Colorant, RGB, @colorant_str
@use "./ThreeMF" => ThreeMF
@use "./GLTF" => GLTF
@use "./STLGL" => STLGL

# An STL file holds the surface of a solid as a list of triangles. It's the
# file that a 3D printer's program reads. The viewer shows the solid with light
# on it, and you turn it with the mouse:
#
#     STLViewer("bracket.stl")
#
# It shows a 3MF file too, the file that a slicer saves: `STLViewer("bracket.3mf")`.
#
# A glTF file, which ends in .glb or .gltf, also says what the surface is made
# of. The viewer shows it with its own colours, metals and pictures, in the
# light of a studio: `STLViewer("satellite.glb")`.
#
# A glTF file can hold a camera too. Then the viewer starts as the camera sees
# the model: from the same side, as high, and as big. It still turns the model
# round its middle. A viewer made with a turn, a tilt or a zoom of its own
# keeps them.
#
# Drag to turn the model. Let go while the mouse still moves and the model
# keeps turning, slower and slower, as a globe does when you spin it. A press
# stops it. Hold ⌘ and scroll to go nearer or farther. You go towards the
# part under the mouse, as a camera does, so the nearest parts grow most, and
# you can go in among the parts. A drag then turns the model round the part.
# Hold ⇧ and drag, or drag with the middle button, to move the model across
# the view. Let go while the mouse still moves and it glides on, in the same
# way. Click it twice to see it as it was at first.
#
# Code can make a model too, as the bytes of a .glb file, and give it to a
# viewer with `show!(viewer, bytes)`. Give it a newer model the same way, and
# the viewer keeps how the model is turned.
#
# `STLViewer("bracket.stl", foot=false)` leaves out the line under the model,
# so the model is all that shows.
#
# `STLViewer("bracket.stl", fill=true)` takes all the room that it's given and
# has no frame. That's for a window that shows nothing but the model. Nothing
# under it scrolls, so there a scroll makes the model bigger or smaller.
#
# A glTF file is a tree of nodes, and a node can have a name and extras. Set
# `lit` to a function of a node, as the file's JSON gives it, and the parts of
# each node that it's true for show in the accent colour, with a line round
# them. An app can light the part that the mouse is over in a list:
#
#     viewer.lit = node -> get(node, "name", "") == "door:front"
#
# Set `pick` to a function of a node, and a click on the model gives it the
# node of the part that the click is on, or nothing where there's no part. Then
# the left button picks parts, and the right button does what the left one does
# in a viewer with no `pick`: a drag turns the model, and two clicks show it as
# it was at first. An app can choose the part that was clicked in its list:
#
#     viewer.pick = node -> choose!(list, node === nothing ? "" : get(node, "name", ""))

const Vec = NTuple{3,Float32}
const UV = NTuple{2,Float32}

dot(a::NTuple{3,Real}, b::NTuple{3,Real}) = a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
cross(a::NTuple{3,Real}, b::NTuple{3,Real}) = (a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1])
unit(a::Vec) = a ./ sqrt(dot(a, a))

# --- what a surface is made of -------------------------------------------------

"One size of a picture that's wrapped round a model"
struct Level
  w::Int
  h::Int
  pixels::Vector{UInt32}   # 0xAABBGGRR each, a row at a time from the top
end

"""
A picture that's wrapped round a model: at its own size, then at half of that,
and so on down to one pixel. A surface that's far off reads a small one, so
that it doesn't sparkle as it turns.
"""
struct Texture
  levels::Vector{Level}
  bits::Float32   # log2 of how many pixels wide it is, taken as a square
end

"The mean of four pixels, a channel at a time"
mean(a::UInt32, b::UInt32, c::UInt32, d::UInt32) = begin
  odd, even = 0x00ff00ff, 0xff00ff00
  lo = ((a & odd) + (b & odd) + (c & odd) + (d & odd) + 0x00020002) >> 2 & odd
  hi = (((a & even) >> 2) + ((b & even) >> 2) + ((c & even) >> 2) + ((d & even) >> 2)) & even
  lo | hi
end

"A picture half as wide and half as tall, each pixel the mean of four"
half(l::Level) = begin
  w, h = max(1, l.w ÷ 2), max(1, l.h ÷ 2)
  out = Vector{UInt32}(undef, w * h)
  @inbounds for y in 0:h-1, x in 0:w-1
    x1, y1 = min(2x + 1, l.w - 1), min(2y + 1, l.h - 1)
    out[y*w+x+1] = mean(l.pixels[2y*l.w+2x+1], l.pixels[2y*l.w+x1+1], l.pixels[y1*l.w+2x+1], l.pixels[y1*l.w+x1+1])
  end
  Level(w, h, out)
end

const WIDEST = 4096   # pixels of a picture that are kept. A view can't show more.

"The picture in `bytes`, a PNG or a JPEG. One that can't be read has no levels."
Texture(bytes::Vector{UInt8}) = begin
  none = Texture(Level[], 0f0)
  isempty(bytes) && return none
  data = GC.@preserve bytes Skia.sk_data_new_with_copy(pointer(bytes), UInt64(length(bytes)))
  image = Skia.sk_image_new_from_encoded(data)
  Skia.sk_data_unref(data)
  image == C_NULL && return none
  w, h = Int(Skia.sk_image_get_width(image)), Int(Skia.sk_image_get_height(image))
  pixels = Vector{UInt32}(undef, w * h)
  info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_RGBA_8888, Skia.SK_ALPHA_TYPE_UNPREMUL, w, h))
  ok = GC.@preserve info pixels Skia.sk_image_read_pixels(image, pointer_from_objref(info), pointer(pixels), Csize_t(4w),
                                                         Cint(0), Cint(0), Skia.sk_image_caching_hint_t(0))
  Skia.sk_image_unref(image)
  (ok && w > 0 && h > 0) || return none
  levels = [Level(w, h, pixels)]
  while last(levels).w > 1 || last(levels).h > 1; push!(levels, half(last(levels))) end
  while length(levels) > 1 && max(first(levels).w, first(levels).h) > WIDEST; popfirst!(levels) end
  Texture(levels, log2(Float32(first(levels).w) * first(levels).h) / 2)
end

"""
What's round a model, when its file has a picture of the whole sky: the Earth
under a satellite, say. The picture shows behind the model, and the model is
lit by it and reflects it. A surface that's rough reflects a wide patch of the
sky at once, so the sky is kept at smaller and smaller sizes, each a blur of
the one before.

These smaller skies are square. Each way that you can look has a place in the
square: the upper half of the sky is a diamond in its middle, and the lower
half is folded out into its four corners. Finding the place takes no sines.
"""
struct Sky
  picture::Texture              # the whole sky, twice as wide as tall. Its top row is straight up.
  seen::Vector{Matrix{Vec}}     # the sky as amounts of light, 256 across, then 128, and so on down to one colour
  falls::Matrix{Vec}            # the light that falls on a surface from all of the sky, for each way that the surface can face
  sun::Vec                      # the way to the Sun, or to whatever light the file has that shines one way
  sunlight::Vec                 # how much red, green and blue light it gives
end

"The model stands in a studio when its file says nothing of what's round it"
struct Studio end

"""
Lamps that are fixed to the model, as a CAD program lights a part. They turn
with the model, so a side that faces a lamp stays bright, and the shadows that
its parts cast stay where they fall. The first lamp casts those shadows. There
is no room round the model to reflect, so a surface shines only where it
reflects a lamp, and nothing shows behind the model.

Each lamp shines one way, like the Sun: `(way, light)` is the way to the lamp
in the model's space, which has z up, and the amounts of red, green and blue
light that it gives. `around` is light that comes from all round. A surface
gets `sky` too where it faces `up`, and `ground` where it faces away. The
amounts are the ones that three.js takes, so 1 is a lamp of strength 1 there.
A surface's light is shown as film shows it, so a bright part keeps its colour.

    STLViewer(path="board.glb", lamps=Lamps([((0.5, -0.6, 0.8), (1.3, 1.25, 1.2))]))
"""
struct Lamps
  lamps::Vector{NTuple{2,Vec}}
  around::Vec
  sky::Vec
  ground::Vec
  up::Vec
  exposure::Float32
end

Lamps(lamps; around=(0, 0, 0), sky=(0, 0, 0), ground=(0, 0, 0), up=(0, 0, 1), exposure=1) =
  Lamps([(unit(Vec(way)), Vec(light)) for (way, light) in lamps], Vec(around), Vec(sky), Vec(ground), unit(Vec(up)), Float32(exposure))

Base.:(==)(a::Lamps, b::Lamps) = all(getfield(a, f) == getfield(b, f) for f in fieldnames(Lamps))
Base.hash(l::Lamps, h::UInt) = hash((l.lamps, l.around, l.sky, l.ground, l.up, l.exposure), h)

"""
What the first lamp of some `Lamps` lights. Seen from the lamp, the model
covers a grid of cells. Each cell holds how near the lamp the model's surface
comes there. A point that's further from the lamp than its cell's surface is
in shadow.
"""
struct Shadows
  across::Vec          # the ways along the grid's rows and down its columns, and towards the lamp
  down::Vec
  toward::Vec
  x0::Float32          # where the grid's first cell starts, along `across` and `down`
  y0::Float32
  cell::Float32        # how wide a cell is
  w::Int
  h::Int
  near::Vector{Float32}   # for each cell, a row at a time, how near the lamp the surface comes. -Inf where there's none.
end

const SHADOW_CELLS = 2048   # cells across the grid's longer side, as three.js's lamps have

"The shadows that `mesh`, a `Mesh`, casts in the light from the way `toward`"
Shadows(mesh, toward::Vec) = begin
  helper = abs(toward[3]) < 0.9f0 ? (0f0, 0f0, 1f0) : (1f0, 0f0, 0f0)
  across = unit(cross(helper, toward))
  down = cross(toward, across)
  corners = mesh.corners
  xs, ys, zs = [dot(across, p) for p in corners], [dot(down, p) for p in corners], [dot(toward, p) for p in corners]
  x0, x1, y0, y1 = minimum(xs), maximum(xs), minimum(ys), maximum(ys)
  cell = max(x1 - x0, y1 - y0, 1f-6) / (SHADOW_CELLS - 2)
  x0, y0 = x0 - cell, y0 - cell   # a cell of room round the model, so that a lookup at its edge reads no surface
  w, h = ceil(Int, (x1 - x0) / cell) + 2, ceil(Int, (y1 - y0) / cell) + 2
  near = fill(-Inf32, w * h)
  @inbounds for t in eachindex(mesh.normals)
    # Where the corners are in the grid, in cells. In 64 bits, since a long thin triangle's shares are big numbers that nearly cancel.
    ax, ay, az = (xs[3t-2] - x0) / Float64(cell), (ys[3t-2] - y0) / Float64(cell), Float64(zs[3t-2])
    bx, by, bz = (xs[3t-1] - x0) / Float64(cell), (ys[3t-1] - y0) / Float64(cell), Float64(zs[3t-1])
    qx, qy, qz = (xs[3t] - x0) / Float64(cell), (ys[3t] - y0) / Float64(cell), Float64(zs[3t])
    area = (bx - ax) * (qy - ay) - (qx - ax) * (by - ay)
    area == 0 && continue
    k = 1 / area
    r0, r1 = max(0, ceil(Int, min(ay, by, qy) - 0.5)), min(h - 1, floor(Int, max(ay, by, qy) - 0.5))
    for row in r0:r1
      # A cell has the surface if its middle is in the triangle. A cell is far smaller than any part that casts a
      # shadow. The middles of a row that are in it lie between where the row's line crosses its edges.
      y = row + 0.5
      lo, hi = Inf, -Inf
      for (px, py, sx, sy) in ((ax, ay, bx, by), (bx, by, qx, qy), (qx, qy, ax, ay))
        (min(py, sy) <= y <= max(py, sy) && py != sy) || continue
        x = px + (y - py) * (sx - px) / (sy - py)
        lo, hi = min(lo, x), max(hi, x)
      end
      lo > hi && continue
      for col in max(0, ceil(Int, lo - 0.5)):min(w - 1, floor(Int, hi - 0.5))
        x = col + 0.5
        wb = ((qx - x) * (ay - y) - (ax - x) * (qy - y)) * k
        wc = ((ax - x) * (by - y) - (bx - x) * (ay - y)) * k
        z = Float32(az + clamp(wb, 0.0, 1.0) * (bz - az) + clamp(wc, 0.0, 1.0) * (qz - az))
        i = row * w + col + 1
        z > near[i] && (near[i] = z)
      end
    end
  end
  Shadows(across, down, toward, x0, y0, cell, w, h, near)
end

"""
How much of the lamp's light reaches the point `at`, whose surface faces `n`:
1 in the open and 0 in shadow. Near a shadow's edge it's a share, from the
cells round the point, so the edge is soft for a cell or two.
"""
@inline function sunlit(s::Shadows, at::Vec, n::Vec)
  p = at .+ n .* (1.5f0 * s.cell)          # off the surface a little, so that it doesn't shade itself
  x, y = (dot(s.across, p) - s.x0) / s.cell - 0.5f0, (dot(s.down, p) - s.y0) / s.cell - 0.5f0
  z = dot(s.toward, p) + 2s.cell
  c, r = floor(Int, x), floor(Int, y)
  (1 <= c < s.w - 2 && 1 <= r < s.h - 2) || return 1f0
  fx, fy = x - c, y - r
  # The mean of a 3 by 3 block of lookups, each a mix of the four cells round it, adds up to these weights for 4 by 4 cells
  total = 0f0
  @inbounds for j in -1:2
    wy = (j == -1 ? 1 - fy : j == 2 ? fy : 1f0) / 3
    row = (r + j) * s.w + c + 1
    for i in -1:2
      wx = (i == -1 ? 1 - fx : i == 2 ? fx : 1f0) / 3
      z >= s.near[row+i] && (total += wx * wy)
    end
  end
  total
end

"Some `Lamps` and the shadows that a model casts in their light"
struct Lit
  lamps::Lamps
  shadows::Union{Nothing,Shadows}
end

"The place in a square sky of the way `d`: two numbers from 0 to 1"
@inline square(d::Vec) = begin
  k = 1 / (abs(d[1]) + abs(d[2]) + abs(d[3]))
  x, y = d[1] * k, d[2] * k
  d[3] < 0 && ((x, y) = ((1 - abs(y)) * (x < 0 ? -1f0 : 1f0), (1 - abs(x)) * (y < 0 ? -1f0 : 1f0)))
  (x / 2 + 0.5f0, y / 2 + 0.5f0)
end

"The way that the place `(u, v)` of a square sky stands for"
way(u, v) = begin
  x, y = 2u - 1, 2v - 1
  z = 1 - abs(x) - abs(y)
  z < 0 && ((x, y) = ((1 - abs(y)) * (x < 0 ? -1 : 1), (1 - abs(x)) * (y < 0 ? -1 : 1)))
  unit(Vec((x, y, z)))
end

"The light that a square sky has in the way `d`, from the four places round it"
@inline function glimpse(m::Matrix{Vec}, d::Vec)
  n = size(m, 1)
  n == 1 && return @inbounds m[1]
  u, v = square(d)
  x, y = clamp(u * n - 0.5f0, 0f0, n - 1.001f0), clamp(v * n - 0.5f0, 0f0, n - 1.001f0)
  i, j = floor(Int, x), floor(Int, y)
  fx, fy = x - i, y - j
  @inbounds (m[i+1, j+1] .* ((1 - fx) * (1 - fy)) .+ m[i+2, j+1] .* (fx * (1 - fy)) .+ m[i+1, j+2] .* ((1 - fx) * fy) .+ m[i+2, j+2] .* (fx * fy))
end

const ALL_ROUND = GLTF.Paint(1, 0, 1)   # a sky's picture meets itself at its left and right edges, and not at its top and bottom

"""
The colour of the sky's picture in the way `d`. The model has z up, and the
picture has y up, as its file does. `spread` chooses the size of picture to
read, as it does in `sample`.
"""
@inline function sky_colour(t::Texture, d::Vec, spread::Float32)
  u = 0.5f0 + atan(d[1], d[2]) / Float32(2π)
  v = acos(clamp(d[3], -1f0, 1f0)) / Float32(π)
  light(sample(t, ALL_ROUND, u, v, spread))
end

Sky(picture::Texture, sun::Vec, sunlight::Vec) = begin
  n = 256
  # Each place of the square sky reads the size of picture whose pixels are as big as it is
  spread = log2(Float32(first(picture.levels).w) / 4n) - picture.bits
  seen = [[sky_colour(picture, way((i - 0.5f0) / n, (j - 0.5f0) / n), spread) for i in 1:n, j in 1:n]]
  while size(last(seen), 1) > 1
    big = last(seen)
    small = size(big, 1) ÷ 2
    push!(seen, [(big[2i-1, 2j-1] .+ big[2i, 2j-1] .+ big[2i-1, 2j] .+ big[2i, 2j]) ./ 4 for i in 1:small, j in 1:small])
  end
  # A surface is lit by all of the sky that it faces, most by the part that it faces squarely
  from = seen[4]   # 32 across
  ways = [way((i - 0.5f0) / 32, (j - 0.5f0) / 32) for i in 1:32, j in 1:32]
  falls = [begin
    facing, total, weight = way((i - 0.5f0) / 16, (j - 0.5f0) / 16), (0f0, 0f0, 0f0), 0f0
    for k in eachindex(ways)
      # Places of one size in the square don't stand for parts of one size in the sky
      w = ways[k]
      part = (abs(w[1]) + abs(w[2]) + abs(w[3]))^3
      total = total .+ from[k] .* (part * max(0f0, dot(facing, w)))
      weight += part
    end
    total .* (4 / weight)
  end for i in 1:16, j in 1:16]
  Sky(picture, seen, falls, sun, sunlight)
end

"""
How the surface of a model looks, when its file says. A list has something for
each corner or each triangle of the model. `normals`, `places` and `tints` are
empty when the file doesn't give them.
"""
struct Look
  normals::Vector{Vec}               # the way the surface faces at each corner, so that a curve looks smooth
  places::Vector{UV}                 # where each corner is in the pictures of its material
  tints::Vector{Vec}                 # a colour for each corner
  made_of::Vector{Int32}             # which of `materials` each triangle is made of
  materials::Vector{GLTF.Material}
  textures::Vector{Texture}          # the file's pictures
  pictures::Vector{Vector{UInt8}}    # the bytes that each of `textures` was read from, to tell when a newer model has the same picture
  sky::Union{Nothing,Sky}            # what's round the model, when the file says. If not, the model stands in a studio.
  from::Vector{Int32}                # which of `nodes` has the mesh that each triangle is part of. Empty when that isn't known.
  nodes::Vector{Any}                 # the file's nodes, as its JSON gives them
end

"`paint`, or no picture if `textures` doesn't have the one that it names"
readable(paint::GLTF.Paint, textures) = 1 <= paint.image <= length(textures) && !isempty(textures[paint.image].levels) ? paint : GLTF.BARE
"`m` without the pictures that couldn't be read"
readable(m::GLTF.Material, textures) = begin
  ok(p) = readable(p, textures)
  GLTF.Material(m.colour, m.metal, m.rough, m.glow, ok(m.base), ok(m.surface), ok(m.glowing), ok(m.shade), m.shading, ok(m.bumps), m.bumpy, m.set,
                m.shine, m.shininess, m.clear, m.bends)
end

"`look` for only the triangles `kept` of its model"
chosen(l::Look, kept::Vector{Int}) = begin
  corners(list) = isempty(list) ? list : [list[3t+k] for t in kept for k in -2:0]
  Look(corners(l.normals), corners(l.places), corners(l.tints), l.made_of[kept], l.materials, l.textures, l.pictures, l.sky,
       isempty(l.from) ? l.from : l.from[kept], l.nodes)
end

"""
The triangles of a model. They're moved and scaled so that the model fits in a
ball of radius 1 round the origin, whatever size it has in its file.
"""
struct Mesh
  corners::Vector{Vec}        # three for each triangle
  normals::Vector{Vec}        # one for each triangle: the way its face points
  size::Vec                   # how wide, deep and tall the model is, in the units of its file
  look::Union{Nothing,Look}   # what the surface is made of, or nothing for a file that doesn't say. Then it's all the viewer's one colour.
  seen::Union{Nothing,NTuple{3,Float64}}   # the turn, tilt and zoom at which the file's own camera sees the model, or nothing
end

Mesh(corners, normals, size) = Mesh(corners, normals, size, nothing, nothing)
Mesh(corners, normals, size, look) = Mesh(corners, normals, size, look, nothing)

"""
The triangles among `points` that have an area, the way each one faces, and
which triangles of `points` they are. A triangle with no area doesn't show.
"""
faces(points::Vector{Vec}) = begin
  corners, normals, kept = sizehint!(Vec[], length(points)), sizehint!(Vec[], length(points) ÷ 3), Int[]
  for i in 1:3:length(points)-2
    a, b, c = points[i], points[i+1], points[i+2]
    n = cross(b .- a, c .- a)
    len = sqrt(dot(n, n))
    len > 0 || continue
    # One at a time: without optimisation, as a test runs, three in one call take a time that grows with the
    # square of the count. That was 47 s for a model of 94,000 triangles.
    push!(corners, a); push!(corners, b); push!(corners, c)
    push!(normals, n ./ len)
    push!(kept, (i + 2) ÷ 3)
  end
  corners, normals, kept
end

"""
`points`, moved and scaled to fit in a ball of radius 1 round the origin, how
wide, deep and tall they were, where their middle was and how far it was to
the furthest of them
"""
fitted(points::Vector{Vec}) = begin
  length(points) >= 3 || error("The file has no triangles")
  lo = reduce((a, b) -> min.(a, b), points)
  hi = reduce((a, b) -> max.(a, b), points)
  middle = (lo .+ hi) ./ 2
  reach = sqrt(maximum(p -> dot(p .- middle, p .- middle), points))
  reach > 0 && isfinite(reach) || error("The model has no size")
  map!(p -> (p .- middle) ./ reach, points, points), hi .- lo, middle, reach
end

"""
The turn, tilt and zoom at which the viewer sees a model as a camera at `eye`
sees it, when it looks the way `gaze` does and sees `fov` radians from the
bottom of its view to the top. The model's middle is at `middle`, and
`reach` from its furthest point. The viewer turns the model round its middle,
so the zoom makes the model as big as the camera sees it where its gaze goes
nearest to the middle.
"""
seen_from(eye::Vec, gaze::Vec, fov, middle::Vec, reach) = begin
  turn = mod(atand(gaze[1], gaze[2]), 360)
  tilt = asind(clamp(-gaze[3], -1f0, 1f0))
  far = dot(middle .- eye, gaze) / reach
  zoom = fov > 0 && far > 0 ? clamp(HOME * tand(FOV / 2) / (far * tan(fov / 2)), SMALLEST, BIGGEST) : 1.0
  Float64.((turn, tilt, zoom))
end

Mesh(points::Vector{Vec}) = begin
  fit, size = fitted(points)
  corners, normals = faces(fit)
  Mesh(corners, normals, size)
end

"""
The mesh of the glTF model `g`. `before` is the mesh that showed until now, or
nothing. Reading a picture takes far longer than the triangles do, so a
picture that `before` has too is taken from it, and so is its sky. Then a
model that code makes again, as a number changes, is ready at once.
"""
Mesh(g::GLTF.Model, before=nothing) = begin
  fit, size, middle, reach = fitted(g.points)
  seen = g.gaze == (0f0, 0f0, 0f0) ? nothing : seen_from(g.eye, g.gaze, g.fov, middle, reach)
  corners, normals, kept = faces(fit)
  old = before isa Mesh ? before.look : nothing
  textures = map(g.pictures) do bytes
    i = old === nothing || isempty(bytes) ? nothing : findfirst(==(bytes), old.pictures)
    i === nothing ? Texture(bytes) : old.textures[i]
  end
  sky = if !(1 <= g.sky <= length(textures)) || isempty(textures[g.sky].levels)
    nothing
  elseif old !== nothing && old.sky !== nothing && old.sky.picture === textures[g.sky] && old.sky.sun == g.sun && old.sky.sunlight == g.sunlight
    old.sky
  else
    Sky(textures[g.sky], g.sun, g.sunlight)
  end
  look = Look(g.normals, g.places, g.tints, g.made_of, [readable(m, textures) for m in g.materials], textures, g.pictures, sky,
              length(g.from) == length(g.made_of) ? g.from : Int32[], g.nodes)
  Mesh(corners, normals, size, length(kept) == length(g.made_of) ? look : chosen(look, kept), seen)
end

triangles(m::Mesh) = length(m.normals)

# A frame has to draw every triangle of a model, and a model can have millions.
# So a big model has a rougher copy that's drawn while it turns. The model
# itself is drawn when it stops.
const MOST = 250_000   # the most triangles that are drawn while a model turns

"""
A copy of `m` with about `most` triangles or fewer. Each corner moves to the
nearest point of a grid, and a triangle shows only if its corners are still
three different points. It keeps the way it faced, so the light on it doesn't
change.
"""
rough(m::Mesh, most=MOST) = begin
  cells = 256f0   # points of the grid in a length of 1
  while true
    corners, normals, kept = snapped(m, cells)
    (length(normals) <= most || cells <= 16) && return Mesh(corners, normals, m.size, m.look === nothing ? nothing : chosen(m.look, kept))
    # A grid with half as many points in a length leaves about a quarter of the triangles
    cells = max(16f0, floor(cells * sqrt(0.85f0 * most / length(normals))))
  end
end

"The triangles of `m` that still have three different corners when each corner moves to a grid with `cells` points in a length of 1, and which of `m`'s triangles they are"
snapped(m::Mesh, cells::Float32) = begin
  corners, normals, kept = Vec[], Vec[], Int[]
  snap(p) = round.(p .* cells) ./ cells
  for t in eachindex(m.normals)
    a, b, c = snap(m.corners[3t-2]), snap(m.corners[3t-1]), snap(m.corners[3t])
    (a == b || b == c || a == c) && continue
    push!(corners, a); push!(corners, b); push!(corners, c)
    push!(normals, m.normals[t])
    push!(kept, t)
  end
  corners, normals, kept
end

"""
The corners of the triangles in an STL file, three for each triangle. The file
is in one of two forms. The binary form says how many triangles it has, then
gives 50 bytes for each. The text form names each corner in a line like
`vertex 1.0 2.5 0.0`.
"""
points(bytes::Vector{UInt8}) = begin
  n = length(bytes) >= 84 ? Int(GC.@preserve bytes ltoh(unsafe_load(Ptr{UInt32}(pointer(bytes, 81))))) : 0
  # Some binary files start with the word that starts a text file, so the length is what tells them apart
  length(bytes) == 84 + 50n && return binary(bytes, n)
  found = ascii(bytes)
  isempty(found) && n > 0 && length(bytes) > 84 + 50n && return binary(bytes, n)
  found
end

binary(bytes, n) = begin
  out = Vector{Vec}(undef, 3n)
  GC.@preserve bytes for i in 0:n-1
    # Each triangle is 12 numbers of 4 bytes: the way it faces, then its three corners
    at = Ptr{Float32}(pointer(bytes, 85 + 50i + 12))
    for corner in 0:2
      out[3i + corner + 1] = ntuple(k -> ltoh(unsafe_load(at, 3corner + k)), 3)
    end
  end
  out
end

ascii(bytes) = [ntuple(k -> parse(Float32, m[k]), 3) for m in eachmatch(r"vertex\s+(\S+)\s+(\S+)\s+(\S+)", String(copy(bytes)))]

"The model in the STL file at `path`, or a sentence that says why there isn't one"
read_stl(path) = begin
  isfile(path) || return "There's no file at $path"
  try
    Mesh(points(read(path)))
  catch
    "$(basename(path)) isn't an STL file that can be read"
  end
end

"The model in the 3MF file at `path`, or a sentence that says why there isn't one"
read_3mf(path) = begin
  isfile(path) || return "There's no file at $path"
  try
    Mesh(ThreeMF.points(path))
  catch
    "$(basename(path)) isn't a 3MF file that can be read"
  end
end

"The model in the glTF file at `path`, which ends in .glb or .gltf, or a sentence that says why there isn't one"
read_gltf(path) = begin
  isfile(path) || return "There's no file at $path"
  try
    Mesh(GLTF.model(path))
  catch e
    e isa GLTF.Unreadable ? e.why : "$(basename(path)) isn't a glTF file that can be read"
  end
end

"""
The model that `bytes` holds, as a .glb file has them, or a sentence that says
why there isn't one. `before` is the mesh that showed until now: see `Mesh`.
"""
read_gltf(bytes::Vector{UInt8}, before=nothing) = try
  Mesh(GLTF.model(bytes), before)
catch e
  e isa GLTF.Unreadable ? e.why : "The model isn't one that can be read"
end

"The model in the file at `path`: a 3MF file if its name ends in .3mf, a glTF file if it ends in .glb or .gltf, and an STL file if not"
read_model(path) = begin
  ext = lowercase(splitext(path)[2])
  ext == ".3mf" ? read_3mf(path) : ext in (".glb", ".gltf") ? read_gltf(path) : read_stl(path)
end

# --- the picture ---------------------------------------------------------------
#
# The model is drawn a triangle at a time into a grid of pixels. A second grid
# holds how near the eye each pixel's surface is, so a triangle only shows
# where nothing nearer has been drawn. Skia then draws the grid as an image.
#
# The eye sees as a camera does. Its view is FOV degrees across its short
# side, whatever the zoom, so a part that's nearer the eye looks bigger than
# one that's farther. To make the model bigger, the eye goes nearer it. It can
# go in among the parts. A triangle that's partly behind the eye is cut where
# it's NEAR in front of the eye, and only the part in front is drawn.

const FOV = 75.0                                     # degrees, across the view's short side, as tscircuit's 3D view sees from its bottom to its top
const FIT = 0.48                                     # the ball round the model is this much of the view's short side wide, from its middle, at a zoom of 1
const HOME = sqrt(1 + (1 / (2FIT * tand(FOV / 2)))^2)   # how far the eye is from the model's middle at a zoom of 1, where its ball has radius 1
const NEAR = 1f-3                                    # how far in front of the eye the nearest part that's drawn is

"How many px wide a length of 1 shows, 1 away from the eye, in a view whose short side is `short` px"
lens(short) = short / 2 / tand(FOV / 2)
const KEY_LIGHT = unit((-0.45f0, 0.6f0, 0.66f0))     # from above the eye, to its left
const FILL_LIGHT = unit((0.7f0, -0.25f0, 0.4f0))     # a weaker one from the right, so the shaded side isn't flat

"The last picture of a model, kept so that a frame in which nothing changed draws it again"
mutable struct Picture
  image::Ptr{Skia.sk_image_t}
  of::Any                    # what it's a picture of: the model, how it's turned, its colour and the picture's size
  pixels::Vector{UInt32}     # 0xAARRGGBB each, a row at a time from the top
  depth::Vector{Float32}     # 1 ÷ the distance from the eye to the surface at each pixel, or 0 where there's none
  which::Vector{Int32}       # for a model with materials: the triangle that shows at each pixel, or 0 where there's none
  glow::Ptr{Skia.sk_image_t} # the accent colour over the parts that are lit, to draw over `image`
  glow_of::Any               # what `glow` shows: the picture it's for, the nodes that are lit, and the colour
  shadows::Any               # the model, the way to the lamp, and the `Shadows` that the model casts in its light, or nothing
  Picture() = finalizer(p -> (release!(p); unlit!(p)), new(C_NULL, nothing, UInt32[], Float32[], Int32[], C_NULL, nothing, nothing))
end

release!(p::Picture) = (p.image == C_NULL || Skia.sk_image_unref(p.image); p.image = C_NULL; nothing)
unlit!(p::Picture) = (p.glow == C_NULL || Skia.sk_image_unref(p.glow); p.glow = C_NULL; p.glow_of = nothing; nothing)

const Quat = NTuple{4,Float64}

"Normalise a unit quaternion `q` with a canonical sign so `q` and `-q` compare equal"
qnorm((w, x, y, z)::Quat)::Quat = begin
  n = sqrt(w * w + x * x + y * y + z * z)
  n > 0 || return (1.0, 0.0, 0.0, 0.0)
  w, x, y, z = w / n, x / n, y / n, z / n
  flip = w < 0 || (w == 0 && (x < 0 || (x == 0 && (y < 0 || (y == 0 && z < 0)))))
  flip ? (-w, -x, -y, -z) : (w, x, y, z)
end

"Hamilton product of two quaternions"
qmul((aw, ax, ay, az)::Quat, (bw, bx, by, bz)::Quat)::Quat =
  (aw * bw - ax * bx - ay * by - az * bz,
   aw * bx + ax * bw + ay * bz - az * by,
   aw * by - ax * bz + ay * bw + az * bx,
   aw * bz + ax * by - ay * bx + az * bw)

"Unit quaternion for a rotation of `deg` degrees round the unit axis `(ax, ay, az)`"
qaxis((ax, ay, az)::NTuple{3,Float64}, deg::Real)::Quat = begin
  s, c = sincosd(Float64(deg) / 2)
  qnorm((c, ax * s, ay * s, az * s))
end

"""
The unit quaternion for the level view turned by `turn` degrees round z and
tilted by `tilt` degrees above the model. At `(0, 0)` the eye's axes are
`right = (1, 0, 0)`, `up = (0, 0, 1)` and `near = (0, -1, 0)`.
"""
orient(turn::Real, tilt::Real)::Quat =
  qnorm(qmul(qaxis((0.0, 0.0, 1.0), -Float64(turn)), qaxis((1.0, 0.0, 0.0), -Float64(tilt))))

"Spherical `(turn, tilt)` degrees of the eye direction of `q`, keeping `fallback` for `turn` at the poles"
angles((w, x, y, z)::Quat, fallback::Float64=0.0) = begin
  nx, ny, nz = 2 * (w * z - x * y), 2 * (x * x + z * z) - 1, -2 * (y * z + w * x)
  tilt = asind(clamp(nz, -1.0, 1.0))
  turn = hypot(nx, ny) > 1e-6 ? mod(atand(-nx, -ny), 360.0) : fallback
  (turn, tilt)
end

"""
The three axes of the eye, in the model's space: right, up and towards the eye.
`q` turns the reference frame `right = (1, 0, 0)`, `up = (0, 0, 1)`, `near = (0, -1, 0)`.
"""
sight((w, x, y, z)::Quat) = begin
  right = Vec((1 - 2 * (y * y + z * z), 2 * (x * y + w * z), 2 * (x * z - w * y)))
  up = Vec((2 * (x * z + w * y), 2 * (y * z - w * x), 1 - 2 * (x * x + y * y)))
  near = Vec((2 * (w * z - x * y), 2 * (x * x + z * z) - 1, -2 * (y * z + w * x)))
  (right, up, near)
end
sight(turn::Real, tilt::Real) = sight(orient(turn, tilt))

"""
The eye with orientation `q` (or `turn` and `tilt`), `far` from the plane
through the model's middle that faces it, and looking at the point `aim` of that
plane: its three axes and where it is, all in the model's space.
"""
eye_at(q::Quat, far, aim::Vec=(0f0, 0f0, 0f0)) = begin
  right, up, near = sight(q)
  (right, up, near, aim .+ near .* Float32(far))
end
eye_at(turn::Real, tilt::Real, far, aim::Vec=(0f0, 0f0, 0f0)) = eye_at(orient(turn, tilt), far, aim)

"""
Where each corner of the triangle `a`, `b`, `c` shows in the picture, and 1 ÷
how far it is in front of the `eye`. The sums are in 64 bits. A triangle far
wider than the view takes thousands of steps across a row, and in 32 bits
those add up to an error that puts a sheet in front of another one 2 mm
nearer the eye, on a model 70 m wide.
"""
@inline function placed(a::Vec, b::Vec, c::Vec, (right, up, near, eye)::NTuple{4,Vec}, focal::Float32, cx::Float32, cy::Float32)
  ez, ex, ey = Float64(dot(near, eye)), Float64(dot(right, eye)), Float64(dot(up, eye))
  ia, ib, ic = 1 / (ez - dot(near, a)), 1 / (ez - dot(near, b)), 1 / (ez - dot(near, c))
  (ia, ib, ic, cx + focal * (dot(right, a) - ex) * ia, cy - focal * (dot(up, a) - ey) * ia, cx + focal * (dot(right, b) - ex) * ib,
   cy - focal * (dot(up, b) - ey) * ib, cx + focal * (dot(right, c) - ex) * ic, cy - focal * (dot(up, c) - ey) * ic)
end

"How far in front of the `eye` the point `p` is, along the way it looks"
@inline ahead(p::Vec, (_, _, near, eye)::NTuple{4,Vec}) = dot(near, eye) - dot(near, p)

"""
The part of the triangle `a`, `b`, `c` that's at least NEAR in front of the
`eye`, as one triangle or two. Call `f` with the corners of each. A triangle
that's all in front of that is one piece, and one that's all behind it is none.
"""
@inline function pieces(f, a::Vec, b::Vec, c::Vec, eye::NTuple{4,Vec})
  za, zb, zc = ahead(a, eye), ahead(b, eye), ahead(c, eye)
  za >= NEAR && zb >= NEAR && zc >= NEAR && return (f(a, b, c); nothing)
  za < NEAR && zb < NEAR && zc < NEAR && return nothing
  # Turn the triangle so that `a` is the corner that's alone on its side of the cut. Then the side
  # from `a` to `b` and the side from `a` to `c` each cross it once.
  if (zb >= NEAR) == (zc >= NEAR)
  elseif (za >= NEAR) == (zc >= NEAR)
    a, b, c, za, zb, zc = b, c, a, zb, zc, za
  else
    a, b, c, za, zb, zc = c, a, b, zc, za, zb
  end
  ab, ac = a .+ (b .- a) .* ((NEAR - za) / (zb - za)), a .+ (c .- a) .* ((NEAR - za) / (zc - za))
  if za >= NEAR
    f(a, ab, ac)
  else
    f(ab, b, c)
    f(ab, c, ac)
  end
  nothing
end

"0xAARRGGBB for a colour with light of strength `light` on it"
lit(colour::Vec, light) = begin
  channel(x) = round(UInt32, 255 * clamp(x * light, 0f0, 1f0))
  0xff000000 | channel(colour[1]) << 16 | channel(colour[2]) << 8 | channel(colour[3])
end

"""
Draw `mesh` into `pixels`, a picture `w` pixels wide and `h` tall. `(cx, cy)` is
the pixel where the middle of the model goes. `focal` is how many pixels wide a
length of 1 is when it's 1 away from the eye. Pixels with no model on them are
left clear.
"""
function render!(pixels::Vector{UInt32}, depth::Vector{Float32}, w::Int, h::Int, mesh::Mesh,
                 eye::NTuple{4,Vec}, focal::Float32, cx::Float32, cy::Float32, colour::Vec)
  fill!(pixels, 0x00000000)
  fill!(depth, 0f0)
  corners, normals = mesh.corners, mesh.normals
  right, up, near, at = eye
  # The lights keep their places beside the eye, so here they're put in the model's space
  towards(light) = right .* light[1] .+ up .* light[2] .+ near .* light[3]
  key, soft = towards(KEY_LIGHT), towards(FILL_LIGHT)
  @inbounds for t in eachindex(normals)
    a, b, c = corners[3t-2], corners[3t-1], corners[3t]
    # The light on the face. A face is lit on the side that the eye sees, whichever way the file says it points.
    n = normals[t]
    n = dot(n, at .- a) < 0 ? .-n : n
    shade = lit(colour, 0.3f0 + 0.62f0 * max(0f0, dot(n, key)) + 0.16f0 * max(0f0, dot(n, soft)))
    pieces(a, b, c, eye) do p, q, r
      paint!(pixels, depth, w, h, shade, placed(p, q, r, eye, focal, cx, cy)...)
    end
  end
  pixels
end

"Put `shade` at each pixel whose middle is in the triangle whose corners show at `(ax, ay)`, `(bx, by)` and `(qx, qy)`, where it's nearer the eye than what's there"
@inline function paint!(pixels, depth, w, h, shade, ia, ib, ic, ax, ay, bx, by, qx, qy)
  # The pixels whose middles are in the box round the triangle
  x0, x1 = max(0, ceil(Int, min(ax, bx, qx) - 0.5f0)), min(w - 1, floor(Int, max(ax, bx, qx) - 0.5f0))
  y0, y1 = max(0, ceil(Int, min(ay, by, qy) - 0.5f0)), min(h - 1, floor(Int, max(ay, by, qy) - 0.5f0))
  (x0 > x1 || y0 > y1) && return
  area = (bx - ax) * (qy - ay) - (qx - ax) * (by - ay)
  area == 0 && return
  # How much of each corner a pixel has: three weights that add up to 1. Each
  # changes by a fixed step from a pixel to the next one, and so does the depth.
  k = 1 / area
  ua, va = (by - qy) * k, (qx - bx) * k
  ub, vb = (qy - ay) * k, (ax - qx) * k
  x, y = x0 + 0.5f0, y0 + 0.5f0
  wa = ((bx - x) * (qy - y) - (qx - x) * (by - y)) * k
  wb = ((qx - x) * (ay - y) - (ax - x) * (qy - y)) * k
  d = wa * ia + wb * ib + (1 - wa - wb) * ic
  ud, vd = ua * (ia - ic) + ub * (ib - ic), va * (ia - ic) + vb * (ib - ic)
  @inbounds for row in y0:y1
    pa, pb, pd = wa, wb, d
    i = row * w + x0
    for _ in x0:x1
      i += 1
      if pa >= 0 && pb >= 0 && pa + pb <= 1 && pd > depth[i]
        depth[i] = pd
        pixels[i] = shade
      end
      pa += ua; pb += ub; pd += ud
    end
    wa += va; wb += vb; d += vd
  end
  nothing
end

# --- the picture of a model with materials -------------------------------------
#
# This picture is made in two steps. The first finds which triangle shows at
# each pixel. The second works out the light at each pixel that has one. So a
# pixel's light is worked out once, however many triangles are behind it.
#
# The model stands in a studio. A big lamp is above the eye, to its left. The
# ceiling is bright and the floor is dark. A surface shows its own colour in
# the light that falls on it, and it reflects the studio: a rough one dimly and
# spread out, a smooth one sharply. A metal has no colour of its own to show.
# All that you see of it is the studio, reflected in its colour.
#
# Behind the model is the studio's grey wall. On a white page a white part
# wouldn't show, and on a dark page a dark part wouldn't.
#
# A file can give the model a sky of its own, and a light like the Sun. Then
# the sky shows behind the model, and it takes the studio's place: the model is
# lit by the sky and the Sun, and reflects them.

"Where the corners of triangle `t` show in the picture, and 1 ÷ how far each is in front of the eye"
@inline placed(corners::Vector{Vec}, t, eye::NTuple{4,Vec}, focal::Float32, cx::Float32, cy::Float32) =
  @inbounds placed(corners[3t-2], corners[3t-1], corners[3t], eye, focal, cx, cy)

"Is any corner of triangle `t` less than NEAR in front of the eye? Then only a part of it is drawn."
@inline cut(corners::Vector{Vec}, t, eye::NTuple{4,Vec}) =
  @inbounds ahead(corners[3t-2], eye) < NEAR || ahead(corners[3t-1], eye) < NEAR || ahead(corners[3t], eye) < NEAR

"How much the depth of triangle `t` changes from a pixel to the next one: across, and down"
slope(corners::Vector{Vec}, t, eye, focal::Float32, cx::Float32, cy::Float32) = begin
  ia, ib, ic, ax, ay, bx, by, qx, qy = placed(corners, t, eye, focal, cx, cy)
  if cut(corners, t, eye)
    # The part in front of the eye lies in the same plane, so its depth changes as much
    got = Ref((ia, ib, ic, ax, ay, bx, by, qx, qy))
    pieces((p, q, r) -> (got[] = placed(p, q, r, eye, focal, cx, cy)), corners[3t-2], corners[3t-1], corners[3t], eye)
    ia, ib, ic, ax, ay, bx, by, qx, qy = got[]
  end
  k = 1 / ((bx - ax) * (qy - ay) - (qx - ax) * (by - ay))
  isfinite(k) || return (Inf, Inf)
  ((by - qy) * k * (ia - ic) + (qy - ay) * k * (ib - ic), (qx - bx) * k * (ia - ic) + (ax - qx) * k * (ib - ic))
end

const FACING = 0.3f0   # a triangle thinner than a pixel is drawn wider only if it faces the eye more than this
const TIE = 1e-6       # how much farther than another a triangle can be and still be as near, as a share of its depth

"""
Find the triangle of `mesh` that shows at each pixel. It's as `render!`, but
`which` gets the triangle's number where `render!` gives a colour.

A triangle that's thinner than a pixel and faces the eye reaches half a pixel
past its edges. So a part that's thinner than a pixel, like a wire, is a
whole line and not a row of dashes. Past its edges it covers what's behind
it, but not a face that it meets. So where two faces meet, as at the edge of
a box or round raised letters, neither one runs onto the other, which would
draw a dark line along the edge.
"""
function see!(which::Vector{Int32}, depth::Vector{Float32}, w::Int, h::Int, mesh::Mesh,
              sight::NTuple{4,Vec}, focal::Float32, cx::Float32, cy::Float32)
  fill!(which, Int32(0))
  fill!(depth, 0f0)
  corners, normals = mesh.corners, mesh.normals
  eye = sight[4]
  thin = Int32[]
  @inbounds for t in eachindex(normals)
    if cut(corners, t, sight)
      # Only the part in front of the eye. It's close, so it's far from thinner than a pixel.
      pieces(corners[3t-2], corners[3t-1], corners[3t], sight) do p, q, r
        ia, ib, ic, ax, ay, bx, by, qx, qy = placed(p, q, r, sight, focal, cx, cy)
        area = (bx - ax) * (qy - ay) - (qx - ax) * (by - ay)
        area == 0 || cover!(which, depth, w, h, t, ia, ib, ic, ax, ay, bx, by, qx, qy, area, nothing)
      end
      continue
    end
    ia, ib, ic, ax, ay, bx, by, qx, qy = placed(corners, t, sight, focal, cx, cy)
    area = (bx - ax) * (qy - ay) - (qx - ax) * (by - ay)
    area == 0 && continue
    # Twice the area over the longest side is how wide the triangle is at its widest
    longest = sqrt(max((bx - ax)^2 + (by - ay)^2, (qx - bx)^2 + (qy - by)^2, (ax - qx)^2 + (ay - qy)^2))
    abs(area) < longest && abs(dot(normals[t], unit(eye .- corners[3t], normals[t]))) > FACING && push!(thin, t % Int32)
    cover!(which, depth, w, h, t, ia, ib, ic, ax, ay, bx, by, qx, qy, area, nothing)
  end
  # The thin triangles again, half a pixel wider
  @inbounds for t in thin
    ia, ib, ic, ax, ay, bx, by, qx, qy = placed(corners, t, sight, focal, cx, cy)
    area = (bx - ax) * (qy - ay) - (qx - ax) * (by - ay)
    cover!(which, depth, w, h, t, ia, ib, ic, ax, ay, bx, by, qx, qy, area, (corners, sight, focal, cx, cy))
  end
  which
end

"""
Put triangle `t` at each pixel whose middle is in it, where it's nearer the
eye than what's there. With `wider`, put it at the pixels within half a pixel
past its edges instead. There it covers a pixel that shows another triangle
only if it's nearer than that one by more than their depths part in a pixel.
Two faces that meet at an angle are closer than that, half a pixel from where
they meet. Two that lie flat on each other part by nothing, so a thin strip
covers the face that it lies in, or on.
"""
@inline function cover!(which, depth, w, h, t, ia, ib, ic, ax, ay, bx, by, qx, qy, area, wider)
  # The pixels whose middles are in the box round the triangle, or within half a pixel of it
  reach = wider === nothing ? 0.5 : 1.0
  x0, x1 = max(0, ceil(Int, min(ax, bx, qx) - reach)), min(w - 1, floor(Int, max(ax, bx, qx) - 1 + reach))
  y0, y1 = max(0, ceil(Int, min(ay, by, qy) - reach)), min(h - 1, floor(Int, max(ay, by, qy) - 1 + reach))
  (x0 > x1 || y0 > y1) && return
  # How much of each corner a pixel has: three weights that add up to 1. Each
  # changes by a fixed step from a pixel to the next one, and so does the depth.
  k = 1 / area
  ua, va = (by - qy) * k, (qx - bx) * k
  ub, vb = (qy - ay) * k, (ax - qx) * k
  x, y = x0 + 0.5, y0 + 0.5
  wa = ((bx - x) * (qy - y) - (qx - x) * (by - y)) * k
  wb = ((qx - x) * (ay - y) - (ax - x) * (qy - y)) * k
  d = wa * ia + wb * ib + (1 - wa - wb) * ic
  ud, vd = ua * (ia - ic) + ub * (ib - ic), va * (ia - ic) + vb * (ib - ic)
  if wider === nothing
    @inbounds for row in y0:y1
      pa, pb, pd = wa, wb, d
      i = row * w + x0
      for _ in x0:x1
        i += 1
        if pa >= 0 && pb >= 0 && pa + pb <= 1 && pd > depth[i]
          depth[i] = pd
          which[i] = t % Int32
        end
        pa += ua; pb += ub; pd += ud
      end
      wa += va; wb += vb; d += vd
    end
  else
    # How much each weight changes in half a pixel, straight across its edge
    ea, eb, ec = sqrt(ua^2 + va^2) / 2, sqrt(ub^2 + vb^2) / 2, sqrt((ua + ub)^2 + (va + vb)^2) / 2
    # The slope of the triangle that the last pixel showed. The next pixel most often shows the same one.
    other, oud, ovd = Int32(0), 0.0, 0.0
    @inbounds for row in y0:y1
      pa, pb, pd = wa, wb, d
      i = row * w + x0
      for _ in x0:x1
        i += 1
        if !(pa >= 0 && pb >= 0 && pa + pb <= 1) && pa >= -ea && pb >= -eb && pa + pb <= 1 + ec && pd * (1 + TIE) > depth[i]
          s = which[i]
          if s != 0 && s != other
            other = s
            oud, ovd = slope(wider[1], s, wider[2], wider[3], wider[4], wider[5])
          end
          if s == 0 || pd * (1 + TIE) > depth[i] + abs(ud - oud) + abs(vd - ovd)
            depth[i] = pd
            which[i] = t % Int32
          end
        end
        pa += ua; pb += ub; pd += ud
      end
      wa += va; wb += vb; d += vd
    end
  end
  nothing
end

# A picture's colours are a screen's numbers, which aren't amounts of light. Light is added up as amounts.
const LIGHT = Float32[(x = i / 255; x <= 0.04045 ? x / 12.92 : ((x + 0.055) / 1.055)^2.4) for i in 0:255]
const STEPS = 4095
const SCREEN = UInt32[round(UInt32, 255 * (x = i / STEPS; x <= 0.0031308 ? 12.92x : 1.055x^(1 / 2.4) - 0.055)) for i in 0:STEPS]

"A screen's number for an amount of light. Light that's too bright for the screen gets a little less bright, so that it keeps its colour."
shown(x::Float32) = begin
  x = x <= 0.75f0 ? max(x, 0f0) : 1 - 0.25f0 * exp(4 * (0.75f0 - x))
  @inbounds SCREEN[round(Int, x * STEPS)+1]
end

"0xAARRGGBB for the amounts of red, green and blue light `c`"
shown(c::Vec) = 0xff000000 | shown(c[1]) << 16 | shown(c[2]) << 8 | shown(c[3])

"Pixel `i` of a row or a column of `n`, when the picture's edge is `how`: 0 the picture again, 1 its edge goes on, 2 the picture in a mirror"
@inline wrapped(i::Int, n::Int, how::Int) =
  how == 1 ? clamp(i, 0, n - 1) : how == 2 ? (j = mod(i, 2n); j < n ? j : 2n - 1 - j) : mod(i, n)

const BLANK = (255f0, 255f0, 255f0, 255f0)

"""
The picture's red, green, blue and alpha at the place `(u, v)`, each from 0 to
255. `spread` is log2 of how many pixels of the picture, at its full size, go
across one pixel of the view. The size of picture that's read is the one whose
pixels are nearest to the view's.
"""
@inline function sample(t::Texture, paint::GLTF.Paint, u::Float32, v::Float32, spread::Float32)
  (abs(u) < 1f6 && abs(v) < 1f6) || return BLANK   # a place that isn't a number, or is one no picture reaches
  @inbounds begin
    l = t.levels[clamp(round(Int, spread + t.bits), 0, length(t.levels) - 1)+1]
    # The four pixels round the place, each weighed by how near it is
    x, y = u * l.w - 0.5f0, v * l.h - 0.5f0
    x0, y0 = floor(Int, x), floor(Int, y)
    fx, fy = x - x0, y - y0
    xa, xb = wrapped(x0, l.w, paint.across), wrapped(x0 + 1, l.w, paint.across)
    ya, yb = wrapped(y0, l.h, paint.down) * l.w + 1, wrapped(y0 + 1, l.h, paint.down) * l.w + 1
    p, q, r, s = l.pixels[ya+xa], l.pixels[ya+xb], l.pixels[yb+xa], l.pixels[yb+xb]
    wp, wq, wr, ws = (1 - fx) * (1 - fy), fx * (1 - fy), (1 - fx) * fy, fx * fy
    channel(n) = wp * (p >> n & 0xff) + wq * (q >> n & 0xff) + wr * (r >> n & 0xff) + ws * (s >> n & 0xff)
    (channel(0), channel(8), channel(16), channel(24))
  end
end

"The amounts of light that a picture's colour stands for"
@inline light(c::NTuple{4,Float32}) = @inbounds (LIGHT[round(Int, c[1])+1], LIGHT[round(Int, c[2])+1], LIGHT[round(Int, c[3])+1])

# The studio's light, as amounts. 1 is as bright as the screen gets.
const LAMP, FILL = 0.7f0, 0.2f0            # on a surface that faces the big lamp, and one that faces the weaker lamp
const CEILING, FLOOR = 0.36f0, 0.2f0       # on a surface that faces up and one that faces down, from all of the room
const WALL, TOP, GROUND = 0.55f0, 1.0f0, 0.3f0   # how bright the room looks in a mirror: at eye level, overhead and below
const BACK_TOP, BACK_BOTTOM = 0.15f0, 0.3f0      # how bright the wall behind the model is, at the top of the view and at the bottom
const GLARE, LAMP_SIZE = 3.2f0, 0.03f0     # how bright the big lamp looks in a mirror, and how big

"""
How bright the studio looks in a surface that's `rough`. `height` is how far up
the reflected ray points, from -1 to 1. `lamp` is how near it points to the big
lamp: 1 is straight at it. A rough surface sees a wide patch of the room at
once, so the line between wall and floor blurs and the lamp spreads and dims.
"""
@inline studio(height::Float32, lamp::Float32, rough::Float32) = begin
  blur = 0.05f0 + 0.9f0 * rough
  t = clamp(height / blur, -1f0, 1f0)
  up = 0.5f0 + t * (0.75f0 - 0.25f0 * t * t)   # 0 below the line, 1 above it, with a smooth step between
  room = GROUND + (WALL + (TOP - WALL) * max(height, 0f0) - GROUND) * up
  size = LAMP_SIZE + 0.5f0 * rough * rough
  room + GLARE * (LAMP_SIZE / size) * exp((lamp - 1) / size)
end

"""
How much of what it reflects a surface sends to the eye: a share of its own
reflecting colour, and a share that every surface adds at a shallow angle.
`facing` is 1 when the eye looks straight at the surface and 0 when it looks
along it. It's a fit to measured surfaces that games use.
"""
@inline reflected(rough::Float32, facing::Float32) = begin
  r1, r2, r3, r4 = 1 - rough, 0.0425f0 - 0.0275f0 * rough, 1.04f0 - 0.572f0 * rough, 0.022f0 * rough - 0.04f0
  a = min(r1 * r1, exp2(-9.28f0 * facing)) * r1 + r2
  (-1.04f0 * a + r3, 1.04f0 * a + r4)
end

# What's round the model gives the light that falls on a surface, and what the surface reflects. Each is an
# amount of red, green and blue light. `n` is the way the surface faces, and `ray` the way that light comes
# from to reach the eye off it. `shade` is how much of the light from all round reaches the point.

@inline falls_on(::Studio, n::Vec, shade::Float32, up::Vec, lamp::Vec, weak::Vec) = begin
  x = shade * (FLOOR + (CEILING - FLOOR) * (0.5f0 + 0.5f0 * dot(up, n))) + LAMP * max(0f0, dot(n, lamp)) + FILL * max(0f0, dot(n, weak))
  (x, x, x)
end
@inline seen_in(::Studio, ray::Vec, rough::Float32, shade::Float32, up::Vec, lamp::Vec) = (x = shade * studio(dot(up, ray), dot(lamp, ray), rough); (x, x, x))

@inline falls_on(s::Sky, n::Vec, shade::Float32, up::Vec, lamp::Vec, weak::Vec) =
  glimpse(s.falls, n) .* shade .+ s.sunlight .* (SUNLIGHT * max(0f0, dot(n, s.sun)))
@inline seen_in(s::Sky, ray::Vec, rough::Float32, shade::Float32, up::Vec, lamp::Vec) = begin
  # A rough surface reads a smaller, more blurred sky. The Sun spreads and dims in it, as the studio's lamp does.
  blurred = @inbounds s.seen[clamp(round(Int, 8 * sqrt(rough)), 0, length(s.seen) - 1)+1]
  wide = LAMP_SIZE + 0.5f0 * rough * rough
  glimpse(blurred, ray) .* shade .+ s.sunlight .* (SUNLIGHT * GLARE / LAMP * (LAMP_SIZE / wide) * exp((dot(ray, s.sun) - 1) / wide))
end

"""
The colour of a pixel whose surface faces `n`, `at` the point `at`, in the light
of the studio or the sky. `to_eye` is the way from the point to the eye, and
`shade` how much of the light from all round reaches the point.
"""
@inline pixel(around::Union{Studio,Sky}, colour::Vec, metal::Float32, rough::Float32, glow::Vec, shade::Float32,
              shine::Vec, shininess::Float32, n::Vec, to_eye::Vec, at::Vec, up::Vec, lamp::Vec, weak::Vec) = begin
  facing = max(dot(n, to_eye), 1f-3)
  ray = n .* 2facing .- to_eye   # the way that light comes from to reach the eye off the surface
  fallen = falls_on(around, n, shade, up, lamp, weak)
  seen = seen_in(around, ray, rough, shade, up, lamp)
  own, extra = reflected(rough, facing)
  mirror = colour .* metal .+ 0.04f0 * (1 - metal)   # the colour that the surface reflects in
  shown(colour .* (1 - metal) .* fallen .+ (mirror .* own .+ extra) .* seen .+ glow)
end

"""
The colour of a pixel in the light of lamps that are fixed to the model. A
surface shows its own colour in the light that falls on it. It shines where it
reflects a lamp: a smooth one in a small bright spot, a rough one dimly over a
wide patch. The sums are three.js's for its standard material, and for its
Phong material when the part keeps the `shine` of an OBJ file.
"""
@inline function pixel(l::Lit, colour::Vec, metal::Float32, rough::Float32, glow::Vec, shade::Float32,
                       shine::Vec, shininess::Float32, n::Vec, to_eye::Vec, at::Vec, up::Vec, lamp::Vec, weak::Vec)
  lamps = l.lamps
  phong = shininess > 0
  phong && (metal = 0f0)
  own = colour .* (1 - metal) ./ Float32(π)          # the share of the light that falls on it that the surface sends to the eye
  mirror = phong ? shine : colour .* metal .+ 0.04f0 * (1 - metal)    # the colour that it reflects in, looked at straight on
  a = max(rough, 0.0525f0)^2
  a2 = a * a
  nv = max(dot(n, to_eye), 1f-4)
  sky = lamps.ground .+ (lamps.sky .- lamps.ground) .* (0.5f0 + 0.5f0 * dot(n, lamps.up))
  total = (lamps.around .+ sky) .* own .* shade
  @inbounds for k in eachindex(lamps.lamps)
    way, light = lamps.lamps[k]
    nl = dot(n, way)
    nl > 0 || continue
    k == 1 && l.shadows !== nothing && (nl *= sunlit(l.shadows, at, n))
    nl > 0 || continue
    half = unit(way .+ to_eye, n)
    nh, vh = max(dot(n, half), 0f0), max(dot(to_eye, half), 0f0)
    # How much more the surface reflects at a shallow angle, how much of it isn't hidden by its own roughness, and how its bumps face
    edge = exp2((-5.55473f0 * vh - 6.98316f0) * vh)
    fresnel = mirror .+ (1 .- mirror) .* edge
    if phong
      # Phong's spot, as sharp as `shininess`. Phong doesn't work out how much of it the bumps hide. It takes a quarter.
      total = total .+ light .* nl .* (own .+ fresnel .* (0.25f0 * (shininess / 2 + 1) / Float32(π) * nh^shininess))
    else
      hidden = 0.5f0 / max(nl * sqrt(a2 + (1 - a2) * nv * nv) + nv * sqrt(a2 + (1 - a2) * nl * nl), 1f-6)
      spread = a2 / (Float32(π) * (nh * nh * (a2 - 1) + 1)^2)
      total = total .+ light .* nl .* (own .+ fresnel .* (hidden * spread))
    end
  end
  filmic(total .+ glow, lamps.exposure)
end

"""
0xAARRGGBB for the amounts of red, green and blue light `c`, as film shows
them: the curve that three.js calls ACES Filmic. Bright light goes towards
white gradually, and a dark colour gets a little more contrast.
"""
@inline filmic(c::Vec, exposure::Float32) = begin
  r, g, b = c .* (exposure / 0.6f0)
  x = (0.59719f0r + 0.35458f0g + 0.04823f0b, 0.07600f0r + 0.90834f0g + 0.01566f0b, 0.02840f0r + 0.13383f0g + 0.83777f0b)
  y = map(v -> (v * (v + 0.0245786f0) - 0.000090537f0) / (v * (0.983729f0v + 0.4329510f0) + 0.238081f0), x)
  out = (1.60475f0y[1] - 0.53108f0y[2] - 0.07367f0y[3], -0.10208f0y[1] + 1.10813f0y[2] - 0.00605f0y[3],
         -0.00327f0y[1] - 0.07276f0y[2] + 1.07602f0y[3])
  screen(x) = @inbounds SCREEN[round(Int, clamp(x, 0f0, 1f0) * STEPS)+1]
  0xff000000 | screen(out[1]) << 16 | screen(out[2]) << 8 | screen(out[3])
end

const SUNLIGHT = 0.3f0   # how bright a surface that faces the file's light is, for each unit of that light
const SKY_VIEW = 40.0    # degrees of the sky that show behind the model, from the top of the view to the bottom

"Paint the pixels that show no triangle with the studio's grey wall, which is darker at the top"
function behind!(pixels::Vector{UInt32}, which::Vector{Int32}, w::Int, h::Int, ::Studio, sight)
  @inbounds for row in 0:h-1
    wall = BACK_TOP + (BACK_BOTTOM - BACK_TOP) * (row + 0.5f0) / h
    grey = shown((wall, wall, wall))
    for i in row*w+1:row*w+w
      which[i] == 0 && (pixels[i] = grey)
    end
  end
  pixels
end

"""
Paint the pixels that show no triangle with the sky. The sky is far away, so
it doesn't grow with the model: it only turns as the model turns. Its colour is
worked out at every fourth pixel each way, and the pixels between get a mix,
since a sky has no fine detail and there are many pixels.
"""
function behind!(pixels::Vector{UInt32}, which::Vector{Int32}, w::Int, h::Int, sky::Sky, (right, up, near)::NTuple{4,Vec})
  step = 4
  across, down = cld(w, step) + 1, cld(h, step) + 1
  slope = Float32(tand(SKY_VIEW / 2) / (h / 2))   # how far a ray leans for each pixel from the middle of the view
  # The size of picture whose pixels are about as big as the view's
  spread = log2(max(1f0, slope * first(sky.picture.levels).w / Float32(2π))) - sky.picture.bits
  grid = Matrix{Vec}(undef, across, down)
  @inbounds for j in 1:down, i in 1:across
    x, y = ((i - 1) * step - w / 2f0) * slope, (h / 2f0 - (j - 1) * step) * slope
    grid[i, j] = sky_colour(sky.picture, unit(right .* x .+ up .* y .- near), spread)
  end
  @inbounds for row in 0:h-1
    y = (row + 0.5f0) / step
    j = floor(Int, y)
    fy = y - j
    for col in 0:w-1
      which[row*w+col+1] == 0 || continue
      x = (col + 0.5f0) / step
      i = floor(Int, x)
      fx = x - i
      c = grid[i+1, j+1] .* ((1 - fx) * (1 - fy)) .+ grid[i+2, j+1] .* (fx * (1 - fy)) .+ grid[i+1, j+2] .* ((1 - fx) * fy) .+ grid[i+2, j+2] .* (fx * fy)
      pixels[row*w+col+1] = shown(c)
    end
  end
  pixels
end

"The way a corner faces, turned to the side `flat` that its triangle shows. A corner that the file says nothing of faces as the triangle does."
@inline side(n::Vec, flat::Vec) = n == (0f0, 0f0, 0f0) ? flat : dot(n, flat) < 0 ? .-n : n

"`n` with a length of 1, or `other` if it has no length"
@inline unit(n::Vec, other::Vec) = (len = dot(n, n); len > 1f-12 ? n ./ sqrt(len) : other)

"""
Work out the light at each pixel in `rows` that `see!` found a triangle for.
`around` is what's round the model: a studio, or the sky of its file.
"""
function shade!(pixels::Vector{UInt32}, which::Vector{Int32}, w::Int, rows::UnitRange{Int}, mesh::Mesh, look::Look, around,
                (right, up, near, eye)::NTuple{4,Vec}, focal::Float32, cx::Float32, cy::Float32)
  corners = mesh.corners
  ez, ex, ey = dot(near, eye), dot(right, eye), dot(up, eye)
  towards(l) = right .* l[1] .+ up .* l[2] .+ near .* l[3]
  lamp, weak = towards(KEY_LIGHT), towards(FILL_LIGHT)
  curved, placed, tinted = !isempty(look.normals), !isempty(look.places), !isempty(look.tints)
  none = (0f0, 0f0, 0f0)
  # What's known of the last pixel's triangle. The next pixel most often shows the same one.
  before = Int32(0)
  a = b = c = na = nb = nc = flat = ta = tb = tc = along = down = none
  ua = ub = uc = (0f0, 0f0)
  ia = ib = ic = ax = ay = bx = by = qx = qy = k = spread = 0f0
  # For a triangle that's partly behind the eye: its sides from its first corner, and the way it faces, all in 64
  # bits, since a long thin triangle's sides point almost the same way. And how big it is.
  cut = false
  e1 = e2 = facing = (0.0, 0.0, 0.0)
  inside = 0.0
  big = det = 0f0
  m = look.materials[1]
  @inbounds for row in rows, col in 0:w-1
    i = row * w + col + 1
    t = which[i]
    t == 0 && continue
    if t != before
      before = t
      a, b, c = corners[3t-2], corners[3t-1], corners[3t]
      ia, ib, ic = 1 / (ez - dot(near, a)), 1 / (ez - dot(near, b)), 1 / (ez - dot(near, c))
      ax, ay = cx + focal * (dot(right, a) - ex) * ia, cy - focal * (dot(up, a) - ey) * ia
      bx, by = cx + focal * (dot(right, b) - ex) * ib, cy - focal * (dot(up, b) - ey) * ib
      qx, qy = cx + focal * (dot(right, c) - ex) * ic, cy - focal * (dot(up, c) - ey) * ic
      # A corner behind the eye shows nowhere. Then a pixel's share of each corner is found on the triangle itself.
      cut = min(ez - dot(near, a), ez - dot(near, b), ez - dot(near, c)) < NEAR
      if cut
        e1, e2 = Float64.(b) .- a, Float64.(c) .- a
        facing = cross(e1, e2)
        inside = 1 / dot(facing, facing)
        big = Float32(sqrt(dot(facing, facing)))
      end
      area = (bx - ax) * (qy - ay) - (qx - ax) * (by - ay)
      # `see!` finds a triangle in 64 bits. One that's only a line in the view can have no area here, in 32. Then
      # its last corner stands for all of it.
      k = 1 / area
      isfinite(k) || (k = 0f0)
      # A face is lit on the side that the eye sees, whichever way the file says it points
      flat = mesh.normals[t]
      dot(flat, eye .- a) < 0 && (flat = .-flat)
      na = nb = nc = flat
      curved && ((na, nb, nc) = (side(look.normals[3t-2], flat), side(look.normals[3t-1], flat), side(look.normals[3t], flat)))
      m = look.materials[look.made_of[t]]
      tinted && ((ta, tb, tc) = (look.tints[3t-2], look.tints[3t-1], look.tints[3t]))
      along = none
      if placed
        ua, ub, uc = look.places[3t-2], look.places[3t-1], look.places[3t]
        du1, dv1, du2, dv2 = ub[1] - ua[1], ub[2] - ua[2], uc[1] - ua[1], uc[2] - ua[2]
        det = du1 * dv2 - du2 * dv1
        # How much of a picture the triangle holds, against how many pixels of the view it covers
        spread = det != 0 && k != 0 ? log2(abs(det * k)) / 2 : -100f0
        isfinite(spread) || (spread = -100f0)
        if m.bumps.image != 0 && det != 0
          # The ways across and down the picture, as they lie on the triangle
          e1, e2 = b .- a, c .- a
          along, down = (e1 .* dv2 .- e2 .* dv1) ./ det, (e2 .* du1 .- e1 .* du2) ./ det
        end
      end
    end
    # How much of each corner the pixel has. A far corner covers less of the view, so its share is scaled up.
    x, y = col + 0.5f0, row + 0.5f0
    wa = ((bx - x) * (qy - y) - (qx - x) * (by - y)) * k
    wb = ((qx - x) * (ay - y) - (ax - x) * (qy - y)) * k
    pa, pb, pc = wa * ia, wb * ib, (1 - wa - wb) * ic
    s = 1 / (pa + pb + pc)
    # Beside a triangle that's thinner than a pixel the shares can run past any number. Then its last corner stands for it.
    isfinite(s) || ((pa, pb, pc, s) = (0f0, 0f0, ic, 1 / ic))
    la, lb, lc = pa * s, pb * s, pc * s
    if cut
      # Where the pixel's line of sight meets the triangle, and how much of each corner that point has
      ray = Float64.(right) .* ((x - cx) / focal) .+ Float64.(up) .* ((cy - y) / focal) .- near
      toward = dot(facing, ray)
      off = abs(toward) > 1e-12 ? ray .* (dot(facing, Float64.(a) .- eye) / toward) .+ eye .- a : (0.0, 0.0, 0.0)
      lb, lc = Float32(clamp(dot(cross(off, e2), facing) * inside, 0, 1)), Float32(clamp(dot(cross(e1, off), facing) * inside, 0, 1))
      lb + lc > 1 && ((lb, lc) = (lb, lc) ./ (lb + lc))
      la = 1 - lb - lc
      hit = a .+ (b .- a) .* lb .+ (c .- a) .* lc
      # How much of a picture shows across the pixel, which is as wide on the triangle as it's far from the eye
      if placed
        far = max(dot(near, eye .- hit), NEAR)
        slant = max(abs(dot(flat, unit(eye .- hit, near))), 0.05f0)
        spread = det != 0 && big > 0 ? log2(abs(det) / big * far * far / (focal * focal * slant)) / 2 : -100f0
        isfinite(spread) || (spread = -100f0)
      end
    end
    at = a .* la .+ b .* lb .+ c .* lc
    n = unit(na .* la .+ nb .* lb .+ nc .* lc, flat)
    colour, metal, rough, glow, shade = m.colour, m.metal, m.rough, m.glow, 1f0
    tinted && (colour = colour .* (ta .* la .+ tb .* lb .+ tc .* lc))
    if placed
      u, v = ua[1] * la + ub[1] * lb + uc[1] * lc, ua[2] * la + ub[2] * lb + uc[2] * lc
      m.base.image != 0 && (colour = colour .* light(sample(look.textures[m.base.image], m.base, u, v, spread)))
      if m.surface.image != 0
        p = sample(look.textures[m.surface.image], m.surface, u, v, spread)
        rough, metal = rough * p[2] / 255, metal * p[3] / 255
      end
      m.shade.image != 0 && (shade = 1 + m.shading * (sample(look.textures[m.shade.image], m.shade, u, v, spread)[1] / 255 - 1))
      m.glowing.image != 0 && (glow = glow .* light(sample(look.textures[m.glowing.image], m.glowing, u, v, spread)))
      if along != none
        # The picture says which way the point faces, measured along the picture, down it and out of the surface
        p = sample(look.textures[m.bumps.image], m.bumps, u, v, spread)
        across = unit(along .- n .* dot(n, along), none)
        if across != none
          # A picture's green is how far the point leans up the picture, and `down` is the way down it
          over = cross(n, across)
          dot(over, down) > 0 && (over = .-over)
          tx, ty, tz = (p[1] / 127.5f0 - 1) * m.bumpy, (p[2] / 127.5f0 - 1) * m.bumpy, p[3] / 127.5f0 - 1
          n = unit(across .* tx .+ over .* ty .+ n .* tz, n)
        end
      end
    end
    rough, metal = clamp(rough, 0.04f0, 1f0), clamp(metal, 0f0, 1f0)
    # Where the pixel's line of sight meets the triangle's plane. Beside a triangle that's thinner than a pixel,
    # the shares of its corners can put `at` far off, but this point stays beside the triangle.
    sightline = right .* ((x - cx) / focal) .+ up .* ((cy - y) / focal) .- near
    across = dot(flat, sightline)
    on = abs(across) > 1f-6 ? eye .+ sightline .* (dot(flat, a .- eye) / across) : at
    pixels[i] = pixel(around, colour, metal, rough, glow, shade, m.shine, m.shininess, n, unit(eye .- on, near), on, up, lamp, weak)
  end
  pixels
end

"""
Draw `mesh`, which has materials, as `render!` draws one that has none. It
stands in the light of `lamps` if they're given, unless its file has a sky.
`caster` is the model whose shadows fall in their light: the full model, when
`mesh` is its rougher copy.
"""
render!(p::Picture, w::Int, h::Int, mesh::Mesh, look::Look, sight, focal::Float32, cx::Float32, cy::Float32;
        lamps::Union{Nothing,Lamps}=nothing, caster::Mesh=mesh) = begin
  length(p.which) == w * h || (p.which = Vector{Int32}(undef, w * h))
  see!(p.which, p.depth, w, h, mesh, sight, focal, cx, cy)
  around = look.sky !== nothing ? look.sky : lamps === nothing ? Studio() : Lit(lamps, shadows!(p, caster, lamps))
  light!(p.pixels, p.which, w, h, mesh, look, around, sight, focal, cx, cy)
end

"The shadows that `mesh` casts in the light of the first of `lamps`. They're kept, since they change only when the model does."
shadows!(p::Picture, mesh::Mesh, lamps::Lamps) = begin
  isempty(lamps.lamps) && return nothing
  way = first(lamps.lamps)[1]
  p.shadows isa Tuple && p.shadows[1] === mesh && p.shadows[2] == way && return p.shadows[3]
  s = Shadows(mesh, way)
  p.shadows = (mesh, way, s)
  s
end

"Leave the pixels that show no triangle clear, so that what's under the viewer shows there"
behind!(pixels::Vector{UInt32}, which::Vector{Int32}, w::Int, h::Int, ::Lit, sight) = begin
  @inbounds for i in eachindex(pixels)
    which[i] == 0 && (pixels[i] = 0x00000000)
  end
  pixels
end

"Give each pixel its colour: the model's where `see!` found a triangle, and what's behind the model where it found none"
light!(pixels, which, w, h, mesh, look, around, sight, focal, cx, cy) = begin
  shade!(pixels, which, w, 0:h-1, mesh, look, around, sight, focal, cx, cy)
  behind!(pixels, which, w, h, around, sight)
end

"How many of the screen's pixels a px is wide on the canvas `ctx`"
density(ctx) = begin
  m = Ref(Skia.sk_matrix_t(1f0, 0f0, 0f0, 0f0, 1f0, 0f0, 0f0, 0f0, 1f0))
  Skia.sk_canvas_get_total_matrix(ctx, m)
  sqrt(abs(m[].scaleX * m[].scaleY - m[].skewX * m[].skewY))
end

const smooth = Skia.sk_sampling_options_t(0, false, Skia.sk_cubic_resampler_t(0f0, 0f0),
                                          Skia.SK_FILTER_MODE_LINEAR, Skia.SK_MIPMAP_MODE_NONE)

# --- the parts that are lit ----------------------------------------------------

const GLOW_FILL, GLOW_EDGE = 0.3f0, 0.9f0       # how much of the accent colour shows over a lit part, and along its edge
const HIDDEN_FILL, HIDDEN_EDGE = 0.14f0, 0.5f0   # the same, where something is in front of the lit part
const GLOW_LINE = 1.5                           # how many px wide the line along a lit part's edge is

"A pixel of `colour` that lets 1 - `alpha` of what's under it show, as Skia takes it: 0xAARRGGBB, each colour times the alpha"
premultiplied(colour::RGB{Float32}, alpha::Float32) =
  round(UInt32, 255alpha) << 24 | round(UInt32, 255alpha * colour.r) << 16 |
  round(UInt32, 255alpha * colour.g) << 8 | round(UInt32, 255alpha * colour.b)

"""
Which of the nodes of `look` are lit: those that the function `lights` is
true for. Nothing when none are. A model can be lit only when its file says which
node each triangle is part of.
"""
lit_nodes(lights, look) = begin
  (lights === nothing || look === nothing || isempty(look.from)) && return nothing
  on = BitVector(lights(n)::Bool for n in look.nodes)
  any(on) ? on : nothing
end

"The triangles of `mesh` that are parts of the `lit` nodes, as a mesh of their own"
lit_part(mesh::Mesh, lit::BitVector) = begin
  from = mesh.look.from
  kept = [t for t in eachindex(mesh.normals) if lit[from[t]]]
  Mesh([mesh.corners[3t+k] for t in kept for k in -2:0], mesh.normals[kept], mesh.size)
end

"Where `mesh` would show in a picture `w` pixels wide and `h` tall, if nothing were in front of it: true at each such pixel"
alone(mesh::Mesh, w::Int, h::Int, sight, focal::Float32, cx::Float32, cy::Float32) =
  see!(Vector{Int32}(undef, w * h), Vector{Float32}(undef, w * h), w, h, mesh, sight, focal, cx, cy) .!= 0

"""
The pixels to draw over a picture `w` pixels wide and `h` tall: `colour` over
each pixel where a part of a `lit` node is, and nothing over the rest. The
model shows through it. `which` gives the triangle that the picture shows at
each pixel, and `behind` is true where a lit part would show if nothing were
in front of it. So a part that's behind another one shows too, but fainter,
and you can find it however the model is turned. Along the edge of the lit
parts, `edge` pixels wide, the colour is stronger, so that a small part
stands out too.
"""
glow(which::Vector{Int32}, behind::BitVector, w::Int, h::Int, lit::BitVector, from::Vector{Int32}, colour::RGB{Float32}, edge::Int) = begin
  seen, inside = BitVector(undef, w * h), copy(behind)
  @inbounds for i in 1:w*h
    t = which[i]
    seen[i] = t > 0 && lit[from[t]]
    inside[i] |= seen[i]
  end
  fills = (premultiplied(colour, GLOW_FILL), premultiplied(colour, HIDDEN_FILL))
  lines = (premultiplied(colour, GLOW_EDGE), premultiplied(colour, HIDDEN_EDGE))
  pixels = zeros(UInt32, w * h)
  @inbounds for row in 0:h-1, col in 0:w-1
    i = row * w + col + 1
    inside[i] || continue
    # A pixel of the edge has one that isn't part of the lit parts `edge` pixels away. The edge of the view isn't the part's edge.
    out = (col >= edge && !inside[i-edge]) || (col < w - edge && !inside[i+edge]) ||
          (row >= edge && !inside[i-edge*w]) || (row < h - edge && !inside[i+edge*w])
    pixels[i] = (out ? lines : fills)[seen[i] ? 1 : 2]
  end
  pixels
end

"Make `p.glow` from `pixels`, which are as many as the picture's and in its form"
glow!(p::Picture, w::Int, h::Int, pixels::Vector{UInt32}) = begin
  info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_BGRA_8888, Skia.SK_ALPHA_TYPE_PREMUL, w, h))
  GC.@preserve info pixels begin
    data = Skia.sk_data_new_with_copy(pointer(pixels), UInt64(4w * h))
    p.glow = Skia.sk_image_new_raster_data(info, data, Csize_t(4w))
    Skia.sk_data_unref(data)
  end
  p
end

# --- the component -------------------------------------------------------------

const SMALLEST, BIGGEST = 0.4, 60.0

@def mutable struct STLViewer <: SemanticUI
  path::String = ""
  turn::Float64 = 35.0                # degrees round the model's upright axis (for level views and code that sets it)
  tilt::Float64 = 22.0                # degrees the eye is above the model (for level views and code that sets it)
  orient::Union{Nothing,Quat} = nothing   # unit quaternion of the eye's orientation; nothing until first read, when it's made from turn and tilt
  zoom::Float64 = 1.0                 # the eye is HOME ÷ zoom from `focus`. At 1, with `focus` the model's middle, the whole model fits in the view however it's turned.
  focus::Vec = (0f0, 0f0, 0f0)        # the point of the model that the eye looks at, which shows in the middle of the view
  height::px = 340px                  # of the view. The viewer is as wide as it's given room for.
  color::Colorant = colorant"rgb(132,160,196)"
  fill::Bool = false                  # it takes all the room that it's given and has no frame, for when it's all that a window shows
  given::Bool = false                 # its model was given with `show!`, and isn't read from the file at `path`
  foot::Bool = true                   # the line under the model shows, with the file's name, the count of triangles and the size
  lit::Any = nothing                  # a function of a glTF file's node, as its JSON gives it: true for each node whose parts show in the accent colour
  pick::Any = nothing                 # a function that a left click gives the node of the part it's on, or nothing. While it's set, the right button turns the model.
  lamps::Union{Nothing,Lamps} = nothing   # lamps fixed to the model, in place of the studio, for a model with materials
  # What it remembers between frames
  model::Any = nothing                # the Mesh of the file, or a sentence that says why there isn't one
  rough::Any = nothing                # a Mesh with fewer triangles to draw while a big model turns, or nothing for a small one
  moved::Float64 = 0.0                # when it was last turned or made bigger or smaller
  home::Any = nothing                 # the turn, tilt and zoom it was made with, which two clicks put back
  read::Float64 = -1.0                # when the file had last changed, the last time it was read
  grab::Any = nothing                 # where the mouse was on the last move of a drag
  pivot::Vec = (0f0, 0f0, 0f0)        # the point of the model that a drag turns it round, or moves across the view
  anchor::Any = nothing               # where the mouse was at the last zoom, how the model was turned and how big, and the part under the mouse
  clicked::Float64 = 0.0              # when it was last clicked, to tell a double click
  moves::Vector{NTuple{3,Float64}} = NTuple{3,Float64}[]   # the last moves of a drag: when each was, and how many px right and down the mouse went
  pans::Bool = false                  # the drag moves the model across the view, and doesn't turn it
  coast::NTuple{2,Float64} = (0.0, 0.0)   # px a second, right and down, that a drag still goes on at after it let go of the model
  coasted::Float64 = 0.0              # when the coast last moved the model
  coasted_to::Any = nothing           # where the coast left the model, so that code which moves it stops the coast
  picture::Picture = Picture()
  drawers::IdDict{Any,STLGL.Drawer} = IdDict{Any,STLGL.Drawer}()   # GPU drawers per OpenGL context
  kept::Bool = false                  # true once finalizer is registered to free GPU drawers
  last_gl::Any = nothing              # (ctx, drawer, orient, zoom, focus, w, h) for GPU depth picking
  on_gpu::Bool = false                # true when drawing on the graphics card (full res while orbiting)
end

"The unit quaternion of `v`'s eye orientation, made from `v.turn` and `v.tilt` on first use"
orient_of(v::STLViewer)::Quat = begin
  q = getfield(v, :orient)
  q === nothing || return q
  q = orient(getfield(v, :turn), getfield(v, :tilt))
  setfield!(v, :orient, q)
  q
end

Base.setproperty!(v::STLViewer, ::Field{:turn}, x) = begin
  t = Float64(x)
  setfield!(v, :turn, t)
  setfield!(v, :orient, orient(t, getfield(v, :tilt)))
  t
end

Base.setproperty!(v::STLViewer, ::Field{:tilt}, x) = begin
  t = Float64(x)
  setfield!(v, :tilt, t)
  setfield!(v, :orient, orient(getfield(v, :turn), t))
  t
end

Base.setproperty!(v::STLViewer, ::Field{:orient}, q::Quat) = begin
  u = qnorm(q)
  setfield!(v, :orient, u)
  turn, tilt = angles(u, getfield(v, :turn))
  setfield!(v, :turn, turn)
  setfield!(v, :tilt, tilt)
  u
end

# --- OpenGL context & GPU drawer lifecycle -------------------------------------

const CGL = "/System/Library/Frameworks/OpenGL.framework/OpenGL"
current_context() = Sys.isapple() ? ccall((:CGLGetCurrentContext, CGL), Ptr{Cvoid}, ()) : C_NULL
use_context(c) = Sys.isapple() ? ccall((:CGLSetCurrentContext, CGL), Int32, (Ptr{Cvoid},), c) : Int32(0)

"Run `f` with the OpenGL context `c` as the current one, then restore the previous one"
within(f, c) = begin
  was = current_context()
  was == c || use_context(c)
  try
    f()
  finally
    was == c || use_context(was)
  end
end

const GL_GONE = Tuple{Any,STLGL.Drawer}[]
const GL_GOING = Threads.SpinLock()
const GL_BIGGEST = 8192

gone!(v::STLViewer) = (lock(GL_GOING); for (k, d) in v.drawers; push!(GL_GONE, (k, d)) end; unlock(GL_GOING))
alive(key) = key === :own || any(g -> g === key, values(gpus))

sweep!(key) = begin
  lock(GL_GOING)
  mine = [d for (k, d) in GL_GONE if k === key]
  filter!(((k, _),) -> k !== key && alive(k), GL_GONE)
  unlock(GL_GOING)
  foreach(STLGL.free!, mine)
end

drawer!(v::STLViewer, key) = begin
  filter!(((k, _),) -> alive(k), v.drawers)
  v.kept || (finalizer(gone!, v); v.kept = true)
  get!(STLGL.Drawer, v.drawers, key)
end

"How the window of canvas `ctx` draws on the graphics card with OpenGL, or nothing when it draws with the CPU or Metal"
gpu_of(ctx) = begin
  surface = Skia.sk_canvas_get_surface(ctx)
  surface == C_NULL && return nothing
  for g in values(gpus); g.backend === :gl && g.surface == surface && return g end
  nothing
end

"Draw `v`'s model into the window's OpenGL context and wrap the FBO as a zero-copy Skia GPU image"
on_card(v::STLViewer, g, t, w::Int, h::Int, detail::Real) = begin
  ctx = current_context()
  sweep!(g)
  d = drawer!(v, g)
  mesh = v.model::Mesh
  look = mesh.look
  colour = look === nothing ? convert(RGB{Float32}, v.color) : RGB{Float32}(0, 0, 0)
  lit = lit_nodes(v.lit, look)
  lit_ids = lit === nothing ? nothing : findall(lit)
  accent = convert(RGB{Float32}, t.accent)
  edge = max(1, round(Int, GLOW_LINE * detail))
  q = orient_of(v)
  of = (mesh, q, v.zoom, v.focus, colour, v.lamps, w, h, lit_ids, accent, edge)
  changed = d.of != of || d.size != (w, h)
  if changed
    focal = Float32(lens(min(w, h)))
    eye = eye_of(v)
    STLGL.render!(d, w, h, mesh, eye, focal, (colour.r, colour.g, colour.b), v.lamps,
                  KEY_LIGHT, FILL_LIGHT, SKY_VIEW, lit_ids, (accent.r, accent.g, accent.b), edge, of)
    Skia.gr_direct_context_reset(g.context)
  end
  v.last_gl = (ctx, d, q, v.zoom, v.focus, w, h)
  info = Ref(Skia.gr_gl_framebufferinfo_t(d.one, 0x8058, false))   # 0x8058 is GL_RGBA8
  target = Skia.gr_backendrendertarget_new_gl(Cint(w), Cint(h), Cint(0), Cint(0), info)
  surface = Skia.sk_surface_new_backend_render_target(g.context, target, Skia.GR_SURFACE_ORIGIN_BOTTOM_LEFT,
                                                       Skia.SK_COLOR_TYPE_RGBA_8888, srgb[], C_NULL)
  if surface == C_NULL
    surface = Skia.sk_surface_new_backend_render_target(g.context, target, Skia.GR_SURFACE_ORIGIN_BOTTOM_LEFT,
                                                         Skia.SK_COLOR_TYPE_RGBA_8888, C_NULL, C_NULL)
  end
  image = surface == C_NULL ? C_NULL : Skia.sk_surface_make_image_snapshot(surface)
  surface == C_NULL || Skia.sk_surface_unref(surface)
  Skia.gr_backendrendertarget_delete(target)
  image
end

blit!(ctx, ui::ConcreteRect, area, v::STLViewer, w::Int, h::Int, image, glow=C_NULL) = begin
  from = Ref(Skia.sk_rect_t(0f0, 0f0, Float32(w), Float32(h)))
  to = Ref(Skia.sk_rect_t(flt(area.left), flt(area.top), flt(area.left + area.width), flt(area.top + area.height)))
  inset, corner = v.fill ? (0px, 0px) : (1px, 7px)
  edge = Ref(Skia.sk_rect_t(flt(ui.left + inset), flt(ui.top + inset), flt(ui.left + ui.width - inset), flt(ui.top + ui.height - inset)))
  clip = Skia.sk_path_new()
  Skia.sk_path_add_rounded_rect(clip, edge, flt(corner), flt(corner), Skia.SK_PATH_DIRECTION_CW)
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  Skia.sk_canvas_save(ctx)
  Skia.sk_canvas_clip_path_with_operation(ctx, clip, Skia.SK_CLIP_OP_INTERSECT, true)
  Skia.sk_canvas_draw_image_rect(ctx, image, from, to, Ref(smooth), paint, Skia.SRC_RECT_CONSTRAINT_FAST)
  glow == C_NULL || Skia.sk_canvas_draw_image_rect(ctx, glow, from, to, Ref(smooth), paint, Skia.SRC_RECT_CONSTRAINT_FAST)
  Skia.sk_canvas_restore(ctx)
  Skia.sk_paint_delete(paint)
  Skia.sk_path_delete(clip)
  nothing
end

"`STLViewer(\"part.stl\")` shows the model in that file. A path that isn't absolute starts from the folder that Julia is in now."
STLViewer(path::AbstractString; kwargs...) = STLViewer(; path=abspath(path), kwargs...)

"Read the file, if it hasn't been read or has changed since"
load!(v::STLViewer) = begin
  v.given && return v.model
  changed = mtime(v.path)
  v.model !== nothing && changed == v.read && return v.model
  v.read = changed
  v.model = read_model(v.path)
  v.rough = nothing
  v.model
end

"""
Show the model that `bytes` holds, as a .glb file has them, in place of the
model that `v` shows. This is for a model that code makes: the viewer reads no
file, and `v.path` is only the name under the view. The model stays turned as
it was, and as big. Call it again when the code makes the model again, as a
number that it's made from changes. The pictures that the last model had too
aren't read again, so that takes little time.
"""
show!(v::STLViewer, bytes::Vector{UInt8}) = begin
  v.given = true
  v.model = read_gltf(bytes, v.model)
  v.rough = nothing
  # A model with materials is drawn with fewer pixels for a moment on CPU, so one that changes with each step of a drag keeps up
  moved!(v)
end

const SETTLE = 0.2   # seconds after a model last moved until it's drawn in full

"Did the model move a moment ago?"
moving(v::STLViewer) = time() - v.moved < SETTLE
"Is a big model still moving on CPU? Its rougher copy is drawn while it is."
turning(v::STLViewer) = !v.on_gpu && v.model isa Mesh && triangles(v.model) > MOST && moving(v)
"Is a model with materials still moving on CPU? It's drawn with fewer pixels while it is, since each pixel takes more work."
sketched(v::STLViewer) = !v.on_gpu && v.model isa Mesh && v.model.look !== nothing && moving(v)

# The most pixels that a model with materials is drawn with: when it's still, and while it moves
const FINE, QUICK = 4_000_000, 600_000
"Note that the model moved just now"
moved!(v::STLViewer) = (v.moved = time(); v)

"A count with a comma between each three digits, like 12,480"
commas(n::Integer) = replace(string(n), r"(?<=\d)(?=(\d{3})+$)" => ",")
"A length with no more digits than it needs to tell it from one that's a little different"
short(x) = x >= 100 ? string(round(Int, x)) : string(round(x, sigdigits=3))

"What the line under the view says of the model: how many triangles it has, and how wide, deep and tall it is"
about(m::Mesh) = "$(commas(triangles(m))) triangle$(triangles(m) == 1 ? "" : "s")  ·  $(join(short.(m.size), " × "))"
about(::Any) = ""

describe(v::STLViewer) = begin
  t, k = theme(v), scale(theme(v))
  model = load!(v)
  if v.home === nothing
    # A file with a camera starts as the camera sees it, unless the viewer was made with a view of its own
    model isa Mesh && model.seen !== nothing && getfield(v, :orient) === nothing && (v.turn, v.tilt, v.zoom) == (35.0, 22.0, 1.0) && ((v.turn, v.tilt, v.zoom) = model.seen)
    v.home = (orient_of(v), v.turn, v.tilt, v.zoom, v.focus)
  end
  # A model that has just stopped needs one more frame, to draw it in full
  (turning(v) || sketched(v)) && redraw_in!(v, SETTLE / 2)
  grow = GrowType.Grow
  # One that fills its room has no line round it and no round corners, since the window's edges are its edges
  frame = v.fill ? (height(grow=grow),) : (radius(8px), border(1px, :solid, t.line))
  Column(width(grow=grow), frame..., background(t.surface), clip=true,
    Box(width(grow=grow), v.fill ? height(grow=grow) : height(v.height), padding(16px),
      (model isa Mesh ? () : (Text(String(model), size=sized(12pt, t), color=t.dim),))...),
    (v.foot ? (Row(width(grow=grow), padding(12px, 7px), child_gap=12px, background(t.hover), (v.fill ? () : (radius(0px, 7px),))...,
      Text(basename(v.path), size=sized(12pt, t), color=t.text, wrap=WrapMode.none),
      Box(width(grow=grow)),
      Text(about(model), size=sized(12pt, t), color=t.dim, wrap=WrapMode.none)),) : ())...)
end

draw(ctx, size, ui::ConcreteRect, v::STLViewer) = begin
  v.model isa Mesh || return
  # A model that a drag let go of still moves. Its move is a step in the drawing, since a frame
  # can use the layout from before and leave `describe` out.
  coast!(v, time())
  t = theme(v)
  area = ui.children[1]
  k = density(ctx)
  g = gpu_of(ctx)
  if g !== nothing
    gw = min(round(Int, area.width.value * k), GL_BIGGEST)
    gh = min(round(Int, area.height.value * k), GL_BIGGEST)
    (gw < 1 || gh < 1) && return
    image = try
      on_card(v, g, t, gw, gh, k)
    catch err
      @warn "STLViewer GPU render failed, falling back to CPU" exception=(err, catch_backtrace())
      C_NULL
    end
    if image != C_NULL
      v.on_gpu = true
      blit!(ctx, ui, area, v, gw, gh, image)
      Skia.sk_image_unref(image)
      return
    end
  end
  v.on_gpu = false
  v.last_gl = nothing
  mesh = if turning(v)
    v.rough === nothing && (v.rough = rough(v.model))
    v.rough
  else
    v.model
  end
  # Four samples across each px on a screen with 2 pixels to the px, so that
  # the model's edges are smooth. Never fewer than 2, for a canvas like a PDF's.
  detail = clamp(2k, 2, 4)
  look = mesh.look
  look === nothing || (detail = min(detail, sqrt((sketched(v) ? QUICK : FINE) / max(1, area.width.value * area.height.value))))
  w, h = round(Int, area.width.value * detail), round(Int, area.height.value * detail)
  (w < 1 || h < 1) && return
  p = v.picture
  # A model with materials has its own colours
  colour = look === nothing ? convert(RGB{Float32}, v.color) : RGB{Float32}(0, 0, 0)
  of = (mesh, orient_of(v), v.zoom, v.focus, colour, v.lamps, w, h)
  focal, cx, cy = Float32(lens(min(w, h))), Float32(w / 2), Float32(h / 2)
  eye = eye_of(v)
  if p.of != of
    length(p.pixels) == w * h || (p.pixels = Vector{UInt32}(undef, w * h); p.depth = Vector{Float32}(undef, w * h))
    if look === nothing
      render!(p.pixels, p.depth, w, h, mesh, eye, focal, cx, cy, (colour.r, colour.g, colour.b))
    else
      render!(p, w, h, mesh, look, eye, focal, cx, cy; lamps=v.lamps, caster=v.model)
    end
    release!(p)
    info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_BGRA_8888, Skia.SK_ALPHA_TYPE_PREMUL, w, h))
    pixels = p.pixels
    GC.@preserve info pixels begin
      data = Skia.sk_data_new_with_copy(pointer(pixels), UInt64(4w * h))
      p.image = Skia.sk_image_new_raster_data(info, data, Csize_t(4w))
      Skia.sk_data_unref(data)
    end
    p.of = of
  end
  p.image == C_NULL && return
  # The parts that are lit. Their colour is made again only when they change, or the picture does.
  lit = lit_nodes(v.lit, look)
  if lit === nothing || length(p.which) != w * h
    p.glow == C_NULL || unlit!(p)
  else
    accent = convert(RGB{Float32}, t.accent)
    glow_of = (p.of, findall(lit), accent)
    if p.glow_of != glow_of
      unlit!(p)
      behind = alone(lit_part(mesh, lit), w, h, eye, focal, cx, cy)
      glow!(p, w, h, glow(p.which, behind, w, h, lit, look.from, accent, max(1, round(Int, GLOW_LINE * detail))))
      p.glow_of = glow_of
    end
  end
  blit!(ctx, ui, area, v, w, h, p.image, p.glow)
end

# --- where a point of the model shows ------------------------------------------
#
# The eye looks at the point `focus` of the model, which shows in the middle of
# the view, and it's HOME ÷ `zoom` away from it. When the model grows, the eye
# goes towards the part under the mouse, so that part stays under the mouse.
# When the model turns, the eye goes round the part that it turns round, as far
# from it as it was, so that part stays where it shows. When the model is moved
# across the view, the eye moves across, so the part that was pressed stays
# under the mouse.

"The part of the viewer that shows the model, or nothing before the viewer is first drawn"
stage(v::STLViewer) = (r = rect(v); r === nothing || isempty(r.children) ? nothing : r.children[1])

"How many px from the middle of the view the point `at` of a window is: right of it, and below it"
from_middle(area, at) = ((at[1] - area.left - area.width / 2).value, (at[2] - area.top - area.height / 2).value)

"How many px the view `area` is across its short side"
breadth(area) = min(area.width.value, area.height.value)

"The eye of `v`: its three axes and where it is, all in the model's space"
eye_of(v::STLViewer) = begin
  right, up, near = sight(orient_of(v))
  (right, up, near, v.focus .+ near .* Float32(HOME / v.zoom))
end

"How many px from the middle of the view the point `p` of the model shows"
place(v::STLViewer, area, p::Vec) = begin
  right, up, near, eye = eye_of(v)
  k = lens(breadth(area)) / Float64(dot(near, eye .- p))
  (k * dot(right, p .- eye), -k * dot(up, p .- eye))
end

"""
Put the eye at `eye`, with the axes of `v`. The point it looks at is as far in
front of it as `zoom` says.
"""
put_eye!(v::STLViewer, eye::Vec) = begin
  _, _, near = sight(orient_of(v))
  v.focus = eye .- near .* Float32(HOME / v.zoom)
  v
end

"""
Make the model, as it's turned now, as big as it can be in a view `w` by `h`
px, and put it in the middle. `insets` are how many px of the view's top,
right, bottom and left something else covers. The model fits in the rest,
with `margin` px round it. A model that isn't read yet fits its ball.

A zoom of 1 fits the ball round the model, which is far bigger than a flat
model. So this goes by the corners themselves. A corner shows in the room
while the eye is on the right side of two flat walls that the corner gives,
one for each side of the room, across and up. So the nearest place for the eye
comes out exactly. The eye looks at the plane through the model's middle.
"""
fit_model!(v::STLViewer, w, h; insets=(0.0, 0.0, 0.0, 0.0), margin=16.0) = begin
  top, right, bottom, left = Float64.(insets)
  room = (w - left - right - 2margin, h - top - bottom - 2margin)
  middle = ((left - right) / 2, (top - bottom) / 2)
  model = v.model
  if !(model isa Mesh) || isempty(model.corners) || min(room...) <= 0 || min(w, h) <= 0
    v.zoom = clamp(max(min(room...), 1.0) / (2FIT * max(min(w, h), 1.0)), SMALLEST, BIGGEST)
    v.focus = (0f0, 0f0, 0f0)
    aim!(v, (width=Float64(w) * px, height=Float64(h) * px), (0f0, 0f0, 0f0), middle)
    return moved!(v)
  end
  across, up, near = sight(orient_of(v))
  f = lens(min(w, h))
  # The room's left and top, and its right and bottom, in px from the middle of the view
  lo, hi = middle .- room ./ 2, middle .+ room ./ 2
  # A corner `x` right of the model's middle, `y` above it and `n` nearer the eye shows in the room when
  # f(x - ex) ÷ (far - n) is from lo[1] to hi[1], and f(y - ey) ÷ (far - n) from -hi[2] to -lo[2]. There `ex`, `ey`
  # and `far` say where the eye is, right, up and near.
  ax = ay = Inf
  bx = by = nearest = -Inf
  for p in model.corners
    x, y, n = Float64(dot(across, p)), Float64(dot(up, p)), Float64(dot(near, p))
    ax, bx = min(ax, f * x + lo[1] * n), max(bx, f * x + hi[1] * n)
    ay, by = min(ay, f * y - hi[2] * n), max(by, f * y - lo[2] * n)
    nearest = max(nearest, n)
  end
  far = max((bx - ax) / (hi[1] - lo[1]), (by - ay) / (hi[2] - lo[2]), nearest + NEAR)
  v.zoom = clamp(HOME / far, SMALLEST, BIGGEST)
  far = HOME / v.zoom
  # Across the way that has room to spare, the gaps at the two sides of the room are the same
  ex = centred(model.corners, across, near, far, f, (bx - hi[1] * far) / f, (ax - lo[1] * far) / f, lo[1] + hi[1])
  ey = centred(model.corners, up, near, far, f, (by + lo[2] * far) / f, (ay + hi[2] * far) / f, -(lo[2] + hi[2]))
  v.focus = across .* Float32(ex) .+ up .* Float32(ey)
  moved!(v)
end

"""
Where the eye goes along `way`, from `low` to `high`, so that the corners' least and greatest px along `way`
add up to `sum`. A nearer corner moves faster across the view as the eye moves. So this takes a few steps.
"""
centred(corners, way, near, far, f, low, high, sum) = begin
  e = (low + high) / 2
  high - low < 1e-9 && return e
  for _ in 1:8
    least, most, fast_least, fast_most = Inf, -Inf, 0.0, 0.0
    for p in corners
      ahead = far - dot(near, p)
      at = f * (dot(way, p) - e) / ahead
      at < least && ((least, fast_least) = (at, f / ahead))
      at > most && ((most, fast_most) = (at, f / ahead))
    end
    off = least + most - sum
    abs(off) < 1e-6 && break
    e = clamp(e + off / (fast_least + fast_most), low, high)
  end
  e
end

"""
How far in front of the eye the surface is that the last picture shows `at` px
from the middle of the view, or nothing if it shows none there, or if it's not
a picture of the model as it's turned now.
"""
depth_at(v::STLViewer, area, at) = begin
  q = orient_of(v)
  gl = v.last_gl
  if gl !== nothing
    ctx, d, gq, zoom, focus, w, h = gl
    (gq, zoom, focus) == (q, v.zoom, v.focus) || return nothing
    col = floor(Int, (at[1] / area.width.value + 0.5) * w)
    row = floor(Int, (at[2] / area.height.value + 0.5) * h)
    (0 <= col < w && 0 <= row < h) || return nothing
    if Sys.isapple()
      return ctx == C_NULL ? nothing : within(() -> STLGL.depth_at(d, col, row), ctx)
    else
      win = window_of(v)
      (win === nothing || !isopen(win)) && return nothing
      make_context_current(win)
      return STLGL.depth_at(d, col, row)
    end
  end
  p = v.picture
  (p.of isa Tuple && p.of[2:4] == (q, v.zoom, v.focus)) || return nothing
  w, h = p.of[end-1], p.of[end]
  col, row = floor(Int, (at[1] / area.width.value + 0.5) * w), floor(Int, (at[2] / area.height.value + 0.5) * h)
  (0 <= col < w && 0 <= row < h && p.depth[row*w+col+1] > 0) ? 1 / Float64(p.depth[row*w+col+1]) : nothing
end

"""
The point of the model that shows `at` px from the middle of the view. It's on
the model's surface if the last picture has a surface there. If not, it's as
far in front of the eye as the point that the eye looks at.
"""
point(v::STLViewer, area, at) = begin
  right, up, near, eye = eye_of(v)
  far = something(depth_at(v, area, at), HOME / v.zoom)
  f = lens(breadth(area))
  Vec(eye .+ (right .* Float32(at[1] / f) .- up .* Float32(at[2] / f) .- near) .* Float32(far))
end

"""
The point of the model's surface that shows at the point `at` of the window, or
nothing if the last picture shows none there, or isn't of the model as it's
turned now. It's in the model's space, where the ball round the model has its
middle at 0 and a radius of 1.
"""
surface_at(v::STLViewer, at) = begin
  area = stage(v)
  area === nothing && return nothing
  m = from_middle(area, at)
  depth_at(v, area, m) === nothing ? nothing : point(v, area, m)
end

"""
How far the line from the point `from` along `way` goes before it meets the
triangle `a`, `b`, `c`, in lengths of `way`, or Inf if it doesn't meet it.
Either face of the triangle stops it.
"""
@inline function meets(a::Vec, b::Vec, c::Vec, from::NTuple{3,Float64}, way::NTuple{3,Float64})
  a = Float64.(a)
  ab, ac = Float64.(b) .- a, Float64.(c) .- a
  across = cross(way, ac)
  whole = dot(ab, across)
  iszero(whole) && return Inf
  off = from .- a
  u = dot(off, across) / whole
  0 <= u <= 1 || return Inf
  up = cross(off, ab)
  w = dot(way, up) / whole
  (w >= 0 && u + w <= 1) || return Inf
  dot(ac, up) / whole
end

"""
The node of the glTF file whose part shows at the point `at` of the window, as
the file's JSON gives it. It's nothing where no part shows, and for a file that
doesn't say which node each triangle is part of.
"""
node_at(v::STLViewer, at) = begin
  m, area = v.model, stage(v)
  (m isa Mesh && m.look !== nothing && !isempty(m.look.from) && area !== nothing) || return nothing
  right, up, near, eye = eye_of(v)
  x, y = from_middle(area, at)
  f = lens(breadth(area))
  # The way from the eye through `at`, as far across as one length in front of the eye takes it
  way = Float64.(right) .* (x / f) .- Float64.(up) .* (y / f) .- Float64.(near)
  t = first_met(m, Float64.(eye), way)
  t == 0 ? nothing : m.look.nodes[m.look.from[t]]
end

"The triangle of `m` that the line from the eye at `from` along `way` meets first, in front of the eye, or 0 if it meets none"
first_met(m::Mesh, from::NTuple{3,Float64}, way::NTuple{3,Float64}) = begin
  nearest, which = Inf, 0
  @inbounds for t in eachindex(m.normals)
    d = meets(m.corners[3t-2], m.corners[3t-1], m.corners[3t], from, way)
    NEAR <= d < nearest && ((nearest, which) = (d, t))
  end
  which
end

"""
Move the eye across, in the plane that it looks along, so that the point `p` of
the model shows `at` px from the middle of the view
"""
aim!(v::STLViewer, area, p::Vec, at) = begin
  right, up, near, eye = eye_of(v)
  ahead = Float64(dot(near, eye .- p))
  ahead > NEAR || return v
  f = lens(breadth(area))
  # Where `p` shows now, against where it should, times how far it is: the eye moves that far the other way
  now = place(v, area, p)
  put_eye!(v, eye .+ right .* Float32((now[1] - at[1]) * ahead / f) .- up .* Float32((now[2] - at[2]) * ahead / f))
end

"Turn the model by `turn` degrees round the view's up axis and `tilt` degrees round its right axis, round `pivot`, which stays where it shows"
turn!(v::STLViewer, turn, tilt, pivot::Vec) = begin
  area = stage(v)
  _, _, near, eye = eye_of(v)
  was = area === nothing ? nothing : place(v, area, pivot)
  ahead = dot(near, eye .- pivot)
  angle = hypot(turn, tilt)
  if angle > 0
    # In reference camera space, right₀ = (1, 0, 0) and up₀ = (0, 0, 1)
    dq = qaxis((-Float64(tilt) / angle, 0.0, -Float64(turn) / angle), angle)
    v.orient = qmul(orient_of(v), dq)
  end
  if was !== nothing && ahead > NEAR
    # The eye goes round the pivot, as far in front of it as it was, and then across so that it shows where it did
    _, _, near = sight(orient_of(v))
    put_eye!(v, pivot .+ near .* ahead)
    aim!(v, area, pivot, was)
  end
  moved!(v)
end

"Turn the model round the part that shows in the middle of the view, as the arrow keys do"
turn!(v::STLViewer, turn, tilt) = (area = stage(v); turn!(v, turn, tilt, area === nothing ? v.pivot : point(v, area, (0.0, 0.0))))

"""
Make the model `by` times bigger. `at` is where the mouse is in the window. The
eye goes towards the part of the model under it, so that part stays under it,
and grows `by` times bigger. So a model made bigger and then smaller again,
with the mouse in one place, is back where it was, and a model that was moved
across the view stays where it was put.
"""
zoom!(v::STLViewer, by, at) = begin
  new = clamp(v.zoom * by, SMALLEST, BIGGEST)
  area = stage(v)
  if area !== nothing
    m = from_middle(area, at)
    # The part under the mouse is the same one as at the last zoom while the mouse and the eye haven't moved since
    q = orient_of(v)
    p = v.anchor !== nothing && v.anchor[1] == (m, q, v.zoom, v.focus) ? v.anchor[2] : point(v, area, m)
    _, _, _, eye = eye_of(v)
    grow = new / v.zoom
    v.zoom = new
    put_eye!(v, p .+ (eye .- p) .* Float32(1 / grow))
    # The sums leave the part a hair from the mouse. This puts it back under it.
    aim!(v, area, p, m)
    v.anchor = ((m, q, v.zoom, v.focus), p)
  end
  v.zoom = new
  moved!(v)
end

"""
Move the model across the view by `by` px: right, and down. The part that was
pressed moves as far as the mouse. The point that the eye looks at stays in the
ball round the model, so some of the model can always be moved back into the
view.
"""
pan!(v::STLViewer, by) = begin
  area = stage(v)
  area === nothing && return moved!(v)
  was = place(v, area, v.pivot)
  aim!(v, area, v.pivot, (was[1] + by[1], was[2] + by[2]))
  if dot(v.focus, v.focus) > 1
    # Back across the view to the edge of the ball
    _, _, near = sight(orient_of(v))
    deep = dot(near, v.focus)
    across = v.focus .- near .* deep
    room = sqrt(max(0f0, 1 - deep^2) / dot(across, across))
    v.focus = near .* deep .+ across .* room
  end
  moved!(v)
end

# --- the mouse -----------------------------------------------------------------

cursor(v::STLViewer) = v.pick === nothing ? :hand : :arrow

"Show the model as it was at first"
reset!(v::STLViewer) = begin
  q, turn, tilt, zoom, focus = v.home
  setfield!(v, :orient, q)
  setfield!(v, :turn, turn)
  setfield!(v, :tilt, tilt)
  v.zoom, v.focus = zoom, focus
  moved!(v)
end

"The button that turns the model: the left one, or in a viewer whose left button picks parts, the right one"
turner(v::STLViewer) = v.pick === nothing ? Keys.mouse_left : Keys.mouse_right

onkey(v::STLViewer, e::KeyPress{Keys.mouse_left}) = v.pick === nothing ? grab!(v, e) : pick!(v, e)
onkey(v::STLViewer, e::KeyPress{Keys.mouse_right}) = v.pick === nothing ? nothing : grab!(v, e)

"Give `v.pick` the node of the part that the press `e` is on, or nothing where there's no part"
pick!(v::STLViewer, e) = begin
  focus(v)
  v.clicked = 0.0
  # A press stops the model, as a hand stops a globe
  v.coast = (0.0, 0.0)
  v.pick(node_at(v, e.window.mouse))
  handled
end

"Start a drag that turns the model, or with ⇧ held, moves it across the view. Two presses show the model as it was at first."
grab!(v::STLViewer, e) = begin
  focus(v)
  now = time()
  now - v.clicked < 0.4 && v.home !== nothing && reset!(v)
  v.clicked = now
  v.grab = e.window.mouse
  # A press stops the model, as a hand stops a globe
  v.coast = (0.0, 0.0)
  # A drag from here turns the model round the part that was pressed
  area = stage(v)
  area === nothing || (v.pivot = point(v, area, from_middle(area, e.window.mouse)))
  # The drag is timed from when the press has been dealt with
  v.pans = held(e.window) == Keys.shft
  v.moves = [(time(), 0.0, 0.0)]
  handled
end

# The middle button moves the model across the view, so that the part it was pressed on stays under the mouse
onkey(v::STLViewer, e::KeyPress{Keys.mouse_middle}) = begin
  focus(v)
  v.grab = e.window.mouse
  v.clicked = 0.0
  v.coast = (0.0, 0.0)
  area = stage(v)
  area === nothing || (v.pivot = point(v, area, from_middle(area, e.window.mouse)))
  v.pans = true
  v.moves = [(time(), 0.0, 0.0)]
  handled
end

# A drag that's let go of while the mouse still moves leaves the model moving.
# The release goes on to the nodes above, as it did before the model coasted.
onkey(v::STLViewer, ::KeyRelease{Keys.mouse_left}) = (v.pick === nothing && let_go!(v, time()); nothing)
onkey(v::STLViewer, ::KeyRelease{Keys.mouse_right}) = (v.pick === nothing || let_go!(v, time()); nothing)
onkey(v::STLViewer, ::KeyRelease{Keys.mouse_middle}) = (let_go!(v, time()); nothing)

const MODIFIERS = Keys.cmd | Keys.shft | Keys.opt | Keys.ctrl
"The modifier keys that are down in the window `w`, and no other keys or buttons"
held(w) = w.keys & MODIFIERS

const TURN = 0.25   # degrees that a drag turns the model for each px that the mouse moves

# A drag turns the model freely round the view's up and right axes: a quarter of a degree for each px.
# With ⇧ held, or with the middle button, a drag moves the model across the view, as far as the mouse moves.
# In a viewer whose left button picks parts, the right button drags.
onmouse(v::STLViewer, e::MouseMove) = begin
  now = time()   # before the model turns, since turning takes time too
  turning, middle = turner(v) in e.window.keys, Keys.mouse_middle in e.window.keys
  ((turning || middle) && v.grab !== nothing) || (v.grab = nothing; return)
  dx, dy = (e.position[1] - v.grab[1]).value, (e.position[2] - v.grab[2]).value
  v.grab = e.position
  (dx == 0 && dy == 0) && return handled
  # A click that moved isn't half of a double click
  v.clicked = 0.0
  pans = middle || held(e.window) == Keys.shft
  # A drag that changes from turning the model to moving it, or back, is timed again from here
  pans == v.pans || (v.pans = pans; v.moves = [(now, 0.0, 0.0)])
  pans ? pan!(v, (dx, dy)) : turn!(v, TURN * dx, TURN * dy, v.pivot)
  moved_by!(v, now, dx, dy)
  handled   # the drag is the viewer's, so the nodes above don't act on it too
end

# --- the coast after a drag -----------------------------------------------------
#
# A drag that lets go of the model while the mouse still moves leaves it going
# on as fast as the mouse moved it: a drag that turns it keeps turning it round
# the part that was pressed, and one that moves it across the view keeps moving
# it. The coast slows the way a thing that rubs slows: it loses the same share
# of its speed in each moment, so it slows fast at first and then gently. A
# press stops it, and so does code that moves the model itself, as a button
# that shows it from the top does.
#
# The speed is the mouse's, in px a second, so a turn and a move across the
# view slow alike. The window takes in the mouse's moves between frames, a few
# at once, so the time that each move is noted at is the time of its frame. The
# speed is how far the last moves went over the time since the move before
# them, which is in an earlier frame. That holds however long the frames take.

const RECENT = 0.1      # seconds of the drag's last moves that tell how fast it went when it was let go
const SHORTEST = 0.02   # seconds: a drag that took less than this can't tell how fast it went, so it gives no coast
const STILL = 0.06      # seconds that the mouse can be still before it lets go, and still leave the model coasting
const SLOW = 0.3        # seconds in which the coast loses two thirds of its speed (it's 1/e as fast after them)
const FASTEST = 2880.0  # px a second: the fastest coast. It turns the model 720° a second.
const STOPPED = 16.0    # px a second: a coast slower than this stops. It turns the model 4° a second.

"Note that a drag moved the mouse `dx` px right and `dy` px down at `now`"
moved_by!(v::STLViewer, now, dx, dy) = begin
  push!(v.moves, (now, dx, dy))
  # The move before the last `RECENT` seconds is kept too: the time of the moves is counted from it
  while length(v.moves) > 2 && now - v.moves[2][1] > RECENT
    popfirst!(v.moves)
  end
  v
end

"What a coast changes: how the model is turned, or for one that moves it across the view, the point that the eye looks at"
pose(v::STLViewer) = v.pans ? v.focus : orient_of(v)

"Let go of the model at `now`. If the mouse still moved, the model goes on as fast as the drag's last moves moved it."
let_go!(v::STLViewer, now) = begin
  moves, v.moves = v.moves, NTuple{3,Float64}[]
  length(moves) >= 2 && now - moves[end][1] <= STILL || return v
  # The moves of the last `RECENT` seconds, and the one before them, from which their time is counted
  from = something(findlast(m -> now - m[1] > RECENT, moves), 1)
  took = moves[end][1] - moves[from][1]
  took >= SHORTEST || return v
  speed = (sum(m -> m[2], moves[from+1:end]), sum(m -> m[3], moves[from+1:end])) ./ took
  fast = hypot(speed...)
  fast < STOPPED && return v
  fast > FASTEST && (speed = speed .* (FASTEST / fast))
  v.coast, v.coasted, v.coasted_to = speed, now, pose(v)
  redraw_in!(v, 0)
  v
end

"Move the model on as far as its coast takes it from when it last moved until `now`, and slow the coast as it goes"
coast!(v::STLViewer, now) = begin
  v.coast == (0.0, 0.0) && return v
  # Code moved the model itself, so the coast stops
  pose(v) == v.coasted_to || (v.coast = (0.0, 0.0); return v)
  dt = max(now - v.coasted, 0.0)
  v.coasted = now
  # How much of its speed the coast keeps, and how far it goes meanwhile. It's the same however long the frames take.
  keep = exp(-dt / SLOW)
  dx, dy = v.coast .* (SLOW * (1 - keep))
  speed = v.coast .* keep
  if v.pans
    area = stage(v)
    was = area === nothing ? nothing : place(v, area, v.pivot)
    pan!(v, (dx, dy))
    # At the edge of the ball round the model it can go no further, so it stops
    if was !== nothing
      went = place(v, area, v.pivot) .- was
      hypot(went...) < hypot(dx, dy) / 2 && (speed = (0.0, 0.0))
    end
  else
    turn!(v, TURN * dx, TURN * dy, v.pivot)
  end
  if hypot(speed...) < STOPPED
    v.coast = (0.0, 0.0)
  else
    v.coast, v.coasted_to = speed, pose(v)
    redraw_in!(v, v.on_gpu ? 0 : 1 / 60)
  end
  v
end

# Scrolling with ⌘ held makes the model bigger or smaller. Without ⌘ it scrolls the page that the viewer is on.
# A viewer that fills its room is on no page, so there a scroll with no key held makes the model bigger or
# smaller too. That's the same for a mouse's wheel and two fingers on a trackpad, because a mouse with smooth
# scrolling, such as an MX Master, says that it's a trackpad.
onscroll(v::STLViewer, e::MouseScroll) = begin
  keys = held(e.window)
  primary = Sys.isapple() ? Keys.cmd : Keys.ctrl
  (keys == primary || (v.fill && keys == Keys(0))) || return
  zoom!(v, exp(e.delta[2].value / 10), e.window.mouse)
  handled
end

# A pinch on the trackpad makes the model bigger or smaller too
onpinch(v::STLViewer, e::Pinch) = (zoom!(v, e.scale, e.window.mouse); handled)

# The arrow keys turn it too, once a click has given it the keyboard
onkey(v::STLViewer, ::KeyPress{Keys.left}) = (turn!(v, -10, 0); handled)
onkey(v::STLViewer, ::KeyPress{Keys.right}) = (turn!(v, 10, 0); handled)
onkey(v::STLViewer, ::KeyPress{Keys.up}) = (turn!(v, 0, 10); handled)
onkey(v::STLViewer, ::KeyPress{Keys.down}) = (turn!(v, 0, -10); handled)

export STLViewer, Lamps, Mesh, read_stl, read_3mf, read_gltf, read_model, show!, fit_model!, node_at
