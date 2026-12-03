# Draws a World with OpenGL, on the graphics card, into a framebuffer of its
# own. WorldView then shows that framebuffer's picture in its window.
#
# Each frame has three passes. The sun's pass draws how far the sun is from
# each surface it can see into a map, so a surface that something is in front
# of is in shadow. The sky's pass fills the view with the sky's picture. Then
# each part is drawn: lit by the sun, by all of the sky (spherical harmonics of
# its picture), and by the sky that it reflects, which is blurrier as it's
# rougher. Far things fade into a haze. A filmic tone curve turns the light into
# a screen's numbers. Each pixel has four samples, so edges are smooth.
#
# A `Drawer` keeps what it sent to the graphics card: the programs, each shape's
# corners, each picture. A shape that the next world has too isn't sent again.
# A drawer belongs to one OpenGL context, which must be the current one while
# it draws.

@use ModernGL...
@use Skia
@use "./World" World Shape Part Coat Place Vec Camera bounds

const Mat = Matrix{Float32}

# ModernGL leaves out the calls that give an input one value for all corners
const OPENGL = "/System/Library/Frameworks/OpenGL.framework/OpenGL"
glVertexAttrib3f(i, x, y, z) = ccall((:glVertexAttrib3f, OPENGL), Cvoid, (GLuint, GLfloat, GLfloat, GLfloat), i, x, y, z)
glVertexAttrib4f(i, x, y, z, w) = ccall((:glVertexAttrib4f, OPENGL), Cvoid, (GLuint, GLfloat, GLfloat, GLfloat, GLfloat), i, x, y, z, w)

# --- matrices ------------------------------------------------------------------

dot3(a, b) = a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
cross3(a, b) = (a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1])
unit3(a) = (l = sqrt(dot3(a, a)); l > 0 ? a ./ l : a)

"The matrix that moves the world so an eye at `eye`, looking at `at`, is at the origin looking down -z"
look(eye, at, up=(0f0, 0f0, 1f0)) = begin
  f = unit3(at .- eye)
  abs(dot3(f, up)) > 0.999f0 && (up = (0f0, 1f0, 0f0))
  s = unit3(cross3(f, up))
  u = cross3(s, f)
  Float32[s[1] s[2] s[3] -dot3(s, eye)
          u[1] u[2] u[3] -dot3(u, eye)
          -f[1] -f[2] -f[3] dot3(f, eye)
          0 0 0 1]
end

"A perspective: `fov` radians from bottom to top, `aspect` the width over the height"
perspective(fov, aspect, near, far) = begin
  t = 1 / tan(fov / 2)
  Float32[t/aspect 0 0 0
          0 t 0 0
          0 0 (far+near)/(near-far) 2far*near/(near-far)
          0 0 -1 0]
end

"An orthographic projection of the box from `l` to `r`, `b` to `t`, `n` to `f` in front of the eye"
orthographic(l, r, b, t, n, f) =
  Float32[2/(r-l) 0 0 -(r+l)/(r-l)
          0 2/(t-b) 0 -(t+b)/(t-b)
          0 0 -2/(f-n) -(f+n)/(f-n)
          0 0 0 1]

const TO_MAP = Float32[0.5 0 0 0.5; 0 0.5 0 0.5; 0 0 0.5 0.5; 0 0 0 1]   # from -1..1 to 0..1

# --- programs ------------------------------------------------------------------

const PARTS_VS = """
#version 410 core
layout(location = 0) in vec3 at;
layout(location = 1) in vec3 facing;
layout(location = 2) in vec2 place;
layout(location = 3) in vec3 tint;
layout(location = 4) in vec3 ax;
layout(location = 5) in vec3 ay;
layout(location = 6) in vec3 az;
layout(location = 7) in vec3 origin;
layout(location = 8) in vec3 itint;
uniform mat4 seen;
uniform mat4 sunseen;
out vec3 w_at;
out vec3 w_n;
out vec2 w_uv;
out vec3 w_tint;
out vec4 w_sun;
void main() {
  mat3 m = mat3(ax, ay, az);
  vec3 p = m * at + origin;
  w_at = p;
  w_n = dot(facing, facing) > 0.0 ? transpose(inverse(m)) * facing : vec3(0.0);
  w_uv = place;
  w_tint = tint * itint;
  w_sun = sunseen * vec4(p, 1.0);
  gl_Position = seen * vec4(p, 1.0);
}
"""

