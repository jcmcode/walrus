import SwiftUI
import WalrusCore

struct IslandView: View {
  @Bindable var island: ActivityIslandController
  var previewLayout: IslandLayout?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var editing: Bool
  @State private var hoveredRow: UUID?
  private var layout: IslandLayout { previewLayout ?? island.layout }
  private var activity: IslandActivity { island.activity }
  private var reply: IslandActivity.Row? { activity.rows.first { $0.id == island.replyTo } }
  private var transitionAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.18) }
  private let ink = Color.white.opacity(0.94)
  private let secondaryInk = Color.white.opacity(0.63)

  /// Window bounds follow the spring. Only the portion below the camera reveals content;
  /// keeping its final typesetting width avoids text reflow on each animation frame.
  var body: some View {
    GeometryReader { proxy in
      let size = proxy.size
      let shape = IslandOutline(notched: layout.cutout > 0)
      VStack(spacing: 0) {
        header(width: size.width)
        ZStack(alignment: .top) {
          if island.expanded {
            if let reply {
              composer(reply)
                .frame(width: layout.expandedWidth)
                .transition(contentTransition(x: 10))
            } else {
              sessions
                .frame(width: layout.expandedWidth)
                .transition(contentTransition(x: -6))
            }
          } else if let peek = activity.peek {
            completion(peek)
              .id(peek.id)
              .frame(width: layout.peekWidth)
              .transition(contentTransition(y: -5))
          }
        }
        .animation(transitionAnimation, value: island.expanded)
        .animation(transitionAnimation, value: island.replyTo)
        .animation(transitionAnimation, value: activity.peek?.id)
        .frame(width: size.width, height: max(0, size.height - layout.headerHeight), alignment: .top)
        .clipped()
        .allowsHitTesting(island.expanded || activity.peek != nil)
      }
      .frame(width: size.width, height: size.height, alignment: .top)
      .background {
        LinearGradient(colors: [.black, Color(white: 0.045)], startPoint: .top, endPoint: .bottom)
      }
      .overlay {
        shape.stroke(.white.opacity(0.13), lineWidth: 1)
          .mask(LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom))
          .allowsHitTesting(false)
      }
      .clipShape(shape)
      .contentShape(shape)
      .onHover { island.setHovered($0) }
    }
    .foregroundStyle(ink)
    .environment(\.colorScheme, .dark)
    .onExitCommand { island.collapse() }
  }

  private func contentTransition(x: CGFloat = 0, y: CGFloat = 0) -> AnyTransition {
    reduceMotion ? .identity : .opacity.combined(with: .offset(x: x, y: y))
  }

  private var signal: (symbol: String, tint: Color) {
    if activity.needsInput > 0 { return ("ellipsis.message.fill", IslandActivity.Phase.needsInput.tint) }
    if activity.peek != nil { return ("checkmark.circle.fill", IslandActivity.Phase.finished.tint) }
    if activity.running > 0 { return ("waveform", IslandActivity.Phase.working.tint) }
    return ("terminal", secondaryInk)
  }

  private var statusLabel: String {
    if activity.needsInput == 1 { return "1 needs input" }
    if activity.needsInput > 1 { return "\(activity.needsInput) need input" }
    if activity.peek != nil { return "Turn finished" }
    return activity.running > 0 ? "\(activity.running) running" : "Walrus"
  }

  private var count: Int { activity.needsInput > 0 ? activity.needsInput : activity.running }
  private var sessionCount: String { activity.rows.count == 1 ? "1 session" : "\(activity.rows.count) sessions" }

  private var signalIcon: some View {
    let working = activity.running > 0 && activity.needsInput == 0 && activity.peek == nil
    return Image(systemName: signal.symbol)
      .font(.system(size: 14, weight: .semibold))
      .foregroundStyle(signal.tint)
      .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
      .symbolEffect(.variableColor.iterative, options: .repeating, isActive: working && !reduceMotion && previewLayout == nil)
      .frame(width: 18)
      .accessibilityHidden(true)
  }

  private func header(width: CGFloat) -> some View {
    let notch = min(width, layout.cutout)
    let wing = layout.notchWingWidth(at: width)
    // Reveal the labels only as room opens up. The value reverses with the window
    // even when a second click arrives in the middle of the spring.
    let detail = min(1, max(0, notch > 0 ? (wing - 71) / 37 : (width - 238) / 124))
    return Button { island.toggle() } label: {
      HStack(spacing: 0) {
        if notch > 0 {
          // Keep the signal and counter in the wings even halfway through a reversed spring.
          HStack(spacing: 5 * detail) {
            signalIcon
            Text("Walrus").font(Theme.ui(12, .semibold)).fixedSize()
              .frame(width: 42 * detail).clipped().opacity(detail)
          }
          .frame(width: wing)
          .clipped()
          Color.clear.frame(width: notch)
          ZStack {
            Group {
              if activity.peek != nil { Text("Done") }
              else if count > 0 {
                Text(count < 100 ? String(count) : "99+")
                  .contentTransition(reduceMotion ? .identity : .numericText())
              } else { chevron }
            }
            .opacity(1 - detail).foregroundStyle(signal.tint)
            HStack(spacing: 5) {
              Text(sessionCount)
              chevron
            }
            .fixedSize().opacity(detail).foregroundStyle(secondaryInk)
          }
          .font(Theme.ui(11.5, .semibold)).monospacedDigit()
          .frame(width: wing)
          .clipped()
        } else {
          HStack(spacing: 0) {
            signalIcon.padding(.trailing, 8)
            ZStack(alignment: .leading) {
              Text(statusLabel).opacity(1 - detail)
              Text("Walrus").opacity(detail)
            }
            .font(Theme.ui(12, .semibold)).lineLimit(1)
            Spacer(minLength: 4)
            Text(sessionCount).font(Theme.ui(11, .medium)).foregroundStyle(secondaryInk)
              .fixedSize().frame(width: 64 * detail, alignment: .trailing).clipped().opacity(detail)
              .padding(.trailing, 6 * detail)
            chevron
          }
          .padding(.horizontal, 13)
        }
      }
      .frame(width: width, height: layout.headerHeight)
      .contentShape(Rectangle())
      .animation(transitionAnimation, value: signal.symbol)
      .animation(transitionAnimation, value: count)
    }
    .buttonStyle(IslandPressStyle())
    .accessibilityLabel("Walrus, \(statusLabel)")
    .accessibilityHint(island.expanded ? "Collapse the Dynamic Island" : "Show agent sessions")
    .help(island.expanded ? "Collapse" : "Show agent sessions")
  }

  private var chevron: some View {
    Image(systemName: "chevron.down")
      .font(.system(size: 8, weight: .bold)).foregroundStyle(secondaryInk)
      .rotationEffect(.degrees(island.expanded ? 180 : 0))
      .animation(transitionAnimation, value: island.expanded)
  }

  private func completion(_ row: IslandActivity.Row) -> some View {
    Button { island.open(row) } label: {
      HStack(spacing: 7) {
        AgentLogo(agent: row.thread.agent, size: 12, color: secondaryInk)
        Text(row.thread.title).font(Theme.ui(12, .medium)).lineLimit(1)
        Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(secondaryInk)
      }
      .padding(.horizontal, 15)
      .frame(maxWidth: .infinity, minHeight: IslandLayout.peekHeight)
      .contentShape(Rectangle())
    }
    .buttonStyle(IslandPressStyle())
    .accessibilityLabel("Open finished session, \(row.thread.title)")
    .help("Open \(row.thread.title)")
  }

  private var sessions: some View {
    VStack(spacing: 0) {
      if activity.rows.isEmpty {
        Text("No active sessions").font(Theme.ui(12)).foregroundStyle(secondaryInk)
          .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18)
          .frame(height: IslandLayout.rowHeight)
      } else {
        ScrollView {
          VStack(spacing: 0) {
            ForEach(activity.rows) { row in sessionRow(row) }
          }
        }
        .scrollDisabled(activity.rows.count <= 4)
        .frame(height: CGFloat(min(activity.rows.count, 4)) * IslandLayout.rowHeight)
      }
      HStack {
        Button { island.newThread() } label: {
          Label("New thread", systemImage: "plus")
            .padding(.horizontal, 10).frame(height: 25)
            .background(.white.opacity(0.095), in: Capsule())
        }
        .disabled(island.model.newThreadTarget == nil)
        Spacer()
        Button {
          island.collapse()
          island.model.showMainWindow()
        } label: {
          HStack(spacing: 4) {
            Text("Open Walrus")
            Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
          }
          .foregroundStyle(secondaryInk).frame(height: 25)
        }
      }
      .buttonStyle(IslandPressStyle())
      .font(Theme.ui(11, .medium))
      .padding(.horizontal, 16).frame(height: IslandLayout.footerHeight)
      .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.09)).frame(height: 1).padding(.horizontal, 16) }
    }
  }

  private func sessionRow(_ row: IslandActivity.Row) -> some View {
    HStack(spacing: 5) {
      Button { island.open(row) } label: {
        HStack(spacing: 10) {
          AgentLogo(agent: row.thread.agent, size: 16, color: ["claude", "agy"].contains(row.thread.agent) ? nil : ink)
            .frame(width: 32, height: 32)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
          VStack(alignment: .leading, spacing: 3) {
            Text(row.thread.title).font(Theme.ui(12.5, .semibold)).lineLimit(1)
            HStack(spacing: 5) {
              Circle().fill(row.phase.tint).frame(width: 4, height: 4)
              Text(row.phase.label).fixedSize()
              if let project = island.model.project(for: row.thread) {
                Text("·")
                Text(project.name).lineLimit(1)
              }
              if let queued = island.model.existingSession(row.id)?.queued.count, queued > 0 {
                Text("· \(queued) queued").fixedSize()
              }
            }
            .font(Theme.ui(10.5)).foregroundStyle(secondaryInk)
          }
          Spacer(minLength: 0)
          if row.phase == .needsInput {
            HStack(spacing: 4) {
              Text("Review")
              Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .bold))
            }
            .font(Theme.ui(11, .semibold)).foregroundStyle(row.phase.tint)
            .padding(.horizontal, 9).frame(height: 24)
            .background(row.phase.tint.opacity(0.14), in: Capsule())
          }
        }
        .contentShape(Rectangle())
      }
      .help("Open \(row.thread.title) in Walrus")
      if island.canMessage(row) {
        Button { island.compose(row.id) } label: {
          Image(systemName: "bubble.left").font(.system(size: 13, weight: .medium))
            .foregroundStyle(hoveredRow == row.id ? ink : secondaryInk)
            .frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .accessibilityLabel("Message \(row.thread.title)")
        .help("Message this session")
      }
    }
    .buttonStyle(IslandPressStyle())
    .padding(.horizontal, 8).frame(height: IslandLayout.rowHeight - 2)
    .background(.white.opacity(hoveredRow == row.id ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 10))
    .contentShape(Rectangle())
    .onHover { inside in
      if inside { hoveredRow = row.id } else if hoveredRow == row.id { hoveredRow = nil }
    }
    .animation(transitionAnimation, value: hoveredRow == row.id)
    .padding(.horizontal, 8).frame(height: IslandLayout.rowHeight)
  }

  private func composer(_ row: IslandActivity.Row) -> some View {
    let draft = Binding(get: { island.drafts[row.id, default: ""] }, set: { island.drafts[row.id] = $0 })
    let queue = row.phase == .working || row.phase == .starting
    return VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 7) {
        Button { island.back() } label: {
          Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)).frame(width: 23, height: 23)
            .background(.white.opacity(0.085), in: Circle())
        }
        .accessibilityLabel("Back to sessions")
        AgentLogo(agent: row.thread.agent, size: 13, color: secondaryInk)
        Text(row.thread.title).font(Theme.ui(12.5, .semibold)).lineLimit(1)
      }
      if island.canMessage(row) {
        HStack(spacing: 7) {
          TextField(queue ? "Queue a follow-up…" : "Write a message…", text: draft)
            .font(Theme.ui(12.5)).textFieldStyle(.plain)
            .focused($editing)
            .onSubmit { island.send() }
            .onAppear { editing = true }
          Button { island.send() } label: {
            Text(queue ? "Queue" : "Send").font(Theme.ui(11, .semibold))
              .padding(.horizontal, 9).frame(height: 24)
              .background(.white.opacity(0.1), in: Capsule())
          }
          .accessibilityLabel(queue ? "Queue follow-up" : "Send message")
          .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.leading, 11).padding(.trailing, 5).frame(height: 36)
        .background(.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(editing ? 0.23 : 0.09)) }
        if row.phase == .failed {
          Button("Session error · Open thread ↗") { island.open(row) }
            .font(Theme.ui(11)).foregroundStyle(row.phase.tint)
        }
      } else {
        Button(row.phase == .needsInput ? "Review permission request ↗" : "Open thread ↗") { island.open(row) }
          .foregroundStyle(row.phase.tint)
      }
    }
    .buttonStyle(IslandPressStyle())
    .padding(.horizontal, 16)
    .frame(maxWidth: .infinity, minHeight: IslandLayout.composerHeight, alignment: .leading)
  }
}

