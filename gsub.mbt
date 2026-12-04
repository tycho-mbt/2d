// Minimal GSUB reader for the default `liga` feature.
//
// Supported lookups: type 4 (ligature substitution) with coverage formats 1/2
// and LigatureSubst format 1. Lookup flags and mark filtering are intentionally
// ignored; the target is Latin `fi`/`ff`/`fl` style ligatures. Arabic joining
// still uses the presentation-form path in shaping.mbt.

///|
priv struct GsubData {
  bytes : Bytes
  base : Int
  liga_lookups : Array[Int]
  arab_isol : Array[Int]
  arab_init : Array[Int]
  arab_medi : Array[Int]
  arab_fina : Array[Int]
  arab_rlig : Array[Int]
  deva_features : Map[String, Array[Int]]
  gdef : GdefData?
}

///|
fn gsub_u16(b : Bytes, off : Int) -> Int {
  if off < 0 || off + 2 > b.length() {
    0
  } else {
    be_u16(b, off)
  }
}

///|
fn gsub_find_record(
  g : GsubData,
  list_off : Int,
  tag : String,
) -> Int? {
  let b = g.bytes
  let count = gsub_u16(b, list_off)
  for i = 0; i < count; i = i + 1 {
    let rec = list_off + 2 + i * 6
    if rec + 6 > b.length() {
      return None
    }
    if tag_eq(b, rec, tag) {
      return Some(list_off + gsub_u16(b, rec + 4))
    }
  }
  None
}

///|
fn gsub_langsys(g : GsubData, script_off : Int) -> Int? {
  let b = g.bytes
  let default_off = gsub_u16(b, script_off)
  if default_off == 0 {
    return None
  }
  Some(script_off + default_off)
}

///|
fn gsub_feature_lookups(
  g : GsubData,
  script_tag : String,
  feature_tag : String,
) -> Array[Int] {
  let b = g.bytes
  let out : Array[Int] = []
  let script_list = g.base + gsub_u16(b, g.base + 4)
  let feature_list = g.base + gsub_u16(b, g.base + 6)
  let script = match gsub_find_record(g, script_list, script_tag) {
    Some(v) => v
    None => return out
  }
  let langsys = match gsub_langsys(g, script) {
    Some(v) => v
    None => return out
  }
  let feature_count = gsub_u16(b, langsys + 4)
  for fi = 0; fi < feature_count; fi = fi + 1 {
    let idx_off = langsys + 6 + fi * 2
    if idx_off + 2 > b.length() {
      break
    }
    let feature_idx = gsub_u16(b, idx_off)
    let rec = feature_list + 2 + feature_idx * 6
    if rec + 6 > b.length() {
      continue
    }
    if tag_eq(b, rec, feature_tag) {
      let ft = feature_list + gsub_u16(b, rec + 4)
      let lookup_count = gsub_u16(b, ft + 2)
      for li = 0; li < lookup_count; li = li + 1 {
        let lo = ft + 4 + li * 2
        if lo + 2 > b.length() {
          break
        }
        out.push(gsub_u16(b, lo))
      }
    }
  }
  out
}

///|
fn GsubData::parse(
  bytes : Bytes,
  base : Int,
  gdef : GdefData?,
) -> GsubData? {
  if base + 10 > bytes.length() {
    return None
  }
  let tmp : GsubData = {
    bytes,
    base,
    liga_lookups: [],
    arab_isol: [],
    arab_init: [],
    arab_medi: [],
    arab_fina: [],
    arab_rlig: [],
    deva_features: Map([]),
    gdef,
  }
  let mut lookups = gsub_feature_lookups(tmp, "latn", "liga")
  if lookups.length() == 0 {
    lookups = gsub_feature_lookups(tmp, "DFLT", "liga")
  }
  let deva_tags = [
    "akhn", "rphf", "blwf", "half", "cjct", "pres", "abvs", "blws", "psts",
    "haln", "nukt", "vatu",
  ]
  let deva_features : Map[String, Array[Int]] = Map([])
  for tag in deva_tags {
    deva_features[tag] = gsub_feature_lookups(tmp, "deva", tag)
  }
  Some({
    bytes,
    base,
    liga_lookups: lookups,
    arab_isol: gsub_feature_lookups(tmp, "arab", "isol"),
    arab_init: gsub_feature_lookups(tmp, "arab", "init"),
    arab_medi: gsub_feature_lookups(tmp, "arab", "medi"),
    arab_fina: gsub_feature_lookups(tmp, "arab", "fina"),
    arab_rlig: gsub_feature_lookups(tmp, "arab", "rlig"),
    deva_features,
    gdef,
  })
}

