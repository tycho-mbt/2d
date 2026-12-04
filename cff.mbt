// Pure-MoonBit CFF / CFF2 (.otf) parser and Type 2 CharString interpreter.
//
// Parses the CFF INDEX/DICT structures, Global/Local Subrs and Private DICTs
// (including CID-keyed FDArray/FDSelect), then interprets Type 2 charstrings
// into cubic path segments. The same segments feed the scanline rasterizer
// (flattened to edges) and `FontFace::glyph_path` (vector outlines), so CFF
// glyphs reuse the existing coverage/MSDF pipeline. CFF2 `blend` variation
// interpolation is supported when a VarStore is present.

///|
priv struct CffPrivate {
  default_width : Int
  nominal_width : Int
  subrs : Int
  subr_bias : Int
}

///|
priv struct CffData {
  bytes : Bytes
  base : Int
  is_cff2 : Bool
  charstrings : Int
  gsubr : Int
  gsubr_bias : Int
  privates : Array[CffPrivate]
  fdselect : Int
  fdselect_fmt : Int
  // CFF2 ItemVariationStore for `blend` (-1 when absent).
  varstore : Int
}

///|
// A flattened path segment emitted by the charstring interpreter.
priv enum CffSeg {
  Move(Double, Double)
  Line(Double, Double)
  Cubic(Double, Double, Double, Double, Double, Double)
  Close
}

///|
fn cff_subr_bias(n : Int) -> Int {
  if n < 1240 {
    107
  } else if n < 33900 {
    1131
  } else {
    32768
  }
}

///|
// Read a CFF INDEX: returns (count, data_start, off_size, offsets_start).
// offsets_start points at the first (count+1) 1-based offsets.
fn cff_index(b : Bytes, off : Int) -> (Int, Int, Int, Int) {
  if off < 0 || off + 3 > b.length() {
    return (0, off, 1, off)
  }
  let count = be_u16(b, off)
  if count == 0 {
    return (0, off + 2, 1, off + 2)
  }
  let off_size = b[off + 2].to_int()
  // Malformed / truncated INDEX: offSize must be 1..4 and the whole offset
  // array must fit in the buffer, else treat the INDEX as empty.
  if off_size < 1 || off_size > 4 {
    return (0, off, 1, off)
  }
  let offsets = off + 3
  if offsets + (count + 1) * off_size > b.length() {
    return (0, off, 1, off)
  }
  let data = offsets + (count + 1) * off_size
  (count, data, off_size, offsets)
}

///|
fn cff_index_offset(b : Bytes, offsets : Int, off_size : Int, i : Int) -> Int {
  let mut v = 0
  for k = 0; k < off_size; k = k + 1 {
    let idx = offsets + i * off_size + k
    if idx < 0 || idx >= b.length() {
      return 0
    }
    v = v * 256 + b[idx].to_int()
  }
  v - 1
}

///|
// Byte range of INDEX element `i` (absolute offsets into `b`).
fn cff_index_range(b : Bytes, off : Int, i : Int) -> (Int, Int) {
  let (count, data, off_size, offsets) = cff_index(b, off)
  if i < 0 || i >= count {
    return (0, 0)
  }
  let o0 = cff_index_offset(b, offsets, off_size, i)
  let o1 = cff_index_offset(b, offsets, off_size, i + 1)
  (data + o0, data + o1)
}

///|
// DICT operand accumulator. CFF DICT numbers use the same encoding as Type 2
// integers plus a BCD real encoding (operand 30).
priv struct CffDict {
  operands : Array[Double]
  // Last operator -> operand list, captured during the walk.
  ops : Map[Int, Array[Double]]
}

///|
fn cff_dict_push_number(d : CffDict, b : Bytes, p : Int) -> Int {
  let b0 = b[p].to_int()
  if b0 >= 32 && b0 <= 246 {
    d.operands.push((b0 - 139).to_double())
    p + 1
  } else if b0 >= 247 && b0 <= 250 {
    let v = (b0 - 247) * 256 + b[p + 1].to_int() + 108
    d.operands.push(v.to_double())
    p + 2
  } else if b0 >= 251 && b0 <= 254 {
    let v = -(b0 - 251) * 256 - b[p + 1].to_int() - 108
    d.operands.push(v.to_double())
    p + 2
  } else if b0 == 28 {
    d.operands.push(be_i16(b, p + 1).to_double())
    p + 3
  } else if b0 == 29 {
    d.operands.push(be_i32(b, p + 1).to_double())
    p + 5
  } else if b0 == 30 {
    // BCD real: nibbles until 0xF terminator.
    let mut s = ""
    let mut q = p + 1
    let mut done = false
    while !done && q < b.length() {
      let byte = b[q].to_int()
      for nib in [(byte >> 4) & 0xF, byte & 0xF] {
        match nib {
          0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 => s = s + nib.to_string()
          0xA => s = s + "."
          0xB => s = s + "E"
          0xC => s = s + "E-"
          0xD => ()
          0xE => s = s + "-"
          0xF => {
            done = true
            break
          }
          _ => ()
        }
      }
      q = q + 1
    }
    d.operands.push(parse_float(s))
    q
  } else {
    d.operands.push(0.0)
    p + 1
  }
}

