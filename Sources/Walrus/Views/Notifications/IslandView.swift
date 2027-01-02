import AppKit
import SwiftUI
import WalrusCore

/// Fixed black palette so the island blends with the MacBook notch regardless of app theme.
private enum IslandPalette {
  static let background = Color(red: 0, green: 0, blue: 0)
  static let ink = Color.white.opacity(0.95)
  static let inkSecondary = Color.white.opacity(0.62)
  static let inkMuted = Color.white.opacity(0.42)
  static let tile = Color.white.opacity(0.07)
  static let tileHover = Color.white.opacity(0.11)
  static let card = Color.white.opacity(0.055)
  static let field = Color.white.opacity(0.08)
  static let divider = Color.white.opacity(0.10)
  static let rim = Color.white.opacity(0.15)

  static let amber = Color(hex: 0xFFB020)
  static let working = Color(hex: 0x58A6FF)
  static let green = Color(hex: 0x30D158)
  static let red = Color(hex: 0xFF453A)
}

struct IslandView: View {
  let island: ActivityIslandController
  var previewLayout: IslandLayout?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var editing: Bool
  @State private var hoveredRow: UUID?

  private var layout: IslandLayout { previewLayout ?? island.layout }
  private var activity: IslandActivity { island.activity }
  private var reply: IslandActivity.Row? { activity.rows.first { $0.id == island.replyTo } }
  private var transitionAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.16) }
  private var shellContentAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.24) }
  private var chevronAnimation: Animation? { reduceMotion ? nil : .spring(duration: 0.44, bounce: 0.08) }

  /// Window bounds follow the spring. Only the portion below the camera reveals content;
  /// keeping its final typesetting width avoids text reflow on each animation frame.
  var body: some View {
    GeometryReader { proxy in
      let size = proxy.size
      let bodyVisibleHeight = max(0, size.height - layout.headerHeight)
      let openProgress = islandSmoothstep(bodyVisibleHeight / 36)
      let bodyReveal = islandSmoothstep(bodyVisibleHeight / 34)
      let shoulder: CGFloat = layout.hasNotch
        ? min(8 + 5 * openProgress, size.height / 2, size.width / 4)
        : 0
      let shape = IslandOutline(notched: layout.hasNotch, headerHeight: layout.headerHeight)

      VStack(spacing: 0) {
        header(width: size.width, shoulder: shoulder)
        ZStack(alignment: .top) {
          let bodyPad: CGFloat = layout.hasNotch ? 13 : 0
          if island.expanded {
            if let reply {
              composer(reply)
                .padding(.horizontal, bodyPad)
                .frame(width: layout.expandedWidth)
                .transition(contentTransition(x: 10))
            } else {
              sessions
                .padding(.horizontal, bodyPad)
                .frame(width: layout.expandedWidth)
                .transition(
                  reduceMotion
                    ? .identity
                    : .opacity.combined(with: .offset(y: -8)).combined(with: .scale(scale: 0.97, anchor: .top))
                )
            }
          } else if let peek = activity.activePeek {
            switch peek {
            case .permission(let row):
              permissionPeek(row)
                .id("perm-\(row.id)")
                .padding(.horizontal, bodyPad)
                .frame(width: layout.peekWidth)
                .transition(contentTransition(y: -6))
            case .completion(let row):
              completionPeek(row)
                .id("done-\(row.id)")
                .padding(.horizontal, bodyPad)
                .frame(width: layout.peekWidth)
                .transition(contentTransition(y: -6))
            }
          }
        }
        .opacity(bodyReveal)
        .animation(shellContentAnimation, value: island.expanded)
        .animation(shellContentAnimation, value: island.replyTo)
        .animation(shellContentAnimation, value: activity.activePeek)
        .frame(width: size.width, height: bodyVisibleHeight, alignment: .top)
        .clipped()
        .allowsHitTesting(island.expanded || activity.activePeek != nil)
      }
      .frame(width: size.width, height: size.height, alignment: .top)
      .background { shape.fill(IslandPalette.background) }
      .overlay {
        if layout.hasNotch {
          if openProgress > 0.04 {
            IslandNotchRim(headerHeight: layout.headerHeight)
              .stroke(
                LinearGradient(
                  colors: [.clear, IslandPalette.rim.opacity(0.65 * openProgress), IslandPalette.rim.opacity(openProgress)],
                  startPoint: .top,
                  endPoint: .bottom
                ),
                lineWidth: 0.75
              )
              .allowsHitTesting(false)
          }
        } else {
          shape.stroke(
            LinearGradient(
              colors: [Color.white.opacity(0.18), Color.white.opacity(0.08)],
              startPoint: .top,
              endPoint: .bottom
            ),
            lineWidth: 0.75
          )
          .allowsHitTesting(false)
        }
      }
      .clipShape(shape)
      .contentShape(shape)
      .onHover { island.setHovered($0) }
    }
    .foregroundStyle(IslandPalette.ink)
    .tint(IslandPalette.working)
    .environment(\.colorScheme, .dark)
    .onExitCommand { island.handleEscape() }
  }

  private func contentTransition(x: CGFloat = 0, y: CGFloat = 0) -> AnyTransition {
    reduceMotion ? .identity : .opacity.combined(with: .offset(x: x, y: y))
  }

  private var primaryWorkingRow: IslandActivity.Row? {
    activity.rows.first { $0.phase.isBusy }
  }

  private var signal: (symbol: String, tint: Color) {
    if activity.needsInput > 0 { return ("hand.raised.fill", IslandPalette.amber) }
    if activity.peek != nil { return ("checkmark.circle.fill", IslandPalette.green) }
    if activity.running > 0 { return ("waveform", IslandPalette.working) }
    return ("terminal", IslandPalette.inkSecondary)
  }

  private var statusLabel: String? {
    if activity.needsInput == 1 { return "1 needs input" }
    if activity.needsInput > 1 { return "\(activity.needsInput) need input" }
    if activity.peek != nil { return "Turn finished" }
    return activity.running > 0 ? "\(activity.running) running" : nil
  }

  private var count: Int { activity.needsInput > 0 ? activity.needsInput : activity.running }
  private var sessionCount: String { activity.rows.count == 1 ? "1 session" : "\(activity.rows.count) sessions" }

  private var isActivelyWorking: Bool {
    activity.running > 0 && activity.needsInput == 0 && activity.peek == nil
  }

  private var signalIcon: some View {
    Group {
      if isActivelyWorking, activity.running == 1, let single = primaryWorkingRow {
        IslandAgentLogo(agent: single.thread.agent, size: 14)
      } else {
        AnimatedSymbol(
          name: signal.symbol, size: 13, weight: .semibold, color: signal.tint,
          effect: isActivelyWorking && !reduceMotion && previewLayout == nil ? .variableColor : nil,
          animatesReplacement: !reduceMotion)
      }
    }
    .frame(width: 18, height: 18)
    .accessibilityHidden(true)
  }

  private func header(width: CGFloat, shoulder: CGFloat) -> some View {
    let notch = min(width, layout.cutout)
    let wing = layout.notchWingWidth(at: width)
    // Reveal expanded header labels only once the panel opens past the completion-peek size.
    let detail = islandSmoothstep(notch > 0 ? (wing - 92) / 30 : (width - 290) / 80)
    let compactVisible = detail < 0.98
    return Button { island.toggle() } label: {
      HStack(spacing: 0) {
        if notch > 0 {
          IslandWingLayout(edgeAlignment: .leading, fraction: detail) {
            HStack(spacing: 6 * detail) {
              signalIcon
              IslandLabelReveal(fraction: detail, anchor: .leading) { walrusTitle }
              .clipped().opacity(detail)
            }
          }
          .padding(.leading, shoulder + 4 * detail)
          .frame(width: wing, height: layout.headerHeight)
          .clipped()

          Color.clear.frame(width: notch)

          ZStack {
            if compactVisible {
              IslandWingLayout(edgeAlignment: .trailing, fraction: detail) {
                Group {
                  if activity.permissionPeek != nil {
                    Text("Ask").foregroundStyle(IslandPalette.amber)
                  } else if activity.peek != nil {
                    Text("Done").foregroundStyle(IslandPalette.green)
                  } else if activity.needsInput > 0 {
                    countText(IslandPalette.amber)
                  } else if activity.running == 1 {
                    IslandEqualizer(
                      tint: IslandPalette.working,
                      animate: !reduceMotion && previewLayout == nil
                    )
                  } else if count > 0 {
                    countText(IslandPalette.ink)
                  } else {
                    chevron
                  }
                }
                .fixedSize()
              }
              .opacity(1 - detail)
            }

            IslandWingLayout(edgeAlignment: .trailing, fraction: detail) {
              HStack(spacing: 5) {
                Text(sessionCount)
                chevron
              }
              .fixedSize()
            }
            .opacity(detail).foregroundStyle(IslandPalette.inkSecondary)
          }
          .font(Theme.ui(11.5, .semibold)).monospacedDigit()
          .padding(.trailing, shoulder + 6 * detail)
          .frame(width: wing, height: layout.headerHeight)
          .clipped()
        } else {
          HStack(spacing: 0) {
            signalIcon.padding(.trailing, 8)
            ZStack(alignment: .leading) {
              Text(statusLabel ?? "Walrus")
                .foregroundStyle(activity.needsInput > 0 ? IslandPalette.amber : IslandPalette.ink)
                .opacity(1 - detail)
              walrusTitle.opacity(detail)
            }
            .font(Theme.ui(12, .semibold)).lineLimit(1)
            Spacer(minLength: 6)
            if isActivelyWorking && detail < 0.2 {
              IslandEqualizer(tint: IslandPalette.working, animate: !reduceMotion && previewLayout == nil)
                .padding(.trailing, 6)
                .opacity(1 - detail * 5)
            }
            IslandLabelReveal(fraction: detail, anchor: .trailing) {
              Text(sessionCount).font(Theme.ui(11, .medium)).foregroundStyle(IslandPalette.inkSecondary)
            }
            .clipped().opacity(detail).padding(.trailing, 6 * detail)
            chevron
          }
          .padding(.horizontal, 14)
        }
      }
      .frame(width: width, height: layout.headerHeight)
      .contentShape(Rectangle())
      .animation(transitionAnimation, value: signal.symbol)
      .animation(transitionAnimation, value: count)
    }
    .buttonStyle(IslandPressStyle())
    .accessibilityLabel("Walrus Dynamic Island")
    .accessibilityValue(island.expanded ? "Expanded, \(sessionCount)" : (statusLabel ?? "Idle"))
    .accessibilityHint(island.expanded ? "Collapse the Dynamic Island" : "Show agent sessions")
    .help(island.expanded ? "Collapse" : "Show agent sessions")
  }

  private var walrusTitle: some View {
    HStack(spacing: 6) {
      Text("Walrus").font(Theme.ui(12, .semibold)).foregroundStyle(IslandPalette.ink)
      if activity.needsInput > 0 {
        statusPill("\(activity.needsInput)", tint: IslandPalette.amber)
      } else if activity.running > 0 {
        statusPill("\(activity.running)", tint: IslandPalette.working)
      }
    }
  }

  private func countText(_ color: Color) -> some View {
    Text(count < 100 ? String(count) : "99+")
      .foregroundStyle(color)
      .contentTransition(reduceMotion ? .identity : .numericText())
  }

  private func statusPill(_ text: String, tint: Color) -> some View {
    Text(text)
      .font(Theme.ui(10, .bold)).monospacedDigit()
      .foregroundStyle(tint)
      .padding(.horizontal, 5).frame(height: 16)
      .background(tint.opacity(0.18), in: Capsule())
  }

  private var chevron: some View {
    Image(systemName: "chevron.down")
      .font(.system(size: 8, weight: .bold)).foregroundStyle(IslandPalette.inkSecondary)
      .rotationEffect(.degrees(island.expanded ? 180 : 0))
      .animation(chevronAnimation, value: island.expanded)
  }

  private func dismissButton(size: CGFloat, iconSize: CGFloat, label: String, help: String) -> some View {
    Button { island.dismissPeek() } label: {
      Image(systemName: "xmark")
        .font(.system(size: iconSize, weight: .bold))
        .foregroundStyle(IslandPalette.inkMuted)
        .frame(width: size, height: size)
        .contentShape(Circle())
    }
    .accessibilityLabel(label)
    .help(help)
  }

  private func peekPill(_ title: String, fg: Color, bg: Color, weight: Font.Weight = .semibold, pad: CGFloat = 10) -> some View {
    Text(title)
      .font(Theme.ui(11, weight))
      .foregroundStyle(fg)
      .padding(.horizontal, pad).frame(height: 24)
      .background(bg, in: Capsule())
  }

  // MARK: - Compact Peek Banners

  private func permissionPeek(_ row: IslandActivity.Row) -> some View {
    let prompt = island.model.existingSession(row.id)?.permission
    let actions = prompt.map { IslandActivity.quickActions(for: $0) }
    let shown = permissionShown(row, prompt)

    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Button { island.expand() } label: {
          HStack(spacing: 8) {
            IslandAgentLogo(agent: row.thread.agent, size: 14)
              .frame(width: 24, height: 24)
              .background(IslandPalette.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
            if let device = island.model.deviceLabel(row.thread) {
              DeviceMarkLabel(name: device, size: 10, color: IslandPalette.ink)
            }
            Text(row.thread.title)
              .font(Theme.ui(11.5, .semibold))
              .foregroundStyle(IslandPalette.ink)
              .lineLimit(1)
            Spacer(minLength: 0)
          }
          .contentShape(Rectangle())
        }
        .help("Expand the island")

        if !shown.whole {
          Button { island.open(row) } label: {
            peekPill("Review in Walrus", fg: IslandPalette.background, bg: IslandPalette.amber)
          }
          .help("Open \(row.thread.title) in Walrus")
        } else if let prompt, let allow = actions?.allow {
          Button { island.respond(rowID: row.id, prompt: prompt, optionID: allow.id) } label: {
            peekPill("Allow", fg: IslandPalette.background, bg: IslandPalette.amber)
          }
          .help(allow.name)
        }
        if let prompt, let deny = actions?.deny {
          Button { island.respond(rowID: row.id, prompt: prompt, optionID: deny.id) } label: {
            peekPill("Deny", fg: IslandPalette.ink, bg: IslandPalette.tileHover, weight: .medium, pad: 9)
          }
          .help(deny.name)
        }
        if shown.whole && actions?.allow == nil && actions?.deny == nil {
          Button { island.expand() } label: {
            peekPill("Review", fg: IslandPalette.background, bg: IslandPalette.amber)
          }
          .help("Inspect all permission options")
        }
        dismissButton(size: 20, iconSize: 9, label: "Dismiss banner", help: "Hide banner")
      }
      // Full width under the buttons: what Allow would run has to be readable here.
      Button { island.expand() } label: {
        permissionDetail(shown, ink: IslandPalette.ink)
      }
    }
    .buttonStyle(IslandPressStyle())
    .padding(.horizontal, 14)
    .frame(maxWidth: .infinity, minHeight: IslandLayout.permissionPeekHeight)
  }

  private func completionPeek(_ row: IslandActivity.Row) -> some View {
    HStack(spacing: 8) {
      Button { island.open(row) } label: {
        HStack(spacing: 8) {
          IslandAgentLogo(agent: row.thread.agent, size: 13)
          Text(row.thread.title)
            .font(Theme.ui(12, .medium))
            .foregroundStyle(IslandPalette.ink)
            .lineLimit(1)
          if let device = island.model.deviceLabel(row.thread) {
            DeviceMarkLabel(name: device, color: IslandPalette.inkSecondary)
          }
          Spacer(minLength: 4)
          Image(systemName: "arrow.up.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(IslandPalette.inkSecondary)
        }
        .contentShape(Rectangle())
      }
      .accessibilityLabel("Open finished session, \(row.thread.title)")
      .help("Open \(row.thread.title)")

      dismissButton(size: 18, iconSize: 8.5, label: "Dismiss completion notice", help: "Dismiss")
    }
    .buttonStyle(IslandPressStyle())
    .padding(.horizontal, 14)
    .frame(maxWidth: .infinity, minHeight: IslandLayout.peekHeight)
  }

  private func permissionShown(_ row: IslandActivity.Row, _ prompt: PermissionPrompt?) -> IslandActivity.PermissionDetail {
    let model = island.model
    let owner = IslandActivity.owner(of: row.thread, lookup: model.threadInfo(for:)).flatMap(model.threadInfo(for:)) ?? row.thread
    var detail = IslandActivity.permissionDetail(
      prompt, threadCWD: model.folder(of: owner), sessionCWD: model.folder(of: row.thread))
    if detail.isCommand && !Self.fitsDetail(detail.text) { detail.whole = false }
    return detail
  }

  /// Whether a command shows uncut in the two lines a banner or row has, measured a little narrower
  /// than the narrower of the two.
  static func fitsDetail(_ command: String) -> Bool {
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)]
    func height(_ text: String) -> CGFloat {
      (text as NSString).boundingRect(
        with: CGSize(width: 360, height: CGFloat.greatestFiniteMagnitude),
        options: .usesLineFragmentOrigin, attributes: attributes).height
    }
    return height(command) <= height("A") * 2 + 1
  }

  /// Two lines of the command in mono, else of the request's title. The system's mono font, not the
  /// code font: the height here is fixed.
  private func permissionDetail(_ detail: IslandActivity.PermissionDetail, ink: Color) -> some View {
    Text(detail.text)
      .font(detail.isCommand ? .system(size: 10.5, design: .monospaced) : Theme.ui(11))
      .foregroundStyle(ink)
      .lineLimit(2)
      .truncationMode(.middle)
      .multilineTextAlignment(.leading)
      .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
      .contentShape(Rectangle())
      .help(detail.whole ? detail.text : "\(detail.text)\nOpen in Walrus to review the whole request.")
  }

  // MARK: - Expanded Sessions List

  private var sessions: some View {
    VStack(spacing: 0) {
      Color.clear.frame(height: IslandLayout.bodyTopPadding)
      if activity.rows.isEmpty {
        HStack(spacing: 8) {
          Image(systemName: "moon.zzz")
            .font(.system(size: 12))
            .foregroundStyle(IslandPalette.inkMuted)
          Text("No active sessions")
            .font(Theme.ui(12))
            .foregroundStyle(IslandPalette.inkSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .frame(height: layout.bodyRowsHeight)
      } else {
        ScrollView {
          VStack(spacing: 0) {
            ForEach(activity.rows) { row in
              if row.phase == .needsInput {
                permissionSessionRow(row)
              } else {
                IslandStandardRowView(
                  island: island,
                  row: row,
                  isHovered: hoveredRow == row.id,
                  transitionAnimation: transitionAnimation
                ) { inside in
                  if inside { hoveredRow = row.id } else if hoveredRow == row.id { hoveredRow = nil }
                }
              }
            }
          }
        }
        .scrollDisabled(!layout.rowsScrollable)
        .frame(height: layout.bodyRowsHeight)
      }
      HStack {
        Button { island.newThread() } label: {
          Label("New thread", systemImage: "plus")
            .foregroundStyle(IslandPalette.ink)
            .padding(.horizontal, 10).frame(height: 26)
            .background(IslandPalette.tile, in: Capsule())
            .overlay { Capsule().stroke(IslandPalette.divider, lineWidth: 0.75) }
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
          .foregroundStyle(IslandPalette.inkSecondary).frame(height: 26)
        }
      }
      .buttonStyle(IslandPressStyle())
      .font(Theme.ui(11, .medium))
      .padding(.horizontal, 16).frame(height: IslandLayout.footerHeight)
      .overlay(alignment: .top) {
        Rectangle().fill(IslandPalette.divider).frame(height: 0.75).padding(.horizontal, 16)
      }
    }
  }

  private func permissionSessionRow(_ row: IslandActivity.Row) -> some View {
    let prompt = island.model.existingSession(row.id)?.permission
    let firstAllowID = prompt?.options.first(where: { $0.kind == "allow_once" })?.id
      ?? prompt?.options.first(where: { $0.kind.hasPrefix("allow") })?.id
    let shown = permissionShown(row, prompt)

    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        IslandAgentLogo(agent: row.thread.agent, size: 14)
          .frame(width: 24, height: 24)
          .background(IslandPalette.amber.opacity(0.16), in: RoundedRectangle(cornerRadius: 7))
        islandRowTitle(row.thread, project: island.model.project(for: row.thread), device: island.model.deviceLabel(row.thread), size: 12)
        Spacer(minLength: 4)
        Button { island.open(row) } label: {
          Image(systemName: "arrow.up.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(IslandPalette.inkSecondary)
            .frame(width: 24, height: 24)
            .background(IslandPalette.tile, in: Circle())
        }
        .help("Open \(row.thread.title) in Walrus")
        .accessibilityLabel("Open \(row.thread.title) in Walrus")
      }

      permissionDetail(shown, ink: IslandPalette.inkSecondary)

      HStack(spacing: 6) {
        if let prompt, !shown.whole {
          reviewButton(row)
          if let deny = IslandActivity.quickActions(for: prompt).deny {
            Button { island.respond(rowID: row.id, prompt: prompt, optionID: deny.id) } label: {
              Text("Deny")
                .font(Theme.ui(11, .medium))
                .foregroundStyle(IslandPalette.red.opacity(0.95))
                .padding(.horizontal, 10).frame(height: 24)
                .background(IslandPalette.red.opacity(0.14), in: Capsule())
            }
            .help(deny.name)
          }
        } else if let prompt, !prompt.options.isEmpty {
          let partitioned = IslandActivity.partitionOptions(prompt.options)
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
              ForEach(partitioned.inline, id: \.option.id) { item in
                let option = item.option
                let isPrimary = option.id == firstAllowID
                let isReject = option.kind.hasPrefix("reject")
                Button { island.respond(rowID: row.id, prompt: prompt, optionID: option.id) } label: {
                  Text(item.label)
                    .font(Theme.ui(11, isPrimary ? .semibold : .medium))
                    .foregroundStyle(
                      isPrimary ? IslandPalette.background
                        : (isReject ? IslandPalette.red.opacity(0.95) : IslandPalette.ink)
                    )
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10).frame(height: 24)
                    .background(
                      isPrimary ? IslandPalette.amber
                        : (isReject ? IslandPalette.red.opacity(0.14) : IslandPalette.tileHover),
                      in: Capsule()
                    )
                }
                .help(option.name)
              }
              if !partitioned.overflow.isEmpty {
                permissionOptionsMenu(title: "More", options: partitioned.overflow, rowID: row.id, prompt: prompt)
              }
            }
            permissionOptionsMenu(title: "Choose action", options: prompt.options, rowID: row.id, prompt: prompt, prominent: true)
          }
        } else {
          reviewButton(row)
        }
        Spacer(minLength: 0)
      }
    }
    .buttonStyle(IslandPressStyle())
    .padding(.horizontal, 11).padding(.vertical, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .frame(height: IslandLayout.permissionRowHeight - 6)
    .background(IslandPalette.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .stroke(IslandPalette.amber.opacity(0.26), lineWidth: 0.75)
        .allowsHitTesting(false)
    }
    .padding(.horizontal, 12)
    .frame(height: IslandLayout.permissionRowHeight)
  }

  private func reviewButton(_ row: IslandActivity.Row) -> some View {
    Button { island.open(row) } label: {
      HStack(spacing: 4) {
        Text("Review in Walrus")
        Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .bold))
      }
      .font(Theme.ui(11, .semibold))
      .foregroundStyle(IslandPalette.background)
      .padding(.horizontal, 10).frame(height: 24)
      .background(IslandPalette.amber, in: Capsule())
    }
  }

  private func permissionOptionsMenu(
    title: String,
    options: [PermissionOption],
    rowID: UUID,
    prompt: PermissionPrompt,
    prominent: Bool = false
  ) -> some View {
    Menu {
      ForEach(options) { option in
        Button(option.name) {
          island.respond(rowID: rowID, prompt: prompt, optionID: option.id)
        }
      }
    } label: {
      HStack(spacing: 4) {
        Text(title)
        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
      }
      .font(Theme.ui(11, prominent ? .semibold : .medium))
      .foregroundStyle(prominent ? IslandPalette.background : IslandPalette.inkSecondary)
      .fixedSize(horizontal: true, vertical: false)
      .padding(.horizontal, 10).frame(height: 24)
      .background(prominent ? IslandPalette.amber : IslandPalette.tile, in: Capsule())
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .help("Choose a permission option")
  }

  // MARK: - Quick Reply Composer

  private func composer(_ row: IslandActivity.Row) -> some View {
    let draft = Binding(get: { island.drafts[row.id, default: ""] }, set: { island.drafts[row.id] = $0 })
    let queue = row.phase.isBusy
    let fieldShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

    return VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Button { island.back() } label: {
          Image(systemName: "chevron.left")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(IslandPalette.ink)
            .frame(width: 24, height: 24)
            .background(IslandPalette.tile, in: Circle())
        }
        .accessibilityLabel("Back to sessions")
        IslandAgentLogo(agent: row.thread.agent, size: 13)
        Text(row.thread.title)
          .font(Theme.ui(12.5, .semibold))
          .foregroundStyle(IslandPalette.ink)
          .lineLimit(1)
        if let device = island.model.deviceLabel(row.thread) {
          DeviceMarkLabel(name: device, color: IslandPalette.inkSecondary)
        }
        Spacer(minLength: 0)
        Button { island.open(row) } label: {
          Image(systemName: "arrow.up.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(IslandPalette.inkSecondary)
            .frame(width: 24, height: 24)
        }
        .help("Open in Walrus")
      }

      if island.canMessage(row) {
        HStack(spacing: 8) {
          TextField(queue ? "Queue a follow-up…" : "Write a message…", text: draft)
            .font(Theme.ui(12.5))
            .foregroundStyle(IslandPalette.ink)
            .textFieldStyle(.plain)
            .tint(IslandPalette.ink)
            .focused($editing)
            .onSubmit { island.send() }
            .onAppear {
              editing = true
              island.updateInsertionPoint(IslandPalette.ink)
            }
          Button { island.send() } label: {
            Text(queue ? "Queue" : "Send")
              .font(Theme.ui(11, .semibold))
              .foregroundStyle(IslandPalette.background)
              .padding(.horizontal, 10).frame(height: 25)
              .background(IslandPalette.ink, in: Capsule())
          }
          .accessibilityLabel(queue ? "Queue follow-up" : "Send message")
          .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.leading, 12).padding(.trailing, 5).frame(height: 38)
        .background(IslandPalette.field, in: fieldShape)
        .overlay {
          fieldShape.strokeBorder(
            editing ? IslandPalette.working.opacity(0.85) : IslandPalette.divider,
            lineWidth: editing ? 1.25 : 0.75
          )
          .allowsHitTesting(false)
        }
        if island.unsavedReplies.contains(row.id) {
          Text(AppModel.submissionSaveFailure)
            .font(Theme.ui(11)).foregroundStyle(IslandPalette.amber)
        } else if row.phase == .failed {
          Button("Session error · Open thread ↗") { island.open(row) }
            .font(Theme.ui(11)).foregroundStyle(IslandPalette.red)
        }
      } else {
        Button(row.phase == .needsInput ? "Review permission request ↗" : "Open thread ↗") { island.open(row) }
          .foregroundStyle(IslandPalette.amber)
      }
    }
    .buttonStyle(IslandPressStyle())
    .padding(.horizontal, 16)
    .frame(maxWidth: .infinity, minHeight: IslandLayout.composerHeight, alignment: .leading)
  }
}