///|
fn gsub_coverage_index(
  g : GsubData,
  cov_off : Int,
  gid : Int,
) -> Int? {
  let b = g.bytes
  let fmt = gsub_u16(b, cov_off)
  if fmt == 1 {
    let count = gsub_u16(b, cov_off + 2)
    let mut lo = 0
    let mut hi = count - 1
    while lo <= hi {
      let mid = (lo + hi) / 2
      let off = cov_off + 4 + mid * 2
      if off + 2 > b.length() {
        return None
      }
      let v = gsub_u16(b, off)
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
    let count = gsub_u16(b, cov_off + 2)
    for i = 0; i < count; i = i + 1 {
      let rec = cov_off + 4 + i * 6
      if rec + 6 > b.length() {
        return None
      }
      let start = gsub_u16(b, rec)
      let end = gsub_u16(b, rec + 2)
      if gid >= start && gid <= end {
        return Some(gsub_u16(b, rec + 4) + gid - start)
      }
    }
  }
  None
}

///|
fn gsub_apply_lig_subtable(
  g : GsubData,
  sub : Int,
  input : Array[(Int, Int)],
) -> Array[(Int, Int)] {
  let b = g.bytes
  if gsub_u16(b, sub) != 1 {
    return input
  }
  let cov = sub + gsub_u16(b, sub + 2)
  let set_count = gsub_u16(b, sub + 4)
  let out : Array[(Int, Int)] = []
  let mut i = 0
  while i < input.length() {
    let first = input[i].0
    let mut matched = false
    match gsub_coverage_index(g, cov, first) {
      Some(cov_idx) =>
        if cov_idx < set_count {
          let set = sub + gsub_u16(b, sub + 6 + cov_idx * 2)
          let lig_count = gsub_u16(b, set)
          let mut best_glyph = 0
          let mut best_comps = 0
          for li = 0; li < lig_count; li = li + 1 {
            let lig = set + gsub_u16(b, set + 2 + li * 2)
            let lig_glyph = gsub_u16(b, lig)
            let comp_count = gsub_u16(b, lig + 2)
            if comp_count <= 0 || i + comp_count > input.length() {
              continue
            }
            let mut ok = true
            for k = 1; k < comp_count; k = k + 1 {
              let comp = gsub_u16(b, lig + 4 + (k - 1) * 2)
              if input[i + k].0 != comp {
                ok = false
                break
              }
            }
            if ok && comp_count > best_comps {
              best_glyph = lig_glyph
              best_comps = comp_count
            }
          }
          if best_comps > 0 {
            let mut total = 0
            for k = 0; k < best_comps; k = k + 1 {
              total = total + input[i + k].1
            }
            out.push((best_glyph, total))
            i = i + best_comps
            matched = true
          }
        }
      None => ()
    }
    if !matched {
      out.push(input[i])
      i = i + 1
    }
  }
  out
}

///|
fn gsub_apply_lookup(
  g : GsubData,
  lookup_off : Int,
  input : Array[(Int, Int)],
) -> Array[(Int, Int)] {
  let b = g.bytes
  if gsub_u16(b, lookup_off) != 4 {
    return input
  }
  let sub_count = gsub_u16(b, lookup_off + 4)
  let mut cur = input
  for si = 0; si < sub_count; si = si + 1 {
    let sub = lookup_off + gsub_u16(b, lookup_off + 6 + si * 2)
    cur = gsub_apply_lig_subtable(g, sub, cur)
  }
  cur
}

///|
fn gsub_apply_single_lookup(
  g : GsubData,
  lookup_off : Int,
  gid : Int,
) -> Int {
  let b = g.bytes
  if gsub_u16(b, lookup_off) != 1 {
    return gid
  }
  let sub_count = gsub_u16(b, lookup_off + 4)
  for si = 0; si < sub_count; si = si + 1 {
    let sub = lookup_off + gsub_u16(b, lookup_off + 6 + si * 2)
    let fmt = gsub_u16(b, sub)
    let cov = sub + gsub_u16(b, sub + 2)
    match gsub_coverage_index(g, cov, gid) {
      Some(idx) =>
        if fmt == 1 {
          return (gid + be_i16(b, sub + 4)) & 0xFFFF
        } else if fmt == 2 {
          let count = gsub_u16(b, sub + 4)
          if idx < count {
            return gsub_u16(b, sub + 6 + idx * 2)
          }
        }
      None => ()
    }
  }
  gid
}

///|
fn GsubData::substitute(
  self : GsubData,
  lookups : Array[Int],
  gid : Int,
) -> Int {
  let b = self.bytes
  let lookup_list = self.base + gsub_u16(b, self.base + 8)
  let mut cur = gid
  for idx in lookups {
    let off = lookup_list + gsub_u16(b, lookup_list + 2 + idx * 2)
    if off + 6 > b.length() {
      continue
    }
    cur = gsub_apply_single_lookup(self, off, cur)
  }
  cur
}

///|
// Map an Arabic base codepoint to its joining-form glyph id via GSUB.
// form: 0 isolated, 1 final, 2 initial, 3 medial.
pub fn FontFace::arabic_form_gid(
  self : FontFace,
  cp : Int,
  form : Int,
) -> Int? {
  let g = match self.gsub {
    Some(g) => g
    None => return None
  }
  let gid = self.glyph_id(cp)
  if gid <= 0 {
    return None
  }
  let lookups = if form == 1 {
    g.arab_fina
  } else if form == 2 {
    g.arab_init
  } else if form == 3 {
    g.arab_medi
  } else {
    g.arab_isol
  }
  let out = g.substitute(lookups, gid)
  if out != gid && out > 0 {
    Some(out)
  } else {
    None
  }
}

///|
fn gsub_lookup_flags(g : GsubData, lookup_off : Int) -> Int {
  gsub_u16(g.bytes, lookup_off + 2)
}

///|
fn gsub_glyph_ignored(
  g : GsubData,
  gid : Int,
  flags : Int,
  mark_set : Int,
) -> Bool {
  let gdef = match g.gdef {
    Some(v) => v
    None => return false
  }
  let cls = gdef.glyph_class(gid)
  if (flags & 0x0002) != 0 && cls == 1 {
    return true
  }
  if (flags & 0x0004) != 0 && cls == 2 {
    return true
  }
  if (flags & 0x0008) != 0 && cls == 3 {
    return true
  }
  if cls == 3 {
    let attach = (flags >> 8) & 0xFF
    if attach != 0 && gdef.mark_attach_class(gid) != attach {
      return true
    }
    if (flags & 0x0010) != 0 && mark_set >= 0 {
      if !gdef.in_mark_set(mark_set, gid) {
        return true
      }
    }
  }
  false
}

///|
fn gsub_mark_set(g : GsubData, lookup_off : Int) -> Int {
  let b = g.bytes
  if (gsub_lookup_flags(g, lookup_off) & 0x0010) == 0 {
    return -1
  }
  let sub_count = gsub_u16(b, lookup_off + 4)
  let pos = lookup_off + 6 + sub_count * 2
  if pos + 2 > b.length() {
    return -1
  }
  gsub_u16(b, pos)
}

///|
fn gsub_next_index(
  g : GsubData,
  input : Array[(Int, Int)],
  from : Int,
  flags : Int,
  mark_set : Int,
) -> Int? {
  let mut i = from
  while i < input.length() {
    if !gsub_glyph_ignored(g, input[i].0, flags, mark_set) {
      return Some(i)
    }
    i = i + 1
  }
  None
}

///|
fn gsub_prev_index(
  g : GsubData,
  input : Array[(Int, Int)],
  from : Int,
  flags : Int,
  mark_set : Int,
) -> Int? {
  let mut i = from
  while i >= 0 {
    if !gsub_glyph_ignored(g, input[i].0, flags, mark_set) {
      return Some(i)
    }
    i = i - 1
  }
  None
}

///|
fn gsub_cov_has(g : GsubData, cov : Int, gid : Int) -> Bool {
  match gsub_coverage_index(g, cov, gid) {
    Some(_) => true
    None => false
  }
}

///|
fn gsub_lig_match(
  g : GsubData,
  sub : Int,
  input : Array[(Int, Int)],
  pos : Int,
) -> (Int, Int, Int)? {
  let b = g.bytes
  if gsub_u16(b, sub) != 1 || pos >= input.length() {
    return None
  }
  let cov = sub + gsub_u16(b, sub + 2)
  let set_count = gsub_u16(b, sub + 4)
  let cov_idx = match gsub_coverage_index(g, cov, input[pos].0) {
    Some(v) => v
    None => return None
  }
  if cov_idx >= set_count {
    return None
  }
  let set = sub + gsub_u16(b, sub + 6 + cov_idx * 2)
  let lig_count = gsub_u16(b, set)
  let mut best_glyph = 0
  let mut best_match = 0
  let mut best_src = 0
  for li = 0; li < lig_count; li = li + 1 {
    let lig = set + gsub_u16(b, set + 2 + li * 2)
    let lig_glyph = gsub_u16(b, lig)
    let comp_count = gsub_u16(b, lig + 2)
    if comp_count <= 0 || pos + comp_count > input.length() {
      continue
    }
    let mut ok = true
    for k = 1; k < comp_count; k = k + 1 {
      if input[pos + k].0 != gsub_u16(b, lig + 4 + (k - 1) * 2) {
        ok = false
        break
      }
    }
    if ok && comp_count > best_match {
      best_glyph = lig_glyph
      best_match = comp_count
      let mut src = 0
      for k = 0; k < comp_count; k = k + 1 {
        src = src + input[pos + k].1
      }
      best_src = src
    }
  }
  if best_match > 0 {
    Some((best_glyph, best_match, best_src))
  } else {
    None
  }
}

///|
fn gsub_apply_lig_lookup_at(
  g : GsubData,
  lookup_off : Int,
  input : Array[(Int, Int)],
  pos : Int,
) -> Array[(Int, Int)] {
  let b = g.bytes
  let sub_count = gsub_u16(b, lookup_off + 4)
  for si = 0; si < sub_count; si = si + 1 {
    let sub = lookup_off + gsub_u16(b, lookup_off + 6 + si * 2)
    match gsub_lig_match(g, sub, input, pos) {
      Some((lig_gid, matched, src)) => {
        let out : Array[(Int, Int)] = []
        for k = 0; k < pos; k = k + 1 {
          out.push(input[k])
        }
        out.push((lig_gid, src))
        for k = pos + matched; k < input.length(); k = k + 1 {
          out.push(input[k])
        }
        return out
      }
      None => ()
    }
  }
  input
}

///|
fn gsub_apply_nested_at(
  g : GsubData,
  lookup_idx : Int,
  input : Array[(Int, Int)],
  pos : Int,
  depth : Int,
) -> Array[(Int, Int)] {
  if depth > 8 || pos < 0 || pos >= input.length() {
    return input
  }
  let b = g.bytes
  let lookup_list = g.base + gsub_u16(b, g.base + 8)
  let off = lookup_list + gsub_u16(b, lookup_list + 2 + lookup_idx * 2)
  let typ = gsub_u16(b, off)
  if typ == 1 {
    let (gid, comps) = input[pos]
    let out : Array[(Int, Int)] = []
    for k = 0; k < input.length(); k = k + 1 {
      if k == pos {
        out.push((gsub_apply_single_lookup(g, off, gid), comps))
      } else {
        out.push(input[k])
      }
    }
    return out
  }
  if typ == 4 {
    return gsub_apply_lig_lookup_at(g, off, input, pos)
  }
  input
}

///|
fn gsub_class_match(b : Bytes, cdef : Int, gid : Int, want : Int) -> Bool {
  want == 0 || gdef_class_value(b, cdef, gid) == want
}

///|
fn gsub_match_literal(
  g : GsubData,
  input : Array[(Int, Int)],
  start : Int,
  flags : Int,
  mark_set : Int,
  ids_off : Int,
  count : Int,
) -> Array[Int]? {
  let positions : Array[Int] = [start]
  let mut cursor = start
  for k = 0; k < count; k = k + 1 {
    match gsub_next_index(g, input, cursor + 1, flags, mark_set) {
      Some(p) =>
        if input[p].0 != gsub_u16(g.bytes, ids_off + k * 2) {
          return None
        } else {
          positions.push(p)
          cursor = p
        }
      None => return None
    }
  }
  Some(positions)
}

///|
fn gsub_match_classes(
  g : GsubData,
  input : Array[(Int, Int)],
  start : Int,
  flags : Int,
  mark_set : Int,
  cdef : Int,
  classes_off : Int,
  count : Int,
) -> Array[Int]? {
  let positions : Array[Int] = [start]
  let mut cursor = start
  for k = 0; k < count; k = k + 1 {
    match gsub_next_index(g, input, cursor + 1, flags, mark_set) {
      Some(p) =>
        if !gsub_class_match(
          g.bytes,
          cdef,
          input[p].0,
          gsub_u16(g.bytes, classes_off + k * 2),
        ) {
          return None
        } else {
          positions.push(p)
          cursor = p
        }
      None => return None
    }
  }
  Some(positions)
}

///|
fn gsub_apply_records_desc(
  g : GsubData,
  input : Array[(Int, Int)],
  positions : Array[Int],
  rec_at : Int,
  rec_count : Int,
  depth : Int,
) -> Array[(Int, Int)] {
  let b = g.bytes
  let mut cur = input
  let mut r = rec_count
  while r > 0 {
    r = r - 1
    let rec = rec_at + 2 + r * 4
    let seq = gsub_u16(b, rec)
    let lookup_idx = gsub_u16(b, rec + 2)
    if seq < positions.length() {
      cur = gsub_apply_nested_at(g, lookup_idx, cur, positions[seq], depth + 1)
    }
  }
  cur
}

///|
fn gsub_apply_chain1(
  g : GsubData,
  lookup_off : Int,
  sub : Int,
  input : Array[(Int, Int)],
  depth : Int,
) -> Array[(Int, Int)] {
  let b = g.bytes
  let flags = gsub_lookup_flags(g, lookup_off)
  let mark_set = gsub_mark_set(g, lookup_off)
  let cov = sub + gsub_u16(b, sub + 2)
  let set_count = gsub_u16(b, sub + 4)
  let mut cur = input
  let mut i = 0
  while i < cur.length() {
    let cov_idx = match gsub_coverage_index(g, cov, cur[i].0) {
      Some(v) => v
      None => {
        i = i + 1
        continue
      }
    }
    if cov_idx >= set_count {
      i = i + 1
      continue
    }
    let set = sub + gsub_u16(b, sub + 6 + cov_idx * 2)
    let rule_count = gsub_u16(b, set)
    let mut ri = 0
    while ri < rule_count {
      let rule = set + gsub_u16(b, set + 2 + ri * 2)
      let back_count = gsub_u16(b, rule)
      let back_ids = rule + 2
      let input_at = back_ids + back_count * 2
      let input_count = gsub_u16(b, input_at)
      let input_ids = input_at + 2
      let look_at = input_ids + (if input_count > 0 { (input_count - 1) * 2 } else { 0 })
      let look_count = gsub_u16(b, look_at)
      let look_ids = look_at + 2
      let rec_at = look_ids + look_count * 2
      if input_count <= 0 {
        ri = ri + 1
        continue
      }
      let mut ok = true
      let positions = if input_count > 1 {
        match gsub_match_literal(
          g,
          cur,
          i,
          flags,
          mark_set,
          input_ids,
          input_count - 1,
        ) {
          Some(v) => v
          None => {
            ok = false
            []
          }
        }
      } else {
        [i]
      }
      let mut bpos = i
      let mut bk = 0
      while ok && bk < back_count {
        match gsub_prev_index(g, cur, bpos - 1, flags, mark_set) {
          Some(p) =>
            if cur[p].0 != gsub_u16(b, back_ids + bk * 2) {
              ok = false
            } else {
              bpos = p
            }
          None => ok = false
        }
        bk = bk + 1
      }
      let mut lpos = if positions.length() > 0 {
        positions[positions.length() - 1]
      } else {
        i
      }
      let mut lk = 0
      while ok && lk < look_count {
        match gsub_next_index(g, cur, lpos + 1, flags, mark_set) {
          Some(p) =>
            if cur[p].0 != gsub_u16(b, look_ids + lk * 2) {
              ok = false
            } else {
              lpos = p
            }
          None => ok = false
        }
        lk = lk + 1
      }
      if ok {
        cur = gsub_apply_records_desc(g, cur, positions, rec_at, gsub_u16(b, rec_at), depth)
        ri = rule_count
      } else {
        ri = ri + 1
      }
    }
    i = i + 1
  }
  cur
}

///|
fn gsub_apply_chain2(
  g : GsubData,
  lookup_off : Int,
  sub : Int,
  input : Array[(Int, Int)],
  depth : Int,
) -> Array[(Int, Int)] {
  let b = g.bytes
  let flags = gsub_lookup_flags(g, lookup_off)
  let mark_set = gsub_mark_set(g, lookup_off)
  let cov = sub + gsub_u16(b, sub + 2)
  let back_cdef = sub + gsub_u16(b, sub + 4)
  let input_cdef = sub + gsub_u16(b, sub + 6)
  let look_cdef = sub + gsub_u16(b, sub + 8)
  let set_count = gsub_u16(b, sub + 10)
  let mut cur = input
  let mut i = 0
  while i < cur.length() {
    if !gsub_cov_has(g, cov, cur[i].0) {
      i = i + 1
      continue
    }
    let first_cls = gdef_class_value(b, input_cdef, cur[i].0)
    if first_cls >= set_count {
      i = i + 1
      continue
    }
    let set = sub + gsub_u16(b, sub + 12 + first_cls * 2)
    let rule_count = gsub_u16(b, set)
    let mut ri = 0
    while ri < rule_count {
      let rule = set + gsub_u16(b, set + 2 + ri * 2)
      let back_count = gsub_u16(b, rule)
      let back_cls = rule + 2
      let input_at = back_cls + back_count * 2
      let input_count = gsub_u16(b, input_at)
      let input_cls = input_at + 2
      let look_at = input_cls + (if input_count > 0 { (input_count - 1) * 2 } else { 0 })
      let look_count = gsub_u16(b, look_at)
      let look_cls = look_at + 2
      let rec_at = look_cls + look_count * 2
      if input_count <= 0 {
        ri = ri + 1
        continue
      }
      let mut ok = true
      let positions = if input_count > 1 {
        match gsub_match_classes(
          g,
          cur,
          i,
          flags,
          mark_set,
          input_cdef,
          input_cls,
          input_count - 1,
        ) {
          Some(v) => v
          None => {
            ok = false
            []
          }
        }
      } else {
        [i]
      }
      let mut bpos = i
      let mut bk = 0
      while ok && bk < back_count {
        match gsub_prev_index(g, cur, bpos - 1, flags, mark_set) {
          Some(p) =>
            if !gsub_class_match(
              b,
              back_cdef,
              cur[p].0,
              gsub_u16(b, back_cls + bk * 2),
            ) {
              ok = false
            } else {
              bpos = p
            }
          None => ok = false
        }
        bk = bk + 1
      }
      let mut lpos = if positions.length() > 0 {
        positions[positions.length() - 1]
      } else {
        i
      }
      let mut lk = 0
      while ok && lk < look_count {
        match gsub_next_index(g, cur, lpos + 1, flags, mark_set) {
          Some(p) =>
            if !gsub_class_match(
              b,
              look_cdef,
              cur[p].0,
              gsub_u16(b, look_cls + lk * 2),
            ) {
              ok = false
            } else {
              lpos = p
            }
          None => ok = false
        }
        lk = lk + 1
      }
      if ok {
        cur = gsub_apply_records_desc(g, cur, positions, rec_at, gsub_u16(b, rec_at), depth)
        ri = rule_count
      } else {
        ri = ri + 1
      }
    }
    i = i + 1
  }
  cur
}

///|
fn gsub_apply_chain3(
  g : GsubData,
  lookup_off : Int,
  sub : Int,
  input : Array[(Int, Int)],
  depth : Int,
) -> Array[(Int, Int)] {
  let b = g.bytes
  let flags = gsub_lookup_flags(g, lookup_off)
  let mark_set = gsub_mark_set(g, lookup_off)
  let back_count = gsub_u16(b, sub + 2)
  let back_cov = sub + 4
  let input_count_at = back_cov + back_count * 2
  let input_count = gsub_u16(b, input_count_at)
  let input_cov = input_count_at + 2
  let look_count_at = input_cov + input_count * 2
  let look_count = gsub_u16(b, look_count_at)
  let look_cov = look_count_at + 2
  let rec_at = look_cov + look_count * 2
  let rec_count = gsub_u16(b, rec_at)
  if input_count <= 0 {
    return input
  }
  let mut cur = input
  let mut i = 0
  while i < cur.length() {
    let positions : Array[Int] = [i]
    let mut cursor = i
    let mut ok = gsub_cov_has(g, sub + gsub_u16(b, input_cov), cur[i].0)
    let mut k = 1
    while ok && k < input_count {
      match gsub_next_index(g, cur, cursor + 1, flags, mark_set) {
        Some(p) => {
          if gsub_cov_has(g, sub + gsub_u16(b, input_cov + k * 2), cur[p].0) {
            positions.push(p)
            cursor = p
          } else {
            ok = false
          }
        }
        None => ok = false
      }
      k = k + 1
    }
    // Backtrack: immediately preceding non-ignored glyphs.
    let mut bpos = i
    let mut bk = 0
    while ok && bk < back_count {
      match gsub_prev_index(g, cur, bpos - 1, flags, mark_set) {
        Some(p) => {
          if !gsub_cov_has(g, sub + gsub_u16(b, back_cov + bk * 2), cur[p].0) {
            ok = false
          }
          bpos = p
        }
        None => ok = false
      }
      bk = bk + 1
    }
    // Lookahead: following non-ignored glyphs.
    let mut lpos = cursor
    let mut lk = 0
    while ok && lk < look_count {
      match gsub_next_index(g, cur, lpos + 1, flags, mark_set) {
        Some(p) => {
          if !gsub_cov_has(g, sub + gsub_u16(b, look_cov + lk * 2), cur[p].0) {
            ok = false
          }
          lpos = p
        }
        None => ok = false
      }
      lk = lk + 1
    }
    if ok {
      // Apply records from the end so earlier ligatures do not shift indices.
      let mut r = rec_count
      while r > 0 {
        r = r - 1
        let rec = rec_at + 2 + r * 4
        let seq = gsub_u16(b, rec)
        let lookup_idx = gsub_u16(b, rec + 2)
        if seq < positions.length() {
          cur = gsub_apply_nested_at(
            g,
            lookup_idx,
            cur,
            positions[seq],
            depth + 1,
          )
        }
      }
    }
    i = i + 1
  }
  cur
}

///|
fn gsub_apply_context1(
  g : GsubData,
  lookup_off : Int,
  sub : Int,
  input : Array[(Int, Int)],
  depth : Int,
) -> Array[(Int, Int)] {
  let b = g.bytes
  let flags = gsub_lookup_flags(g, lookup_off)
  let mark_set = gsub_mark_set(g, lookup_off)
  let cov = sub + gsub_u16(b, sub + 2)
  let set_count = gsub_u16(b, sub + 4)
  let mut cur = input
  let mut i = 0
  while i < cur.length() {
    let cov_idx = match gsub_coverage_index(g, cov, cur[i].0) {
      Some(v) => v
      None => {
        i = i + 1
        continue
      }
    }
    if cov_idx >= set_count {
      i = i + 1
      continue
    }
    let set = sub + gsub_u16(b, sub + 6 + cov_idx * 2)
    let rule_count = gsub_u16(b, set)
    let mut ri = 0
    while ri < rule_count {
      let rule = set + gsub_u16(b, set + 2 + ri * 2)
      let glyph_count = gsub_u16(b, rule)
      let rec_count = gsub_u16(b, rule + 2)
      let rec_at = rule + 4
      let ids = rec_at + rec_count * 4
      if glyph_count <= 0 {
        ri = ri + 1
        continue
      }
      let positions = if glyph_count > 1 {
        match gsub_match_literal(
          g,
          cur,
          i,
          flags,
          mark_set,
          ids,
          glyph_count - 1,
        ) {
          Some(v) => v
          None => []
        }
      } else {
        [i]
      }
      if positions.length() > 0 {
        cur = gsub_apply_records_desc(
          g,
          cur,
          positions,
          rec_at,
          rec_count,
          depth,
        )
        ri = rule_count
      } else {
        ri = ri + 1
      }
    }
    i = i + 1
  }
  cur
}

///|
fn gsub_apply_context2(
  g : GsubData,
  lookup_off : Int,
  sub : Int,
  input : Array[(Int, Int)],
  depth : Int,
) -> Array[(Int, Int)] {
  let b = g.bytes
  let flags = gsub_lookup_flags(g, lookup_off)
  let mark_set = gsub_mark_set(g, lookup_off)
  let cov = sub + gsub_u16(b, sub + 2)
  let cdef = sub + gsub_u16(b, sub + 4)
  let set_count = gsub_u16(b, sub + 6)
  let mut cur = input
  let mut i = 0
  while i < cur.length() {
    if !gsub_cov_has(g, cov, cur[i].0) {
      i = i + 1
      continue
    }
    let first_cls = gdef_class_value(b, cdef, cur[i].0)
    if first_cls >= set_count {
      i = i + 1
      continue
    }
    let set = sub + gsub_u16(b, sub + 8 + first_cls * 2)
    let rule_count = gsub_u16(b, set)
    let mut ri = 0
    while ri < rule_count {
      let rule = set + gsub_u16(b, set + 2 + ri * 2)
      let glyph_count = gsub_u16(b, rule)
      let rec_count = gsub_u16(b, rule + 2)
      let rec_at = rule + 4
      let cls = rec_at + rec_count * 4
      if glyph_count <= 0 {
        ri = ri + 1
        continue
      }
      let positions = if glyph_count > 1 {
        match gsub_match_classes(
          g,
          cur,
          i,
          flags,
          mark_set,
          cdef,
          cls,
          glyph_count - 1,
        ) {
          Some(v) => v
          None => []
        }
      } else {
        [i]
      }
      if positions.length() > 0 {
        cur = gsub_apply_records_desc(
          g,
          cur,
          positions,
          rec_at,
          rec_count,
          depth,
        )
        ri = rule_count
      } else {
        ri = ri + 1
      }
    }
    i = i + 1
  }
  cur
}

///|
fn gsub_apply_context3(
  g : GsubData,
  lookup_off : Int,
  sub : Int,
  input : Array[(Int, Int)],
  depth : Int,
) -> Array[(Int, Int)] {
  let b = g.bytes
  let flags = gsub_lookup_flags(g, lookup_off)
  let mark_set = gsub_mark_set(g, lookup_off)
  let input_count = gsub_u16(b, sub + 2)
  let input_cov = sub + 4
  let rec_at = input_cov + input_count * 2
  let rec_count = gsub_u16(b, rec_at)
  if input_count <= 0 {
    return input
  }
  let mut cur = input
  let mut i = 0
  while i < cur.length() {
    let positions : Array[Int] = [i]
    let mut cursor = i
    let mut ok = gsub_cov_has(g, sub + gsub_u16(b, input_cov), cur[i].0)
    let mut k = 1
    while ok && k < input_count {
      match gsub_next_index(g, cur, cursor + 1, flags, mark_set) {
        Some(p) => {
          if gsub_cov_has(g, sub + gsub_u16(b, input_cov + k * 2), cur[p].0) {
            positions.push(p)
            cursor = p
          } else {
            ok = false
          }
        }
        None => ok = false
      }
      k = k + 1
    }
    if ok {
      let mut r = rec_count
      while r > 0 {
        r = r - 1
        let rec = rec_at + 2 + r * 4
        let seq = gsub_u16(b, rec)
        let lookup_idx = gsub_u16(b, rec + 2)
        if seq < positions.length() {
          cur = gsub_apply_nested_at(
            g,
            lookup_idx,
            cur,
            positions[seq],
            depth + 1,
          )
        }
      }
    }
    i = i + 1
  }
  cur
}

///|
fn gsub_apply_lookup_depth(
  g : GsubData,
  lookup_off : Int,
  input : Array[(Int, Int)],
  depth : Int,
) -> Array[(Int, Int)] {
  if depth > 8 {
    return input
  }
  let b = g.bytes
  let typ = gsub_u16(b, lookup_off)
  if typ == 4 {
    return gsub_apply_lookup(g, lookup_off, input)
  }
  if typ == 1 {
    let out : Array[(Int, Int)] = []
    for pair in input {
      let (gid, comps) = pair
      out.push((gsub_apply_single_lookup(g, lookup_off, gid), comps))
    }
    return out
  }
  if typ == 5 || typ == 6 {
    let sub_count = gsub_u16(b, lookup_off + 4)
    let mut cur = input
    for si = 0; si < sub_count; si = si + 1 {
      let sub = lookup_off + gsub_u16(b, lookup_off + 6 + si * 2)
      match gsub_u16(b, sub) {
        1 =>
          if typ == 5 {
            cur = gsub_apply_context1(g, lookup_off, sub, cur, depth)
          } else {
            cur = gsub_apply_chain1(g, lookup_off, sub, cur, depth)
          }
        2 =>
          if typ == 5 {
            cur = gsub_apply_context2(g, lookup_off, sub, cur, depth)
          } else {
            cur = gsub_apply_chain2(g, lookup_off, sub, cur, depth)
          }
        3 =>
          if typ == 5 {
            cur = gsub_apply_context3(g, lookup_off, sub, cur, depth)
          } else {
            cur = gsub_apply_chain3(g, lookup_off, sub, cur, depth)
          }
        _ => ()
      }
    }
    return cur
  }
  input
}

///|
fn gsub_apply_lookup_any(
  g : GsubData,
  lookup_off : Int,
  input : Array[(Int, Int)],
) -> Array[(Int, Int)] {
  gsub_apply_lookup_depth(g, lookup_off, input, 0)
}

///|
fn GsubData::apply_feature(
  self : GsubData,
  input : Array[(Int, Int)],
  tag : String,
) -> Array[(Int, Int)] {
  let lookups = match self.deva_features.get(tag) {
    Some(v) => v
    None => return input
  }
  let b = self.bytes
  let lookup_list = self.base + gsub_u16(b, self.base + 8)
  let mut cur = input
  for idx in lookups {
    let off = lookup_list + gsub_u16(b, lookup_list + 2 + idx * 2)
    if off + 6 > b.length() {
      continue
    }
    cur = gsub_apply_lookup_any(self, off, cur)
  }
  cur
}

///|
fn GsubData::apply_features(
  self : GsubData,
  gids : Array[Int],
  tags : Array[String],
) -> Array[(Int, Int)] {
  let mut cur : Array[(Int, Int)] = []
  for gid in gids {
    cur.push((gid, 1))
  }
  for tag in tags {
    cur = self.apply_feature(cur, tag)
  }
  cur
}

///|
pub fn FontFace::india_shape(
  self : FontFace,
  gids : Array[Int],
  tags : Array[String],
) -> Array[(Int, Int)] {
  match self.gsub {
    Some(g) => g.apply_features(gids, tags)
    None => {
      let out : Array[(Int, Int)] = []
      for gid in gids {
        out.push((gid, 1))
      }
      out
    }
  }
}

///|
fn GsubData::ligate_with(
  self : GsubData,
  gids : Array[Int],
  lookups : Array[Int],
) -> Array[(Int, Int)] {
  let b = self.bytes
  let lookup_list = self.base + gsub_u16(b, self.base + 8)
  let mut cur : Array[(Int, Int)] = []
  for gid in gids {
    cur.push((gid, 1))
  }
  for idx in lookups {
    let off = lookup_list + gsub_u16(b, lookup_list + 2 + idx * 2)
    if off + 6 > b.length() {
      continue
    }
    cur = gsub_apply_lookup(self, off, cur)
  }
  cur
}

///|
fn GsubData::ligate(self : GsubData, gids : Array[Int]) -> Array[(Int, Int)] {
  self.ligate_with(gids, self.liga_lookups)
}

///|
pub fn FontFace::rlig_ligate(
  self : FontFace,
  gids : Array[Int],
) -> Array[(Int, Int)] {
  match self.gsub {
    Some(g) => g.ligate_with(gids, g.arab_rlig)
    None => {
      let out : Array[(Int, Int)] = []
      for gid in gids {
        out.push((gid, 1))
      }
      out
    }
  }
}

///|
pub fn FontFace::has_liga(self : FontFace) -> Bool {
  match self.gsub {
    Some(g) => g.liga_lookups.length() > 0
    None => false
  }
}

///|
// Apply Latin `liga` lookups. Each result carries how many source glyphs it
// consumed so shaping can keep cluster/source ranges.
pub fn FontFace::ligate_glyphs(
  self : FontFace,
  gids : Array[Int],
) -> Array[(Int, Int)] {
  match self.gsub {
    Some(g) => g.ligate(gids)
    None => {
      let out : Array[(Int, Int)] = []
      for gid in gids {
        out.push((gid, 1))
      }
      out
    }
  }
}

///|
// Cluster-aware glyph buffer used by the full GSUB engine (Arabic ccmp, Thai,
// Latin features). `cluster` is the source codepoint index; `comps` counts the
// glyphs merged by a ligature so GPOS mark-to-ligature can pick an anchor.
priv struct ShapeGlyph {
  gid : Int
  cluster : Int
  comps : Int
}

///|
// Resolve the lookup indices for an arbitrary script/feature pair on demand.
fn GsubData::lookups_for(
  self : GsubData,
  script_tag : String,
  feature_tag : String,
) -> Array[Int] {
  let out = gsub_feature_lookups(self, script_tag, feature_tag)
  if out.length() > 0 {
    return out
  }
  gsub_feature_lookups(self, "DFLT", feature_tag)
}

///|
fn gsub_buf_ignored(
  g : GsubData,
  gid : Int,
  flags : Int,
  mark_set : Int,
) -> Bool {
  gsub_glyph_ignored(g, gid, flags, mark_set)
}

///|
fn gsub_buf_next(
  g : GsubData,
  buf : Array[ShapeGlyph],
  from : Int,
  flags : Int,
  mark_set : Int,
) -> Int? {
  let mut i = from
  while i < buf.length() {
    if !gsub_buf_ignored(g, buf[i].gid, flags, mark_set) {
      return Some(i)
    }
    i = i + 1
  }
  None
}

///|
fn gsub_buf_prev(
  g : GsubData,
  buf : Array[ShapeGlyph],
  from : Int,
  flags : Int,
  mark_set : Int,
) -> Int? {
  let mut i = from
  while i >= 0 {
    if !gsub_buf_ignored(g, buf[i].gid, flags, mark_set) {
      return Some(i)
    }
    i = i - 1
  }
  None
}

///|
// Type 2 multiple substitution: one glyph expands into a sequence. All output
// glyphs keep the input cluster so shaping can regroup them per source char.
fn gsub_buf_multiple(
  g : GsubData,
  sub : Int,
  buf : Array[ShapeGlyph],
) -> Array[ShapeGlyph] {
  let b = g.bytes
  if gsub_u16(b, sub) != 1 {
    return buf
  }
  let cov = sub + gsub_u16(b, sub + 2)
  let seq_count = gsub_u16(b, sub + 4)
  let out : Array[ShapeGlyph] = []
  for sg in buf {
    match gsub_coverage_index(g, cov, sg.gid) {
      Some(idx) =>
        if idx < seq_count {
          let seq = sub + gsub_u16(b, sub + 6 + idx * 2)
          let n = gsub_u16(b, seq)
          if n > 0 {
            for k = 0; k < n; k = k + 1 {
              out.push({
                gid: gsub_u16(b, seq + 2 + k * 2),
                cluster: sg.cluster,
                comps: 1,
              })
            }
            continue
          }
        }
      None => ()
    }
    out.push(sg)
  }
  out
}

///|
// Type 3 alternate substitution: pick `alt_index` (default 0) from the set.
fn gsub_buf_alternate(
  g : GsubData,
  sub : Int,
  buf : Array[ShapeGlyph],
  alt_index : Int,
) -> Array[ShapeGlyph] {
  let b = g.bytes
  if gsub_u16(b, sub) != 1 {
    return buf
  }
  let cov = sub + gsub_u16(b, sub + 2)
  let set_count = gsub_u16(b, sub + 4)
  let out : Array[ShapeGlyph] = []
  for sg in buf {
    match gsub_coverage_index(g, cov, sg.gid) {
      Some(idx) =>
        if idx < set_count {
          let set = sub + gsub_u16(b, sub + 6 + idx * 2)
          let n = gsub_u16(b, set)
          if n > 0 {
            let pick = if alt_index >= 0 && alt_index < n { alt_index } else { 0 }
            out.push({
              gid: gsub_u16(b, set + 2 + pick * 2),
              cluster: sg.cluster,
              comps: sg.comps,
            })
            continue
          }
        }
      None => ()
    }
    out.push(sg)
  }
  out
}

///|
// Type 4 ligature on the buffer: merge matched glyphs, cluster = min component.
fn gsub_buf_ligature(
  g : GsubData,
  sub : Int,
  buf : Array[ShapeGlyph],
) -> Array[ShapeGlyph] {
  let b = g.bytes
  if gsub_u16(b, sub) != 1 {
    return buf
  }
  let cov = sub + gsub_u16(b, sub + 2)
  let set_count = gsub_u16(b, sub + 4)
  let out : Array[ShapeGlyph] = []
  let mut i = 0
  while i < buf.length() {
    let mut matched = false
    match gsub_coverage_index(g, cov, buf[i].gid) {
      Some(cov_idx) =>
        if cov_idx < set_count {
          let set = sub + gsub_u16(b, sub + 6 + cov_idx * 2)
          let lig_count = gsub_u16(b, set)
          let mut best_glyph = 0
          let mut best_n = 0
          for li = 0; li < lig_count; li = li + 1 {
            let lig = set + gsub_u16(b, set + 2 + li * 2)
            let lig_glyph = gsub_u16(b, lig)
            let n = gsub_u16(b, lig + 2)
            if n <= 0 || i + n > buf.length() {
              continue
            }
            let mut ok = true
            for k = 1; k < n; k = k + 1 {
              if buf[i + k].gid != gsub_u16(b, lig + 4 + (k - 1) * 2) {
                ok = false
                break
              }
            }
            if ok && n > best_n {
              best_glyph = lig_glyph
              best_n = n
            }
          }
          if best_n > 0 {
            let mut cl = buf[i].cluster
            for k = 1; k < best_n; k = k + 1 {
              if buf[i + k].cluster < cl {
                cl = buf[i + k].cluster
              }
            }
            out.push({ gid: best_glyph, cluster: cl, comps: best_n })
            i = i + best_n
            matched = true
          }
        }
      None => ()
    }
    if !matched {
      out.push(buf[i])
      i = i + 1
    }
  }
  out
}

///|
// Apply a nested lookup at a single buffer position (context substitution).
fn gsub_buf_nested_at(
  g : GsubData,
  lookup_idx : Int,
  buf : Array[ShapeGlyph],
  pos : Int,
  depth : Int,
) -> Array[ShapeGlyph] {
  if depth > 8 || pos < 0 || pos >= buf.length() {
    return buf
  }
  let b = g.bytes
  let lookup_list = g.base + gsub_u16(b, g.base + 8)
  let off = lookup_list + gsub_u16(b, lookup_list + 2 + lookup_idx * 2)
  let one : Array[ShapeGlyph] = [buf[pos]]
  let replaced = gsub_buf_apply_lookup(g, off, one, depth + 1)
  let out : Array[ShapeGlyph] = []
  for k = 0; k < buf.length(); k = k + 1 {
    if k == pos {
      for r in replaced {
        out.push(r)
      }
    } else {
      out.push(buf[k])
    }
  }
  out
}

///|
// Match a literal glyph sequence forward from `start`, honoring mark filtering.
fn gsub_buf_match_ids(
  g : GsubData,
  buf : Array[ShapeGlyph],
  start : Int,
  flags : Int,
  mark_set : Int,
  ids_off : Int,
  count : Int,
) -> Array[Int]? {
  let positions : Array[Int] = [start]
  let mut cursor = start
  for k = 0; k < count; k = k + 1 {
    match gsub_buf_next(g, buf, cursor + 1, flags, mark_set) {
      Some(p) =>
        if buf[p].gid != gsub_u16(g.bytes, ids_off + k * 2) {
          return None
        } else {
          positions.push(p)
          cursor = p
        }
      None => return None
    }
  }
  Some(positions)
}

///|
fn gsub_buf_apply_records(
  g : GsubData,
  buf : Array[ShapeGlyph],
  positions : Array[Int],
  rec_at : Int,
  rec_count : Int,
  depth : Int,
) -> Array[ShapeGlyph] {
  let b = g.bytes
  let mut cur = buf
  let mut r = rec_count
  while r > 0 {
    r = r - 1
    let rec = rec_at + 2 + r * 4
    let seq = gsub_u16(b, rec)
    let lookup_idx = gsub_u16(b, rec + 2)
    if seq < positions.length() {
      cur = gsub_buf_nested_at(g, lookup_idx, cur, positions[seq], depth + 1)
    }
  }
  cur
}

///|
// Context (type 5) / chaining-context (type 6) substitution, formats 1/2/3.
// `chaining` selects whether backtrack/lookahead sequences are present.
fn gsub_buf_context(
  g : GsubData,
  lookup_off : Int,
  sub : Int,
  buf : Array[ShapeGlyph],
  chaining : Bool,
  depth : Int,
) -> Array[ShapeGlyph] {
  let b = g.bytes
  let fmt = gsub_u16(b, sub)
  let flags = gsub_lookup_flags(g, lookup_off)
  let mark_set = gsub_mark_set(g, lookup_off)
  let mut cur = buf
  if fmt == 3 {
    // Coverage-based format: [backtrack coverages], input coverages,
    // [lookahead coverages], substitution records.
    let mut p = sub + 2
    let back_count = if chaining { gsub_u16(b, p) } else { 0 }
    if chaining {
      p = p + 2
    }
    let back_cov = p
    p = p + back_count * 2
    let input_count = gsub_u16(b, p)
    p = p + 2
    let input_cov = p
    p = p + input_count * 2
    let look_count = if chaining { gsub_u16(b, p) } else { 0 }
    if chaining {
      p = p + 2
    }
    let look_cov = p
    p = p + look_count * 2
    let rec_at = p
    let rec_count = gsub_u16(b, rec_at)
    if input_count <= 0 {
      return cur
    }
    let mut i = 0
    while i < cur.length() {
      let positions : Array[Int] = [i]
      let mut cursor = i
      let mut ok = gsub_cov_has(g, sub + gsub_u16(b, input_cov), cur[i].gid)
      let mut k = 1
      while ok && k < input_count {
        match gsub_buf_next(g, cur, cursor + 1, flags, mark_set) {
          Some(pp) =>
            if gsub_cov_has(g, sub + gsub_u16(b, input_cov + k * 2), cur[pp].gid) {
              positions.push(pp)
              cursor = pp
            } else {
              ok = false
            }
          None => ok = false
        }
        k = k + 1
      }
      let mut bpos = i
      let mut bk = 0
      while ok && bk < back_count {
        match gsub_buf_prev(g, cur, bpos - 1, flags, mark_set) {
          Some(pp) =>
            if gsub_cov_has(g, sub + gsub_u16(b, back_cov + bk * 2), cur[pp].gid) {
              bpos = pp
            } else {
              ok = false
            }
          None => ok = false
        }
        bk = bk + 1
      }
      let mut lpos = cursor
      let mut lk = 0
      while ok && lk < look_count {
        match gsub_buf_next(g, cur, lpos + 1, flags, mark_set) {
          Some(pp) =>
            if gsub_cov_has(g, sub + gsub_u16(b, look_cov + lk * 2), cur[pp].gid) {
              lpos = pp
            } else {
              ok = false
            }
          None => ok = false
        }
        lk = lk + 1
      }
      if ok {
        cur = gsub_buf_apply_records(g, cur, positions, rec_at, rec_count, depth)
      }
      i = i + 1
    }
    return cur
  }
  // Formats 1 (glyph ids) and 2 (class defs) share a rule-set layout keyed by
  // coverage index (fmt1) or first-glyph class (fmt2).
  let cov = sub + gsub_u16(b, sub + 2)
  let cdef = if fmt == 2 { sub + gsub_u16(b, sub + 4) } else { 0 }
  let back_cdef = if chaining && fmt == 2 { sub + gsub_u16(b, sub + 4) } else { 0 }
  let input_cdef = if chaining && fmt == 2 { sub + gsub_u16(b, sub + 6) } else { 0 }
  let look_cdef = if chaining && fmt == 2 { sub + gsub_u16(b, sub + 8) } else { 0 }
  let set_count_off = if fmt == 1 {
    sub + 4
  } else if chaining {
    sub + 10
  } else {
    sub + 6
  }
  let set_count = gsub_u16(b, set_count_off)
  let set_base = set_count_off + 2
  let mut i = 0
  while i < cur.length() {
    let key = if fmt == 1 {
      match gsub_coverage_index(g, cov, cur[i].gid) {
        Some(v) => v
        None => {
          i = i + 1
          continue
        }
      }
    } else {
      if !gsub_cov_has(g, cov, cur[i].gid) {
        i = i + 1
        continue
      }
      gdef_class_value(b, cdef, cur[i].gid)
    }
    if key >= set_count {
      i = i + 1
      continue
    }
    let set = sub + gsub_u16(b, set_base + key * 2)
    let rule_count = gsub_u16(b, set)
    let mut ri = 0
    while ri < rule_count {
      let rule = set + gsub_u16(b, set + 2 + ri * 2)
      let back_count = if chaining { gsub_u16(b, rule) } else { 0 }
      let back_at = if chaining { rule + 2 } else { rule }
      let input_at = back_at + back_count * 2
      let input_count = gsub_u16(b, input_at)
      let input_ids = input_at + 2
      let look_at = input_ids + (if input_count > 0 { (input_count - 1) * 2 } else { 0 })
      let look_count = if chaining { gsub_u16(b, look_at) } else { 0 }
      let look_ids = look_at + 2
      let rec_at = look_ids + look_count * 2
      let rec_count = gsub_u16(b, rec_at)
      if input_count <= 0 {
        ri = ri + 1
        continue
      }
      let mut ok = true
      let positions = if input_count > 1 {
        if fmt == 1 {
          match gsub_buf_match_ids(g, cur, i, flags, mark_set, input_ids, input_count - 1) {
            Some(v) => v
            None => {
              ok = false
              []
            }
          }
        } else {
          match gsub_buf_match_classes(g, cur, i, flags, mark_set, input_cdef, input_ids, input_count - 1) {
            Some(v) => v
            None => {
              ok = false
              []
            }
          }
        }
      } else {
        [i]
      }
      let mut bpos = i
      let mut bk = 0
      while ok && bk < back_count {
        match gsub_buf_prev(g, cur, bpos - 1, flags, mark_set) {
          Some(pp) => {
            let want = gsub_u16(b, back_at + bk * 2)
            let good = if fmt == 1 {
              cur[pp].gid == want
            } else {
              gsub_class_match(b, back_cdef, cur[pp].gid, want)
            }
            if good {
              bpos = pp
            } else {
              ok = false
            }
          }
          None => ok = false
        }
        bk = bk + 1
      }
      let mut lpos = if positions.length() > 0 { positions[positions.length() - 1] } else { i }
      let mut lk = 0
      while ok && lk < look_count {
        match gsub_buf_next(g, cur, lpos + 1, flags, mark_set) {
          Some(pp) => {
            let want = gsub_u16(b, look_ids + lk * 2)
            let good = if fmt == 1 {
              cur[pp].gid == want
            } else {
              gsub_class_match(b, look_cdef, cur[pp].gid, want)
            }
            if good {
              lpos = pp
            } else {
              ok = false
            }
          }
          None => ok = false
        }
        lk = lk + 1
      }
      if ok {
        cur = gsub_buf_apply_records(g, cur, positions, rec_at, rec_count, depth)
        ri = rule_count
      } else {
        ri = ri + 1
      }
    }
    i = i + 1
  }
  cur
}

///|
fn gsub_buf_match_classes(
  g : GsubData,
  buf : Array[ShapeGlyph],
  start : Int,
  flags : Int,
  mark_set : Int,
  cdef : Int,
  classes_off : Int,
  count : Int,
) -> Array[Int]? {
  let positions : Array[Int] = [start]
  let mut cursor = start
  for k = 0; k < count; k = k + 1 {
    match gsub_buf_next(g, buf, cursor + 1, flags, mark_set) {
      Some(p) =>
        if !gsub_class_match(g.bytes, cdef, buf[p].gid, gsub_u16(g.bytes, classes_off + k * 2)) {
          return None
        } else {
          positions.push(p)
          cursor = p
        }
      None => return None
    }
  }
  Some(positions)
}

///|
// Type 8 reverse chaining context single substitution: scan right-to-left.
fn gsub_buf_reverse_chain(
  g : GsubData,
  lookup_off : Int,
  sub : Int,
  buf : Array[ShapeGlyph],
) -> Array[ShapeGlyph] {
  let b = g.bytes
  if gsub_u16(b, sub) != 1 {
    return buf
  }
  let flags = gsub_lookup_flags(g, lookup_off)
  let mark_set = gsub_mark_set(g, lookup_off)
  let cov = sub + gsub_u16(b, sub + 2)
  let back_count = gsub_u16(b, sub + 4)
  let back_cov = sub + 6
  let look_count_at = back_cov + back_count * 2
  let look_count = gsub_u16(b, look_count_at)
  let look_cov = look_count_at + 2
  let subst_at = look_cov + look_count * 2
  let subst_count = gsub_u16(b, subst_at)
  let mut cur = buf
  let mut i = cur.length() - 1
  while i >= 0 {
    match gsub_coverage_index(g, cov, cur[i].gid) {
      Some(cidx) =>
        if cidx < subst_count {
          let mut ok = true
          let mut bpos = i
          let mut bk = 0
          while ok && bk < back_count {
            match gsub_buf_prev(g, cur, bpos - 1, flags, mark_set) {
              Some(pp) =>
                if gsub_cov_has(g, sub + gsub_u16(b, back_cov + bk * 2), cur[pp].gid) {
                  bpos = pp
                } else {
                  ok = false
                }
              None => ok = false
            }
            bk = bk + 1
          }
          let mut lpos = i
          let mut lk = 0
          while ok && lk < look_count {
            match gsub_buf_next(g, cur, lpos + 1, flags, mark_set) {
              Some(pp) =>
                if gsub_cov_has(g, sub + gsub_u16(b, look_cov + lk * 2), cur[pp].gid) {
                  lpos = pp
                } else {
                  ok = false
                }
              None => ok = false
            }
            lk = lk + 1
          }
          if ok {
            let new_gid = gsub_u16(b, subst_at + 2 + cidx * 2)
            let out : Array[ShapeGlyph] = []
            for k = 0; k < cur.length(); k = k + 1 {
              if k == i {
                out.push({ gid: new_gid, cluster: cur[k].cluster, comps: cur[k].comps })
              } else {
                out.push(cur[k])
              }
            }
            cur = out
          }
        }
      None => ()
    }
    i = i - 1
  }
  cur
}

///|
// Full GSUB lookup dispatch on the cluster-aware buffer (types 1-8).
fn gsub_buf_apply_lookup(
  g : GsubData,
  lookup_off : Int,
  buf : Array[ShapeGlyph],
  depth : Int,
) -> Array[ShapeGlyph] {
  if depth > 8 {
    return buf
  }
  let b = g.bytes
  let typ = gsub_u16(b, lookup_off)
  let sub_count = gsub_u16(b, lookup_off + 4)
  let mut cur = buf
  for si = 0; si < sub_count; si = si + 1 {
    let sub = lookup_off + gsub_u16(b, lookup_off + 6 + si * 2)
    if typ == 1 {
      let out : Array[ShapeGlyph] = []
      for sg in cur {
        out.push({
          gid: gsub_apply_single_lookup(g, lookup_off, sg.gid),
          cluster: sg.cluster,
          comps: sg.comps,
        })
      }
      cur = out
    } else if typ == 2 {
      cur = gsub_buf_multiple(g, sub, cur)
    } else if typ == 3 {
      cur = gsub_buf_alternate(g, sub, cur, 0)
    } else if typ == 4 {
      cur = gsub_buf_ligature(g, sub, cur)
    } else if typ == 5 {
      cur = gsub_buf_context(g, lookup_off, sub, cur, false, depth)
    } else if typ == 6 {
      cur = gsub_buf_context(g, lookup_off, sub, cur, true, depth)
    } else if typ == 7 {
      if gsub_u16(b, sub) == 1 {
        let ext_type = gsub_u16(b, sub + 2)
        let ext_off = be_u32(b, sub + 4).reinterpret_as_int()
        let real = sub + ext_off
        // Re-dispatch the extension target as a synthetic single-subtable
        // lookup by walking its subtables directly.
        cur = gsub_buf_apply_ext(g, real, ext_type, cur, depth)
      }
    } else if typ == 8 {
      cur = gsub_buf_reverse_chain(g, lookup_off, sub, cur)
    }
  }
  cur
}

///|
// Apply an extension target subtable of the given real lookup type.
fn gsub_buf_apply_ext(
  g : GsubData,
  sub : Int,
  ext_type : Int,
  buf : Array[ShapeGlyph],
  depth : Int,
) -> Array[ShapeGlyph] {
  if ext_type == 1 {
    let out : Array[ShapeGlyph] = []
    for sg in buf {
      let fmt = gsub_u16(g.bytes, sub)
      let cov = sub + gsub_u16(g.bytes, sub + 2)
      let mut ng = sg.gid
      match gsub_coverage_index(g, cov, sg.gid) {
        Some(idx) =>
          if fmt == 1 {
            ng = (sg.gid + be_i16(g.bytes, sub + 4)) & 0xFFFF
          } else if fmt == 2 {
            let count = gsub_u16(g.bytes, sub + 4)
            if idx < count {
              ng = gsub_u16(g.bytes, sub + 6 + idx * 2)
            }
          }
        None => ()
      }
      out.push({ gid: ng, cluster: sg.cluster, comps: sg.comps })
    }
    return out
  }
  if ext_type == 2 {
    return gsub_buf_multiple(g, sub, buf)
  }
  if ext_type == 3 {
    return gsub_buf_alternate(g, sub, buf, 0)
  }
  if ext_type == 4 {
    return gsub_buf_ligature(g, sub, buf)
  }
  buf
}

///|
// Apply an ordered list of GSUB lookups to a buffer.
fn GsubData::shape_lookups(
  self : GsubData,
  lookups : Array[Int],
  buf : Array[ShapeGlyph],
) -> Array[ShapeGlyph] {
  let b = self.bytes
  let lookup_list = self.base + gsub_u16(b, self.base + 8)
  let mut cur = buf
  for idx in lookups {
    let off = lookup_list + gsub_u16(b, lookup_list + 2 + idx * 2)
    if off + 6 > b.length() {
      continue
    }
    cur = gsub_buf_apply_lookup(self, off, cur, 0)
  }
  cur
}

///|
// Apply a sequence of script features (by tag) to a buffer.
fn GsubData::shape_features(
  self : GsubData,
  script : String,
  tags : Array[String],
  buf : Array[ShapeGlyph],
) -> Array[ShapeGlyph] {
  let mut cur = buf
  for tag in tags {
    cur = self.shape_lookups(self.lookups_for(script, tag), cur)
  }
  cur
}

///|
pub fn FontFace::glyph_id(self : FontFace, cp : Int) -> Int {
  match self.ttf {
    Some(t) => ttf_glyph_id(t, cp)
    None => 0
  }
}

///|
pub fn FontFace::glyph_advance(self : FontFace, gid : Int, size_px : Float) -> Float {
  match self.ttf {
    Some(t) => {
      let mut adv = Float::from_int(ttf_advance_units(t, gid))
      match self.hvar {
        Some(h) => adv = adv + h.advance_delta(gid, self.normalized_coords())
        None => ()
      }
      Float::from_double(adv.to_double() * size_px.to_double() / t.units_per_em.to_double())
    }
    None => size_px * (0.62 : Float)
  }
}
