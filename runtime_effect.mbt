// AOT runtime effects (M4, design doc 3.2).
//
// A `RuntimeEffect2D` is a registered fragment-only effect packaged as a
// 4-language AOT bundle (`RuntimeShaderBundle`) by `tools/gen-runtime-effect.py`.
// The bundle carries the compiled fragment stage in SPIR-V / WGSL / MSL /
// DXIL plus the binding plan, so no shader compiler runs at runtime: the
// renderer lazily builds one graphics pipeline per
// `(effect, blend, format, stencil-clip)` key with the shared
// `filter_pass.vert` as the vertex stage.
//
// Fragment-stage contract (see the generator):
//   * the user shader defines `vec4 tycho_main(vec2 frag_coord)` returning a
//     PREMULTIPLIED colour in the prim's local coordinate space;
//   * optional `layout(std140, binding = 4) uniform UBO { ... }` block holds
//     the instance uniforms (16-byte aligned, <= 1024 bytes);
//   * up to four child textures at combined-sampler bindings 0..3
//     (`layout(binding = k) uniform sampler2D u_childK;`).
//
// `Shader2D::Runtime` prims draw through `Renderer2D::draw_runtime_quad`: one
// quad per prim (cached pipelines, ring-buffered uniforms, axis-aligned
// transforms only — rotated / perspective transforms degrade to a solid fill).

///|
/// A 4-language AOT fragment bundle produced by `tools/gen-runtime-effect.py`.
pub(all) struct RuntimeShaderBundle {
  name : String
  spv_frag : FixedArray[UInt32]
  wgsl_frag : String
  msl_frag : String
  dxil_frag : FixedArray[UInt32]
  // Padded UBO size (multiple of 16, <= 1024).
  uniform_bytes : Int
  // Number of child texture slots the fragment declares (0..4).
  child_texture_slots : Int
  // Binding plan the generator recorded for the WGSL conversion:
  // textures 0..3, uniform 4, push 5, samplers 6..9.
  binding_layout : @rhi.BindingLayout
}

///|
/// Encode a UTF-8 string into the `FixedArray[UInt32]` channel the pipeline
/// descriptor consumes. Matches `pack_utf8_words` in
/// `tools/gen-msl-shaders.py` (UTF-8 bytes + NUL, padded to 4-byte words,
/// little-endian).
pub fn msl_string_to_words(text : String) -> FixedArray[UInt32] {
  // Encode UTF-8 manually: MoonBit strings iterate chars, not bytes.
  let encoded : Array[Byte] = []
  for ch in text {
    let cp = ch.to_int()
    if cp < 0x80 {
      encoded.push(cp.to_byte())
    } else if cp < 0x800 {
      encoded.push((0xC0 | (cp >> 6)).to_byte())
      encoded.push((0x80 | (cp.land(0x3F))).to_byte())
    } else if cp < 0x10000 {
      encoded.push((0xE0 | (cp >> 12)).to_byte())
      encoded.push((0x80 | ((cp >> 6).land(0x3F))).to_byte())
      encoded.push((0x80 | (cp.land(0x3F))).to_byte())
    } else {
      encoded.push((0xF0 | (cp >> 18)).to_byte())
      encoded.push((0x80 | ((cp >> 12).land(0x3F))).to_byte())
      encoded.push((0x80 | ((cp >> 6).land(0x3F))).to_byte())
      encoded.push((0x80 | (cp.land(0x3F))).to_byte())
    }
  }
  let n = encoded.length() + 1
  let padded = (n + 3) / 4 * 4
  let words = FixedArray::make(padded / 4, (0 : UInt32))
  for i = 0; i < encoded.length(); i = i + 1 {
    let w = i / 4
    let shift = (i % 4) * 8
    words[w] = words[w].lor((encoded[i].to_int() << shift).reinterpret_as_uint())
  }
  words
}

///|
/// One registered effect. Pipelines are cached per backend key on the
/// renderer, not here, so two renderers on different devices never share
/// GPU objects.
pub struct RuntimeEffect2D {
  priv id : UInt64
  priv bundle : RuntimeShaderBundle
}

