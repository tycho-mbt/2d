// Compact Unicode property tables for UAX #9 (BiDi bracket mirroring), UAX #14
// (line breaking) and UAX #29 (grapheme clusters). The tables are hand-packed
// interval ranges covering the scripts Tycho shapes (Latin, Greek, Cyrillic,
// Hebrew, Arabic, Devanagari, Thai, CJK, punctuation and combining marks) so no
// ICU C dependency is needed. They are intentionally conservative: unknown
// codepoints fall back to the alphabetic / other-neutral defaults.

///|
// UAX #9 BD16 bracket mirroring: map a paired bracket to its mirror image (or
// itself when unpaired). Used when rendering RTL runs so opening/closing
// brackets face the correct direction.
pub fn bidi_mirror(cp : Int) -> Int {
  match cp {
    0x0028 => 0x0029
    0x0029 => 0x0028
    0x003C => 0x003E
    0x003E => 0x003C
    0x005B => 0x005D
    0x005D => 0x005B
    0x007B => 0x007D
    0x007D => 0x007B
    0x00AB => 0x00BB
    0x00BB => 0x00AB
    0x2018 => 0x201B
    0x201B => 0x2018
    0x201C => 0x201F
    0x201F => 0x201C
    0x2039 => 0x203A
    0x203A => 0x2039
    0x2045 => 0x2046
    0x2046 => 0x2045
    0x207D => 0x207E
    0x207E => 0x207D
    0x208D => 0x208E
    0x208E => 0x208D
    0x2308 => 0x2309
    0x2309 => 0x2308
    0x230A => 0x230B
    0x230B => 0x230A
    0x2329 => 0x232A
    0x232A => 0x2329
    0x2768 => 0x2769
    0x2769 => 0x2768
    0x276A => 0x276B
    0x276B => 0x276A
    0x276C => 0x276D
    0x276D => 0x276C
    0x276E => 0x276F
    0x276F => 0x276E
    0x2770 => 0x2771
    0x2771 => 0x2770
    0x2772 => 0x2773
    0x2773 => 0x2772
    0x2774 => 0x2775
    0x2775 => 0x2774
    0x27E6 => 0x27E7
    0x27E7 => 0x27E6
    0x27E8 => 0x27E9
    0x27E9 => 0x27E8
    0x27EA => 0x27EB
    0x27EB => 0x27EA
    0x2985 => 0x2986
    0x2986 => 0x2985
    0x2987 => 0x2988
    0x2988 => 0x2987
    0x2989 => 0x298A
    0x298A => 0x2989
    0x298B => 0x298C
    0x298C => 0x298B
    0x298D => 0x2990
    0x2990 => 0x298D
    0x298E => 0x298F
    0x298F => 0x298E
    0x2991 => 0x2992
    0x2992 => 0x2991
    0x2993 => 0x2994
    0x2994 => 0x2993
    0x2995 => 0x2996
    0x2996 => 0x2995
    0x2997 => 0x2998
    0x2998 => 0x2997
    0x29D8 => 0x29D9
    0x29D9 => 0x29D8
    0x29DA => 0x29DB
    0x29DB => 0x29DA
    0x29FC => 0x29FD
    0x29FD => 0x29FC
    0x2E22 => 0x2E23
    0x2E23 => 0x2E22
    0x2E24 => 0x2E25
    0x2E25 => 0x2E24
    0x2E26 => 0x2E27
    0x2E27 => 0x2E26
    0x2E28 => 0x2E29
    0x2E29 => 0x2E28
    0x3008 => 0x3009
    0x3009 => 0x3008
    0x300A => 0x300B
    0x300B => 0x300A
    0x300C => 0x300D
    0x300D => 0x300C
    0x300E => 0x300F
    0x300F => 0x300E
    0x3010 => 0x3011
    0x3011 => 0x3010
    0x3014 => 0x3015
    0x3015 => 0x3014
    0x3016 => 0x3017
    0x3017 => 0x3016
    0x3018 => 0x3019
    0x3019 => 0x3018
    0x301A => 0x301B
    0x301B => 0x301A
    0xFE59 => 0xFE5A
    0xFE5A => 0xFE59
    0xFE5B => 0xFE5C
    0xFE5C => 0xFE5B
    0xFE5D => 0xFE5E
    0xFE5E => 0xFE5D
    0xFE64 => 0xFE65
    0xFE65 => 0xFE64
    0xFF08 => 0xFF09
    0xFF09 => 0xFF08
    0xFF1C => 0xFF1E
    0xFF1E => 0xFF1C
    0xFF3B => 0xFF3D
    0xFF3D => 0xFF3B
    0xFF5B => 0xFF5D
    0xFF5D => 0xFF5B
    0xFF5F => 0xFF60
    0xFF60 => 0xFF5F
    0xFF62 => 0xFF63
    0xFF63 => 0xFF62
    _ => cp
  }
}

