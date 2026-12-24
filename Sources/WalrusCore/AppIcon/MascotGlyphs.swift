import Foundation

/// One drawable part of a mascot glyph, in the glyph's 100-unit space.
public struct MascotElement: Equatable, Sendable {
  public enum Shape: Equatable, Sendable {
    /// SVG path data (`d`).
    case path(String)
    case ellipse(cx: Double, cy: Double, rx: Double, ry: Double)
    case rect(x: Double, y: Double, width: Double, height: Double, radius: Double)
  }

  /// `ink` is the glyph color. `cutout` is the sheets' tile color (`#141416`): drawn as a hole,
  /// so whatever background the icon has (or the menu bar) shows through, exactly as the tile
  /// color did in the source sheet.
  public enum Paint: Equatable, Sendable { case none, ink, cutout }

  public var shape: Shape
  public var fill: Paint
  public var stroke: Paint
  public var strokeWidth: Double
}

/// A walrus mascot drawn from the SVG sheets in `MascotGlyphs`.
public struct MascotGlyph: Identifiable, Equatable, Sendable {
  public let id: String
  public let name: String
  public let detail: String
  public let elements: [MascotElement]
}

/// A titled run of glyphs in the icon picker.
public struct MascotGroup: Identifiable, Sendable {
  public let id: String
  public let name: String
  public let glyphs: [MascotGlyph]
}

/// The mascot icon designs. Each sheet keeps its own `<style>` block (the stroke widths differ
/// between sheets) and one `<glyph>` per design whose children are the original SVG elements in
/// a 100-unit space, painted in order.
public enum MascotGlyphs {
  /// In picker order. The first group is the one the classic walrus joins.
  public static let groups: [MascotGroup] = [
    group("originals", "Originals", [sheet1, sheet2, sheet3]),
    group("hats", "Hats & costumes", [hatsSheet]),
    group("moods", "Moods", [moodsSheet]),
    group("code", "Agents & code", [codeSheet]),
    group("arctic", "Ice & ocean", [arcticSheet]),
    group("characters", "Characters", [charactersSheet]),
    group("solid", "Solid", [solidSheet]),
    group("minimal", "Minimal", [minimalSheet]),
    group("pixel", "Pixel", [pixelSheet]),
  ]

  public static let all: [MascotGlyph] = groups.flatMap(\.glyphs)

  private static func group(_ id: String, _ name: String, _ sheets: [String]) -> MascotGroup {
    MascotGroup(id: id, name: name, glyphs: sheets.flatMap(parse))
  }

  public static func glyph(_ id: String) -> MascotGlyph? { all.first { $0.id == id } }

  /// Parse one sheet. Unknown classes and elements are skipped rather than guessed at, so the
  /// tests (which check every element resolves) catch a typo in the data.
  package static func parse(_ sheet: String) -> [MascotGlyph] {
    var styles: [String: (fill: MascotElement.Paint, stroke: MascotElement.Paint, width: Double)] = [:]
    for rule in matches(Pattern.rule, in: sheet) {
      var props: [String: String] = [:]
      for decl in rule[2].split(separator: ";") {
        let kv = decl.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        if kv.count == 2 { props[kv[0]] = kv[1] }
      }
      styles[rule[1]] = (
        paint(props["fill"]), paint(props["stroke"]), Double(props["stroke-width"] ?? "") ?? 0
      )
    }
    return matches(Pattern.glyphTag, in: sheet).map { block in
      let meta = attributes(block[1])
      let elements = matches(Pattern.element, in: block[2]).compactMap {
        element -> MascotElement? in
        let a = attributes(element[2])
        guard let style = a["class"].flatMap({ styles[$0] }) else { return nil }
        func n(_ key: String) -> Double? { a[key].flatMap(Double.init) }
        let shape: MascotElement.Shape
        switch element[1] {
        case "path":
          guard let d = a["d"] else { return nil }
          shape = .path(d)
        case "circle":
          guard let cx = n("cx"), let cy = n("cy"), let r = n("r") else { return nil }
          shape = .ellipse(cx: cx, cy: cy, rx: r, ry: r)
        case "ellipse":
          guard let cx = n("cx"), let cy = n("cy"), let rx = n("rx"), let ry = n("ry") else { return nil }
          shape = .ellipse(cx: cx, cy: cy, rx: rx, ry: ry)
        default:
          guard let x = n("x"), let y = n("y"), let w = n("width"), let h = n("height") else { return nil }
          shape = .rect(x: x, y: y, width: w, height: h, radius: n("rx") ?? 0)
        }
        return MascotElement(shape: shape, fill: style.fill, stroke: style.stroke, strokeWidth: style.width)
      }
      return MascotGlyph(
        id: meta["id"] ?? "", name: unescape(meta["name"] ?? ""), detail: unescape(meta["detail"] ?? ""),
        elements: elements)
    }
  }

  /// Number of element tags in a sheet's glyphs, for the tests to compare against what parsed.
  package static func elementTagCount(_ sheet: String) -> Int {
    matches(Pattern.glyphBody, in: sheet).reduce(0) {
      $0 + matches(Pattern.elementStart, in: $1[1]).count
    }
  }

