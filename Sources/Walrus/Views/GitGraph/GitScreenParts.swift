import SwiftUI
import WalrusCore

// Controls shared by the two repository screens (GitHub and the branch graph), so their
// headers, tabs and buttons read as one place.

/// An underlined text tab, like the inspector's Changes and Files.
struct GitScreenTab: View {
  let title: String
  var count: Int?
  let active: Bool
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Text(title).font(Theme.ui(12, .medium))
          .foregroundStyle(active || hover ? Theme.text : Theme.textDim)
        if let count {
          Text("\(count)").font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.textMuted)
        }
      }
      .lineLimit(1).fixedSize()
      .padding(.horizontal, 10)
      .frame(maxHeight: .infinity)
      .overlay(alignment: .bottom) {
        if active { Rectangle().fill(Theme.accent).frame(height: 2) }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .accessibilityAddTraits(active ? .isSelected : [])
  }
}

/// The header's search field. Keys it doesn't take over are left to the screen around it.
struct GitFilterField: View {
  let placeholder: String
  @Binding var text: String
  var onEscape: (() -> KeyPress.Result)?
  /// ↑ and ↓ step through the results without leaving the field.
  let onMove: (Int) -> Void
  let onSubmit: () -> Void
  var maxWidth: CGFloat = 240
  @FocusState private var focused: Bool

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
      TextField(placeholder, text: $text)
        .textFieldStyle(.plain)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.text)
        .focused($focused)
        .onKeyPress(.escape) { onEscape?() ?? .ignored }
        .onKeyPress(.downArrow) { onMove(1); return .handled }
        .onKeyPress(.upArrow) { onMove(-1); return .handled }
        .onSubmit(onSubmit)
      if !text.isEmpty {
        Button { text = "" } label: {
          Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear filter")
      }
    }
    .padding(.leading, 8).padding(.trailing, 5)
    .frame(height: 26)
    .frame(minWidth: 110, maxWidth: maxWidth)
    .themedSurface(.field, in: shape)
    .overlay { shape.stroke(focused ? Theme.accent.opacity(0.7) : Theme.border, lineWidth: 1) }
  }
}

/// A button with a name. The prominent one is the screen's main action; use it once.
struct GitScreenButton: View {
  /// Which ends are rounded: a button and the menu beside it read as one control.
  enum Corners { case all, leading, trailing }

  let title: String
  var symbol: String?
  var prominent = false
  var key: String?
  var corners = Corners.all
  /// Gives way in the middle where there isn't room, for a title with branch names in it.
  var truncates = false
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      GitButtonFace(prominent: prominent, corners: corners, truncates: truncates) {
        HStack(spacing: 6) {
          if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .medium)) }
          Text(title).font(Theme.ui(12, prominent ? .semibold : .medium))
          if let key { Text(key).font(Theme.ui(11)).opacity(0.7).accessibilityHidden(true) }
        }
      }
    }
    .buttonStyle(.plain)
  }
}

/// The button's look alone, also for a menu's label.
struct GitButtonFace<Content: View>: View {
  let prominent: Bool
  var corners = GitScreenButton.Corners.all
  var truncates = false
  @ViewBuilder let content: Content
  @State private var hover = false
  @Environment(\.isEnabled) private var enabled

  var body: some View {
    let leading = corners == .trailing ? 0 : Theme.radius
    let trailing = corners == .leading ? 0 : Theme.radius
    let shape = UnevenRoundedRectangle(
      topLeadingRadius: leading, bottomLeadingRadius: leading, bottomTrailingRadius: trailing,
      topTrailingRadius: trailing)
    content
      .lineLimit(1).truncationMode(.middle).fixedSize(horizontal: !truncates, vertical: true)
      .foregroundStyle(!enabled ? Theme.textFaint : prominent ? Theme.onAccent : Theme.text)
      .padding(.horizontal, corners == .trailing ? 8 : 11).frame(height: 28)
      .background(fill, in: shape)
      .overlay { if !(prominent && enabled) { shape.strokeBorder(Theme.border, lineWidth: 1) } }
      .contentShape(shape)
      .onHover { hover = $0 }
  }

  private var fill: Color {
    guard enabled else { return Theme.raised }
    if prominent { return Theme.accent.opacity(hover ? 0.88 : 1) }
    return hover ? Theme.selected : Theme.raised
  }
}

/// Puts a request in a chat for its agent: a button for the one chat, a menu to pick from several.
struct GitAskAgentButton: View {
  let title: String
  /// The help's opening words, such as "Puts the request".
  let request: String
  let chats: [ThreadInfo]
  let ask: (ThreadInfo) -> Void

