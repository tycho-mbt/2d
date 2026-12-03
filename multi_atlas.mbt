// Multi-page, plot-level LRU dynamic atlas (Skia `GrDrawOpAtlas` style, M4).
//
// A MultiPageAtlas owns up to `max_pages` page textures of
// `page_size` x `page_size`. Every page is divided into a fixed grid of
// `plot_size` x `plot_size` plots; each plot runs an independent
// SkylinePacker and carries its own generation counter and LRU stamp.
//
// When an allocation cannot fit, the atlas evicts least-recently-used plots
// that have been idle for at least `EVICTION_MIN_AGE` frames instead of
// resetting the whole page: the RHI runs two frames in flight, so a plot last
// touched in frame F can only be recycled in F + 3. Callers validate cached
// placements with `touch(loc)`; evicting (or recycling) a plot bumps its
// generation, which makes every locator pointing into it fail in O(1) without
// scanning hash tables.
//
// Plots are stored one-per-grid-cell in a stable array, so a locator's
// `plot_index` never changes meaning. Allocations larger than one plot
// (oversize glyphs, big icons) occupy a rectangular block of cells managed by
// the block's origin plot.

///|
/// Placement result for `MultiPageAtlas::alloc`. `x`/`y`/`w`/`h` are the
/// uploaded rect in page-local pixels; `plot_generation` guards the placement
/// against later plot evictions.
pub(all) struct AtlasLocator {
  page_index : Int
  plot_index : Int
  plot_generation : UInt64
  x : Int
  y : Int
  w : Int
  h : Int
}

///|
priv struct AtlasPlot {
  // Stable identity: index into `MultiPageAtlas.plots` == global cell index.
  page : Int
  cell_x : Int
  cell_y : Int
  // Owner plots span `span_x` x `span_y` cells; covered cells point back at
  // their owner via `covered_by` (owner plots store -1).
  mut covered_by : Int
  mut span_x : Int
  mut span_y : Int
  mut active : Bool
  mut generation : UInt64
  mut last_used_frame : Int
  mut packer : SkylinePacker?
  // Deferred uploads in page-local coordinates.
  pending : Array[(Int, Int, Int, Int, Bytes)]
  mut lru_prev : Int
  mut lru_next : Int
}

///|
/// A plot last used in frame F may only be recycled once the two in-flight
/// frames that could still sample it have retired.
const EVICTION_MIN_AGE : Int = 3

///|
pub struct MultiPageAtlas {
  priv dev : @rhi.Device?
  priv format : @rhi.TextureFormat
  priv page_size : Int
  priv plot_size : Int
  priv max_pages : Int
  priv cells_per_row : Int
  // Stable per-cell plot records; index == page * cells_per_row^2 + cell.
  priv plots : Array[AtlasPlot]
  priv pages : Array[@rhi.Texture?]
  priv mut pages_activated : Int
  // Intrusive doubly-linked LRU over plot indices; -1 terminates both ends.
  priv mut lru_head : Int
  priv mut lru_tail : Int
  priv mut current_frame : Int
  priv mut next_generation : UInt64
  // Counters surfaced through the renderer stats for the M4 gates.
  priv mut plot_evictions : Int
  priv mut overflow_count : Int
  priv mut full_resets : Int
  priv mut used_area : Int
}

///|
/// Create an atlas. `dev` may be `None` for headless use (packing, LRU and
/// generation logic run without a GPU; uploads and textures are skipped).
pub fn MultiPageAtlas::new(
  dev? : @rhi.Device,
  page_size? : Int = 2048,
  plot_size? : Int = 256,
  max_pages? : Int = 4,
  format? : @rhi.TextureFormat = @rhi.TextureFormat::RGBA8,
) -> MultiPageAtlas {
  let ps = if page_size > 0 { page_size } else { 2048 }
  let ks = if plot_size > 0 && plot_size <= ps { plot_size } else { 256 }
  let cpp = if ps / ks > 0 { ps / ks } else { 1 }
  let mp = max_pages
  let max_p = if mp > 0 { mp } else { 1 }
  let n_cells = max_p * cpp * cpp
  let plots : Array[AtlasPlot] = []
  for i = 0; i < n_cells; i = i + 1 {
    let page = i / (cpp * cpp)
    let cell_in_page = i % (cpp * cpp)
    plots.push({
      page,
      cell_x: cell_in_page % cpp,
      cell_y: cell_in_page / cpp,
      covered_by: -1,
      span_x: 1,
      span_y: 1,
      active: false,
      generation: 0UL,
      last_used_frame: -1000000,
      packer: None,
      pending: [],
      lru_prev: -1,
      lru_next: -1,
    })
  }
  {
    dev,
    format,
    page_size: ps,
    plot_size: ks,
    max_pages: max_p,
    cells_per_row: cpp,
    plots,
    pages: Array::make(max_p, None),
    pages_activated: 0,
    lru_head: -1,
    lru_tail: -1,
    current_frame: 0,
    next_generation: 1UL,
    plot_evictions: 0,
    overflow_count: 0,
    full_resets: 0,
    used_area: 0,
  }
}

