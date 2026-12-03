// Path geometry cache and draw-path router.
//
// Tessellating a path is the expensive part of a 2D frame, and the same icon is
// usually drawn every frame at a handful of scales. The cache keys geometry on
// (path identity, path revision, quantized transform scale, stroke parameters,
// AA mode), so a re-colored or re-positioned draw still hits while a rebuilt or
// zoomed path misses.

///|
// Which pipeline produced (or should produce) a piece of path geometry. The AA
// mode is part of the cache key because a stenciled and an analytic-AA mesh are
// different vertex streams for the same path.
#derive(Eq, Debug)
pub(all) enum AaMode {
  // No anti-aliasing: hard edges, the cheapest mesh.
  None_
  // Analytic feather ring (Fast-Path A), 1px fringe in the vertex stream.
  AnalyticAA
  // Stencil-then-cover or curve-patch tessellation (Fast-Path B).
  StencilCurvePatch
}

///|
#derive(Eq, Debug)
pub(all) struct PathCacheKey {
  path_id : UInt64
  revision : Int
  scale_bucket : Int
  is_stroke : Bool
  stroke_hash : UInt64
  aa_mode : AaMode
}

fn mix64(v : UInt64) -> UInt64 {
  // splitmix64 finalizer: cheap and spreads the structured key bits.
  let mut x = v
  x = (x ^ (x >> 30)) * (0xbf58476d1ce4e5b9 : UInt64)
  x = (x ^ (x >> 27)) * (0x94d049bb133111eb : UInt64)
  x ^ (x >> 31)
}

fn aa_mode_code(m : AaMode) -> UInt64 {
  match m {
    AaMode::None_ => (0 : UInt64)
    AaMode::AnalyticAA => (1 : UInt64)
    AaMode::StencilCurvePatch => (2 : UInt64)
  }
}

///|
pub fn PathCacheKey::hash(self : PathCacheKey) -> UInt64 {
  let mut h = mix64(self.path_id ^ ((self.revision.to_uint64()) << 32))
  h = h ^ mix64(self.scale_bucket.to_uint64() * (0x9e3779b97f4a7c15 : UInt64))
  h = h ^ mix64(self.stroke_hash ^ aa_mode_code(self.aa_mode))
  if self.is_stroke {
    h = h ^ (0x85ebca6b : UInt64)
  }
  h
}

///|
pub fn PathCacheKey::same(self : PathCacheKey, other : PathCacheKey) -> Bool {
  self.path_id == other.path_id &&
  self.revision == other.revision &&
  self.scale_bucket == other.scale_bucket &&
  self.is_stroke == other.is_stroke &&
  self.stroke_hash == other.stroke_hash &&
  self.aa_mode == other.aa_mode
}

///|
// Quantize a transform scale into ~1.25x buckets. Geometry is built in a
// translation-free space, so translation and rotation do not affect the key;
// zoom does, because it changes how many segments a curve needs.
pub fn scale_bucket(scale : Float) -> Int {
  if scale <= (0.0 : Float) || scale.is_nan() {
    return 0
  }
  let s = scale.to_double()
  let mut bucket = 0
  let mut v = 1.0
  // bucket = floor(log_1.25 s), so [1.0, 1.25) is bucket 0.
  while v * 1.25 <= s && bucket < 64 {
    v = v * 1.25
    bucket = bucket + 1
  }
  while v * 0.8 > s && bucket > -64 {
    v = v * 0.8
    bucket = bucket - 1
  }
  bucket
}

fn stroke_param_hash(paint : Paint) -> UInt64 {
  let mut h = (0 : UInt64)
  let w = (paint.stroke_width * (1024.0 : Float)).to_int().to_uint64()
  h = mix64(h ^ w)
  let cap = match paint.stroke_cap {
    StrokeCap::Butt => (1 : UInt64)
    StrokeCap::Round => (2 : UInt64)
    StrokeCap::Square => (3 : UInt64)
  }
  let join = match paint.stroke_join {
    StrokeJoin::Miter => (1 : UInt64)
    StrokeJoin::Round => (2 : UInt64)
    StrokeJoin::Bevel => (3 : UInt64)
  }
  let miter = (paint.stroke_miter * (256.0 : Float)).to_int().to_uint64()
  mix64(h ^ cap ^ (join << 8) ^ (miter << 16))
}

