# Draws a World with OpenGL, on the graphics card, into a framebuffer of its
# own. WorldView then shows that framebuffer's picture in its window.
#
# The sun's pass draws how far the sun is from each surface it can see into a
# map, so a surface that something is in front of is in shadow. The sky's pass
# fills the view with the sky's picture and the sun's disc. Then each part is
# drawn: lit by the sun, by all of the sky (spherical harmonics of its
# picture), and by the sky that it reflects, which is blurrier as it's rougher.
# Each pixel has four samples, so edges are smooth. The light is kept as
# amounts, not a screen's numbers, until the end.
#
# Then the picture is made as 3D.html makes it. Corners and gaps are darkened
# where the surfaces round a point hide the sky from it (ambient occlusion,
# from the depths). Far things fade into a haze of the horizon's colour, which
# thins as the air goes up. Light much brighter than white bleeds round itself
# (bloom). The exposure is set as a camera on automatic sets it, from the mean
# brightness of the view, more from its middle. A filmic curve (AgX, as Blender
# has it) turns the light into a screen's numbers, the corners darken a little,
# and a fine grain keeps smooth skies from banding.
#
# A `Drawer` keeps what it sent to the graphics card: the programs, each shape's
# corners, each picture. A shape that the next world has too isn't sent again.
# A drawer belongs to one OpenGL context, which must be the current one while
# it draws.

@use ModernGL...
@use "github.com/jkroso/MiniFB.jl/context" => GLContext
@use Skia
@use "./World" World Shape Part Coat Place Vec Camera bounds

const Mat = Matrix{Float32}

# ModernGL leaves out the calls that give an input one value for all corners
const OPENGL = "/System/Library/Frameworks/OpenGL.framework/OpenGL"
glVertexAttrib3f(i, x, y, z) = if Sys.isapple()
  ccall((:glVertexAttrib3f, OPENGL), Cvoid, (GLuint, GLfloat, GLfloat, GLfloat), i, x, y, z)
else
  p = GLContext.proc(:glVertexAttrib3f)
  p == C_NULL || ccall(p, Cvoid, (GLuint, GLfloat, GLfloat, GLfloat), i, x, y, z)
end
glVertexAttrib4f(i, x, y, z, w) = if Sys.isapple()
  ccall((:glVertexAttrib4f, OPENGL), Cvoid, (GLuint, GLfloat, GLfloat, GLfloat, GLfloat), i, x, y, z, w)
else
  p = GLContext.proc(:glVertexAttrib4f)
  p == C_NULL || ccall(p, Cvoid, (GLuint, GLfloat, GLfloat, GLfloat, GLfloat), i, x, y, z, w)
