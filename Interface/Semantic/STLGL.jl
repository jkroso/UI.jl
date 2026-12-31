# Draws an STLViewer's Mesh with OpenGL 4.1 on the graphics card, into a
# framebuffer of its own. STLViewer then shows that framebuffer's picture in
# its window with zero CPU readback, at full native resolution and 4x MSAA even
# while orbiting.
#
# Supports every mode STLViewer renders:
#   - plain STL / 3MF meshes (single colour, eye-space key & fill lamps, clear background)
#   - glTF / GLB with Lamps fixed to the model (Three.js PBR GGX + Blinn-Phong OBJ shine,
#     cached 2048x2048 GPU shadow map with 3x3 hardware PCF, ACES Filmic, clear background)
#   - glTF / GLB in a Studio (studio gradient wall, specular studio reflection)
#   - glTF / GLB under a Sky (equirectangular sky pass, octahedral irradiance & mipmapped reflection)
#   - highlighted nodes (`lit`: visible and occluded accent fill + outline)
#   - single-pixel depth readback for orbit pivot & zoom-to-cursor picking

@use ModernGL...
@use "github.com/jkroso/MiniFB.jl/context" => GLContext
@use "./GLTF" => GLTF

const Vec = NTuple{3,Float32}
const UV = NTuple{2,Float32}
const Mat = Matrix{Float32}

const SAMPLES = 4
const SHADOW_SIZE = 2048
const MAX_LAMPS = 16
const GL_TEXTURE_MAX_ANISOTROPY_EXT = GLenum(0x84FE)

const OPENGL = "/System/Library/Frameworks/OpenGL.framework/OpenGL"
glVertexAttrib2f(i, x, y) = if Sys.isapple()
  ccall((:glVertexAttrib2f, OPENGL), Cvoid, (GLuint, GLfloat, GLfloat), i, x, y)
else
  p = GLContext.proc(:glVertexAttrib2f)
  p == C_NULL || ccall(p, Cvoid, (GLuint, GLfloat, GLfloat), i, x, y)
end
glVertexAttrib3f(i, x, y, z) = if Sys.isapple()
  ccall((:glVertexAttrib3f, OPENGL), Cvoid, (GLuint, GLfloat, GLfloat, GLfloat), i, x, y, z)
else
  p = GLContext.proc(:glVertexAttrib3f)
  p == C_NULL || ccall(p, Cvoid, (GLuint, GLfloat, GLfloat, GLfloat), i, x, y, z)
end

dot3(a, b) = a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
cross3(a, b) = (a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1])
unit3(a::Vec) = (l = sqrt(dot3(a, a)); l > 0 ? a ./ l : a)

const TO_MAP = Float32[0.5 0 0 0.5; 0 0.5 0 0.5; 0 0 0.5 0.5; 0 0 0 1]

# --- shaders -------------------------------------------------------------------

const MESH_VS = """
#version 410 core
layout(location = 0) in vec3 at;
layout(location = 1) in vec3 facing;
layout(location = 2) in vec2 place;
layout(location = 3) in vec3 tint;
uniform mat4 mvp;
out vec3 w_at;
out vec3 w_n;
out vec2 w_uv;
out vec3 w_tint;
void main() {
  w_at = at;
  w_n = facing;
  w_uv = place;
  w_tint = tint;
  gl_Position = mvp * vec4(at, 1.0);
}
"""