///|
fn parse_float(s : String) -> Double {
  // Minimal decimal parser (CFF BCD reals): sign, digits, '.', exponent.
  let mut sign = 1.0
  let mut int_part = 0.0
  let mut frac = 0.0
  let mut frac_scale = 0.1
  let mut exp_sign = 1.0
  let mut exp = 0.0
  let mut state = 0 // 0 int, 1 frac, 2 exp
  let mut seen_exp_sign = false
  for ch in s {
    if ch == '-' {
      if state == 2 {
        exp_sign = -1.0
        seen_exp_sign = true
      } else {
        sign = -1.0
      }
    } else if ch == '.' {
      state = 1
    } else if ch == 'E' {
      state = 2
    } else {
      let d = ch.to_int() - 48
      if d >= 0 && d <= 9 {
        if state == 0 {
          int_part = int_part * 10.0 + d.to_double()
        } else if state == 1 {
          frac = frac + d.to_double() * frac_scale
          frac_scale = frac_scale * 0.1
        } else {
          exp = exp * 10.0 + d.to_double()
        }
      }
    }
  }
  let _ = seen_exp_sign
  let mut v = sign * (int_part + frac)
  let mut e = exp
  while e > 0.0 {
    v = v * 10.0
    e = e - 1.0
  }
  if exp_sign < 0.0 {
    let mut ee = exp
    while ee > 0.0 {
      v = v * 0.1
      ee = ee - 1.0
    }
  }
  v
}

///|
// Walk a DICT, recording operands per operator (escape ops encoded as 1200+op).
fn cff_parse_dict(b : Bytes, start : Int, end : Int) -> CffDict {
  let d : CffDict = { operands: [], ops: Map([]) }
  let mut p = start
  while p < end && p < b.length() {
    let b0 = b[p].to_int()
    if b0 <= 21 {
      // Operator (0..12 are operators; 12 is escape).
      let mut op = b0
      let mut q = p + 1
      if b0 == 12 {
        op = 1200 + b[p + 1].to_int()
        q = p + 2
      }
      d.ops[op] = d.operands.copy()
      d.operands.clear()
      p = q
    } else {
      p = cff_dict_push_number(d, b, p)
    }
  }
  d
}

///|
fn cff_dict_get(d : CffDict, op : Int, idx : Int, default : Double) -> Double {
  match d.ops.get(op) {
    Some(arr) => if idx < arr.length() { arr[idx] } else { default }
    None => default
  }
}

///|
fn cff_parse_private(b : Bytes, off : Int, size : Int) -> CffPrivate {
  let d = cff_parse_dict(b, off, off + size)
  let subrs_rel = cff_dict_get(d, 19, 0, -1.0)
  let subrs = if subrs_rel >= 0.0 { off + subrs_rel.to_int() } else { -1 }
  let n = if subrs >= 0 { cff_index(b, subrs).0 } else { 0 }
  {
    default_width: cff_dict_get(d, 20, 0, 0.0).to_int(),
    nominal_width: cff_dict_get(d, 21, 0, 0.0).to_int(),
    subrs,
    subr_bias: cff_subr_bias(n),
  }
}

///|
fn CffData::parse(bytes : Bytes, base : Int, is_cff2 : Bool) -> CffData? {
  if base + 4 > bytes.length() {
    return None
  }
  let major = bytes[base].to_int()
  let hdr_size = bytes[base + 2].to_int()
  let mut p = base + hdr_size
  if is_cff2 {
    // CFF2: header (5 bytes) then Top DICT (length-prefixed), then Global Subr
    // INDEX is absent; CharStrings come from the Top DICT.
    if base + 5 > bytes.length() {
      return None
    }
    let top_size = be_u16(bytes, base + 3)
    let top_start = base + 5
    let top = cff_parse_dict(bytes, top_start, top_start + top_size)
    let cs_rel = cff_dict_get(top, 17, 0, -1.0)
    if cs_rel < 0.0 {
      return None
    }
    let charstrings = base + cs_rel.to_int()
    let fdarray_rel = cff_dict_get(top, 1236, 0, -1.0)
    let fdselect_rel = cff_dict_get(top, 1237, 0, -1.0)
    let vs_rel = cff_dict_get(top, 24, 0, -1.0)
    let privates = cff_parse_fdarray(bytes, base, fdarray_rel)
    let (fdsel, fdsel_fmt) = if fdselect_rel >= 0.0 {
      let off = base + fdselect_rel.to_int()
      (off, bytes[off].to_int())
    } else {
      (-1, 0)
    }
    Some({
      bytes,
      base,
      is_cff2: true,
      charstrings,
      gsubr: -1,
      gsubr_bias: 0,
      privates,
      fdselect: fdsel,
      fdselect_fmt: fdsel_fmt,
      varstore: if vs_rel >= 0.0 { base + vs_rel.to_int() } else { -1 },
    })
  } else {
    // CFF1: Name INDEX, Top DICT INDEX, String INDEX, Global Subr INDEX.
    let (name_count, _nd, _nos, _no) = cff_index(bytes, p)
    let _ = name_count
    // Skip Name INDEX.
    p = cff_index_end(bytes, p)
    let top_index = p
    let (top_count, _td, _tos, _toff) = cff_index(bytes, top_index)
    if top_count < 1 {
      return None
    }
    let (top_start, top_end) = cff_index_range(bytes, top_index, 0)
    let top = cff_parse_dict(bytes, top_start, top_end)
    p = cff_index_end(bytes, top_index)
    // String INDEX.
    p = cff_index_end(bytes, p)
    // Global Subr INDEX.
    let gsubr = p
    let gsubr_count = cff_index(bytes, gsubr).0
    let cs_rel = cff_dict_get(top, 17, 0, -1.0)
    if cs_rel < 0.0 {
      return None
    }
    let charstrings = base + cs_rel.to_int()
    let fdarray_rel = cff_dict_get(top, 1236, 0, -1.0)
    let fdselect_rel = cff_dict_get(top, 1237, 0, -1.0)
    let mut privates : Array[CffPrivate] = []
    if fdarray_rel >= 0.0 {
      privates = cff_parse_fdarray(bytes, base, fdarray_rel)
    } else {
      let priv_size = cff_dict_get(top, 18, 0, 0.0).to_int()
      let priv_rel = cff_dict_get(top, 18, 1, -1.0)
      if priv_rel >= 0.0 {
        privates.push(cff_parse_private(bytes, base + priv_rel.to_int(), priv_size))
      } else {
        privates.push({ default_width: 0, nominal_width: 0, subrs: -1, subr_bias: 107 })
      }
    }
    let (fdsel, fdsel_fmt) = if fdselect_rel >= 0.0 {
      let off = base + fdselect_rel.to_int()
      (off, bytes[off].to_int())
    } else {
      (-1, 0)
    }
    Some({
      bytes,
      base,
      is_cff2: false,
      charstrings,
      gsubr,
      gsubr_bias: cff_subr_bias(gsubr_count),
      privates,
      fdselect: fdsel,
      fdselect_fmt: fdsel_fmt,
      varstore: -1,
    })
  }
}

