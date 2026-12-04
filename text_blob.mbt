// TextBlob / GlyphRun: an immutable, device-independent snapshot of laid-out
// text. Static UI labels and scrolling list items can submit a blob directly
// with `Canvas::draw_text_blob`, skipping segmentation, BiDi, GSUB/GPOS shaping
// and line breaking entirely (the expensive per-frame work). The blob groups
// placed glyphs into runs keyed by font/size/paint; drawing reconstructs a
// pre-laid-out Paragraph so the renderer reuses the glyph cache, subpixel
// positioning, gamma blending and COLR/CBDT color paths unchanged.

///|
let g_next_blob_id : Ref[UInt64] = Ref(1)

///|
fn alloc_blob_id() -> UInt64 {
  let id = g_next_blob_id.val
  g_next_blob_id.val = id + 1
  id
}

///|
pub(all) struct GlyphRun {
  font : FontFace
  font_size : Float
  variation_hash : UInt64
  paint : Paint
  glyph_ids : FixedArray[Int]
  // Interleaved device-independent positions: x0, y0, x1, y1, ...
  positions : FixedArray[Float]
  codepoints : FixedArray[Int]
  bold : Bool
  italic : Bool
}

///|
pub struct TextBlob {
  priv id : UInt64
  priv runs : FixedArray[GlyphRun]
  bounds : Rect
}

///|
pub fn TextBlob::id(self : TextBlob) -> UInt64 {
  self.id
}

///|
pub fn TextBlob::runs(self : TextBlob) -> FixedArray[GlyphRun] {
  self.runs
}

///|
pub fn TextBlob::bounds(self : TextBlob) -> Rect {
  self.bounds
}

///|
pub fn TextBlob::glyph_count(self : TextBlob) -> Int {
  let mut n = 0
  for r in self.runs {
    n = n + r.glyph_ids.length()
  }
  n
}

///|
fn blob_variation_hash(font : FontFace) -> UInt64 {
  let mut h : UInt64 = 14695981039346656037
  for v in font.normalized_coords() {
    let bits = v.to_int().reinterpret_as_uint().to_uint64()
    h = (h ^ bits) * 1099511628211
  }
  h
}

///|
fn blob_same_run(a : PlacedGlyph, b : PlacedGlyph) -> Bool {
  a.font.id() == b.font.id() &&
  a.font_size == b.font_size &&
  a.bold == b.bold &&
  a.italic == b.italic &&
  a.color == b.color
}

///|
// Snapshot a laid-out paragraph into an immutable TextBlob.
pub fn Paragraph::to_text_blob(self : Paragraph) -> TextBlob {
  if !self.laid_out {
    self.layout((1.0e9 : Float))
  }
  let glyphs = self.placed_glyphs()
  let runs : Array[GlyphRun] = []
  let mut min_x = (1.0e9 : Float)
  let mut min_y = (1.0e9 : Float)
  let mut max_x = (-1.0e9 : Float)
  let mut max_y = (-1.0e9 : Float)
  let mut has = false
  let mut i = 0
  while i < glyphs.length() {
    let g = glyphs[i]
    match g.image {
      Some(_) => {
        i = i + 1
        continue
      }
      None => ()
    }
    let start = i
    let mut j = i + 1
    while j < glyphs.length() &&
      glyphs[j].image is None &&
      blob_same_run(g, glyphs[j]) {
      j = j + 1
    }
    let ids : Array[Int] = []
    let pos : Array[Float] = []
    let cps : Array[Int] = []
    for k = start; k < j; k = k + 1 {
      let gk = glyphs[k]
      ids.push(gk.glyph_id)
      pos.push(gk.x)
      pos.push(gk.baseline_y)
      cps.push(gk.codepoint)
      if gk.x < min_x { min_x = gk.x }
      if gk.baseline_y < min_y { min_y = gk.baseline_y }
      let right = gk.x + gk.advance
      if right > max_x { max_x = right }
      let (asc, desc, _lh) = gk.font.metrics(gk.font_size)
      let top = gk.baseline_y - asc
      let bot = gk.baseline_y + desc
      if top < min_y { min_y = top }
      if bot > max_y { max_y = bot }
      has = true
    }
    runs.push({
      font: g.font,
      font_size: g.font_size,
      variation_hash: blob_variation_hash(g.font),
      paint: Paint::fill(g.color),
      glyph_ids: FixedArray::from_array(ids[:]),
      positions: FixedArray::from_array(pos[:]),
      codepoints: FixedArray::from_array(cps[:]),
      bold: g.bold,
      italic: g.italic,
    })
    i = j
  }
  let bounds = if has {
    Rect::from_ltrb(min_x, min_y, max_x, max_y)
  } else {
    Rect::zero()
  }
  {
    id: alloc_blob_id(),
    runs: FixedArray::from_array(runs[:]),
    bounds,
  }
}

///|
// Rebuild a pre-laid-out paragraph from a blob (no shaping/layout). Drawing
// this paragraph reuses the renderer's glyph pipeline directly.
pub fn Paragraph::from_text_blob(blob : TextBlob) -> Paragraph {
  let glyphs : Array[PlacedGlyph] = []
  for r in blob.runs {
    let n = r.glyph_ids.length()
    for k = 0; k < n; k = k + 1 {
      glyphs.push({
        codepoint: r.codepoints[k],
        glyph_id: r.glyph_ids[k],
        font: r.font,
        font_size: r.font_size,
        x: r.positions[k * 2],
        baseline_y: r.positions[k * 2 + 1],
        advance: (0.0 : Float),
        color: r.paint.color,
        char_index: k,
        bold: r.bold,
        italic: r.italic,
        image: None,
        image_w: (0.0 : Float),
        image_h: (0.0 : Float),
        foreground_paint: if r.paint.shader is Some(_) { Some(r.paint) } else { None },
        background_color: None,
        shadows: [],
      })
    }
  }
  Paragraph::from_placed_glyphs(glyphs, blob.bounds.width, blob.bounds.height)
}

///|
// Draw an immutable text snapshot. No segmentation, BiDi, shaping or line
// breaking runs: the blob already holds final device-independent glyphs.
pub fn Canvas::draw_text_blob(self : Canvas, blob : TextBlob, pos : Point) -> Unit {
  let para = Paragraph::from_text_blob(blob)
  self.draw_paragraph(para, pos)
}