@use Test: @test
@use "github.com/jkroso/MiniFB.jl" Window Keys KeyPress KeyRelease MouseMove onkey onmouse onscroll
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use "../Geometric"...
@use "../draw" frame rect onpinch
@use "../testing"...
@use "./STLViewer" STLViewer Lamps Mesh read_stl read_gltf triangles rough Vec show!
@use "./GLTF" => GLTF
@use "./STLViewer" => stl
@use Base64: base64encode
@use Skia

# A box 20 wide, 30 deep and 40 tall, as 12 triangles
const corners = [(x, y, z) for z in (0f0, 40f0), y in (0f0, 30f0), x in (0f0, 20f0)]   # corners[z, y, x]
const sides = [(1, 3, 4, 2), (5, 6, 8, 7), (1, 2, 6, 5), (3, 7, 8, 4), (1, 5, 7, 3), (2, 4, 8, 6)]
const box = [corners[i] for (a, b, c, d) in sides for i in (a, b, c, a, c, d)]

"Write `points`, three for each triangle, as an STL file in its binary form"
binary(path, points) = open(path, "w") do io
  write(io, zeros(UInt8, 80), UInt32(length(points) ÷ 3))
  for i in 1:3:length(points)
    write(io, 0f0, 0f0, 0f0)
    foreach(p -> write(io, p...), points[i:i+2])
    write(io, UInt16(0))
  end
end

"Write them in its text form"
text(path, points) = open(path, "w") do io
  println(io, "solid box")
  for i in 1:3:length(points)
    println(io, " facet normal 0 0 0\n  outer loop")
    foreach(p -> println(io, "   vertex ", join(p, " ")), points[i:i+2])
    println(io, "  endloop\n endfacet")
  end
  println(io, "endsolid box")
end

const dir = mktempdir()
binary(joinpath(dir, "box.stl"), box)
text(joinpath(dir, "text.stl"), box)
write(joinpath(dir, "notes.stl"), "This isn't a model")

# Both forms of the file give the same model
let a = read_stl(joinpath(dir, "box.stl")), b = read_stl(joinpath(dir, "text.stl"))
  @test a isa Mesh && b isa Mesh
  @test triangles(a) == triangles(b) == 12
  @test a.size == b.size == (20f0, 30f0, 40f0)
  @test a.corners == b.corners
  # The model fits in a ball of radius 1 round the origin
  @test maximum(p -> sqrt(sum(abs2, p)), a.corners) ≈ 1
end

# A file that's missing, or isn't a model, gives a sentence to show in place of the model
@test read_stl(joinpath(dir, "missing.stl")) isa String
@test read_stl(joinpath(dir, "notes.stl")) isa String

# --- 3MF files -------------------------------------------------------------------
#
# A 3MF file is a zip with XML in it. This one has the box as a mesh in a part
# of its own. The main part builds two of them: one where it is, and one that's
# 100 further along x.

@use "./STLViewer" read_3mf read_model
@use "./ThreeMF" => ThreeMF

const mesh_xml = """
<?xml version="1.0" encoding="UTF-8"?>
<model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
 <resources>
  <!-- <object id="9"><mesh/></object> a comment isn't read -->
  <object id="1" name="a > b" type="model"><mesh>
   <vertices>
$(join(("    <vertex x=\"$(p[1])\" y=\"$(p[2])\" z=\"$(p[3])\"/>" for p in vec(corners)), "\n"))
   </vertices>
   <triangles>
$(join(("    <triangle v1=\"$(a - 1)\" v2=\"$(b - 1)\" v3=\"$(c - 1)\"/>" for (p, q, r, s) in sides for (a, b, c) in ((p, q, r), (p, r, s))), "\n"))
   </triangles>
  </mesh></object>
 </resources>
</model>
"""

const main_xml = """
<?xml version="1.0" encoding="UTF-8"?>
<model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" xmlns:p="http://schemas.microsoft.com/3dmanufacturing/production/2015/06">
 <resources>
  <object id="2" type="model"><components>
   <component p:path="/3D/Objects/box.model" objectid="1"/>
   <component p:path="/3D/Objects/box.model" objectid="1" transform="1 0 0 0 1 0 0 0 1 100 0 0"/>
  </components></object>
 </resources>
 <build><item objectid="2" transform="1 0 0 0 1 0 0 0 1 5 5 0"/></build>
</model>
"""

const rels_xml = """
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
 <Relationship Target="/3D/main.model" Id="rel-1" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/>
</Relationships>
"""

"Write `files`, each a name and its text, as a zip that stores them as they are"
stored(path, files) = open(path, "w") do io
  places = Int[]
  for (name, text) in files
    push!(places, position(io))
    write(io, 0x04034b50, UInt16(20), UInt16(0), UInt16(0), UInt16(0), UInt16(0), UInt32(0),
          UInt32(sizeof(text)), UInt32(sizeof(text)), UInt16(sizeof(name)), UInt16(0), name, text)
  end
  list = position(io)
  for ((name, text), place) in zip(files, places)
    write(io, 0x02014b50, UInt16(20), UInt16(20), UInt16(0), UInt16(0), UInt16(0), UInt16(0), UInt32(0),
          UInt32(sizeof(text)), UInt32(sizeof(text)), UInt16(sizeof(name)), UInt16(0), UInt16(0), UInt16(0), UInt16(0),
          UInt32(0), UInt32(place), name)
  end
  size = position(io) - list
  write(io, 0x06054b50, UInt16(0), UInt16(0), UInt16(length(files)), UInt16(length(files)), UInt32(size), UInt32(list), UInt16(0))
end

const parts = ["_rels/.rels" => rels_xml, "3D/main.model" => main_xml, "3D/Objects/box.model" => mesh_xml]
stored(joinpath(dir, "boxes.3mf"), parts)

let m = read_3mf(joinpath(dir, "boxes.3mf"))
  @test m isa Mesh
  @test triangles(m) == 24
  # Two boxes 20 wide, the second one 100 along from the first
  @test m.size == (120f0, 30f0, 40f0)
  @test read_model(joinpath(dir, "boxes.3mf")).corners == m.corners
  @test read_model(joinpath(dir, "box.stl")).size == (20f0, 30f0, 40f0)
end

# The files of a zip are packed, most often. The Mac's own `zip` packs them here.
if Sys.which("zip") !== nothing
  folder = mktempdir()
  for (name, text) in parts
    mkpath(dirname(joinpath(folder, name)))
    write(joinpath(folder, name), text)
  end
  packed = joinpath(dir, "packed.3mf")
  cd(() -> run(pipeline(`zip -q -r $packed .`, devnull)), folder)
  let bytes = read(packed), files = ThreeMF.entries(bytes)
    @test files["3D/Objects/box.model"].packed
    @test String(ThreeMF.unpack(bytes, files["3D/Objects/box.model"])) == mesh_xml
  end
  @test read_3mf(packed).corners == read_3mf(joinpath(dir, "boxes.3mf")).corners
end

# A file that isn't a zip, or is missing, gives a sentence
@test read_3mf(joinpath(dir, "notes.stl")) isa String
@test read_3mf(joinpath(dir, "missing.3mf")) isa String

# A viewer shows a 3MF file as it shows an STL file
let v = STLViewer(joinpath(dir, "boxes.3mf")), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  @test v.model isa Mesh && triangles(v.model) == 24
end

# A ball of 90,000 triangles has a rougher copy with no more triangles than it's allowed
let around = 300, up = 150
  at(i, j) = (θ = π * j / up; φ = 2π * i / around; Vec((sin(θ) * cos(φ), sin(θ) * sin(φ), cos(θ))))
  ball = Vec[]
  for i in 0:around-1, j in 0:up-1
    push!(ball, at(i, j), at(i, j + 1), at(i + 1, j + 1), at(i, j), at(i + 1, j + 1), at(i + 1, j))
  end
  m = Mesh(ball)
  @test triangles(m) > 80_000
  r = rough(m, 20_000)
  @test 2000 < triangles(r) <= 20_000
  @test r.size == m.size
end

