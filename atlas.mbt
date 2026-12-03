// Skyline 2D rectangle bin-packer and GPU dynamic atlas wrappers for glyphs &
// images.
//
// `SkylinePacker` is the per-plot bin packer; `DynamicAtlas` is the thin
// single-texture facade the renderer has always used. Since M4 it delegates
// storage to a `MultiPageAtlas`: the page is divided into fixed plots that
// each pack independently and can be LRU-evicted at plot granularity instead
// of resetting the whole page. Callers that keep UVs across frames validate
// them with `touch(loc)` (O(1) generation check) rather than watching the
// global generation counter.

///|
priv struct SkylineNode {
  mut x : Int
  y : Int
  mut width : Int
}

///|
pub struct SkylinePacker {
  width : Int
  height : Int
  priv nodes : Array[SkylineNode]
  priv mut used_area : Int
}

///|
pub fn SkylinePacker::new(width : Int, height : Int) -> SkylinePacker {
  let w = if width > 0 { width } else { 1 }
  let h = if height > 0 { height } else { 1 }
  { width: w, height: h, nodes: [{ x: 0, y: 0, width: w }], used_area: 0 }
}

///|
pub fn SkylinePacker::reset(self : SkylinePacker) -> Unit {
  self.nodes.clear()
  self.nodes.push({ x: 0, y: 0, width: self.width })
  self.used_area = 0
}

///|
pub fn SkylinePacker::used_area(self : SkylinePacker) -> Int {
  self.used_area
}

///|
fn SkylinePacker::fit_at(self : SkylinePacker, idx : Int, w : Int, h : Int) -> Int? {
  let x = self.nodes[idx].x
  if x + w > self.width {
    return None
  }
  let mut width_left = w
  let mut i = idx
  let mut y = self.nodes[idx].y
  while width_left > 0 {
    if i >= self.nodes.length() {
      return None
    }
    if self.nodes[i].y > y {
      y = self.nodes[i].y
    }
    if y + h > self.height {
      return None
    }
    width_left = width_left - self.nodes[i].width
    i = i + 1
  }
  Some(y)
}

///|
fn SkylinePacker::merge(self : SkylinePacker) -> Unit {
  let mut i = 0
  while i + 1 < self.nodes.length() {
    if self.nodes[i].y == self.nodes[i + 1].y {
      self.nodes[i].width = self.nodes[i].width + self.nodes[i + 1].width
      let _ = self.nodes.remove(i + 1)
    } else {
      i = i + 1
    }
  }
}

///|
fn SkylinePacker::add_level(
  self : SkylinePacker,
  idx : Int,
  x : Int,
  y : Int,
  w : Int,
  h : Int,
) -> Unit {
  self.nodes.insert(idx, { x, y: y + h, width: w })
  let i = idx + 1
  while i < self.nodes.length() {
    let prev = self.nodes[i - 1]
    let cur = self.nodes[i]
    let prev_right = prev.x + prev.width
    if cur.x < prev_right {
      let shrink = prev_right - cur.x
      if cur.width <= shrink {
        let _ = self.nodes.remove(i)
        continue
      } else {
        cur.x = cur.x + shrink
        cur.width = cur.width - shrink
        break
      }
    } else {
      break
    }
  }
  self.merge()
}

///|
pub fn SkylinePacker::alloc(self : SkylinePacker, w : Int, h : Int) -> (Int, Int)? {
  if w <= 0 || h <= 0 || w > self.width || h > self.height {
    return None
  }
  let mut best_y = 0x7FFFFFFF
  let mut best_w = 0x7FFFFFFF
  let mut best_idx = -1
  let mut best_x = 0
  for i = 0; i < self.nodes.length(); i = i + 1 {
    match self.fit_at(i, w, h) {
      Some(y) => {
        let node = self.nodes[i]
        if y < best_y || (y == best_y && node.width < best_w) {
          best_y = y
          best_idx = i
          best_w = node.width
          best_x = node.x
        }
      }
      None => ()
    }
  }
  if best_idx < 0 {
    return None
  }
  self.add_level(best_idx, best_x, best_y, w, h)
  self.used_area = self.used_area + w * h
  Some((best_x, best_y))
}