end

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
uniform vec4 clip;      // what's under this plane isn't drawn, as under the water in its mirror
uniform float sway;     // how far, in radians, each copy leans in the wind about its foot
uniform float clock;
out vec3 w_at;
out vec3 w_n;
out vec2 w_uv;
out vec3 w_tint;
out vec4 w_sun;
const vec3 WIND = vec3(0.330, 0.944, 0.0);   // the axis the wind leans things round
void main() {
  mat3 m = mat3(ax, ay, az);
  vec3 p = m * at;
  if (sway > 0.0) {
    float ph = fract(sin(dot(origin.xy, vec2(12.9898, 78.233))) * 43758.5453) * 6.2832;
    p += sway * (0.69 * sin(0.8 * clock + ph) + 0.31 * sin(2.1 * clock + 1.7 * ph)) * cross(WIND, p);
  }
  p += origin;
  w_at = p;
  w_n = dot(facing, facing) > 0.0 ? transpose(inverse(m)) * facing : vec3(0.0);
  w_uv = place;
  w_tint = tint * itint;
  w_sun = sunseen * vec4(p, 1.0);
  gl_ClipDistance[0] = dot(vec4(p, 1.0), clip);
  gl_Position = seen * vec4(p, 1.0);
}
"""

# Grass blades near the eye, as 3D.html has them: a clump in each square of
# GRASS_CELL round the eye, each at a random place in its square that stays put
# as the eye moves, where the ground's map says grass grows. Each takes the
# colour of the lawn's pattern under it, lighter toward its tip, and sways.
const BLADES_VS = """
#version 410 core
layout(location = 0) in vec3 at;
layout(location = 1) in vec3 facing;
layout(location = 2) in vec2 place;   // how far up its blade the corner is, in x
uniform mat4 seen;
uniform mat4 sunseen;
uniform vec4 clip;
uniform vec2 middle;        // the eye, seen from above
uniform int across;         // squares along each side of the square round it
uniform float cell;
uniform float reach;
uniform sampler2D ground;   // where grass grows (red) and how high the ground is (green)
uniform vec2 ground_lo;     // the map's corner and how many metres it's across
uniform float ground_size;
uniform sampler2D lawn;     // the lawn's pattern, and how many metres one repeat of it covers
uniform float lawn_size;
uniform float clock;
out vec3 w_at;
out vec3 w_n;
out vec2 w_uv;
out vec3 w_tint;
out vec4 w_sun;
float gh(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
void main() {
  vec2 corner = (floor(middle / cell) + vec2(gl_InstanceID % across, gl_InstanceID / across) - float(across / 2)) * cell;
  float r1 = gh(corner), r2 = gh(corner + 17.3), r3 = gh(corner + 5.1);
  vec2 root = corner + vec2(r1, r2) * cell;
  vec2 m = (root - ground_lo) / ground_size;
  vec2 g = textureLod(ground, m, 0.0).rg;
  float inside = step(0.0, m.x) * step(m.x, 1.0) * step(0.0, m.y) * step(m.y, 1.0);
  float s = smoothstep(reach, reach * 0.65, length(root - middle)) * smoothstep(0.35, 0.65, g.r) * inside * (0.7 + 0.6 * r3);
  float turn = r1 * 6.2832, c = cos(turn), sn = sin(turn), up = place.x;
  vec3 p = vec3(c * at.x - sn * at.y, sn * at.x + c * at.y, at.z * s);
  float sway = sin(clock * 1.7 + root.x * 0.35 - root.y * 0.21) * 0.5 + sin(clock * 3.1 + root.x * 1.3) * 0.25;
  p.xy += vec2(0.012, -0.006) * sway * up * up * s;
  p += vec3(root, g.g + 0.005);
  vec3 grass = textureLod(lawn, vec2(root.x, -root.y) / lawn_size, 0.0).rgb;
  w_tint = mix(grass * 0.9, grass * vec3(1.25, 1.35, 0.9) + vec3(0.02, 0.03, 0.0), up) * (0.8 + 0.4 * r2);
  w_n = vec3(c * facing.x - sn * facing.y, sn * facing.x + c * facing.y, facing.z);
  w_at = p;
  w_uv = vec2(0.0);
  w_sun = sunseen * vec4(p, 1.0);
  gl_ClipDistance[0] = dot(vec4(p, 1.0), clip);
  gl_Position = s < 0.02 ? vec4(2.0, 2.0, 2.0, 1.0) : seen * vec4(p, 1.0);
}
"""

# The ground's map for the blades, drawn from above: grass where the highest
# surface is a coat with blades, and that surface's height
const MAP_FS = """
#version 410 core
in vec3 w_at;
uniform bool grassy;
out vec4 result;
void main() { result = vec4(grassy ? 1.0 : 0.0, w_at.z, 0.0, 1.0); }
"""

const COMMON = """
const float PI = 3.14159265;
// Where the way `d` is in the sky's picture. z is up, and the middle column is the way y points.
vec2 sky_place(vec3 d) { return vec2(0.5 + atan(d.x, d.y) / (2.0 * PI), acos(clamp(d.z, -1.0, 1.0)) / PI); }
float lum(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }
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
uniform sampler2D pattern;
uniform bool patterned;
uniform sampler2D relief;
uniform bool relieved;
uniform float size;
uniform bool top;
uniform float patches;
uniform float cutout;
uniform float through;
uniform bool water;
uniform bool shopfront;
uniform sampler2D shop_mask;
uniform sampler2D shop_rooms;
uniform sampler2D shop_goods;
uniform vec3 frame;
uniform vec3 fascia;
uniform float storey;
uniform sampler2D mirror;
uniform bool mirrored;
uniform vec2 view;
uniform float clock;
uniform sampler2D sky;
uniform float sky_levels;
uniform sampler2DShadow shade;
uniform bool shaded;
uniform float shade_step;
uniform vec3 eye;
uniform vec3 sun;
uniform vec3 sunlight;
uniform vec3 sh[9];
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
// Smooth noise, for a lawn's patches
float hash(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
float noise(vec2 p) {
  vec2 i = floor(p), f = fract(p), u = f * f * (3.0 - 2.0 * f);
  return mix(mix(hash(i), hash(i + vec2(1, 0)), u.x), mix(hash(i + vec2(0, 1)), hash(i + vec2(1, 1)), u.x), u.y);
}
float noises(vec2 p) { return 0.5 * noise(p) + 0.3 * noise(p * 2.03 + 1.7) + 0.2 * noise(p * 4.1 + 3.1); }
vec2 ripple(vec2 uv) { return texture(relief, uv).xy * 2.0 - 1.0; }
// Shopfronts, as 3D.html draws them. The mask is 3.55 m high, its glass 0.52 m under its top and 0.14 m over its foot.
const float FRONT = 3.55, GLASS_TOP = 0.52;
// What you see through the glass of a bay 6 m wide, `x` along it and `y` up its front, facing `n`: the ray from the eye
// meets the room's side walls, ceiling, floor or back wall, and the goods on display a metre in (interior mapping).
// `k` is the bay's own random number, which picks its depth, its colours, its goods and whether its lamps are on.
vec3 room(vec3 n, float x, float y, float k) {
  vec3 t = vec3(-n.y, n.x, 0.0), r = normalize(w_at - eye), rt = vec3(dot(r, t), r.z, max(-dot(r, n), 0.02));
  float W = 6.0, D = 5.0 + 3.0 * fract(k * 3.1), yy = y * storey / FRONT;
  float goods = floor(fract(k * 5.3) * 4.0), back = floor(fract(k * 9.7) * 4.0);
  vec3 e = vec3(x, yy, 0.0);
  float daylight = 0.3 * smoothstep(-0.1, 0.4, sun.z);   // a twentieth of the sun above the air, as 3D.html has it
  float on = sun.z < 0.02 ? step(0.22, fract(k * 17.3)) : 1.0;
  vec3 lamp = mix(vec3(1.0, 0.86, 0.68), vec3(1.0, 0.95, 0.88), fract(k * 23.1)) * 0.11 * on;
  float tx = rt.x > 0.0 ? (W - x) / rt.x : x / max(-rt.x, 1e-4);
  float ty = rt.y > 0.0 ? (storey - yy) / rt.y : yy / max(-rt.y, 1e-4);
  float tz = D / rt.z, d = min(min(tx, ty), tz);
  vec3 h = e + rt * d, c;
  vec3 wall = mix(vec3(0.78, 0.74, 0.66), mix(vec3(0.55, 0.62, 0.55), vec3(0.72, 0.55, 0.45), fract(k * 41.0)), step(0.6, fract(k * 29.0)));
  float spot = 0.0;
  if (d == tz) c = texture(shop_rooms, vec2((back * W + clamp(h.x, 0.0, W)) / 24.0, 1.0 - clamp(h.y / storey, 0.0, 1.0))).rgb * (wall / 0.78);
  else if (d == tx) {
    c = wall * (0.62 + 0.05 * sin(h.z * 2.0));
    float shelf = step(fract(h.y / 0.45), 0.08) * step(0.4, h.y) * step(h.y, 2.4) * step(fract(h.z / 2.8), 0.6);
    c = mix(c, vec3(0.35, 0.28, 0.22), shelf);
  } else if (rt.y > 0.0) {
    vec2 q = fract(h.xz / vec2(2.0, 1.8)) - 0.5;
    float lit = smoothstep(0.08, 0.02, length(q));
    c = mix(vec3(0.86), vec3(1.0), lit);
    spot = lit * 6.0;
  } else {
    c = mix(vec3(0.42, 0.30, 0.20), vec3(0.62, 0.60, 0.56), step(0.5, fract(k * 13.0)))
      * (0.85 + 0.15 * hash(vec2(floor(h.z / 0.18), floor(h.x / 1.2)))) * (0.8 + 0.2 * smoothstep(0.0, 0.05, fract(h.z / 0.18)));
  }
  float fall = 0.55 + 0.45 * exp(-h.z * 0.12);
  vec3 day = vec3(0.92, 0.96, 1.04) * daylight * exp(-h.z * 0.45);
  vec3 col = c * (lamp * fall * (0.75 + 0.25 * smoothstep(0.0, storey, h.y)) + day) + lamp * spot;
  vec3 p = e + rt * (0.9 / rt.z);
  if (p.x > 0.05 && p.x < W - 0.05 && p.y > 0.0 && p.y < storey) {
    vec4 g = texture(shop_goods, vec2((goods * W + p.x) / 24.0, 1.0 - p.y / storey));
    col = mix(col, g.rgb * (lamp * 1.1 + daylight * 0.6), g.a);
  }
  return col * (0.75 + 0.25 * smoothstep(0.0, 0.8, yy));   // darker low down, where the sill and floor are in shadow
}
// Water: the world in its mirror, or the sky, through ripples that the wind moves, and the water's own murky colour
// where it reflects less, as 3D.html has it
vec3 waters() {
  vec3 to = eye - w_at;
  float dist = length(to);
  vec3 v = to / dist;
  vec2 p = vec2(w_at.x, -w_at.y), t = vec2(clock);
  vec2 d = !relieved ? vec2(0.0) :   // with no picture of ripples it's still
           ripple(p / 9.0 + t * vec2(0.013, 0.008)) * 0.55 + ripple(p / 3.1 - t * vec2(0.021, -0.015)) * 0.35
         + ripple(p / 1.1 + t * vec2(-0.03, 0.04)) * 0.25 + ripple(p / 31.0 + t * vec2(0.003, -0.002)) * 0.5;
  d *= 0.9 / (1.0 + dist / 140.0);   // the ripples fade into a smooth sheen further off
  vec3 n = normalize(vec3(d.x, -d.y, 1.0));
  float f = 0.02 + 0.98 * pow(1.0 - max(dot(n, v), 0.0), 5.0);
  vec3 r = reflect(-v, n);
  vec3 seen = textureLod(sky, sky_place(normalize(vec3(r.xy, max(r.z, 0.01)))), 0.0).rgb;
  if (mirrored) {
    vec2 m = gl_FragCoord.xy / view + d * 0.035;
    float inside = step(0.0, m.x) * step(m.x, 1.0) * step(0.0, m.y) * step(m.y, 1.0);
    seen = mix(seen, texture(mirror, clamp(m, vec2(0.001), vec2(0.999))).rgb, inside);
  }
  vec3 body = colour * (skylight(vec3(0.0, 0.0, 1.0)) + sunlight * max(sun.z, 0.0)) / PI;
  float s = max(dot(r, sun), 0.0);
  return mix(body, seen, f) + sunlight * (pow(s, 1400.0) * 40.0 + pow(s, 180.0) * 0.6) * smoothstep(-0.02, 0.05, sun.z);
}
void main() {
  if (water) { result = vec4(min(waters(), vec3(3000.0)), 1.0); return; }
  float alpha = 1.0;
  if (cutout > 0.0) {
    // A cut-out is sharper further off, so far crowns of leaves stay full
    float a = texture(picture, w_uv).a;
    vec2 g = vec2(length(dFdx(w_uv)), length(dFdy(w_uv))) * vec2(textureSize(picture, 0));
    a = clamp(a * (1.0 + 0.3 * log2(max(max(g.x, g.y), 1.0))), 0.0, 1.0);
    alpha = clamp((a - cutout) / max(fwidth(a), 1e-4) + 0.5, 0.0, 1.0);
    if (alpha <= 0.0) discard;
  }
  vec3 n = w_n;
  if (dot(n, n) < 1e-12) n = cross(dFdx(w_at), dFdy(w_at));
  n = normalize(n);
  vec3 v = normalize(eye - w_at);
  if (through <= 0.0 && dot(n, v) < 0.0) n = -n;
  vec3 base = colour * w_tint;
  if (pictured) base *= texture(picture, w_uv).rgb;
  float r = rough, m = metal;
  if (surfaced) { vec4 s = texture(surface, w_uv); r *= s.g; m *= s.b; }
  // A shopfront's bay: its front from the mask, its glass, and blinds in some
  vec3 inside = vec3(0.0);
  if (shopfront) {
    float u = w_uv.x * 24.0, bay = floor(u / 6.0), x = u - bay * 6.0, y = (1.0 - w_uv.y) * FRONT;
    float k = hash(vec2(bay * 1.37 + floor(w_at.z / 3.0) * 7.1, floor(w_at.x / 61.0) * 0.37 + floor(-w_at.y / 61.0) * 0.71));
    float front = floor(fract(k * 7.7) * 8.0), row = floor(front / 4.0), col = front - row * 4.0;
    vec4 f = texture(shop_mask, vec2((col * 6.0 + x) / 24.0, (row + w_uv.y) * 0.5));
    float glass = 1.0 - f.a, blinds = fract(k * 31.0) > 0.8 ? 0.5 + 1.8 * fract(k * 13.7) : 0.0;
    float blind = glass * step(FRONT - GLASS_TOP - blinds, y);
    vec3 solid = mix(frame, fascia, f.r);
    solid = mix(solid, vec3(0.86, 0.85, 0.81), f.g * (1.0 - f.b));
    solid = mix(solid, f.g > 0.5 ? frame * 0.7 : vec3(0.92, 0.91, 0.88), f.b);
    vec3 blind_c = mix(vec3(0.78, 0.74, 0.66), vec3(0.42, 0.45, 0.48), fract(k * 7.3)) * (0.92 + 0.08 * step(0.5, fract(y / 0.05)));
    base = mix(mix(solid, vec3(0.0), glass), blind_c, blind);
    float clear = glass * (1.0 - blind);
    r = mix(0.45, 0.04, clear);
    m = 0.0;
    if (clear > 0.001) inside = room(n, x, y, k) * clear * (1.0 - (0.04 + 0.96 * pow(1.0 - max(dot(v, n), 0.0), 5.0)));
  }
  // A pattern and its relief, laid on from above and from the sides by where the point is
  float occ = 1.0;
  if (patterned || relieved) {
    vec3 w3 = top ? vec3(0.0, 0.0, 1.0) : pow(abs(n), vec3(6.0));
    w3 /= w3.x + w3.y + w3.z;
    vec2 ux = vec2(w_at.y, -w_at.z) / size, uy = vec2(w_at.x, -w_at.z) / size, uz = vec2(w_at.x, -w_at.y) / size;
    if (patterned) {
      vec4 A = texture(pattern, uz) * w3.z;
      if (w3.x > 0.01) A += texture(pattern, ux) * w3.x;
      if (w3.y > 0.01) A += texture(pattern, uy) * w3.y;
      // the same picture seven times bigger makes some places lighter and some darker, so the repeat doesn't show
      vec2 big = (w3.z > 0.5 ? uz : (w3.x > w3.y ? ux : uy)) * 0.137 + 0.31;
      float mean = dot(textureLod(pattern, vec2(0.5), 12.0).rgb, vec3(0.333)), here = dot(texture(pattern, big).rgb, vec3(0.333));
      A.rgb *= mix(1.0, here / max(mean, 1e-3), 0.45);
      base *= A.rgb;
      r *= A.a;
    }
    if (relieved) {
      vec4 tz = texture(relief, uz);
      vec3 nz = tz.xyz * 2.0 - 1.0;
      vec3 bent = vec3(nz.xy + n.xy, abs(nz.z) * n.z) * w3.z;
      occ = tz.a * w3.z;
      if (!top) {
        vec4 tx = texture(relief, ux), ty = texture(relief, uy);
        vec3 nx = tx.xyz * 2.0 - 1.0, ny = ty.xyz * 2.0 - 1.0;
        bent += vec3(abs(nx.z) * n.x, nx.x + n.y, nx.y + n.z) * w3.x + vec3(ny.x + n.x, abs(ny.z) * n.y, ny.y + n.z) * w3.y;
        occ += tx.a * w3.x + ty.a * w3.y;
      }
      n = normalize(bent);
      base *= mix(1.0, occ, 0.8);
    }
  }
  if (patches > 0.0) {
    vec2 P = vec2(w_at.x, -w_at.y);
    float m1 = noises(P / 26.0), m2 = noises(P / 6.3 + 11.0), m3 = noises(P / 1.7 + 5.0);
    vec3 b = base * mix(vec3(0.80, 1.0, 0.78), vec3(1.25, 1.08, 0.62), smoothstep(0.42, 0.8, m1)) * (0.78 + 0.34 * m2) * (0.9 + 0.2 * m3) * 0.72;
    base = mix(base, mix(b, vec3(lum(b)), 0.12), patches);
  }
  r = clamp(r, 0.04, 1.0);
  vec3 f0 = mix(vec3(0.04), base, m);
  vec3 diffuse = base * (1.0 - m);
  float nv = max(dot(n, v), 1e-4);
  vec3 light = glow + inside;
  float nl = dot(n, sun), lit = sunlit();
  if (nl > 0.0) {
    vec3 h = normalize(sun + v);
    float nh = max(dot(n, h), 0.0), vh = max(dot(v, h), 0.0);
    float a2 = r * r * r * r;
    float d = a2 / (PI * pow(nh * nh * (a2 - 1.0) + 1.0, 2.0));
    float k = (r + 1.0) * (r + 1.0) / 8.0;
    float g = nv / (nv * (1.0 - k) + k) * nl / (nl * (1.0 - k) + k);
    vec3 f = f0 + (1.0 - f0) * pow(1.0 - vh, 5.0);
    light += ((1.0 - f) * diffuse / PI + d * g * f / max(4.0 * nv * nl, 1e-4)) * sunlight * nl * lit;
  }
  if (through > 0.0) {
    // sunlight through leaves, brightest looking toward the sun
    float back = pow(max(dot(v, -sun), 0.0), 3.0), wrap = max(dot(-n, sun), 0.0);
    light += through * sunlight * diffuse * vec3(1.0, 1.15, 0.6) * (0.10 + 0.55 * back) * (0.4 + 0.6 * wrap) * lit;
  }
  vec3 fr = f0 + (max(vec3(1.0 - r), f0) - f0) * pow(1.0 - max(dot(n, v), 0.0), 5.0);
  vec3 seen_sky = textureLod(sky, sky_place(reflect(-v, n)), r * sky_levels).rgb;
  light += diffuse * max(skylight(n), 0.0) / PI * (1.0 - fr) + seen_sky * fr * (1.0 - 0.7 * r);
  result = vec4(light, alpha);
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
uniform vec3 sun;
uniform vec3 sunlight;
out vec4 result;
$COMMON
void main() {
  vec4 far = unseen * vec4(at, 1.0, 1.0);
  vec3 d = normalize(far.xyz / far.w - eye);
  vec3 c = textureLod(sky, sky_place(d), 0.0).rgb;
  // the sun's disc, half a degree across and darker at its edge, as bright as it is: the bloom spreads it
  float mu = dot(d, sun), edge = 0.99997;
  float disc = smoothstep(edge, edge + 0.000008, mu) * (0.4 + 0.6 * sqrt(max(0.0, 1.0 - (1.0 - mu) / (1.0 - edge))));
  result = vec4(c + sunlight * disc * 300.0 * step(-0.02, d.z), 1.0);
}
"""

const SUN_VS = """
#version 410 core
layout(location = 0) in vec3 at;
layout(location = 2) in vec2 place;
layout(location = 4) in vec3 ax;
layout(location = 5) in vec3 ay;
layout(location = 6) in vec3 az;
layout(location = 7) in vec3 origin;
uniform mat4 sunseen;
uniform float sway;
uniform float clock;
out vec2 uv;
const vec3 WIND = vec3(0.330, 0.944, 0.0);
void main() {
  uv = place;
  vec3 p = mat3(ax, ay, az) * at;
  if (sway > 0.0) {   // as the parts' pass leans it
    float ph = fract(sin(dot(origin.xy, vec2(12.9898, 78.233))) * 43758.5453) * 6.2832;
    p += sway * (0.69 * sin(0.8 * clock + ph) + 0.31 * sin(2.1 * clock + 1.7 * ph)) * cross(WIND, p);
  }
  gl_Position = sunseen * vec4(p + origin, 1.0);
}
"""

const SUN_FS = """
#version 410 core
void main() {}
"""

"What the sun's pass draws for a cut-out: nothing where the picture is clear"
const CUT_FS = """
#version 410 core
in vec2 uv;
uniform sampler2D picture;
uniform float cutout;
void main() {
  vec2 g = vec2(length(dFdx(uv)), length(dFdy(uv))) * vec2(textureSize(picture, 0));
  if (texture(picture, uv).a * (1.0 + 0.3 * log2(max(max(g.x, g.y), 1.0))) < cutout) discard;
}
"""

# --- the picture ---------------------------------------------------------------

"""
Sixteen ways out from a surface, for the ambient occlusion: spread over the
half of a ball, more of them near the middle and near the surface
"""
const AROUND = join(map(0:15) do i
  t = (i + 0.5) / 16
  a, r, k = i * 2.39996, sqrt(t), 0.1 + 0.9 * ((i + 1) / 16)^2
  "vec3($(round(r * cos(a) * k, digits=4)), $(round(r * sin(a) * k, digits=4)), $(round(sqrt(1 - t) * k, digits=4)))"
end, ", ")

const WHERE = """
uniform sampler2D depth;
uniform mat4 unseen;
uniform vec3 eye;
// Where the surface seen at `uv` is in the world, from the eye
vec3 where(vec2 uv) {
  vec4 p = unseen * vec4(uv * 2.0 - 1.0, texture(depth, uv).r * 2.0 - 1.0, 1.0);
  return p.xyz / p.w - eye;
}
"""

const SHADE_FS = """
#version 410 core
in vec2 at;
uniform mat4 seen;
uniform vec2 px;
uniform float radius;
uniform float falloff;
uniform float strength;
out vec4 result;
$WHERE
const vec3 AROUND[16] = vec3[]($AROUND);
const int BAYER[16] = int[](0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5);
void main() {
  vec2 uv = at * 0.5 + 0.5;
  if (texture(depth, uv).r >= 1.0) { result = vec4(1.0); return; }
  vec3 P = where(uv);
  float d = length(P);
  // the way the surface faces, from its neighbours on the side that's nearer in depth, so edges stay sharp
  vec3 r = where(uv + vec2(px.x, 0.0)) - P, l = P - where(uv - vec2(px.x, 0.0));
  vec3 u = where(uv + vec2(0.0, px.y)) - P, b = P - where(uv - vec2(0.0, px.y));
  vec3 n = normalize(cross(abs(length(P + r) - d) < abs(length(P - l) - d) ? r : l, abs(length(P + u) - d) < abs(length(P - b) - d) ? u : b));
  if (dot(n, P) > 0.0) n = -n;
  // turned another way at each pixel of a square of four by four, which the blur then smooths away
  ivec2 c = ivec2(gl_FragCoord.xy) & 3;
  float a = (float(BAYER[c.y * 4 + c.x]) + 0.5) / 16.0 * 6.2831853;
  vec3 w = vec3(cos(a), sin(a), 0.37);
  vec3 t = normalize(w - n * dot(w, n)), s = cross(n, t);
  float hidden = 0.0;
  for (int i = 0; i < 16; i++) {
    vec3 q = P + (t * AROUND[i].x + s * AROUND[i].y + n * AROUND[i].z) * radius;
    vec4 p = seen * vec4(q + eye, 1.0);
    vec2 sp = p.xy / p.w * 0.5 + 0.5;
    if (p.w <= 0.0 || any(lessThan(sp, vec2(0.0))) || any(greaterThan(sp, vec2(1.0)))) continue;
    float there = length(where(sp)), here = length(q);
    hidden += step(there, here - 0.02 * radius) * smoothstep(0.0, 1.0, falloff * radius / abs(d - there));
  }
  result = vec4(pow(1.0 - hidden / 16.0, strength));
}
"""

"The ambient occlusion smoothed over four by four pixels, but not across an edge"
const SMOOTH_FS = """
#version 410 core
in vec2 at;
uniform sampler2D shading;
out vec4 result;
$WHERE
void main() {
  ivec2 c = ivec2(gl_FragCoord.xy), most = textureSize(depth, 0) - 1;
  float d = length(where(at * 0.5 + 0.5)), sum = 0.0, total = 0.0;
  for (int j = -2; j < 2; j++)
    for (int i = -2; i < 2; i++) {
      ivec2 q = clamp(c + ivec2(i, j), ivec2(0), most);
      float k = exp(-abs(length(where((vec2(q) + 0.5) / vec2(most + 1))) - d) / (0.02 * d + 0.05));
      sum += texelFetch(shading, q, 0).r * k;
      total += k;
    }
  result = vec4(sum / max(total, 1e-4));
}
"""

"Half the size of `from`, by thirteen samples. The first step keeps only light much brighter than white."
const SHRINK_FS = """
#version 410 core
in vec2 at;
uniform sampler2D from;
uniform vec2 px;
uniform bool first;
out vec4 result;
$COMMON
vec3 near(vec2 uv, vec2 o) { return texture(from, uv + o * px).rgb; }
void main() {
  vec2 uv = at * 0.5 + 0.5;
  vec3 c = near(uv, vec2(0.0)) * 0.125
         + (near(uv, vec2(-2.0, 2.0)) + near(uv, vec2(2.0, 2.0)) + near(uv, vec2(-2.0, -2.0)) + near(uv, vec2(2.0, -2.0))) * 0.03125
         + (near(uv, vec2(0.0, 2.0)) + near(uv, vec2(-2.0, 0.0)) + near(uv, vec2(2.0, 0.0)) + near(uv, vec2(0.0, -2.0))) * 0.0625
         + (near(uv, vec2(-1.0, 1.0)) + near(uv, vec2(1.0, 1.0)) + near(uv, vec2(-1.0, -1.0)) + near(uv, vec2(1.0, -1.0))) * 0.125;
  if (first) c = min(c, vec3(1000.0)) * smoothstep(2.2, 2.7, lum(c));
  result = vec4(c, 1.0);
}
"""

"Twice the size of `from`, blurred, to add to the step above"
const GROW_FS = """
#version 410 core
in vec2 at;
uniform sampler2D from;
uniform vec2 px;
uniform float spread;
out vec4 result;
void main() {
  vec2 uv = at * 0.5 + 0.5;
  vec3 c = vec3(0.0);
  for (int j = -1; j <= 1; j++)
    for (int i = -1; i <= 1; i++)
      c += texture(from, uv + vec2(i, j) * px).rgb * float((2 - abs(i)) * (2 - abs(j)));
  result = vec4(c / 16.0 * spread, 1.0);
}
"""

"How bright the view is, for the exposure: a log of each place's brightness, weighted more in the middle"
const METER_FS = """
#version 410 core
in vec2 at;
uniform sampler2D lit;
uniform vec2 px;
out vec4 result;
$COMMON
void main() {
  vec2 uv = at * 0.5 + 0.5;
  float s = 0.0;
  for (int i = 0; i < 4; i++) s += log(max(lum(texture(lit, uv + vec2(i == 0 || i == 3 ? -1.0 : 1.0, i < 2 ? -1.0 : 1.0) * px).rgb), 1e-4));
  vec2 q = uv - 0.5;
  float w = 1.0 + 2.0 * exp(-dot(q, q) * 9.0);
  result = vec4(s * 0.25 * w, w, 0.0, 1.0);
}
"""

const GRADE_FS = """
#version 410 core
in vec2 at;
uniform sampler2D lit;
uniform sampler2D shading;
uniform sampler2D glow;
uniform sampler2D meter;
uniform sampler2D sky;
uniform float meter_top;
uniform float sky_levels;
uniform bool shaded;
uniform float haze;
uniform float haze_high;
uniform vec3 sun;
uniform vec3 sunlight;
uniform float key;
uniform float target;
uniform float bias;
uniform float grain;
out vec4 result;
$COMMON
$WHERE
// AgX, the filmic curve that Blender uses, a little punchier, back to amounts of light
vec3 agx(vec3 c) {
  const mat3 inM = mat3(0.856627153315983, 0.137318972929847, 0.11189821299995, 0.0951212405381588, 0.761241990602591, 0.0767994186031903, 0.0482516061458583, 0.101439036467562, 0.811302368396859);
  const mat3 outM = mat3(1.1271005818144368, -0.1413297634984383, -0.14132976349843826, -0.11060664309660323, 1.157823702216272, -0.11060664309660294, -0.016493938717834573, -0.016493938717834257, 1.2519364065950405);
  const float lo = -12.47393, hi = 4.026069;
  c = inM * max(c, 1e-10);
  c = (clamp(log2(c), lo, hi) - lo) / (hi - lo);
  vec3 x2 = c * c, x4 = x2 * x2;
  c = 15.5 * x4 * x2 - 40.14 * x4 * c + 31.96 * x4 - 6.868 * x2 * c + 0.4298 * x2 + 0.1191 * c - 0.00232;
  float l = lum(c);
  c = pow(max(l + 1.12 * (c - l), 0.0), vec3(1.08));
  return clamp(pow(max(outM * c, 0.0), vec3(2.2)), 0.0, 1.0);
}
float hash(vec2 p) { vec3 q = fract(vec3(p.xyx) * 0.1031); q += dot(q, q.yzx + 33.33); return fract((q.x + q.y) * q.z); }
void main() {
  vec2 uv = at * 0.5 + 0.5;
  vec3 c = texture(lit, uv).rgb;
  vec3 to = where(uv);
  float dist = length(to);
  vec3 way = to / max(dist, 1e-3);
  bool solid = texture(depth, uv).r < 1.0;
  // the sky under the horizon is ground beyond all that's drawn, as far off as level ground would be
  if (!solid && way.z < 0.0) dist = min(max(eye.z, 1.0) / -way.z, 1e7);
  if (solid || way.z < 0.0) {
    if (solid && shaded) c *= texture(shading, uv).r;
    // The haze: light that the air between the eye and the surface sends toward the eye, coloured as the horizon is
    // that way, darker looking down. The air thins as it goes up, so from high over a town you see far.
    float rise = way.z * dist / haze_high;
    float thick = haze * dist * exp(-max(eye.z, 0.0) / haze_high) * (abs(rise) < 1e-3 ? 1.0 : (1.0 - exp(-rise)) / rise);
    vec3 air = textureLod(sky, sky_place(normalize(vec3(way.xy, clamp(way.z, 0.04, 0.3)))), max(sky_levels - 4.0, 0.0)).rgb;
    air = air * mix(1.0, 0.5, clamp(-way.z * 2.5, 0.0, 1.0)) + sunlight * 0.002 * pow(max(dot(way, sun), 0.0), 16.0);
    c = mix(air, c, exp(-thick));
  }
  c += texture(glow, uv).rgb * 0.32;
  // The exposure: the view's mean brightness made a mid grey, but no more than a few stops from what the light asks for
  vec2 m = textureLod(meter, vec2(0.5), meter_top).rg;
  float e = clamp(key / (exp(m.r / max(m.g, 1e-6)) + 1e-5), target * 0.35, target * 1.6) * bias;
  c = agx(c * e);
  vec2 q = uv - 0.5;
  c *= 1.0 - 0.22 * dot(q, q) * 1.6;
  c += (hash(gl_FragCoord.xy + grain) - 0.5) * 0.006;
  c = clamp(c, 0.0, 1.0);
  result = vec4(mix(12.92 * c, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c)), 1.0);
}
"""

compile(kind, source) = begin
  s = glCreateShader(kind)
  source = GLContext.glsl(source)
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
uniform(p::Program, name, x::NTuple{2}) = glUniform2f(place(p, name), Float32.(x)...)
uniform(p::Program, name, x::NTuple{3}) = glUniform3f(place(p, name), Float32.(x)...)
uniform(p::Program, name, x::NTuple{4}) = glUniform4f(place(p, name), Float32.(x)...)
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
  cut::Program          # the sun's pass for a cut-out
  shade::Program        # and the passes that make the picture
  smooth::Program
  shrink::Program
  grow::Program
  meter::Program
  grade::Program
  blades::Program       # grass near the eye, and the map of where it grows
  map::Program
  vao::GLuint
  shapes::IdDict{Any,Corners}
  places::IdDict{Any,Places}
  pictures::IdDict{Any,Tuple{GLuint,Int}}   # a texture and the frame that last used it
  sky_of::Any                               # the picture that the sky's texture and light were made from
  sky_texture::GLuint
  sky_levels::Int
  sh::Vector{Vec}
  frame::Int
  size::Tuple{Int,Int}
  fb::Dict{Symbol,GLuint}         # the framebuffers that a frame is drawn through, as big as the view
  tex::Dict{Symbol,GLuint}        # their textures
  rb::Vector{GLuint}              # and their buffers that no shader reads
  glows::Vector{Tuple{Int,Int}}   # how big each step of the bloom is
  half::Tuple{Int,Int}            # how big the water's mirror is
  one::GLuint           # the framebuffer of the finished picture, to show and to read
  sun_map::GLuint       # the sun's framebuffer and its map of depths
  sun_depth::GLuint
  meter_map::GLuint     # the framebuffer and texture of the view's brightness, METER pixels
  meter_tex::GLuint
  white::GLuint         # a picture of one white pixel, for a coat with no picture
  ground_map::GLuint    # the framebuffer and texture of where grass grows round the eye, and how high the ground is
  ground_tex::GLuint
  ground_lo::NTuple{2,Float32}   # its corner
  ground_of::UInt                # the parts it was drawn from
  ground_z::Float32              # how high the ground is at its middle
  seen::Mat             # the last frame's view and projection, to find what's under the mouse
end

const SUN_MAP = 4096
const SAMPLES = 4
const GLOWS = 5          # steps of the bloom, each half the size of the one before
const METER = (64, 32)
const GRASS_REACH = 25f0  # metres round the eye that blades grow
const GRASS_CELL = 0.18f0 # metres between clumps
const GRASS_HIGH = 18f0   # the highest over the ground that the eye sees blades from
const GRASS_WIN = 80f0    # metres across the ground's map
const GRASS_MAP = 400     # and pixels

made(f) = (id = Ref{GLuint}(0); f(1, id); id[])

"An empty texture, `w` × `h`, for a pass to draw into"
blank(w, h, inside, outside, kind; filter=GL_LINEAR) = begin
  id = made(glGenTextures)
  glActiveTexture(GL_TEXTURE7)
  glBindTexture(GL_TEXTURE_2D, id)
  glTexImage2D(GL_TEXTURE_2D, 0, inside, w, h, 0, outside, kind, C_NULL)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, filter)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, filter == GL_NEAREST ? GL_NEAREST : GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE)
  id
end

"A framebuffer of the textures or buffers `attached`, each a pair of where it's attached and its id"
framebuffer(attached...) = begin
  id = made(glGenFramebuffers)
  glBindFramebuffer(GL_FRAMEBUFFER, id)
  for (point, (kind, x)) in attached
    kind == :texture ? glFramebufferTexture2D(GL_FRAMEBUFFER, point, GL_TEXTURE_2D, x, 0) :
                       glFramebufferRenderbuffer(GL_FRAMEBUFFER, point, GL_RENDERBUFFER, x)
  end
  glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE || error("OpenGL couldn't make a framebuffer")
  id
end

Drawer() = begin
  quad(fs) = program(SKY_VS, fs)
  d = Drawer(program(PARTS_VS, PARTS_FS), quad(SKY_FS), program(SUN_VS, SUN_FS), program(SUN_VS, CUT_FS),
             quad(SHADE_FS), quad(SMOOTH_FS), quad(SHRINK_FS), quad(GROW_FS), quad(METER_FS), quad(GRADE_FS),
             program(BLADES_VS, PARTS_FS), program(PARTS_VS, MAP_FS), made(glGenVertexArrays), IdDict{Any,Corners}(), IdDict{Any,Places}(), IdDict{Any,Tuple{GLuint,Int}}(),
             nothing, 0, 0, Vec[], 0, (0, 0), Dict{Symbol,GLuint}(), Dict{Symbol,GLuint}(), GLuint[], Tuple{Int,Int}[], (0, 0),
             0, 0, 0, 0, 0, 0, 0, 0, (0f0, 0f0), UInt(0), Inf32, Matrix{Float32}(undef, 4, 4))
  d.white = texture(fill(0xff, 4), 1, 1)
  # The sun's map of depths, which the parts' shader compares a point's depth with
  d.sun_depth = blank(SUN_MAP, SUN_MAP, GL_DEPTH_COMPONENT32F, GL_DEPTH_COMPONENT, GL_FLOAT)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_COMPARE_MODE, GL_COMPARE_REF_TO_TEXTURE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_COMPARE_FUNC, GL_LEQUAL)
  d.sun_map = framebuffer(GL_DEPTH_ATTACHMENT => (:texture, d.sun_depth))
  glDrawBuffer(GL_NONE); glReadBuffer(GL_NONE)
  # The view's brightness, made smaller and smaller down to one pixel, which is its mean
  d.meter_tex = blank(METER..., GL_RG16F, GL_RG, GL_HALF_FLOAT, filter=GL_LINEAR_MIPMAP_NEAREST)
  glGenerateMipmap(GL_TEXTURE_2D)
  d.meter_map = framebuffer(GL_COLOR_ATTACHMENT0 => (:texture, d.meter_tex))
  d.ground_tex = blank(GRASS_MAP, GRASS_MAP, GL_RG32F, GL_RG, GL_FLOAT, filter=GL_NEAREST)
  depth = made(glGenRenderbuffers)
  glBindRenderbuffer(GL_RENDERBUFFER, depth)
  glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH_COMPONENT32F, GRASS_MAP, GRASS_MAP)
  d.ground_map = framebuffer(GL_COLOR_ATTACHMENT0 => (:texture, d.ground_tex), GL_DEPTH_ATTACHMENT => (:buffer, depth))
  d
end

"Let go of the framebuffers that are as big as the view"
drop_frames!(d::Drawer) = begin
  for id in values(d.fb); glDeleteFramebuffers(1, Ref(id)) end
  for id in values(d.tex); glDeleteTextures(1, Ref(id)) end
  for id in d.rb; glDeleteRenderbuffers(1, Ref(id)) end
  empty!(d.fb); empty!(d.tex); empty!(d.rb)
  d.size = (0, 0)
end

"""
Make the framebuffers `w` by `h` pixels, if they aren't: the one with four
samples a pixel that the world is drawn into, the one of its light and depths
with one, those of the shading and the bloom, and the finished picture's
"""
size!(d::Drawer, w, h) = begin
  d.size == (w, h) && return
  drop_frames!(d)
  buffer(samples, format) = begin
    id = made(glGenRenderbuffers)
    glBindRenderbuffer(GL_RENDERBUFFER, id)
    glRenderbufferStorageMultisample(GL_RENDERBUFFER, samples, format, w, h)
    push!(d.rb, id)
    (:buffer, id)
  end
  texture(name, w, h, inside, outside, kind; o...) = (id = blank(w, h, inside, outside, kind; o...); d.tex[name] = id; (:texture, id))
  d.fb[:many] = framebuffer(GL_COLOR_ATTACHMENT0 => buffer(SAMPLES, GL_RGBA16F), GL_DEPTH_ATTACHMENT => buffer(SAMPLES, GL_DEPTH_COMPONENT32F))
  d.fb[:lit] = framebuffer(GL_COLOR_ATTACHMENT0 => texture(:lit, w, h, GL_RGBA16F, GL_RGBA, GL_HALF_FLOAT),
                           GL_DEPTH_ATTACHMENT => texture(:depth, w, h, GL_DEPTH_COMPONENT32F, GL_DEPTH_COMPONENT, GL_FLOAT, filter=GL_NEAREST))
  for k in (:shading, :smooth)
    d.fb[k] = framebuffer(GL_COLOR_ATTACHMENT0 => texture(k, w, h, GL_R8, GL_RED, GL_UNSIGNED_BYTE))
  end
  d.half = (max(1, w ÷ 2), max(1, h ÷ 2))
  half = (samples, format) -> (id = made(glGenRenderbuffers); glBindRenderbuffer(GL_RENDERBUFFER, id);
                               glRenderbufferStorageMultisample(GL_RENDERBUFFER, samples, format, d.half...); push!(d.rb, id); (:buffer, id))
  d.fb[:mirror] = framebuffer(GL_COLOR_ATTACHMENT0 => texture(:mirror, d.half..., GL_RGBA16F, GL_RGBA, GL_HALF_FLOAT),
                              GL_DEPTH_ATTACHMENT => half(0, GL_DEPTH_COMPONENT32F))
  d.glows = [(max(1, w >> k), max(1, h >> k)) for k in 1:GLOWS]
  for (k, (gw, gh)) in enumerate(d.glows)
    d.fb[Symbol(:glow, k)] = framebuffer(GL_COLOR_ATTACHMENT0 => texture(Symbol(:glow, k), gw, gh, GL_RGBA16F, GL_RGBA, GL_HALF_FLOAT))
  end
  d.one = d.fb[:one] = framebuffer(GL_COLOR_ATTACHMENT0 => buffer(0, GL_RGBA8), GL_DEPTH_ATTACHMENT => buffer(0, GL_DEPTH_COMPONENT32F))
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

"The light that falls from the sky of `pixels` (`w` × `h`, as a screen has them), as nine spherical harmonics"
sky_light(pixels, w, h) = begin
  sh = fill((0f0, 0f0, 0f0), 9)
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
  end
  sh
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
  d.sh = sky_light(pixels, w, h)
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
life as they are in this frame. `parts` are those to draw, the world's own
unless the view chooses (as WorldView does for a world in tiles). `exposure`
is how much brighter or darker than a camera on automatic the picture is.
`haze` is how much of the light a metre of air at the ground takes, and
`haze_high` how high the air goes before it's a third as thick. `shading`
darkens corners and gaps. `clock` is the seconds that water's ripples and
grass have moved for. `under` is how high the surface under the eye is, if the
caller knows: grass grows near the eye when it's low over the ground.
"""
render!(d::Drawer, world::World, seen::Mat, eye::Vec, w::Int, h::Int; focus::Vec, reach::Float32, exposure=1f0, haze=7f-5, haze_high=1400f0,
        moving=(), parts=world.parts, shading=true, clock=0f0, under=nothing) = begin
  d.frame += 1
  d.seen = seen
  size!(d, w, h)
  sky!(d, world)
  # Skia may have left its own state in the window's context: samplers, buffers for moving pixels, rows of a set length
  glBindVertexArray(d.vao)
  glDisable(GL_SCISSOR_TEST); glDisable(GL_STENCIL_TEST); glDisable(GL_BLEND); glDisable(GL_CULL_FACE)
  glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE); glDepthMask(GL_TRUE); glClearDepth(1.0)
  for unit in 0:15; glBindSampler(unit, 0) end
  glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0); glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
  glPixelStorei(GL_UNPACK_ROW_LENGTH, 0); glPixelStorei(GL_PACK_ROW_LENGTH, 0)
  drawn = parts
  parts = Tuple{Part,Corners,Union{Nothing,Places}}[(p, corners!(d, p.shape), places!(d, p)) for p in drawn if !isempty(p.shape.points)]
  still = length(parts)
  for p in moving
    # A part that moves is drawn at each of its places, and has none when it's nowhere now
    isempty(p.shape.points) || isempty(p.at) || push!(parts, (p, corners!(d, p.shape), moved!(d, p)))
  end
  bind(unit, id) = (glActiveTexture(GL_TEXTURE0 + unit); glBindTexture(GL_TEXTURE_2D, id))
  # The sun's pass
  sunny = world.sun != (0f0, 0f0, 0f0) && world.sun[3] > 0
  sunseen = sunny ? sun_view(world.sun, focus, reach) : Matrix{Float32}(TO_MAP)
  if sunny
    glBindFramebuffer(GL_FRAMEBUFFER, d.sun_map)
    glViewport(0, 0, SUN_MAP, SUN_MAP)
    glEnable(GL_DEPTH_TEST); glDepthFunc(GL_LESS)
    glClear(GL_DEPTH_BUFFER_BIT)
    glEnable(GL_POLYGON_OFFSET_FILL); glPolygonOffset(2f0, 4f0)
    for P in (d.sun, d.cut)
      glUseProgram(P.id)
      uniform(P, "sunseen", inv(TO_MAP) * sunseen); uniform(P, "clock", Float32(clock))
    end
    uniform(d.cut, "picture", 0)
    for (p, c, q) in parts
      if p.coat.cutout > 0
        glUseProgram(d.cut.id)
        uniform(d.cut, "cutout", p.coat.cutout)
        base = picture!(d, p.coat.picture)
        bind(0, base == 0 ? d.white : base)
      else
        glUseProgram(d.sun.id)
      end
      uniform(p.coat.cutout > 0 ? d.cut : d.sun, "sway", p.coat.sway)
      inputs!(c, q); triangles!(c, q)
    end
    glDisable(GL_POLYGON_OFFSET_FILL)
  end
  # The water's mirror: the world drawn again at half the size, turned upside down about the water
  wet = findfirst(x -> x[1].coat.water, parts)
  level = wet === nothing ? 0f0 : parts[wet][1].shape.points[1][3]
  mirrored = wet !== nothing && 0 < eye[3] - level < 900
  if mirrored
    M = Float32[1 0 0 0; 0 1 0 0; 0 0 -1 2level; 0 0 0 1]
    upside = (eye[1], eye[2], 2level - eye[3])
    glBindFramebuffer(GL_FRAMEBUFFER, d.fb[:mirror])
    glViewport(0, 0, d.half...)
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)
    sky_pass!(d, world, seen * M, upside, sunny)
    glEnable(GL_CLIP_DISTANCE0)
    parts_pass!(d, world, filter(x -> !x[1].coat.water, parts), seen * M, upside, sunseen, sunny; clip=(0f0, 0f0, 1f0, -level))
    glDisable(GL_CLIP_DISTANCE0)
  end
  # Where grass grows near the eye
  lawn = findfirst(x -> x[1].coat.blades && !isempty(x[1].coat.pattern), parts)
  under === nothing || (d.ground_z = under)
  lawn === nothing || eye[3] - d.ground_z > GRASS_HIGH + 10 || ground_map!(d, view(parts, 1:still), eye)
  glBindFramebuffer(GL_FRAMEBUFFER, d.fb[:many])
  glViewport(0, 0, w, h)
  glClearColor(0, 0, 0, 1)
  glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)
  sky_pass!(d, world, seen, eye, sunny)
  parts_pass!(d, world, parts, seen, eye, sunseen, sunny; mirrored, clock)
  lawn !== nothing && eye[3] - d.ground_z < GRASS_HIGH && blades_pass!(d, world, seen, eye, sunseen, sunny, parts[lawn][1].coat; clock)
  # One sample a pixel, of the light and the depths, for the passes that make the picture
  glBindFramebuffer(GL_READ_FRAMEBUFFER, d.fb[:many])
  glBindFramebuffer(GL_DRAW_FRAMEBUFFER, d.fb[:lit])
  glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST)
  glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_DEPTH_BUFFER_BIT, GL_NEAREST)
  develop!(d, world, seen, eye, sunny; exposure, haze, haze_high, shading)
  # The depths, for what's under the mouse
  glBindFramebuffer(GL_READ_FRAMEBUFFER, d.fb[:lit])
  glBindFramebuffer(GL_DRAW_FRAMEBUFFER, d.one)
  glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_DEPTH_BUFFER_BIT, GL_NEAREST)
  glBindFramebuffer(GL_FRAMEBUFFER, d.one)
  forget!(d)
  glBindVertexArray(0)
  glUseProgram(0)
  d.one