///|
fn MultiPageAtlas::bump_generation(self : MultiPageAtlas) -> UInt64 {
  let g = self.next_generation
  self.next_generation = self.next_generation + 1UL
  g
}

///|
/// Link a plot at the MRU end of the LRU list.
fn MultiPageAtlas::lru_push(self : MultiPageAtlas, idx : Int) -> Unit {
  let p = self.plots[idx]
  p.lru_prev = self.lru_tail
  p.lru_next = -1
  if self.lru_tail >= 0 {
    self.plots[self.lru_tail].lru_next = idx
  } else {
    self.lru_head = idx
  }
  self.lru_tail = idx
}

///|
fn MultiPageAtlas::lru_unlink(self : MultiPageAtlas, idx : Int) -> Unit {
  let p = self.plots[idx]
  if p.lru_prev >= 0 {
    self.plots[p.lru_prev].lru_next = p.lru_next
  } else {
    self.lru_head = p.lru_next
  }
  if p.lru_next >= 0 {
    self.plots[p.lru_next].lru_prev = p.lru_prev
  } else {
    self.lru_tail = p.lru_prev
  }
  p.lru_prev = -1
  p.lru_next = -1
}

///|
/// Mark a plot as used in the current frame and move it to the MRU end.
fn MultiPageAtlas::mark_used(self : MultiPageAtlas, idx : Int) -> Unit {
  let p = self.plots[idx]
  p.last_used_frame = self.current_frame
  if self.lru_tail == idx {
    return
  }
  if p.lru_prev >= 0 || p.lru_next >= 0 || self.lru_head == idx {
    self.lru_unlink(idx)
  }
  self.lru_push(idx)
}

///|
/// Free every cell owned by `idx` and deactivate the plot. The record stays
/// in the array (stability of `plot_index`) and its generation is bumped so
/// all outstanding locators fail `touch`.
fn MultiPageAtlas::release_plot(self : MultiPageAtlas, idx : Int) -> Unit {
  let p = self.plots[idx]
  if !p.active {
    return
  }
  self.lru_unlink(idx)
  self.used_area = self.used_area - p.span_x * p.span_y * self.plot_size * self.plot_size
  for dy = 0; dy < p.span_y; dy = dy + 1 {
    for dx = 0; dx < p.span_x; dx = dx + 1 {
      let cell = self.cell_index(p.page, p.cell_x + dx, p.cell_y + dy)
      if cell >= 0 {
        self.plots[cell].covered_by = -1
      }
    }
  }
  p.active = false
  p.span_x = 1
  p.span_y = 1
  p.packer = None
  p.pending.clear()
  p.generation = self.bump_generation()
  self.plot_evictions = self.plot_evictions + 1
}

///|
fn MultiPageAtlas::cell_index(self : MultiPageAtlas, page : Int, cx : Int, cy : Int) -> Int {
  if page < 0 ||
    page >= self.max_pages ||
    cx < 0 ||
    cy < 0 ||
    cx >= self.cells_per_row ||
    cy >= self.cells_per_row {
    return -1
  }
  page * self.cells_per_row * self.cells_per_row + cy * self.cells_per_row + cx
}

///|
fn MultiPageAtlas::plot_at(self : MultiPageAtlas, idx : Int) -> AtlasPlot? {
  if idx < 0 || idx >= self.plots.length() {
    return None
  }
  Some(self.plots[idx])
}