const MESH_FS = """
#version 410 core
const float PI = 3.14159265;
const float LAMP = 0.7;
const float FILL = 0.2;
const float CEILING = 0.36;
const float FLOOR = 0.2;
const float WALL = 0.55;
const float TOP = 1.0;
const float GROUND = 0.3;
const float GLARE = 3.2;
const float LAMP_SIZE = 0.03;
const float SUNLIGHT = 0.3;

in vec3 w_at;
in vec3 w_n;
in vec2 w_uv;
in vec3 w_tint;

uniform int mode;            // 0 = plain STL, 1 = Lamps, 2 = Studio, 3 = Sky
uniform vec3 eye;
uniform vec3 cam_up;
uniform vec3 key_dir;
uniform vec3 fill_dir;

uniform vec3 mat_colour;
uniform float mat_metal;
uniform float mat_rough;
uniform vec3 mat_glow;
uniform float mat_shading;
uniform float mat_bumpy;
uniform vec3 mat_shine;
uniform float mat_shininess;

uniform bool has_base;
uniform bool has_surface;
uniform bool has_glowing;
uniform bool has_shade;
uniform bool has_bumps;

uniform sampler2D tex_base;
uniform sampler2D tex_surface;
uniform sampler2D tex_glowing;
uniform sampler2D tex_shade;
uniform sampler2D tex_bumps;

uniform int num_lamps;
uniform vec3 lamp_way[$MAX_LAMPS];
uniform vec3 lamp_light[$MAX_LAMPS];
uniform vec3 around_light;
uniform vec3 sky_light;
uniform vec3 ground_light;
uniform vec3 hemi_up;
uniform float exposure;

uniform bool has_shadows;
uniform sampler2DShadow shadow_map;
uniform mat4 shadow_to_uv;
uniform float shadow_cell;
uniform float shadow_bias;
uniform float shadow_step;

uniform sampler2D sky_falls;
uniform sampler2D sky_seen;
uniform float sky_seen_max_lod;
uniform vec3 sun_dir;
uniform vec3 sun_light;

out vec4 result;

vec3 to_srgb(vec3 c) {
  c = clamp(c, 0.0, 1.0);
  return mix(12.92 * c, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), c));
}

vec3 shown(vec3 c) {
  vec3 lo = max(c, vec3(0.0));
  vec3 hi = 1.0 - 0.25 * exp(4.0 * (0.75 - c));
  return to_srgb(mix(lo, hi, step(vec3(0.75), c)));
}

vec3 filmic(vec3 c, float exp_val) {
  vec3 v = c * (exp_val / 0.6);
  vec3 x = vec3(
    0.59719 * v.r + 0.35458 * v.g + 0.04823 * v.b,
    0.07600 * v.r + 0.90834 * v.g + 0.01566 * v.b,
    0.02840 * v.r + 0.13383 * v.g + 0.83777 * v.b
  );
  vec3 y = (x * (x + 0.0245786) - 0.000090537) / (x * (0.983729 * x + 0.4329510) + 0.238081);
  vec3 o = vec3(
     1.60475 * y.r - 0.53108 * y.g - 0.07367 * y.b,
    -0.10208 * y.r + 1.10813 * y.g - 0.00605 * y.b,
    -0.00327 * y.r - 0.07276 * y.g + 1.07602 * y.b
  );
  return to_srgb(o);
}

vec2 oct_uv(vec3 d) {
  float k = 1.0 / max(abs(d.x) + abs(d.y) + abs(d.z), 1e-6);
  vec2 p = d.xy * k;
  if (d.z < 0.0) p = (1.0 - abs(p.yx)) * vec2(p.x < 0.0 ? -1.0 : 1.0, p.y < 0.0 ? -1.0 : 1.0);
  return p * 0.5 + 0.5;
}

float studio(float height, float lamp, float rough) {
  float blur = 0.05 + 0.9 * rough;
  float t = clamp(height / blur, -1.0, 1.0);
  float up = 0.5 + t * (0.75 - 0.25 * t * t);
  float room = GROUND + (WALL + (TOP - WALL) * max(height, 0.0) - GROUND) * up;
  float sz = LAMP_SIZE + 0.5 * rough * rough;
  return room + GLARE * (LAMP_SIZE / sz) * exp((lamp - 1.0) / sz);
}

vec2 reflected(float rough, float facing) {
  float r1 = 1.0 - rough;
  float r2 = 0.0425 - 0.0275 * rough;
  float r3 = 1.04 - 0.572 * rough;
  float r4 = 0.022 * rough - 0.04;
  float a = min(r1 * r1, exp2(-9.28 * facing)) * r1 + r2;
  return vec2(-1.04 * a + r3, 1.04 * a + r4);
}

float sunlit(vec3 at, vec3 n) {
  vec3 p = at + n * (1.5 * shadow_cell);
  vec4 sp4 = shadow_to_uv * vec4(p, 1.0);
  vec3 sp = sp4.xyz / sp4.w;
  if (sp.x <= 0.0 || sp.x >= 1.0 || sp.y <= 0.0 || sp.y >= 1.0 || sp.z <= 0.0 || sp.z >= 1.0) return 1.0;
  float ref_z = sp.z - shadow_bias;
  float total = 0.0;
  for (int j = -1; j <= 1; j++) {
    for (int i = -1; i <= 1; i++) {
      total += texture(shadow_map, vec3(sp.xy + vec2(i, j) * shadow_step, ref_z));
    }
  }
  return total / 9.0;
}

void main() {
  vec3 n = w_n;
  float nlen = dot(n, n);
  if (nlen > 1e-12) {
    n /= sqrt(nlen);
  } else {
    vec3 fn = cross(dFdx(w_at), dFdy(w_at));
    n = dot(fn, fn) > 1e-12 ? normalize(fn) : vec3(0.0, 0.0, 1.0);
  }
  if (!gl_FrontFacing) n = -n;

  if (mode == 0) {
    float s = 0.30 + 0.62 * max(0.0, dot(n, key_dir)) + 0.16 * max(0.0, dot(n, fill_dir));
    result = vec4(clamp(mat_colour * s, 0.0, 1.0), 1.0);
    return;
  }

  vec3 to_eye = eye - w_at;
  float elen = dot(to_eye, to_eye);
  to_eye = elen > 1e-12 ? to_eye / sqrt(elen) : vec3(0.0, 0.0, 1.0);

  vec3 colour = mat_colour * w_tint;
  float metal = mat_metal;
  float rough = mat_rough;
  vec3 glow = mat_glow;
  float shade = 1.0;

  if (has_base) colour *= texture(tex_base, w_uv).rgb;
  if (has_surface) {
    vec4 s = texture(tex_surface, w_uv);
    rough *= s.g;
    metal *= s.b;
  }
  if (has_shade) shade = 1.0 + mat_shading * (texture(tex_shade, w_uv).r - 1.0);
  if (has_glowing) glow *= texture(tex_glowing, w_uv).rgb;

  if (has_bumps) {
    vec3 dp1 = dFdx(w_at), dp2 = dFdy(w_at);
    vec2 duv1 = dFdx(w_uv), duv2 = dFdy(w_uv);
    float det = duv1.x * duv2.y - duv2.x * duv1.y;
    if (abs(det) > 1e-12) {
      vec3 along = (dp1 * duv2.y - dp2 * duv1.y) / det;
      vec3 down_v = (dp2 * duv1.x - dp1 * duv2.x) / det;
      vec3 across = along - n * dot(n, along);
      float alen = dot(across, across);
      if (alen > 1e-12) {
        across /= sqrt(alen);
        vec3 over = cross(n, across);
        if (dot(over, down_v) > 0.0) over = -over;
        vec3 mp = texture(tex_bumps, w_uv).rgb * 2.0 - 1.0;
        mp.xy *= mat_bumpy;
        vec3 bent = across * mp.x + over * mp.y + n * mp.z;
        float blen = dot(bent, bent);
        if (blen > 1e-12) n = bent / sqrt(blen);
      }
    }
  }

  rough = clamp(rough, 0.04, 1.0);
  metal = clamp(metal, 0.0, 1.0);

  if (mode == 1) {
    bool phong = mat_shininess > 0.0;
    if (phong) metal = 0.0;
    vec3 own = colour * (1.0 - metal) / PI;
    vec3 mirror = phong ? mat_shine : (colour * metal + 0.04 * (1.0 - metal));
    float a = max(rough, 0.0525);
    a = a * a;
    float a2 = a * a;
    float nv = max(dot(n, to_eye), 1e-4);
    vec3 sky_h = ground_light + (sky_light - ground_light) * (0.5 + 0.5 * dot(n, hemi_up));
    vec3 total = (around_light + sky_h) * own * shade;
    for (int k = 0; k < num_lamps; k++) {
      vec3 way = lamp_way[k];
      float nl = dot(n, way);
      if (nl <= 0.0) continue;
      if (k == 0 && has_shadows) nl *= sunlit(w_at, n);
      if (nl <= 0.0) continue;
      vec3 hv = way + to_eye;
      float hlen = dot(hv, hv);
      vec3 h = hlen > 1e-12 ? hv / sqrt(hlen) : n;
      float nh = max(dot(n, h), 0.0);
      float vh = max(dot(to_eye, h), 0.0);
      float edge = exp2((-5.55473 * vh - 6.98316) * vh);
      vec3 fresnel = mirror + (1.0 - mirror) * edge;
      if (phong) {
        total += lamp_light[k] * nl * (own + fresnel * (0.25 * (mat_shininess * 0.5 + 1.0) / PI * pow(nh, mat_shininess)));
      } else {
        float hidden = 0.5 / max(nl * sqrt(a2 + (1.0 - a2) * nv * nv) + nv * sqrt(a2 + (1.0 - a2) * nl * nl), 1e-6);
        float spread = a2 / (PI * pow(nh * nh * (a2 - 1.0) + 1.0, 2.0));
        total += lamp_light[k] * nl * (own + fresnel * (hidden * spread));
      }
    }
    result = vec4(filmic(total + glow, exposure), 1.0);
    return;
  }

  float facing = max(dot(n, to_eye), 1e-3);
  vec3 ray = n * (2.0 * facing) - to_eye;
  vec3 fallen, seen_c;
  if (mode == 2) {
    float f = shade * (FLOOR + (CEILING - FLOOR) * (0.5 + 0.5 * dot(cam_up, n))) + LAMP * max(0.0, dot(n, key_dir)) + FILL * max(0.0, dot(n, fill_dir));
    fallen = vec3(f);
    seen_c = vec3(shade * studio(dot(cam_up, ray), dot(key_dir, ray), rough));
  } else {
    fallen = texture(sky_falls, oct_uv(n)).rgb * shade + sun_light * (SUNLIGHT * max(0.0, dot(n, sun_dir)));
    float lod = clamp(8.0 * sqrt(rough), 0.0, sky_seen_max_lod);
    float wide = LAMP_SIZE + 0.5 * rough * rough;
    seen_c = textureLod(sky_seen, oct_uv(ray), lod).rgb * shade +
             sun_light * (SUNLIGHT * GLARE / LAMP * (LAMP_SIZE / wide) * exp((dot(ray, sun_dir) - 1.0) / wide));
  }
  vec2 ref = reflected(rough, facing);
  vec3 mirror = colour * metal + 0.04 * (1.0 - metal);
  result = vec4(shown(colour * (1.0 - metal) * fallen + (mirror * ref.x + ref.y) * seen_c + glow), 1.0);
}
"""

