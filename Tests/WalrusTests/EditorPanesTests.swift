import CoreGraphics
import Foundation
import WalrusCore

/// The editor's split: where files open, what closing does, sizes, and saving it.
func editorPanesTests(_ t: T) throws {
  let a = UUID(), b = UUID(), c = UUID(), d = UUID()
  var p = EditorPanes()
  t.eq(p.count, 1)
  t.expect(p.current.selected == nil)
  p.open(a)
  p.open(b)
  t.eq(p.current.tabs, [a, b])
  t.eq(p.current.selected, b)

  // Splitting shows the same file in both and moves nothing.
  let left = p.focused
  let right = p.split(left, .trailing, showing: b)!
  t.eq(p.ids, [left, right])
  t.eq(p.focused, right)
  t.eq(p.pane(left)?.tabs, [a, b])
  t.eq(p.pane(right)?.tabs, [b])
  t.eq(p.panes(holding: b), [left, right])
  t.eq(p.tabs, [a, b])

  // One already open is shown where it is; the pane in use wins when both have it.
  p.open(a)
  t.eq(p.focused, left)
  p.focus(right)
  p.open(b)
  t.eq(p.focused, right)
  t.expect(p.leads(right, for: b) && !p.leads(left, for: b), "one pane acts for a file")
  p.open(c)
  t.eq(p.pane(right)?.tabs, [b, c])
  t.expect(p.leads(left, for: a), "the only one showing it does")

  // Moving, and the last tab taking its pane along.
  t.expect(p.move(c, from: right, to: left))
  t.eq(p.focused, left)
  t.eq(p.pane(left)?.tabs, [a, b, c])
  t.eq(p.pane(right)?.tabs, [b])
  var closed = p
  closed.close(b, in: right)
  t.eq(closed.ids, [left])
  t.eq(closed.focused, left)
  closed = p
  closed.remove(b)
  t.eq(closed.ids, [left])
  t.eq(closed.tabs, [a, c])
  closed.remove(a)
  closed.remove(c)
  t.eq(closed.count, 1)
  t.expect(closed.current.selected == nil, "the last pane stays, empty")
  t.expect(!p.move(b, from: right, to: right, edge: .bottom), "a pane's only tab can't split off from it")
  t.expect(p.move(b, from: right, to: left), "onto the pane that has it")
  t.eq(p.ids, [left])
  t.eq(p.pane(left)?.tabs, [a, b, c])

  // A drop on an edge: a new pane there, up to four.
  t.expect(p.move(c, from: left, to: left, edge: .bottom))
  let bottom = p.focused
  t.eq(p.ids, [left, bottom])
  t.eq(p.pane(bottom)?.tabs, [c])
  p.split(bottom, .trailing)
  p.split(p.focused, .trailing, showing: d)
  t.eq(p.count, 4)
  t.expect(p.split(left, .trailing) == nil && !p.move(a, from: left, to: left, edge: .top), "four at most")
  t.eq(p.topTrailing, left)
  p.focus(left)
  p.step(-1)
  t.eq(p.focused, p.ids.last)
  p.step(1)
  t.eq(p.focused, left)

  // Closing a pane keeps its files.
  var joined = p
  joined.dissolve(bottom)
  t.expect(joined.tabs.contains(c) && joined.count == 3, "its files move over")
  while joined.count > 1 { joined.dissolve(joined.focused) }
  t.eq(Set(joined.tabs), [a, b, c, d])
  joined.dissolve(joined.focused)
  t.eq(joined.count, 1)

  // The changes: one pane at a time; it stays for them though it has no file, and goes with them.
  var q = EditorPanes()
  q.open(a)
  let first = q.focused
  let second = q.split(first, .trailing)!
  q.showChanges()
  t.eq(q.changesPane, second)
  q.focus(first)
  q.open(b)
  t.eq(q.changesPane, second)
  q.focus(second)
  q.hideChanges()
  t.eq(q.ids, [first])
  q.showChanges()
  q.select(a)
  t.expect(q.changesPane == nil, "picking a file leaves them")
  q.showChanges()
  q.remove(a)
  t.eq(q.changesPane, first)

  editorPaneSizeTests(t)
  editorPaneDropTests(t)
  try editorPaneSavingTests(t)
}