end

"Fill the view `seen` from `eye` with the sky and the sun's disc"
sky_pass!(d::Drawer, world::World, seen, eye, sunny) = begin
  for n in 0:8; glDisableVertexAttribArray(n) end
  glActiveTexture(GL_TEXTURE2); glBindTexture(GL_TEXTURE_2D, d.sky_texture)
  glDisable(GL_DEPTH_TEST)
  glUseProgram(d.sky.id)
  uniform(d.sky, "unseen", inv(seen)); uniform(d.sky, "eye", eye); uniform(d.sky, "sky", 2)
  uniform(d.sky, "sun", world.sun); uniform(d.sky, "sunlight", sunny ? world.sunlight : (0f0, 0f0, 0f0))
  glDrawArrays(GL_TRIANGLES, 0, 3)
end

"""
Draw the `parts` seen from `eye` through `seen`, lit by the sun and the sky.
Nothing under the plane `clip` is drawn. Water mirrors what the mirror pass
drew when `mirrored`, and its ripples are where they are `clock` seconds in.
"""
parts_pass!(d::Drawer, world::World, parts, seen, eye, sunseen, sunny; clip=(0f0, 0f0, 0f0, 1f0), mirrored=false, clock=0f0) = begin
  bind(unit, id) = (glActiveTexture(GL_TEXTURE0 + unit); glBindTexture(GL_TEXTURE_2D, id))
  P = d.parts
  lights!(P, d, world, seen, eye, sunseen, sunny; clip, mirrored, clock)
  for (p, c, q) in parts
    k = p.coat
    base, surface = picture!(d, k.picture), picture!(d, k.surface, colour=false)
    pattern, relief = picture!(d, k.pattern), picture!(d, k.relief, colour=false)
    bind(0, base == 0 ? d.white : base); bind(1, surface == 0 ? d.white : surface)
    bind(4, pattern == 0 ? d.white : pattern); bind(5, relief == 0 ? d.white : relief)
    coat!(P, k; pictured=base != 0, surfaced=surface != 0, patterned=pattern != 0, relieved=relief != 0)
    shop = k.shopfront
    if shop !== nothing
      bind(8, picture!(d, shop.mask, colour=false)); bind(9, picture!(d, shop.rooms)); bind(10, picture!(d, shop.goods))
      uniform(P, "frame", shop.frame); uniform(P, "fascia", shop.fascia); uniform(P, "storey", shop.storey)
    end
    # a cut-out's edge is smooth over the four samples of a pixel
    k.cutout > 0 ? glEnable(GL_SAMPLE_ALPHA_TO_COVERAGE) : glDisable(GL_SAMPLE_ALPHA_TO_COVERAGE)
    inputs!(c, q)
    triangles!(c, q)
  end
  glDisable(GL_SAMPLE_ALPHA_TO_COVERAGE)