const SHADOW_VS = """
#version 410 core
layout(location = 0) in vec3 at;
uniform mat4 light_mvp;
void main() {
  gl_Position = light_mvp * vec4(at, 1.0);
}
"""

const SHADOW_FS = """
#version 410 core
void main() {}
"""

const QUAD_VS = """
#version 410 core
out vec2 uv;
void main() {
  vec2 p = vec2(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0);
  uv = p * 0.5 + 0.5;
  gl_Position = vec4(p, 1.0, 1.0);
}
"""

const BG_FS = """
#version 410 core
const float PI = 3.14159265;
in vec2 uv;
uniform int bg_mode;        // 1 = studio wall, 2 = equirectangular sky
uniform vec3 cam_right;
uniform vec3 cam_up;
uniform vec3 cam_near;
uniform float slope_x;
uniform float slope_y;
uniform sampler2D sky_picture;
out vec4 result;

vec3 to_srgb(vec3 c) {
  c = clamp(c, 0.0, 1.0);
  return mix(12.92 * c, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), c));
}

vec3 shown(vec3 c) {
  vec3 lo = max(c, vec3(0.0));
  vec3 hi = 1.0 - 0.25 * exp(4.0 * (0.75 - c));
  return to_srgb(mix(lo, hi, step(vec3(0.75), c)));
}

void main() {
  if (bg_mode == 1) {
    float wall = 0.15 + (0.30 - 0.15) * (1.0 - uv.y);
    result = vec4(shown(vec3(wall)), 1.0);
  } else {
    float sx = (uv.x - 0.5) * slope_x;
    float sy = (uv.y - 0.5) * slope_y;
    vec3 d = normalize(cam_right * sx + cam_up * sy - cam_near);
    vec2 su = vec2(0.5 + atan(d.x, d.y) / (2.0 * PI), acos(clamp(d.z, -1.0, 1.0)) / PI);
    result = vec4(shown(texture(sky_picture, su).rgb), 1.0);
  }
}
"""

const LIT_MASK_VS = """
#version 410 core
layout(location = 0) in vec3 at;
uniform mat4 mvp;
void main() {
  gl_Position = mvp * vec4(at, 1.0);
}
"""

const LIT_MASK_FS = """
#version 410 core
out vec4 result;
void main() {
  result = vec4(1.0, 1.0, 0.0, 1.0);
}
"""

const LIT_OVERLAY_FS = """
#version 410 core
uniform sampler2D lit_mask;
uniform vec3 accent;
uniform int edge;
out vec4 result;
void main() {
  ivec2 c = ivec2(gl_FragCoord.xy);
  ivec2 sz = textureSize(lit_mask, 0);
  vec2 m = texelFetch(lit_mask, c, 0).rg;
  if (m.r < 0.5) discard;
  bool out_edge = (c.x >= edge && texelFetch(lit_mask, c - ivec2(edge, 0), 0).r < 0.5) ||
                  (c.x < sz.x - edge && texelFetch(lit_mask, c + ivec2(edge, 0), 0).r < 0.5) ||
                  (c.y >= edge && texelFetch(lit_mask, c - ivec2(0, edge), 0).r < 0.5) ||
                  (c.y < sz.y - edge && texelFetch(lit_mask, c + ivec2(0, edge), 0).r < 0.5);
  bool seen = m.g >= 0.5;
  float a = seen ? (out_edge ? 0.90 : 0.30) : (out_edge ? 0.50 : 0.14);
  result = vec4(accent * a, a);
}
"""

# --- program helpers -----------------------------------------------------------

compile_shader(kind, source) = begin
  s = glCreateShader(kind)
  source = GLContext.glsl(source)
  GC.@preserve source begin
    p = Ptr{GLchar}[pointer(source)]
    glShaderSource(s, 1, p, C_NULL)
  end
  glCompileShader(s)
  ok = Ref{GLint}(0)
  glGetShaderiv(s, GL_COMPILE_STATUS, ok)
  ok[] == GL_TRUE || error("STLGL shader failed to compile:\n", info_log(s, glGetShaderInfoLog))
  s
end

info_log(id, getter) = begin
  buf = zeros(UInt8, 4096)
  len = Ref{GLsizei}(0)
  getter(id, length(buf), len, buf)
  String(buf[1:len[]])
end

mutable struct Program
  id::GLuint
  places::Dict{String,GLint}
end

program(vs, fs) = begin
  p = glCreateProgram()
  a, b = compile_shader(GL_VERTEX_SHADER, vs), compile_shader(GL_FRAGMENT_SHADER, fs)
  glAttachShader(p, a); glAttachShader(p, b)
  glLinkProgram(p)
  glDeleteShader(a); glDeleteShader(b)
  ok = Ref{GLint}(0)
  glGetProgramiv(p, GL_LINK_STATUS, ok)
  ok[] == GL_TRUE || error("STLGL program failed to link:\n", info_log(p, glGetProgramInfoLog))
  Program(p, Dict{String,GLint}())
end

place(p::Program, name) = get!(() -> glGetUniformLocation(p.id, name), p.places, name)
uniform(p::Program, name, x::Real) = glUniform1f(place(p, name), Float32(x))
uniform(p::Program, name, x::Bool) = glUniform1i(place(p, name), x ? Int32(1) : Int32(0))
uniform(p::Program, name, x::Integer) = glUniform1i(place(p, name), Int32(x))
uniform(p::Program, name, x::NTuple{3}) = glUniform3f(place(p, name), Float32.(x)...)
uniform(p::Program, name, x::Mat) = glUniformMatrix4fv(place(p, name), 1, GL_FALSE, x)

