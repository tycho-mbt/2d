// COLRv0 / COLRv1 + CPAL vector color glyph parsing and Canvas rendering.
//
// COLRv0 draws layered glyph outlines tinted by CPAL palette entries. COLRv1
// walks a Paint tree (PaintColrLayers / PaintSolid / PaintLinearGradient /
// PaintRadialGradient / PaintSweepGradient / PaintGlyph / PaintTransform /
// PaintComposite / ...) and translates it into native Canvas / DisplayList
// calls, reusing the M2 vector paths and M3 blend modes. Rendering happens in
// font-unit space (y-up); the caller's size/flip transform is applied once on
// the canvas so gradients and affine paints stay in their design coordinates.

///|
priv struct ColrData {
  bytes : Bytes
  base : Int
  version : Int
  palettes : Array[Array[Color]]
  // v0 layer records.
  base_records : Int
  num_base_records : Int
  layer_records : Int
  // v1 paint lists.
  base_paint_list : Int
  num_base_paints : Int
  layer_list : Int
}

///|
fn colr_u24(b : Bytes, off : Int) -> Int {
  if off < 0 || off + 3 > b.length() {
    return 0
  }
  (b[off].to_int() << 16) | (b[off + 1].to_int() << 8) | b[off + 2].to_int()
}

///|
fn colr_f2dot14(b : Bytes, off : Int) -> Float {
  Float::from_double(be_i16(b, off).to_double() / 16384.0)
}

///|
fn colr_f16dot16(b : Bytes, off : Int) -> Float {
  Float::from_double(be_i32(b, off).to_double() / 65536.0)
}

///|
fn colr_parse_cpal(bytes : Bytes, off : Int) -> Array[Array[Color]] {
  let out : Array[Array[Color]] = []
  if off < 0 || off + 12 > bytes.length() {
    return out
  }
  let num_entries = be_u16(bytes, off + 2)
  let num_palettes = be_u16(bytes, off + 4)
  let records_off = off + be_u32(bytes, off + 8).reinterpret_as_int()
  for p = 0; p < num_palettes; p = p + 1 {
    let idx_off = off + 12 + p * 2
    if idx_off + 2 > bytes.length() {
      break
    }
    let start = be_u16(bytes, idx_off)
    let entries : Array[Color] = []
    for e = 0; e < num_entries; e = e + 1 {
      let r = records_off + (start + e) * 4
      if r + 4 > bytes.length() {
        break
      }
      // CPAL ColorRecord is BGRA.
      let bb = bytes[r].to_int()
      let gg = bytes[r + 1].to_int()
      let rr = bytes[r + 2].to_int()
      let aa = bytes[r + 3].to_int()
      entries.push(Color::from_rgba8(rr, gg, bb, a=aa))
    }
    out.push(entries)
  }
  out
}

///|
fn ColrData::parse(bytes : Bytes, base : Int, cpal_off : Int) -> ColrData? {
  if base + 14 > bytes.length() {
    return None
  }
  let version = be_u16(bytes, base)
  let palettes = colr_parse_cpal(bytes, cpal_off)
  let num_base_records = be_u16(bytes, base + 2)
  let base_records = base + be_u32(bytes, base + 4).reinterpret_as_int()
  let layer_records = base + be_u32(bytes, base + 8).reinterpret_as_int()
  let mut base_paint_list = -1
  let mut num_base_paints = 0
  let mut layer_list = -1
  if version >= 1 && base + 34 <= bytes.length() {
    // COLRv1 header: baseGlyphPaintListOffset @14, layerListOffset @18,
    // clipListOffset @22, varIndexMapOffset @26, varStoreOffset @30. The paint
    // record count is the first u32 of the BaseGlyphPaintList itself.
    base_paint_list = base + be_u32(bytes, base + 14).reinterpret_as_int()
    layer_list = base + be_u32(bytes, base + 18).reinterpret_as_int()
    if base_paint_list + 4 <= bytes.length() {
      num_base_paints = be_u32(bytes, base_paint_list).reinterpret_as_int()
    }
  }
  Some({
    bytes,
    base,
    version,
    palettes,
    base_records,
    num_base_records,
    layer_records,
    base_paint_list,
    num_base_paints,
    layer_list,
  })
}

