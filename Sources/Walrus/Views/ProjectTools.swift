import SwiftUI

/// One icon in the row under a project's chats. The list it stands for opens in a popover,
/// so it costs the sidebar no height until asked for.
struct ProjectToolButton: View {
  let title: String
  let symbol: String
  let count: Int
  var warning = false
  @Binding var open: Bool
  @State private var hover = false

  var body: some View {
    Button { open.toggle() } label: {
      HStack(spacing: 3) {
        Image(systemName: symbol).font(.system(size: 11))
        if count > 0 { Text("\(count)").font(Theme.mono(10)).foregroundStyle(Theme.textFaint) }
        if warning {
          Circle().fill(Theme.amber).frame(width: 6, height: 6)
        }
      }
      .foregroundStyle(open || hover ? Theme.text : Theme.textMuted)
      .fixedSize()
      .padding(.horizontal, 6).frame(minWidth: 26).frame(height: 22)
      .background(open || hover ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help(warning ? "\(title) · Needs attention" : title)
    .accessibilityLabel("\(title), \(count)" + (warning ? ", needs attention" : ""))
  }
}

/// The popover behind a `ProjectToolButton`: as tall as its list, scrolling past a limit.
struct ProjectToolPanel<Actions: View, Content: View>: View {
  let title: String
  var detail: String?
  @ViewBuilder var actions: () -> Actions
  @ViewBuilder var content: () -> Content
  @State private var height: CGFloat = 40

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Text(title).font(Theme.ui(12, .semibold)).lineLimit(1)
        Spacer(minLength: 0)
        if let detail { Text(detail).font(Theme.ui(10)).foregroundStyle(Theme.textFaint) }
        actions()
      }
      .padding(.horizontal, 12).frame(height: 30)
      Hairline()
      ScrollView {
        VStack(alignment: .leading, spacing: 2) { content() }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(6)
          .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
      }
      .scrollBounceBehavior(.basedOnSize)
      .frame(height: min(height, 420))
    }
    .frame(width: 300)
    .font(Theme.ui(11))
    .foregroundStyle(Theme.text)
    .background(Theme.sidebar)
  }
}