///|
// True for codepoints that have a distinct bidi mirror (paired brackets).
pub fn bidi_is_bracket(cp : Int) -> Bool {
  bidi_mirror(cp) != cp
}

///|
// UAX #29 grapheme-cluster extend: combining marks (Mn/Me) and a few spacing
// marks that attach to the preceding base. Used to keep clusters intact.
pub fn is_grapheme_extend(cp : Int) -> Bool {
  (cp >= 0x0300 && cp <= 0x036F) ||
  (cp >= 0x0483 && cp <= 0x0489) ||
  (cp >= 0x0591 && cp <= 0x05BD) ||
  cp == 0x05BF ||
  (cp >= 0x05C1 && cp <= 0x05C2) ||
  (cp >= 0x05C4 && cp <= 0x05C5) ||
  cp == 0x05C7 ||
  (cp >= 0x0610 && cp <= 0x061A) ||
  (cp >= 0x064B && cp <= 0x065F) ||
  cp == 0x0670 ||
  (cp >= 0x06D6 && cp <= 0x06DC) ||
  (cp >= 0x06DF && cp <= 0x06E4) ||
  (cp >= 0x06E7 && cp <= 0x06E8) ||
  (cp >= 0x06EA && cp <= 0x06ED) ||
  cp == 0x0711 ||
  (cp >= 0x0730 && cp <= 0x074A) ||
  (cp >= 0x07A6 && cp <= 0x07B0) ||
  (cp >= 0x07EB && cp <= 0x07F3) ||
  (cp >= 0x0816 && cp <= 0x0819) ||
  (cp >= 0x081B && cp <= 0x0823) ||
  (cp >= 0x0825 && cp <= 0x0827) ||
  (cp >= 0x0829 && cp <= 0x082D) ||
  (cp >= 0x0859 && cp <= 0x085B) ||
  (cp >= 0x08E3 && cp <= 0x0903) ||
  cp == 0x093A ||
  cp == 0x093C ||
  (cp >= 0x093E && cp <= 0x094F) ||
  (cp >= 0x0951 && cp <= 0x0957) ||
  (cp >= 0x0962 && cp <= 0x0963) ||
  (cp >= 0x0981 && cp <= 0x0983) ||
  cp == 0x09BC ||
  (cp >= 0x09BE && cp <= 0x09CD) ||
  (cp >= 0x09D7 && cp <= 0x09D7) ||
  (cp >= 0x09E2 && cp <= 0x09E3) ||
  (cp >= 0x0A01 && cp <= 0x0A03) ||
  cp == 0x0A3C ||
  (cp >= 0x0A3E && cp <= 0x0A4D) ||
  (cp >= 0x0A70 && cp <= 0x0A71) ||
  (cp >= 0x0A81 && cp <= 0x0A83) ||
  cp == 0x0ABC ||
  (cp >= 0x0ABE && cp <= 0x0ACD) ||
  (cp >= 0x0AE2 && cp <= 0x0AE3) ||
  (cp >= 0x0B01 && cp <= 0x0B03) ||
  cp == 0x0B3C ||
  (cp >= 0x0B3E && cp <= 0x0B4D) ||
  cp == 0x0B57 ||
  (cp >= 0x0B82 && cp <= 0x0B82) ||
  (cp >= 0x0BBE && cp <= 0x0BCD) ||
  cp == 0x0BD7 ||
  (cp >= 0x0C00 && cp <= 0x0C04) ||
  (cp >= 0x0C3E && cp <= 0x0C4D) ||
  (cp >= 0x0C55 && cp <= 0x0C56) ||
  (cp >= 0x0C81 && cp <= 0x0C83) ||
  cp == 0x0CBC ||
  (cp >= 0x0CBE && cp <= 0x0CCD) ||
  (cp >= 0x0D01 && cp <= 0x0D03) ||
  (cp >= 0x0D3E && cp <= 0x0D4D) ||
  cp == 0x0D57 ||
  (cp >= 0x0D82 && cp <= 0x0D83) ||
  cp == 0x0DCA ||
  (cp >= 0x0DCF && cp <= 0x0DDF) ||
  (cp >= 0x0E31 && cp <= 0x0E3A) ||
  (cp >= 0x0E47 && cp <= 0x0E4E) ||
  cp == 0x0EB1 ||
  (cp >= 0x0EB4 && cp <= 0x0EBC) ||
  (cp >= 0x0EC8 && cp <= 0x0ECD) ||
  (cp >= 0x0F18 && cp <= 0x0F19) ||
  cp == 0x0F35 ||
  cp == 0x0F37 ||
  cp == 0x0F39 ||
  (cp >= 0x0F71 && cp <= 0x0F84) ||
  (cp >= 0x0F86 && cp <= 0x0F87) ||
  (cp >= 0x0F8D && cp <= 0x0FBC) ||
  cp == 0x0FC6 ||
  (cp >= 0x102B && cp <= 0x103E) ||
  (cp >= 0x1056 && cp <= 0x1059) ||
  (cp >= 0x105E && cp <= 0x1060) ||
  (cp >= 0x1062 && cp <= 0x1064) ||
  (cp >= 0x1067 && cp <= 0x106D) ||
  (cp >= 0x1071 && cp <= 0x1074) ||
  (cp >= 0x1082 && cp <= 0x108D) ||
  cp == 0x108F ||
  (cp >= 0x109A && cp <= 0x109D) ||
  (cp >= 0x135D && cp <= 0x135F) ||
  (cp >= 0x1712 && cp <= 0x1714) ||
  (cp >= 0x1732 && cp <= 0x1734) ||
  (cp >= 0x1752 && cp <= 0x1753) ||
  (cp >= 0x1772 && cp <= 0x1773) ||
  (cp >= 0x17B4 && cp <= 0x17D3) ||
  cp == 0x17DD ||
  (cp >= 0x180B && cp <= 0x180E) ||
  (cp >= 0x18A9 && cp <= 0x18A9) ||
  (cp >= 0x1920 && cp <= 0x192B) ||
  (cp >= 0x1930 && cp <= 0x193B) ||
  (cp >= 0x1A17 && cp <= 0x1A1B) ||
  (cp >= 0x1A55 && cp <= 0x1A5E) ||
  (cp >= 0x1A60 && cp <= 0x1A7C) ||
  cp == 0x1A7F ||
  (cp >= 0x1AB0 && cp <= 0x1AFF) ||
  (cp >= 0x1B00 && cp <= 0x1B04) ||
  (cp >= 0x1B34 && cp <= 0x1B44) ||
  (cp >= 0x1B6B && cp <= 0x1B73) ||
  (cp >= 0x1B80 && cp <= 0x1B82) ||
  (cp >= 0x1BA1 && cp <= 0x1BAD) ||
  (cp >= 0x1BE6 && cp <= 0x1BF3) ||
  (cp >= 0x1C24 && cp <= 0x1C37) ||
  (cp >= 0x1CD0 && cp <= 0x1CD2) ||
  (cp >= 0x1CD4 && cp <= 0x1CE8) ||
  cp == 0x1CED ||
  cp == 0x1CF4 ||
  (cp >= 0x1CF8 && cp <= 0x1CF9) ||
  (cp >= 0x1DC0 && cp <= 0x1DFF) ||
  (cp >= 0x20D0 && cp <= 0x20F0) ||
  (cp >= 0x2CEF && cp <= 0x2CF1) ||
  cp == 0x2D7F ||
  (cp >= 0x2DE0 && cp <= 0x2DFF) ||
  (cp >= 0x302A && cp <= 0x302F) ||
  (cp >= 0x3099 && cp <= 0x309A) ||
  cp == 0xA66F ||
  (cp >= 0xA674 && cp <= 0xA67D) ||
  (cp >= 0xA69E && cp <= 0xA69F) ||
  (cp >= 0xA6F0 && cp <= 0xA6F1) ||
  cp == 0xA802 ||
  cp == 0xA806 ||
  cp == 0xA80B ||
  (cp >= 0xA823 && cp <= 0xA827) ||
  (cp >= 0xA880 && cp <= 0xA881) ||
  (cp >= 0xA8B4 && cp <= 0xA8C5) ||
  (cp >= 0xA8E0 && cp <= 0xA8F1) ||
  (cp >= 0xA926 && cp <= 0xA92D) ||
  (cp >= 0xA947 && cp <= 0xA953) ||
  (cp >= 0xA980 && cp <= 0xA983) ||
  (cp >= 0xA9B3 && cp <= 0xA9C0) ||
  cp == 0xA9E5 ||
  (cp >= 0xAA29 && cp <= 0xAA36) ||
  (cp >= 0xAA43 && cp <= 0xAA43) ||
  (cp >= 0xAA4C && cp <= 0xAA4D) ||
  (cp >= 0xAA7B && cp <= 0xAA7D) ||
  cp == 0xAAB0 ||
  (cp >= 0xAAB2 && cp <= 0xAAB4) ||
  (cp >= 0xAAB7 && cp <= 0xAAB8) ||
  (cp >= 0xAABE && cp <= 0xAABF) ||
  cp == 0xAAC1 ||
  (cp >= 0xAAEB && cp <= 0xAAEF) ||
  (cp >= 0xAAF5 && cp <= 0xAAF6) ||
  (cp >= 0xABE3 && cp <= 0xABEA) ||
  (cp >= 0xABEC && cp <= 0xABED) ||
  cp == 0xFB1E ||
  (cp >= 0xFE00 && cp <= 0xFE0F) ||
  (cp >= 0xFE20 && cp <= 0xFE2F) ||
  (cp >= 0x101FD && cp <= 0x101FD) ||
  (cp >= 0x102E0 && cp <= 0x102E0) ||
  (cp >= 0x10376 && cp <= 0x1037A) ||
  (cp >= 0x10A01 && cp <= 0x10A0F) ||
  (cp >= 0x10A38 && cp <= 0x10A3F) ||
  (cp >= 0x10AE5 && cp <= 0x10AE6) ||
  (cp >= 0x11000 && cp <= 0x11002) ||
  (cp >= 0x11038 && cp <= 0x11046) ||
  (cp >= 0x1107F && cp <= 0x11082) ||
  (cp >= 0x110B0 && cp <= 0x110BA) ||
  (cp >= 0x11100 && cp <= 0x11102) ||
  (cp >= 0x11127 && cp <= 0x11134) ||
  (cp >= 0x11173 && cp <= 0x11173) ||
  (cp >= 0x11180 && cp <= 0x11182) ||
  (cp >= 0x111B3 && cp <= 0x111C0) ||
  (cp >= 0x1122C && cp <= 0x11237) ||
  (cp >= 0x112DF && cp <= 0x112EA) ||
  (cp >= 0x11300 && cp <= 0x11303) ||
  (cp >= 0x1133C && cp <= 0x1134D) ||
  cp == 0x11357 ||
  (cp >= 0x11366 && cp <= 0x11374) ||
  (cp >= 0x114B0 && cp <= 0x114C3) ||
  (cp >= 0x115AF && cp <= 0x115C0) ||
  (cp >= 0x11630 && cp <= 0x11640) ||
  (cp >= 0x116AB && cp <= 0x116B7) ||
  (cp >= 0x1171D && cp <= 0x1172B) ||
  (cp >= 0x11C2F && cp <= 0x11C3F) ||
  (cp >= 0x11C92 && cp <= 0x11CB6) ||
  (cp >= 0x16AF0 && cp <= 0x16AF4) ||
  (cp >= 0x16B30 && cp <= 0x16B36) ||
  (cp >= 0x16F51 && cp <= 0x16F92) ||
  (cp >= 0x1BC9D && cp <= 0x1BC9E) ||
  (cp >= 0x1D165 && cp <= 0x1D169) ||
  (cp >= 0x1D16D && cp <= 0x1D172) ||
  (cp >= 0x1D17B && cp <= 0x1D182) ||
  (cp >= 0x1D185 && cp <= 0x1D18B) ||
  (cp >= 0x1D1AA && cp <= 0x1D1AD) ||
  (cp >= 0x1D242 && cp <= 0x1D244) ||
  (cp >= 0x1DA00 && cp <= 0x1DA36) ||
  (cp >= 0x1DA3B && cp <= 0x1DA6C) ||
  cp == 0x1DA75 ||
  cp == 0x1DA84 ||
  (cp >= 0x1DA9B && cp <= 0x1DAF0) ||
  (cp >= 0x1E000 && cp <= 0x1E02A) ||
  (cp >= 0x1E8D0 && cp <= 0x1E8D6) ||
  (cp >= 0xE0100 && cp <= 0xE01EF)
}