const COMMON = """
const float PI = 3.14159265;
uniform float exposure;
// Where the way `d` is in the sky's picture. z is up, and the middle column is the way y points.
vec2 sky_place(vec3 d) { return vec2(0.5 + atan(d.x, d.y) / (2.0 * PI), acos(clamp(d.z, -1.0, 1.0)) / PI); }
// A filmic curve (ACES, as Narkowicz fitted it), then the screen's numbers
vec3 shown(vec3 x) {
  x *= exposure;
  x = clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
  return mix(12.92 * x, 1.055 * pow(x, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, x));
}
"""

# `$COMMON` puts the code of COMMON in the shader, as Julia makes the string
const PARTS_FS = """
#version 410 core
in vec3 w_at;
in vec3 w_n;
in vec2 w_uv;
in vec3 w_tint;
in vec4 w_sun;
uniform vec3 colour;
uniform float rough;
uniform float metal;
uniform vec3 glow;
uniform sampler2D picture;
uniform bool pictured;
uniform sampler2D surface;
uniform bool surfaced;
uniform sampler2D sky;
uniform float sky_levels;
uniform sampler2DShadow shade;
uniform bool shaded;
uniform float shade_step;
uniform vec3 eye;
uniform vec3 sun;
uniform vec3 sunlight;
uniform vec3 sh[9];
uniform vec3 haze;
uniform float haze_far;
out vec4 result;
$COMMON
// The light that falls on a surface facing `n` from all of the sky (Ramamoorthi and Hanrahan)
vec3 skylight(vec3 n) {
  return 0.429043 * sh[8] * (n.x * n.x - n.y * n.y) + 0.743125 * sh[6] * n.z * n.z + 0.886227 * sh[0] - 0.247708 * sh[6]
       + 2.0 * 0.429043 * (sh[4] * n.x * n.y + sh[7] * n.x * n.z + sh[5] * n.y * n.z)
       + 2.0 * 0.511664 * (sh[3] * n.x + sh[1] * n.y + sh[2] * n.z);
}
// How much of the sun reaches this point: the mean of nine places in the sun's map round it
float sunlit() {
  if (!shaded) return 1.0;
  vec3 p = w_sun.xyz / w_sun.w;
  if (p.x <= 0.0 || p.x >= 1.0 || p.y <= 0.0 || p.y >= 1.0 || p.z >= 1.0) return 1.0;
  float s = 0.0;
  for (int i = -1; i <= 1; i++)
    for (int j = -1; j <= 1; j++)
      s += texture(shade, vec3(p.xy + vec2(i, j) * shade_step, p.z));
  return s / 9.0;
}
void main() {
  vec3 n = w_n;
  if (dot(n, n) < 1e-12) n = cross(dFdx(w_at), dFdy(w_at));
  n = normalize(n);
  vec3 v = normalize(eye - w_at);
  if (dot(n, v) < 0.0) n = -n;
  vec3 base = colour * w_tint;
  if (pictured) base *= texture(picture, w_uv).rgb;
  float r = rough, m = metal;
  if (surfaced) { vec4 s = texture(surface, w_uv); r *= s.g; m *= s.b; }
  r = clamp(r, 0.04, 1.0);
  vec3 f0 = mix(vec3(0.04), base, m);
  vec3 diffuse = base * (1.0 - m);
  float nv = max(dot(n, v), 1e-4);
  vec3 light = glow;
  float nl = dot(n, sun);
  if (nl > 0.0) {
    vec3 h = normalize(sun + v);
    float nh = max(dot(n, h), 0.0), vh = max(dot(v, h), 0.0);
    float a2 = r * r * r * r;
    float d = a2 / (PI * pow(nh * nh * (a2 - 1.0) + 1.0, 2.0));
    float k = (r + 1.0) * (r + 1.0) / 8.0;
    float g = nv / (nv * (1.0 - k) + k) * nl / (nl * (1.0 - k) + k);
    vec3 f = f0 + (1.0 - f0) * pow(1.0 - vh, 5.0);
    light += ((1.0 - f) * diffuse / PI + d * g * f / max(4.0 * nv * nl, 1e-4)) * sunlight * nl * sunlit();
  }
  vec3 fr = f0 + (max(vec3(1.0 - r), f0) - f0) * pow(1.0 - nv, 5.0);
  vec3 seen_sky = textureLod(sky, sky_place(reflect(-v, n)), r * sky_levels).rgb;
  light += diffuse * max(skylight(n), 0.0) / PI * (1.0 - fr) + seen_sky * fr * (1.0 - 0.7 * r);
  light = mix(light, haze, 1.0 - exp(-length(eye - w_at) / haze_far));
  result = vec4(shown(light), 1.0);
}
"""

const SKY_VS = """
#version 410 core
out vec2 at;
void main() {
  at = vec2(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0);
  gl_Position = vec4(at, 1.0, 1.0);
}
"""