let v = STLViewer(joinpath(dir, "box.stl")),
    w = Window(Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), padding(20px), v), size=(500px, 440px))
  frame(w)
  @test v.model isa Mesh
  # The picture has the model in its middle and nothing in its corners
  p = v.picture
  pw = round(Int, sqrt(length(p.pixels) * rect(v).children[1].width / rect(v).children[1].height))
  ph = length(p.pixels) ÷ pw
  @test p.pixels[(ph ÷ 2) * pw + pw ÷ 2] >> 24 == 0xff
  @test p.pixels[1] == p.pixels[end] == 0

  # A drag turns the model round the view's up and right axes, a quarter of a degree for each px
  q0, turn, tilt, was = stl.orient_of(v), v.turn, v.tilt, copy(p.pixels)
  at = move!(w, v)
  w.keys |= Keys.mouse_left
  onkey(w, KeyPress{Keys.mouse_left}(0, w))
  move!(w, (at[1] + 40px, at[2] + 20px))
  w.keys ⊻= Keys.mouse_left
  onkey(w, KeyRelease{Keys.mouse_left}(0, w))
  step = hypot(10.0, 5.0)
  expected = stl.qnorm(stl.qmul(q0, stl.qaxis((-5.0 / step, 0.0, -10.0 / step), step)))
  @test all(isapprox.(stl.orient_of(v), expected, atol=1e-12))
  # ... and the picture changes with it
  @test v.picture.pixels != was
  # The mouse doesn't turn it once the button is up
  move!(w, (at[1], at[2]))
  @test all(isapprox.(stl.orient_of(v), expected, atol=1e-12))

  # Scrolling makes it bigger only while ⌘ is held
  move!(w, v)
  onscroll(w, Vec2{px}(0px, 2px))
  @test v.zoom == 1
  holding(() -> onscroll(w, Vec2{px}(0px, 2px)), w, (Keys.cmd,))
  @test v.zoom > 1

  # A pinch on the trackpad makes it bigger or smaller, with no key held
  big = v.zoom
  onpinch(w, 1.25)
  @test v.zoom ≈ big * 1.25
  onpinch(w, 0.8)
  @test v.zoom ≈ big

  # Two clicks put it back as it was at first
  click!(w, v)
  click!(w, v)
  @test (stl.orient_of(v), v.turn, v.tilt, v.zoom) == (q0, turn, tilt, 1.0)

  # The arrow keys turn it once it has the keyboard
  press!(w, Keys.right)
  @test all(isapprox.(stl.orient_of(v), stl.qnorm(stl.qmul(q0, stl.qaxis((0.0, 0.0, -1.0), 10.0))), atol=1e-12))
end

# A viewer of a file that isn't there says so, and draws without a model
let v = STLViewer(joinpath(dir, "missing.stl")), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  @test v.model isa String
  @test rect(v) !== nothing
end

# --- glTF files ------------------------------------------------------------------
#
# A .glb file is a text in JSON, then the bytes that the text describes. This
# one has the box as a mesh of 8 corners, with a list that says which three
# make each triangle. It's made of a red plastic. Two nodes show it: one where
# it is, and one that's 100 higher. In a glTF file y is up.

"Write the JSON `text` and the bytes `bin` as a .glb file"
glb(path, text, bin) = open(path, "w") do io
  pad(n) = (4 - n % 4) % 4
  a, b = sizeof(text) + pad(sizeof(text)), length(bin) + pad(length(bin))
  write(io, 0x46546c67, UInt32(2), UInt32(12 + 8 + a + 8 + b))
  write(io, UInt32(a), 0x4e4f534a, text, fill(UInt8(' '), pad(sizeof(text))))
  write(io, UInt32(b), 0x004e4942, bin, zeros(UInt8, pad(length(bin))))
end

"The bytes of numbers, one after another"
bytes(numbers...) = (io = IOBuffer(); foreach(n -> write(io, n), numbers); take!(io))

const box_bytes = bytes((x for p in vec(corners) for x in p)..., (UInt16(i - 1) for (a, b, c, d) in sides for i in (a, b, c, a, c, d))...)

"The text of the box's file. `buffer` is what it says of its bytes, after how many there are."
box_text(buffer="") = """
{"asset": {"version": "2.0", "generator": "a \\"test\\" caf\\u00e9\\n"},
 "scene": 0, "scenes": [{"nodes": [0, 1]}],
 "nodes": [{"mesh": 0}, {"mesh": 0, "translation": [0, 100, 0]}],
 "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 1, "material": 0}]}],
 "materials": [{"pbrMetallicRoughness": {"baseColorFactor": [1, 0, 0, 1], "metallicFactor": 0, "roughnessFactor": 0.5}}],
 "accessors": [{"bufferView": 0, "componentType": 5126, "count": 8, "type": "VEC3"},
               {"bufferView": 1, "componentType": 5123, "count": 36, "type": "SCALAR"}],
 "bufferViews": [{"buffer": 0, "byteLength": 96}, {"buffer": 0, "byteOffset": 96, "byteLength": 72}],
 "buffers": [{"byteLength": 168$buffer}]}
"""

glb(joinpath(dir, "box.glb"), box_text(), box_bytes)

let m = read_gltf(joinpath(dir, "box.glb"))
  @test m isa Mesh
  @test triangles(m) == 24
  # The box is 20 wide, 30 tall and 40 deep in its file. The viewer has z up, so its height comes last.
  @test m.size == (20f0, 40f0, 130f0)
  @test maximum(p -> sqrt(sum(abs2, p)), m.corners) ≈ 1
  # It says what the box is made of
  @test m.look !== nothing
  @test all(==(2), m.look.made_of) && length(m.look.made_of) == 24
  let red = m.look.materials[2]
    @test red.colour == (1f0, 0f0, 0f0) && red.metal == 0 && red.rough == 0.5f0
  end
  @test read_model(joinpath(dir, "box.glb")).corners == m.corners
  # An STL file says nothing of that
  @test read_stl(joinpath(dir, "box.stl")).look === nothing
end

# A .gltf file is only the text. Its bytes are in a file that it names, or in the text itself in base64.
write(joinpath(dir, "box bytes.bin"), box_bytes)
write(joinpath(dir, "beside.gltf"), box_text(""", "uri": "box%20bytes.bin" """))
write(joinpath(dir, "inside.gltf"), box_text(""", "uri": "data:application/octet-stream;base64,$(base64encode(box_bytes))" """))
let m = read_gltf(joinpath(dir, "box.glb"))
  @test read_model(joinpath(dir, "beside.gltf")).corners == m.corners
  @test read_model(joinpath(dir, "inside.gltf")).corners == m.corners
end

# A file that's packed in a way the viewer doesn't unpack says which way
glb(joinpath(dir, "packed.glb"), replace(box_text(), "\"scene\"" => "\"extensionsRequired\": [\"KHR_draco_mesh_compression\"], \"scene\""), box_bytes)
@test occursin("Draco", read_gltf(joinpath(dir, "packed.glb")))
# A file that isn't a model, one that's cut short and one that's missing give a sentence too
@test read_gltf(joinpath(dir, "notes.stl")) isa String
glb(joinpath(dir, "short.glb"), box_text(), box_bytes[1:100])
@test read_gltf(joinpath(dir, "short.glb")) isa String
@test read_gltf(joinpath(dir, "missing.glb")) isa String

"The picture of the viewer `v` as a matrix of 0xAARRGGBB, a row for each row of pixels"
picture(v) = begin
  p, area = v.picture, rect(v).children[1]
  pw = round(Int, sqrt(length(p.pixels) * area.width / area.height))
  permutedims(reshape(p.pixels, pw, :))
end
red(p) = Int(p >> 16 & 0xff); green(p) = Int(p >> 8 & 0xff); blue(p) = Int(p & 0xff)

# A viewer shows the box in its own colour, not in the viewer's
let v = STLViewer(joinpath(dir, "box.glb")), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  @test v.model isa Mesh && triangles(v.model) == 24
  p = picture(v)
  drawn = p[permutedims(reshape(v.picture.which, size(p, 2), :)) .!= 0]
  @test length(drawn) > length(p) ÷ 50
  @test all(x -> red(x) > 2green(x) && red(x) > 2blue(x), drawn)
  @test maximum(red, drawn) > 150
  # Behind the model is a grey wall, darker at the top, so that a white part and a dark part both show on any page
  wall = p[permutedims(reshape(v.picture.which, size(p, 2), :)) .== 0]
  @test all(x -> x >> 24 == 0xff && red(x) == green(x) == blue(x), wall)
  @test 60 < red(p[1, 1]) < red(p[end, end]) < 200
end

# Each triangle of a glTF file knows which node's mesh it's part of. A viewer
# lights the parts of the nodes that its `lit` is true for: the accent colour
# is over them, stronger along their edge, and over nothing else.
glb(joinpath(dir, "named.glb"), replace(box_text(), "{\"mesh\": 0}, {\"mesh\": 0," => "{\"mesh\": 0, \"name\": \"low\"}, {\"mesh\": 0, \"name\": \"high\","), box_bytes)
let m = read_gltf(joinpath(dir, "named.glb"))
  @test m.look.from == [fill(Int32(1), 12); fill(Int32(2), 12)]
  @test [n["name"] for n in m.look.nodes] == ["low", "high"]
  # A rougher copy keeps which node each triangle is part of
  @test rough(m, 12).look.from == m.look.from[stl.snapped(m, 16f0)[3]]
end
"The pixels of the colour over the lit parts of the viewer `v`, as 0xAARRGGBB, in the order of `v.picture.which`"
glowing(v) = begin
  p = v.picture
  w, h = p.of[end-1], p.of[end]
  buffer = zeros(UInt32, w * h)
  info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_BGRA_8888, Skia.SK_ALPHA_TYPE_PREMUL, w, h))
  GC.@preserve info buffer Skia.sk_image_read_pixels(p.glow, pointer_from_objref(info), pointer(buffer), Csize_t(4w),
                                                     Cint(0), Cint(0), Skia.sk_image_caching_hint_t(0))
  buffer
end
alpha(x) = x >> 24
strength(a) = round(UInt32, 255a)