///|
// UAX #14 line-break classes (subset). Values are an internal enumeration.
const LB_CM : Int = 0 // combining mark
const LB_GL : Int = 1 // glue (non-breaking)
const LB_SP : Int = 2 // space
const LB_BK : Int = 3 // mandatory break
const LB_CR : Int = 4
const LB_LF : Int = 5
const LB_HY : Int = 6 // hyphen
const LB_BA : Int = 7 // break after
const LB_ID : Int = 8 // ideographic
const LB_IN : Int = 9 // inseparable
const LB_NS : Int = 10 // non-starter
const LB_OP : Int = 11 // open punctuation
const LB_CL : Int = 12 // close punctuation
const LB_CP : Int = 13 // close paren
const LB_EX : Int = 14 // exclamation
const LB_IS : Int = 15 // infix separator
const LB_NU : Int = 16 // numeric
const LB_AL : Int = 17 // alphabetic
const LB_XX : Int = 18 // other/unknown

///|
pub fn line_break_class(cp : Int) -> Int {
  if is_grapheme_extend(cp) {
    return LB_CM
  }
  match cp {
    0x000A => LB_LF
    0x000D => LB_CR
    0x000B | 0x000C | 0x0085 | 0x2028 | 0x2029 => LB_BK
    0x0020 => LB_SP
    0x0009 => LB_BA
    0x002D => LB_HY
    0x0021 | 0x003F => LB_EX
    0x0022 | 0x0027 | 0x002E | 0x002F | 0x003A | 0x003B | 0x005C => LB_IS
    0x0028 | 0x005B | 0x007B => LB_OP
    0x0029 | 0x005D => LB_CP
    0x007D => LB_CL
    0x002C | 0x003B => LB_IS
    0x00A0 | 0x2007 | 0x202F | 0x2060 | 0xFEFF => LB_GL
    0x00AD => LB_BA
    0x2010 | 0x2013 => LB_BA
    0x2014 => LB_BA
    0x2026 => LB_IN
    0x2018 | 0x201C | 0x2039 | 0x00AB => LB_OP
    0x2019 | 0x201D | 0x203A | 0x00BB => LB_CL
    0x3008 | 0x300A | 0x300C | 0x300E | 0x3010 | 0x3014 | 0x3016 |
    0x3018 | 0x301A | 0xFF08 | 0xFF3B | 0xFF5B | 0xFF5F | 0xFF62 => LB_OP
    0x3009 | 0x300B | 0x300D | 0x300F | 0x3011 | 0x3015 | 0x3017 |
    0x3019 | 0x301B | 0xFF09 | 0xFF3D | 0xFF5D | 0xFF60 | 0xFF63 => LB_CL
    0x3001 | 0x3002 | 0xFF0C | 0xFF0E | 0xFF1A | 0xFF1B | 0xFF01 |
    0xFF1F => LB_CL
    0xFF61 => LB_CL
    0xFF64 | 0xFF65 => LB_NS
    0x3041 | 0x3043 | 0x3045 | 0x3047 | 0x3049 | 0x3063 | 0x3083 |
    0x3085 | 0x3087 | 0x308E | 0x30A1 | 0x30A3 | 0x30A5 | 0x30A7 |
    0x30A9 | 0x30C3 | 0x30E3 | 0x30E5 | 0x30E7 | 0x30EE | 0x30F5 |
    0x30F6 | 0x31F0 => LB_NS
    _ => {
      if cp >= 48 && cp <= 57 {
        LB_NU
      } else if (cp >= 0x4E00 && cp <= 0x9FFF) ||
        (cp >= 0x3400 && cp <= 0x4DBF) ||
        (cp >= 0x3040 && cp <= 0x30FF) ||
        (cp >= 0x31F0 && cp <= 0x31FF) ||
        (cp >= 0xAC00 && cp <= 0xD7AF) ||
        (cp >= 0xF900 && cp <= 0xFAFF) ||
        (cp >= 0x20000 && cp <= 0x2FA1F) {
        LB_ID
      } else if (cp >= 0x0E00 && cp <= 0x0E7F) || (cp >= 0x0E80 && cp <= 0x0EFF) {
        // Thai/Lao: no inter-word spaces; breaks handled by dictionary in full
        // UAX #14, here treated as alphabetic with SA-like behavior.
        LB_AL
      } else if cp < 0x2000 {
        LB_AL
      } else {
        LB_XX
      }
    }
  }
}