///|
/// True when the cell block anchored at (page, cx, cy) of size sx x sy is
/// completely free (inactive and not covered by a super plot).
fn MultiPageAtlas::block_free(
  self : MultiPageAtlas,
  page : Int,
  cx : Int,
  cy : Int,
  sx : Int,
  sy : Int,
) -> Bool {
  if cx + sx > self.cells_per_row || cy + sy > self.cells_per_row {
    return false
  }
  for dy = 0; dy < sy; dy = dy + 1 {
    for dx = 0; dx < sx; dx = dx + 1 {
      let cell = self.cell_index(page, cx + dx, cy + dy)
      if cell < 0 {
        return false
      }
      let p = self.plots[cell]
      if p.active || p.covered_by >= 0 {
        return false
      }
    }
  }
  true
}

///|
/// Try to carve `w` x `h` pixels out of page `page`. Returns the owning plot
/// index and the page-local placement.
fn MultiPageAtlas::try_place(
  self : MultiPageAtlas,
  page : Int,
  w : Int,
  h : Int,
) -> (Int, Int, Int)? {
  let sx = if (w + self.plot_size - 1) / self.plot_size > 1 {
    (w + self.plot_size - 1) / self.plot_size
  } else {
    1
  }
  let sy = if (h + self.plot_size - 1) / self.plot_size > 1 {
    (h + self.plot_size - 1) / self.plot_size
  } else {
    1
  }
  // Oversize blocks need a fresh rectangular cell block; single-plot sizes
  // first try the existing active plots (reuses packed space).
  if sx == 1 && sy == 1 {
    for cy = 0; cy < self.cells_per_row; cy = cy + 1 {
      for cx = 0; cx < self.cells_per_row; cx = cx + 1 {
        let cell = self.cell_index(page, cx, cy)
        let p = self.plots[cell]
        if !p.active || p.covered_by >= 0 {
          continue
        }
        match p.packer {
          Some(pk) =>
            match pk.alloc(w, h) {
              Some((ax, ay)) => {
                self.mark_used(cell)
                return Some((cell, ax, ay))
              }
              None => ()
            }
          None => ()
        }
      }
    }
  }
  for cy = 0; cy + sy <= self.cells_per_row; cy = cy + 1 {
    for cx = 0; cx + sx <= self.cells_per_row; cx = cx + 1 {
      if self.block_free(page, cx, cy, sx, sy) {
        let owner = self.cell_index(page, cx, cy)
        let p = self.plots[owner]
        p.active = true
        p.span_x = sx
        p.span_y = sy
        p.covered_by = -1
        p.generation = self.bump_generation()
        p.packer = Some(SkylinePacker::new(sx * self.plot_size, sy * self.plot_size))
        for dy = 0; dy < sy; dy = dy + 1 {
          for dx = 0; dx < sx; dx = dx + 1 {
            if dx + dy > 0 {
              let cell = self.cell_index(page, cx + dx, cy + dy)
              self.plots[cell].covered_by = owner
              self.plots[cell].active = false
            }
          }
        }
        match p.packer {
          Some(pk) =>
            match pk.alloc(w, h) {
              Some((ax, ay)) => {
                self.used_area = self.used_area + sx * sy * self.plot_size * self.plot_size
                return Some((owner, ax, ay))
              }
              None => ()
            }
          None => ()
        }
        return None
      }
    }
  }
  None
}

///|
/// Activate the next page and create its (zero-filled) texture when a device
/// is attached.
fn MultiPageAtlas::activate_page(self : MultiPageAtlas, page : Int) -> Unit raise @rhi.RhiError {
  if page < self.pages_activated {
    return
  }
  match self.dev {
    Some(dev) => {
      let bpp = match self.format {
        @rhi.TextureFormat::R8 => 1
        _ => 4
      }
      let zeros = Bytes::makei(self.page_size * self.page_size * bpp, fn(_i) { (0 : Byte) })
      let tex = dev.create_texture_format(self.page_size, self.page_size, self.format, zeros)
      self.pages[page] = Some(tex)
    }
    None => ()
  }
  self.pages_activated = page + 1
}