///|
// Build the cache key for drawing `path` under `paint` at `scale` (the larger
// singular value of the CTM, i.e. what the segment count depends on).
pub fn PathCacheKey::for_draw(
  path : Path,
  paint : Paint,
  scale : Float,
  aa_mode : AaMode,
) -> PathCacheKey {
  let stroke = paint.style != PaintStyle::Fill
  {
    path_id: path.id(),
    revision: path.revision(),
    scale_bucket: scale_bucket(scale),
    is_stroke: stroke,
    stroke_hash: if stroke { stroke_param_hash(paint) } else { (0 : UInt64) },
    aa_mode,
  }
}

///|
// A tessellated mesh living in a caller-owned vertex/index arena. Offsets are
// opaque to the cache; the renderer writes into its own arena and stores where.
pub(all) struct PathGeometryEntry {
  key : PathCacheKey
  vb_offset : Int
  vb_count : Int
  ib_offset : Int
  ib_count : Int
  local_bounds : Rect
  // Bytes this mesh occupies in the arena, used for the byte budget.
  byte_size : Int
  mut last_frame : Int
}

///|
pub fn PathGeometryEntry::new(
  key : PathCacheKey,
  vb_offset : Int,
  vb_count : Int,
  ib_offset : Int,
  ib_count : Int,
  local_bounds : Rect,
) -> PathGeometryEntry {
  {
    key,
    vb_offset,
    vb_count,
    ib_offset,
    ib_count,
    local_bounds,
    byte_size: vb_count * 16 + ib_count * 4,
    last_frame: 0,
  }
}

///|
// Bounded LRU cache of tessellated path geometry. Eviction is by lowest
// `last_frame` first, which approximates true LRU for a renderer that touches
// every live entry once per frame.
pub struct PathGeometryCache {
  priv mut buckets : Map[UInt64, Array[PathGeometryEntry]]
  priv mut count : Int
  priv max_entries : Int
  priv mut bytes : Int
  priv max_bytes : Int
  priv mut hits : Int
  priv mut misses : Int
  priv mut frame : Int
}

///|
pub fn PathGeometryCache::new(
  max_entries? : Int = 1024,
  max_bytes? : Int = 33554432,
) -> PathGeometryCache {
  {
    buckets: Map([]),
    count: 0,
    max_entries,
    bytes: 0,
    max_bytes,
    hits: 0,
    misses: 0,
    frame: 0,
  }
}

///|
pub fn PathGeometryCache::begin_frame(self : PathGeometryCache, frame : Int) -> Unit {
  self.frame = frame
}

///|
pub fn PathGeometryCache::get(
  self : PathGeometryCache,
  key : PathCacheKey,
) -> PathGeometryEntry? {
  let h = key.hash()
  match self.buckets.get(h) {
    Some(arr) => {
      for e in arr {
        if e.key.same(key) {
          e.last_frame = self.frame
          self.hits = self.hits + 1
          return Some(e)
        }
      }
      self.misses = self.misses + 1
      None
    }
    None => {
      self.misses = self.misses + 1
      None
    }
  }
}

///|
pub fn PathGeometryCache::insert(
  self : PathGeometryCache,
  mesh : PathGeometryEntry,
) -> Unit {
  // Stamp recency on insertion so an entry never starts out as the eviction
  // candidate by accident.
  let mesh = {
    ..mesh,
    last_frame: if mesh.last_frame > self.frame { mesh.last_frame } else { self.frame },
  }
  let h = mesh.key.hash()
  let arr = match self.buckets.get(h) {
    Some(a) => a
    None => []
  }
  // Replace an existing entry with the same key (e.g. re-tessellated after the
  // arena was reset) instead of growing a duplicate.
  let mut replaced = false
  for i = 0; i < arr.length(); i = i + 1 {
    if arr[i].key.same(mesh.key) {
      self.bytes = self.bytes - arr[i].byte_size + mesh.byte_size
      arr[i] = mesh
      replaced = true
      break
    }
  }
  if !replaced {
    arr.push(mesh)
    self.bytes = self.bytes + mesh.byte_size
    self.count = self.count + 1
  }
  self.buckets[h] = arr
  while self.count > self.max_entries || (self.bytes > self.max_bytes && self.count > 1) {
    if !self.evict_lru() {
      break
    }
  }
}