/// The tiny shoulders blend into the physical notch. The lower corners round as the
/// panel opens, using its current size so a reversed transition keeps the same outline.
private struct IslandOutline: Shape {
  var notched: Bool

  func path(in rect: CGRect) -> Path {
    let radius = min(rect.height / 2, 20, rect.width / 2)
    guard notched else {
      return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
    }
    let shoulder = min(5, radius / 2)
    let x = rect.minX, y = rect.minY, right = rect.maxX, bottom = rect.maxY
    var path = Path()
    path.move(to: CGPoint(x: x, y: y))
    path.addLine(to: CGPoint(x: right, y: y))
    path.addQuadCurve(to: CGPoint(x: right - shoulder, y: y + shoulder), control: CGPoint(x: right - shoulder, y: y))
    path.addLine(to: CGPoint(x: right - shoulder, y: bottom - radius))
    path.addQuadCurve(to: CGPoint(x: right - shoulder - radius, y: bottom), control: CGPoint(x: right - shoulder, y: bottom))
    path.addLine(to: CGPoint(x: x + shoulder + radius, y: bottom))
    path.addQuadCurve(to: CGPoint(x: x + shoulder, y: bottom - radius), control: CGPoint(x: x + shoulder, y: bottom))
    path.addLine(to: CGPoint(x: x + shoulder, y: y + shoulder))
    path.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: x + shoulder, y: y))
    path.closeSubpath()
    return path
  }
}

private struct IslandPressStyle: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.68 : 1)
      .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
  }
}

private extension IslandActivity.Phase {
  var label: String {
    switch self {
    case .needsInput: return "Needs input"
    case .working: return "Working"
    case .starting: return "Starting"
    case .finished: return "Finished"
    case .ready: return "Ready"
    case .failed: return "Session error"
    }
  }

  var tint: Color {
    switch self {
    case .needsInput: return Color(hex: 0xF3C781)
    case .working, .finished: return Color(hex: 0x93DABE)
    case .starting: return Color(hex: 0xACC5F3)
    case .ready: return .white.opacity(0.66)
    case .failed: return Color(hex: 0xFFAEA3)
    }
  }
}