let v = STLViewer(joinpath(dir, "named.glb")), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  @test v.picture.glow == C_NULL
  v.lit = n -> get(n, "name", "") == "high"
  frame(w)
  p, from = v.picture, v.model.look.from
  @test p.glow != C_NULL
  # Both boxes show, and the colour is over the high one only
  high = [t > 0 && from[t] == 2 for t in p.which]
  @test count(high) > 1000 && count(t -> t > 0 && from[t] == 1, p.which) > 1000
  over = glowing(v)
  @test (over .!= 0) == high
  # Most of it lets the model show through, and its edge is stronger
  @test Set(alpha.(over[high])) == Set(strength.((stl.GLOW_FILL, stl.GLOW_EDGE)))
  @test count(==(strength(stl.GLOW_FILL)), alpha.(over)) > count(==(strength(stl.GLOW_EDGE)), alpha.(over))
  # It's made again only when what's lit changes
  was = p.glow_of
  frame(w)
  @test p.glow_of === was
  # From straight above, the high box hides the low one. A lit part that's hidden shows through, fainter.
  v.tilt = 90.0
  v.lit = n -> get(n, "name", "") == "low"
  frame(w)
  @test p.glow_of !== was && p.glow != C_NULL
  @test !any(t -> t > 0 && from[t] == 1, p.which)
  over = glowing(v)
  @test count(!=(0), over) > 1000
  @test Set(alpha.(filter(!=(0), over))) == Set(strength.((stl.HIDDEN_FILL, stl.HIDDEN_EDGE)))
  v.lit = n -> false
  frame(w)
  @test p.glow == C_NULL
  v.lit = nothing
  frame(w)
  @test p.glow == C_NULL
end

# A viewer with a `pick` gives it the node of the part that a left click is on, and nothing for a click on no
# part. The left button doesn't turn the model then: the right button does.
let v = STLViewer(joinpath(dir, "named.glb")), w = Window(Box(width(400px), v), size=(440px, 440px)), picked = Any[]
  # Press `button` where the picture shows a pixel that `want` is true for, drag 40 px right and let go
  drag!(want, button) = begin
    p, area = v.picture, rect(v).children[1]
    pw, ph = p.of[end-1], p.of[end]
    i = findfirst(want, p.which) - 1
    at = move!(w, (area.left + (i % pw + 0.5) * area.width / pw, area.top + (i ÷ pw + 0.5) * area.height / ph))
    w.keys |= button
    onkey(w, KeyPress{button}(0, w))
    move!(w, (at[1] + 40px, at[2]))
    w.keys ⊻= button
    onkey(w, KeyRelease{button}(0, w))
    frame(w)
  end
  frame(w)
  from = v.model.look.from
  # With no `pick` the right button does nothing
  q0 = stl.orient_of(v)
  drag!(t -> t > 0, Keys.mouse_right)
  @test stl.orient_of(v) == q0
  v.pick = n -> push!(picked, n)
  for name in ("high", "low")
    drag!(t -> t > 0 && v.model.look.nodes[from[t]]["name"] == name, Keys.mouse_left)
    @test picked[end]["name"] == name
    @test stl.orient_of(v) == q0
  end
  drag!(==(0), Keys.mouse_left)
  @test picked[end] === nothing && length(picked) == 3
  drag!(t -> t > 0, Keys.mouse_right)
  @test stl.orient_of(v) != q0 && length(picked) == 3
end

# A model with no materials has nothing behind it but the page
let v = STLViewer(joinpath(dir, "box.stl")), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  @test picture(v)[1, 1] == picture(v)[end, end] == 0
end

# A model with materials is drawn with fewer pixels while it turns, and in full again when it stops
let v = STLViewer(joinpath(dir, "box.glb"), height=1100px), w = Window(Box(width(1200px), v), size=(1300px, 1300px))
  frame(w)
  still = length(v.picture.pixels)
  click!(w, v)
  press!(w, Keys.right)
  @test length(v.picture.pixels) < still
  v.moved = 0.0
  frame(w)
  @test length(v.picture.pixels) == still
end

# The model grows towards the mouse, so the part under the mouse stays under it. A drag then turns the model
# round the part that was pressed. As the model gets small again, the part under the mouse stays under it too.
let v = STLViewer(joinpath(dir, "box.glb")), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  area = rect(v).children[1]
  # A place on the lower box, right of the middle of the view and below it
  at = (area.left + area.width / 2 + 20px, area.top + area.height / 2 + 100px)
  from = stl.from_middle(area, at)
  part = stl.point(v, area, from)
  @test all(isapprox.(stl.place(v, area, part), from, atol=0.01))
  move!(w, at)
  holding(() -> onscroll(w, Vec2{px}(0px, 5px)), w, (Keys.cmd,))
  @test v.zoom > 1.5 && v.focus != (0f0, 0f0, 0f0)
  @test all(isapprox.(stl.place(v, area, part), from, atol=0.01))
  # The part is on the box's surface, so a press there finds the same part
  frame(w)
  let p = picture(v), x = p[round(Int, end / 2 + from[2] * size(p, 1) / area.height.value), round(Int, end / 2 + from[1] * size(p, 2) / area.width.value)]
    @test red(x) > 2green(x)
  end
  q0 = stl.orient_of(v)
  w.keys |= Keys.mouse_left
  onkey(w, KeyPress{Keys.mouse_left}(0, w))
  @test all(isapprox.(v.pivot, part, atol=0.02))
  move!(w, (at[1] + 60px, at[2] - 30px))
  w.keys ⊻= Keys.mouse_left
  onkey(w, KeyRelease{Keys.mouse_left}(0, w))
  step = hypot(15.0, -7.5)
  @test all(isapprox.(stl.orient_of(v), stl.qnorm(stl.qmul(q0, stl.qaxis((7.5 / step, 0.0, -15.0 / step), step))), atol=1e-12))
  @test all(isapprox.(stl.place(v, area, v.pivot), from, atol=0.01))
  under = stl.from_middle(area, w.mouse)
  part = stl.point(v, area, under)
  holding(() -> onscroll(w, Vec2{px}(0px, -30px)), w, (Keys.cmd,))
  @test v.zoom == stl.SMALLEST
  @test all(isapprox.(stl.place(v, area, part), under, atol=0.01))
  # The mouse that stays in one place makes it bigger and smaller again, and it's back where it was
  was = v.focus
  holding(() -> onscroll(w, Vec2{px}(0px, 8px)), w, (Keys.cmd,))
  holding(() -> onscroll(w, Vec2{px}(0px, -8px)), w, (Keys.cmd,))
  @test all(isapprox.(v.focus, was, atol=1e-5))
end

# ⇧ and a drag move the model across the view, and so does a drag with the middle button. The part that
# was pressed moves as far as the mouse. Neither turns the model. On a page, two fingers on the trackpad
# scroll the page and leave the model alone.
let v = STLViewer(joinpath(dir, "box.glb")), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  turn, tilt = v.turn, v.tilt
  at = move!(w, v)
  area = rect(v).children[1]
  holding(w, (Keys.shft,)) do
    w.keys |= Keys.mouse_left
    onkey(w, KeyPress{Keys.mouse_left}(0, w))
    move!(w, (at[1] + 30px, at[2] - 12px))
    move!(w, (at[1] + 50px, at[2] + 20px))
    w.keys ⊻= Keys.mouse_left
    onkey(w, KeyRelease{Keys.mouse_left}(0, w))
  end
  @test all(isapprox.(stl.place(v, area, v.pivot), stl.from_middle(area, (at[1] + 50px, at[2] + 20px)), atol=0.01))
  @test (v.turn, v.tilt) == (turn, tilt)
  # A drag with ⇧ and ⌘ isn't one with ⇧, so it turns the model
  q0 = stl.orient_of(v)
  holding(w, (Keys.shft, Keys.cmd)) do
    w.keys |= Keys.mouse_left
    onkey(w, KeyPress{Keys.mouse_left}(0, w))
    move!(w, (at[1] + 70px, at[2] + 20px))
    w.keys ⊻= Keys.mouse_left
    onkey(w, KeyRelease{Keys.mouse_left}(0, w))
  end
  @test all(isapprox.(stl.orient_of(v), stl.qnorm(stl.qmul(q0, stl.qaxis((0.0, 0.0, -1.0), 5.0))), atol=1e-12))
  q1 = stl.orient_of(v)
  w.keys |= Keys.mouse_middle
  onkey(w, KeyPress{Keys.mouse_middle}(0, w))
  move!(w, (at[1] + 40px, at[2] + 30px))
  w.keys ⊻= Keys.mouse_middle
  @test all(isapprox.(stl.place(v, area, v.pivot), stl.from_middle(area, (at[1] + 40px, at[2] + 30px)), atol=0.01))
  @test stl.orient_of(v) == q1
  # Once the button is up, the mouse moves nothing
  focus = v.focus
  move!(w, at)
  @test v.focus == focus
  zoom = v.zoom
  onscroll(w, Vec2{px}(3px, 2px), false)
  @test (v.focus, v.zoom) == (focus, zoom)
  # A model that's moved a long way stops while the point that the eye looks at is still in the ball round it
  holding(w, (Keys.shft,)) do
    w.keys |= Keys.mouse_left
    onkey(w, KeyPress{Keys.mouse_left}(0, w))
    move!(w, (at[1] + 5000px, at[2]))
    w.keys ⊻= Keys.mouse_left
    onkey(w, KeyRelease{Keys.mouse_left}(0, w))
  end
  @test isapprox(stl.dot(v.focus, v.focus), 1, atol=1e-5)
  # Two clicks put it back in the middle
  move!(w, v)
  click!(w, v)
  click!(w, v)
  @test v.focus == (0f0, 0f0, 0f0)
