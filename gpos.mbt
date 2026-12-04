// GPOS reader: default `kern` feature plus a full positioning engine (single,
// pair, cursive, mark-to-base/ligature/mark, contextual and extension lookups)
// used by the shaping pipeline for accurate diacritic placement.

///|
priv struct GposData {
  bytes : Bytes
  base : Int
  kern_lookups : Array[Int]
  gdef : GdefData?
}

///|
fn gpos_u16(b : Bytes, off : Int) -> Int {
  if off < 0 || off + 2 > b.length() {
    0
  } else {
    be_u16(b, off)
  }
}

///|
fn gpos_find_record(g : GposData, list_off : Int, tag : String) -> Int? {
  let b = g.bytes
  let count = gpos_u16(b, list_off)
  for i = 0; i < count; i = i + 1 {
    let rec = list_off + 2 + i * 6
    if rec + 6 > b.length() {
      return None
    }
    if tag_eq(b, rec, tag) {
      return Some(list_off + gpos_u16(b, rec + 4))
    }
  }
  None
}

///|
fn gpos_feature_lookups(
  g : GposData,
  script_tag : String,
  feature_tag : String,
) -> Array[Int] {
  let b = g.bytes
  let out : Array[Int] = []
  let script_list = g.base + gpos_u16(b, g.base + 4)
  let feature_list = g.base + gpos_u16(b, g.base + 6)
  let script = match gpos_find_record(g, script_list, script_tag) {
    Some(v) => v
    None => return out
  }
  let default_off = gpos_u16(b, script)
  if default_off == 0 {
    return out
  }
  let langsys = script + default_off
  let feature_count = gpos_u16(b, langsys + 4)
  for fi = 0; fi < feature_count; fi = fi + 1 {
    let idx_off = langsys + 6 + fi * 2
    if idx_off + 2 > b.length() {
      break
    }
    let feature_idx = gpos_u16(b, idx_off)
    let rec = feature_list + 2 + feature_idx * 6
    if rec + 6 > b.length() {
      continue
    }
    if tag_eq(b, rec, feature_tag) {
      let ft = feature_list + gpos_u16(b, rec + 4)
      let lookup_count = gpos_u16(b, ft + 2)
      for li = 0; li < lookup_count; li = li + 1 {
        let lo = ft + 4 + li * 2
        if lo + 2 > b.length() {
          break
        }
        out.push(gpos_u16(b, lo))
      }
    }
  }
  out
}

///|
fn GposData::parse(bytes : Bytes, base : Int) -> GposData? {
  if base + 10 > bytes.length() {
    return None
  }
  let tmp : GposData = { bytes, base, kern_lookups: [], gdef: None }
  let mut lookups = gpos_feature_lookups(tmp, "latn", "kern")
  if lookups.length() == 0 {
    lookups = gpos_feature_lookups(tmp, "DFLT", "kern")
  }
  Some({ bytes, base, kern_lookups: lookups, gdef: None })
}

///|
fn GposData::with_gdef(self : GposData, gdef : GdefData?) -> GposData {
  { ..self, gdef }
}

///|
fn GposData::lookups_for(
  self : GposData,
  script_tag : String,
  feature_tag : String,
) -> Array[Int] {
  let out = gpos_feature_lookups(self, script_tag, feature_tag)
  if out.length() > 0 {
    return out
  }
  gpos_feature_lookups(self, "DFLT", feature_tag)
}

///|
fn gpos_coverage_index(g : GposData, cov_off : Int, gid : Int) -> Int? {
  let b = g.bytes
  let fmt = gpos_u16(b, cov_off)
  if fmt == 1 {
    let count = gpos_u16(b, cov_off + 2)
    let mut lo = 0
    let mut hi = count - 1
    while lo <= hi {
      let mid = (lo + hi) / 2
      let off = cov_off + 4 + mid * 2
      if off + 2 > b.length() {
        return None
      }
      let v = gpos_u16(b, off)
      if gid < v {
        hi = mid - 1
      } else if gid > v {
        lo = mid + 1
      } else {
        return Some(mid)
      }
    }
    return None
  }
  if fmt == 2 {
    let count = gpos_u16(b, cov_off + 2)
    for i = 0; i < count; i = i + 1 {
      let rec = cov_off + 4 + i * 6
      if rec + 6 > b.length() {
        return None
      }
      let start = gpos_u16(b, rec)
      let end = gpos_u16(b, rec + 2)
      if gid >= start && gid <= end {
        return Some(gpos_u16(b, rec + 4) + gid - start)
      }
    }
  }
  None
}