  private static func paint(_ value: String?) -> MascotElement.Paint {
    switch value?.lowercased() {
    case "#ffffff": return .ink
    case "#141416": return .cutout
    default: return .none
    }
  }

  private static func unescape(_ s: String) -> String { s.replacingOccurrences(of: "&amp;", with: "&") }

  private static func attributes(_ s: String) -> [String: String] {
    Dictionary(matches(Pattern.attribute, in: s).map { ($0[1], $0[2]) }, uniquingKeysWith: { a, _ in a })
  }

  /// Compiled once: the sheets are parsed at launch, and compiling per element was most of the time.
  private enum Pattern {
    static let rule = compile(#"\.([\w-]+)\s*\{([^}]*)\}"#)
    static let glyphTag = compile(#"<glyph\s+([^>]*)>(.*?)</glyph>"#)
    static let element = compile(#"<(path|circle|ellipse|rect)\s+([^>]*?)/>"#)
    static let glyphBody = compile(#"<glyph\s+[^>]*>(.*?)</glyph>"#)
    static let elementStart = compile(#"<(path|circle|ellipse|rect)\s"#)
    static let attribute = compile(#"([\w-]+)="([^"]*)""#)

    private static func compile(_ pattern: String) -> NSRegularExpression? {
      try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
    }
  }

  private static func matches(_ re: NSRegularExpression?, in s: String) -> [[String]] {
    guard let re else { return [] }
    let ns = s as NSString
    return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
      (0..<m.numberOfRanges).map { i in
        let r = m.range(at: i)
        return r.location == NSNotFound ? "" : ns.substring(with: r)
      }
    }
  }

  package static let sheets = [
    sheet1, sheet2, sheet3, hatsSheet, moodsSheet, codeSheet, arcticSheet, charactersSheet, solidSheet,
    minimalSheet, pixelSheet,
  ]

  /// The style block shared by the `MascotSheet*.swift` sheets. `d-fill-w-*` shapes hide what is
  /// painted before them, so a hat or a muzzle can overlap the head without lines crossing.
  static let lineStyles = #"""
    <style>
      .w-stroke { fill: none; stroke: #ffffff; stroke-width: 4; }
      .w-thin { fill: none; stroke: #ffffff; stroke-width: 3; }
      .w-fill { fill: #ffffff; stroke: none; }
      .d-fill { fill: #141416; stroke: none; }
      .d-stroke { fill: none; stroke: #141416; stroke-width: 3.6; }
      .d-thin { fill: none; stroke: #141416; stroke-width: 2.6; }
      .w-fill-d-stroke { fill: #ffffff; stroke: #141416; stroke-width: 3.2; }
      .d-fill-w-stroke { fill: #141416; stroke: #ffffff; stroke-width: 4; }
      .d-fill-w-thin { fill: #141416; stroke: #ffffff; stroke-width: 3; }
    </style>

    """#

  private static let sheet1 = #"""
    <style>
      .w-stroke { fill: none; stroke: #ffffff; stroke-width: 4; }
      .w-thick { fill: none; stroke: #ffffff; stroke-width: 4.5; }
      .w-thin { fill: none; stroke: #ffffff; stroke-width: 2.8; }
      .w-fill { fill: #ffffff; stroke: none; }
      .d-fill { fill: #141416; stroke: none; }
      .w-fill-d-stroke { fill: #ffffff; stroke: #141416; stroke-width: 3.5; }
      .d-fill-w-stroke { fill: #141416; stroke: #ffffff; stroke-width: 4; }
    </style>

    <glyph id="chibi-kawaii" name="Chibi Kawaii" detail="Big shiny eyes &amp; blush">
      <path class="w-stroke" d="M 21 56 C 19 29, 32 17, 47 17 C 47 11, 55 11, 54 17 C 68 17, 81 29, 79 56"/>
      <circle class="w-fill" cx="35" cy="39" r="5.6"/>
      <circle class="d-fill" cx="37" cy="37" r="2"/>
      <circle class="w-fill" cx="65" cy="39" r="5.6"/>
      <circle class="d-fill" cx="67" cy="37" r="2"/>
      <path class="w-thin" d="M 24 47 L 28 45"/>
      <path class="w-thin" d="M 76 47 L 72 45"/>
      <path class="w-stroke" d="M 50 47 C 42 43, 30 46, 26 54 C 21 60, 26 69, 35 68 C 41 68, 46 65, 50 61 C 54 65, 59 68, 65 68 C 74 69, 79 60, 74 54 C 70 46, 58 43, 50 47 Z"/>
      <path class="w-stroke" d="M 38 68 C 38 76, 40 82, 43 82 C 45.5 82, 46.5 76, 46.5 66"/>
      <path class="w-stroke" d="M 53.5 66 C 53.5 76, 54.5 82, 57 82 C 60 82, 62 76, 62 68"/>
    </glyph>

    <glyph id="filled-kawaii" name="Filled Kawaii" detail="Bold solid silhouette">
      <path class="w-fill" d="M 37 64 C 37 77, 39.5 88, 43 88 C 46 88, 47 77, 47 63 Z"/>
      <path class="w-fill" d="M 53 63 C 53 77, 54 88, 57 88 C 60.5 88, 63 77, 63 64 Z"/>
      <path class="w-fill" d="M 22 52 C 22 26, 33 16, 46 16 Q 50 9, 54 16 C 67 16, 78 26, 78 52 C 78 65, 67 70, 50 70 C 33 70, 22 65, 22 52 Z"/>
      <path class="w-fill-d-stroke" d="M 50 47 C 41 43, 28 47, 26 56 C 25 65, 35 71, 45 67 C 48 65.5, 50 63, 50 63 C 50 63, 52 65.5, 55 67 C 65 71, 75 65, 74 56 C 72 47, 59 43, 50 47 Z"/>
      <circle class="d-fill" cx="38" cy="36" r="4"/>
      <circle class="w-fill" cx="39.4" cy="34.6" r="1.4"/>
      <circle class="d-fill" cx="62" cy="36" r="4"/>
      <circle class="w-fill" cx="63.4" cy="34.6" r="1.4"/>
      <circle class="d-fill" cx="35" cy="58" r="1.5"/>
      <circle class="d-fill" cx="39" cy="61" r="1.5"/>
      <circle class="d-fill" cx="65" cy="58" r="1.5"/>
      <circle class="d-fill" cx="61" cy="61" r="1.5"/>
    </glyph>

    <glyph id="cartoon-mascot" name="Cartoon Mascot" detail="Expressive brows &amp; stache">
      <path class="w-thick" d="M 24 51 C 24 29, 35 16, 50 16 C 65 16, 76 29, 76 51"/>
      <path class="w-thin" d="M 32 29 Q 38 24, 44 28"/>
      <path class="w-thin" d="M 56 28 Q 62 24, 68 29"/>
      <ellipse class="w-fill" cx="39" cy="37" rx="3.2" ry="4.5"/>
      <ellipse class="w-fill" cx="61" cy="37" rx="3.2" ry="4.5"/>
      <path class="w-thick" d="M 50 47 C 41 43, 27 45, 20 53 C 14 59, 17 69, 27 68 C 34 67, 40 65, 45 61 C 48 59, 50 57, 50 57 C 50 57, 52 59, 55 61 C 60 65, 66 67, 73 68 C 83 69, 86 59, 80 53 C 73 45, 59 43, 50 47 Z"/>
      <path class="w-thick" d="M 36 66 C 35 77, 36 88, 40.5 89 C 44 89, 46 78, 46 62"/>
      <path class="w-thick" d="M 54 62 C 54 78, 56 89, 59.5 89 C 64 89, 65 77, 64 66"/>
    </glyph>

    <glyph id="sleepy-chonker" name="Sleepy Chonker" detail="Squishy mochi blob">
      <path class="w-stroke" d="M 19 59 C 19 35, 30 22, 47 22 Q 50 16, 53 22 C 70 22, 81 35, 81 59"/>
      <path class="w-stroke" d="M 33 41 Q 38 46, 43 41"/>
      <path class="w-stroke" d="M 57 41 Q 62 46, 67 41"/>
      <path class="w-stroke" d="M 50 50 C 40 47, 24 51, 20 60 C 17 67, 24 73, 33 71 C 40 70, 46 67, 50 63 C 54 67, 60 70, 67 71 C 76 73, 83 67, 80 60 C 76 51, 60 47, 50 50 Z"/>
      <path class="w-stroke" d="M 39 70 C 39 77, 41 83, 43.5 83 C 46 83, 46.5 77, 46.5 67"/>
      <path class="w-stroke" d="M 53.5 67 C 53.5 77, 54 83, 56.5 83 C 59 83, 61 77, 61 70"/>
    </glyph>

    <glyph id="chubby-full-body" name="Chubby Full-Body" detail="Sitting plushie pose">
      <path class="w-stroke" d="M 33 38 C 33 21, 40 14, 50 14 C 60 14, 67 21, 67 38"/>
      <path class="w-stroke" d="M 33 38 C 22 46, 17 62, 22 76 C 25 83, 35 86, 50 86 C 65 86, 75 83, 78 76 C 83 62, 78 46, 67 38"/>
      <path class="w-stroke" d="M 24 68 C 30 66, 36 72, 34 80"/>
      <path class="w-stroke" d="M 76 68 C 70 66, 64 72, 66 80"/>
      <circle class="w-fill" cx="43" cy="27" r="2.3"/>
      <circle class="w-fill" cx="57" cy="27" r="2.3"/>
      <path class="w-stroke" d="M 50 34 C 44 31, 36 33, 35 39 C 34 44, 41 47, 47 44 C 49 43, 50 41, 50 41 C 50 41, 51 43, 53 44 C 59 47, 66 44, 65 39 C 64 33, 56 31, 50 34 Z"/>
      <path class="w-stroke" d="M 42 46 C 42 53, 43.5 59, 45.5 59 C 47 59, 47.5 53, 47.5 45"/>
      <path class="w-stroke" d="M 52.5 45 C 52.5 53, 53 59, 54.5 59 C 56.5 59, 58 53, 58 46"/>
    </glyph>

    <glyph id="side-profile-floof" name="Side-Profile Floof" detail="Playful 3/4 character">
      <path class="w-stroke" d="M 24 76 C 16 74, 15 66, 22 63 C 22 46, 31 35, 42 33 C 42 22, 50 15, 61 16 C 72 17, 78 26, 77 36"/>
      <path class="w-stroke" d="M 24 76 C 36 81, 56 81, 68 74 C 74 70, 76 61, 74 52"/>
      <path class="w-stroke" d="M 44 65 C 52 63, 57 70, 52 77"/>
      <circle class="w-fill" cx="64" cy="28" r="2.7"/>
      <path class="w-stroke" d="M 63 36 C 68 33, 79 34, 82 41 C 84 47, 79 52, 72 51 C 67 51, 62 48, 60 44 C 59 40, 60 37, 63 36 Z"/>
      <path class="w-stroke" d="M 74 51 C 74 58, 73 65, 70.5 65 C 68.5 65, 68 58, 69 51"/>
      <path class="w-stroke" d="M 64 49 C 64 56, 63 62, 61 62 C 59 62, 59 55, 60 47"/>
    </glyph>

    <glyph id="cozy-beanie" name="Cozy Beanie" detail="Indie mascot vibe">
      <circle class="w-stroke" cx="50" cy="14" r="4.5"/>
      <path class="w-stroke" d="M 29 31 C 30 19, 39 18, 50 18 C 61 18, 70 19, 71 31"/>
      <rect class="d-fill-w-stroke" x="26" y="30" width="48" height="9" rx="4.5"/>
      <path class="w-stroke" d="M 29 39 C 26 48, 25 56, 27 62"/>
      <path class="w-stroke" d="M 71 39 C 74 48, 75 56, 73 62"/>
      <circle class="w-fill" cx="40" cy="46" r="2.6"/>
      <circle class="w-fill" cx="60" cy="46" r="2.6"/>
      <path class="w-stroke" d="M 50 53 C 42 50, 31 53, 29 61 C 28 68, 36 72, 44 68 C 47 67, 49 65, 50 63 C 51 65, 53 67, 56 68 C 64 72, 72 68, 71 61 C 69 53, 58 50, 50 53 Z"/>
      <path class="w-stroke" d="M 38 70 C 38 79, 40 89, 43 89 C 45.5 89, 46.5 79, 46.5 67"/>
      <path class="w-stroke" d="M 53.5 67 C 53.5 79, 54.5 89, 57 89 C 60 89, 62 79, 62 70"/>
    </glyph>

    <glyph id="cloud-sticker" name="Cloud Sticker" detail="All-fluff scalloped head">
      <path class="w-stroke" d="M 28 53 C 21 49, 21 38, 28 34 C 27 25, 36 18, 44 21 C 47 14, 53 14, 56 21 C 64 18, 73 25, 72 34 C 79 38, 79 49, 72 53"/>
      <circle class="w-fill" cx="40" cy="39" r="3.2"/>
      <circle class="w-fill" cx="60" cy="39" r="3.2"/>
      <path class="w-stroke" d="M 50 48 C 42 44, 30 47, 27 56 C 25 64, 34 70, 43 67 C 47 65, 49 63, 50 61 C 51 63, 53 65, 57 67 C 66 70, 75 64, 73 56 C 70 47, 58 44, 50 48 Z"/>
      <path class="w-stroke" d="M 37 68 C 37 78, 39 88, 42.5 88 C 45.5 88, 46.5 78, 46.5 65"/>
      <path class="w-stroke" d="M 53.5 65 C 53.5 78, 54.5 88, 57.5 88 C 61 88, 63 78, 63 68"/>
    </glyph>
    """#

  private static let sheet2 = #"""
    <style>
      .w-stroke { fill: none; stroke: #ffffff; stroke-width: 4; }
      .w-thin { fill: none; stroke: #ffffff; stroke-width: 3; }
      .d-stroke { fill: none; stroke: #141416; stroke-width: 3.6; }
      .w-fill { fill: #ffffff; stroke: none; }
      .d-fill { fill: #141416; stroke: none; }
      .w-fill-d-stroke { fill: #ffffff; stroke: #141416; stroke-width: 3.5; }
      .d-fill-w-stroke { fill: #141416; stroke: #ffffff; stroke-width: 3.6; }
    </style>

    <glyph id="happy-wink" name="Happy Wink" detail="Playful wink &amp; shine">
      <path class="w-stroke" d="M 22 55 C 20 29, 32 17, 47 17 Q 50 11, 53 17 C 68 17, 80 29, 78 55"/>
      <circle class="w-fill" cx="36" cy="38" r="5"/>
      <circle class="d-fill" cx="37.8" cy="36.2" r="1.8"/>
      <path class="w-stroke" d="M 58 39 Q 64 33, 70 39"/>
      <path class="w-stroke" d="M 50 47 C 42 43, 30 46, 26 54 C 22 61, 27 69, 36 68 C 42 67, 47 64, 50 61 C 53 64, 58 67, 64 68 C 73 69, 78 61, 74 54 C 70 46, 58 43, 50 47 Z"/>
      <path class="w-stroke" d="M 38 68 C 38 77, 40 85, 43 85 C 45.5 85, 46.5 77, 46.5 65"/>
      <path class="w-stroke" d="M 53.5 65 C 53.5 77, 54.5 85, 57 85 C 60 85, 62 77, 62 68"/>
    </glyph>

    <glyph id="grumpy-floof" name="Grumpy Floof" detail="Silly furrowed brows">
      <path class="w-stroke" d="M 22 56 C 21 31, 32 18, 46 18 Q 50 12, 54 18 C 68 18, 79 31, 78 56"/>
      <path class="w-stroke" d="M 31 32 L 44 37"/>
      <path class="w-stroke" d="M 69 32 L 56 37"/>
      <circle class="w-fill" cx="38" cy="40" r="2.6"/>
      <circle class="w-fill" cx="62" cy="40" r="2.6"/>
      <path class="w-stroke" d="M 50 49 C 41 44, 26 47, 21 56 C 17 64, 24 72, 34 70 C 41 69, 46 66, 50 62 C 54 66, 59 69, 66 70 C 76 72, 83 64, 79 56 C 74 47, 59 44, 50 49 Z"/>
      <path class="w-stroke" d="M 36 69 C 36 78, 38 88, 42 88 C 45.5 88, 46.5 78, 46.5 66"/>
      <path class="w-stroke" d="M 53.5 66 C 53.5 78, 54.5 88, 58 88 C 62 88, 64 78, 64 69"/>
    </glyph>

    <glyph id="heart-nose" name="Heart Nose" detail="Sweet kawaii curl">
      <path class="w-stroke" d="M 23 55 C 22 29, 33 17, 47 17 C 47 11, 55 11, 54 17 C 67 17, 78 29, 77 55"/>
      <circle class="w-fill" cx="36" cy="38" r="3.4"/>
      <circle class="w-fill" cx="64" cy="38" r="3.4"/>
      <path class="w-fill" d="M 50 51 C 50 51, 44 47.5, 44 44.5 C 44 42.5, 45.8 41.5, 47.5 42.5 C 48.8 43.2, 50 44.5, 50 44.5 C 50 44.5, 51.2 43.2, 52.5 42.5 C 54.2 41.5, 56 42.5, 56 44.5 C 56 47.5, 50 51, 50 51 Z"/>
      <path class="w-stroke" d="M 50 52 C 42 49, 30 51, 28 59 C 26 67, 35 72, 44 68 C 47 67, 49 65, 50 63 C 51 65, 53 67, 56 68 C 65 72, 74 67, 72 59 C 70 51, 58 49, 50 52 Z"/>
      <path class="w-stroke" d="M 38 70 C 38 78, 40 86, 43 86 C 45.5 86, 46.5 78, 46.5 67"/>
      <path class="w-stroke" d="M 53.5 67 C 53.5 78, 54.5 86, 57 86 C 60 86, 62 78, 62 70"/>
    </glyph>

    <glyph id="filled-chonker" name="Filled Chonker" detail="Solid happy squish">
      <path class="w-fill" d="M 38 66 C 38 77, 40 86, 43 86 C 46 86, 47 77, 47 65 Z"/>
      <path class="w-fill" d="M 53 65 C 53 77, 54 86, 57 86 C 60 86, 62 77, 62 66 Z"/>
      <path class="w-fill" d="M 18 55 C 18 28, 30 18, 46 18 Q 50 11, 54 18 C 70 18, 82 28, 82 55 C 82 68, 70 72, 50 72 C 30 72, 18 68, 18 55 Z"/>
      <path class="d-stroke" d="M 32 39 Q 37 33, 42 39"/>
      <path class="d-stroke" d="M 58 39 Q 63 33, 68 39"/>
      <path class="w-fill-d-stroke" d="M 50 49 C 40 45, 25 49, 23 58 C 22 67, 33 73, 44 69 C 47 68, 49 65, 50 63 C 51 65, 53 68, 56 69 C 67 73, 78 67, 77 58 C 75 49, 60 45, 50 49 Z"/>
    </glyph>

    <glyph id="nerdy-glasses" name="Nerdy Glasses" detail="Bookish mascot">
      <path class="w-stroke" d="M 24 53 C 24 29, 34 17, 47 17 Q 50 12, 53 17 C 66 17, 76 29, 76 53"/>
      <circle class="d-fill-w-stroke" cx="37" cy="38" r="9"/>
      <circle class="d-fill-w-stroke" cx="63" cy="38" r="9"/>
      <path class="w-thin" d="M 46 38 Q 50 36, 54 38"/>
      <circle class="w-fill" cx="37" cy="38" r="2.4"/>
      <circle class="w-fill" cx="63" cy="38" r="2.4"/>
      <path class="w-stroke" d="M 50 49 C 42 46, 30 49, 27 57 C 25 65, 34 70, 43 67 C 47 66, 49 63, 50 61 C 51 63, 53 66, 57 67 C 66 70, 75 65, 73 57 C 70 49, 58 46, 50 49 Z"/>
      <path class="w-stroke" d="M 38 68 C 38 78, 40 88, 43 88 C 45.5 88, 46.5 78, 46.5 66"/>
      <path class="w-stroke" d="M 53.5 66 C 53.5 78, 54.5 88, 57 88 C 60 88, 62 78, 62 68"/>
    </glyph>

    <glyph id="sailor-hat" name="Sailor Hat" detail="Nautical cap">
      <path class="w-stroke" d="M 32 25 C 34 14, 66 14, 68 25"/>
      <rect class="d-fill-w-stroke" x="28" y="23" width="44" height="8" rx="4"/>
      <path class="w-stroke" d="M 29 31 C 25 41, 24 51, 26 58"/>
      <path class="w-stroke" d="M 71 31 C 75 41, 76 51, 74 58"/>
      <circle class="w-fill" cx="39" cy="42" r="2.7"/>
      <circle class="w-fill" cx="61" cy="42" r="2.7"/>
      <path class="w-stroke" d="M 50 49 C 42 46, 30 49, 27 57 C 25 65, 34 70, 44 67 C 47 65, 49 63, 50 61 C 51 63, 53 65, 56 67 C 66 70, 75 65, 73 57 C 70 49, 58 46, 50 49 Z"/>
      <path class="w-stroke" d="M 38 69 C 38 78, 40 89, 43 89 C 45.5 89, 46.5 78, 46.5 66"/>
      <path class="w-stroke" d="M 53.5 66 C 53.5 78, 54.5 89, 57 89 C 60 89, 62 78, 62 69"/>
    </glyph>

    <glyph id="star-eyes" name="Star-Eyes" detail="Hyped &amp; sparkly">
      <path class="w-stroke" d="M 23 55 C 22 29, 33 17, 46 17 Q 50 11, 54 17 C 67 17, 78 29, 77 55"/>
      <path class="w-fill" d="M 37 32 L 38.8 36.2 L 43 38 L 38.8 39.8 L 37 44 L 35.2 39.8 L 31 38 L 35.2 36.2 Z"/>
      <path class="w-fill" d="M 63 32 L 64.8 36.2 L 69 38 L 64.8 39.8 L 63 44 L 61.2 39.8 L 57 38 L 61.2 36.2 Z"/>
      <path class="w-stroke" d="M 50 48 C 42 44, 30 47, 27 55 C 25 63, 34 68, 43 65 C 47 64, 49 62, 50 60 C 51 62, 53 64, 57 65 C 66 68, 75 63, 73 55 C 70 47, 58 44, 50 48 Z"/>
      <path class="w-thin" d="M 47 65 Q 50 70, 53 65"/>
      <path class="w-stroke" d="M 37 67 C 37 76, 39 84, 42 84 C 45 84, 46 76, 46 65"/>
      <path class="w-stroke" d="M 54 65 C 54 76, 55 84, 58 84 C 61 84, 63 76, 63 67"/>
    </glyph>

    <glyph id="cotton-ball" name="Cotton-Ball" detail="Maximum fluff">
      <path class="w-stroke" d="M 26 59 C 17 55, 17 44, 24 39 C 20 30, 28 20, 38 22 C 42 13, 58 13, 62 22 C 72 20, 80 30, 76 39 C 83 44, 83 55, 74 59"/>
      <circle class="w-fill" cx="40" cy="40" r="2.8"/>
      <circle class="w-fill" cx="60" cy="40" r="2.8"/>
      <path class="w-stroke" d="M 50 49 C 43 45, 32 48, 29 56 C 27 64, 35 70, 44 67 C 47 66, 49 63, 50 61 C 51 63, 53 66, 56 67 C 65 70, 73 64, 71 56 C 68 48, 57 45, 50 49 Z"/>
      <path class="w-stroke" d="M 38 68 C 38 78, 40 87, 43 87 C 45.5 87, 46.5 78, 46.5 66"/>
      <path class="w-stroke" d="M 53.5 66 C 53.5 78, 54.5 87, 57 87 C 60 87, 62 78, 62 68"/>
    </glyph>
    """#

  private static let sheet3 = #"""
    <style>
      .w-stroke { fill: none; stroke: #ffffff; stroke-width: 4; }
      .d-stroke { fill: none; stroke: #141416; stroke-width: 3; }
      .w-fill { fill: #ffffff; stroke: none; }
      .d-fill { fill: #141416; stroke: none; }
      .w-fill-d-stroke { fill: #ffffff; stroke: #141416; stroke-width: 2.8; }
      .d-fill-w-stroke { fill: #141416; stroke: #ffffff; stroke-width: 3.8; }
    </style>

    <glyph id="waving-walrus" name="Waving Walrus" detail="Friendly raised flipper">
      <path class="w-stroke" d="M 32 38 C 32 22, 39 15, 49 15 C 59 15, 66 22, 66 38"/>
      <path class="w-stroke" d="M 32 38 C 21 47, 17 62, 22 76 C 26 84, 37 86, 50 86 C 63 86, 73 83, 76 74 C 78 67, 77 59, 73 54"/>
      <path class="w-stroke" d="M 66 44 C 75 41, 84 35, 85 41 C 86 47, 79 53, 73 54"/>
      <path class="w-stroke" d="M 25 68 C 32 66, 37 72, 35 80"/>
      <circle class="w-fill" cx="42" cy="27" r="2.4"/>
      <circle class="w-fill" cx="56" cy="27" r="2.4"/>
      <path class="w-stroke" d="M 49 34 C 43 31, 35 33, 34 39 C 33 44, 40 47, 46 44 C 48 43, 49 41, 49 41 C 49 41, 50 43, 52 44 C 58 47, 65 44, 64 39 C 63 33, 55 31, 49 34 Z"/>
      <path class="w-stroke" d="M 41 46 C 41 53, 42.5 58, 44.5 58 C 46 58, 46.5 53, 46.5 45"/>
      <path class="w-stroke" d="M 51.5 45 C 51.5 53, 52 58, 53.5 58 C 55.5 58, 57 53, 57 46"/>
    </glyph>

    <glyph id="filled-plushie" name="Filled Plushie" detail="Bold sitting silhouette">
      <path class="w-fill" d="M 50 14 C 60 14, 67 21, 67 36 C 78 44, 83 60, 78 75 C 75 83, 64 86, 50 86 C 36 86, 25 83, 22 75 C 17 60, 22 44, 33 36 C 33 21, 40 14, 50 14 Z"/>
      <path class="w-fill-d-stroke" d="M 41 44 C 41 53, 42.5 60, 45 60 C 47 60, 47.5 53, 47.5 43 Z"/>
      <path class="w-fill-d-stroke" d="M 52.5 43 C 52.5 53, 53 60, 55 60 C 57.5 60, 59 53, 59 44 Z"/>
      <path class="w-fill-d-stroke" d="M 50 34 C 43 31, 34 34, 33 40 C 32 46, 40 49, 47 46 C 48.5 45, 50 43, 50 43 C 50 43, 51.5 45, 53 46 C 60 49, 68 46, 67 40 C 66 34, 57 31, 50 34 Z"/>
      <circle class="d-fill" cx="42" cy="27" r="3"/>
      <circle class="w-fill" cx="43" cy="26" r="1"/>
      <circle class="d-fill" cx="58" cy="27" r="3"/>
      <circle class="w-fill" cx="59" cy="26" r="1"/>
      <path class="d-stroke" d="M 25 67 C 32 66, 37 72, 35 80"/>
      <path class="d-stroke" d="M 75 67 C 68 66, 63 72, 65 80"/>
    </glyph>

    <glyph id="cozy-scarf" name="Cozy Scarf" detail="Bundled winter vibe">
      <path class="w-stroke" d="M 27 51 C 26 28, 35 16, 47 16 Q 50 11, 53 16 C 65 16, 74 28, 73 51"/>
      <circle class="w-fill" cx="40" cy="35" r="2.7"/>
      <circle class="w-fill" cx="60" cy="35" r="2.7"/>
      <path class="d-fill-w-stroke" d="M 63 73 L 63 86 Q 68 89, 73 86 L 73 73 Z"/>
      <rect class="d-fill-w-stroke" x="24" y="63" width="52" height="10" rx="5"/>
      <path class="d-fill-w-stroke" d="M 38 61 C 38 71, 40 80, 43 80 C 45.5 80, 46.5 71, 46.5 59 Z"/>
      <path class="d-fill-w-stroke" d="M 53.5 59 C 53.5 71, 54.5 80, 57 80 C 60 80, 62 71, 62 61 Z"/>
      <path class="d-fill-w-stroke" d="M 50 44 C 42 41, 31 44, 29 52 C 27 59, 36 64, 44 61 C 47 60, 49 58, 50 56 C 51 58, 53 60, 56 61 C 64 64, 73 59, 71 52 C 69 44, 58 41, 50 44 Z"/>
    </glyph>

    <glyph id="swimmer" name="Swimmer" detail="Bobbing in waves">
      <path class="w-stroke" d="M 25 53 C 24 30, 34 18, 47 18 Q 50 13, 53 18 C 66 18, 76 30, 75 53"/>
      <path class="w-stroke" d="M 35 37 Q 39 32, 43 37"/>
      <path class="w-stroke" d="M 57 37 Q 61 32, 65 37"/>
      <path class="w-stroke" d="M 50 45 C 42 42, 31 45, 29 53 C 27 60, 35 65, 44 62 C 47 61, 49 59, 50 57 C 51 59, 53 61, 56 62 C 65 65, 73 60, 71 53 C 69 45, 58 42, 50 45 Z"/>
      <path class="w-stroke" d="M 38 63 C 38 69, 40 74, 43 74 C 45.5 74, 46.5 69, 46.5 61"/>
      <path class="w-stroke" d="M 53.5 61 C 53.5 69, 54.5 74, 57 74 C 60 74, 62 69, 62 63"/>
      <path class="w-stroke" d="M 14 78 Q 23 72, 32 78 T 50 78 T 68 78 T 86 78"/>
      <path class="w-stroke" d="M 23 87 Q 32 82, 41 87 T 59 87 T 77 87"/>
    </glyph>

    <glyph id="tiny-crown" name="Tiny Crown" detail="Little walrus king">
      <path class="w-stroke" d="M 37 25 L 35 13 L 44 19 L 50 11 L 56 19 L 65 13 L 63 25 Z"/>
      <path class="w-stroke" d="M 25 55 C 24 33, 33 25, 50 25 C 67 25, 76 33, 75 55"/>
      <circle class="w-fill" cx="39" cy="40" r="2.8"/>
      <circle class="w-fill" cx="61" cy="40" r="2.8"/>
      <path class="w-stroke" d="M 50 48 C 42 45, 30 48, 28 56 C 26 64, 35 69, 44 66 C 47 65, 49 62, 50 60 C 51 62, 53 65, 56 66 C 65 69, 74 64, 72 56 C 70 48, 58 45, 50 48 Z"/>
      <path class="w-stroke" d="M 38 68 C 38 78, 40 88, 43 88 C 45.5 88, 46.5 78, 46.5 65"/>
      <path class="w-stroke" d="M 53.5 65 C 53.5 78, 54.5 88, 57 88 C 60 88, 62 78, 62 68"/>
    </glyph>

    <glyph id="headphones" name="Headphones" detail="Chill lo-fi mascot">
      <path class="w-stroke" d="M 20 44 C 20 18, 33 12, 50 12 C 67 12, 80 18, 80 44"/>
      <path class="w-stroke" d="M 26 52 C 26 30, 35 20, 50 20 C 65 20, 74 30, 74 52"/>
      <rect class="d-fill-w-stroke" x="14" y="38" width="10" height="20" rx="5"/>
      <rect class="d-fill-w-stroke" x="76" y="38" width="10" height="20" rx="5"/>
      <path class="w-stroke" d="M 36 39 Q 40 35, 44 39"/>
      <path class="w-stroke" d="M 56 39 Q 60 35, 64 39"/>
      <path class="w-stroke" d="M 50 47 C 42 44, 31 47, 29 55 C 27 63, 36 68, 44 65 C 47 64, 49 61, 50 59 C 51 61, 53 64, 56 65 C 64 68, 73 63, 71 55 C 69 47, 58 44, 50 47 Z"/>
      <path class="w-stroke" d="M 38 67 C 38 77, 40 87, 43 87 C 45.5 87, 46.5 77, 46.5 64"/>
      <path class="w-stroke" d="M 53.5 64 C 53.5 77, 54.5 87, 57 87 C 60 87, 62 77, 62 67"/>
    </glyph>

    <glyph id="bowtie-gent" name="Bowtie Gent" detail="Dapper handlebar">
      <path class="w-stroke" d="M 26 51 C 25 28, 35 16, 47 16 Q 50 11, 53 16 C 65 16, 75 28, 74 51"/>
      <circle class="w-fill" cx="39" cy="35" r="2.8"/>
      <circle class="w-fill" cx="61" cy="35" r="2.8"/>
      <path class="w-stroke" d="M 50 45 C 41 41, 27 44, 21 52 C 17 58, 22 66, 31 65 C 38 64, 45 61, 50 57 C 55 61, 62 64, 69 65 C 78 66, 83 58, 79 52 C 73 44, 59 41, 50 45 Z"/>
      <path class="w-stroke" d="M 38 64 C 38 71, 40 76, 42.5 76 C 44.5 76, 45.5 71, 45.5 61"/>
      <path class="w-stroke" d="M 54.5 61 C 54.5 71, 55.5 76, 57.5 76 C 60 76, 62 71, 62 64"/>
      <path class="w-stroke" d="M 50 83 L 38 77 L 38 89 Z"/>
      <path class="w-stroke" d="M 50 83 L 62 77 L 62 89 Z"/>
      <circle class="w-fill" cx="50" cy="83" r="3"/>
    </glyph>

    <glyph id="baby-loaf" name="Baby Loaf" detail="Squishy seal loaf">
      <path class="w-stroke" d="M 16 66 C 14 43, 28 28, 50 28 C 72 28, 86 43, 84 66 C 83 75, 72 78, 50 78 C 28 78, 17 75, 16 66 Z"/>
      <path class="w-stroke" d="M 25 76 C 24 70, 31 68, 34 74"/>
      <path class="w-stroke" d="M 75 76 C 76 70, 69 68, 66 74"/>
      <circle class="w-fill" cx="37" cy="48" r="3.4"/>
      <circle class="w-fill" cx="63" cy="48" r="3.4"/>
      <path class="w-stroke" d="M 50 54 C 44 51, 35 53, 34 60 C 33 66, 40 69, 46 66 C 48 65, 50 63, 50 63 C 50 63, 52 65, 54 66 C 60 69, 67 66, 66 60 C 65 53, 56 51, 50 54 Z"/>
      <path class="w-stroke" d="M 42 67 C 42 73, 43.5 78, 45.5 78 C 47 78, 47.5 73, 47.5 66"/>
      <path class="w-stroke" d="M 52.5 66 C 52.5 73, 53 78, 54.5 78 C 56.5 78, 58 73, 58 67"/>
    </glyph>
    """#
}