end

# A drag that lets go while the mouse still moves leaves the model going on, as fast as the drag's last moves
# went. A drag that turns it keeps turning it, and one that moves it across the view keeps moving it. The coast
# slows, and stops by itself. A press stops it at once, and so does code that moves the model.
let v = STLViewer(joinpath(dir, "box.glb")), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  at = move!(w, v)
  area = rect(v).children[1]
  "Drag with `button`, 10 px right each 30 ms, three times, and let go at once"
  fling!(button) = begin
    move!(w, at)
    w.keys |= button
    onkey(w, KeyPress{button}(0, w))
    for i in 1:3
      sleep(0.03)
      w.mouse = Vec2{px}(at[1] + 10px * i, at[2])
      onmouse(w, MouseMove(w.mouse, w))
    end
    w.keys ⊻= button
    onkey(w, KeyRelease{button}(0, w))
  end
  q0 = stl.orient_of(v)
  fling!(Keys.mouse_left)
  q_after = stl.qnorm(stl.qmul(q0, stl.qaxis((0.0, 0.0, -1.0), 7.5)))
  @test all(isapprox.(stl.orient_of(v), q_after, atol=1e-12))
  @test !v.pans && v.coast[1] > 0 && v.coast[2] == 0
  sleep(0.05)
  frame(w)
  # The coast keeps rotating in the same direction past 7.5°
  angle_from(a, b) = 2 * acosd(clamp(abs(sum(a .* b)), 0.0, 1.0))
  @test angle_from(q0, stl.orient_of(v)) > 7.5
  # A press stops it, and a release with no move between doesn't start it again
  w.keys |= Keys.mouse_left
  onkey(w, KeyPress{Keys.mouse_left}(0, w))
  @test v.coast == (0.0, 0.0)
  w.keys ⊻= Keys.mouse_left
  onkey(w, KeyRelease{Keys.mouse_left}(0, w))
  q_stopped = stl.orient_of(v)
  frame(w)
  @test v.coast == (0.0, 0.0) && stl.orient_of(v) == q_stopped
  # A drag with the middle button moves the model across the view, and it glides on the same way. So does one with ⇧.
  for drag in (() -> fling!(Keys.mouse_middle), () -> holding(() -> fling!(Keys.mouse_left), w, (Keys.shft,)))
    drag()
    @test v.pans && v.coast[1] > 0 && v.coast[2] == 0
    q_pan, was = stl.orient_of(v), stl.place(v, area, v.pivot)
    sleep(0.05)
    frame(w)
    @test stl.orient_of(v) == q_pan && stl.place(v, area, v.pivot)[1] > was[1] + 1
    click!(w, v)
  end

  # No frame is drawn from here on, so these times can be made up. They're small, so that they add up exactly.
  # The speed is how far the drag's last moves went over the time that they took: here 8 px right and 4 px down
  # for each 10 ms, which turn the model 2° and tilt it 1°. The window takes in moves a few at once, between
  # frames, so a few have one time.
  stl.reset!(v)
  v.pans = false
  t = 1000.0
  v.moves = [(t, 0.0, 0.0)]
  foreach(_ -> stl.moved_by!(v, t + 0.03, 8.0, 4.0), 1:3)
  foreach(_ -> stl.moved_by!(v, t + 0.06, 8.0, 4.0), 1:3)
  stl.let_go!(v, t + 0.07)
  @test all(isapprox.(v.coast, (800.0, 400.0)))
  @test isempty(v.moves)
  # After `SLOW` seconds it's 1/e as fast, and has gone (1 - 1/e) as far as its first speed goes in that time.
  # It goes as far in two frames as in one frame that takes as long as both.
  q0 = stl.orient_of(v)
  stl.coast!(v, t + 0.07 + stl.SLOW / 2)
  stl.coast!(v, t + 0.07 + stl.SLOW)
  total = stl.TURN * hypot(800.0, 400.0) * stl.SLOW * (1 - exp(-1))
  axis = (-400.0 / hypot(800.0, 400.0), 0.0, -800.0 / hypot(800.0, 400.0))
  @test all(isapprox.(stl.orient_of(v), stl.qnorm(stl.qmul(q0, stl.qaxis(axis, total))), atol=1e-10))
  @test all(isapprox.(v.coast, (800.0, 400.0) ./ ℯ))
  # It stops by itself
  stl.coast!(v, t + 10)
  @test v.coast == (0.0, 0.0)

  # Only the last 0.1 s of the drag count: it went at 400 px a second, then at 1600
  t = 1000.0
  v.moves = [(t, 0.0, 0.0)]
  foreach(k -> stl.moved_by!(v, t + k / 100, k <= 20 ? 4.0 : 16.0, 0.0), 1:30)
  stl.let_go!(v, t + 0.305)
  @test all(isapprox.(v.coast, (1600.0, 0.0)))
  v.coast = (0.0, 0.0)

  # Over the top pole it tumbles smoothly without clamping vertical coast speed
  v.turn, v.tilt = 0.0, 80.0
  t = 1000.0
  v.moves = [(t, 0.0, 0.0), (t + 0.05, 20.0, 120.0)]
  stl.let_go!(v, t + 0.05)
  stl.coast!(v, t + 0.5)
  _, up_over, _ = stl.sight(stl.orient_of(v))
  @test up_over[3] < 0 && v.coast[2] > 0 && v.coast[1] > 0
  # Code that turns the model stops it, as a button that shows it from one side does
  v.turn = 0.0
  stl.coast!(v, t + 0.6)
  @test v.coast == (0.0, 0.0) && v.turn == 0

  # A flick goes no faster than `FASTEST`
  t = 1000.0
  v.moves = [(t, 0.0, 0.0), (t + 0.03, 200.0, 0.0)]
  stl.let_go!(v, t + 0.03)
  @test v.coast[1] ≈ stl.FASTEST
  v.coast = (0.0, 0.0)
  # A drag whose mouse was still before it let go doesn't leave it coasting, and nor does one too short to time
  v.moves = [(t, 0.0, 0.0), (t + 0.05, 20.0, 0.0)]
  stl.let_go!(v, t + 0.05 + 2stl.STILL)
  @test v.coast == (0.0, 0.0)
  v.moves = [(t, 0.0, 0.0), (t + stl.SHORTEST / 2, 20.0, 0.0)]
  stl.let_go!(v, t + stl.SHORTEST / 2)
  @test v.coast == (0.0, 0.0)

  # A coast across the view moves the part that was pressed as a drag does, and doesn't turn the model
  stl.reset!(v)
  v.pivot = stl.point(v, area, (0.0, 0.0))
  v.pans = true
  t = 1000.0
  v.moves = [(t, 0.0, 0.0)]
  foreach(k -> stl.moved_by!(v, t + k / 100, 2.0, -1.0), 1:5)
  stl.let_go!(v, t + 0.05)
  @test all(isapprox.(v.coast, (200.0, -100.0)))
  turn, was = v.turn, stl.place(v, area, v.pivot)
  stl.coast!(v, t + 0.05 + stl.SLOW)
  went = stl.place(v, area, v.pivot) .- was
  @test all(isapprox.(went, (200.0, -100.0) .* (stl.SLOW * (1 - exp(-1))), atol=0.01))
  @test v.turn == turn
  # Code that moves the model stops it
  v.focus = Vec((0f0, 0f0, 0f0))
  stl.coast!(v, t + 0.05 + 2stl.SLOW)
  @test v.coast == (0.0, 0.0) && v.focus == Vec((0f0, 0f0, 0f0))
  # At the edge of the ball round the model it can go no further, so it stops there
  v.moves = [(t, 0.0, 0.0), (t + 0.03, 200.0, 0.0)]
  stl.let_go!(v, t + 0.03)
  stl.coast!(v, t + 1.03)
  @test v.coast == (0.0, 0.0)
end

# A material can have a picture that's wrapped round the model. This square
# faces the front. Its picture is green on the left and blue on the right, and
# each corner of the square says where in the picture it is.

"A PNG `w` pixels wide and `h` tall, with the colour that `colour(x, y)` gives each pixel as 0xAARRGGBB"
png(colour, w, h) = begin
  pixels = UInt32[colour(x, y) for y in 0:h-1 for x in 0:w-1]
  info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_BGRA_8888, Skia.SK_ALPHA_TYPE_PREMUL, w, h))
  GC.@preserve info pixels begin
    data = Skia.sk_data_new_with_copy(pointer(pixels), UInt64(4w * h))
    image = Skia.sk_image_new_raster_data(info, data, Csize_t(4w))
    encoded = Skia.sk_encode_png(C_NULL, image, Int32(6))
    out = copy(unsafe_wrap(Array, Ptr{UInt8}(Skia.sk_data_get_data(encoded)), Skia.sk_data_get_size(encoded)))
    Skia.sk_data_unref(encoded)
    Skia.sk_image_unref(image)
    Skia.sk_data_unref(data)
    out
  end
end