///|
fn ColrData::palette_color(
  self : ColrData,
  palette_index : Int,
  entry : Int,
  alpha : Float,
  foreground : Color,
) -> Color {
  // 0xFFFF is the special "foreground" palette entry.
  if entry == 0xFFFF {
    return Color::rgba(foreground.r, foreground.g, foreground.b, foreground.a * alpha)
  }
  let pal = if palette_index < self.palettes.length() {
    self.palettes[palette_index]
  } else if self.palettes.length() > 0 {
    self.palettes[0]
  } else {
    return Color::rgba(foreground.r, foreground.g, foreground.b, foreground.a * alpha)
  }
  if entry < pal.length() {
    let c = pal[entry]
    Color::rgba(c.r, c.g, c.b, c.a * alpha)
  } else {
    Color::rgba(foreground.r, foreground.g, foreground.b, foreground.a * alpha)
  }
}

///|
// Binary search the v0 BaseGlyphRecord array (sorted by gid).
fn ColrData::find_base_record(self : ColrData, gid : Int) -> Int? {
  let b = self.bytes
  let mut lo = 0
  let mut hi = self.num_base_records - 1
  while lo <= hi {
    let mid = (lo + hi) / 2
    let rec = self.base_records + mid * 6
    if rec + 6 > b.length() {
      return None
    }
    let g = be_u16(b, rec)
    if gid < g {
      hi = mid - 1
    } else if gid > g {
      lo = mid + 1
    } else {
      return Some(rec)
    }
  }
  None
}

///|
fn ColrData::find_base_paint(self : ColrData, gid : Int) -> Int? {
  let b = self.bytes
  let mut lo = 0
  let mut hi = self.num_base_paints - 1
  while lo <= hi {
    let mid = (lo + hi) / 2
    let rec = self.base_paint_list + 4 + mid * 6
    if rec + 6 > b.length() {
      return None
    }
    let g = be_u16(b, rec)
    if gid < g {
      hi = mid - 1
    } else if gid > g {
      lo = mid + 1
    } else {
      return Some(self.base + be_u32(b, rec + 2).reinterpret_as_int())
    }
  }
  None
}

///|
fn ColrData::has_glyph(self : ColrData, gid : Int) -> Bool {
  if self.version >= 1 {
    self.find_base_paint(gid) is Some(_) || self.find_base_record(gid) is Some(_)
  } else {
    self.find_base_record(gid) is Some(_)
  }
}

///|
// Parse a ColorLine into gradient stops + tile mode.
fn ColrData::color_line(
  self : ColrData,
  off : Int,
  palette_index : Int,
  foreground : Color,
) -> (Array[GradientStop], TileMode) {
  let b = self.bytes
  let stops : Array[GradientStop] = []
  if off < 0 || off + 3 > b.length() {
    return (stops, TileMode::Clamp)
  }
  let ext_mode = b[off].to_int()
  let tile = match ext_mode {
    1 => TileMode::Repeat
    2 => TileMode::Mirror
    _ => TileMode::Clamp
  }
  let n = be_u16(b, off + 1)
  for i = 0; i < n; i = i + 1 {
    let rec = off + 3 + i * 6
    if rec + 6 > b.length() {
      break
    }
    let stop_off = colr_f2dot14(b, rec)
    let entry = be_u16(b, rec + 2)
    let alpha = colr_f2dot14(b, rec + 4)
    let c = self.palette_color(palette_index, entry, alpha, foreground)
    stops.push(GradientStop::new(stop_off, c))
  }
  (stops, tile)
}