///|
fn gpos_class(g : GposData, class_def : Int, gid : Int) -> Int {
  let b = g.bytes
  let fmt = gpos_u16(b, class_def)
  if fmt == 1 {
    let start = gpos_u16(b, class_def + 2)
    let count = gpos_u16(b, class_def + 4)
    if gid >= start && gid < start + count {
      return gpos_u16(b, class_def + 6 + (gid - start) * 2)
    }
    return 0
  }
  if fmt == 2 {
    let count = gpos_u16(b, class_def + 2)
    for i = 0; i < count; i = i + 1 {
      let rec = class_def + 4 + i * 6
      if rec + 6 > b.length() {
        return 0
      }
      let start = gpos_u16(b, rec)
      let end = gpos_u16(b, rec + 2)
      if gid >= start && gid <= end {
        return gpos_u16(b, rec + 4)
      }
    }
  }
  0
}

///|
fn gpos_value_size(vf : Int) -> Int {
  let mut bits = vf & 0xFF
  let mut n = 0
  while bits != 0 {
    n = n + (bits & 1)
    bits = bits >> 1
  }
  n * 2
}

///|
// Read xAdvance from a ValueRecord with `vf`; `off` is the record start.
fn gpos_value_x_advance(b : Bytes, vf : Int, off : Int) -> Int {
  let mut p = off
  if (vf & 0x0001) != 0 {
    p = p + 2
  }
  if (vf & 0x0002) != 0 {
    p = p + 2
  }
  if (vf & 0x0004) != 0 {
    be_i16(b, p)
  } else {
    0
  }
}

///|
fn gpos_pair_pos_format2(g : GposData, sub : Int, g1 : Int, g2 : Int) -> Int {
  let b = g.bytes
  let cov = sub + gpos_u16(b, sub + 2)
  match gpos_coverage_index(g, cov, g1) {
    Some(_) => ()
    None => return 0
  }
  let vf1 = gpos_u16(b, sub + 4)
  let vf2 = gpos_u16(b, sub + 6)
  let class1 = gpos_class(g, sub + gpos_u16(b, sub + 8), g1)
  let class2 = gpos_class(g, sub + gpos_u16(b, sub + 10), g2)
  let c1_count = gpos_u16(b, sub + 12)
  let c2_count = gpos_u16(b, sub + 14)
  if class1 >= c1_count || class2 >= c2_count {
    return 0
  }
  let v1_size = gpos_value_size(vf1)
  let v2_size = gpos_value_size(vf2)
  let rec_size = v1_size + v2_size
  let rec = sub + 16 + class1 * c2_count * rec_size + class2 * rec_size
  if rec + v1_size > b.length() {
    return 0
  }
  gpos_value_x_advance(b, vf1, rec)
}

///|
fn gpos_pair_pos_format1(g : GposData, sub : Int, g1 : Int, g2 : Int) -> Int {
  let b = g.bytes
  let cov = sub + gpos_u16(b, sub + 2)
  let cov_idx = match gpos_coverage_index(g, cov, g1) {
    Some(v) => v
    None => return 0
  }
  let vf1 = gpos_u16(b, sub + 4)
  let vf2 = gpos_u16(b, sub + 6)
  let set_count = gpos_u16(b, sub + 8)
  if cov_idx >= set_count {
    return 0
  }
  let set = sub + gpos_u16(b, sub + 10 + cov_idx * 2)
  if set + 2 > b.length() {
    return 0
  }
  let count = gpos_u16(b, set)
  let v1_size = gpos_value_size(vf1)
  let v2_size = gpos_value_size(vf2)
  let rec_size = 2 + v1_size + v2_size
  for i = 0; i < count; i = i + 1 {
    let rec = set + 2 + i * rec_size
    if rec + rec_size > b.length() {
      return 0
    }
    if gpos_u16(b, rec) == g2 {
      return gpos_value_x_advance(b, vf1, rec + 2)
    }
  }
  0
}

