// Complex-script shaping on a cluster-aware glyph buffer (HarfBuzz-style).
//
// Arabic runs apply `ccmp` decomposition, joining forms (with a presentation
// form fallback for fonts lacking the isol/fina/medi/init features), `rlig`
// and `calt`; Thai/Lao runs decompose Sara Am; Latin/default runs apply the
// standard feature set plus user `FontFeature` toggles. A final pass merges
// combining-mark clusters into their base so caret/selection and the HarfBuzz
// corpus gate see one cluster per grapheme. Devanagari keeps its dedicated
// syllable state machine in shaping.mbt.

///|
// Working glyph for the complex shapers. `cp` is the source codepoint used for
// fallback rasterization / color-bitmap lookup; `cluster` is the source index.
priv struct CxGlyph {
  gid : Int
  mut cluster : Int
  mut cp : Int
  comps : Int
}

///|
fn cx_to_shape(buf : Array[CxGlyph]) -> Array[ShapeGlyph] {
  let out : Array[ShapeGlyph] = []
  for g in buf {
    out.push({ gid: g.gid, cluster: g.cluster, comps: g.comps })
  }
  out
}

///|
// Rebuild CxGlyphs from a shaped buffer, re-deriving cp from the cluster's
// source codepoint (substitution products inherit their source character).
fn cx_from_shape(
  shaped : Array[ShapeGlyph],
  cps : Array[Int],
) -> Array[CxGlyph] {
  let out : Array[CxGlyph] = []
  for g in shaped {
    let cp = if g.cluster >= 0 && g.cluster < cps.length() {
      cps[g.cluster]
    } else {
      0
    }
    out.push({ gid: g.gid, cluster: g.cluster, cp, comps: g.comps })
  }
  out
}

///|
// Unicode combining-mark fallback when the face has no GDEF glyph classes.
fn cx_unicode_mark(cp : Int) -> Bool {
  (cp >= 0x0300 && cp <= 0x036F) ||
  (cp >= 0x064B && cp <= 0x065F) ||
  cp == 0x0670 ||
  (cp >= 0x06D6 && cp <= 0x06ED) ||
  (cp >= 0x093C && cp <= 0x094D) ||
  (cp >= 0x0951 && cp <= 0x0957) ||
  (cp >= 0x0E31 && cp <= 0x0E3A) ||
  (cp >= 0x0E47 && cp <= 0x0E4E) ||
  (cp >= 0x0EB1 && cp <= 0x0EBC) ||
  (cp >= 0x0EC8 && cp <= 0x0ECD) ||
  (cp >= 0x20D0 && cp <= 0x20F0) ||
  (cp >= 0xFE00 && cp <= 0xFE0F) ||
  (cp >= 0xFE20 && cp <= 0xFE2F)
}

///|
fn cx_is_mark(font : FontFace, g : CxGlyph) -> Bool {
  match font.gdef {
    Some(gd) => gd.glyph_class(g.gid) == 3
    None => cx_unicode_mark(g.cp)
  }
}

///|
// Merge combining marks into the preceding base glyph's cluster (UAX #29
// grapheme semantics, matching HarfBuzz's default cluster level).
fn cx_merge_marks(font : FontFace, buf : Array[CxGlyph]) -> Unit {
  let mut base_cluster = -1
  for g in buf {
    if cx_is_mark(font, g) {
      if base_cluster >= 0 {
        g.cluster = base_cluster
      }
    } else {
      base_cluster = g.cluster
    }
  }
}

///|
fn cx_to_shaped(buf : Array[CxGlyph]) -> Array[ShapedChar] {
  let out : Array[ShapedChar] = []
  for g in buf {
    out.push({
      cp: g.cp,
      source_start: g.cluster,
      source_end: g.cluster + g.comps,
      glyph_id: g.gid,
      is_newline: false,
      is_space: false,
    })
  }
  out
}

///|
fn cx_build(font : FontFace, cps : Array[Int], start : Int, end : Int) -> Array[CxGlyph] {
  let out : Array[CxGlyph] = []
  for i = start; i < end; i = i + 1 {
    out.push({ gid: font.glyph_id(cps[i]), cluster: i, cp: cps[i], comps: 1 })
  }
  out
}