///|
// A simplified UAX #14 break opportunity between two adjacent classes. `prev`
// is the class immediately before the boundary, `cur` the class after it.
// Implements the core LB rules (no break before CL/CP/EX/NS/IN, no break after
// OP, ideographic boundaries, hyphen/break-after, spaces).
pub fn line_break_opportunity(prev : Int, cur : Int) -> Bool {
  // LB4/LB5: mandatory breaks.
  if prev == LB_BK || prev == LB_CR || prev == LB_LF {
    return true
  }
  // LB6: no break before hard-break classes.
  if cur == LB_BK || cur == LB_CR || cur == LB_LF {
    return false
  }
  // LB7: no break before space.
  if cur == LB_SP {
    return false
  }
  // LB8: break after space (ZWSP handled elsewhere).
  if prev == LB_SP {
    return true
  }
  // LB11/LB12: no break before non-starters / after glue.
  if cur == LB_NS || prev == LB_GL {
    return false
  }
  // LB13: no break before CL/CP/EX/IS.
  if cur == LB_CL || cur == LB_CP || cur == LB_EX || cur == LB_IS {
    return false
  }
  // LB14: no break after OP.
  if prev == LB_OP {
    return false
  }
  // LB18: break after spaces (already handled) and between ideographs.
  if prev == LB_ID && cur == LB_ID {
    return true
  }
  if prev == LB_ID && cur == LB_IN {
    return false
  }
  // LB21: break after hyphen / break-after.
  if prev == LB_HY || prev == LB_BA {
    return true
  }
  // LB23/24: alphabetic/numeric boundaries do not break by default.
  if prev == LB_AL && cur == LB_AL {
    return false
  }
  if prev == LB_NU && cur == LB_NU {
    return false
  }
  if prev == LB_AL && cur == LB_NU {
    return false
  }
  if prev == LB_NU && cur == LB_AL {
    return false
  }
  // Default: allow a break between most other classes (matches the legacy
  // word-boundary behavior for Latin prose).
  true
}