const SKY_FS = """
#version 410 core
in vec2 at;
uniform mat4 unseen;
uniform vec3 eye;
uniform sampler2D sky;
out vec4 result;
$COMMON
void main() {
  vec4 far = unseen * vec4(at, 1.0, 1.0);
  vec3 d = normalize(far.xyz / far.w - eye);
  result = vec4(shown(textureLod(sky, sky_place(d), 0.0).rgb), 1.0);
}
"""

const SUN_VS = """
#version 410 core
layout(location = 0) in vec3 at;
layout(location = 4) in vec3 ax;
layout(location = 5) in vec3 ay;
layout(location = 6) in vec3 az;
layout(location = 7) in vec3 origin;
uniform mat4 sunseen;
void main() { gl_Position = sunseen * vec4(mat3(ax, ay, az) * at + origin, 1.0); }
"""

const SUN_FS = """
#version 410 core
void main() {}
"""

compile(kind, source) = begin
  s = glCreateShader(kind)
  GC.@preserve source begin
    p = Ptr{GLchar}[pointer(source)]
    glShaderSource(s, 1, p, C_NULL)
  end
  glCompileShader(s)
  ok = Ref{GLint}(0)
  glGetShaderiv(s, GL_COMPILE_STATUS, ok)
  ok[] == GL_TRUE || error("A shader didn't compile:\n", info_log(s, glGetShaderInfoLog))
  s
end

info_log(id, get) = begin
  buf = zeros(UInt8, 4096)
  len = Ref{GLsizei}(0)
  get(id, length(buf), len, buf)
  String(buf[1:len[]])
end

"A program of the vertex shader `vs` and the fragment shader `fs`, with its uniforms' places"
mutable struct Program
  id::GLuint
  places::Dict{String,GLint}
end

program(vs, fs) = begin
  p = glCreateProgram()
  a, b = compile(GL_VERTEX_SHADER, vs), compile(GL_FRAGMENT_SHADER, fs)
  glAttachShader(p, a); glAttachShader(p, b)
  glLinkProgram(p)
  glDeleteShader(a); glDeleteShader(b)
  ok = Ref{GLint}(0)
  glGetProgramiv(p, GL_LINK_STATUS, ok)
  ok[] == GL_TRUE || error("A program didn't link:\n", info_log(p, glGetProgramInfoLog))
  Program(p, Dict{String,GLint}())
end

place(p::Program, name) = get!(() -> glGetUniformLocation(p.id, name), p.places, name)
uniform(p::Program, name, x::Real) = glUniform1f(place(p, name), Float32(x))
uniform(p::Program, name, x::Bool) = glUniform1i(place(p, name), x)
uniform(p::Program, name, x::Integer) = glUniform1i(place(p, name), Int32(x))
uniform(p::Program, name, x::NTuple{3}) = glUniform3f(place(p, name), Float32.(x)...)
uniform(p::Program, name, x::Mat) = glUniformMatrix4fv(place(p, name), 1, GL_FALSE, x)
uniform(p::Program, name, x::Vector{Vec}) = glUniform3fv(place(p, name), length(x), collect(reinterpret(Float32, x)))

# --- what's on the graphics card -------------------------------------------------

"A shape's corners on the graphics card"
mutable struct Corners
  buffers::Vector{GLuint}   # points, normals, places, tints, triangles: 0 for each that the shape doesn't have
  count::Int                # how many corners are drawn
  indexed::Bool
  used::Int                 # the last frame that drew it
end

"A part's places on the graphics card"
mutable struct Places
  buffers::Vector{GLuint}   # where, and the tints
  count::Int
  used::Int
end

"What a world is drawn with in one OpenGL context"
mutable struct Drawer
  parts::Program
  sky::Program
  sun::Program
  vao::GLuint
  shapes::IdDict{Any,Corners}
  places::IdDict{Any,Places}
  pictures::IdDict{Any,Tuple{GLuint,Int}}   # a texture and the frame that last used it
  sky_of::Any                               # the picture that the sky's texture and light were made from
  sky_texture::GLuint
  sky_levels::Int
  sh::Vector{Vec}
  haze::Vec
  frame::Int
  size::Tuple{Int,Int}
  many::GLuint          # the framebuffer with 4 samples a pixel that the world is drawn into
  many_colour::GLuint
  many_depth::GLuint
  one::GLuint           # the framebuffer they're resolved into, one sample a pixel, that the picture is read from
  one_colour::GLuint
  one_depth::GLuint
  sun_map::GLuint       # the sun's framebuffer and its map of depths
  sun_depth::GLuint
  white::GLuint         # a picture of one white pixel, for a coat with no picture
  seen::Mat             # the last frame's view and projection, to find what's under the mouse