private func editorPaneSizeTests(_ t: T) {
  var p = EditorPanes()
  func widths(_ p: EditorPanes, _ width: CGFloat = 1210) -> [CGFloat] {
    p.geometry(in: CGSize(width: width, height: 700)).panes.map(\.frame.width)
  }
  let first = p.focused
  p.split(first, .trailing)
  p.split(p.focused, .trailing)
  // Three, not a half and two quarters. The gutters are shared out a point or two unevenly.
  t.expect(widths(p).count == 3 && widths(p).allSatisfy { abs($0 - 400) < 3 }, "\(widths(p))")
  let divider = p.geometry(in: CGSize(width: 1210, height: 700)).dividers[0]
  p.resize(divider.id, fraction: 0.5)
  let dragged = widths(p)
  p.split(p.focused, .bottom)
  t.eq(widths(p).first, dragged.first)  // what was dragged stays
  p.even()
  t.expect(widths(p).count == 4 && widths(p).allSatisfy { abs($0 - 400) < 3 }, "\(widths(p))")
  t.eq(p.topTrailing, p.ids[2])

  // Too narrow, or too low, for every pane.
  let least = EditorPanes.minimumPane, gap = WorkspaceGeometry.dividerWidth
  t.expect(p.fit(in: CGSize(width: least.width * 3 + gap * 2, height: least.height * 2 + gap)))
  t.expect(!p.fit(in: CGSize(width: least.width * 3 + gap, height: 700)))
  t.expect(!p.fit(in: CGSize(width: 1200, height: least.height * 2)))
  t.expect(EditorPanes().fit(in: .zero), "one pane always fits")
}

private func editorPaneSavingTests(_ t: T) throws {
  let paths = ["/a", "/b", "/c"]
  let ids = Dictionary(uniqueKeysWithValues: paths.map { ($0, UUID()) })
  let names = Dictionary(uniqueKeysWithValues: ids.map { ($1, $0) })
  var p = EditorPanes()
  p.open(ids["/a"]!)
  p.open(ids["/b"]!)
  t.expect(p.saved { names[$0] } == nil, "one pane saves nothing new")
  p.split(p.focused, .trailing, showing: ids["/b"]!)
  p.open(ids["/c"]!)
  p.split(p.focused, .bottom)  // empty, so not kept

  let split = p.saved { names[$0] }!, key2 = UUID()
  let tabs = EditorTabs(tabs: paths.map { .init(path: $0) }, selected: "/c", split: split, checkout: "/tree", closed: .init(chat: key2, checkout: "/tree"))
  let key = UUID()
  let back = EditorTabs.decode(EditorTabs.encode([key: tabs])!)[key]!
  t.eq(back, tabs)
  let again = EditorPanes(back.split, all: paths.map { ids[$0]! }, selected: ids["/c"]) { ids[$0] }
  t.eq(again.panes.map(\.tabs), [[ids["/a"]!, ids["/b"]!], [ids["/b"]!, ids["/c"]!]])
  t.eq(again.panes.map(\.selected), [ids["/b"], ids["/c"]])

  // An older build's tabs, read and written by one without panes.
  let old = "{\"\(key)\":{\"tabs\":[{\"path\":\"/a\"},{\"path\":\"/b\"}],\"selected\":\"/b\",\"visible\":true,\"expanded\":false}}"
  let plain = EditorTabs.decode(Data(old.utf8))[key]!
  t.expect(plain.split == nil)
  let single = EditorPanes(plain.split, all: [ids["/a"]!, ids["/b"]!], selected: ids["/b"]) { ids[$0] }
  t.eq(single.count, 1)
  t.eq(single.current.tabs, [ids["/a"]!, ids["/b"]!])
  t.eq(single.current.selected, ids["/b"])
  struct Before: Decodable {
    struct Tab: Decodable { var path: String }
    var tabs: [Tab]
    var selected: String?
  }
  let seen = try JSONDecoder().decode([String: Before].self, from: EditorTabs.encode([key: tabs])!)[key.uuidString]
  t.eq(seen?.tabs.map(\.path), paths)

  // Damage: a file that is gone, one no pane names, a pane listed twice, and junk for the split.
  var torn = split
  torn.root = .split(id: UUID(), axis: .horizontal, fraction: 0.5, first: split.root, second: split.root)
  let fixed = EditorPanes(torn, all: [ids["/a"]!, ids["/b"]!], selected: nil) { $0 == "/c" ? nil : ids[$0] }
  t.eq(fixed.count, 2)
  t.eq(Set(fixed.tabs), [ids["/a"]!, ids["/b"]!])
  let stray = UUID()
  let placed = EditorPanes(split, all: paths.map { ids[$0]! } + [stray], selected: nil) { ids[$0] }
  t.expect(placed.tabs.contains(stray), "a file no pane names is still open")
  let junk = "{\"\(key)\":{\"tabs\":[{\"path\":\"/a\"}],\"split\":{\"root\":7},\"checkout\":7}}"
  t.eq(EditorTabs.decode(Data(junk.utf8))[key], EditorTabs(tabs: [.init(path: "/a")]))
}