///|
// Translate a fill paint (solid / gradient) into a native Paint.
fn ColrData::fill_paint(
  self : ColrData,
  font : FontFace,
  off : Int,
  palette_index : Int,
  foreground : Color,
) -> Paint? {
  let b = self.bytes
  if off < 0 || off >= b.length() {
    return None
  }
  let fmt = b[off].to_int()
  match fmt {
    2 | 3 => {
      let entry = be_u16(b, off + 1)
      let alpha = colr_f2dot14(b, off + 3)
      Some(Paint::fill(self.palette_color(palette_index, entry, alpha, foreground)))
    }
    4 | 5 => {
      let cl = self.base + colr_u24(b, off + 1)
      let (stops, tile) = self.color_line(cl, palette_index, foreground)
      let x0 = Float::from_int(be_i16(b, off + 4))
      let y0 = Float::from_int(be_i16(b, off + 6))
      let x1 = Float::from_int(be_i16(b, off + 8))
      let y1 = Float::from_int(be_i16(b, off + 10))
      Some(Paint::new(shader=Shader2D::LinearGradient(
        Point::new(x0, y0),
        Point::new(x1, y1),
        stops,
        tile,
      )))
    }
    6 | 7 => {
      let cl = self.base + colr_u24(b, off + 1)
      let (stops, tile) = self.color_line(cl, palette_index, foreground)
      let x0 = Float::from_int(be_i16(b, off + 4))
      let y0 = Float::from_int(be_i16(b, off + 6))
      let r0 = Float::from_int(be_i16(b, off + 8))
      let x1 = Float::from_int(be_i16(b, off + 10))
      let y1 = Float::from_int(be_i16(b, off + 12))
      let r1 = Float::from_int(be_i16(b, off + 14))
      Some(Paint::new(shader=Shader2D::TwoPointConicalGradient(
        Point::new(x0, y0),
        r0,
        Point::new(x1, y1),
        r1,
        stops,
        tile,
        None,
      )))
    }
    8 | 9 => {
      let cl = self.base + colr_u24(b, off + 1)
      let (stops, tile) = self.color_line(cl, palette_index, foreground)
      let cx = Float::from_int(be_i16(b, off + 4))
      let cy = Float::from_int(be_i16(b, off + 6))
      let start = colr_f2dot14(b, off + 8) * (360.0 : Float)
      let end = colr_f2dot14(b, off + 10) * (360.0 : Float)
      Some(Paint::new(shader=Shader2D::SweepGradient(
        Point::new(cx, cy),
        start,
        end,
        stops,
        tile,
      )))
    }
    _ => None
  }
}

///|
fn colr_blend_mode(mode : Int) -> BlendMode2D {
  match mode {
    1 => BlendMode2D::Multiply
    2 => BlendMode2D::Screen
    3 => BlendMode2D::Overlay
    4 => BlendMode2D::Darken
    5 => BlendMode2D::Lighten
    6 => BlendMode2D::ColorDodge
    7 => BlendMode2D::ColorBurn
    8 => BlendMode2D::HardLight
    9 => BlendMode2D::SoftLight
    10 => BlendMode2D::Difference
    11 => BlendMode2D::Exclusion
    12 => BlendMode2D::Hue
    13 => BlendMode2D::Saturation
    14 => BlendMode2D::Color
    15 => BlendMode2D::Luminosity
    _ => BlendMode2D::SrcOver
  }
}