// MARK: - Isolated Row Subview (scopes streaming observation to each row)

private struct IslandStandardRowView: View {
  let island: ActivityIslandController
  let row: IslandActivity.Row
  let isHovered: Bool
  let transitionAnimation: Animation?
  let onHoverChange: (Bool) -> Void

  var body: some View {
    let session = island.model.existingSession(row.id)
    // Read `summary` (not `items`) to avoid re-evaluating on every streaming flush.
    let detail = (session?.summary ?? TranscriptSummary()).islandDetail(phase: row.phase)
    let queuedCount = session?.queued.count ?? 0
    let isWorking = row.phase == .working

    HStack(spacing: 6) {
      Button { island.open(row) } label: {
        HStack(spacing: 10) {
          ZStack(alignment: .bottomTrailing) {
            IslandAgentLogo(agent: row.thread.agent, size: 16)
              .frame(width: 34, height: 34)
              .background(IslandPalette.tile, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            Circle()
              .fill(row.phase.tint)
              .frame(width: 7, height: 7)
              .overlay { Circle().stroke(IslandPalette.background, lineWidth: 1.5) }
              .offset(x: 1, y: 1)
          }
          VStack(alignment: .leading, spacing: 2.5) {
            islandRowTitle(row.thread, project: island.model.project(for: row.thread), device: island.model.deviceLabel(row.thread), size: 12.5)
            HStack(spacing: 5) {
              Text(detail ?? row.phase.label)
                .lineLimit(1)
              if queuedCount > 0 {
                Text("· \(queuedCount) queued").fixedSize()
              }
            }
            .font(Theme.ui(11))
            .foregroundStyle(isHovered ? IslandPalette.ink.opacity(0.82) : IslandPalette.inkSecondary)
          }
          Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
      }
      .help("Open \(row.thread.title) in Walrus")
      .accessibilityHint("Open this session in Walrus")

      if isWorking {
        let stopLabel = queuedCount > 0
          ? "Stop turn and clear \(queuedCount) queued"
          : "Stop current turn"
        Button { island.cancel(row.id) } label: {
          Image(systemName: "stop.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(isHovered ? IslandPalette.red : IslandPalette.inkMuted)
            .frame(width: 26, height: 26)
            .background(isHovered ? IslandPalette.red.opacity(0.14) : .clear, in: Circle())
            .contentShape(Circle())
        }
        .accessibilityLabel("\(stopLabel) for \(row.thread.title)")
        .help(stopLabel)
      }
      if island.canMessage(row) {
        Button { island.compose(row.id) } label: {
          Image(systemName: "bubble.left")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(isHovered ? IslandPalette.ink : IslandPalette.inkSecondary)
            .frame(width: 28, height: 28)
            .background(isHovered ? IslandPalette.tileHover : .clear, in: Circle())
            .contentShape(Circle())
        }
        .accessibilityLabel("Message \(row.thread.title)")
        .help(row.phase.isBusy ? "Queue a follow-up" : "Send a message")
      }
    }
    .buttonStyle(IslandPressStyle())
    .padding(.horizontal, 9).frame(height: IslandLayout.rowHeight - 6)
    .background(
      isHovered ? IslandPalette.card : .clear,
      in: RoundedRectangle(cornerRadius: 11, style: .continuous)
    )
    .contentShape(Rectangle())
    .onHover(perform: onHoverChange)
    .animation(transitionAnimation, value: isHovered)
    .padding(.horizontal, 10)
    .frame(height: IslandLayout.rowHeight)
  }
}

// MARK: - Supporting Views & Shapes

@MainActor
private func islandRowTitle(_ thread: ThreadInfo, project: Project?, device: String?, size: CGFloat) -> some View {
  HStack(spacing: 5) {
    Text(thread.title)
      .font(Theme.ui(size, .semibold))
      .foregroundStyle(IslandPalette.ink)
      .lineLimit(1)
    if let project {
      Text("· \(project.name)")
        .font(Theme.ui(10.5))
        .foregroundStyle(IslandPalette.inkMuted)
        .lineLimit(1)
    }
    if let device { DeviceMarkLabel(name: device, color: IslandPalette.inkSecondary) }
  }
}

private struct IslandAgentLogo: View {
  let agent: String
  let size: CGFloat

  var body: some View {
    let tint: Color? = switch agent {
    case "claude", "agy": nil
    default: IslandPalette.ink
    }
    AgentLogo(agent: agent, size: size, color: tint)
  }
}

/// 3-bar equalizer backed by CALayers so the render server animates off the main thread
/// (SwiftUI `repeatForever` / `TimelineView` pin the main thread while the island is on screen).
private struct IslandEqualizer: NSViewRepresentable {
  let tint: Color
  let animate: Bool

  func makeNSView(context: Context) -> BarsView { BarsView() }

  func updateNSView(_ view: BarsView, context: Context) {
    view.show(color: NSColor(tint), animate: animate)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: BarsView, context: Context) -> CGSize? {
    BarsView.size
  }

  final class BarsView: NSView {
    static let size = CGSize(width: 14, height: 14)
    private static let barWidth: CGFloat = 2.2
    private static let barHeight: CGFloat = 12
    private static let spacing: CGFloat = 2
    private static let rest: [CGFloat] = [0.45, 0.92, 0.62]
    private static let durations: [Double] = [0.62, 0.5, 0.71]
    private static let delays: [Double] = [0, 0.17, 0.34]

    private let bars = (0..<3).map { _ in CALayer() }
    private var animating: Bool?

    init() {
      super.init(frame: NSRect(origin: .zero, size: Self.size))
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      let total = 3 * Self.barWidth + 2 * Self.spacing
      for (i, bar) in bars.enumerated() {
        bar.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "transform": NSNull()]
        bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.barHeight)
        bar.cornerRadius = Self.barWidth / 2
        bar.position = CGPoint(
          x: (Self.size.width - total) / 2 + CGFloat(i) * (Self.barWidth + Self.spacing) + Self.barWidth / 2,
          y: Self.size.height / 2)
        layer?.addSublayer(bar)
      }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { Self.size }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(color: NSColor, animate: Bool) {
      for bar in bars { bar.backgroundColor = color.cgColor }
      guard animating != animate else { return }
      animating = animate
      restart()
    }

    /// A layer drops its animations when it leaves the window, so each arrival starts them.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      restart()
    }

    private func restart() {
      for (i, bar) in bars.enumerated() {
        bar.removeAnimation(forKey: "bounce")
        bar.transform = CATransform3DMakeScale(1, Self.scale(Self.rest[i]), 1)
        guard window != nil, animating == true else { continue }
        let bounce = CABasicAnimation(keyPath: "transform.scale.y")
        bounce.fromValue = Self.scale(0)
        bounce.toValue = Self.scale(1)
        bounce.duration = Self.durations[i]
        bounce.autoreverses = true
        bounce.repeatCount = .infinity
        bounce.beginTime = bar.convertTime(CACurrentMediaTime(), from: nil) + Self.delays[i]
        bounce.fillMode = .backwards
        bounce.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        bar.add(bounce, forKey: "bounce")
      }
    }

    /// Maps [0, 1] wave height to a 4.5–12pt fraction of the 12pt capsule.
    private static func scale(_ wave: CGFloat) -> CGFloat { (4.5 + wave * 7.5) / 12 }
  }
}

private func islandSmoothstep(_ t: CGFloat) -> CGFloat {
  let x = min(1, max(0, t))
  return x * x * (3 - 2 * x)
}

/// Shared by the notched fill and rim so both stay in register as the island opens.
private func islandNotchCorners(_ rect: CGRect, headerHeight: CGFloat) -> (shoulder: CGFloat, radius: CGFloat) {
  let progress = islandSmoothstep((rect.height - headerHeight) / 36)
  let s = min(8 + 5 * progress, rect.height / 2, rect.width / 4)
  let r = min(11 + 11 * progress, max(0, rect.height - s), max(0, (rect.width - 2 * s) / 2))
  return (s, r)
}

extension Path {
  fileprivate mutating func addNotchSides(
    x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat, shoulder s: CGFloat, radius r: CGFloat
  ) {
    addLine(to: CGPoint(x: x1 - s, y: y1 - r))
    addCurve(
      to: CGPoint(x: x1 - s - r, y: y1),
      control1: CGPoint(x: x1 - s, y: y1 - r * 0.45),
      control2: CGPoint(x: x1 - s - r * 0.45, y: y1)
    )
    addLine(to: CGPoint(x: x0 + s + r, y: y1))
    addCurve(
      to: CGPoint(x: x0 + s, y: y1 - r),
      control1: CGPoint(x: x0 + s + r * 0.45, y: y1),
      control2: CGPoint(x: x0 + s, y: y1 - r * 0.45)
    )
    addLine(to: CGPoint(x: x0 + s, y: y0 + s))
  }
}

/// Interpolates wing content between centered (compact) and edge-aligned (expanded).
private struct IslandWingLayout: Layout {
  let edgeAlignment: HorizontalAlignment
  let fraction: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    proposal.replacingUnspecifiedDimensions(by: .zero)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard let child = subviews.first else { return }
    let size = child.sizeThatFits(ProposedViewSize(width: bounds.width, height: bounds.height))
    let centeredX = bounds.midX - size.width / 2
    let edgeX = edgeAlignment == .leading ? bounds.minX : bounds.maxX - size.width
    let x = centeredX + (edgeX - centeredX) * fraction
    child.place(
      at: CGPoint(x: x, y: bounds.midY),
      anchor: .leading,
      proposal: ProposedViewSize(width: size.width, height: size.height)
    )
  }
}