func editorSettingsTests(_ t: T) throws {
  // Older configs, and values that can't be used.
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: Data("{}".utf8)).editor, EditorSettings())
  let odd = #"{"editor":{"fontSize":400,"lineHeight":"tall","tabWidth":0,"indent":"zigzag","wraps":true,"new":1},"externalEditor":"zed"}"#
  let read = try JSONDecoder().decode(WalrusConfig.self, from: Data(odd.utf8))
  var expected = EditorSettings()
  expected.fontSize = EditorSettings.sizes.upperBound
  expected.tabWidth = 1
  expected.wraps = true
  t.eq(read.editor, expected)
  t.eq(read.externalEditor, "zed")
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"editor":"vim"}"#.utf8)).editor, EditorSettings())
  t.eq(try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(read)).editor, expected)

  var s = EditorSettings()
  s.zoom(1)
  t.eq(s.fontSize, 13.5)
  s.zoom(-100)
  t.eq(s.fontSize, 9)
  s.zoom(nil)
  t.eq(s.fontSize, EditorSettings.defaultSize)
  t.eq(s.unit(detected: "\t"), "\t")
  s.indent = .spaces
  s.tabWidth = 3
  t.eq(s.unit(detected: "\t"), "   ")
  s.indent = .tabs
  t.eq(s.unit(detected: "  "), "\t")

  /// `|` marks the caret, before and after.
  func tidy(_ text: String, trim: Bool = true, newline: Bool = true, ending: String = "\n") -> String? {
    let at = (text as NSString).range(of: "|").location
    let plain = text.replacingOccurrences(of: "|", with: "") as NSString
    guard let edit = CodeEditing.tidied(
      plain, selection: NSRange(location: at, length: 0), trim: trim, newline: newline, ending: ending) else { return nil }
    let out = NSMutableString(string: plain.replacingCharacters(in: edit.range, with: edit.replacement))
    out.insert("|", at: edit.selection.location)
    return out as String
  }
  t.eq(tidy("a  \nb\t \nc|\n"), "a\nb\nc|\n")
  t.eq(tidy("|a  \nb"), "|a\nb\n")
  t.eq(tidy("a  |  \nb\n"), "a|\nb\n")
  t.eq(tidy("a\r\n  \r\nb  |", ending: "\r\n"), "a\r\n\r\nb|\r\n")
  t.eq(tidy("a  |", newline: false), "a|")
  t.eq(tidy("a  |", trim: false), "a  |\n")
  t.eq(tidy("é 👋🏽  \n|x"), "é 👋🏽\n|x\n")
  t.expect(tidy("a\nb\n|") == nil && tidy("|") == nil && tidy("a |\n", trim: false) == nil, "nothing to do")
  t.eq(tidy("  |"), "|")
}