end

"What a coat makes the parts' shader do, with whether each of its pictures is there"
coat!(P::Program, k::Coat; pictured=false, surfaced=false, patterned=false, relieved=false) = begin
  uniform(P, "pictured", pictured); uniform(P, "surfaced", surfaced); uniform(P, "patterned", patterned); uniform(P, "relieved", relieved)
  uniform(P, "colour", k.colour); uniform(P, "rough", k.rough); uniform(P, "metal", k.metal); uniform(P, "glow", k.glow)
  uniform(P, "size", k.size); uniform(P, "top", k.top); uniform(P, "patches", k.patches)
  uniform(P, "cutout", pictured ? k.cutout : 0f0); uniform(P, "through", k.through); uniform(P, "water", k.water)
  uniform(P, "shopfront", k.shopfront !== nothing); uniform(P, "sway", k.sway)
end

"""
Start drawing with `P`, a program with the parts' fragment shader: the view,
the sun, the sky and the pictures that every coat shares
"""
lights!(P::Program, d::Drawer, world::World, seen, eye, sunseen, sunny; clip=(0f0, 0f0, 0f0, 1f0), mirrored=false, clock=0f0) = begin
  bind(unit, id) = (glActiveTexture(GL_TEXTURE0 + unit); glBindTexture(GL_TEXTURE_2D, id))
  glEnable(GL_DEPTH_TEST); glDepthFunc(GL_LESS)
  glUseProgram(P.id)
  bind(3, d.sun_depth)
  bind(6, mirrored ? d.tex[:mirror] : d.white)
  for unit in 8:10; bind(unit, d.white) end
  uniform(P, "seen", seen); uniform(P, "sunseen", sunseen); uniform(P, "eye", eye); uniform(P, "clip", clip)
  uniform(P, "sun", world.sun); uniform(P, "sunlight", sunny ? world.sunlight : (0f0, 0f0, 0f0))
  uniform(P, "picture", 0); uniform(P, "surface", 1); uniform(P, "sky", 2); uniform(P, "shade", 3); uniform(P, "pattern", 4); uniform(P, "relief", 5)
  uniform(P, "mirror", 6); uniform(P, "mirrored", mirrored); uniform(P, "shop_mask", 8); uniform(P, "shop_rooms", 9); uniform(P, "shop_goods", 10)
  uniform(P, "view", Float32.(d.size)); uniform(P, "clock", Float32(clock))
  uniform(P, "shaded", sunny); uniform(P, "shade_step", 1f0 / SUN_MAP); uniform(P, "sky_levels", Float32(d.sky_levels)); uniform(P, "sh", d.sh)