made(f) = (id = Ref{GLuint}(0); f(1, id); id[])

# --- GPU mesh & texture caches -------------------------------------------------

struct Batch
  material::Int      # 1-based index into look.materials, or 0 for plain STL
  first::Int32       # first vertex index (0-based)
  count::Int32       # number of vertices (3 * triangles)
end

mutable struct UploadedMesh
  pos::GLuint
  norm::GLuint
  uv::GLuint
  tint::GLuint
  batches::Vector{Batch}
  total_verts::Int32
  used::Int
end

mutable struct UploadedSky
  picture::GLuint
  falls::GLuint
  seen::GLuint
  max_lod::Float32
  used::Int
end

mutable struct LitBuffer
  key::Any
  vbo::GLuint
  count::Int32
end

mutable struct Drawer
  mesh_prog::Program
  shadow_prog::Program
  bg_prog::Program
  lit_mask_prog::Program
  lit_overlay_prog::Program
  vao::GLuint
  white::GLuint
  # Size-dependent framebuffers
  size::Tuple{Int,Int}
  msfbo::GLuint
  mscolor::GLuint
  msdepth::GLuint
  one::GLuint
  one_color::GLuint
  one_depth::GLuint
  lit_fb::GLuint
  lit_tex::GLuint
  # Shadow map (cached per mesh + lamp direction)
  shadow_fb::GLuint
  shadow_tex::GLuint
  shadow_key::Any
  shadow_to_uv::Mat
  shadow_cell::Float32
  shadow_bias::Float32
  # Uploaded caches
  meshes::IdDict{Any,UploadedMesh}
  textures::IdDict{Any,Tuple{GLuint,GLuint,Int}}       # Texture => (srgb_id, linear_id, used_frame)
  skies::IdDict{Any,UploadedSky}
  lit_buf::LitBuffer
  # Last rendered frame state
  frame::Int
  of::Any
  near_clip::Float32
  far_clip::Float32
end

blank_tex(w, h, internal, fmt, kind; filter=GL_LINEAR) = begin
  id = made(glGenTextures)
  glActiveTexture(GL_TEXTURE8)
  glBindTexture(GL_TEXTURE_2D, id)
  glTexImage2D(GL_TEXTURE_2D, 0, internal, w, h, 0, fmt, kind, C_NULL)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, filter)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, filter == GL_NEAREST ? GL_NEAREST : GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE)
  id
end

Drawer() = begin
  d = Drawer(
    program(MESH_VS, MESH_FS),
    program(SHADOW_VS, SHADOW_FS),
    program(QUAD_VS, BG_FS),
    program(LIT_MASK_VS, LIT_MASK_FS),
    program(QUAD_VS, LIT_OVERLAY_FS),
    made(glGenVertexArrays),
    0,
    (0, 0), 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, nothing, Matrix{Float32}(TO_MAP), 0f0, 0f0,
    IdDict{Any,UploadedMesh}(),
    IdDict{Any,Tuple{GLuint,GLuint,Int}}(),
    IdDict{Any,UploadedSky}(),
    LitBuffer(nothing, 0, Int32(0)),
    0, nothing, 1f-3, 4f0,
  )
  # 1x1 white fallback texture
  d.white = made(glGenTextures)
  glActiveTexture(GL_TEXTURE8)
  glBindTexture(GL_TEXTURE_2D, d.white)
  px = UInt8[0xff, 0xff, 0xff, 0xff]
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, px)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST)

  # 2048x2048 hardware PCF shadow map
  d.shadow_tex = blank_tex(SHADOW_SIZE, SHADOW_SIZE, GL_DEPTH_COMPONENT32F, GL_DEPTH_COMPONENT, GL_FLOAT; filter=GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_COMPARE_MODE, GL_COMPARE_REF_TO_TEXTURE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_COMPARE_FUNC, GL_LEQUAL)
  d.shadow_fb = made(glGenFramebuffers)
  glBindFramebuffer(GL_FRAMEBUFFER, d.shadow_fb)
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_TEXTURE_2D, d.shadow_tex, 0)
  glDrawBuffer(GL_NONE); glReadBuffer(GL_NONE)
  glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE || error("STLGL couldn't make shadow framebuffer")
  glBindFramebuffer(GL_FRAMEBUFFER, 0)
  d
end

drop_frames!(d::Drawer) = begin
  for id in (d.msfbo, d.one, d.lit_fb); id == 0 || glDeleteFramebuffers(1, Ref(id)) end
  for id in (d.mscolor, d.msdepth, d.one_color, d.one_depth); id == 0 || glDeleteRenderbuffers(1, Ref(id)) end
  d.lit_tex == 0 || glDeleteTextures(1, Ref(d.lit_tex))
  d.msfbo = d.mscolor = d.msdepth = d.one = d.one_color = d.one_depth = d.lit_fb = d.lit_tex = 0
  d.size = (0, 0)
  d.of = nothing
end

size!(d::Drawer, w::Int, h::Int) = begin
  d.size == (w, h) && return
  drop_frames!(d)
  rb(samples, fmt) = begin
    id = made(glGenRenderbuffers)
    glBindRenderbuffer(GL_RENDERBUFFER, id)
    if samples > 0
      glRenderbufferStorageMultisample(GL_RENDERBUFFER, samples, fmt, w, h)
    else
      glRenderbufferStorage(GL_RENDERBUFFER, fmt, w, h)
    end
    id
  end
  d.mscolor = rb(SAMPLES, GL_RGBA8)
  d.msdepth = rb(SAMPLES, GL_DEPTH_COMPONENT32F)
  d.msfbo = made(glGenFramebuffers)
  glBindFramebuffer(GL_FRAMEBUFFER, d.msfbo)
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, d.mscolor)
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, d.msdepth)
  glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE || error("STLGL couldn't make MSAA framebuffer")

  d.one_color = rb(0, GL_RGBA8)
  d.one_depth = rb(0, GL_DEPTH_COMPONENT32F)
  d.one = made(glGenFramebuffers)
  glBindFramebuffer(GL_FRAMEBUFFER, d.one)
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, d.one_color)
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, d.one_depth)
  glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE || error("STLGL couldn't make output framebuffer")

  d.lit_tex = blank_tex(w, h, GL_RG8, GL_RG, GL_UNSIGNED_BYTE; filter=GL_NEAREST)
  d.lit_fb = made(glGenFramebuffers)
  glBindFramebuffer(GL_FRAMEBUFFER, d.lit_fb)
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, d.lit_tex, 0)
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, d.one_depth)
  glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE || error("STLGL couldn't make lit framebuffer")

  d.size = (w, h)
end

# --- geometry & texture upload -------------------------------------------------