end

const SUN_MAP = 4096
const SAMPLES = 4

made(f) = (id = Ref{GLuint}(0); f(1, id); id[])

Drawer() = begin
  d = Drawer(program(PARTS_VS, PARTS_FS), program(SKY_VS, SKY_FS), program(SUN_VS, SUN_FS),
             made(glGenVertexArrays), IdDict{Any,Corners}(), IdDict{Any,Places}(), IdDict{Any,Tuple{GLuint,Int}}(),
             nothing, 0, 0, Vec[], (0f0, 0f0, 0f0), 0, (0, 0), 0, 0, 0, 0, 0, 0, 0, 0, 0, Matrix{Float32}(undef, 4, 4))
  d.white = texture(fill(0xff, 4), 1, 1)
  # The sun's map of depths, which the parts' shader compares a point's depth with
  d.sun_depth = made(glGenTextures)
  glBindTexture(GL_TEXTURE_2D, d.sun_depth)
  glTexImage2D(GL_TEXTURE_2D, 0, GL_DEPTH_COMPONENT32F, SUN_MAP, SUN_MAP, 0, GL_DEPTH_COMPONENT, GL_FLOAT, C_NULL)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_COMPARE_MODE, GL_COMPARE_REF_TO_TEXTURE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_COMPARE_FUNC, GL_LEQUAL)
  d.sun_map = made(glGenFramebuffers)
  glBindFramebuffer(GL_FRAMEBUFFER, d.sun_map)
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_TEXTURE_2D, d.sun_depth, 0)
  glDrawBuffer(GL_NONE); glReadBuffer(GL_NONE)
  d
end

"Make the framebuffers `w` by `h` pixels, if they aren't"
size!(d::Drawer, w, h) = begin
  d.size == (w, h) && return
  for id in (d.many_colour, d.many_depth, d.one_colour, d.one_depth); id == 0 || glDeleteRenderbuffers(1, Ref(id)) end
  for id in (d.many, d.one); id == 0 || glDeleteFramebuffers(1, Ref(id)) end
  buffer(samples, format) = (id = made(glGenRenderbuffers); glBindRenderbuffer(GL_RENDERBUFFER, id);
                             glRenderbufferStorageMultisample(GL_RENDERBUFFER, samples, format, w, h); id)
  frame(colour, depth) = begin
    id = made(glGenFramebuffers)
    glBindFramebuffer(GL_FRAMEBUFFER, id)
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, colour)
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, depth)
    glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE || error("OpenGL couldn't make a framebuffer $w × $h")
    id
  end
  d.many_colour, d.many_depth = buffer(SAMPLES, GL_RGBA8), buffer(SAMPLES, GL_DEPTH_COMPONENT32F)
  d.one_colour, d.one_depth = buffer(0, GL_RGBA8), buffer(0, GL_DEPTH_COMPONENT32F)
  d.many, d.one = frame(d.many_colour, d.many_depth), frame(d.one_colour, d.one_depth)
  d.size = (w, h)
end

"Send `list` to a new buffer of the graphics card, or make none for an empty list"
buffer(list, kind=GL_ARRAY_BUFFER) = begin
  isempty(list) && return GLuint(0)
  id = made(glGenBuffers)
  glBindBuffer(kind, id)
  glBufferData(kind, sizeof(list), list, GL_STATIC_DRAW)
  id
end

corners!(d::Drawer, s::Shape) = begin
  c = get!(d.shapes, s) do
    Corners([buffer(s.points), buffer(s.normals), buffer(s.places), buffer(s.tints), buffer(s.triangles .- UInt32(1), GL_ELEMENT_ARRAY_BUFFER)],
            isempty(s.triangles) ? length(s.points) : length(s.triangles), !isempty(s.triangles), 0)
  end
  c.used = d.frame
  c
end

places!(d::Drawer, p::Part) = begin
  isempty(p.at) && return nothing
  q = get!(d.places, p.at) do
    Places([buffer(p.at), buffer(length(p.tints) == length(p.at) ? p.tints : Vec[])], length(p.at), 0)
  end
  q.used = d.frame
  q
end