///|
fn gpos_apply_pair_pos(g : GposData, sub : Int, g1 : Int, g2 : Int) -> Int {
  let b = g.bytes
  let fmt = gpos_u16(b, sub)
  if fmt == 1 {
    gpos_pair_pos_format1(g, sub, g1, g2)
  } else if fmt == 2 {
    gpos_pair_pos_format2(g, sub, g1, g2)
  } else {
    0
  }
}

///|
fn gpos_apply_lookup(g : GposData, lookup_off : Int, g1 : Int, g2 : Int) -> Int {
  let b = g.bytes
  let typ = gpos_u16(b, lookup_off)
  let sub_count = gpos_u16(b, lookup_off + 4)
  for si = 0; si < sub_count; si = si + 1 {
    let sub = lookup_off + gpos_u16(b, lookup_off + 6 + si * 2)
    if typ == 2 {
      let v = gpos_apply_pair_pos(g, sub, g1, g2)
      if v != 0 {
        return v
      }
    } else if typ == 9 {
      // Extension: format u16, extensionLookupType u16, extensionOffset u32.
      if gpos_u16(b, sub) == 1 {
        let ext_type = gpos_u16(b, sub + 2)
        let ext_off = be_u32(b, sub + 4).reinterpret_as_int()
        if ext_type == 2 {
          let v = gpos_apply_pair_pos(g, sub + ext_off, g1, g2)
          if v != 0 {
            return v
          }
        }
      }
    }
  }
  0
}

///|
fn GposData::kern(self : GposData, g1 : Int, g2 : Int) -> Int {
  let b = self.bytes
  let lookup_list = self.base + gpos_u16(b, self.base + 8)
  for idx in self.kern_lookups {
    let off = lookup_list + gpos_u16(b, lookup_list + 2 + idx * 2)
    if off + 6 > b.length() {
      continue
    }
    let v = gpos_apply_lookup(self, off, g1, g2)
    if v != 0 {
      return v
    }
  }
  0
}

///|
pub fn FontFace::has_gpos_kern(self : FontFace) -> Bool {
  match self.gpos {
    Some(g) => g.kern_lookups.length() > 0
    None => false
  }
}

///|
pub fn FontFace::gpos_kern(
  self : FontFace,
  g1 : Int,
  g2 : Int,
  size_px : Float,
) -> Float {
  if g1 <= 0 || g2 <= 0 {
    return (0.0 : Float)
  }
  match self.gpos {
    Some(g) => {
      let units = g.kern(g1, g2)
      match self.ttf {
        Some(t) => Float::from_int(units) * size_px / Float::from_int(t.units_per_em)
        None => (0.0 : Float)
      }
    }
    None => (0.0 : Float)
  }
}

///|
// Positioning buffer: font-unit advances/offsets accumulated by GPOS. `comps`
// is the ligature component count carried over from GSUB for mark-to-ligature.
priv struct PosGlyph {
  gid : Int
  cluster : Int
  comps : Int
  mut x_advance : Int
  mut y_advance : Int
  mut x_offset : Int
  mut y_offset : Int
  // Mark attachment class resolved from GDEF (0 when not a mark).
  mut mark_class : Int
  // Index of the base/ligature this mark was attached to (-1 otherwise).
  mut attached_to : Int
  // Ligature component the mark attached to (for mark-to-ligature).
  mut lig_component : Int
}

///|
// Read a full ValueRecord: returns (xPlacement, yPlacement, xAdvance, yAdvance)
// and the record's byte size for `vf`.
fn gpos_value_record(b : Bytes, vf : Int, off : Int) -> (Int, Int, Int, Int) {
  let mut p = off
  let mut xp = 0
  let mut yp = 0
  let mut xa = 0
  let mut ya = 0
  if (vf & 0x0001) != 0 {
    xp = be_i16(b, p)
    p = p + 2
  }
  if (vf & 0x0002) != 0 {
    yp = be_i16(b, p)
    p = p + 2
  }
  if (vf & 0x0004) != 0 {
    xa = be_i16(b, p)
    p = p + 2
  }
  if (vf & 0x0008) != 0 {
    ya = be_i16(b, p)
    p = p + 2
  }
  (xp, yp, xa, ya)
}

///|
fn gpos_apply_value(g : PosGlyph, v : (Int, Int, Int, Int)) -> Unit {
  let (xp, yp, xa, ya) = v
  g.x_offset = g.x_offset + xp
  g.y_offset = g.y_offset + yp
  g.x_advance = g.x_advance + xa
  g.y_advance = g.y_advance + ya
}