vbo(data) = begin
  isempty(data) && return GLuint(0)
  id = made(glGenBuffers)
  glBindBuffer(GL_ARRAY_BUFFER, id)
  glBufferData(GL_ARRAY_BUFFER, sizeof(data), data, GL_STATIC_DRAW)
  id
end

@inline align_normal(vn::Vec, fn::Vec) = vn == (0f0, 0f0, 0f0) ? fn : dot3(vn, fn) < 0 ? .-vn : vn

upload_mesh!(d::Drawer, mesh) = begin
  u = get(d.meshes, mesh, nothing)
  if u !== nothing
    u.used = d.frame
    return u
  end
  corners, fnormals, look = mesh.corners, mesh.normals, mesh.look
  ntri = length(fnormals)
  nverts = 3 * ntri
  if look === nothing
    norm = Vector{Vec}(undef, nverts)
    @inbounds for t in 1:ntri
      fn = fnormals[t]
      norm[3t-2] = fn; norm[3t-1] = fn; norm[3t] = fn
    end
    u = UploadedMesh(vbo(corners), vbo(norm), GLuint(0), GLuint(0), [Batch(0, Int32(0), Int32(nverts))], Int32(nverts), d.frame)
    d.meshes[mesh] = u
    return u
  end

  # Group triangles by material so each material draws in a single draw call
  nmat = length(look.materials)
  counts = zeros(Int, nmat)
  @inbounds for t in 1:ntri
    counts[look.made_of[t]] += 1
  end
  offsets = Vector{Int}(undef, nmat)
  batches = Batch[]
  acc = 0
  for m in 1:nmat
    offsets[m] = acc
    c = counts[m]
    if c > 0
      push!(batches, Batch(m, Int32(3 * acc), Int32(3 * c)))
      acc += c
    end
  end

  curved = !isempty(look.normals)
  placed = !isempty(look.places)
  tinted = !isempty(look.tints)

  pos = Vector{Vec}(undef, nverts)
  norm = Vector{Vec}(undef, nverts)
  uvs = placed ? Vector{UV}(undef, nverts) : UV[]
  tints = tinted ? Vector{Vec}(undef, nverts) : Vec[]
  cursor = copy(offsets)

  @inbounds for t in 1:ntri
    m = look.made_of[t]
    dst = 3 * cursor[m]
    cursor[m] += 1
    fn = fnormals[t]
    src = 3 * (t - 1)
    for k in 1:3
      pos[dst + k] = corners[src + k]
      norm[dst + k] = curved ? align_normal(look.normals[src + k], fn) : fn
      placed && (uvs[dst + k] = look.places[src + k])
      tinted && (tints[dst + k] = look.tints[src + k])
    end
  end

  u = UploadedMesh(vbo(pos), vbo(norm), vbo(uvs), vbo(tints), batches, Int32(nverts), d.frame)
  d.meshes[mesh] = u
  u
end

gl_wrap(how::Int) = how == 1 ? GL_CLAMP_TO_EDGE : how == 2 ? GL_MIRRORED_REPEAT : GL_REPEAT

upload_texture!(d::Drawer, tex, srgb::Bool) = begin
  isempty(tex.levels) && return GLuint(0)
  srgb_id, lin_id, _ = get(d.textures, tex, (GLuint(0), GLuint(0), 0))
  id = srgb ? srgb_id : lin_id
  if id == 0
    lvl = first(tex.levels)
    id = made(glGenTextures)
    glActiveTexture(GL_TEXTURE8)
    glBindTexture(GL_TEXTURE_2D, id)
    glPixelStorei(GL_UNPACK_ALIGNMENT, 4)
    internal = srgb ? GL_SRGB8_ALPHA8 : GL_RGBA8
    glTexImage2D(GL_TEXTURE_2D, 0, internal, lvl.w, lvl.h, 0, GL_RGBA, GL_UNSIGNED_BYTE, lvl.pixels)
    glGenerateMipmap(GL_TEXTURE_2D)
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR)
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR)
    glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_MAX_ANISOTROPY_EXT, 8f0)
    srgb ? (srgb_id = id) : (lin_id = id)
  end
  d.textures[tex] = (srgb_id, lin_id, d.frame)
  id
end

bind_paint!(d::Drawer, unit::Int, textures, paint::GLTF.Paint, srgb::Bool) = begin
  glActiveTexture(GL_TEXTURE0 + unit)
  if paint.image == 0 || paint.image > length(textures)
    glBindTexture(GL_TEXTURE_2D, d.white)
    return false
  end
  id = upload_texture!(d, textures[paint.image], srgb)
  if id == 0
    glBindTexture(GL_TEXTURE_2D, d.white)
    return false
  end
  glActiveTexture(GL_TEXTURE0 + unit)
  glBindTexture(GL_TEXTURE_2D, id)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, gl_wrap(paint.across))
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, gl_wrap(paint.down))
  true
end

upload_sky!(d::Drawer, sky) = begin
  pic = upload_texture!(d, sky.picture, true)
  u = get(d.skies, sky, nothing)
  if u !== nothing
    u.picture = pic
    u.used = d.frame
    return u
  end
  glActiveTexture(GL_TEXTURE8)
  glBindTexture(GL_TEXTURE_2D, pic)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_REPEAT)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE)

  # Octahedral diffuse irradiance map (16x16 RGB32F)
  falls = made(glGenTextures)
  glBindTexture(GL_TEXTURE_2D, falls)
  glPixelStorei(GL_UNPACK_ALIGNMENT, 4)
  fw, fh = size(sky.falls)
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB32F, fw, fh, 0, GL_RGB, GL_FLOAT, sky.falls)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE)

  # Octahedral prefiltered specular mipmap pyramid (256..1 RGB32F)
  seen = made(glGenTextures)
  glBindTexture(GL_TEXTURE_2D, seen)
  glPixelStorei(GL_UNPACK_ALIGNMENT, 4)
  for (lvl, m) in enumerate(sky.seen)
    sw, sh = size(m)
    glTexImage2D(GL_TEXTURE_2D, lvl - 1, GL_RGB32F, sw, sh, 0, GL_RGB, GL_FLOAT, m)
  end
  max_lvl = length(sky.seen) - 1
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, 0)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, max_lvl)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE)

  u = UploadedSky(pic, falls, seen, Float32(max_lvl), d.frame)
  d.skies[sky] = u
  u
end

# --- camera & shadow matrices --------------------------------------------------

view_matrix((right, up, near, eye)::NTuple{4,Vec}) =
  Float32[right[1]  right[2]  right[3]  -dot3(right, eye)
          up[1]     up[2]     up[3]     -dot3(up, eye)
          near[1]   near[2]   near[3]   -dot3(near, eye)
          0         0         0         1]