const halves = png((x, y) -> x < 8 ? 0xff00ff00 : 0xff0000ff, 16, 16)
const square_bytes = vcat(bytes(-1f0, -1f0, 0f0, 1f0, -1f0, 0f0, 1f0, 1f0, 0f0, -1f0, 1f0, 0f0,   # the corners, from the bottom left round to the top left
                                0f0, 1f0, 1f0, 1f0, 1f0, 0f0, 0f0, 0f0,                           # where each is in the picture, whose top is 0
                                0x00, 0x01, 0x02, 0x00, 0x02, 0x03, 0x00, 0x00), halves)

glb(joinpath(dir, "square.glb"), """
{"asset": {"version": "2.0"},
 "nodes": [{"mesh": 0}],
 "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "TEXCOORD_0": 1}, "indices": 2, "material": 0}]}],
 "materials": [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0}, "metallicFactor": 0}}],
 "textures": [{"source": 0, "sampler": 0}],
 "samplers": [{"wrapS": 33071, "wrapT": 33071}],
 "images": [{"bufferView": 3, "mimeType": "image/png"}],
 "accessors": [{"bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3"},
               {"bufferView": 1, "componentType": 5126, "count": 4, "type": "VEC2"},
               {"bufferView": 2, "componentType": 5121, "count": 6, "type": "SCALAR"}],
 "bufferViews": [{"buffer": 0, "byteLength": 48}, {"buffer": 0, "byteOffset": 48, "byteLength": 32},
                 {"buffer": 0, "byteOffset": 80, "byteLength": 6}, {"buffer": 0, "byteOffset": 88, "byteLength": $(length(halves))}],
 "buffers": [{"byteLength": $(length(square_bytes))}]}
""", square_bytes)

let v = STLViewer(joinpath(dir, "square.glb"), turn=0.0, tilt=0.0), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  @test v.model isa Mesh && triangles(v.model) == 2
  look = v.model.look
  @test look.materials[2].base.image == 1 && length(look.textures) == 1
  # The picture is kept at its own size and at each half of it, down to one pixel
  @test [(l.w, l.h) for l in look.textures[1].levels] == [(16, 16), (8, 8), (4, 4), (2, 2), (1, 1)]
  p = picture(v)
  left, right = p[end÷2, end÷2-size(p, 1)÷6], p[end÷2, end÷2+size(p, 1)÷6]
  @test green(left) > 100 && green(left) > 3blue(left) && green(left) > 3red(left)
  @test blue(right) > 100 && blue(right) > 3green(right) && blue(right) > 3red(right)
end

# A big model with materials has a rougher copy too, which keeps what each triangle is made of
let around = 300, up = 150
  at(i, j) = (θ = π * j / up; φ = 2π * i / around; Vec((sin(θ) * cos(φ), sin(θ) * sin(φ), cos(θ))))
  ball = Vec[]
  for i in 0:around-1, j in 0:up-1
    push!(ball, at(i, j), at(i, j + 1), at(i + 1, j + 1), at(i, j), at(i + 1, j + 1), at(i + 1, j))
  end
  half = length(ball) ÷ 6
  gold = GLTF.Material((1f0, 0.8f0, 0.3f0), 1f0, 0.3f0, (0f0, 0f0, 0f0), GLTF.BARE, GLTF.BARE, GLTF.BARE, GLTF.BARE, 1f0, GLTF.BARE, 1f0, 0)
  m = Mesh(GLTF.Model(ball, copy(ball), NTuple{2,Float32}[], Vec[], vcat(fill(Int32(1), half), fill(Int32(2), half)), [GLTF.PLAIN, gold], Vector{UInt8}[]))
  @test triangles(m) > 80_000
  # The triangles with no area at the ball's top and bottom are gone, and so is what they were made of
  @test length(m.look.made_of) == triangles(m) && length(m.look.normals) == 3triangles(m)
  r = rough(m, 20_000)
  @test 2000 < triangles(r) <= 20_000
  @test length(r.look.made_of) == triangles(r) && length(r.look.normals) == 3triangles(r)
  @test Set(r.look.made_of) == Set(Int32[1, 2])
end

# A viewer that fills its room is as big as the window. A scroll makes its model bigger, from a mouse's wheel
# or from two fingers on a trackpad, and moves it nowhere.
let v = STLViewer(joinpath(dir, "box.glb"), fill=true), w = Window(v, size=(500px, 440px))
  frame(w)
  r = rect(v)
  @test (r.left, r.top, r.width, r.height) == (0px, 0px, 500px, 440px)
  # The model has all of that but the line under it that says what it is
  area = r.children[1]
  @test area.width == 500px && 380px < area.height < 440px
  move!(w, v)
  onscroll(w, Vec2{px}(0px, 2px), false)
  @test v.zoom > 1
  zoom = v.zoom
  onscroll(w, Vec2{px}(0px, 2px), true)
  @test v.zoom > zoom
  # A scroll across, as from the thumb wheel of a mouse, neither zooms nor moves the model
  zoom, focus = v.zoom, v.focus
  onscroll(w, Vec2{px}(3px, 0px), false)
  @test v.zoom ≈ zoom && all(isapprox.(v.focus, focus))
  holding(() -> onscroll(w, Vec2{px}(0px, 2px), false), w, (Keys.cmd,))
  @test v.zoom > zoom
  # With another key held, a scroll does nothing to the model
  zoom, focus = v.zoom, v.focus
  holding(() -> onscroll(w, Vec2{px}(3px, 2px), false), w, (Keys.opt,))
  @test (v.zoom, v.focus) == (zoom, focus)
end

# A file can give its model a sky, and a light that shines one way, like the Sun. This sky is blue above
# the level of the eye and green below it. The sky shows behind the model, in place of the studio's wall.
const sky_picture = png((x, y) -> y < 16 ? 0xff2040ff : 0xff20c040, 64, 32)
const sky_bytes = vcat(box_bytes, sky_picture)
glb(joinpath(dir, "sky.glb"), """
{"asset": {"version": "2.0"}, "extensionsUsed": ["KHR_lights_punctual"],
 "extensions": {"KHR_lights_punctual": {"lights": [{"type": "directional", "color": [1, 0.5, 0.25], "intensity": 4}]}},
 "scene": 0, "scenes": [{"nodes": [0, 1], "extras": {"sky": {"image": 0}}}],
 "nodes": [{"mesh": 0}, {"rotation": [-0.7071068, 0, 0, 0.7071068], "extensions": {"KHR_lights_punctual": {"light": 0}}}],
 "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 1}]}],
 "images": [{"bufferView": 2, "mimeType": "image/png"}],
 "accessors": [{"bufferView": 0, "componentType": 5126, "count": 8, "type": "VEC3"},
               {"bufferView": 1, "componentType": 5123, "count": 36, "type": "SCALAR"}],
 "bufferViews": [{"buffer": 0, "byteLength": 96}, {"buffer": 0, "byteOffset": 96, "byteLength": 72},
                 {"buffer": 0, "byteOffset": 168, "byteLength": $(length(sky_picture))}],
 "buffers": [{"byteLength": $(length(sky_bytes))}]}
""", sky_bytes)

let g = GLTF.model(joinpath(dir, "sky.glb"))
  @test g.sky == 1 && !isempty(g.pictures[1])
  # The light's node is turned to shine straight down, so the way to it is up, which is z in the viewer
  @test all(isapprox.(g.sun, (0f0, 0f0, 1f0), atol=1f-5))
  @test g.sunlight == (4f0, 2f0, 1f0)
  # A file with no sky and no light has neither
  plain = GLTF.model(joinpath(dir, "box.glb"))
  @test plain.sky == 0 && plain.sunlight == (0f0, 0f0, 0f0)
end

let v = STLViewer(joinpath(dir, "sky.glb"), tilt=0.0), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  sky = v.model.look.sky
  @test sky !== nothing && read_gltf(joinpath(dir, "box.glb")).look.sky === nothing
  # The sky is kept at smaller and smaller sizes, down to one colour, for surfaces that are rougher and rougher
  @test size.(sky.seen, 1) == [256, 128, 64, 32, 16, 8, 4, 2, 1]
  # Light falls from the blue half on a surface that faces up, and from the green half on one that faces down
  let above = stl.glimpse(sky.falls, (0f0, 0f0, 1f0)), below = stl.glimpse(sky.falls, (0f0, 0f0, -1f0))
    @test above[3] > 2above[2] && below[2] > 2below[3]
  end
  # The eye is level, so the sky behind the model is blue in the top of the view and green in the bottom
  p = picture(v)
  top, bottom = p[2, 2], p[end-1, 2]
  @test blue(top) > 200 && blue(top) > 2green(top)
  @test green(bottom) > 150 && green(bottom) > 2blue(bottom)
  # The sky turns as the model turns: from high above, all of it that shows is below the level of the eye
  v.tilt = 60.0
  frame(w)
  @test green(picture(v)[2, 2]) > 2blue(picture(v)[2, 2])
  v.tilt = 0.0
  frame(w)
  @test picture(v)[2, 2] == top
  # The sky is far away, so it doesn't grow as the model grows
  move!(w, v)
  holding(() -> onscroll(w, Vec2{px}(0px, 2px)), w, (Keys.cmd,))
  v.moved = 0.0
  frame(w)
  @test v.zoom > 1 && picture(v)[2, 2] == top
end