///|
fn cff_index_end(b : Bytes, off : Int) -> Int {
  let (count, data, off_size, offsets) = cff_index(b, off)
  if count == 0 {
    return off + 2
  }
  let last = cff_index_offset(b, offsets, off_size, count)
  data + last
}

///|
// Parse FDArray (an INDEX of Font DICTs), extracting each Private DICT.
fn cff_parse_fdarray(b : Bytes, base : Int, fdarray_rel : Double) -> Array[CffPrivate] {
  let out : Array[CffPrivate] = []
  if fdarray_rel < 0.0 {
    out.push({ default_width: 0, nominal_width: 0, subrs: -1, subr_bias: 107 })
    return out
  }
  let fda = base + fdarray_rel.to_int()
  let (count, _d, _os, _off) = cff_index(b, fda)
  for i = 0; i < count; i = i + 1 {
    let (s, e) = cff_index_range(b, fda, i)
    let fd = cff_parse_dict(b, s, e)
    let priv_size = cff_dict_get(fd, 18, 0, 0.0).to_int()
    let priv_rel = cff_dict_get(fd, 18, 1, -1.0)
    if priv_rel >= 0.0 {
      out.push(cff_parse_private(b, base + priv_rel.to_int(), priv_size))
    } else {
      out.push({ default_width: 0, nominal_width: 0, subrs: -1, subr_bias: 107 })
    }
  }
  if out.length() == 0 {
    out.push({ default_width: 0, nominal_width: 0, subrs: -1, subr_bias: 107 })
  }
  out
}

///|
fn CffData::private_for(self : CffData, gid : Int) -> CffPrivate {
  if self.fdselect < 0 || self.privates.length() <= 1 {
    return self.privates[0]
  }
  let b = self.bytes
  let off = self.fdselect
  let mut fd = 0
  if self.fdselect_fmt == 3 {
    let n_ranges = be_u16(b, off + 1)
    for r = 0; r < n_ranges; r = r + 1 {
      let rec = off + 3 + r * 3
      let first = be_u16(b, rec)
      let fd_idx = b[rec + 2].to_int()
      let next = if r + 1 < n_ranges { be_u16(b, off + 3 + (r + 1) * 3) } else { be_u16(b, off + 3 + n_ranges * 3) }
      if gid >= first && gid < next {
        fd = fd_idx
        break
      }
    }
  } else {
    fd = b[off + 1 + gid].to_int()
  }
  if fd < self.privates.length() {
    self.privates[fd]
  } else {
    self.privates[0]
  }
}///|
// Type 2 charstring interpreter state.
priv struct CffInterp {
  cff : CffData
  priv_ : CffPrivate
  stack : Array[Double]
  mut x : Double
  mut y : Double
  segs : Array[CffSeg]
  mut width : Int
  mut parsed_width : Bool
  mut n_stems : Int
  coords : Array[Float]
  mut vsindex : Int
  mut depth : Int
  mut open : Bool
}

///|
fn CffInterp::new(cff : CffData, gid : Int, coords : Array[Float]) -> CffInterp {
  let pr = cff.private_for(gid)
  {
    cff,
    priv_: pr,
    stack: [],
    x: 0.0,
    y: 0.0,
    segs: [],
    width: if cff.is_cff2 { 0 } else { pr.default_width },
    parsed_width: cff.is_cff2,
    n_stems: 0,
    coords,
    vsindex: 0,
    depth: 0,
    open: false,
  }
}