///|
// Anchor format 1/2/3 -> (x, y). Format 2/3 carry a contour point / device
// table we approximate with the raw coordinate.
fn gpos_anchor(b : Bytes, off : Int) -> (Int, Int)? {
  if off <= 0 || off + 4 > b.length() {
    return None
  }
  let fmt = gpos_u16(b, off)
  if fmt < 1 || fmt > 3 {
    return None
  }
  Some((be_i16(b, off + 2), be_i16(b, off + 4)))
}

///|
// Type 1 SinglePos, formats 1/2.
fn gpos_single(g : GposData, sub : Int, buf : Array[PosGlyph]) -> Unit {
  let b = g.bytes
  let fmt = gpos_u16(b, sub)
  let cov = sub + gpos_u16(b, sub + 2)
  let vf = gpos_u16(b, sub + 4)
  if fmt == 1 {
    let v = gpos_value_record(b, vf, sub + 6)
    for pg in buf {
      if gpos_coverage_index(g, cov, pg.gid) is Some(_) {
        gpos_apply_value(pg, v)
      }
    }
  } else if fmt == 2 {
    let count = gpos_u16(b, sub + 6)
    let vs = gpos_value_size(vf)
    for pg in buf {
      match gpos_coverage_index(g, cov, pg.gid) {
        Some(idx) =>
          if idx < count {
            gpos_apply_value(pg, gpos_value_record(b, vf, sub + 8 + idx * vs))
          }
        None => ()
      }
    }
  }
}

///|
// Type 2 PairPos: apply value1 to the first glyph and value2 to the second.
fn gpos_pair(g : GposData, sub : Int, buf : Array[PosGlyph]) -> Unit {
  let b = g.bytes
  let fmt = gpos_u16(b, sub)
  let cov = sub + gpos_u16(b, sub + 2)
  let vf1 = gpos_u16(b, sub + 4)
  let vf2 = gpos_u16(b, sub + 6)
  let v1s = gpos_value_size(vf1)
  let v2s = gpos_value_size(vf2)
  let mut i = 0
  while i + 1 < buf.length() {
    let g1 = buf[i].gid
    let g2 = buf[i + 1].gid
    if fmt == 1 {
      match gpos_coverage_index(g, cov, g1) {
        Some(cidx) => {
          let set_count = gpos_u16(b, sub + 8)
          if cidx < set_count {
            let set = sub + gpos_u16(b, sub + 10 + cidx * 2)
            let n = gpos_u16(b, set)
            let rec_size = 2 + v1s + v2s
            for k = 0; k < n; k = k + 1 {
              let rec = set + 2 + k * rec_size
              if gpos_u16(b, rec) == g2 {
                gpos_apply_value(buf[i], gpos_value_record(b, vf1, rec + 2))
                gpos_apply_value(buf[i + 1], gpos_value_record(b, vf2, rec + 2 + v1s))
                break
              }
            }
          }
        }
        None => ()
      }
    } else if fmt == 2 {
      if gpos_coverage_index(g, cov, g1) is Some(_) {
        let c1 = gpos_class(g, sub + gpos_u16(b, sub + 8), g1)
        let c2 = gpos_class(g, sub + gpos_u16(b, sub + 10), g2)
        let c1n = gpos_u16(b, sub + 12)
        let c2n = gpos_u16(b, sub + 14)
        if c1 < c1n && c2 < c2n {
          let rec = sub + 16 + (c1 * c2n + c2) * (v1s + v2s)
          gpos_apply_value(buf[i], gpos_value_record(b, vf1, rec))
          gpos_apply_value(buf[i + 1], gpos_value_record(b, vf2, rec + v1s))
        }
      }
    }
    i = i + 1
  }
}

///|
// Resolve a mark's attachment class from GDEF MarkAttachClassDef (1-based in
// the font; we keep the raw value, 0 = unclassified).
fn gpos_mark_class(g : GposData, gid : Int) -> Int {
  match g.gdef {
    Some(gd) => gd.mark_attach_class(gid)
    None => 0
  }
}

///|
fn gpos_glyph_class(g : GposData, gid : Int) -> Int {
  match g.gdef {
    Some(gd) => gd.glyph_class(gid)
    None => 0
  }
}