///|
// Apply a GSUB feature pipeline to a CxGlyph buffer via the cluster engine.
fn cx_apply_features(
  font : FontFace,
  script : String,
  tags : Array[String],
  buf : Array[CxGlyph],
  cps : Array[Int],
) -> Array[CxGlyph] {
  match font.gsub {
    Some(g) => cx_from_shape(g.shape_features(script, tags, cx_to_shape(buf)), cps)
    None => buf
  }
}

///|
// Arabic joining form for a source index: 0 isol, 1 fina, 2 init, 3 medi.
fn arab_form_at(
  types : Array[Int],
  joins_prev : Array[Bool],
  joins_next : Array[Bool],
  i : Int,
) -> Int {
  if types[i] != 1 && types[i] != 2 {
    return 0
  }
  if joins_prev[i] && joins_next[i] {
    3
  } else if joins_prev[i] {
    1
  } else if joins_next[i] {
    2
  } else {
    0
  }
}

///|
// Full Arabic shaper: ccmp -> joining forms -> rlig -> calt -> mark merge.
fn shape_arabic_cx(
  font : FontFace,
  cps : Array[Int],
  start : Int,
  end : Int,
  types : Array[Int],
  joins_prev : Array[Bool],
  joins_next : Array[Bool],
) -> Array[ShapedChar] {
  let mut buf = cx_build(font, cps, start, end)
  let g = font.gsub
  // ccmp decomposition (e.g. Noto Naskh beh -> dotless beh + dot below).
  buf = cx_apply_features(font, "arab", ["ccmp", "locl"], buf, cps)
  match g {
    Some(gd) => {
      let isol = gd.lookups_for("arab", "isol")
      let fina = gd.lookups_for("arab", "fina")
      let init = gd.lookups_for("arab", "init")
      let medi = gd.lookups_for("arab", "medi")
      let joined : Array[CxGlyph] = []
      for cg in buf {
        let src = cg.cluster
        if src >= start &&
          src < end &&
          (types[src] == 1 || types[src] == 2) &&
          !cx_is_mark(font, cg) {
          let form = arab_form_at(types, joins_prev, joins_next, src)
          let lookups = if form == 1 {
            fina
          } else if form == 2 {
            init
          } else if form == 3 {
            medi
          } else {
            isol
          }
          // Apply the joining feature with the full engine (init/medi/fina may
          // carry type-2 decomposition lookups, not just single substitution).
          let one : Array[ShapeGlyph] = [
            { gid: cg.gid, cluster: cg.cluster, comps: cg.comps },
          ]
          let res = gd.shape_lookups(lookups, one)
          if res.length() == 1 && res[0].gid == cg.gid {
            // Font lacks this joining feature: fall back to presentation forms.
            let mut ng = cg.gid
            let mut ncp = cg.cp
            match arabic_presentation(cps[src], form) {
              Some(pres) =>
                if font.has_glyph(pres) {
                  ng = font.glyph_id(pres)
                  ncp = pres
                }
              None => ()
            }
            joined.push({ gid: ng, cluster: cg.cluster, cp: ncp, comps: cg.comps })
          } else {
            for r in res {
              let rcp = if r.cluster >= 0 && r.cluster < cps.length() {
                cps[r.cluster]
              } else {
                cg.cp
              }
              joined.push({ gid: r.gid, cluster: r.cluster, cp: rcp, comps: r.comps })
            }
          }
        } else {
          joined.push(cg)
        }
      }
      buf = joined
      // Presentation-form fallbacks override the source codepoint; remember
      // them so the rlig/calt passes (which re-derive cp from cluster) keep them.
      let cp_override : Map[Int, Int] = Map([])
      for cg in buf {
        if cg.comps == 1 &&
          cg.cluster >= 0 &&
          cg.cluster < cps.length() &&
          cg.cp != cps[cg.cluster] {
          cp_override[cg.cluster] = cg.cp
        }
      }
      // rlig (lam-alef etc.) then contextual alternates.
      buf = cx_from_shape(
        gd.shape_lookups(gd.lookups_for("arab", "rlig"), cx_to_shape(buf)),
        cps,
      )
      buf = cx_from_shape(
        gd.shape_lookups(gd.lookups_for("arab", "calt"), cx_to_shape(buf)),
        cps,
      )
      for cg in buf {
        if cg.comps == 1 {
          match cp_override.get(cg.cluster) {
            Some(ocp) => cg.cp = ocp
            None => ()
          }
        }
      }
    }
    None => ()
  }
  cx_merge_marks(font, buf)
  cx_to_shaped(buf)
}

