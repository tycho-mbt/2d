# `laplaceliu/tycho_2d`

> Part of the [Tycho](https://github.com/tycho-mbt/tycho) graphics stack — mounted there as the `2d/` submodule.

Skia / Impeller-inspired pure-MoonBit 2D vector, text, and compositing graphics engine built on `laplaceliu/tycho` and `laplaceliu/tycho_math`.

## Highlights
- **Canvas & DisplayList**: Declarative `Canvas` (`save`/`restore`, `save_layer`, `save_backdrop_layer`, transforms, clipping) recording immutable `DisplayList`s, plus paired helpers `with_save(fn)` / `with_layer(fn)` so scopes cannot leak a missing `restore()`.
- **Compact op stream**: a `DisplayList` stores one opcode byte plus 32-bit payload words per op that index flat side tables (floats / paints / paths / images / paragraphs / sub-lists) instead of an array of enum values, and every geometric op is registered in a static STR-loaded 2D R-Tree. `DisplayList::query_damage(rect)` therefore returns the handful of ops a dirty rect can touch instead of scanning the frame, and `DisplayList::meta()` answers `needs_offscreen()` / group-opacity questions without decoding the stream.
- **EntityPass graph**: before a single RHI command is recorded, the display list is compiled into a tree of `EntityPass`es. `save_layer`s with a white SrcOver paint and no filter are eliminated — opaque ones degrade to `save`/`restore`, group-opacity ones multiply their alpha into the children when the contents are a single entity or pairwise disjoint. Surviving layers allocate only the intersection of their content, the caller's bounds, the live clip and the viewport, and an empty intersection drops the whole subtree. Passes execute post-order, so every offscreen sub-pass is finished before the main pass starts.
- **Three-level clip stack**: `ClipStack` tracks the hardware scissor, one analytic rounded-rect clip the prim shader can evaluate, and the count of stencil levels (paths, rotated rrects, `ClipOp::Difference`), and reports the conservative visible region used to size passes and cull empty sub-trees.
- **Draw-order scheduler**: a per-pass permutation lifts entities that do not overlap anything they pass into an earlier pipeline batch, and assigns monotonic `paint_order` values, which is what keeps `draw_calls` far below `prims` on UI-shaped scenes.
- **Scoped passes**: every self-contained pass records through `cmd.render_pass(…)` / `cmd.swapchain_pass(…)` (downsample, blur H/V, MSAA resolve, batched path flush, present). The frame pass is the one exception: `draw_path_gpu` suspends it to render an offscreen effect and `begin_target_pass` resumes it, so that pass keeps the explicit `begin_render_pass` / `end_render_pass` pair; group layers no longer suspend it at all.
- **Ergonomic API**: every optional argument uses native MoonBit optional parameters (`shader? : Shader2D`, `bounds? : Rect`, `fallback? : FontFallbackChain`, …), `Image2D::from_bytes(w, h, pixels)` allocates its own cache id, `BoxShadow::new(color, dx=…, dy=…, blur=…, spread=…)` replaces the anonymous float shadow arguments, and both render entries take the target first: `render_offscreen(target, dl)` / `render_swapchain(sc, dl)`.
- **Offscreen Target First**: `Renderer2D::render_offscreen(target, display_list, …)` and `Renderer2D::render_swapchain(swapchain, display_list, …)` share one argument order.
- **Tier-1 SDF & Atlas Batching**: Instanced per-corner rounded rectangles, borders, analytical drop shadows, multi-stop linear/radial/sweep gradients, `R8` glyph & `RGBA8` image atlases (`SkylinePacker`).
- **Tier-2 Vector Paths**: Native conic (rational quadratic) segments, adaptive Bézier/conic flattening driven by Wang's formula, a single-convex-contour direct-fill fast path that skips the stencil pass entirely, `Depth24Stencil8` Stencil-then-Cover (`NonZero` & `EvenOdd`), and `Butt`/`Round`/`Square` + `Miter`/`Round`/`Bevel` stroke expansion with hairline and translucency-dedup routing.
- **Overlay Composition**: `render_swapchain(..., load_op=Load)` and
  `render_swapchain_pass(cmd, sc, dl)` draw a display list over an existing
  swapchain image (e.g. a 3D frame) with premultiplied blending, enabling
  3D + HUD composition without an intermediate copy.
- **Tier-3 Layers & Blur**: Pooled offscreen `RenderTargetPool` for group opacity, blend modes, and `BackdropFilter` effects (full filter DAG over a destination snapshot).
- **M3 Compositing & Color**: the full 29-mode `BlendMode2D` set — 14 Porter-Duff modes on fixed-function blend state, the 15 separable/HSL modes composited by the programmable `advanced_blend` pass over a destination snapshot — plus a composable `ImageFilter` DAG (`Blur`/`DropShadow`/`ColorFilterNode`/`Offset`/`MatrixTransform`/`Dilate`/`Erode`/`Blend`/`Arithmetic`/`Crop`/`Compose` over `SourceGraphic`/`Backdrop` inputs) with bidirectional coverage propagation and a DAG evaluator that runs between render passes. `ColorFilter` gains a tree (`Compose`/`Lerp`/gamma/`LumaColor`/`Table` LUTs); affine chains fold into one matrix and apply *inline* in the prim shader with no offscreen pass. Colour management ships as `ColorSpace` (sRGB / linear / Display P3 / extended sRGB / Rec.2020), `GradientColorSpace` (destination / sRGB / linear / **Oklab** / **Oklch** with shortest-arc hue) for per-gradient interpolation, and a `ColorConfig` that can promote pooled layer targets to `RGBA16F` for wide-gamut / HDR compositing. Blur / downsample / morphology honour `TileMode` at the content boundary.
- **M4 Shaders, Runtime Effects & Multi-Page Atlas**: the extended `Shader2D` set — two-point conical gradients (radial / focal / strip canonicalization, Skia root conventions), procedural `PerlinNoise` (fractal + turbulence), `BlendShader` composition including two-level nesting, `LocalMatrix` wrapping, and `SamplingOptions` (nearest / bilinear / mipmap / bicubic `CubicResampler(B, C)` via the fast 4-tap filter). AOT `RuntimeEffect2D` bundles carry SPIR-V / WGSL / MSL / DXIL produced by `tools/gen-runtime-effect.py` — typed std140 uniforms plus up to four child textures, drawn through lazily cached quad pipelines with zero runtime compilation. `MultiPageAtlas` divides up to four pages into 256×256 plots with independent skyline packers, O(1) generation-validated locators and LRU eviction guarded by a 3-frame in-flight safety window, so glyph and image pressure evicts cold plots instead of resetting whole pages.
- **Pure-MoonBit Text**: Built-in fallback font + TrueType `.ttf` parser & scanline AA rasterizer + `Paragraph` layout (`get_position_for_offset`, `get_caret_rect`, `get_boxes_for_range`).
- **Zero Runtime Shader Compiler Dependency**: AOT embedded SPIR-V (`shaders_spv.mbt`) and zero `.c` stubs or `cc-link-flags`.
- **Shared math kernel**: scalar/trigonometry helpers (`clamp_f`, `lerp_f`, `sin_cos`, `atan2`) come from `laplaceliu/tycho_math` instead of local approximations, and `Matrix3` converts losslessly to/from `Affine2` (`to_affine2` / `from_affine2`) so a 2D UI transform can be promoted into a 3D scene.

## Path engine

### Projective transforms

`Matrix3` keeps its six familiar affine components and adds the projective row
`p0 p1 p2` (identity `0 0 1`). `has_perspective()` / `is_affine()` are the cheap
branch, so affine-heavy UI code stays on the two-multiply-add fast path, while
`Matrix3::from_perspective(mat4)` promotes a 3D transform (card flip, CSS
`matrix3d`) and `map_point_homogeneous` exposes `w` for callers that need to clip
against `w <= 0`. `concat` and `invert` are full 3×3 operations; the inverse is
computed in f64 so a near-singular w-row does not flip sign.

### Conics and SVG

`PathVerb::Conic` stores a rational quadratic natively: the weight lives in a
per-verb `weights` array (`Path::verb_weight`), so an arc no longer becomes a
chain of quads at build time. `conic_eval` is exact, `conic_to_quads` fits quads
through three exact samples per span, and `wang_conic_segments` picks the span
count from the weight-scaled second difference. `Path::from_svg` parses the full
`d` grammar (relative commands, implicit repetition, `S`/`T` reflection, packed
arc flags) and converts arcs to cubics; `Path::to_svg` writes the geometry back.

### Path effects

`Paint::path_effect` takes a composable `PathEffect`: `Dash`, `Corner`,
`Discrete`, `Trim`, `Path1D` (stamp along a path in `Translate` / `Rotate` /
`Morph` style), `Compose` and `Sum`. `Canvas::draw_path` bakes the chain into the
recorded geometry, so display lists only ever hold final paths, and
`PathEffect::expansion` grows the culling rect for effects that draw outside the
input bounds.

### Boolean operations

`Path::op` (and `op_with_tolerance`) is a general boolean engine, not a
convex-clip special case: both operands are flattened in f64, split at all
segment intersections (including collinear overlap), and every sub-edge is
classified by sampling the op predicate on both sides. Surviving sub-edges are
oriented with the filled region on their left and stitched into simple closed
contours, so holes come out clockwise and `NonZero` renders them correctly.
`simplify` re-winds a self-intersecting path while keeping its fill rule,
`as_winding` always emits NonZero positive-winding contours (so an EvenOdd path
can feed pipelines that only implement NonZero), and `has_self_intersection`
reports the condition. `PathOp` gained `ReverseDifference`.

The split pass is `O(E^2)`, so operands with more than 1200 points return `None`
instead of stalling the frame; callers that need huge unions should compose them
from smaller booleans. That bound is what keeps a scene of thousands of
fragmented rectangles bounded rather than divergent.

### Analytic AA and curve patches

`tessellate_convex_aa` emits the 16-byte `{x, y, coverage, prim}` vertex layout
for Fast-Path A: an inset ring at coverage 1, a 1 px outward ring at coverage 0,
and a triangle fan between them, with the inset halved until the interior stays
inside the shape (thin slivers degrade to an all-feather mesh instead of
inverting). The renderer draws this mesh through the dedicated `convex_aa`
pipeline (`2d/shaders/convex_aa.*`): a single premultiplied draw with no stencil
and no MSAA requirement, replacing the stencil-pass + cover pair for solid
convex fills. The fringe is requested in local units as `0.5 px / CTM row norm`,
so edges stay ~0.5 device px wide at any zoom, and perspective transforms are
routed back to the stencil path where the per-pixel divide still applies.

For everything convex AA cannot take, `pack_fill_patches` packs *every* verb of
the fill — straight edges travel as degenerate cubics and `Close` supplies the
closing chord — into 48-byte instances carrying the contour's anchor point. The
`curve_stencil` pipeline evaluates each patch in the vertex shader against a
static template of integer sample indices: the push constant carries `1/spans`
(Wang's formula per batch, clamped to 32), so drawing the first `spans * 3`
template vertices covers exactly `t = [0, 1]` and a zoom never re-tessellates on
the CPU. The stencil winding the patches produce is consumed by the existing
cover pass, which zeroes the stencil on pass. `pack_curve_patches` +
`curve_patch_ribbon_indices` / `middle_out_indices` remain the stroke-ribbon
packing, and `tessellate_stroke_aa` adds hairline handling plus stencil dedup
for translucent self-overlapping strokes.

`examples/2d/aa-probe` gates both pipelines end to end: it renders a convex
circle, a 0.417x circle, a curved self-crossing contour and a 1 px sliver
through the CPU rasterizer and the GPU pipelines, and requires the two frames
to agree in total luminance (the sliver keeps exactly its 50% coverage).

### Geometry cache and router

`PathGeometryCache` keys tessellated meshes on (path id, revision, 1.25× scale
bucket, stroke parameters, AA mode) and evicts by lowest `last_frame` when the
entry or byte budget is exceeded. `route_path` implements the decision tree:
apply the effect chain, then send strokes to expansion, convex `NonZero` fills
with a simple clip to analytic AA, and everything else to curve tessellation. The
`EntityPass` builder uses the same classification to avoid forcing an MSAA pass
for solid convex fills.

### M4 shader model and atlas

`ConicalCanonical` mirrors the fragment-shader math term by term: radial mode
maps `t = (|p − c0| − r0) / dr` directly, focal mode solves the canonical
quadratic and rejects negative-radius roots, and the equal-radius strip takes
the larger root `t = x + √(r0² − y²)` like Skia's `TwoPointConicalStripLayout`.
The noise CPU reference (`perlin_noise_cpu`) shares the GPU's integer lattice
hash bit for bit, so golden probes match on every backend. `BlendShader`
encodes one solid operand plus an inline-capable child in the prim's extension
channels; a nested blend (solid ⊕ (solid ⊕ leaf)) rides the same budget with a
second mode/operand pair, and deeper trees degrade to the dst child.

`RuntimeEffect2D::register` validates an AOT `RuntimeShaderBundle` (16-byte
aligned UBO ≤ 1024 B, 0..4 child slots); `make_shader` produces a
`Shader2D::Runtime` instance whose quad pipeline is cached per
(effect, target format, blend, stencil clip) key. User effects are authored as
GLSL 450 with a `vec4 tycho_main(vec2 frag_coord)` entry and bundled by
`tools/gen-runtime-effect.py`.

`MultiPageAtlas::alloc` tries active plots, grows into a fresh page (up to
`max_pages`), then evicts LRU plots idle for at least three frames — the RHI
runs two frames in flight, so a plot touched in frame F is only recycled in
F + 3. Eviction bumps the plot generation; `touch(loc)` fails in O(1) and the
caller re-rasterizes. Uploads queue per plot and flush as one subregion batch
per page texture.

### Examples

- `examples/2d/path-effects` — every effect, plus `Compose`, `Sum` and stamped
  chains; asserts 72 recorded draws with no empty geometry.
- `examples/2d/pathops-torture` — 6 hostile shapes × 6 × 5 ops against a 96×96
  sample grid: 1,658,880 membership samples, 0 mismatches, 0 self-intersecting
  results.
- `examples/2d/shaders-gallery` — every M4 shader kind against CPU references
  (conical radial/focal/strip, fractal + turbulence noise, nested blend, local
  matrix, nearest/bilinear/bicubic), plus the bindless gate: 50 distinct
  mipmapped textures interleaved with solid quads draw in exactly one
  instanced call.
- `examples/2d/runtime-effect` — an AOT wave-ripple bundle drawn as three
  disjoint effect quads, verified against the CPU mirror of `wave.frag`.
- `examples/2d/text-stress` — 4,200 unique CJK ideographs over 200 frames of
  dynamic size scaling: zero atlas resets/overflows, plot evictions > 0, and a
  post-eviction ink probe.
