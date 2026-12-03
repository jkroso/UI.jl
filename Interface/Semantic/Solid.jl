# What you can't go through in a world: the triangles of its parts and its
# fences, each kept in the squares of the ground that it's over, so that the few
# near a place are found at once. WorldView keeps you out of them as you walk or
# fly.
#
#     s = Solid(world)
#     floor_under(s, (x, y, z))    # how high the highest surface under the point is, or -Inf
#     roof_over(s, (x, y, z))      # how high the lowest surface over it is, or Inf
#     out_of(s, centre, r)         # where a ball of radius r goes to touch nothing
#
# A world of 3.5 million triangles takes about half a second to sort.

@use "./World" World Shape Part Vec Place moved triangles

const CELL = 16f0   # metres across each square of the ground
const WIDE = 32    # a triangle over more squares than this across, like a meadow's, is looked at wherever you are

"A shape drawn at one place, or where it is"
struct Piece
  shape::Shape
  at::Union{Nothing,Place}
end

struct Solid
  pieces::Vector{Piece}
  first::Vector{Int}          # how many triangles come before each piece
  lo::NTuple{2,Float32}       # the south-west corner of the first square
  n::NTuple{2,Int}            # how many squares there are along x, and along y
  starts::Vector{Int32}       # where each square's triangles start in `held`, and one past the last square's
  held::Vector{UInt32}        # the triangles over each square, square after square
  top::Vector{Float32}        # how high the triangles over each square reach
  wide::Vector{UInt32}        # the triangles that are looked at everywhere
end

"The three corners of triangle `t` of `p`, where they are in the world"
corners(p::Piece, t) = begin
  s, i = p.shape, 3t - 2
  a, b, c = isempty(s.triangles) ? (s.points[i], s.points[i+1], s.points[i+2]) :
                                   (s.points[s.triangles[i]], s.points[s.triangles[i+1]], s.points[s.triangles[i+2]])
  p.at === nothing ? (a, b, c) : (Vec(moved(p.at, a)), Vec(moved(p.at, b)), Vec(moved(p.at, c)))
end

"The corners of triangle `t` of all of `s`, counted from 1 across its pieces"
corners(s::Solid, t) = (k = searchsortedlast(s.first, t - 1); corners(s.pieces[k], t - s.first[k]))

"Each triangle of the pieces, as its number and its corners"
each_triangle(f, pieces, first) =
  for (k, p) in enumerate(pieces), t in 1:triangles(p.shape)
    f(first[k] + t, corners(p, t)...)
  end

span(a, b, c) = (min(a[1], b[1], c[1]), min(a[2], b[2], c[2]), max(a[1], b[1], c[1]), max(a[2], b[2], c[2]))
iswide((x0, y0, x1, y1)) = x1 - x0 > WIDE * CELL || y1 - y0 > WIDE * CELL

"""
Call `f(q)` with the number of each square that the triangle (a, b, c) is
over, seen from above: row by row, from the least x to the most that the
triangle has in that row. A long thin triangle across a roof is over far fewer
squares than its box is.
"""
squares(f, a, b, c, lo, n) = begin
  y0, y1 = min(a[2], b[2], c[2]), max(a[2], b[2], c[2])
  j0, j1 = clamp(floor(Int, (y0 - lo[2]) / CELL), 0, n[2] - 1), clamp(floor(Int, (y1 - lo[2]) / CELL), 0, n[2] - 1)
  for j in j0:j1
    s0, s1 = max(y0, lo[2] + j * CELL) - 1f-3, min(y1, lo[2] + (j + 1) * CELL) + 1f-3
    x0, x1 = Inf32, -Inf32
    for (p, q) in ((a, b), (b, c), (c, a))
      (max(p[2], q[2]) < s0 || min(p[2], q[2]) > s1) && continue
      if p[2] == q[2]
        x0, x1 = min(x0, p[1], q[1]), max(x1, p[1], q[1])
      else
        for e in (s0, s1)
          t = clamp((e - p[2]) / (q[2] - p[2]), 0f0, 1f0)
          x = p[1] + (q[1] - p[1]) * t
          x0, x1 = min(x0, x), max(x1, x)
        end
      end
    end
    x0 > x1 && continue
    i0, i1 = clamp(floor(Int, (x0 - lo[1]) / CELL), 0, n[1] - 1), clamp(floor(Int, (x1 - lo[1]) / CELL), 0, n[1] - 1)
    for i in i0:i1
      f(j * n[1] + i + 1)
    end
  end