///|
fn CffInterp::move_to(self : CffInterp, x : Double, y : Double) -> Unit {
  if self.open {
    self.segs.push(CffSeg::Close)
  }
  self.segs.push(CffSeg::Move(x, y))
  self.x = x
  self.y = y
  self.open = true
}

///|
fn CffInterp::line_to(self : CffInterp, x : Double, y : Double) -> Unit {
  self.segs.push(CffSeg::Line(x, y))
  self.x = x
  self.y = y
}

///|
fn CffInterp::curve_to(
  self : CffInterp,
  c1x : Double,
  c1y : Double,
  c2x : Double,
  c2y : Double,
  x : Double,
  y : Double,
) -> Unit {
  self.segs.push(CffSeg::Cubic(c1x, c1y, c2x, c2y, x, y))
  self.x = x
  self.y = y
}

///|
fn CffInterp::pop(self : CffInterp) -> Double {
  match self.stack.pop() {
    Some(v) => v
    None => 0.0
  }
}

///|
// Width prefix on the first hint/moveto operator when extra args are present.
fn CffInterp::take_width(self : CffInterp, expected : Int) -> Unit {
  if self.parsed_width {
    return
  }
  if self.stack.length() > expected {
    self.width = self.priv_.nominal_width + self.stack[0].to_int()
    let rest : Array[Double] = []
    for i = 1; i < self.stack.length(); i = i + 1 {
      rest.push(self.stack[i])
    }
    self.stack.clear()
    for v in rest {
      self.stack.push(v)
    }
  } else {
    self.width = self.priv_.default_width
  }
  self.parsed_width = true
}

///|
fn cff_charstring_number(b : Bytes, p : Int) -> (Double, Int) {
  let b0 = b[p].to_int()
  if b0 >= 32 && b0 <= 246 {
    ((b0 - 139).to_double(), p + 1)
  } else if b0 >= 247 && b0 <= 250 {
    (((b0 - 247) * 256 + b[p + 1].to_int() + 108).to_double(), p + 2)
  } else if b0 >= 251 && b0 <= 254 {
    ((-(b0 - 251) * 256 - b[p + 1].to_int() - 108).to_double(), p + 2)
  } else if b0 == 28 {
    (be_i16(b, p + 1).to_double(), p + 3)
  } else if b0 == 255 {
    (be_i32(b, p + 1).to_double() / 65536.0, p + 5)
  } else {
    (0.0, p + 1)
  }
}

///|
// Number of variation regions for the current vsindex (CFF2 blend).
fn CffInterp::blend_region_count(self : CffInterp) -> Int {
  let vs = self.cff.varstore
  if vs < 0 {
    return 0
  }
  let b = self.cff.bytes
  if vs + 8 > b.length() {
    return 0
  }
  let region_list = vs + be_u16(b, vs + 2)
  if region_list + 4 > b.length() {
    return 0
  }
  be_u16(b, region_list + 2)
}

///|
// Apply a CFF2 `blend`: n defaults followed by n*k region deltas.
fn CffInterp::blend(self : CffInterp) -> Unit {
  let n = self.pop().to_int()
  if n <= 0 {
    return
  }
  let k = self.blend_region_count()
  let total = n * (k + 1)
  if self.stack.length() < total {
    return
  }
  let base = self.stack.length() - total
  let results : Array[Double] = []
  for i = 0; i < n; i = i + 1 {
    let mut v = self.stack[base + i]
    for r = 0; r < k; r = r + 1 {
      let delta = self.stack[base + n * (r + 1) + i]
      v = v + delta * cff_region_scalar(self.cff, self.vsindex, r, self.coords).to_double()
    }
    results.push(v)
  }
  // Drop the blended args and push the n results.
  let keep : Array[Double] = []
  for i = 0; i < base; i = i + 1 {
    keep.push(self.stack[i])
  }
  self.stack.clear()
  for v in keep {
    self.stack.push(v)
  }
  for v in results {
    self.stack.push(v)
  }
}

///|
fn cff_region_scalar(cff : CffData, vsindex : Int, region : Int, coords : Array[Float]) -> Float {
  let vs = cff.varstore
  let b = cff.bytes
  if vs < 0 || vs + 8 > b.length() {
    return 0.0
  }
  let region_list = vs + be_u16(b, vs + 2)
  if region_list + 4 > b.length() {
    return 0.0
  }
  let axis_count = be_u16(b, region_list)
  let region_count = be_u16(b, region_list + 2)
  if region < 0 || region >= region_count {
    return 0.0
  }
  let _ = vsindex
  let base = region_list + 4 + region * axis_count * 6
  let mut scalar : Float = 1.0
  for a = 0; a < axis_count; a = a + 1 {
    let r = base + a * 6
    if r + 6 > b.length() {
      return 0.0
    }
    let start = Float::from_double(be_i16(b, r).to_double() / 16384.0)
    let peak = Float::from_double(be_i16(b, r + 2).to_double() / 16384.0)
    let end = Float::from_double(be_i16(b, r + 4).to_double() / 16384.0)
    let v = if a < coords.length() { coords[a] } else { (0.0 : Float) }
    if peak == 0.0 {
      continue
    }
    if v == peak {
      continue
    }
    if v <= start || v >= end {
      return 0.0
    }
    if v < peak {
      scalar = scalar * (v - start) / (peak - start)
    } else {
      scalar = scalar * (end - v) / (end - peak)
    }
  }
  scalar
}