///|
// Drop the least recently used entry. Returns false when the cache is empty.
pub fn PathGeometryCache::evict_lru(self : PathGeometryCache) -> Bool {
  let mut best_h = (0 : UInt64)
  let mut best_idx = -1
  let mut best_frame = self.frame + 1
  for h, arr in self.buckets {
    for i = 0; i < arr.length(); i = i + 1 {
      if arr[i].last_frame < best_frame {
        best_frame = arr[i].last_frame
        best_h = h
        best_idx = i
      }
    }
  }
  if best_idx < 0 {
    return false
  }
  match self.buckets.get(best_h) {
    Some(arr) => {
      self.bytes = self.bytes - arr[best_idx].byte_size
      let _ = arr.remove(best_idx)
      self.count = self.count - 1
      if arr.length() == 0 {
        let _ = self.buckets.remove(best_h)
      }
    }
    None => ()
  }
  true
}

///|
pub fn PathGeometryCache::clear(self : PathGeometryCache) -> Unit {
  self.buckets = {}
  self.count = 0
  self.bytes = 0
  self.hits = 0
  self.misses = 0
}

///|
pub fn PathGeometryCache::entry_count(self : PathGeometryCache) -> Int {
  self.count
}

///|
pub fn PathGeometryCache::bytes_used(self : PathGeometryCache) -> Int {
  self.bytes
}

///|
pub fn PathGeometryCache::hits(self : PathGeometryCache) -> Int {
  self.hits
}

///|
pub fn PathGeometryCache::misses(self : PathGeometryCache) -> Int {
  self.misses
}

///|
pub fn PathGeometryCache::hit_rate(self : PathGeometryCache) -> Float {
  let total = self.hits + self.misses
  if total == 0 {
    0.0
  } else {
    Float::from_int(self.hits) / Float::from_int(total)
  }
}

// --------------------------------------------------------------------------- //
// Draw-path router
// --------------------------------------------------------------------------- //

///|
#derive(Eq, Debug)
pub(all) enum PathRoute {
  // Single convex closed contour: one analytic-AA draw, no stencil.
  ConvexAnalyticAa
  // General fill: stencil-then-cover or curve-patch tessellation.
  CurveTessellation
  // Stroke expansion (joins/caps/hairline), optionally stencil-deduped.
  StrokeExpand
}

///|
pub(all) struct PathRouteDecision {
  route : PathRoute
  // The path the effect chain produced; equals the input when there is none.
  path : Path
}

///|
// Route a path draw following the M2 decision tree:
//
//   path_effect? -> apply
//   stroke style? -> stroke expansion
//   convex + NonZero + simple clip? -> analytic AA
//   otherwise -> curve tessellation
pub fn route_path(
  path : Path,
  paint : Paint,
  clip_complex? : Bool = false,
) -> PathRouteDecision {
  let (p, effect) = match paint.path_effect {
    Some(e) => (e.apply(path), Some(e))
    None => (path, None)
  }
  let _ = effect
  let route = if paint.style != PaintStyle::Fill {
    PathRoute::StrokeExpand
  } else if p.fill_rule() == FillRule::NonZero && p.is_convex() && !clip_complex {
    PathRoute::ConvexAnalyticAa
  } else {
    PathRoute::CurveTessellation
  }
  { route, path: p }
}

///|
// AA mode implied by a route, for cache keying.
pub fn PathRoute::aa_mode(self : PathRoute, anti_alias : Bool) -> AaMode {
  if !anti_alias {
    AaMode::None_
  } else {
    match self {
      PathRoute::ConvexAnalyticAa => AaMode::AnalyticAA
      PathRoute::CurveTessellation => AaMode::StencilCurvePatch
      PathRoute::StrokeExpand => AaMode::StencilCurvePatch
    }
  }
}