projection_matrix(w::Int, h::Int, focal::Float32, near_clip::Float32, far_clip::Float32) = begin
  sx = 2f0 * focal / w
  sy = 2f0 * focal / h
  Float32[sx  0   0                                                  0
          0   sy  0                                                  0
          0   0   -(far_clip + near_clip) / (far_clip - near_clip)  -2f0 * far_clip * near_clip / (far_clip - near_clip)
          0   0   -1                                                 0]
end

clip_planes((_, _, near, eye)::NTuple{4,Vec}) = begin
  d_origin = dot3(near, eye)
  near_clip = max(1f-3, (d_origin - 1.02f0) * 0.5f0)
  far_clip = max(d_origin + 1.5f0, 4f0)
  (near_clip, far_clip)
end

ensure_shadows!(d::Drawer, mesh, um::UploadedMesh, toward::Vec) = begin
  isempty(mesh.corners) && return
  key = (mesh, toward)
  d.shadow_key == key && return
  helper = abs(toward[3]) < 0.9f0 ? (0f0, 0f0, 1f0) : (1f0, 0f0, 0f0)
  across = unit3(cross3(helper, toward))
  down = cross3(toward, across)
  x0 = y0 = z0 = Inf32
  x1 = y1 = z1 = -Inf32
  @inbounds for p in mesh.corners
    x, y, z = dot3(across, p), dot3(down, p), dot3(toward, p)
    x < x0 && (x0 = x); x > x1 && (x1 = x)
    y < y0 && (y0 = y); y > y1 && (y1 = y)
    z < z0 && (z0 = z); z > z1 && (z1 = z)
  end
  span = max(x1 - x0, y1 - y0, 1f-6)
  cell = span / (SHADOW_SIZE - 2)
  half = span / 2 + cell
  mx, my = (x0 + x1) / 2, (y0 + y1) / 2
  z_near = z1 + 4cell
  z_far = z0 - 4cell
  z_range = max(z_near - z_far, 1f-5)
  # Orthographic light matrix mapping model space -> NDC [-1, 1]^3
  # ndc_x = (dot(across, p) - mx) / half
  # ndc_y = (dot(down, p) - my) / half
  # ndc_z = 2 * (z_near - dot(toward, p)) / z_range - 1  (near lamp = -1 -> depth 0, far = +1 -> depth 1)
  sxy = 1f0 / half
  sz = -2f0 / z_range
  light_mvp = Float32[
    across[1] * sxy   across[2] * sxy   across[3] * sxy   -mx * sxy
    down[1] * sxy     down[2] * sxy     down[3] * sxy     -my * sxy
    toward[1] * sz    toward[2] * sz    toward[3] * sz     (z_near + z_far) / z_range
    0                 0                 0                  1
  ]

  glBindFramebuffer(GL_FRAMEBUFFER, d.shadow_fb)
  glViewport(0, 0, SHADOW_SIZE, SHADOW_SIZE)
  glEnable(GL_DEPTH_TEST); glDepthFunc(GL_LESS); glDepthMask(GL_TRUE)
  glDisable(GL_BLEND); glDisable(GL_CULL_FACE)
  glClearDepth(1.0)
  glClear(GL_DEPTH_BUFFER_BIT)
  glUseProgram(d.shadow_prog.id)
  uniform(d.shadow_prog, "light_mvp", light_mvp)
  glBindBuffer(GL_ARRAY_BUFFER, um.pos)
  glEnableVertexAttribArray(0)
  glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, C_NULL)
  for n in 1:3; glDisableVertexAttribArray(n) end
  glDrawArrays(GL_TRIANGLES, 0, um.total_verts)

  d.shadow_key = key
  d.shadow_to_uv = TO_MAP * light_mvp
  d.shadow_cell = cell
  d.shadow_bias = 2f0 * cell / z_range
end

# --- lit node highlight --------------------------------------------------------

upload_lit!(d::Drawer, mesh, lit_nodes::Vector{Int}) = begin
  key = (mesh, lit_nodes)
  d.lit_buf.key == key && return d.lit_buf
  d.lit_buf.vbo == 0 || glDeleteBuffers(1, Ref(d.lit_buf.vbo))
  from = mesh.look.from
  want = falses(length(mesh.look.nodes))
  for idx in lit_nodes; want[idx] = true end
  pts = Vec[]
  @inbounds for t in eachindex(from)
    want[from[t]] || continue
    push!(pts, mesh.corners[3t-2], mesh.corners[3t-1], mesh.corners[3t])
  end
  d.lit_buf = LitBuffer(key, vbo(pts), Int32(length(pts)))
end

draw_lit!(d::Drawer, mesh, lit_nodes::Vector{Int}, mvp::Mat, accent::NTuple{3,Float32}, edge::Int) = begin
  lb = upload_lit!(d, mesh, lit_nodes)
  lb.count == 0 && return
  w, h = d.size
  # Render lit mask using resolved scene depth in d.one_depth
  glBindFramebuffer(GL_FRAMEBUFFER, d.lit_fb)
  glViewport(0, 0, w, h)
  glDisable(GL_BLEND); glDisable(GL_CULL_FACE)
  glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE)
  glClearColor(0f0, 0f0, 0f0, 0f0)
  glClear(GL_COLOR_BUFFER_BIT)
  glUseProgram(d.lit_mask_prog.id)
  uniform(d.lit_mask_prog, "mvp", mvp)
  glBindBuffer(GL_ARRAY_BUFFER, lb.vbo)
  glEnableVertexAttribArray(0)
  glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, C_NULL)
  for n in 1:3; glDisableVertexAttribArray(n) end
  glDepthMask(GL_FALSE)
  # Pass 1: visible lit fragments (R = 1, G = 1)
  glEnable(GL_DEPTH_TEST); glDepthFunc(GL_LEQUAL)
  glEnable(GL_POLYGON_OFFSET_FILL); glPolygonOffset(-1f0, -2f0)
  glDrawArrays(GL_TRIANGLES, 0, lb.count)
  glDisable(GL_POLYGON_OFFSET_FILL)
  # Pass 2: occluded lit fragments (R = 1 only, keeping G)
  glDisable(GL_DEPTH_TEST)
  glColorMask(GL_TRUE, GL_FALSE, GL_FALSE, GL_FALSE)
  glDrawArrays(GL_TRIANGLES, 0, lb.count)
  glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE)

  # Pass 3: composite premultiplied accent fill + edge onto d.one
  glBindFramebuffer(GL_FRAMEBUFFER, d.one)
  glViewport(0, 0, w, h)
  glEnable(GL_BLEND)
  glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA)
  glUseProgram(d.lit_overlay_prog.id)
  glActiveTexture(GL_TEXTURE0)
  glBindTexture(GL_TEXTURE_2D, d.lit_tex)
  uniform(d.lit_overlay_prog, "lit_mask", 0)
  uniform(d.lit_overlay_prog, "accent", accent)
  uniform(d.lit_overlay_prog, "edge", edge)
  for n in 0:3; glDisableVertexAttribArray(n) end
  glDrawArrays(GL_TRIANGLES, 0, 3)
  glDisable(GL_BLEND)
  glDepthMask(GL_TRUE)