///|
// Execute a charstring byte range. `is_subr` controls `return` handling.
fn CffInterp::run(self : CffInterp, start : Int, end : Int) -> Unit {
  if self.depth > 10 {
    return
  }
  let b = self.cff.bytes
  let mut p = start
  while p < end && p < b.length() {
    let b0 = b[p].to_int()
    if b0 == 28 || b0 == 255 || b0 >= 32 {
      let (v, np) = cff_charstring_number(b, p)
      self.stack.push(v)
      p = np
      continue
    }
    if b0 == 12 {
      let op = b[p + 1].to_int()
      p = p + 2
      self.escape_op(op)
      continue
    }
    p = p + 1
    match b0 {
      1 | 3 | 18 | 23 => {
        // hstem/vstem/hstemhm/vstemhm: width may prefix an odd arg count.
        if !self.parsed_width && self.stack.length() % 2 == 1 {
          self.take_width(self.stack.length() - 1)
        }
        self.n_stems = self.n_stems + self.stack.length() / 2
        self.stack.clear()
      }
      19 | 20 => {
        // hintmask/cntrmask: skip ceil(n_stems/8) mask bytes.
        if !self.parsed_width && self.stack.length() % 2 == 1 {
          self.take_width(self.stack.length() - 1)
        }
        self.stack.clear()
        let mask_bytes = (self.n_stems + 7) / 8
        p = p + mask_bytes
      }
      4 => {
        self.take_width(1)
        let dy = self.pop()
        self.move_to(self.x, self.y + dy)
      }
      22 => {
        self.take_width(1)
        let dx = self.pop()
        self.move_to(self.x + dx, self.y)
      }
      21 => {
        self.take_width(2)
        let dy = self.pop()
        let dx = self.pop()
        self.move_to(self.x + dx, self.y + dy)
      }
      5 => {
        let mut i = 0
        while i + 1 < self.stack.length() {
          let dx = self.stack[i]
          let dy = self.stack[i + 1]
          self.line_to(self.x + dx, self.y + dy)
          i = i + 2
        }
        self.stack.clear()
      }
      6 => {
        // hlineto: alternating horizontal/vertical, starting horizontal.
        let mut horiz = true
        for v in self.stack {
          if horiz {
            self.line_to(self.x + v, self.y)
          } else {
            self.line_to(self.x, self.y + v)
          }
          horiz = !horiz
        }
        self.stack.clear()
      }
      7 => {
        let mut vert = true
        for v in self.stack {
          if vert {
            self.line_to(self.x, self.y + v)
          } else {
            self.line_to(self.x + v, self.y)
          }
          vert = !vert
        }
        self.stack.clear()
      }
      8 => {
        let mut i = 0
        while i + 5 < self.stack.length() {
          let c1x = self.x + self.stack[i]
          let c1y = self.y + self.stack[i + 1]
          let c2x = c1x + self.stack[i + 2]
          let c2y = c1y + self.stack[i + 3]
          let ex = c2x + self.stack[i + 4]
          let ey = c2y + self.stack[i + 5]
          self.curve_to(c1x, c1y, c2x, c2y, ex, ey)
          i = i + 6
        }
        self.stack.clear()
      }
      24 => {
        // rcurveline: curves then a final line.
        let n = self.stack.length()
        let mut i = 0
        while i + 5 < n - 2 {
          let c1x = self.x + self.stack[i]
          let c1y = self.y + self.stack[i + 1]
          let c2x = c1x + self.stack[i + 2]
          let c2y = c1y + self.stack[i + 3]
          let ex = c2x + self.stack[i + 4]
          let ey = c2y + self.stack[i + 5]
          self.curve_to(c1x, c1y, c2x, c2y, ex, ey)
          i = i + 6
        }
        if i + 1 < n {
          self.line_to(self.x + self.stack[i], self.y + self.stack[i + 1])
        }
        self.stack.clear()
      }
      25 => {
        // rlinecurve: lines then a final curve.
        let n = self.stack.length()
        let mut i = 0
        while i + 1 < n - 6 {
          self.line_to(self.x + self.stack[i], self.y + self.stack[i + 1])
          i = i + 2
        }
        if i + 5 < n {
          let c1x = self.x + self.stack[i]
          let c1y = self.y + self.stack[i + 1]
          let c2x = c1x + self.stack[i + 2]
          let c2y = c1y + self.stack[i + 3]
          let ex = c2x + self.stack[i + 4]
          let ey = c2y + self.stack[i + 5]
          self.curve_to(c1x, c1y, c2x, c2y, ex, ey)
        }
        self.stack.clear()
      }
      26 => self.vvcurveto()
      27 => self.hhcurveto()
      30 => self.hvcurveto(true)
      31 => self.hvcurveto(false)
      10 => {
        let idx = self.pop().to_int() + self.priv_.subr_bias
        self.call_subr(self.priv_.subrs, idx)
      }
      29 => {
        let idx = self.pop().to_int() + self.cff.gsubr_bias
        self.call_subr(self.cff.gsubr, idx)
      }
      11 => return
      14 => {
        if !self.cff.is_cff2 {
          self.take_width(0)
        }
        if self.open {
          self.segs.push(CffSeg::Close)
          self.open = false
        }
        self.stack.clear()
        return
      }
      _ => {
        // CFF2 vsindex (23) / blend (24) reuse hint opcodes.
        if self.cff.is_cff2 && b0 == 23 {
          self.vsindex = self.pop().to_int()
        } else if self.cff.is_cff2 && b0 == 24 {
          self.blend()
        } else {
          self.stack.clear()
        }
      }
    }
  }
}