"""
The places of a part that moves, sent to the graphics card again. A part that
gives the same list each frame keeps its buffers.
"""
moved!(d::Drawer, p::Part) = begin
  isempty(p.at) && return nothing
  q = get!(() -> Places(GLuint[made(glGenBuffers), 0], 0, 0), d.places, p.at)
  glBindBuffer(GL_ARRAY_BUFFER, q.buffers[1])
  glBufferData(GL_ARRAY_BUFFER, sizeof(p.at), p.at, GL_STREAM_DRAW)
  if length(p.tints) == length(p.at)
    q.buffers[2] == 0 && (q.buffers[2] = made(glGenBuffers))
    glBindBuffer(GL_ARRAY_BUFFER, q.buffers[2])
    glBufferData(GL_ARRAY_BUFFER, sizeof(p.tints), p.tints, GL_STREAM_DRAW)
  elseif q.buffers[2] != 0
    glDeleteBuffers(1, Ref(q.buffers[2]))
    q.buffers[2] = 0
  end
  q.count, q.used = length(p.at), d.frame
  q
end

"The pixels of the PNG or JPEG in `bytes`, as RGBA, and its width and height. Nothing for bytes that aren't one."
decoded(bytes::Vector{UInt8}) = begin
  data = GC.@preserve bytes Skia.sk_data_new_with_copy(pointer(bytes), UInt64(length(bytes)))
  image = Skia.sk_image_new_from_encoded(data)
  Skia.sk_data_unref(data)
  image == C_NULL && return nothing
  w, h = Int(Skia.sk_image_get_width(image)), Int(Skia.sk_image_get_height(image))
  pixels = Vector{UInt8}(undef, 4w * h)
  info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_RGBA_8888, Skia.SK_ALPHA_TYPE_UNPREMUL, w, h))
  ok = GC.@preserve info pixels Skia.sk_image_read_pixels(image, pointer_from_objref(info), pointer(pixels), Csize_t(4w),
                                                         Cint(0), Cint(0), Skia.sk_image_caching_hint_t(0))
  Skia.sk_image_unref(image)
  ok && w > 0 && h > 0 ? (pixels, w, h) : nothing
end

"""
A texture of `pixels`, `w` × `h`, with smaller and smaller copies for far
surfaces. It's made on a unit that no shader reads, so it doesn't take the
place of a texture that's bound for the next draw.
"""
texture(pixels, w, h; colour=true, wrap=GL_REPEAT) = begin
  id = made(glGenTextures)
  glActiveTexture(GL_TEXTURE7)
  glBindTexture(GL_TEXTURE_2D, id)
  glPixelStorei(GL_UNPACK_ALIGNMENT, 1)
  glTexImage2D(GL_TEXTURE_2D, 0, colour ? GL_SRGB8_ALPHA8 : GL_RGBA8, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixels)
  glGenerateMipmap(GL_TEXTURE_2D)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, wrap)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, wrap == GL_REPEAT ? GL_REPEAT : GL_CLAMP_TO_EDGE)
  glTexParameterf(GL_TEXTURE_2D, 0x84FE, 8f0)   # TEXTURE_MAX_ANISOTROPY: the ground stays sharp as it goes away
  id
end

"The texture of the picture `bytes`, or 0 for none"
picture!(d::Drawer, bytes::Vector{UInt8}; colour=true) = begin
  isempty(bytes) && return GLuint(0)
  id, _ = get(d.pictures, bytes, (GLuint(0), 0))
  if id == 0
    got = decoded(bytes)
    got === nothing || (id = texture(got...; colour))
  end
  d.pictures[bytes] = (id, d.frame)
  id
end

# --- the sky -------------------------------------------------------------------

"An amount of light from a screen's number from 0 to 255"
linear(x) = (c = x / 255f0; c <= 0.04045f0 ? c / 12.92f0 : ((c + 0.055f0) / 1.055f0)^2.4f0)

"""
A plain sky's picture, 256 × 128, with the sun at `sun`: blue overhead, pale at
the horizon, and the ground under it a grey green
"""
plain_sky(sun::Vec) = begin
  w, h = 256, 128
  pixels = Vector{UInt8}(undef, 4w * h)
  encode(c) = round(UInt8, 255 * clamp(c <= 0.0031308f0 ? 12.92f0c : 1.055f0 * c^(1 / 2.4f0) - 0.055f0, 0, 1))
  for j in 0:h-1, i in 0:w-1
    θ, φ = Float32(π) * (j + 0.5f0) / h, 2Float32(π) * ((i + 0.5f0) / w - 0.5f0)
    d = (sin(θ) * sin(φ), sin(θ) * cos(φ), cos(θ))
    up = d[3]
    # A clear sky gives about a fifth of the light that the sun does
    c = if up >= 0
      t = up^0.45f0
      (0.42f0, 0.52f0, 0.66f0) .* (1 - t) .+ (0.1f0, 0.22f0, 0.52f0) .* t
    else
      (0.2f0, 0.21f0, 0.19f0) .* (1 + up) .+ (0.09f0, 0.09f0, 0.08f0) .* (-up)
    end
    near_sun = max(0f0, dot3(d, sun))
    c = c .+ (1f0, 0.9f0, 0.75f0) .* (0.25f0 * near_sun^8 + 6f0 * near_sun^2000)
    k = 4(j * w + i)
    pixels[k+1], pixels[k+2], pixels[k+3], pixels[k+4] = encode(c[1]), encode(c[2]), encode(c[3]), 0xff
  end
  pixels, w, h