end

# --- grass ----------------------------------------------------------------------

"3D.html's random numbers (mulberry32), from `seed`"
mulberry(seed) = begin
  a = Ref(UInt32(seed))
  () -> begin
    a[] += 0x6D2B79F5
    t = (a[] ⊻ (a[] >> 15)) * (a[] | 0x1)
    t = (t + (t ⊻ (t >> 7)) * (t | 0x3d)) ⊻ t
    (t ⊻ (t >> 14)) / 4294967296
  end
end

"A clump of seven blades of grass, each a strip that tapers and bends, as 3D.html has it. A corner's place says how far up its blade it is."
const CLUMP = let r = mulberry(2024), points = Vec[], normals = Vec[], places = NTuple{2,Float32}[], triangles = UInt32[]
  for _ in 1:7
    a, ox, oy, h, w = r() * 2π, (r() - 0.5) * GRASS_CELL, -(r() - 0.5) * GRASS_CELL, 0.05 + r() * 0.07, 0.006 + r() * 0.005
    lean, la = 0.2 + r() * 0.5, r() * 2π
    cx, sz, lx, ly = cos(a), sin(a), cos(la) * lean * h, -sin(la) * lean * h
    base = UInt32(length(points))
    for (u, t, bend) in ((-w, 0, 0), (w, 0, 0), (-0.6w, 0.55, 0.3), (0.6w, 0.55, 0.3), (0, 1, 1))
      push!(points, Vec((ox + u * cx + lx * bend^2, oy - u * sz + ly * bend^2, h * t)))
      push!(normals, Vec((-sz * 0.5 + lx * 0.5, -(cx * 0.5 - ly * 0.5), 0.85)))
      push!(places, (Float32(t), 0f0))
    end
    append!(triangles, base .+ UInt32[1, 2, 4, 1, 4, 3, 3, 4, 5])
  end
  Shape(points; normals, places, triangles)