///|
/// Allocate `w` x `h` pixels and defer the upload of `pixels` until the next
/// `flush_uploads`. Returns `None` when nothing fits even after evicting
/// every eligible plot (e.g. the request exceeds a whole page).
pub fn MultiPageAtlas::alloc(
  self : MultiPageAtlas,
  w : Int,
  h : Int,
  pixels : Bytes,
) -> AtlasLocator? raise @rhi.RhiError {
  if w <= 0 || h <= 0 || w > self.page_size || h > self.page_size {
    self.overflow_count = self.overflow_count + 1
    return None
  }
  let sx = (w + self.plot_size - 1) / self.plot_size
  let sy = (h + self.plot_size - 1) / self.plot_size
  if sx > self.cells_per_row || sy > self.cells_per_row {
    self.overflow_count = self.overflow_count + 1
    return None
  }
  // 1. Existing pages.
  for page = 0; page < self.pages_activated; page = page + 1 {
    match self.try_place(page, w, h) {
      Some((owner, ax, ay)) => return Some(self.place_pixels(owner, w, h, ax, ay, pixels))
      None => ()
    }
  }
  // 2. Grow into a fresh page.
  if self.pages_activated < self.max_pages {
    let page = self.pages_activated
    self.activate_page(page)
    match self.try_place(page, w, h) {
      Some((owner, ax, ay)) => return Some(self.place_pixels(owner, w, h, ax, ay, pixels))
      None => ()
    }
  }
  // 3. Evict idle plots (strict LRU order, safety window applies) and retry.
  while self.lru_head >= 0 {
    let idx = self.lru_head
    let p = self.plots[idx]
    if self.current_frame - p.last_used_frame < EVICTION_MIN_AGE {
      // Every plot in LRU order is at least as recently used as the head.
      break
    }
    let evicted_page = p.page
    self.release_plot(idx)
    match self.try_place(evicted_page, w, h) {
      Some((owner, ax, ay)) => return Some(self.place_pixels(owner, w, h, ax, ay, pixels))
      None => ()
    }
  }
  self.overflow_count = self.overflow_count + 1
  None
}

///|
/// Finalize a placement: stamp the plot hot and defer the pixel upload.
fn MultiPageAtlas::place_pixels(
  self : MultiPageAtlas,
  owner : Int,
  w : Int,
  h : Int,
  ax : Int,
  ay : Int,
  pixels : Bytes,
) -> AtlasLocator {
  let loc = self.make_locator(owner, w, h, ax, ay)
  if pixels.length() > 0 {
    self.queue_upload(loc, pixels)
  }
  loc
}

///|
fn MultiPageAtlas::make_locator(
  self : MultiPageAtlas,
  owner : Int,
  w : Int,
  h : Int,
  ax : Int,
  ay : Int,
) -> AtlasLocator {
  let p = self.plots[owner]
  self.mark_used(owner)
  // `ax`/`ay` are packer-local; the locator carries page-local pixels, so
  // offset by the owning plot's grid origin (oversize blocks anchor at their
  // owner plot's cell).
  {
    page_index: p.page,
    plot_index: owner,
    plot_generation: p.generation,
    x: p.cell_x * self.plot_size + ax,
    y: p.cell_y * self.plot_size + ay,
    w,
    h,
  }
}

///|
/// Validate a cached placement. Returns `false` when the underlying plot was
/// evicted or recycled (caller must regenerate the pixels); otherwise the
/// plot is marked used in the current frame.
pub fn MultiPageAtlas::touch(self : MultiPageAtlas, loc : AtlasLocator) -> Bool {
  match self.plot_at(loc.plot_index) {
    Some(p) => {
      if !p.active ||
        p.covered_by >= 0 ||
        p.page != loc.page_index ||
        p.generation != loc.plot_generation {
        return false
      }
      self.mark_used(loc.plot_index)
      true
    }
    None => false
  }
}

///|
/// Record the plot hosting `loc` as used in the current frame without
/// re-validating; used when the caller already knows the placement is live.
pub fn MultiPageAtlas::keep_alive(self : MultiPageAtlas, loc : AtlasLocator) -> Unit {
  match self.plot_at(loc.plot_index) {
    Some(p) => if p.active {
      self.mark_used(loc.plot_index)
    }
    None => ()
  }
}