# A file can hold a camera. The viewer then starts as the camera sees the model: from its side, as high and as big.
# This one is 100 from the middle of the box, level with it, at its +x side, and looks back along -x.
camera_text(far, fov=0.5) = replace(box_text(), "\"nodes\": [{\"mesh\": 0}, {\"mesh\": 0, \"translation\": [0, 100, 0]}]" =>
  """"nodes": [{"mesh": 0}, {"camera": 0, "translation": [$(10 + far), 15, 20], "rotation": [0, 0.7071068, 0, 0.7071068]}],
  "cameras": [{"type": "perspective", "perspective": {"yfov": $fov, "znear": 1}}]""")
glb(joinpath(dir, "camera.glb"), camera_text(100), box_bytes)
glb(joinpath(dir, "far camera.glb"), camera_text(200), box_bytes)

let g = GLTF.model(joinpath(dir, "camera.glb"))
  # It looks along the box's -x, which is -x in the viewer too
  @test all(isapprox.(g.gaze, (-1f0, 0f0, 0f0), atol=1f-5)) && g.fov == 0.5f0
  @test GLTF.model(joinpath(dir, "box.glb")).gaze == (0f0, 0f0, 0f0)
  turn, tilt, zoom = read_gltf(joinpath(dir, "camera.glb")).seen
  @test isapprox(turn, 270, atol=1e-3) && isapprox(tilt, 0, atol=1e-3)
  # Twice as far away, the model is half as big
  @test isapprox(read_gltf(joinpath(dir, "far camera.glb")).seen[3], zoom / 2, rtol=1e-4)
  @test read_gltf(joinpath(dir, "box.glb")).seen === nothing
end

let v = STLViewer(joinpath(dir, "camera.glb")), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  @test (v.turn, v.tilt, v.zoom) == read_gltf(joinpath(dir, "camera.glb")).seen
  # Two clicks put it back as the camera saw it
  v.turn, v.zoom = 10.0, 3.0
  stl.reset!(v)
  @test (v.turn, v.tilt, v.zoom) == read_gltf(joinpath(dir, "camera.glb")).seen
  # A viewer that's made with a turn, a tilt or a zoom of its own keeps it
  own = STLViewer(joinpath(dir, "camera.glb"), turn=120.0)
  frame(Window(Box(width(400px), own), size=(440px, 440px)))
  @test (own.turn, own.tilt, own.zoom) == (120.0, 22.0, 1.0)
end

# A model that code makes has no file. The viewer takes the bytes of a .glb file, and a newer model the same way.
let sky = read(joinpath(dir, "sky.glb")), box = read(joinpath(dir, "box.glb"))
  @test GLTF.model(box).points == GLTF.model(joinpath(dir, "box.glb")).points
  v = STLViewer(path="made.jl", turn=10.0)
  w = Window(Box(width(400px), v), size=(440px, 440px))
  @test show!(v, sky) === v && v.model isa Mesh
  frame(w)
  first = v.model
  v.turn, v.zoom = 75.0, 2.0
  # A newer model takes its place, and stays turned as it was. A picture that both have is read once, and so is the sky.
  show!(v, sky)
  @test v.model !== first && v.model.look.textures[1] === first.look.textures[1] && v.model.look.sky === first.look.sky
  @test (v.turn, v.zoom) == (75.0, 2.0)
  frame(w)
  # A model with no sky stands in the studio again
  show!(v, box)
  @test v.model isa Mesh && v.model.look.sky === nothing && triangles(v.model) == 24
  frame(w)
  # Bytes that hold no model give a sentence, which the viewer shows
  show!(v, UInt8[1, 2, 3])
  @test v.model isa String
  frame(w)
end

# With no line under it, the model is all that the viewer shows
let v = STLViewer(joinpath(dir, "box.glb")), w = Window(v, size=(440px, 440px))
  frame(w)
  with_foot = rect(v).height
  @test length(rect(v).children) == 2
  v.foot = false
  frame(w)
  # Its line is 1px wide, above the model and below it
  @test length(rect(v).children) == 1 && rect(v).height == v.height + 2px < with_foot
end

# A sheet 70 wide, and 24 strips that cover it, 0.002 nearer the eye. Seen close, each of the sheet's two triangles
# is far wider than the view. Only the strips show: the sums that say which surface is nearer are exact enough.
let strips = 24, wide = 70f0 / 24
  quad(x0, x1, y) = Vec[(x0, y, -3.8f0), (x1, y, -3.8f0), (x1, y, 3.8f0), (x0, y, -3.8f0), (x1, y, 3.8f0), (x0, y, 3.8f0)]
  m = Mesh(vcat(quad(-35f0, 35f0, 0f0), (quad(-35f0 + (k - 1) * wide, -35f0 + k * wide, -0.002f0) for k in 1:strips)...))
  @test triangles(m) == 2 + 2strips
  w, h = 2200, 1200
  which, depth, pixels = zeros(Int32, w * h), zeros(Float32, w * h), zeros(UInt32, w * h)
  for (turn, zoom) in ((35.0, 16.0), (35.0, 60.0))
    focal, eye = Float32(stl.lens(h)), stl.eye_at(turn, 22.0, stl.HOME / zoom)
    stl.see!(which, depth, w, h, m, eye, focal, w / 2f0, h / 2f0)
    @test count(>(2), which) > w * h ÷ 4 && count(t -> t == 1 || t == 2, which) == 0
    # A model with no materials is drawn by `render!`. Its picture is the same with the sheet as without it.
    colour = Vec((0.5f0, 0.6f0, 0.8f0))
    stl.render!(pixels, depth, w, h, Mesh(m.corners[7:end], m.normals[3:end], m.size), eye, focal, w / 2f0, h / 2f0, colour)
    alone = copy(depth)
    stl.render!(pixels, depth, w, h, m, eye, focal, w / 2f0, h / 2f0, colour)
    @test count(>(0f0), depth) > w * h ÷ 4 && depth == alone
  end
end

# Fit: a flat model, like a floor plan, fills the room that the view leaves, and not just its ball. It's 10 wide,
# 5 deep and 0.2 tall. The view is 600 by 400 px, and 50 px of its top and 60 px of its bottom are covered.
let c = [(x, y, z) for z in (0f0, 0.2f0), y in (0f0, 5f0), x in (0f0, 10f0)],
    slab = Vec[c[i] for (a, b, c_, d) in sides for i in (a, b, c_, a, c_, d)],
    v = STLViewer(model=Mesh(slab), given=true), area = (width=600px, height=400px)
  insets, margin = (50.0, 0.0, 60.0, 0.0), 16.0
  room = (-300 + margin, 300 - margin, -200 + 50 + margin, 200 - 60 - margin)   # left, right, top and bottom, from the middle
  for (turn, tilt) in ((0.0, 90.0), (35.0, 22.0), (0.0, 0.0), (90.0, 0.0))
    v.turn, v.tilt = turn, tilt
    stl.fit_model!(v, 600, 400; insets, margin)
    xs = [stl.place(v, area, p)[1] for p in v.model.corners]
    ys = [stl.place(v, area, p)[2] for p in v.model.corners]
    # All of it is in the room, and it reaches both sides of the room one way or the other
    @test minimum(xs) >= room[1] - 0.01 && maximum(xs) <= room[2] + 0.01
    @test minimum(ys) >= room[3] - 0.01 && maximum(ys) <= room[4] + 0.01
    @test isapprox(minimum(xs), room[1], atol=0.01) && isapprox(maximum(xs), room[2], atol=0.01) ||
          isapprox(minimum(ys), room[3], atol=0.01) && isapprox(maximum(ys), room[4], atol=0.01)
    # It's in the middle of the room: the gaps at its two sides are the same
    @test isapprox(minimum(xs) - room[1], room[2] - maximum(xs), atol=0.01)
    @test isapprox(minimum(ys) - room[3], room[4] - maximum(ys), atol=0.01)
  end
  # Seen from above, it's twice as wide as it's deep, so it fills the room's width. Its ball would leave it half as wide.
  v.turn, v.tilt = 0.0, 90.0
  stl.fit_model!(v, 600, 400; insets, margin)
  @test v.zoom > 1.5
  # A model that isn't read yet fits its ball, in the middle of the room
  w = STLViewer(model="Not read yet")
  stl.fit_model!(w, 600, 400; insets, margin)
  @test all(isapprox.(stl.place(w, area, (0f0, 0f0, 0f0)), (0.0, -5.0), atol=1e-3)) && stl.SMALLEST <= w.zoom <= 1
end

# The eye sees as a camera does: a part that's nearer the eye looks bigger. As the eye goes nearer, that part
# grows more than one that's farther. Here two sticks as long as each other, one at the front and one at the back.
let stick(y) = Vec[(0f0, y, 0f0), (1f0, y, 0f0), (1f0, y, 0.01f0)],
    v = STLViewer(model=Mesh(vcat(stick(-5f0), stick(5f0))), given=true, turn=0.0, tilt=0.0), area = (width=600px, height=400px)
  front, back = v.model.corners[1:2], v.model.corners[4:5]
  long(p) = stl.place(v, area, p[2])[1] - stl.place(v, area, p[1])[1]
  far = long(front) / long(back)
  @test far > 1
  # The eye goes a third of the way to the middle, and stays in front of the front stick
  v.zoom = 1.5
  @test stl.ahead(front[1], stl.eye_of(v)) > 0
  @test long(front) / long(back) > 2far