end

"""
The light that falls from the sky of `pixels` (`w` × `h`, as a screen has them)
as nine spherical harmonics, and the colour of its horizon for the haze
"""
sky_light(pixels, w, h) = begin
  sh = fill((0f0, 0f0, 0f0), 9)
  horizon, around = (0f0, 0f0, 0f0), 0f0
  step = max(1, w ÷ 128)
  for j in 0:step:h-1, i in 0:step:w-1
    θ, φ = Float32(π) * (j + 0.5f0) / h, 2Float32(π) * ((i + 0.5f0) / w - 0.5f0)
    x, y, z = sin(θ) * sin(φ), sin(θ) * cos(φ), cos(θ)
    k = 4(j * w + i)
    c = (linear(pixels[k+1]), linear(pixels[k+2]), linear(pixels[k+3]))
    part = sin(θ) * (Float32(π) / h * step) * (2Float32(π) / w * step)
    ys = (0.282095f0, 0.488603f0y, 0.488603f0z, 0.488603f0x, 1.092548f0x * y, 1.092548f0y * z,
          0.315392f0 * (3z^2 - 1), 1.092548f0x * z, 0.546274f0 * (x^2 - y^2))
    for n in 1:9; sh[n] = sh[n] .+ c .* (ys[n] * part) end
    if abs(z) < 0.08f0
      horizon = horizon .+ c
      around += 1
    end
  end
  sh, around > 0 ? horizon ./ around : (0.6f0, 0.7f0, 0.8f0)
end

"Make the sky's texture and light from the world's picture, or a plain sky, when it isn't the one they were made from"
sky!(d::Drawer, world::World) = begin
  key = isempty(world.sky) ? world.sun : world.sky
  d.sky_of === key && return
  d.sky_texture == 0 || glDeleteTextures(1, Ref(d.sky_texture))
  got = isempty(world.sky) ? nothing : decoded(world.sky)
  pixels, w, h = got === nothing ? plain_sky(world.sun) : got
  d.sky_texture = texture(pixels, w, h, wrap=GL_CLAMP_TO_EDGE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_REPEAT)
  d.sky_levels = floor(Int, log2(max(w, h)))
  d.sh, d.haze = sky_light(pixels, w, h)
  d.sky_of = key
end

# --- drawing -------------------------------------------------------------------

"Point the shader's inputs at the buffers of a shape and its places, or at one value for each that it hasn't"
inputs!(c::Corners, q) = begin
  for (n, size) in zip(0:3, (3, 3, 2, 3))
    if c.buffers[n+1] == 0
      glDisableVertexAttribArray(n)
      n == 3 ? glVertexAttrib3f(n, 1, 1, 1) : glVertexAttrib4f(n, 0, 0, 0, 1)
    else
      glBindBuffer(GL_ARRAY_BUFFER, c.buffers[n+1])
      glEnableVertexAttribArray(n)
      glVertexAttribPointer(n, size, GL_FLOAT, GL_FALSE, 0, C_NULL)
      glVertexAttribDivisor(n, 0)
    end
  end
  if q === nothing
    for (n, v) in zip(4:8, ((1, 0, 0), (0, 1, 0), (0, 0, 1), (0, 0, 0), (1, 1, 1)))
      glDisableVertexAttribArray(n)
      glVertexAttrib3f(n, v...)
    end
  else
    glBindBuffer(GL_ARRAY_BUFFER, q.buffers[1])
    for (k, n) in enumerate(4:7)
      glEnableVertexAttribArray(n)
      glVertexAttribPointer(n, 3, GL_FLOAT, GL_FALSE, 48, Ptr{Cvoid}(12(k - 1)))
      glVertexAttribDivisor(n, 1)
    end
    if q.buffers[2] == 0
      glDisableVertexAttribArray(8)
      glVertexAttrib3f(8, 1, 1, 1)
    else
      glBindBuffer(GL_ARRAY_BUFFER, q.buffers[2])
      glEnableVertexAttribArray(8)
      glVertexAttribPointer(8, 3, GL_FLOAT, GL_FALSE, 0, C_NULL)
      glVertexAttribDivisor(8, 1)
    end
  end
  c.indexed && glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, c.buffers[5])