///|
fn CffInterp::call_subr(self : CffInterp, index_off : Int, idx : Int) -> Unit {
  if index_off < 0 {
    return
  }
  let (s, e) = cff_index_range(self.cff.bytes, index_off, idx)
  if e > s {
    self.depth = self.depth + 1
    self.run(s, e)
    self.depth = self.depth - 1
  }
}

///|
fn CffInterp::hhcurveto(self : CffInterp) -> Unit {
  let n = self.stack.length()
  let mut i = 0
  let mut dy1 = 0.0
  if n % 2 == 1 {
    dy1 = self.stack[0]
    i = 1
  }
  let mut first = true
  while i + 3 < n {
    let dxa = self.stack[i]
    let dxb = self.stack[i + 1]
    let dyb = self.stack[i + 2]
    let dxc = self.stack[i + 3]
    let c1x = self.x + dxa
    let c1y = self.y + (if first { dy1 } else { 0.0 })
    let c2x = c1x + dxb
    let c2y = c1y + dyb
    let ex = c2x + dxc
    self.curve_to(c1x, c1y, c2x, c2y, ex, c2y)
    first = false
    i = i + 4
  }
  self.stack.clear()
}

///|
fn CffInterp::vvcurveto(self : CffInterp) -> Unit {
  let n = self.stack.length()
  let mut i = 0
  let mut dx1 = 0.0
  if n % 2 == 1 {
    dx1 = self.stack[0]
    i = 1
  }
  let mut first = true
  while i + 3 < n {
    let dya = self.stack[i]
    let dxb = self.stack[i + 1]
    let dyb = self.stack[i + 2]
    let dyc = self.stack[i + 3]
    let c1x = self.x + (if first { dx1 } else { 0.0 })
    let c1y = self.y + dya
    let c2x = c1x + dxb
    let c2y = c1y + dyb
    let ey = c2y + dyc
    self.curve_to(c1x, c1y, c2x, c2y, c2x, ey)
    first = false
    i = i + 4
  }
  self.stack.clear()
}

///|
// hvcurveto (start_v=false) / vhcurveto (start_v=true): alternating curves.
fn CffInterp::hvcurveto(self : CffInterp, start_v : Bool) -> Unit {
  let n = self.stack.length()
  let has_df = n % 4 == 1
  let groups = n / 4
  let mut vert = start_v
  let mut i = 0
  let mut g = 0
  while g < groups {
    let dxa = self.stack[i]
    let dxb = self.stack[i + 1]
    let dyb = self.stack[i + 2]
    let dyc = self.stack[i + 3]
    let last = g == groups - 1
    let df = if has_df && last { self.stack[i + 4] } else { 0.0 }
    if vert {
      let c1x = self.x
      let c1y = self.y + dxa
      let c2x = c1x + dxb
      let c2y = c1y + dyb
      let ex = c2x + dyc + df
      self.curve_to(c1x, c1y, c2x, c2y, ex, c2y)
    } else {
      let c1x = self.x + dxa
      let c1y = self.y
      let c2x = c1x + dxb
      let c2y = c1y + dyb
      let ey = c2y + dyc + df
      self.curve_to(c1x, c1y, c2x, c2y, c2x, ey)
    }
    vert = !vert
    i = i + 4
    g = g + 1
  }
  self.stack.clear()
}