end

# The eye can go in among the parts. A floor that reaches behind the eye shows from the bottom of the view to its
# far edge: the part in front of the eye is drawn, and the part behind it isn't.
let floor = Mesh(Vec[(-1f0, -1f0, 0f0), (1f0, -1f0, 0f0), (1f0, 1f0, 0f0), (-1f0, -1f0, 0f0), (1f0, 1f0, 0f0), (-1f0, 1f0, 0f0)])
  w, h = 300, 200
  which, depth, pixels = zeros(Int32, w * h), zeros(Float32, w * h), zeros(UInt32, w * h)
  # Just above the floor, looking along it and down a little
  eye, focal = stl.eye_at(0.0, 20.0, 0.05), Float32(stl.lens(h))
  @test stl.ahead(floor.corners[1], eye) < 0
  stl.see!(which, depth, w, h, floor, eye, focal, w / 2f0, h / 2f0)
  @test all(!=(0), which[end-w+1:end]) && all(==(0), which[1:w])
  stl.render!(pixels, depth, w, h, floor, eye, focal, w / 2f0, h / 2f0, (0.5f0, 0.6f0, 0.8f0))
  @test all(>(0f0), depth[end-w+1:end]) && all(==(0f0), depth[1:w])
end

# Lamps that are fixed to the model light it in place of the studio. The first lamp casts shadows. In box.glb a box
# hangs 70 above another one of the same size, so lit from straight above, the high box hides the low box's top.
let m = read_gltf(joinpath(dir, "box.glb")), above = stl.Shadows(m, Vec((0f0, 0f0, 1f0)))
  # The heights of the low box's bottom and top, and the high box's
  _, low, _, high = sort(unique(p[3] for p in m.corners))
  middle(z) = Vec((sum(p[1] for p in m.corners) / length(m.corners), sum(p[2] for p in m.corners) / length(m.corners), z))
  up = Vec((0f0, 0f0, 1f0))
  @test stl.sunlit(above, middle(high), up) ≈ 1 && stl.sunlit(above, middle(low), up) == 0
  # Far to the side there's no surface, so nothing is in shadow there
  @test stl.sunlit(above, middle(low) .+ Vec((5f0, 0f0, 0f0)), up) ≈ 1
  # A lamp low at the side casts the high box's shadow far past the low box
  @test stl.sunlit(stl.Shadows(m, Vec((0.958f0, 0f0, 0.287f0))), middle(low), up) ≈ 1
  # A lot of light shows as white, and none as black
  @test stl.filmic(Vec((100f0, 100f0, 100f0)), 1f0) == 0xffffffff && stl.filmic(Vec((0f0, 0f0, 0f0)), 1f0) == 0xff000000
end

let lamps(way) = Lamps([(way, (3, 3, 3))]; around=(0.2, 0.2, 0.2)),
    v = STLViewer(joinpath(dir, "box.glb"), tilt=45.0, lamps=lamps((0, 0, 1))), w = Window(Box(width(400px), v), size=(440px, 440px))
  frame(w)
  p = picture(v)
  which = permutedims(reshape(v.picture.which, size(p, 2), :))
  # Nothing shows behind the model, so the page shows there
  @test all(==(0x00000000), p[which .== 0])
  # The tops of the boxes face the lamp. The high one is bright and the low one is dark, in the high one's shadow.
  m = v.model
  _, below, _, above = sort(unique(p[3] for p in m.corners))
  at(z) = [t for t in eachindex(m.normals) if all(k -> m.corners[k][3] == z, 3t-2:3t)]
  high, low = at(above), at(below)
  reds(ts) = sort([red(p[i]) for i in eachindex(p) if which[i] in ts])
  median(xs) = xs[cld(length(xs), 2)]
  @test length(reds(high)) > 100 && length(reds(low)) > 100
  @test median(reds(high)) > 3median(reds(low))
  # Lit from low at the side, the low box's top is out of the shadow, and as bright as the high box's
  v.lamps = lamps((1, 0, 0.3))
  frame(w)
  p = picture(v)
  @test abs(median(reds(high)) - median(reds(low))) <= 2
end

# A part from an OBJ file can keep that file's shine in its material's extras. In the light of lamps it then shines
# as three.js shines an OBJ file's part. A material with no such shine has none.
glb(joinpath(dir, "shiny.glb"), replace(box_text(), "\"roughnessFactor\": 0.5}}" =>
  "\"roughnessFactor\": 0.5}, \"extras\": {\"blinnPhong\": {\"specular\": [0.5, 0.25, 0], \"shininess\": 12}}}"), box_bytes)
let shiny = read_gltf(joinpath(dir, "shiny.glb")).look.materials[2], plain = read_gltf(joinpath(dir, "box.glb")).look.materials[2]
  @test shiny.shine == (0.5f0, 0.25f0, 0f0) && shiny.shininess == 12
  @test plain.shininess == 0 && shiny.colour == plain.colour
end

let lit = stl.Lit(Lamps([((0, 0, 1), (1, 1, 1))]), nothing), up = Vec((0f0, 0f0, 1f0)), black = Vec((0f0, 0f0, 0f0)),
    shine = Vec((0.5f0, 0.5f0, 0.5f0))
  light(shininess, eye=up) = stl.pixel(lit, black, 0f0, 1f0, black, 1f0, shine, shininess, up, eye, up, up, up, up)
  # A black part, lit and seen from straight above, shows only its bright spot. That's the shine, a little more at a
  # slant, times a quarter of how sharp the spot is.
  slant = exp2(-5.55473f0 - 6.98316f0)
  bright = (0.5f0 + 0.5f0 * slant) * 0.25f0 * (30f0 / 2 + 1) / Float32(π)
  expected = stl.filmic(Vec((bright, bright, bright)), 1f0)
  @test abs(red(light(30f0)) - red(expected)) <= 1 && red(light(30f0)) > 150
  # A sharper spot is brighter in its middle and dimmer away from it: here, seen from 60° to the side
  aside = stl.unit(Vec((1.732f0, 0f0, 1f0)))
  @test red(light(100f0)) > red(light(10f0))
  @test red(light(100f0, aside)) < red(light(10f0, aside))
  # The same part with no OBJ file's shine reflects far less
  @test red(stl.pixel(lit, black, 0f0, 1f0, black, 1f0, black, 0f0, up, up, up, up, up, up)) < red(light(30f0)) ÷ 2
end

# --- GPU rendering (STLGL) parity & invariants -----------------------------------

@use "./STLGL" => STLGL

# On GPU, orbiting never degrades resolution (`sketched`) or decimates geometry (`turning`)
let v = STLViewer(joinpath(dir, "box.glb"))
  v.model = read_gltf(joinpath(dir, "box.glb"))
  stl.moved!(v)
  @test !v.on_gpu && stl.sketched(v)
  v.on_gpu = true
  @test !stl.sketched(v) && !stl.turning(v)
end