end

"Draw the triangles of a shape, once or at each of its places"
triangles!(c::Corners, q) =
  if q === nothing
    c.indexed ? glDrawElements(GL_TRIANGLES, c.count, GL_UNSIGNED_INT, C_NULL) : glDrawArrays(GL_TRIANGLES, 0, c.count)
  else
    c.indexed ? glDrawElementsInstanced(GL_TRIANGLES, c.count, GL_UNSIGNED_INT, C_NULL, q.count) :
                glDrawArraysInstanced(GL_TRIANGLES, 0, c.count, q.count)
  end

"""
The sun's view of the world: a box round the ball of `middle` and `reach`, seen
from the sun's side, as a matrix from the world to 0..1 in the sun's map
"""
sun_view(sun::Vec, middle, reach) = begin
  eye = middle .+ sun .* (2reach)
  TO_MAP * orthographic(-reach, reach, -reach, reach, reach, 3reach) * look(eye, middle)
end

"""
Draw `world` into the drawer's framebuffer, `w` × `h` pixels, seen from `eye`
with the view and projection `seen`. `focus` and `near` say which part of the
world the sun's map covers: a ball round the point looked at, as big as the
view needs, so near shadows are sharp. `moving` are the parts of the world's
life as they are in this frame.
"""
render!(d::Drawer, world::World, seen::Mat, eye::Vec, w::Int, h::Int; focus::Vec, reach::Float32, exposure=1f0, haze_far=9000f0, moving=()) = begin
  d.frame += 1
  d.seen = seen
  size!(d, w, h)
  sky!(d, world)
  # Skia may have left its own state in the window's context: samplers, buffers for moving pixels, rows of a set length
  glBindVertexArray(d.vao)
  glDisable(GL_SCISSOR_TEST); glDisable(GL_STENCIL_TEST); glDisable(GL_BLEND); glDisable(GL_CULL_FACE)
  glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE); glDepthMask(GL_TRUE); glClearDepth(1.0)
  for unit in 0:3; glBindSampler(unit, 0) end
  glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0); glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
  glPixelStorei(GL_UNPACK_ROW_LENGTH, 0); glPixelStorei(GL_PACK_ROW_LENGTH, 0)
  parts = Tuple{Part,Corners,Union{Nothing,Places}}[(p, corners!(d, p.shape), places!(d, p)) for p in world.parts if !isempty(p.shape.points)]
  for p in moving
    # A part that moves is drawn at each of its places, and has none when it's nowhere now
    isempty(p.shape.points) || isempty(p.at) || push!(parts, (p, corners!(d, p.shape), moved!(d, p)))
  end
  # The sun's pass
  sunny = world.sun != (0f0, 0f0, 0f0) && world.sun[3] > 0
  sunseen = sunny ? sun_view(world.sun, focus, reach) : Matrix{Float32}(TO_MAP)
  if sunny
    glBindFramebuffer(GL_FRAMEBUFFER, d.sun_map)
    glViewport(0, 0, SUN_MAP, SUN_MAP)
    glEnable(GL_DEPTH_TEST); glDepthFunc(GL_LESS)
    glClear(GL_DEPTH_BUFFER_BIT)
    glEnable(GL_POLYGON_OFFSET_FILL); glPolygonOffset(2f0, 4f0)
    glUseProgram(d.sun.id)
    uniform(d.sun, "sunseen", inv(TO_MAP) * sunseen)
    for (p, c, q) in parts; inputs!(c, q); triangles!(c, q) end
    glDisable(GL_POLYGON_OFFSET_FILL)
  end
  # The sky, which reads no corners
  for n in 0:8; glDisableVertexAttribArray(n) end
  glBindFramebuffer(GL_FRAMEBUFFER, d.many)
  glViewport(0, 0, w, h)
  glClearColor(0, 0, 0, 1)
  glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)
  glActiveTexture(GL_TEXTURE2); glBindTexture(GL_TEXTURE_2D, d.sky_texture)
  glDisable(GL_DEPTH_TEST)
  glUseProgram(d.sky.id)
  uniform(d.sky, "unseen", inv(seen)); uniform(d.sky, "eye", eye); uniform(d.sky, "sky", 2); uniform(d.sky, "exposure", exposure)
  glDrawArrays(GL_TRIANGLES, 0, 3)
  # The parts
  glEnable(GL_DEPTH_TEST); glDepthFunc(GL_LESS)
  P = d.parts
  glUseProgram(P.id)
  glActiveTexture(GL_TEXTURE3); glBindTexture(GL_TEXTURE_2D, d.sun_depth)
  uniform(P, "seen", seen); uniform(P, "sunseen", sunseen); uniform(P, "eye", eye)
  uniform(P, "sun", world.sun); uniform(P, "sunlight", sunny ? world.sunlight : (0f0, 0f0, 0f0))
  uniform(P, "picture", 0); uniform(P, "surface", 1); uniform(P, "sky", 2); uniform(P, "shade", 3)
  uniform(P, "shaded", sunny); uniform(P, "shade_step", 1f0 / SUN_MAP); uniform(P, "sky_levels", Float32(d.sky_levels))
  uniform(P, "sh", d.sh); uniform(P, "haze", d.haze); uniform(P, "haze_far", haze_far); uniform(P, "exposure", exposure)
  for (p, c, q) in parts
    k = p.coat
    base, surface = picture!(d, k.picture), picture!(d, k.surface, colour=false)
    glActiveTexture(GL_TEXTURE0); glBindTexture(GL_TEXTURE_2D, base == 0 ? d.white : base)
    glActiveTexture(GL_TEXTURE1); glBindTexture(GL_TEXTURE_2D, surface == 0 ? d.white : surface)
    uniform(P, "pictured", base != 0); uniform(P, "surfaced", surface != 0)
    uniform(P, "colour", k.colour); uniform(P, "rough", k.rough); uniform(P, "metal", k.metal); uniform(P, "glow", k.glow)
    inputs!(c, q)
    triangles!(c, q)
  end
  # One sample a pixel, to show and to read
  glBindFramebuffer(GL_READ_FRAMEBUFFER, d.many)
  glBindFramebuffer(GL_DRAW_FRAMEBUFFER, d.one)
  glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST)
  glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_DEPTH_BUFFER_BIT, GL_NEAREST)
  glBindFramebuffer(GL_FRAMEBUFFER, d.one)
  forget!(d)
  glBindVertexArray(0)
  glUseProgram(0)
  d.one
