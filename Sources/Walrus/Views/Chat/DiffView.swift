import SwiftUI
import WalrusCore

struct EditDiffLine: Identifiable {
  enum Kind { case context, add, del, gap }
  let id: Int
  let kind: Kind
  let oldNo: Int?
  let newNo: Int?
  let text: String
}

enum LineDiff {
  /// Unified-style diff with `context` lines around changes.
  static func compute(old: String?, new: String, context: Int = 3) -> [EditDiffLine] {
    let a = old.map { $0.isEmpty ? [] : $0.components(separatedBy: "\n") } ?? []
    let b = new.isEmpty ? [] : new.components(separatedBy: "\n")
    // trim common prefix/suffix
    var p = 0
    while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
    var s = 0
    while s < a.count - p, s < b.count - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
    let ma = Array(a[p..<(a.count - s)])
    let mb = Array(b[p..<(b.count - s)])

    var ops: [(EditDiffLine.Kind, String)] = a[..<p].map { (.context, $0) }
    ops += middle(ma, mb)
    ops += a[(a.count - s)...].map { (.context, $0) }

    var nums: [(Int?, Int?)] = []
    var o = 1
    var n = 1
    for (k, _) in ops {
      switch k {
      case .context:
        nums.append((o, n))
        o += 1
        n += 1
      case .del:
        nums.append((o, nil))
        o += 1
      case .add:
        nums.append((nil, n))
        n += 1
      case .gap: nums.append((nil, nil))
      }
    }
    var keep = [Bool](repeating: false, count: ops.count)
    for (i, op) in ops.enumerated() where op.0 != .context {
      for j in max(0, i - context)...min(ops.count - 1, i + context) { keep[j] = true }
    }
    var rows: [EditDiffLine] = []
    var skipping = false
    for (i, op) in ops.enumerated() {
      if keep[i] {
        skipping = false
        rows.append(
          EditDiffLine(id: rows.count, kind: op.0, oldNo: nums[i].0, newNo: nums[i].1, text: op.1))
      } else if !skipping {
        skipping = true
        rows.append(EditDiffLine(id: rows.count, kind: .gap, oldNo: nil, newNo: nil, text: ""))
      }
    }
    return rows
  }

  private static func middle(_ a: [String], _ b: [String]) -> [(EditDiffLine.Kind, String)] {
    if a.isEmpty { return b.map { (.add, $0) } }
    if b.isEmpty { return a.map { (.del, $0) } }
    if a.count * b.count > 4_000_000 { return a.map { (.del, $0) } + b.map { (.add, $0) } }
    let n = a.count
    let m = b.count
    var t = [[Int32]](repeating: [Int32](repeating: 0, count: m + 1), count: n + 1)
    for i in stride(from: n - 1, through: 0, by: -1) {
      for j in stride(from: m - 1, through: 0, by: -1) {
        t[i][j] = a[i] == b[j] ? t[i + 1][j + 1] + 1 : max(t[i + 1][j], t[i][j + 1])
      }
    }
    var out: [(EditDiffLine.Kind, String)] = []
    var i = 0
    var j = 0
    while i < n, j < m {
      if a[i] == b[j] {
        out.append((.context, a[i]))
        i += 1
        j += 1
      } else if t[i + 1][j] >= t[i][j + 1] {
        out.append((.del, a[i]))
        i += 1
      } else {
        out.append((.add, b[j]))
        j += 1
      }
    }
    while i < n {
      out.append((.del, a[i]))
      i += 1
    }
    while j < m {
      out.append((.add, b[j]))
      j += 1
    }
    return out
  }
}

struct DiffView: View {
  let path: String
  let oldText: String?
  let newText: String
  var cwd: String? = nil
  var maxHeight: CGFloat = 320
  var onOpenFile: ((String) -> Void)? = nil
  @State private var pathHover = false

  var body: some View {
    let lines = LineDiff.compute(old: oldText, new: newText)
    let adds = lines.filter { $0.kind == .add }.count
    let dels = lines.filter { $0.kind == .del }.count
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 7) {
        Image(systemName: FileIcon.symbol(for: path))
          .font(.system(size: 10.5))
          .foregroundStyle(FileIcon.color(for: path))
        if let onOpenFile {
          Button {
            FileActions.open(FileReference.resolve(path, cwd: cwd ?? "/")?.absolutePath ?? path, viewer: { _ in onOpenFile(path) })
          } label: {
            Text(path).lineLimit(1).truncationMode(.head)
              .foregroundStyle(Theme.text)
              .fileHoverStyle($pathHover)
          }
          .buttonStyle(.plain)
          .fileContextMenu(path: path, cwd: cwd)
          .help("Open \(path) in the viewer (⌘-click: default app)")
        } else {
          Text(path).lineLimit(1).truncationMode(.head)
            .foregroundStyle(Theme.text)
        }
        Spacer()
        HStack(spacing: 5) {
          if adds > 0 { Text("+\(adds)").foregroundStyle(Theme.green) }
          if dels > 0 { Text("−\(dels)").foregroundStyle(Theme.red) }
        }
      }
      .font(Theme.mono(11))
      .padding(.horizontal, 10).padding(.vertical, 6)
      .background(Theme.panel)

      Hairline()

      let rowCount = lines.count
      let contentHeight = rowCount < 18 ? max(CGFloat(rowCount) * 19 + 8, 28) : maxHeight
      GeometryReader { geo in
        ScrollView([.horizontal, .vertical]) {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(lines) { l in
              row(l, minWidth: geo.size.width)
            }
          }
          .frame(minWidth: geo.size.width, minHeight: contentHeight, alignment: .topLeading)
          .textSelection(.enabled)
        }
      }
      .frame(height: contentHeight)
      .background(Theme.bg)
    }
    .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: Theme.corner(7)))
    .overlay(RoundedRectangle(cornerRadius: Theme.corner(7)).stroke(Theme.border, lineWidth: 1))
    .clipShape(RoundedRectangle(cornerRadius: Theme.corner(7)))
  }

  @ViewBuilder
  private func row(_ l: EditDiffLine, minWidth: CGFloat) -> some View {
    if l.kind == .gap {
      Text("⋯").font(Theme.mono(10.5)).foregroundStyle(Theme.textFaint)
        .padding(.leading, 78).padding(.vertical, 1)
        .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .leading)
        .background(Theme.sidebar)
    } else {
      HStack(spacing: 0) {
        Text(l.oldNo.map(String.init) ?? "")
          .frame(width: 34, alignment: .trailing)
          .padding(.trailing, 4)
          .foregroundStyle(Theme.textFaint)
        Text(l.newNo.map(String.init) ?? "")
          .frame(width: 34, alignment: .trailing)
          .padding(.trailing, 4)
          .foregroundStyle(Theme.textFaint)
        Text(l.kind == .add ? "+" : l.kind == .del ? "−" : " ")
          .frame(width: 16)
          .foregroundStyle(l.kind == .add ? Theme.green : l.kind == .del ? Theme.red : .clear)
        Text(l.text.isEmpty ? " " : l.text)
          .foregroundStyle(l.kind == .del ? Theme.textDim : Theme.text)
          .fixedSize()
          .padding(.trailing, 12)
        Spacer(minLength: 0)
      }
      .font(Theme.mono(11.5))
      .padding(.vertical, 1.5)
      .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .leading)
      .background(bg(l.kind))
    }
  }

  private func bg(_ k: EditDiffLine.Kind) -> Color {
    switch k {
    case .add: Theme.diffAddBg
    case .del: Theme.diffDelBg
    default: .clear
    }
  }
}
