import Foundation

/// How the built-in code editor looks and types (Settings > Editor).
public struct EditorSettings: Codable, Hashable, Sendable {
  public enum Indent: String, Codable, CaseIterable, Sendable {
    /// What the file already uses.
    case automatic
    case spaces, tabs
  }

  /// Empty follows the app's code font.
  public var fontFamily = ""
  public var fontSize = Self.defaultSize
  /// A multiple of the font's own line height.
  public var lineHeight = 1.2
  /// How wide a tab character is drawn, and how many spaces Tab types when `indent` is spaces.
  public var tabWidth = 4
  public var indent = Indent.automatic
  public var wraps = false
  public var lineNumbers = true
  public var highlightsLine = true
  /// Both only as part of the user's own Save, and off: they change lines an agent or a
  /// colleague will see in the diff.
  public var trimsOnSave = false
  public var endsWithNewline = false

  public static let defaultSize = 12.5
  public static let sizes: ClosedRange<Double> = 9...28
  public static let lineHeights: ClosedRange<Double> = 1...2
  public static let tabWidths: ClosedRange<Int> = 1...8

  public init() {}

  /// Each value on its own, so one that can't be read costs only itself.
  public init(from decoder: Decoder) throws {
    guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
    func read<T: Decodable>(_ key: CodingKeys, _ value: inout T) {
      if let saved = try? c.decode(T.self, forKey: key) { value = saved }
    }
    read(.fontFamily, &fontFamily)
    read(.fontSize, &fontSize)
    read(.lineHeight, &lineHeight)
    read(.tabWidth, &tabWidth)
    read(.indent, &indent)
    read(.wraps, &wraps)
    read(.lineNumbers, &lineNumbers)
    read(.highlightsLine, &highlightsLine)
    read(.trimsOnSave, &trimsOnSave)
    read(.endsWithNewline, &endsWithNewline)
    fontSize = min(max(fontSize, Self.sizes.lowerBound), Self.sizes.upperBound)
    lineHeight = min(max(lineHeight, Self.lineHeights.lowerBound), Self.lineHeights.upperBound)
    tabWidth = min(max(tabWidth, Self.tabWidths.lowerBound), Self.tabWidths.upperBound)
  }

  /// ⌘+ and ⌘- by a point, ⌘0 (nil) back to the default.
  public mutating func zoom(_ step: Double?) {
    fontSize = step.map { min(max(fontSize + $0, Self.sizes.lowerBound), Self.sizes.upperBound) } ?? Self.defaultSize
  }

  /// What one Tab types in a file that indents by `detected`.
  public func unit(detected: String) -> String {
    switch indent {
    case .automatic: detected
    case .spaces: String(repeating: " ", count: tabWidth)
    case .tabs: "\t"
    }
  }
}

extension CodeEditing {
  /// The edit Save makes first: no spaces or tabs at the ends of lines, and a line ending after
  /// the last one. Nil when there is nothing to do. The caret stays on its text.
  package static func tidied(
    _ text: NSString, selection: NSRange, trim: Bool, newline: Bool, ending: String
  ) -> CodeEdit? {
    var cuts: [NSRange] = []
    if trim {
      var blanks = 0
      func isEnd(_ c: unichar) -> Bool { c == 0x0A || c == 0x0D }
      // By unit, on a native copy: asking a long `NSString` for each one is far slower.
      var at = 0
      for unit in (text as String).utf16 {
        if unit == 0x20 || unit == 0x09 {
          blanks += 1
        } else {
          if blanks > 0, isEnd(unit) { cuts.append(NSRange(location: at - blanks, length: blanks)) }
          blanks = 0
        }
        at += 1
      }
      if blanks > 0 { cuts.append(NSRange(location: at - blanks, length: blanks)) }
    }
    // What the text ends with once trimmed.
    var end = text.length
    if let last = cuts.last, NSMaxRange(last) == end { end = last.location }
    let adds = newline && end > 0 && ![0x0A, 0x0D].contains(text.character(at: end - 1))
    guard !cuts.isEmpty || adds else { return nil }

    let from = cuts.first?.location ?? text.length
    let to = adds ? text.length : cuts.last.map(NSMaxRange) ?? text.length
    var out = "", at = from
    for cut in cuts {
      out += text.substring(with: NSRange(location: at, length: cut.location - at))
      at = NSMaxRange(cut)
    }
    out += text.substring(with: NSRange(location: at, length: to - at)) + (adds ? ending : "")
    func moved(_ offset: Int) -> Int {
      var gone = 0
      for cut in cuts {
        guard cut.location < offset else { break }
        gone += min(cut.length, offset - cut.location)
      }
      return offset - gone
    }
    let start = moved(selection.location)
    return CodeEdit(
      range: NSRange(location: from, length: to - from), replacement: out,
      selection: NSRange(location: start, length: moved(NSMaxRange(selection)) - start))
  }
}
