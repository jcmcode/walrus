import Foundation
import WalrusCore

/// The mascot icon sheets: every glyph parses, every element resolves to a known style, and the
/// ids the config stores are unique.
func mascotGlyphTests(_ t: T) throws {
  let all = MascotGlyphs.all
  t.eq(all.count, 153)
  t.eq(MascotGlyphs.groups.first?.glyphs.count, 24)
  t.expect(Set(MascotGlyphs.groups.map(\.id)).count == MascotGlyphs.groups.count, "group ids are unique")
  t.expect(MascotGlyphs.groups.allSatisfy { !$0.name.isEmpty && !$0.glyphs.isEmpty }, "every group has a name and glyphs")
  t.expect(Set(all.map(\.name)).count == all.count, "names are unique")
  t.expect(Set(all.map(\.id)).count == all.count, "ids are unique")
  t.expect(!all.contains { $0.id == "classic" || $0.id == "classic-solid" }, "no clash with the built-in glyphs")
  for g in all {
    t.expect(!g.id.isEmpty && !g.name.isEmpty && !g.detail.isEmpty, "\(g.id) has a name and detail")
    t.expect(!g.detail.contains("&amp;"), "\(g.id) detail is unescaped")
    for e in g.elements {
      t.expect(e.fill != .none || e.stroke != .none, "\(g.id) element paints something")
      if e.stroke != .none { t.expect(e.strokeWidth > 0, "\(g.id) stroke has a width") }
      if case .path(let d) = e.shape {
        t.expect(d.allSatisfy { "MLCQTZ0123456789., -".contains($0) }, "\(g.id) path uses supported commands")
      }
    }
  }
  // Nothing in the data is silently dropped (an unknown class or a missing attribute).
  t.eq(MascotGlyphs.sheets.map(MascotGlyphs.elementTagCount).reduce(0, +), all.reduce(0) { $0 + $1.elements.count })
  // Per-sheet styles: the same class has a different width on different sheets.
  let thin1 = MascotGlyphs.glyph("chibi-kawaii")!.elements.first { $0.strokeWidth == 2.8 }
  let cutStroke3 = MascotGlyphs.glyph("filled-plushie")!.elements.last!
  t.expect(thin1 != nil, "sheet 1's w-thin is 2.8")
  t.eq(cutStroke3.stroke, .cutout)
  t.eq(cutStroke3.strokeWidth, 3)
}