  var body: some View {
    if chats.count == 1, let chat = chats.first {
      GitScreenButton(title: title, symbol: "text.bubble") { ask(chat) }
        .help("\(request) in “\(chat.title)”. You send it.")
    } else if !chats.isEmpty {
      Menu {
        ForEach(chats) { chat in Button(chat.title) { ask(chat) } }
      } label: {
        GitButtonFace(prominent: false) {
          HStack(spacing: 6) {
            Image(systemName: "text.bubble").font(.system(size: 11, weight: .medium))
            Text(title).font(Theme.ui(12, .medium))
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
          }
        }
      }
      .menuStyle(.button).buttonStyle(.plain).fixedSize()
      .help("\(request) in the chat you pick. You send it.")
    }
  }
}

/// A screen with nothing to list: what happened, in one line, and what to do about it.
struct GitScreenMessage<Actions: View>: View {
  /// Nil shows a spinner.
  let symbol: String?
  let title: String
  var message = ""
  @ViewBuilder var actions: () -> Actions

  var body: some View {
    VStack(spacing: 14) {
      if let symbol {
        Image(systemName: symbol).font(.system(size: 24, weight: .light)).foregroundStyle(Theme.textMuted)
      } else {
        ProgressView().controlSize(.small)
      }
      VStack(spacing: 5) {
        Text(title).font(Theme.ui(14, .semibold)).foregroundStyle(Theme.text)
        if !message.isEmpty {
          InlineCodeText(
            message, baseFont: Theme.ui(12), monoFont: Theme.mono(11.5), baseColor: Theme.textMuted,
            codeColor: Theme.textDim
          )
          .textSelection(.enabled)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: 420)
        }
      }
      actions()
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

extension GitScreenMessage where Actions == EmptyView {
  init(symbol: String?, title: String, message: String = "") {
    self.init(symbol: symbol, title: title, message: message) { EmptyView() }
  }
}

/// Renders backtick-delimited inline code spans (e.g. `` `main` ``) cleanly in monospace
/// without showing raw backtick characters.
struct InlineCodeText: View {
  let raw: String
  let baseFont: Font
  let monoFont: Font
  let baseColor: Color
  let codeColor: Color

  init(_ raw: String, baseFont: Font, monoFont: Font, baseColor: Color, codeColor: Color) {
    self.raw = raw
    self.baseFont = baseFont
    self.monoFont = monoFont
    self.baseColor = baseColor
    self.codeColor = codeColor
  }

  var body: some View {
    Text(attributed)
  }

  private var attributed: AttributedString {
    var result = AttributedString()
    let parts = raw.split(separator: "`", omittingEmptySubsequences: false)
    for (idx, part) in parts.enumerated() where !part.isEmpty {
      var chunk = AttributedString(String(part))
      let isCode = idx % 2 == 1 && idx < parts.count - 1
      chunk.font = isCode ? monoFont : baseFont
      chunk.foregroundColor = isCode ? codeColor : baseColor
      result.append(chunk)
    }
    return result
  }
}

/// Simple wrapping horizontal flow layout for branch and label names (avoids LazyVGrid hangs).
struct ChipFlowLayout: Layout {
  var spacing: CGFloat = 5
  var lineSpacing: CGFloat = 5

  /// Each subview's size and wrapped origin, plus the overall size, within `maxWidth`.
  private func arrange(_ subviews: Subviews, maxWidth: CGFloat) -> (frames: [CGRect], size: CGSize) {
    var frames: [CGRect] = []
    var x: CGFloat = 0
    var y: CGFloat = 0
    var rowH: CGFloat = 0
    var widest: CGFloat = 0
    for view in subviews {
      var s = view.sizeThatFits(.unspecified)
      // A name longer than the whole line truncates instead of running out of the panel.
      if s.width > maxWidth { s = view.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil)) }
      if x > 0 && x + s.width > maxWidth {
        x = 0
        y += rowH + lineSpacing
        rowH = 0
      }
      frames.append(CGRect(origin: CGPoint(x: x, y: y), size: s))
      widest = max(widest, x + s.width)
      x += s.width + spacing
      rowH = max(rowH, s.height)
    }
    return (frames, CGSize(width: min(maxWidth, widest), height: y + rowH))
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    arrange(subviews, maxWidth: proposal.width ?? .infinity).size
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    // A hair wider than measured, so rounding can't wrap a line that just fitted.
    let frames = arrange(subviews, maxWidth: bounds.width + 0.5).frames
    for (view, f) in zip(subviews, frames) {
      view.place(
        at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), proposal: ProposedViewSize(f.size))
    }
  }
}

extension String {
  /// Cut in the middle to `limit` characters. Branch names differ at both ends, and cutting
  /// the text itself keeps a label as wide as its name, where a maximum frame would stretch it.
  func middleTruncated(to limit: Int) -> String {
    guard count > limit, limit > 2 else { return self }
    let tail = (limit - 1) / 2
    return prefix(limit - 1 - tail) + "…" + suffix(tail)
  }
}