end

"""
Map where grass grows round the eye and how high the ground is, drawing the
`parts` from above, when the eye has gone 10 m from the middle of the last map
or the parts have changed
"""
ground_map!(d::Drawer, parts, eye) = begin
  key = foldl((h, x) -> hash(objectid(x[1]), h), parts; init=UInt(0))
  middle = d.ground_lo .+ GRASS_WIN / 2
  key != d.ground_of || hypot(eye[1] - middle[1], eye[2] - middle[2]) > 10 || return
  d.ground_of = key
  d.ground_lo = (round(eye[1]) - GRASS_WIN / 2, round(eye[2]) - GRASS_WIN / 2)
  top = eye[3] + 60
  seen = orthographic(d.ground_lo[1], d.ground_lo[1] + GRASS_WIN, d.ground_lo[2], d.ground_lo[2] + GRASS_WIN, -top, 400 - top)
  glBindFramebuffer(GL_FRAMEBUFFER, d.ground_map)
  glViewport(0, 0, GRASS_MAP, GRASS_MAP)
  glClearColor(0, -1f4, 0, 0)
  glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)
  glClearColor(0, 0, 0, 1)
  glEnable(GL_DEPTH_TEST); glDepthFunc(GL_LESS)
  P = d.map
  glUseProgram(P.id)
  uniform(P, "seen", seen); uniform(P, "sunseen", seen); uniform(P, "clip", (0f0, 0f0, 0f0, 1f0))
  for (p, c, q) in parts
    p.coat.cutout > 0 && continue    # the leaves of trees
    uniform(P, "grassy", p.coat.blades)
    inputs!(c, q)
    triangles!(c, q)
  end
  got = zeros(Float32, 4)
  glReadPixels(GRASS_MAP ÷ 2, GRASS_MAP ÷ 2, 1, 1, GL_RGBA, GL_FLOAT, got)
  got[2] > -9000 && (d.ground_z = got[2])