///|
/// Queue a subregion upload for the placement. Pixels must be exactly
/// `loc.w * loc.h` texels of the atlas format.
pub fn MultiPageAtlas::queue_upload(
  self : MultiPageAtlas,
  loc : AtlasLocator,
  pixels : Bytes,
) -> Unit {
  match self.plot_at(loc.plot_index) {
    Some(p) => if p.active {
      p.pending.push((loc.x, loc.y, loc.w, loc.h, pixels))
    }
    None => ()
  }
}

///|
/// Submit every deferred upload. Uploads are grouped per page texture so a
/// whole frame's plot writes cost one driver call per page.
pub fn MultiPageAtlas::flush_uploads(self : MultiPageAtlas) -> Unit raise @rhi.RhiError {
  for page = 0; page < self.pages_activated; page = page + 1 {
    let rects : Array[(Int, Int, Int, Int, Bytes)] = []
    for p in self.plots {
      if p.page == page && p.pending.length() > 0 {
        for r in p.pending {
          rects.push(r)
        }
        p.pending.clear()
      }
    }
    if rects.length() > 0 {
      match self.pages[page] {
        Some(tex) => tex.upload_subregions(rects)
        None => ()
      }
    }
  }
}

///|
/// Advance the frame counter used by the eviction safety window.
pub fn MultiPageAtlas::begin_frame(self : MultiPageAtlas, frame : Int) -> Unit {
  self.current_frame = frame
}

///|
/// Full reset: every plot is released and every outstanding locator
/// invalidated. Only used as an oversize fallback; healthy multi-page
/// operation never needs it.
pub fn MultiPageAtlas::reset(self : MultiPageAtlas) -> Unit {
  for i = 0; i < self.plots.length(); i = i + 1 {
    let p = self.plots[i]
    if p.active {
      self.lru_unlink(i)
    }
    p.active = false
    p.covered_by = -1
    p.span_x = 1
    p.span_y = 1
    p.packer = None
    p.pending.clear()
    p.generation = self.bump_generation()
    p.last_used_frame = -1000000
  }
  self.lru_head = -1
  self.lru_tail = -1
  self.used_area = 0
  self.full_resets = self.full_resets + 1
}

///|
pub fn MultiPageAtlas::destroy(self : MultiPageAtlas) -> Unit {
  for page = 0; page < self.pages.length(); page = page + 1 {
    match self.pages[page] {
      Some(tex) => {
        tex.destroy()
        self.pages[page] = None
      }
      None => ()
    }
  }
  self.pages_activated = 0
}

///|
/// Texture of page `i`, if the page has been activated with a device.
pub fn MultiPageAtlas::page_texture(self : MultiPageAtlas, i : Int) -> @rhi.Texture? {
  if i < 0 || i >= self.pages.length() {
    return None
  }
  self.pages[i]
}

///|
/// Texture of page `i`, falling back to page 0 (or `None` before the first
/// texture exists). Convenience for single-page call sites.
pub fn MultiPageAtlas::page_texture_or0(self : MultiPageAtlas, i : Int) -> @rhi.Texture? {
  match self.page_texture(i) {
    Some(t) => Some(t)
    None => self.page_texture(0)
  }
}

///|
pub fn MultiPageAtlas::page_count(self : MultiPageAtlas) -> Int {
  self.pages_activated
}

///|
pub fn MultiPageAtlas::page_size(self : MultiPageAtlas) -> Int {
  self.page_size
}

///|
pub fn MultiPageAtlas::plot_size(self : MultiPageAtlas) -> Int {
  self.plot_size
}

///|
pub fn MultiPageAtlas::plot_evictions(self : MultiPageAtlas) -> Int {
  self.plot_evictions
}

///|
pub fn MultiPageAtlas::overflow_count(self : MultiPageAtlas) -> Int {
  self.overflow_count
}

///|
pub fn MultiPageAtlas::full_reset_count(self : MultiPageAtlas) -> Int {
  self.full_resets
}

///|
pub fn MultiPageAtlas::used_area(self : MultiPageAtlas) -> Int {
  self.used_area
}

///|
pub fn MultiPageAtlas::active_plots(self : MultiPageAtlas) -> Int {
  let mut n = 0
  for p in self.plots {
    if p.active && p.covered_by < 0 {
      n = n + 1
    }
  }
  n
}