/// Scales intrinsic width during wing reveal so wide fonts or multi-digit counts don't clip.
private struct IslandLabelReveal: Layout {
  let fraction: CGFloat
  let anchor: UnitPoint

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let size = subviews.first?.sizeThatFits(.unspecified) ?? .zero
    return CGSize(width: size.width * fraction, height: size.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let origin = CGPoint(x: bounds.minX + bounds.width * anchor.x, y: bounds.midY)
    subviews.first?.place(at: origin, anchor: anchor, proposal: .unspecified)
  }
}

private struct IslandOutline: Shape {
  var notched: Bool
  var headerHeight: CGFloat

  func path(in rect: CGRect) -> Path {
    guard notched else {
      let progress = islandSmoothstep((rect.height - headerHeight) / 36)
      let compactRadius = min(rect.height / 2, 16)
      let radius = min(rect.height / 2, rect.width / 2, compactRadius + (22 - compactRadius) * progress)
      return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
    }
    let (s, r) = islandNotchCorners(rect, headerHeight: headerHeight)
    let x0 = rect.minX, x1 = rect.maxX, y0 = rect.minY, y1 = rect.maxY

    var path = Path()
    path.move(to: CGPoint(x: x0, y: y0))
    path.addLine(to: CGPoint(x: x1, y: y0))
    path.addCurve(
      to: CGPoint(x: x1 - s, y: y0 + s),
      control1: CGPoint(x: x1 - s * 0.55, y: y0),
      control2: CGPoint(x: x1 - s, y: y0 + s * 0.45)
    )
    path.addNotchSides(x0: x0, x1: x1, y0: y0, y1: y1, shoulder: s, radius: r)
    path.addCurve(
      to: CGPoint(x: x0, y: y0),
      control1: CGPoint(x: x0 + s, y: y0 + s * 0.45),
      control2: CGPoint(x: x0 + s * 0.55, y: y0)
    )
    path.closeSubpath()
    return path
  }
}

/// Open bottom-and-sides rim so the top bezel junction stays seamless black.
private struct IslandNotchRim: Shape {
  var headerHeight: CGFloat

  func path(in rect: CGRect) -> Path {
    let (s, r) = islandNotchCorners(rect, headerHeight: headerHeight)
    let inset: CGFloat = 0.4
    let x0 = rect.minX + inset, x1 = rect.maxX - inset, y0 = rect.minY, y1 = rect.maxY - inset

    var path = Path()
    path.move(to: CGPoint(x: x1 - s, y: y0 + s))
    path.addNotchSides(x0: x0, x1: x1, y0: y0, y1: y1, shoulder: s, radius: r)
    return path
  }
}

private struct IslandPressStyle: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .opacity(!enabled ? 0.38 : configuration.isPressed ? 0.72 : 1)
      .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
  }
}

private extension IslandActivity.Phase {
  var isBusy: Bool { self == .working || self == .starting }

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
    case .needsInput: return IslandPalette.amber
    case .working: return IslandPalette.working
    case .finished: return IslandPalette.green
    case .starting, .ready: return IslandPalette.inkSecondary
    case .failed: return IslandPalette.red
    }
  }
}