end

"Grass near the eye, where the ground's map says it grows, in the colours of `lawn`'s pattern"
blades_pass!(d::Drawer, world::World, seen, eye, sunseen, sunny, lawn::Coat; clock=0f0) = begin
  bind(unit, id) = (glActiveTexture(GL_TEXTURE0 + unit); glBindTexture(GL_TEXTURE_2D, id))
  P = d.blades
  lights!(P, d, world, seen, eye, sunseen, sunny; clock)
  for unit in (0, 1, 4, 5); bind(unit, d.white) end
  bind(11, d.ground_tex); bind(12, picture!(d, lawn.pattern))
  coat!(P, Coat(colour=(1f0, 1f0, 1f0), rough=0.85f0))
  across = 2 * ceil(Int, GRASS_REACH / GRASS_CELL) + 2
  uniform(P, "ground", 11); uniform(P, "lawn", 12); uniform(P, "middle", (eye[1], eye[2])); uniform(P, "across", across)
  uniform(P, "cell", GRASS_CELL); uniform(P, "reach", GRASS_REACH); uniform(P, "ground_lo", d.ground_lo); uniform(P, "ground_size", GRASS_WIN)
  uniform(P, "lawn_size", lawn.size)
  c = corners!(d, CLUMP)
  inputs!(c, nothing)
  glDrawElementsInstanced(GL_TRIANGLES, c.count, GL_UNSIGNED_INT, C_NULL, across^2)
