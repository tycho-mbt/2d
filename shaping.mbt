// Minimal shaping subset:
// - Latin ligatures first use real GSUB `liga` lookups (glyph-id rendering);
//   fonts without liga fall back to Unicode presentation forms (U+FB00..FB06).
// - Arabic joining uses GSUB init/medi/fina/isol (and rlig for lam-alef),
//   falling back to Arabic Presentation Forms-B when the face has no GSUB.
//
// This keeps the default pipeline pure MoonBit. Latin ligatures carry a source
// range so caret/selection mapping stays monotonic. GPOS `kern` is read
// separately; Indic clusters remain future work.

///|
priv struct ShapedChar {
  cp : Int
  source_start : Int
  source_end : Int
  glyph_id : Int
  is_newline : Bool
  is_space : Bool
}

///|
fn shaping_is_space(cp : Int) -> Bool {
  cp == 32 || cp == 9
}

///|
fn is_devanagari(cp : Int) -> Bool {
  cp >= 0x0900 && cp <= 0x097F
}

///|
fn is_deva_consonant(cp : Int) -> Bool {
  (cp >= 0x0915 && cp <= 0x0939) || (cp >= 0x0958 && cp <= 0x095F)
}

///|
fn is_deva_matra(cp : Int) -> Bool {
  cp == 0x094D ||
  (cp >= 0x093E && cp <= 0x094C) ||
  cp == 0x094E ||
  cp == 0x094F ||
  (cp >= 0x0955 && cp <= 0x0957) ||
  cp == 0x0962 ||
  cp == 0x0963
}

///|
fn shaping_is_transparent(cp : Int) -> Bool {
  (cp >= 0x064B && cp <= 0x065F) ||
  cp == 0x0670 ||
  (cp >= 0x06D6 && cp <= 0x06ED)
}

///|
// 0 = non-Arabic, 1 = right-joining, 2 = dual-joining, 3 = transparent.
fn arabic_joining_type(cp : Int) -> Int {
  if shaping_is_transparent(cp) {
    return 3
  }
  match cp {
    0x0621 => 0
    0x0622 | 0x0623 | 0x0624 | 0x0625 | 0x0627 | 0x0629 | 0x062F |
    0x0630 | 0x0631 | 0x0632 | 0x0648 | 0x0649 => 1
    0x0626 | 0x0628 | 0x062A | 0x062B | 0x062C | 0x062D | 0x062E |
    0x0633 | 0x0634 | 0x0635 | 0x0636 | 0x0637 | 0x0638 | 0x0639 |
    0x063A | 0x0641 | 0x0642 | 0x0643 | 0x0644 | 0x0645 | 0x0646 |
    0x0647 | 0x064A => 2
    _ => 0
  }
}

///|
fn dual_form(base : Int, form : Int) -> Int? {
  match form {
    0 => Some(base)
    1 => Some(base + 1)
    2 => Some(base + 2)
    3 => Some(base + 3)
    _ => None
  }
}

///|
fn right_form(base : Int, form : Int) -> Int? {
  match form {
    0 => Some(base)
    1 => Some(base + 1)
    _ => None
  }
}

///|
fn arabic_presentation(cp : Int, form : Int) -> Int? {
  match cp {
    0x0621 => if form == 0 { Some(0xFE80) } else { None }
    0x0622 => right_form(0xFE81, form)
    0x0623 => right_form(0xFE83, form)
    0x0624 => right_form(0xFE85, form)
    0x0625 => right_form(0xFE87, form)
    0x0626 => dual_form(0xFE89, form)
    0x0627 => right_form(0xFE8D, form)
    0x0628 => dual_form(0xFE8F, form)
    0x0629 => right_form(0xFE93, form)
    0x062A => dual_form(0xFE95, form)
    0x062B => dual_form(0xFE99, form)
    0x062C => dual_form(0xFE9D, form)
    0x062D => dual_form(0xFEA1, form)
    0x062E => dual_form(0xFEA5, form)
    0x062F => right_form(0xFEA9, form)
    0x0630 => right_form(0xFEAB, form)
    0x0631 => right_form(0xFEAD, form)
    0x0632 => right_form(0xFEAF, form)
    0x0633 => dual_form(0xFEB1, form)
    0x0634 => dual_form(0xFEB5, form)
    0x0635 => dual_form(0xFEB9, form)
    0x0636 => dual_form(0xFEBD, form)
    0x0637 => dual_form(0xFEC1, form)
    0x0638 => dual_form(0xFEC5, form)
    0x0639 => dual_form(0xFEC9, form)
    0x063A => dual_form(0xFECD, form)
    0x0641 => dual_form(0xFED1, form)
    0x0642 => dual_form(0xFED5, form)
    0x0643 => dual_form(0xFED9, form)
    0x0644 => dual_form(0xFEDD, form)
    0x0645 => dual_form(0xFEE1, form)
    0x0646 => dual_form(0xFEE5, form)
    0x0647 => dual_form(0xFEE9, form)
    0x0648 => right_form(0xFEED, form)
    0x0649 => right_form(0xFEEF, form)
    0x064A => dual_form(0xFEF1, form)
    _ => None
  }
}