///|
// Thai/Lao shaper: decompose Sara Am (U+0E33 / U+0EB3) into Nikhahit + Sara Aa,
// apply ccmp/liga, then merge mark clusters.
fn shape_thai_cx(
  font : FontFace,
  cps : Array[Int],
  start : Int,
  end : Int,
) -> Array[ShapedChar] {
  let mut buf : Array[CxGlyph] = []
  for i = start; i < end; i = i + 1 {
    let cp = cps[i]
    if cp == 0x0E33 {
      // Thai Sara Am -> Nikhahit (above) + Sara Aa (spacing).
      buf.push({ gid: font.glyph_id(0x0E4D), cluster: i, cp: 0x0E4D, comps: 1 })
      buf.push({ gid: font.glyph_id(0x0E32), cluster: i, cp: 0x0E32, comps: 1 })
    } else if cp == 0x0EB3 {
      // Lao Sara Am -> Nikhahit + Sara Aa.
      buf.push({ gid: font.glyph_id(0x0ECD), cluster: i, cp: 0x0ECD, comps: 1 })
      buf.push({ gid: font.glyph_id(0x0EB2), cluster: i, cp: 0x0EB2, comps: 1 })
    } else {
      buf.push({ gid: font.glyph_id(cp), cluster: i, cp, comps: 1 })
    }
  }
  buf = cx_apply_features(font, "thai", ["ccmp", "liga"], buf, cps)
  cx_merge_marks(font, buf)
  cx_to_shaped(buf)
}

///|
// Default (Latin/Cyrillic/Greek/...) shaper: standard OpenType feature set plus
// user feature toggles. `features` carries (tag, value) pairs; value 0 disables
// a default feature, value >= 1 enables an optional one.
fn shape_default_cx(
  font : FontFace,
  cps : Array[Int],
  start : Int,
  end : Int,
  features : Array[FontFeature],
) -> Array[ShapedChar] {
  let mut buf = cx_build(font, cps, start, end)
  // Default global features, in HarfBuzz's rough application order.
  let tags : Array[String] = ["ccmp", "locl", "liga", "clig", "calt"]
  let disabled : Array[String] = []
  let extra : Array[String] = []
  for f in features {
    if f.value == 0 {
      disabled.push(f.tag)
    } else {
      extra.push(f.tag)
    }
  }
  let ordered : Array[String] = []
  for t in tags {
    let mut off = false
    for d in disabled {
      if d == t {
        off = true
      }
    }
    if !off {
      ordered.push(t)
    }
  }
  // Optional/alternate features (dlig, hlig, smcp, tnum, ss01, ...) run after
  // the required set so substitutions see the ligature-free base forms.
  for t in extra {
    ordered.push(t)
  }
  let script = font_script_tag(cps, start, end)
  buf = cx_apply_features(font, script, ordered, buf, cps)
  cx_merge_marks(font, buf)
  cx_to_shaped(buf)
}

///|
// Pick a GSUB script tag from the run's dominant codepoint range.
fn font_script_tag(cps : Array[Int], start : Int, end : Int) -> String {
  for i = start; i < end; i = i + 1 {
    let cp = cps[i]
    if (cp >= 0x0400 && cp <= 0x04FF) || (cp >= 0x0500 && cp <= 0x052F) {
      return "cyrl"
    }
    if cp >= 0x0370 && cp <= 0x03FF {
      return "grek"
    }
    if cp >= 0x0590 && cp <= 0x05FF {
      return "hebr"
    }
    if (cp >= 0x4E00 && cp <= 0x9FFF) || (cp >= 0x3040 && cp <= 0x30FF) {
      return "hani"
    }
    if cp >= 0xAC00 && cp <= 0xD7AF {
      return "hang"
    }
  }
  "latn"
}