///|
fn CffInterp::escape_op(self : CffInterp, op : Int) -> Unit {
  match op {
    34 => {
      // hflex: dx1 dx2 dy2 dx3 dx4 dx5 dx6
      if self.stack.length() >= 7 {
        let dx1 = self.stack[0]
        let dx2 = self.stack[1]
        let dy2 = self.stack[2]
        let dx3 = self.stack[3]
        let dx4 = self.stack[4]
        let dx5 = self.stack[5]
        let dx6 = self.stack[6]
        let c1x = self.x + dx1
        let c2x = c1x + dx2
        let c2y = self.y + dy2
        let p3x = c2x + dx3
        let c4x = p3x + dx4
        let c5x = c4x + dx5
        let ex = c5x + dx6
        self.curve_to(c1x, self.y, c2x, c2y, p3x, c2y)
        self.curve_to(c4x, c2y, c5x, self.y, ex, self.y)
      }
      self.stack.clear()
    }
    35 => {
      // flex: dx1..dx6 dy1..dy6 fd
      if self.stack.length() >= 13 {
        let dx1 = self.stack[0]
        let dy1 = self.stack[1]
        let dx2 = self.stack[2]
        let dy2 = self.stack[3]
        let dx3 = self.stack[4]
        let dy3 = self.stack[5]
        let dx4 = self.stack[6]
        let dy4 = self.stack[7]
        let dx5 = self.stack[8]
        let dy5 = self.stack[9]
        let dx6 = self.stack[10]
        let dy6 = self.stack[11]
        let c1x = self.x + dx1
        let c1y = self.y + dy1
        let c2x = c1x + dx2
        let c2y = c1y + dy2
        let p3x = c2x + dx3
        let p3y = c2y + dy3
        let c4x = p3x + dx4
        let c4y = p3y + dy4
        let c5x = c4x + dx5
        let c5y = c4y + dy5
        let ex = c5x + dx6
        let ey = c5y + dy6
        self.curve_to(c1x, c1y, c2x, c2y, p3x, p3y)
        self.curve_to(c4x, c4y, c5x, c5y, ex, ey)
      }
      self.stack.clear()
    }
    36 => {
      // hflex1: dx1 dy1 dx2 dy2 dx3 dx4 dx5 dy5 dx6
      if self.stack.length() >= 9 {
        let dx1 = self.stack[0]
        let dy1 = self.stack[1]
        let dx2 = self.stack[2]
        let dy2 = self.stack[3]
        let dx3 = self.stack[4]
        let dx4 = self.stack[5]
        let dx5 = self.stack[6]
        let dy5 = self.stack[7]
        let dx6 = self.stack[8]
        let c1x = self.x + dx1
        let c1y = self.y + dy1
        let c2x = c1x + dx2
        let c2y = c1y + dy2
        let p3x = c2x + dx3
        let p3y = c2y
        let c4x = p3x + dx4
        let c5x = c4x + dx5
        let c5y = p3y + dy5
        let ex = c5x + dx6
        self.curve_to(c1x, c1y, c2x, c2y, p3x, p3y)
        self.curve_to(c4x, p3y, c5x, c5y, ex, self.y)
      }
      self.stack.clear()
    }
    37 => {
      // flex1: dx1 dy1 dx2 dy2 dx3 dy3 dx4 dy4 dx5 dy5 d6
      if self.stack.length() >= 11 {
        let dx1 = self.stack[0]
        let dy1 = self.stack[1]
        let dx2 = self.stack[2]
        let dy2 = self.stack[3]
        let dx3 = self.stack[4]
        let dy3 = self.stack[5]
        let dx4 = self.stack[6]
        let dy4 = self.stack[7]
        let dx5 = self.stack[8]
        let dy5 = self.stack[9]
        let d6 = self.stack[10]
        let c1x = self.x + dx1
        let c1y = self.y + dy1
        let c2x = c1x + dx2
        let c2y = c1y + dy2
        let p3x = c2x + dx3
        let p3y = c2y + dy3
        let c4x = p3x + dx4
        let c4y = p3y + dy4
        let c5x = c4x + dx5
        let c5y = c4y + dy5
        let dx = c5x - self.x
        let dy = c5y - self.y
        let mut ex = c5x
        let mut ey = c5y
        if @tmath.abs_f(Float::from_double(dx)) > @tmath.abs_f(Float::from_double(dy)) {
          ex = c5x + d6
          ey = self.y
        } else {
          ex = self.x
          ey = c5y + d6
        }
        self.curve_to(c1x, c1y, c2x, c2y, p3x, p3y)
        self.curve_to(c4x, c4y, c5x, c5y, ex, ey)
      }
      self.stack.clear()
    }
    10 => {
      // add
      let b = self.pop()
      let a = self.pop()
      self.stack.push(a + b)
    }
    11 => {
      let b = self.pop()
      let a = self.pop()
      self.stack.push(a - b)
    }
    12 => {
      let b = self.pop()
      let a = self.pop()
      self.stack.push(if b == 0.0 { 0.0 } else { a / b })
    }
    24 => {
      let b = self.pop()
      let a = self.pop()
      self.stack.push(a * b)
    }
    9 => {
      let a = self.pop()
      self.stack.push(@tmath.abs_f(Float::from_double(a)).to_double())
    }
    14 => {
      let a = self.pop()
      self.stack.push(-a)
    }
    27 => {
      match self.stack.last() {
        Some(v) => self.stack.push(v)
        None => ()
      }
    }
    28 => {
      let n = self.stack.length()
      if n >= 2 {
        let t = self.stack[n - 1]
        self.stack[n - 1] = self.stack[n - 2]
        self.stack[n - 2] = t
      }
    }
    18 => {
      let _ = self.pop()
    }
    _ => ()
  }
}

///|
// Interpret glyph `gid` into path segments and a width (font units).
fn cff_glyph_segments(
  cff : CffData,
  gid : Int,
  coords : Array[Float],
) -> (Array[CffSeg], Int) {
  let (s, e) = cff_index_range(cff.bytes, cff.charstrings, gid)
  if e <= s {
    return ([], 0)
  }
  let interp = CffInterp::new(cff, gid, coords)
  interp.run(s, e)
  if interp.open {
    interp.segs.push(CffSeg::Close)
  }
  (interp.segs, interp.width)
}