end

# --- main render entry point ---------------------------------------------------

"""
Draw `mesh` into `d.one` (`w` × `h` pixels) seen from `sight = (right, up, near, eye)`
with focal length `focal` (in pixels). `key_light` and `fill_light` are eye-space light
directions. If `of` matches `d.of`, skips re-rendering and reuses `d.one` as-is.
"""
render!(d::Drawer, w::Int, h::Int, mesh, sight::NTuple{4,Vec}, focal::Float32, colour::Vec,
        lamps, key_light::Vec, fill_light::Vec, sky_view_deg::Float64,
        lit_nodes::Union{Nothing,Vector{Int}}, accent::NTuple{3,Float32}, edge::Int, of) = begin
  size!(d, w, h)
  if d.of == of
    return d.one
  end
  d.frame += 1

  # Reset GL state that Skia may have altered in the shared window context
  glBindVertexArray(d.vao)
  glDisable(GL_SCISSOR_TEST); glDisable(GL_STENCIL_TEST); glDisable(GL_BLEND); glDisable(GL_CULL_FACE)
  glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE); glDepthMask(GL_TRUE); glClearDepth(1.0)
  for unit in 0:8; glBindSampler(unit, 0) end
  glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0); glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
  glPixelStorei(GL_UNPACK_ROW_LENGTH, 0); glPixelStorei(GL_PACK_ROW_LENGTH, 0)

  um = upload_mesh!(d, mesh)
  look = mesh.look
  has_sky = look !== nothing && look.sky !== nothing
  mode = look === nothing ? 0 : has_sky ? 3 : lamps !== nothing ? 1 : 2

  has_shadows = false
  if mode == 1 && !isempty(lamps.lamps)
    ensure_shadows!(d, mesh, um, first(lamps.lamps)[1])
    has_shadows = true
  end

  usky = has_sky ? upload_sky!(d, look.sky) : nothing

  right, up, near, eye = sight
  near_clip, far_clip = clip_planes(sight)
  d.near_clip, d.far_clip = near_clip, far_clip
  mvp = projection_matrix(w, h, focal, near_clip, far_clip) * view_matrix(sight)

  # Render main pass into 4x MSAA framebuffer
  glBindFramebuffer(GL_FRAMEBUFFER, d.msfbo)
  glViewport(0, 0, w, h)
  glEnable(GL_MULTISAMPLE)
  glClearColor(0f0, 0f0, 0f0, 0f0)
  glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)

  # Background pass for Studio (mode 2) and Sky (mode 3)
  if mode == 2 || mode == 3
    glDisable(GL_DEPTH_TEST); glDepthMask(GL_FALSE)
    glUseProgram(d.bg_prog.id)
    uniform(d.bg_prog, "bg_mode", mode == 2 ? 1 : 2)
    glActiveTexture(GL_TEXTURE0)
    glBindTexture(GL_TEXTURE_2D, mode == 3 ? usky.picture : d.white)
    uniform(d.bg_prog, "sky_picture", 0)
    if mode == 3
      sy = Float32(2 * tand(sky_view_deg / 2))
      sx = sy * Float32(w) / Float32(h)
      uniform(d.bg_prog, "cam_right", right)
      uniform(d.bg_prog, "cam_up", up)
      uniform(d.bg_prog, "cam_near", near)
      uniform(d.bg_prog, "slope_x", sx)
      uniform(d.bg_prog, "slope_y", sy)
    end
    for n in 0:3; glDisableVertexAttribArray(n) end
    glDrawArrays(GL_TRIANGLES, 0, 3)
    glDepthMask(GL_TRUE)
  end

  # Geometry pass
  glEnable(GL_DEPTH_TEST); glDepthFunc(GL_LESS)
  P = d.mesh_prog
  glUseProgram(P.id)
  uniform(P, "mvp", mvp)
  uniform(P, "mode", mode)
  uniform(P, "eye", eye)
  uniform(P, "cam_up", up)
  towards(l) = right .* l[1] .+ up .* l[2] .+ near .* l[3]
  uniform(P, "key_dir", towards(key_light))
  uniform(P, "fill_dir", towards(fill_light))

  # Bind sampler units
  uniform(P, "tex_base", 0)
  uniform(P, "tex_surface", 1)
  uniform(P, "tex_glowing", 2)
  uniform(P, "tex_shade", 3)
  uniform(P, "tex_bumps", 4)
  uniform(P, "shadow_map", 5)
  uniform(P, "sky_falls", 6)
  uniform(P, "sky_seen", 7)

  glActiveTexture(GL_TEXTURE5); glBindTexture(GL_TEXTURE_2D, d.shadow_tex)
  glActiveTexture(GL_TEXTURE6); glBindTexture(GL_TEXTURE_2D, usky === nothing ? d.white : usky.falls)
  glActiveTexture(GL_TEXTURE7); glBindTexture(GL_TEXTURE_2D, usky === nothing ? d.white : usky.seen)
  for unit in 0:4
    glActiveTexture(GL_TEXTURE0 + unit)
    glBindTexture(GL_TEXTURE_2D, d.white)
  end

  if mode == 1
    nl = min(length(lamps.lamps), MAX_LAMPS)
    uniform(P, "num_lamps", nl)
    ways = Float32[lamps.lamps[k][1][j] for j in 1:3, k in 1:nl]
    lights = Float32[lamps.lamps[k][2][j] for j in 1:3, k in 1:nl]
    glUniform3fv(place(P, "lamp_way[0]"), nl, ways)
    glUniform3fv(place(P, "lamp_light[0]"), nl, lights)
    uniform(P, "around_light", lamps.around)
    uniform(P, "sky_light", lamps.sky)
    uniform(P, "ground_light", lamps.ground)
    uniform(P, "hemi_up", lamps.up)
    uniform(P, "exposure", lamps.exposure)
    uniform(P, "has_shadows", has_shadows)
    if has_shadows
      uniform(P, "shadow_to_uv", d.shadow_to_uv)
      uniform(P, "shadow_cell", d.shadow_cell)
      uniform(P, "shadow_bias", d.shadow_bias)
      uniform(P, "shadow_step", 1f0 / SHADOW_SIZE)
    end
  elseif mode == 3
    uniform(P, "sky_seen_max_lod", usky.max_lod)
    uniform(P, "sun_dir", look.sky.sun)
    uniform(P, "sun_light", look.sky.sunlight)
  end

  # Bind vertex attributes
  glBindBuffer(GL_ARRAY_BUFFER, um.pos)
  glEnableVertexAttribArray(0); glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, C_NULL)
  glBindBuffer(GL_ARRAY_BUFFER, um.norm)
  glEnableVertexAttribArray(1); glVertexAttribPointer(1, 3, GL_FLOAT, GL_FALSE, 0, C_NULL)
  if um.uv != 0
    glBindBuffer(GL_ARRAY_BUFFER, um.uv)
    glEnableVertexAttribArray(2); glVertexAttribPointer(2, 2, GL_FLOAT, GL_FALSE, 0, C_NULL)
  else
    glDisableVertexAttribArray(2); glVertexAttrib2f(2, 0f0, 0f0)
  end
  if um.tint != 0
    glBindBuffer(GL_ARRAY_BUFFER, um.tint)
    glEnableVertexAttribArray(3); glVertexAttribPointer(3, 3, GL_FLOAT, GL_FALSE, 0, C_NULL)
  else
    glDisableVertexAttribArray(3); glVertexAttrib3f(3, 1f0, 1f0, 1f0)
  end

  if mode == 0
    uniform(P, "mat_colour", colour)
    uniform(P, "has_base", false); uniform(P, "has_surface", false)
    uniform(P, "has_glowing", false); uniform(P, "has_shade", false); uniform(P, "has_bumps", false)
    glDrawArrays(GL_TRIANGLES, 0, um.total_verts)
  else
    textures = look.textures
    for b in um.batches
      m = look.materials[b.material]
      uniform(P, "mat_colour", m.colour)
      uniform(P, "mat_metal", m.metal)
      uniform(P, "mat_rough", m.rough)
      uniform(P, "mat_glow", m.glow)
      uniform(P, "mat_shading", m.shading)
      uniform(P, "mat_bumpy", m.bumpy)
      uniform(P, "mat_shine", m.shine)
      uniform(P, "mat_shininess", m.shininess)
      uniform(P, "has_base", bind_paint!(d, 0, textures, m.base, true))
      uniform(P, "has_surface", bind_paint!(d, 1, textures, m.surface, false))
      uniform(P, "has_glowing", bind_paint!(d, 2, textures, m.glowing, true))
      uniform(P, "has_shade", bind_paint!(d, 3, textures, m.shade, false))
      uniform(P, "has_bumps", bind_paint!(d, 4, textures, m.bumps, false))
      glDrawArrays(GL_TRIANGLES, b.first, b.count)
    end
  end

  # Resolve 4x MSAA color + single-sample depth into d.one
  glDisable(GL_MULTISAMPLE)
  glBindFramebuffer(GL_READ_FRAMEBUFFER, d.msfbo)
  glBindFramebuffer(GL_DRAW_FRAMEBUFFER, d.one)
  glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST)
  glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_DEPTH_BUFFER_BIT, GL_NEAREST)

  # Optional highlighted nodes overlay
  if lit_nodes !== nothing && !isempty(lit_nodes) && look !== nothing && !isempty(look.from)
    draw_lit!(d, mesh, lit_nodes, mvp, accent, edge)
  end

  forget!(d)
  glBindFramebuffer(GL_FRAMEBUFFER, 0)
  glBindVertexArray(0)
  glUseProgram(0)
  d.of = of
  d.one