end

"Let go of the shapes, places and pictures that this frame's world didn't have"
forget!(d::Drawer) = begin
  for (s, c) in collect(d.shapes)
    c.used == d.frame && continue
    for b in c.buffers; b == 0 || glDeleteBuffers(1, Ref(b)) end
    delete!(d.shapes, s)
  end
  for (a, q) in collect(d.places)
    q.used == d.frame && continue
    for b in q.buffers; b == 0 || glDeleteBuffers(1, Ref(b)) end
    delete!(d.places, a)
  end
  for (bytes, (id, used)) in collect(d.pictures)
    used == d.frame && continue
    id == 0 || glDeleteTextures(1, Ref(id))
    delete!(d.pictures, bytes)
  end
end

"The picture that the drawer drew last, as 0xAARRGGBB pixels a row at a time from the top"
readback(d::Drawer) = begin
  w, h = d.size
  raw = Vector{UInt32}(undef, w * h)
  glBindFramebuffer(GL_READ_FRAMEBUFFER, d.one)
  glPixelStorei(GL_PACK_ALIGNMENT, 4)
  glReadPixels(0, 0, w, h, GL_BGRA, GL_UNSIGNED_BYTE, raw)
  out = similar(raw)
  for y in 0:h-1; copyto!(out, y * w + 1, raw, (h - 1 - y) * w + 1, w) end
  out
end

"How far into the view the surface at pixel `x`, `y` from the top left is: 0 at the near end, 1 where there's nothing"
depth(d::Drawer, x::Integer, y::Integer) = begin
  w, h = d.size
  (0 <= x < w && 0 <= y < h) || return 1f0
  z = Ref{Float32}(1f0)
  glBindFramebuffer(GL_READ_FRAMEBUFFER, d.one)
  glReadPixels(x, h - 1 - y, 1, 1, GL_DEPTH_COMPONENT, GL_FLOAT, z)
  z[]
end

"Let go of all that the drawer has on the graphics card"
free!(d::Drawer) = begin
  d.frame += 1
  forget!(d)
  d.sky_texture == 0 || glDeleteTextures(1, Ref(d.sky_texture))
  glDeleteTextures(1, Ref(d.sun_depth)); glDeleteFramebuffers(1, Ref(d.sun_map)); glDeleteTextures(1, Ref(d.white))
  for id in (d.many_colour, d.many_depth, d.one_colour, d.one_depth); id == 0 || glDeleteRenderbuffers(1, Ref(id)) end
  for id in (d.many, d.one); id == 0 || glDeleteFramebuffers(1, Ref(id)) end
  for p in (d.parts, d.sky, d.sun); glDeleteProgram(p.id) end
  glDeleteVertexArrays(1, Ref(d.vao))
  nothing
end