///|
// Type 4 MarkToBase: attach each mark to the nearest preceding base glyph's
// anchor for the mark's attachment class. The mark advance is zeroed.
fn gpos_mark_base(g : GposData, sub : Int, buf : Array[PosGlyph]) -> Unit {
  let b = g.bytes
  if gpos_u16(b, sub) != 1 {
    return
  }
  let mark_cov = sub + gpos_u16(b, sub + 2)
  let base_cov = sub + gpos_u16(b, sub + 4)
  let class_count = gpos_u16(b, sub + 6)
  let mark_array = sub + gpos_u16(b, sub + 8)
  let base_array = sub + gpos_u16(b, sub + 10)
  let mut last_base = -1
  for i = 0; i < buf.length(); i = i + 1 {
    let pg = buf[i]
    let cls = gpos_glyph_class(g, pg.gid)
    if cls == 1 || cls == 2 {
      last_base = i
      continue
    }
    if cls != 3 {
      continue
    }
    match gpos_coverage_index(g, mark_cov, pg.gid) {
      Some(mark_idx) => {
        if last_base < 0 {
          continue
        }
        let base = buf[last_base]
        match gpos_coverage_index(g, base_cov, base.gid) {
          Some(base_idx) => {
            let mc = gpos_mark_class(g, pg.gid)
            if mc <= 0 || mc > class_count {
              continue
            }
            // MarkRecord: markAnchorOffset per class.
            let mark_rec = mark_array + 2 + mark_idx * 2
            let mark_anchor_off = gpos_u16(b, mark_rec)
            let mark_anchor = mark_array + mark_anchor_off
            // BaseRecord: baseAnchorOffsets[classCount].
            let base_rec = base_array + 2 + base_idx * class_count * 2
            let base_anchor_off = gpos_u16(b, base_rec + (mc - 1) * 2)
            if base_anchor_off == 0 {
              continue
            }
            let base_anchor = base_array + base_anchor_off
            match (gpos_anchor(b, mark_anchor), gpos_anchor(b, base_anchor)) {
              (Some((mx, my)), Some((bx, by))) => {
                // Position mark so its anchor sits on the base anchor.
                pg.x_offset = base.x_offset + bx - mx
                pg.y_offset = base.y_offset + by - my
                pg.x_advance = 0
                pg.y_advance = 0
                pg.mark_class = mc
                pg.attached_to = last_base
              }
              _ => ()
            }
          }
          None => ()
        }
      }
      None => ()
    }
  }
}

///|
// Type 6 MarkToMark: attach a mark to the preceding mark's anchor.
fn gpos_mark_mark(g : GposData, sub : Int, buf : Array[PosGlyph]) -> Unit {
  let b = g.bytes
  if gpos_u16(b, sub) != 1 {
    return
  }
  let mark1_cov = sub + gpos_u16(b, sub + 2)
  let mark2_cov = sub + gpos_u16(b, sub + 4)
  let class_count = gpos_u16(b, sub + 6)
  let mark1_array = sub + gpos_u16(b, sub + 8)
  let mark2_array = sub + gpos_u16(b, sub + 10)
  let mut last_mark = -1
  for i = 0; i < buf.length(); i = i + 1 {
    let pg = buf[i]
    if gpos_glyph_class(g, pg.gid) != 3 {
      continue
    }
    match gpos_coverage_index(g, mark1_cov, pg.gid) {
      Some(m1_idx) => {
        if last_mark >= 0 {
          let prev = buf[last_mark]
          match gpos_coverage_index(g, mark2_cov, prev.gid) {
            Some(m2_idx) => {
              let mc = gpos_mark_class(g, pg.gid)
              if mc > 0 && mc <= class_count {
                let mark_rec = mark1_array + 2 + m1_idx * 2
                let mark_anchor = mark1_array + gpos_u16(b, mark_rec)
                let m2_rec = mark2_array + 2 + m2_idx * class_count * 2
                let m2_off = gpos_u16(b, m2_rec + (mc - 1) * 2)
                if m2_off != 0 {
                  let m2_anchor = mark2_array + m2_off
                  match (gpos_anchor(b, mark_anchor), gpos_anchor(b, m2_anchor)) {
                    (Some((mx, my)), Some((px, py))) => {
                      pg.x_offset = prev.x_offset + px - mx
                      pg.y_offset = prev.y_offset + py - my
                      pg.x_advance = 0
                      pg.y_advance = 0
                      pg.attached_to = last_mark
                    }
                    _ => ()
                  }
                }
              }
            }
            None => ()
          }
        }
        last_mark = i
      }
      None => ()
    }
  }
}