///|
/// Single-page (or few-page) dynamic atlas facade over `MultiPageAtlas`.
/// Deferred glyph/image uploads are flushed in one submit per page texture
/// before the frame's draw commands are submitted.
pub struct DynamicAtlas {
  priv mp : MultiPageAtlas
  width : Int
  height : Int
  priv bpp : Int
  // Bumped on full reset so external UV caches can invalidate. Plot-level
  // evictions do NOT bump it: their locators self-invalidate via
  // `AtlasLocator.plot_generation`.
  priv mut generation : Int
}

///|
pub fn DynamicAtlas::new(
  dev : @rhi.Device,
  width : Int,
  height : Int,
  format : @rhi.TextureFormat,
  plot_size? : Int = 256,
  max_pages? : Int = 1,
) -> DynamicAtlas raise @rhi.RhiError {
  let mp = MultiPageAtlas::new(
    dev=dev,
    page_size=width,
    plot_size=plot_size,
    max_pages=max_pages,
    format=format,
  )
  // Eagerly materialize page 0 so texture-backed call sites (bindless
  // registration, direct binding) can grab the texture at construction.
  mp.activate_page(0)
  let bpp = match format {
    @rhi.TextureFormat::R8 => 1
    _ => 4
  }
  { mp, width, height, bpp, generation: 0 }
}

///|
/// Texture of page 0 (`None` only in headless/test setups).
pub fn DynamicAtlas::texture(self : DynamicAtlas) -> @rhi.Texture? {
  self.mp.page_texture(0)
}

///|
/// Texture of page `i` (multi-page atlases only).
pub fn DynamicAtlas::page_texture(self : DynamicAtlas, i : Int) -> @rhi.Texture? {
  self.mp.page_texture(i)
}

///|
/// Texture of page `i`, falling back to page 0. Convenience for single-page
/// call sites that route through the page-selection fields.
pub fn DynamicAtlas::page_texture_or0(self : DynamicAtlas, i : Int) -> @rhi.Texture? {
  self.mp.page_texture_or0(i)
}

///|
pub fn DynamicAtlas::page_count(self : DynamicAtlas) -> Int {
  self.mp.page_count()
}

///|
pub fn DynamicAtlas::generation(self : DynamicAtlas) -> Int {
  self.generation
}

///|
/// Build `pw x ph` pixels with a transparent `padding` border around the
/// inner `w x h` image. Fresh plot space and evicted plots can contain stale
/// texels, so every upload covers its padded rect completely.
fn build_padded_pixels(w : Int, h : Int, padding : Int, bpp : Int, pixels : Bytes) -> Bytes {
  let pw = w + padding * 2
  let ph = h + padding * 2
  let row = pw * bpp
  let inner_row = w * bpp
  let src_len = pixels.length()
  Bytes::makei(row * ph, fn(i) {
    let y = i / row
    let x = i % row
    if x < padding * bpp || x >= (pw - padding) * bpp || y < padding || y >= ph - padding {
      return (0 : Byte)
    }
    let sx = (x - padding * bpp) + (y - padding) * inner_row
    if sx >= 0 && sx < src_len {
      pixels[sx]
    } else {
      (0 : Byte)
    }
  })
}

///|
/// Allocate space and queue the upload; returns the placement locator plus
/// the padded rect `(x, y, pw, ph)` in page coordinates (the uploaded region
/// includes the transparent border).
pub fn DynamicAtlas::alloc_and_upload_loc(
  self : DynamicAtlas,
  w : Int,
  h : Int,
  pixels : Bytes,
  padding? : Int = 1,
) -> (AtlasLocator, Int, Int, Int, Int)? raise @rhi.RhiError {
  let pw = w + padding * 2
  let ph = h + padding * 2
  let padded = build_padded_pixels(w, h, padding, self.bpp, pixels)
  match self.mp.alloc(pw, ph, padded) {
    Some(loc) => Some((loc, loc.x + padding, loc.y + padding, pw, ph))
    None => None
  }
}