///|
// Build a vector Path in font units (y-up) for COLR layer rendering.
fn cff_glyph_path_units(
  cff : CffData,
  gid : Int,
  coords : Array[Float],
) -> Path? {
  let (segs, _width) = cff_glyph_segments(cff, gid, coords)
  if segs.length() == 0 {
    return None
  }
  let pb = PathBuilder::new()
  let mut has = false
  for seg in segs {
    match seg {
      Move(x, y) => {
        let _ = pb.move_to(Float::from_double(x), Float::from_double(y))
        has = true
      }
      Line(x, y) => {
        let _ = pb.line_to(Float::from_double(x), Float::from_double(y))
      }
      Cubic(c1x, c1y, c2x, c2y, x, y) => {
        let _ = pb.cubic_to(
          Float::from_double(c1x),
          Float::from_double(c1y),
          Float::from_double(c2x),
          Float::from_double(c2y),
          Float::from_double(x),
          Float::from_double(y),
        )
      }
      Close => {
        let _ = pb.close()
      }
    }
  }
  if has {
    Some(pb.build())
  } else {
    None
  }
}

///|
fn flatten_cff_cubic(
  edges : Array[RasterEdge],
  ax : Double,
  ay : Double,
  bx : Double,
  by : Double,
  cx : Double,
  cy : Double,
  dx : Double,
  dy : Double,
  depth : Int,
) -> Unit {
  // Flatness test: max control-point deviation from the chord.
  let ux = 3.0 * bx - 2.0 * ax - dx
  let uy = 3.0 * by - 2.0 * ay - dy
  let vx = 3.0 * cx - 2.0 * dx - ax
  let vy = 3.0 * cy - 2.0 * dy - ay
  let m = @tmath.max_f(
    Float::from_double(ux * ux + uy * uy),
    Float::from_double(vx * vx + vy * vy),
  )
  if depth >= 8 || m.to_double() <= 0.06 {
    edges.push({ x0: ax, y0: ay, x1: dx, y1: dy })
    return
  }
  let abx = (ax + bx) * 0.5
  let aby = (ay + by) * 0.5
  let bcx = (bx + cx) * 0.5
  let bcy = (by + cy) * 0.5
  let cdx = (cx + dx) * 0.5
  let cdy = (cy + dy) * 0.5
  let abcx = (abx + bcx) * 0.5
  let abcy = (aby + bcy) * 0.5
  let bcdx = (bcx + cdx) * 0.5
  let bcdy = (bcy + cdy) * 0.5
  let mx = (abcx + bcdx) * 0.5
  let my = (abcy + bcdy) * 0.5
  flatten_cff_cubic(edges, ax, ay, abx, aby, abcx, abcy, mx, my, depth + 1)
  flatten_cff_cubic(edges, mx, my, bcdx, bcdy, cdx, cdy, dx, dy, depth + 1)
}

///|
// Collect flattened edges for a CFF glyph, transformed to device space (y-down).
fn cff_collect_edges(
  cff : CffData,
  gid : Int,
  scale : Double,
  ox : Double,
  oy : Double,
  coords : Array[Float],
  edges : Array[RasterEdge],
) -> Unit {
  let (segs, _width) = cff_glyph_segments(cff, gid, coords)
  let tx = fn(x : Double) { ox + x * scale }
  let ty = fn(y : Double) { oy - y * scale }
  let mut sx = 0.0
  let mut sy = 0.0
  let mut px = 0.0
  let mut py = 0.0
  for seg in segs {
    match seg {
      Move(x, y) => {
        sx = tx(x)
        sy = ty(y)
        px = sx
        py = sy
      }
      Line(x, y) => {
        let nx = tx(x)
        let ny = ty(y)
        edges.push({ x0: px, y0: py, x1: nx, y1: ny })
        px = nx
        py = ny
      }
      Cubic(c1x, c1y, c2x, c2y, x, y) => {
        let nx = tx(x)
        let ny = ty(y)
        flatten_cff_cubic(edges, px, py, tx(c1x), ty(c1y), tx(c2x), ty(c2y), nx, ny, 0)
        px = nx
        py = ny
      }
      Close => {
        if px != sx || py != sy {
          edges.push({ x0: px, y0: py, x1: sx, y1: sy })
        }
        px = sx
        py = sy
      }
    }
  }
}

///|
// Build a vector Path (cubic, y-down at size_px) for a CFF glyph.
fn cff_glyph_path(
  cff : CffData,
  gid : Int,
  size_px : Float,
  upem : Int,
  coords : Array[Float],
) -> Path? {
  let (segs, _width) = cff_glyph_segments(cff, gid, coords)
  if segs.length() == 0 {
    return None
  }
  let scale = size_px.to_double() / upem.to_double()
  let pb = PathBuilder::new()
  let mut has = false
  for seg in segs {
    match seg {
      Move(x, y) => {
        let _ = pb.move_to(Float::from_double(x * scale), Float::from_double(-y * scale))
        has = true
      }
      Line(x, y) => {
        let _ = pb.line_to(Float::from_double(x * scale), Float::from_double(-y * scale))
      }
      Cubic(c1x, c1y, c2x, c2y, x, y) => {
        let _ = pb.cubic_to(
          Float::from_double(c1x * scale),
          Float::from_double(-c1y * scale),
          Float::from_double(c2x * scale),
          Float::from_double(-c2y * scale),
          Float::from_double(x * scale),
          Float::from_double(-y * scale),
        )
      }
      Close => {
        let _ = pb.close()
      }
    }
  }
  if has {
    Some(pb.build())
  } else {
    None
  }
}