end

Solid(w::World) = Solid(w.parts, w.fences)

"What you can't go through in `parts` and `fences`, like a tile's detail"
Solid(parts::Vector{Part}, fences::Vector{Shape}) = begin
  pieces = Piece[]
  for p in parts
    isempty(p.at) ? push!(pieces, Piece(p.shape, nothing)) : foreach(a -> push!(pieces, Piece(p.shape, a)), p.at)
  end
  foreach(s -> push!(pieces, Piece(s, nothing)), fences)
  filter!(p -> triangles(p.shape) > 0, pieces)
  first = cumsum([0; [triangles(p.shape) for p in pieces]])[1:end-1]
  # The squares cover the triangles that aren't wide
  box, wide = Float32[Inf, Inf, -Inf, -Inf], UInt32[]
  each_triangle(pieces, first) do t, a, b, c
    r = span(a, b, c)
    iswide(r) && return push!(wide, t)
    box .= (min(box[1], r[1]), min(box[2], r[2]), max(box[3], r[3]), max(box[4], r[4]))
  end
  isfinite(box[1]) || (box .= 0)
  n = (floor(Int, (box[3] - box[1]) / CELL) + 1, floor(Int, (box[4] - box[2]) / CELL) + 1)
  lo = (box[1], box[2])
  counts, top = zeros(Int32, n[1] * n[2] + 1), fill(-Inf32, n[1] * n[2])
  each_triangle(pieces, first) do t, a, b, c
    iswide(span(a, b, c)) && return
    z = max(a[3], b[3], c[3])
    squares(a, b, c, lo, n) do q
      counts[q+1] += 1
      top[q] = max(top[q], z)
    end
  end
  counts[1] = 1
  starts = cumsum(counts)
  held, at = Vector{UInt32}(undef, starts[end] - 1), starts[1:end-1]
  each_triangle(pieces, first) do t, a, b, c
    iswide(span(a, b, c)) && return
    squares(a, b, c, lo, n) do q
      held[at[q]] = t
      at[q] += 1
    end
  end
  Solid(pieces, first, lo, n, starts, held, top, wide)
end

"""
Call `f(a, b, c)` with the corners of each triangle that may be over the ground
from (x0, y0) to (x1, y1) and reach as high as `z`. A triangle over two of the
squares comes twice.
"""
near(f, s::Solid, x0, y0, x1, y1, z=-Inf32) = begin
  for t in s.wide; f(corners(s, t)...) end
  n = s.n
  i0, i1 = max(0, floor(Int, (x0 - s.lo[1]) / CELL)), min(n[1] - 1, floor(Int, (x1 - s.lo[1]) / CELL))
  j0, j1 = max(0, floor(Int, (y0 - s.lo[2]) / CELL)), min(n[2] - 1, floor(Int, (y1 - s.lo[2]) / CELL))
  for j in j0:j1, i in i0:i1
    q = j * n[1] + i + 1
    s.top[q] < z && continue
    for k in s.starts[q]:s.starts[q+1]-1
      f(corners(s, s.held[k])...)
    end
  end
end

"How high the triangle (a, b, c) is over the point (x, y), or nothing when it isn't over it"
height_at(a, b, c, x, y) = begin
  d = (b[2] - c[2]) * (a[1] - c[1]) + (c[1] - b[1]) * (a[2] - c[2])
  abs(d) < 1f-9 && return nothing                 # an upright triangle, like a wall's
  u = ((b[2] - c[2]) * (x - c[1]) + (c[1] - b[1]) * (y - c[2])) / d
  v = ((c[2] - a[2]) * (x - c[1]) + (a[1] - c[1]) * (y - c[2])) / d
  e = 1f-5
  (u >= -e && v >= -e && u + v <= 1 + e) || return nothing
  u * a[3] + v * b[3] + (1 - u - v) * c[3]
end

"How high the highest surface under `p` is, or -Inf when there's none"
floor_under(s::Solid, p) = begin
  x, y, z = Float32.(p)
  best = Ref(-Inf32)
  near(s, x, y, x, y) do a, b, c
    h = height_at(a, b, c, x, y)
    h === nothing || (h <= z + 1f-4 && h > best[] && (best[] = h))
  end
  best[]