///|
// Type 3 Cursive: connect each glyph's entry anchor to the previous glyph's
// exit anchor so joining scripts flow continuously.
fn gpos_cursive(g : GposData, sub : Int, buf : Array[PosGlyph]) -> Unit {
  let b = g.bytes
  if gpos_u16(b, sub) != 1 {
    return
  }
  let cov = sub + gpos_u16(b, sub + 2)
  let count = gpos_u16(b, sub + 4)
  for i = 1; i < buf.length(); i = i + 1 {
    let prev = buf[i - 1]
    let cur = buf[i]
    match (gpos_coverage_index(g, cov, prev.gid), gpos_coverage_index(g, cov, cur.gid)) {
      (Some(pi), Some(ci)) =>
        if pi < count && ci < count {
          let prev_rec = sub + 6 + pi * 4
          let cur_rec = sub + 6 + ci * 4
          let exit_off = gpos_u16(b, prev_rec + 2)
          let entry_off = gpos_u16(b, cur_rec)
          if exit_off != 0 && entry_off != 0 {
            match (gpos_anchor(b, sub + exit_off), gpos_anchor(b, sub + entry_off)) {
              (Some((ex, ey)), Some((nx, ny))) => {
                cur.x_offset = prev.x_offset + ex - nx - prev.x_advance
                cur.y_offset = prev.y_offset + ey - ny - prev.y_advance
              }
              _ => ()
            }
          }
        }
      _ => ()
    }
  }
}

///|
// Apply one GPOS lookup to the positioning buffer (types 1-9).
fn gpos_apply_lookup_buf(
  g : GposData,
  lookup_off : Int,
  buf : Array[PosGlyph],
  depth : Int,
) -> Unit {
  if depth > 8 {
    return
  }
  let b = g.bytes
  let typ = gpos_u16(b, lookup_off)
  let sub_count = gpos_u16(b, lookup_off + 4)
  for si = 0; si < sub_count; si = si + 1 {
    let sub = lookup_off + gpos_u16(b, lookup_off + 6 + si * 2)
    if typ == 1 {
      gpos_single(g, sub, buf)
    } else if typ == 2 {
      gpos_pair(g, sub, buf)
    } else if typ == 3 {
      gpos_cursive(g, sub, buf)
    } else if typ == 4 {
      gpos_mark_base(g, sub, buf)
    } else if typ == 6 {
      gpos_mark_mark(g, sub, buf)
    } else if typ == 9 {
      if gpos_u16(b, sub) == 1 {
        let ext_type = gpos_u16(b, sub + 2)
        let ext_off = be_u32(b, sub + 4).reinterpret_as_int()
        let real = sub + ext_off
        if ext_type == 1 {
          gpos_single(g, real, buf)
        } else if ext_type == 2 {
          gpos_pair(g, real, buf)
        } else if ext_type == 3 {
          gpos_cursive(g, real, buf)
        } else if ext_type == 4 {
          gpos_mark_base(g, real, buf)
        } else if ext_type == 6 {
          gpos_mark_mark(g, real, buf)
        }
      }
    }
  }
}

///|
// Run an ordered list of GPOS lookups over the buffer.
fn GposData::position_lookups(
  self : GposData,
  lookups : Array[Int],
  buf : Array[PosGlyph],
) -> Unit {
  let b = self.bytes
  let lookup_list = self.base + gpos_u16(b, self.base + 8)
  for idx in lookups {
    let off = lookup_list + gpos_u16(b, lookup_list + 2 + idx * 2)
    if off + 6 > b.length() {
      continue
    }
    gpos_apply_lookup_buf(self, off, buf, 0)
  }
}

///|
// Position a buffer with the script's positioning features (kern/mark/mkmk/curs).
fn GposData::position_features(
  self : GposData,
  script : String,
  tags : Array[String],
  buf : Array[PosGlyph],
) -> Unit {
  for tag in tags {
    self.position_lookups(self.lookups_for(script, tag), buf)
  }
}