end

"""
How much the exposure brings the light up or down, before the view's own
brightness moves it: as a camera on automatic sets it for the light on open
ground, from the sun and the sky (3D.html's `exposureFor`)
"""
exposure_for(d::Drawer, world::World, sunny) = begin
  sky = d.sh   # the light from the sky on the ground, as the parts' shader works it out for a surface facing up
  up = 0.886227f0 .* sky[1] .+ 0.495417f0 .* sky[7] .+ 1.023328f0 .* sky[3]
  lum(c) = 0.2126f0c[1] + 0.7152f0c[2] + 0.0722f0c[3]
  H = (sunny ? lum(world.sunlight) * world.sun[3] : 0f0) + max(lum(up), 0f0) + 0.004f0
  clamp(4.4f0 / H^0.85f0, 0.3f0, 14f0)
end

"""
Make the picture from the light that the passes before drew: the shading of
corners, the haze, the bloom and the exposure, and the curve to a screen's
numbers, into the framebuffer `one`
"""
develop!(d::Drawer, world::World, seen, eye, sunny; exposure, haze, haze_high, shading) = begin
  w, h = d.size
  glDisable(GL_DEPTH_TEST); glDepthMask(GL_FALSE)
  for n in 0:8; glDisableVertexAttribArray(n) end
  unseen = inv(seen)
  bind(unit, id) = (glActiveTexture(GL_TEXTURE0 + unit); glBindTexture(GL_TEXTURE_2D, id))
  pass(P, frame, size) = (glBindFramebuffer(GL_FRAMEBUFFER, frame); glViewport(0, 0, size...); glUseProgram(P.id); P)
  draw() = glDrawArrays(GL_TRIANGLES, 0, 3)
  # what the passes that read the depths need to find where a pixel's surface is
  where!(P) = (uniform(P, "depth", 1); uniform(P, "unseen", unseen); uniform(P, "eye", eye))
  bind(1, d.tex[:depth])
  # The shading of corners and gaps: how much of the sky the surfaces 2.2 m round a point hide from it
  if shading
    P = pass(d.shade, d.fb[:shading], (w, h)); where!(P)
    uniform(P, "seen", seen); uniform(P, "px", (1f0 / w, 1f0 / h))
    uniform(P, "radius", 2.2f0); uniform(P, "falloff", 1.2f0); uniform(P, "strength", 2.6f0)
    draw()
    P = pass(d.smooth, d.fb[:smooth], (w, h)); where!(P)
    bind(0, d.tex[:shading]); uniform(P, "shading", 0)
    draw()
  end
  # The bloom: the light much brighter than white, made smaller step by step, then bigger again, each step adding the next
  from, size = d.tex[:lit], (w, h)
  for (k, s) in enumerate(d.glows)
    P = pass(d.shrink, d.fb[Symbol(:glow, k)], s)
    bind(0, from); uniform(P, "from", 0); uniform(P, "px", (1f0 / size[1], 1f0 / size[2])); uniform(P, "first", k == 1)
    draw()
    from, size = d.tex[Symbol(:glow, k)], s
  end
  glEnable(GL_BLEND); glBlendFunc(GL_ONE, GL_ONE)
  for k in length(d.glows)-1:-1:1
    P = pass(d.grow, d.fb[Symbol(:glow, k)], d.glows[k])
    s = d.glows[k+1]
    bind(0, d.tex[Symbol(:glow, k + 1)]); uniform(P, "from", 0); uniform(P, "px", (1f0 / s[1], 1f0 / s[2])); uniform(P, "spread", 0.7f0)
    draw()
  end
  glDisable(GL_BLEND)
  # How bright the view is
  P = pass(d.meter, d.meter_map, METER)
  bind(0, d.tex[:lit]); uniform(P, "lit", 0); uniform(P, "px", (0.25f0 / METER[1], 0.25f0 / METER[2]))
  draw()
  bind(4, d.meter_tex); glGenerateMipmap(GL_TEXTURE_2D)
  # The picture
  P = pass(d.grade, d.one, (w, h)); where!(P)
  bind(0, d.tex[:lit]); bind(2, d.tex[shading ? :smooth : :shading]); bind(3, d.tex[:glow1]); bind(5, d.sky_texture)
  uniform(P, "lit", 0); uniform(P, "shading", 2); uniform(P, "glow", 3); uniform(P, "meter", 4); uniform(P, "sky", 5)
  uniform(P, "meter_top", Float32(floor(Int, log2(maximum(METER))))); uniform(P, "sky_levels", Float32(d.sky_levels)); uniform(P, "shaded", shading)
  uniform(P, "haze", Float32(haze)); uniform(P, "haze_high", Float32(haze_high))
  uniform(P, "sun", world.sun); uniform(P, "sunlight", sunny ? world.sunlight : (0f0, 0f0, 0f0))
  # a camera's key: a mid grey by day, darker after dusk, so night looks like night
  uniform(P, "key", 0.05f0 + 0.15f0 * smoothstep(-0.16f0, 0.06f0, world.sun[3]))
  uniform(P, "target", exposure_for(d, world, sunny)); uniform(P, "bias", Float32(exposure))
  uniform(P, "grain", Float32(mod(d.frame * 61.8, 997)))
  draw()
  glDepthMask(GL_TRUE)
end

smoothstep(a, b, x) = (t = clamp((x - a) / (b - a), 0f0, 1f0); t * t * (3 - 2t))

"""
Let go of the shapes and places that this frame's world didn't have, and the
pictures that no frame has used for a while. A picture is decoded again only
when it comes back after that, as detail that you come near again does.
"""
forget!(d::Drawer; keep=600) = begin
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
    d.frame - used < keep && continue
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
  forget!(d, keep=0)
  d.sky_texture == 0 || glDeleteTextures(1, Ref(d.sky_texture))
  drop_frames!(d)
  glDeleteTextures(1, Ref(d.sun_depth)); glDeleteFramebuffers(1, Ref(d.sun_map)); glDeleteTextures(1, Ref(d.white))
  glDeleteTextures(1, Ref(d.meter_tex)); glDeleteFramebuffers(1, Ref(d.meter_map))
  glDeleteTextures(1, Ref(d.ground_tex)); glDeleteFramebuffers(1, Ref(d.ground_map))
  for p in (d.parts, d.sky, d.sun, d.cut, d.shade, d.smooth, d.shrink, d.grow, d.meter, d.grade, d.blades, d.map); glDeleteProgram(p.id) end
  glDeleteVertexArrays(1, Ref(d.vao))
  nothing
end