///|
/// Allocate space and queue the upload of the inner pixels; returns the
/// inner rect origin in page coordinates.
pub fn DynamicAtlas::alloc_and_upload(
  self : DynamicAtlas,
  w : Int,
  h : Int,
  pixels : Bytes,
  padding? : Int = 1,
) -> (Int, Int)? raise @rhi.RhiError {
  match self.alloc_and_upload_loc(w, h, pixels, padding~) {
    Some((_, ax, ay, _, _)) => Some((ax, ay))
    None => None
  }
}

///|
/// Like `alloc_and_upload`, but returns the padded allocation rect
/// `(x, y, padded_w, padded_h)` so callers can sample the transparent padding.
/// This is required for subpixel positioning: a quad shifted by a fraction of a
/// pixel must sample padding at its edges instead of clamping to glyph pixels.
pub fn DynamicAtlas::alloc_and_upload_padded(
  self : DynamicAtlas,
  w : Int,
  h : Int,
  pixels : Bytes,
  padding? : Int = 1,
) -> (Int, Int, Int, Int)? raise @rhi.RhiError {
  match self.alloc_and_upload_loc(w, h, pixels, padding~) {
    Some((_, ax, ay, pw, ph)) => Some((ax - padding, ay - padding, pw, ph))
    None => None
  }
}

///|
/// Validate a cached placement against plot-level evictions. `false` means
/// the caller must regenerate and re-upload the pixels.
pub fn DynamicAtlas::touch(self : DynamicAtlas, loc : AtlasLocator) -> Bool {
  self.mp.touch(loc)
}

///|
/// Mark a placement as used in the current frame (no validation).
pub fn DynamicAtlas::keep_alive(self : DynamicAtlas, loc : AtlasLocator) -> Unit {
  self.mp.keep_alive(loc)
}

///|
pub fn DynamicAtlas::uv_rect(
  self : DynamicAtlas,
  x : Int,
  y : Int,
  w : Int,
  h : Int,
) -> (Float, Float, Float, Float) {
  let iw = (1.0 : Float) / Float::from_int(self.width)
  let ih = (1.0 : Float) / Float::from_int(self.height)
  (
    Float::from_int(x) * iw,
    Float::from_int(y) * ih,
    Float::from_int(x + w) * iw,
    Float::from_int(y + h) * ih,
  )
}

///|
pub fn DynamicAtlas::flush_uploads(self : DynamicAtlas) -> Unit raise @rhi.RhiError {
  self.mp.flush_uploads()
}

///|
/// Full reset: release every plot and invalidate all locators. Only reached
/// when a single request cannot fit even after plot eviction (oversize
/// placement pressure); healthy operation never calls this.
pub fn DynamicAtlas::reset(self : DynamicAtlas) -> Unit {
  self.mp.reset()
  self.generation = self.generation + 1
}

///|
/// Advance the frame counter used by the plot eviction safety window.
pub fn DynamicAtlas::begin_frame(self : DynamicAtlas, frame : Int) -> Unit {
  self.mp.begin_frame(frame)
}

///|
pub fn DynamicAtlas::plot_evictions(self : DynamicAtlas) -> Int {
  self.mp.plot_evictions()
}

///|
pub fn DynamicAtlas::overflow_count(self : DynamicAtlas) -> Int {
  self.mp.overflow_count()
}

///|
pub fn DynamicAtlas::full_reset_count(self : DynamicAtlas) -> Int {
  self.mp.full_reset_count()
}

///|
pub fn DynamicAtlas::destroy(self : DynamicAtlas) -> Unit {
  self.mp.destroy()
}