///|
fn shape_latin_ligature(
  font : FontFace,
  cps : Array[Int],
  i : Int,
) -> (Int, Int)? {
  let n = cps.length()
  if i + 2 < n &&
    cps[i] == 102 &&
    cps[i + 1] == 102 &&
    cps[i + 2] == 105 &&
    font.has_glyph(0xFB03) {
    return Some((0xFB03, 3))
  }
  if i + 2 < n &&
    cps[i] == 102 &&
    cps[i + 1] == 102 &&
    cps[i + 2] == 108 &&
    font.has_glyph(0xFB04) {
    return Some((0xFB04, 3))
  }
  if i + 1 < n && cps[i] == 102 && cps[i + 1] == 102 && font.has_glyph(0xFB00) {
    return Some((0xFB00, 2))
  }
  if i + 1 < n && cps[i] == 102 && cps[i + 1] == 105 && font.has_glyph(0xFB01) {
    return Some((0xFB01, 2))
  }
  if i + 1 < n && cps[i] == 102 && cps[i + 1] == 108 && font.has_glyph(0xFB02) {
    return Some((0xFB02, 2))
  }
  if i + 1 < n && cps[i] == 115 && cps[i + 1] == 116 && font.has_glyph(0xFB06) {
    return Some((0xFB06, 2))
  }
  None
}

///|
fn shape_run(font : FontFace, text : String) -> Array[ShapedChar] {
  shape_run_features(font, text, [])
}

///|
fn is_thai_lao(cp : Int) -> Bool {
  (cp >= 0x0E00 && cp <= 0x0E7F) || (cp >= 0x0E80 && cp <= 0x0EFF)
}