/// Dragging a tab or a file over the panes: where it lands is what the preview shows.
private func editorPaneDropTests(_ t: T) {
  let a = UUID(), b = UUID(), c = UUID(), file = UUID()
  let size = CGSize(width: 1200, height: 800)
  func land(_ p: EditorPanes, _ x: CGFloat, _ y: CGFloat, tab: UUID? = nil, from: UUID? = nil, in size: CGSize = size) -> EditorPanes.Landing? {
    p.landing(at: CGPoint(x: x, y: y), in: size, header: 29, tab: tab, from: from)
  }
  var p = EditorPanes()
  let left = p.focused
  // An empty editor has nothing to split.
  t.eq(land(p, 1190, 400)?.zone, .center)
  p.open(a)
  p.open(b)
  t.eq(land(p, 1190, 400)?.zone, .edge(.trailing))
  t.eq(land(p, 600, 790)?.zone, .edge(.bottom))
  t.eq(land(p, 600, 400)?.zone, .center)
  t.eq(land(p, 1190, 10)?.zone, .center)  // the tab bar
  let half = land(p, 1190, 400)!.frame
  t.expect(abs(half.width - 600) < 5 && half.maxX == 1200 && half.height == 800, "\(half)")
  t.eq(land(p, 1190, 400, in: CGSize(width: 480, height: 800))?.zone, .center)  // no room beside: a tab

  // A file opens there; the tabs it already has stay.
  p = p.dropping(a, at: .edge(.trailing), of: left)!
  let right = p.focused
  t.eq(p.pane(left)?.tabs, [a, b])
  t.eq(p.pane(right)?.tabs, [a])
  // Quarters, and the whole side at the very edge.
  let quarter = land(p, 1100, 700)!
  t.eq(quarter.zone, .edge(.bottom))
  t.expect(quarter.frame.minX > 590 && quarter.frame.minY > 390, "\(quarter)")
  let row = land(p, 900, 795)!
  t.eq(row.zone, .outer(.bottom))
  t.expect(row.frame.width == 1200 && row.frame.minY > 390, "\(row)")
  let below = p.dropping(file, at: row.zone, of: row.pane)!
  if case .split(_, .vertical, _, let top, .pane(let id)) = below.root {
    t.eq(top.threadIDs, [left, right])
    t.eq(id, below.focused)
  } else { t.expect(false, "not a full-width row") }
  t.expect(land(p, 601, 400) != nil, "the edge between panes is no dead spot")

  // A tab leaves its pane. The only tab of one takes it along, even with four panes there.
  t.expect(land(p, 1190, 400, tab: a, from: right) == nil, "already on that side")
  t.expect(land(p, 900, 400, tab: a, from: right) == nil, "already there")
  t.eq(p.dropping(a, from: right, at: .outer(.bottom), of: right)?.count, 2)
  t.expect(p.dropping(a, from: right, at: .edge(.trailing), of: left) == nil, "looks the same")
  t.eq(p.dropping(a, from: right, at: .edge(.leading), of: left)?.panes.map(\.tabs), [[a], [a, b]])
  var four = below
  four.split(four.focused, .trailing, showing: c)
  t.eq(four.count, 4)
  t.expect(four.dropping(UUID(), at: .edge(.top), of: left) == nil, "four at most")
  t.eq(land(four, 20, 200)?.zone, .center)
  let moved = four.dropping(c, from: four.focused, at: .edge(.top), of: left)
  t.eq(moved?.count, 4)
  t.eq(moved?.current.tabs, [c])
  // Back into one.
  t.eq(p.dropping(a, from: right, at: .center, of: left)?.ids, [left])
}