///|
let g_runtime_effects : Map[UInt64, RuntimeEffect2D] = Map([])
let g_next_runtime_effect_id : Ref[UInt64] = Ref(1UL)

///|
/// Validate and register an AOT bundle. Aborts on structurally invalid
/// bundles — this is an authoring-time error, not a runtime condition.
pub fn RuntimeEffect2D::register(bundle : RuntimeShaderBundle) -> RuntimeEffect2D {
  if bundle.uniform_bytes < 0 || bundle.uniform_bytes > 1024 {
    abort("RuntimeEffect2D::register: uniform_bytes must be 0..1024")
  }
  if bundle.uniform_bytes % 16 != 0 {
    abort("RuntimeEffect2D::register: uniform_bytes must be 16-byte aligned")
  }
  if bundle.child_texture_slots < 0 || bundle.child_texture_slots > 4 {
    abort("RuntimeEffect2D::register: child_texture_slots must be 0..4")
  }
  if bundle.spv_frag.length() == 0 {
    abort("RuntimeEffect2D::register: empty SPIR-V fragment")
  }
  let id = g_next_runtime_effect_id.val
  g_next_runtime_effect_id.val = id + 1UL
  let e : RuntimeEffect2D = { id, bundle }
  g_runtime_effects[id] = e
  e
}

///|
pub fn RuntimeEffect2D::id(self : RuntimeEffect2D) -> UInt64 {
  self.id
}

///|
pub fn RuntimeEffect2D::bundle(self : RuntimeEffect2D) -> RuntimeShaderBundle {
  self.bundle
}

///|
pub fn RuntimeEffect2D::name(self : RuntimeEffect2D) -> String {
  self.bundle.name
}

///|
/// The registered effect count (diagnostics).
pub fn RuntimeEffect2D::registered_count() -> Int {
  g_runtime_effects.length()
}

///|
/// A resolved instance of a runtime effect: uniforms + child images + local
/// matrix. `uniforms` holds the std140 block as raw f32 words — the renderer
/// uploads them verbatim, so `uniforms.length() * 4` must equal the bundle's
/// `uniform_bytes` (pack with @tmath.GpuPackWriter).
pub(all) struct RuntimeShaderInstance {
  effect : RuntimeEffect2D
  uniforms : FixedArray[Float]
  child_images : Array[Image2D]
  local_matrix : Matrix3
}

///|
/// Build a `Shader2D::Runtime` paint shader from a registered effect.
/// `uniforms` is validated against the bundle's UBO size.
pub fn RuntimeEffect2D::make_shader(
  self : RuntimeEffect2D,
  uniforms : FixedArray[Float],
  child_images? : Array[Image2D] = [],
  local_matrix? : Matrix3 = Matrix3::identity(),
) -> Shader2D {
  let expect = self.bundle.uniform_bytes / 4
  if uniforms.length() != expect {
    abort(
      "RuntimeEffect2D::make_shader: uniforms must be \{expect} floats (\{self.bundle.uniform_bytes} bytes), got \{uniforms.length()} floats",
    )
  }
  if child_images.length() > self.bundle.child_texture_slots {
    abort(
      "RuntimeEffect2D::make_shader: effect declares \{self.bundle.child_texture_slots} child slots, got \{child_images.length()} images",
    )
  }
  Shader2D::Runtime({
    effect: self,
    uniforms,
    child_images,
    local_matrix,
  })
}

///|
/// MSL descriptor payload for a runtime bundle (UTF-8 words).
pub fn RuntimeShaderBundle::msl_words(self : RuntimeShaderBundle) -> FixedArray[UInt32] {
  msl_string_to_words(self.msl_frag)
}

///|
/// The WGSL binding plan as a layout descriptor (mirrors the generator's
/// conventions; hand-built bundles should pass their own `binding_layout`).
pub fn runtime_effect_layout(
  uniform_binding? : Int = 4,
  push_binding? : Int = 5,
  sampler_binding? : Int = 6,
) -> @rhi.BindingLayout {
  {
    texture_base: 0,
    sampler_base: sampler_binding,
    storage_base: 0,
    uniform_base: uniform_binding,
    push: push_binding,
  }
}