const TEST_CGL = "/System/Library/Frameworks/OpenGL.framework/OpenGL"
if Sys.isapple()
  let attrs = Int32[99, 0x4100, 73, 96, 0],
      pix = Ref{Ptr{Cvoid}}(C_NULL), n = Ref{Int32}(0)
    if ccall((:CGLChoosePixelFormat, TEST_CGL), Int32, (Ptr{Int32}, Ref{Ptr{Cvoid}}, Ref{Int32}), attrs, pix, n) == 0 && pix[] != C_NULL
      ctx = Ref{Ptr{Cvoid}}(C_NULL)
      ok = ccall((:CGLCreateContext, TEST_CGL), Int32, (Ptr{Cvoid}, Ptr{Cvoid}, Ref{Ptr{Cvoid}}), pix[], C_NULL, ctx) == 0
      ccall((:CGLReleasePixelFormat, TEST_CGL), Cvoid, (Ptr{Cvoid},), pix[])
      if ok && ctx[] != C_NULL
        was = ccall((:CGLGetCurrentContext, TEST_CGL), Ptr{Cvoid}, ())
        ccall((:CGLSetCurrentContext, TEST_CGL), Int32, (Ptr{Cvoid},), ctx[])
        d = STLGL.Drawer()
        try
          w, h = 240, 200
          focal, cx, cy = Float32(stl.lens(min(w, h))), Float32(w / 2), Float32(h / 2)
          eye = stl.eye_at(35.0, 28.0, stl.HOME)
          mean_interior_diff(a, b) = begin
            s = 0.0; k = 0
            for i in eachindex(a)
              ((a[i] >> 24) == 0xff && (b[i] >> 24) == 0xff) || continue
              s += (abs(red(a[i]) - red(b[i])) + abs(green(a[i]) - green(b[i])) + abs(blue(a[i]) - blue(b[i]))) / 3.0
              k += 1
            end
            (s / max(k, 1), k)
          end

          # 1. Plain STL mode (transparent background, eye-space key & fill light)
          m_stl = read_stl(joinpath(dir, "box.stl"))
          col = (0.5f0, 0.65f0, 0.8f0)
          STLGL.render!(d, w, h, m_stl, eye, focal, col, nothing, stl.KEY_LIGHT, stl.FILL_LIGHT, stl.SKY_VIEW, nothing, (0f0, 0f0, 1f0), 2, :stl)
          gp = STLGL.readback(d)
          cp = Vector{UInt32}(undef, w * h); cd = Vector{Float32}(undef, w * h)
          stl.render!(cp, cd, w, h, m_stl, eye, focal, cx, cy, col)
          @test gp[1] == 0x00000000 && gp[end] == 0x00000000
          md, k = mean_interior_diff(gp, cp)
          @test k > 1000 && md < 2.0

          # 2. Depth picking matches CPU linear eye-space depth
          g_depth = STLGL.depth_at(d, w ÷ 2, h ÷ 2)
          c_depth = 1.0 / Float64(cd[(h ÷ 2) * w + (w ÷ 2) + 1])
          @test g_depth !== nothing && abs(g_depth - c_depth) < 0.01
          @test STLGL.depth_at(d, 0, 0) === nothing

          # 3. Studio mode (grey gradient wall + specular studio reflection)
          m_box = read_gltf(joinpath(dir, "box.glb"))
          STLGL.render!(d, w, h, m_box, eye, focal, (0f0, 0f0, 0f0), nothing, stl.KEY_LIGHT, stl.FILL_LIGHT, stl.SKY_VIEW, nothing, (0f0, 0f0, 1f0), 2, :studio)
          gp = STLGL.readback(d)
          p = stl.Picture(); p.pixels = Vector{UInt32}(undef, w * h); p.depth = Vector{Float32}(undef, w * h)
          stl.render!(p, w, h, m_box, m_box.look, eye, focal, cx, cy)
          @test 60 < red(gp[1]) < red(gp[end]) < 200
          md, k = mean_interior_diff(gp, p.pixels)
          @test k > 1000 && md < 2.0

          # 4. Lamps mode with GPU shadows & ACES Filmic (transparent background)
          lamps = Lamps([((0, 0, 1), (3, 3, 3))]; around=(0.2, 0.2, 0.2))
          eye_top = stl.eye_at(35.0, 45.0, stl.HOME)
          STLGL.render!(d, w, h, m_box, eye_top, focal, (0f0, 0f0, 0f0), lamps, stl.KEY_LIGHT, stl.FILL_LIGHT, stl.SKY_VIEW, nothing, (0f0, 0f0, 1f0), 2, :lamps)
          gp = STLGL.readback(d)
          stl.render!(p, w, h, m_box, m_box.look, eye_top, focal, cx, cy; lamps=lamps, caster=m_box)
          @test gp[1] == 0x00000000 && gp[end] == 0x00000000
          md, k = mean_interior_diff(gp, p.pixels)
          @test k > 1000 && md < 3.0

          # 5. Textures (baseColorTexture on square.glb: green left, blue right)
          m_sq = read_gltf(joinpath(dir, "square.glb"))
          eye_front = stl.eye_at(0.0, 0.0, stl.HOME)
          STLGL.render!(d, w, h, m_sq, eye_front, focal, (0f0, 0f0, 0f0), nothing, stl.KEY_LIGHT, stl.FILL_LIGHT, stl.SKY_VIEW, nothing, (0f0, 0f0, 1f0), 2, :tex)
          gp_mat = permutedims(reshape(STLGL.readback(d), w, :))
          left_px, right_px = gp_mat[h ÷ 2, w ÷ 2 - w ÷ 6], gp_mat[h ÷ 2, w ÷ 2 + w ÷ 6]
          @test green(left_px) > 100 && green(left_px) > 3blue(left_px)
          @test blue(right_px) > 100 && blue(right_px) > 3green(right_px)

          # 6. Sky mode (blue top, green bottom)
          m_sky = read_gltf(joinpath(dir, "sky.glb"))
          STLGL.render!(d, w, h, m_sky, eye_front, focal, (0f0, 0f0, 0f0), nothing, stl.KEY_LIGHT, stl.FILL_LIGHT, stl.SKY_VIEW, nothing, (0f0, 0f0, 1f0), 2, :sky)
          gp_mat = permutedims(reshape(STLGL.readback(d), w, :))
          @test blue(gp_mat[2, 2]) > 200 && blue(gp_mat[2, 2]) > 2green(gp_mat[2, 2])
          @test green(gp_mat[end-1, 2]) > 150 && green(gp_mat[end-1, 2]) > 2blue(gp_mat[end-1, 2])

          # 7. Lit node highlight (visible + occluded accent tint)
          m_named = read_gltf(joinpath(dir, "named.glb"))
          STLGL.render!(d, w, h, m_named, eye, focal, (0f0, 0f0, 0f0), lamps, stl.KEY_LIGHT, stl.FILL_LIGHT, stl.SKY_VIEW, nothing, (0f0, 0.4f0, 1f0), 2, :unlit)
          base_px = STLGL.readback(d)
          STLGL.render!(d, w, h, m_named, eye, focal, (0f0, 0f0, 0f0), lamps, stl.KEY_LIGHT, stl.FILL_LIGHT, stl.SKY_VIEW, [2], (0f0, 0.4f0, 1f0), 2, :lit2)
          lit_px = STLGL.readback(d)
          # Highlighting node 2 tints many pixels toward blue while leaving empty corners clear
          @test lit_px[1] == 0x00000000
          @test count(i -> blue(lit_px[i]) > blue(base_px[i]) + 20, eachindex(lit_px)) > 500
          # Frame cache hit skips redundant re-render
          f_before = d.frame
          STLGL.render!(d, w, h, m_named, eye, focal, (0f0, 0f0, 0f0), lamps, stl.KEY_LIGHT, stl.FILL_LIGHT, stl.SKY_VIEW, [2], (0f0, 0.4f0, 1f0), 2, :lit2)
          @test d.frame == f_before
        finally
          STLGL.free!(d)
          ccall((:CGLSetCurrentContext, TEST_CGL), Int32, (Ptr{Cvoid},), was)
          ccall((:CGLDestroyContext, TEST_CGL), Int32, (Ptr{Cvoid},), ctx[])
        end
      end
    end
  end
end

# Quaternion trackball: no gimbal lock at or past the poles, full 360° tumbling, and level setters/reset
let v = STLViewer(joinpath(dir, "box.stl"), turn=0.0, tilt=80.0)
  # Level quaternion basis matches exact spherical trig for any (turn, tilt)
  for (t, p) in ((0.0, 0.0), (35.0, 22.0), (-35.0, 28.0), (270.0, 0.0), (145.0, -60.0), (0.0, 90.0), (90.0, -90.0))
    r, u, n = stl.sight(t, p)
    s, c = Float32.(sincosd(t))
    sp, cp = Float32.(sincosd(p))
    @test all(isapprox.(r, (c, -s, 0f0), atol=1f-6))
    @test all(isapprox.(u, (sp * s, sp * c, cp), atol=1f-6))
    @test all(isapprox.(n, (-cp * s, -cp * c, sp), atol=1f-6))
  end

  # Pitching past +90° (north pole) crosses smoothly into the back hemisphere with no clamp
  stl.turn!(v, 0.0, 20.0, Vec((0f0, 0f0, 0f0)))
  r, u, n = stl.sight(stl.orient_of(v))
  @test all(isapprox.(r, (1f0, 0f0, 0f0), atol=1f-6))
  @test all(isapprox.(u, (0f0, Float32(sind(100)), Float32(cosd(100))), atol=1f-6))
  @test all(isapprox.(n, (0f0, Float32(-cosd(100)), Float32(sind(100))), atol=1f-6))
  @test u[3] < 0 && n[2] > 0

  # Pitching past -90° (south pole) also crosses smoothly with no clamp
  v.turn, v.tilt = 0.0, -80.0
  stl.turn!(v, 0.0, -20.0, Vec((0f0, 0f0, 0f0)))
  _, u_s, n_s = stl.sight(stl.orient_of(v))
  @test u_s[3] < 0 && n_s[2] > 0 && n_s[3] < 0

  # Horizontal drag right AT the north pole (+90°) tilts sideways round camera's current up, not in-plane round world Z
  v.turn, v.tilt = 0.0, 90.0
  stl.turn!(v, 20.0, 0.0, Vec((0f0, 0f0, 0f0)))
  r_p, u_p, n_p = stl.sight(stl.orient_of(v))
  @test all(isapprox.(u_p, (0f0, 1f0, 0f0), atol=1f-6))
  @test all(isapprox.(n_p, (Float32(-sind(20)), 0f0, Float32(cosd(20))), atol=1f-6))
  @test all(isapprox.(r_p, (Float32(cosd(20)), 0f0, Float32(sind(20))), atol=1f-6))

  # Full 360° vertical tumble returns to the starting orientation
  v.turn, v.tilt = 35.0, 22.0
  q_start = stl.orient_of(v)
  for _ in 1:36
    stl.turn!(v, 0.0, 10.0, Vec((0f0, 0f0, 0f0)))
  end
  @test all(isapprox.(stl.orient_of(v), q_start, atol=1e-12))

  # Setting turn/tilt from code snaps back to a level (zero-roll) orientation
  stl.turn!(v, 30.0, 25.0, Vec((0f0, 0f0, 0f0)))
  v.turn, v.tilt = -35.0, 28.0
  r_lvl, _, _ = stl.sight(stl.orient_of(v))
  @test isapprox(r_lvl[3], 0f0, atol=1f-6)
  @test v.turn == -35.0 && v.tilt == 28.0
end