end

# --- readback, depth picking, and cleanup --------------------------------------

"Read the last rendered picture from `d.one` as 0xAARRGGBB pixels, a row at a time from the top"
readback(d::Drawer) = begin
  w, h = d.size
  raw = Vector{UInt32}(undef, w * h)
  glBindFramebuffer(GL_READ_FRAMEBUFFER, d.one)
  glPixelStorei(GL_PACK_ALIGNMENT, 4)
  glReadPixels(0, 0, w, h, GL_BGRA, GL_UNSIGNED_BYTE, raw)
  out = similar(raw)
  for y in 0:h-1
    copyto!(out, y * w + 1, raw, (h - 1 - y) * w + 1, w)
  end
  out
end

"""
Linear eye-space distance (in front of the eye) of the surface at pixel `(x, y)`
from the top-left of `d.one`, or `nothing` if nothing is drawn there.
"""
depth_at(d::Drawer, x::Integer, y::Integer) = begin
  w, h = d.size
  (0 <= x < w && 0 <= y < h) || return nothing
  prev = Ref{GLint}(0)
  glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, prev)
  z = Ref{Float32}(1f0)
  glBindFramebuffer(GL_READ_FRAMEBUFFER, d.one)
  glReadPixels(x, h - 1 - y, 1, 1, GL_DEPTH_COMPONENT, GL_FLOAT, z)
  glBindFramebuffer(GL_READ_FRAMEBUFFER, prev[])
  zb = z[]
  zb >= 1f0 && return nothing
  z_ndc = 2.0 * Float64(zb) - 1.0
  n, f = Float64(d.near_clip), Float64(d.far_clip)
  (2.0 * n * f) / (f + n - z_ndc * (f - n))
end

"Drop GPU resources that haven't been used for `keep` frames"
forget!(d::Drawer; keep=120) = begin
  for (m, u) in collect(d.meshes)
    d.frame - u.used < keep && continue
    for b in (u.pos, u.norm, u.uv, u.tint); b == 0 || glDeleteBuffers(1, Ref(b)) end
    delete!(d.meshes, m)
    d.shadow_key isa Tuple && d.shadow_key[1] === m && (d.shadow_key = nothing)
  end
  for (tex, (srgb_id, lin_id, used)) in collect(d.textures)
    d.frame - used < keep && continue
    srgb_id == 0 || glDeleteTextures(1, Ref(srgb_id))
    lin_id == 0 || glDeleteTextures(1, Ref(lin_id))
    delete!(d.textures, tex)
  end
  for (s, u) in collect(d.skies)
    d.frame - u.used < keep && continue
    for id in (u.falls, u.seen); id == 0 || glDeleteTextures(1, Ref(id)) end
    delete!(d.skies, s)
  end
end

"Release all OpenGL objects held by `d` in its own context"
free!(d::Drawer) = begin
  d.frame += 1000
  forget!(d; keep=0)
  d.lit_buf.vbo == 0 || glDeleteBuffers(1, Ref(d.lit_buf.vbo))
  drop_frames!(d)
  d.shadow_tex == 0 || glDeleteTextures(1, Ref(d.shadow_tex))
  d.shadow_fb == 0 || glDeleteFramebuffers(1, Ref(d.shadow_fb))
  d.white == 0 || glDeleteTextures(1, Ref(d.white))
  for p in (d.mesh_prog, d.shadow_prog, d.bg_prog, d.lit_mask_prog, d.lit_overlay_prog)
    glDeleteProgram(p.id)
  end
  glDeleteVertexArrays(1, Ref(d.vao))
  nothing
end

export Drawer, render!, readback, depth_at, free!