///|
fn shape_run_features(
  font : FontFace,
  text : String,
  features : Array[FontFeature],
) -> Array[ShapedChar] {
  let cps : Array[Int] = []
  for ch in text {
    cps.push(ch.to_int())
  }
  let n = cps.length()
  let types = Array::make(n, 0)
  for i = 0; i < n; i = i + 1 {
    types[i] = arabic_joining_type(cps[i])
  }
  let joins_prev = Array::make(n, false)
  let joins_next = Array::make(n, false)
  for i = 0; i < n; i = i + 1 {
    if types[i] == 1 || types[i] == 2 {
      let mut p = i - 1
      while p >= 0 && types[p] == 3 {
        p = p - 1
      }
      if p >= 0 && types[p] == 2 {
        joins_prev[i] = true
      }
      if types[i] == 2 {
        let mut q = i + 1
        while q < n && types[q] == 3 {
          q = q + 1
        }
        if q < n && (types[q] == 1 || types[q] == 2) {
          joins_next[i] = true
        }
      }
    }
  }

  let out : Array[ShapedChar] = []
  let mut i = 0
  while i < n {
    let cp = cps[i]
    let is_nl = cp == 10
    if is_nl || shaping_is_space(cp) {
      out.push({
        cp,
        source_start: i,
        source_end: i + 1,
        glyph_id: 0,
        is_newline: is_nl,
        is_space: shaping_is_space(cp),
      })
      i = i + 1
      continue
    }
    // Devanagari subset: move the pre-base i-matra before the base consonant,
    // then apply the common GSUB features (half/cjct/akhn/pres/...).
    if is_devanagari(cp) {
      let start = i
      let mut j = i
      while j < n && is_devanagari(cps[j]) {
        j = j + 1
      }
      let mut order : Array[Int] = []
      for k = start; k < j; k = k + 1 {
        order.push(k)
      }
      let mut mi = -1
      for k = 0; k < order.length(); k = k + 1 {
        if cps[order[k]] == 0x093F {
          mi = k
          break
        }
      }
      if mi > 0 {
        let mut base = mi - 1
        while base >= 0 && !is_deva_consonant(cps[order[base]]) {
          base = base - 1
        }
        if base >= 0 {
          let matra = order[mi]
          let next_order : Array[Int] = []
          for k = 0; k < base; k = k + 1 {
            next_order.push(order[k])
          }
          next_order.push(matra)
          for k = base; k < mi; k = k + 1 {
            next_order.push(order[k])
          }
          for k = mi + 1; k < order.length(); k = k + 1 {
            next_order.push(order[k])
          }
          order = next_order
        }
      }
      let cluster_of = Array::make(j - start, 0)
      let mut cluster_base = -1
      for k = start; k < j; k = k + 1 {
        if is_deva_consonant(cps[k]) {
          cluster_base = k
        }
        cluster_of[k - start] = if cluster_base >= 0 { cluster_base } else { k }
      }
      let run_cps : Array[Int] = []
      let run_src : Array[Int] = []
      let run_cluster : Array[Int] = []
      let gids : Array[Int] = []
      for k in order {
        let cpk = cps[k]
        run_cps.push(cpk)
        run_src.push(k)
        run_cluster.push(cluster_of[k - start])
        gids.push(font.glyph_id(cpk))
      }
      let shaped = font.india_shape(
        gids,
        [
          "nukt", "akhn", "rphf", "blwf", "half", "vatu", "cjct", "pres",
          "abvs", "blws", "psts", "haln",
        ],
      )
      let mut run_out : Array[ShapedChar] = []
      let mut idx = 0
      for pair in shaped {
        let (gid, comps) = pair
        if idx >= run_cps.length() {
          break
        }
        let mut ce = idx + comps
        if ce > run_cps.length() {
          ce = run_cps.length()
        }
        if ce <= idx {
          ce = idx + 1
        }
        run_out.push({
          cp: run_cps[idx],
          source_start: run_cluster[idx],
          source_end: run_cluster[idx] + 1,
          glyph_id: gid,
          is_newline: false,
          is_space: false,
        })
        idx = ce
      }
      // Matras belong to the base consonant/ligature cluster: pre-base i
      // attaches to the following base, other matras to the preceding one.
      let fixed : Array[ShapedChar] = []
      for k = 0; k < run_out.length(); k = k + 1 {
        let sc = run_out[k]
        if is_deva_matra(sc.cp) {
          let src = if sc.cp == 0x093F && k + 1 < run_out.length() {
            run_out[k + 1].source_start
          } else if k > 0 {
            run_out[k - 1].source_start
          } else {
            sc.source_start
          }
          fixed.push({ ..sc, source_start: src, source_end: src + 1 })
        } else {
          fixed.push(sc)
        }
      }
      run_out = fixed
      // Reph: Ra+virama forms a reph glyph that is placed after the base
      // consonant, not at its logical position.
      let mut reph_src = -1
      for k = start; k + 1 < j; k = k + 1 {
        if cps[k] == 0x0930 && cps[k + 1] == 0x094D {
          reph_src = k
          break
        }
      }
      if reph_src >= 0 {
        let mut ri = -1
        for k = 0; k < run_out.length(); k = k + 1 {
          if run_out[k].cp == 0x0930 &&
            run_out[k].glyph_id != font.glyph_id(0x0930) {
            ri = k
            break
          }
        }
        if ri >= 0 {
          // Reph cluster: its own position unless it follows a conjunct, in
          // which case it belongs to that conjunct's syllable start.
          let mut reph_cluster = reph_src
          let mut q = reph_src - 2
          while q - 1 >= start && cps[q - 1] == 0x094D {
            q = q - 2
          }
          if q >= start && is_deva_consonant(cps[q]) {
            reph_cluster = run_cluster[q]
          }
          // Glyphs after the reph belong to the reph syllable.
          let adjusted : Array[ShapedChar] = []
          for sc in run_out {
            if sc.source_start >= reph_src {
              adjusted.push({
                ..sc,
                source_start: reph_cluster,
                source_end: reph_cluster + 1,
              })
            } else {
              adjusted.push(sc)
            }
          }
          run_out = adjusted
          let r0 = run_out.remove(ri)
          let r = {
            ..r0,
            source_start: reph_cluster,
            source_end: reph_cluster + 1,
          }
          run_out.push(r)
        }
      }
      for sc in run_out {
        out.push(sc)
      }
      i = j
      continue
    }
    // Arabic run: ccmp decomposition + joining forms + rlig + calt + marks.
    if types[i] != 0 {
      let mut j = i
      while j < n && types[j] != 0 {
        j = j + 1
      }
      for sc in shape_arabic_cx(font, cps, i, j, types, joins_prev, joins_next) {
        out.push(sc)
      }
      i = j
      continue
    }
    // Thai/Lao run: Sara Am decomposition + mark cluster merging.
    if is_thai_lao(cp) {
      let mut j = i
      while j < n && is_thai_lao(cps[j]) {
        j = j + 1
      }
      for sc in shape_thai_cx(font, cps, i, j) {
        out.push(sc)
      }
      i = j
      continue
    }
    // Default run (Latin/Cyrillic/Greek/CJK/...): standard features + toggles.
    {
      let mut j = i
      while j < n &&
        types[j] == 0 &&
        !is_devanagari(cps[j]) &&
        !is_thai_lao(cps[j]) &&
        cps[j] != 10 &&
        !shaping_is_space(cps[j]) {
        j = j + 1
      }
      if j > i {
        for sc in shape_default_cx(font, cps, i, j, features) {
          out.push(sc)
        }
        i = j
        continue
      }
    }
    out.push({
      cp,
      source_start: i,
      source_end: i + 1,
      glyph_id: font.glyph_id(cp),
      is_newline: false,
      is_space: false,
    })
    i = i + 1
  }
  out
}