///|
// Recursively render a COLRv1 paint tree onto the canvas (font-unit space).
fn ColrData::render_paint(
  self : ColrData,
  canvas : Canvas,
  font : FontFace,
  off : Int,
  palette_index : Int,
  foreground : Color,
  depth : Int,
) -> Unit {
  if depth > 16 || off < 0 || off >= self.bytes.length() {
    return
  }
  let b = self.bytes
  let fmt = b[off].to_int()
  match fmt {
    1 => {
      // PaintColrLayers
      let n = b[off + 1].to_int()
      let first = be_u32(b, off + 2).reinterpret_as_int()
      if self.layer_list < 0 {
        return
      }
      for i = 0; i < n; i = i + 1 {
        let lo = self.layer_list + 4 + (first + i) * 4
        if lo + 4 > b.length() {
          break
        }
        let poff = self.base + be_u32(b, lo).reinterpret_as_int()
        self.render_paint(canvas, font, poff, palette_index, foreground, depth + 1)
      }
    }
    10 => {
      // PaintGlyph: fill a glyph outline with the child paint.
      let child = self.base + colr_u24(b, off + 1)
      let gid = be_u16(b, off + 4)
      match self.fill_paint(font, child, palette_index, foreground) {
        Some(paint) =>
          match font.glyph_path_units(gid) {
            Some(path) => canvas.draw_path(path, paint)
            None => ()
          }
        None => ()
      }
    }
    11 => {
      // PaintColrGlyph: reference another base glyph's paint tree.
      let gid = be_u16(b, off + 1)
      match self.find_base_paint(gid) {
        Some(poff) => self.render_paint(canvas, font, poff, palette_index, foreground, depth + 1)
        None => ()
      }
    }
    12 | 13 => {
      // PaintTransform
      let child = self.base + colr_u24(b, off + 1)
      let toff = self.base + colr_u24(b, off + 4)
      if toff + 24 <= b.length() {
        let xx = colr_f16dot16(b, toff)
        let yx = colr_f16dot16(b, toff + 4)
        let xy = colr_f16dot16(b, toff + 8)
        let yy = colr_f16dot16(b, toff + 12)
        let dx = colr_f16dot16(b, toff + 16)
        let dy = colr_f16dot16(b, toff + 20)
        let _ = canvas.save()
        canvas.concat(Matrix3::affine(xx, xy, dx, yx, yy, dy))
        self.render_paint(canvas, font, child, palette_index, foreground, depth + 1)
        canvas.restore()
      }
    }
    14 | 15 => {
      // PaintTranslate
      let child = self.base + colr_u24(b, off + 1)
      let dx = Float::from_int(be_i16(b, off + 4))
      let dy = Float::from_int(be_i16(b, off + 6))
      let _ = canvas.save()
      canvas.translate(dx, dy)
      self.render_paint(canvas, font, child, palette_index, foreground, depth + 1)
      canvas.restore()
    }
    16 | 17 => {
      // PaintScale
      let child = self.base + colr_u24(b, off + 1)
      let sx = colr_f16dot16(b, off + 4)
      let sy = colr_f16dot16(b, off + 8)
      let _ = canvas.save()
      canvas.scale(sx, sy)
      self.render_paint(canvas, font, child, palette_index, foreground, depth + 1)
      canvas.restore()
    }
    24 | 25 => {
      // PaintRotate (angle in turns -> radians)
      let child = self.base + colr_u24(b, off + 1)
      let angle = colr_f2dot14(b, off + 4) * (360.0 : Float) * (0.017453292519943295 : Float)
      let _ = canvas.save()
      canvas.rotate(angle)
      self.render_paint(canvas, font, child, palette_index, foreground, depth + 1)
      canvas.restore()
    }
    32 => {
      // PaintComposite: backdrop then source under a blend mode.
      let source = self.base + colr_u24(b, off + 1)
      let mode = b[off + 4].to_int()
      let backdrop = self.base + colr_u24(b, off + 5)
      self.render_paint(canvas, font, backdrop, palette_index, foreground, depth + 1)
      let _ = canvas.save_layer(paint=Paint::new(blend_mode=colr_blend_mode(mode)))
      self.render_paint(canvas, font, source, palette_index, foreground, depth + 1)
      canvas.restore()
    }
    _ => {
      // A bare fill paint at the tree root: nothing to clip it to.
      ()
    }
  }
}

///|
// Cheap COLR membership test (no reverse-cmap scan) for the renderer hot path.
pub fn FontFace::is_colr_glyph(self : FontFace, gid : Int) -> Bool {
  match self.colr {
    Some(c) => c.has_glyph(gid)
    None => false
  }
}

///|
// Render a color glyph's vector layers onto `canvas` at the current origin.
// Returns true when a COLR definition was found and drawn.
pub fn FontFace::render_colr_glyph(
  self : FontFace,
  canvas : Canvas,
  gid : Int,
  size_px : Float,
  foreground : Color,
  palette_index? : Int = 0,
) -> Bool {
  let colr = match self.colr {
    Some(c) => c
    None => return false
  }
  let t = match self.ttf {
    Some(t) => t
    None => return false
  }
  if !colr.has_glyph(gid) {
    return false
  }
  let s = size_px / Float::from_int(t.units_per_em)
  let _ = canvas.save()
  canvas.concat(Matrix3::scale(s, -s))
  if colr.version >= 1 {
    match colr.find_base_paint(gid) {
      Some(off) => colr.render_paint(canvas, self, off, palette_index, foreground, 0)
      None => ()
    }
  } else {
    match colr.find_base_record(gid) {
      Some(rec) => {
        let b = colr.bytes
        let first = be_u16(b, rec + 2)
        let n = be_u16(b, rec + 4)
        for i = 0; i < n; i = i + 1 {
          let lr = colr.layer_records + (first + i) * 4
          if lr + 4 > b.length() {
            break
          }
          let lgid = be_u16(b, lr)
          let entry = be_u16(b, lr + 2)
          let color = colr.palette_color(palette_index, entry, (1.0 : Float), foreground)
          match self.glyph_path_units(lgid) {
            Some(path) => canvas.draw_path(path, Paint::fill(color))
            None => ()
          }
        }
      }
      None => ()
    }
  }
  canvas.restore()
  true
}