end

"How high the lowest surface over `p` is, or Inf when there's none"
roof_over(s::Solid, p) = begin
  x, y, z = Float32.(p)
  best = Ref(Inf32)
  near(s, x, y, x, y, z) do a, b, c
    h = height_at(a, b, c, x, y)
    h === nothing || (h >= z - 1f-4 && h < best[] && (best[] = h))
  end
  best[]
end

dot(a, b) = a[1] * b[1] + a[2] * b[2] + a[3] * b[3]

"The point of the triangle (a, b, c) that's nearest to `p`"
nearest(p, a, b, c) = begin
  ab, ac, ap = b .- a, c .- a, p .- a
  d1, d2 = dot(ab, ap), dot(ac, ap)
  (d1 <= 0 && d2 <= 0) && return a
  bp = p .- b
  d3, d4 = dot(ab, bp), dot(ac, bp)
  (d3 >= 0 && d4 <= d3) && return b
  vc = d1 * d4 - d3 * d2
  (vc <= 0 && d1 >= 0 && d3 <= 0) && return a .+ ab .* (d1 / (d1 - d3))
  cp = p .- c
  d5, d6 = dot(ab, cp), dot(ac, cp)
  (d6 >= 0 && d5 <= d6) && return c
  vb = d5 * d2 - d1 * d6
  (vb <= 0 && d2 >= 0 && d6 <= 0) && return a .+ ac .* (d2 / (d2 - d6))
  va = d3 * d6 - d5 * d4
  (va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0) && return b .+ (c .- b) .* ((d4 - d3) / ((d4 - d3) + (d5 - d6)))
  t = va + vb + vc
  t == 0 && return a
  a .+ ab .* (vb / t) .+ ac .* (vc / t)
end

"""
Where the ball of radius `r` at `c` goes to touch no triangle: moved out of
the one it's deepest in, then the next, a few times. With `level` it moves
along the ground only, as you do when a wall stops you, and what's straight
over or under it doesn't move it.
"""
out_of(s::Solid, centre, radius; level=false) = begin
  c, r = Vec(Float32.(centre)), Float32(radius)
  for _ in 1:4
    p, best, way = c, Ref(r), Ref((0f0, 0f0, 0f0))
    near(s, p[1] - r, p[2] - r, p[1] + r, p[2] + r, p[3] - r) do a, b, t
      o = p .- nearest(p, a, b, t)
      d = sqrt(dot(o, o))
      d < best[] || return
      if level
        h = hypot(o[1], o[2])
        h > 1f-3 * r || return
        # moved along the ground until the ball is `r` from the point
        k = (sqrt(r^2 - o[3]^2) - h) / h
        best[], way[] = d, (o[1] * k, o[2] * k, 0f0)
      else
        d > 1f-6 || return
        best[], way[] = d, o .* ((r - d) / d)
      end
    end
    best[] < r || break
    c = Vec(p .+ way[] .* 1.001f0)
  end
  c
end

"How far `p` is from the nearest of the triangles, or `r` when none is nearer than that"
clearance(s::Solid, p, r) = begin
  p, best = Vec(Float32.(p)), Ref(Float32(r))
  near(s, p[1] - r, p[2] - r, p[1] + r, p[2] + r, p[3] - r) do a, b, c
    o = p .- nearest(p, a, b, c)
    best[] = min(best[], sqrt(dot(o, o)))
  end
  best[]
end

"Several solids that stop you as one does, like a world's and its tiles' in detail"
struct Solids
  list::Vector{Solid}
end

floor_under(s::Solids, p) = maximum(x -> floor_under(x, p), s.list, init=-Inf32)
roof_over(s::Solids, p) = minimum(x -> roof_over(x, p), s.list, init=Inf32)
clearance(s::Solids, p, r) = minimum(x -> clearance(x, p, r), s.list, init=Float32(r))
out_of(s::Solids, centre, radius; level=false) = begin
  c = Vec(Float32.(centre))
  for _ in 1:2, x in s.list
    c = out_of(x, c, radius; level)
  end
  c
end

export Solid, Solids, floor_under, roof_over, out_of
