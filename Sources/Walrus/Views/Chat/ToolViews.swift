import AppKit
import SwiftUI
import WalrusCore

func toolIcon(_ kind: String?) -> String {
  switch kind {
  case "read": "doc.text"
  case "edit": "pencil"
  case "execute": "terminal"
  case "search": "magnifyingglass"
  case "fetch": "globe"
  case "delete": "trash"
  case "move": "arrow.right.circle"
  case "think": "brain"
  default: "wrench.and.screwdriver"
  }
}

func toolTint(_ kind: String?) -> Color {
  switch kind {
  case "read": Theme.blue
  case "edit": Theme.amber
  case "execute": Theme.green
  case "search": Theme.purple
  case "fetch": Theme.cyan
  case "delete": Theme.red
  default: Theme.textMuted
  }
}

struct ToolStatusIcon: View {
  let status: String
  var body: some View {
    switch status {
    case "in_progress":
      ProgressView().controlSize(.mini).scaleEffect(0.75).frame(width: 14, height: 14)
    case "completed": mark("checkmark", .system(size: 9.5, weight: .bold), Theme.green)
    case "failed": mark("xmark", .system(size: 9.5, weight: .bold), Theme.red)
    default: mark("circle.dotted", .system(size: 10.5), Theme.textMuted)
    }
  }

  private func mark(_ symbol: String, _ font: Font, _ color: Color) -> some View {
    Image(systemName: symbol).font(font).foregroundStyle(color).frame(width: 14, height: 14)
  }
}

struct ToolBody: View {
  let tool: ToolInfo
  var cwd: String? = nil
  var showRaw = true
  var onOpenFile: ((String) -> Void)? = nil
  @State var disclosure = RowDisclosure()

  /// Beside a diff, Claude's raw Edit/Write input is just the whole file again as escaped JSON.
  private var inputCollapsed: Bool { !disclosure.inputShown && tool.hasDiff }

  var body: some View {
    let plan = showRaw ? disclosure.plan(of: tool) : nil
    VStack(alignment: .leading, spacing: 8) {
      if let plan { PlanText(request: plan, id: tool.id, disclosure: disclosure) }
      ForEach(Array(tool.displayedContent.enumerated()), id: \.offset) { index, c in
        switch c {
        case .text(let t):
          if !t.isEmpty, plan?.repeats(t) != true { OutputText(text: t, disclosure: disclosure, index: index) }
        case .diff(let path, let old, let new):
          DiffView(
            cacheKey: "\(tool.id)/\(index)", path: path, oldText: old, newText: new, cwd: cwd,
            onOpenFile: onOpenFile.map { open in { open(normalizePath($0, cwd: cwd)) } }
          )
        case .terminal(let id):
          Label("Terminal \(id)", systemImage: "terminal")
            .font(Theme.mono(11))
            .foregroundStyle(Theme.textMuted)
        }
      }
      if showRaw, plan == nil, let raw = tool.rawInput, !raw.isEmpty {
        if inputCollapsed {
          Button {
            disclosure.inputShown = true
          } label: {
            HStack(spacing: 4) {
              Image(systemName: "chevron.right").font(.system(size: 7.5, weight: .semibold))
              Text("Show input")
            }
            .font(Theme.ui(11, .semibold))
            .foregroundStyle(Theme.textMuted)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        } else {
          let request = CommandRequest(tool)
          SectionLabel(request == nil ? "Input" : "Command")
          OutputText(
            text: request?.command ?? CommandRequest.visible(raw), maxHeight: 120, disclosure: disclosure, index: nil)
          if let request { CommandFields(fields: request.fields) }
        }
      }
    }
  }
}

extension ToolInfo {
  fileprivate var hasDiff: Bool {
    content.contains { if case .diff = $0 { return true } else { return false } }
  }
}

private func normalizePath(_ path: String, cwd: String?) -> String {
  guard let cwd, path.hasPrefix("/") else { return path }
  let base = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path
  let prefix = base.hasSuffix("/") ? base : base + "/"
  let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
  if resolved.hasPrefix(prefix) { return String(resolved.dropFirst(prefix.count)) }
  return path
}

/// Tool output in a small scrolling box. The text is laid out in full, so very long output shows
/// its head and tail with "Show all" (`OutputPreview`). Copy always copies the whole text.
struct OutputText: View {
  let text: String
  var maxHeight: CGFloat = 220
  @State private var copied = false
  let disclosure: RowDisclosure
  let index: Int?

  var body: some View {
    let preview = disclosure.fullOutputs.contains(index) ? nil : OutputPreview(text)
    let shown = preview?.text ?? text
    VStack(alignment: .leading, spacing: 4) {
      box(shown)
      if let preview, preview.truncated {
        Button("Show all (\(preview.totalLines) lines)") { disclosure.fullOutputs.insert(index) }
          .buttonStyle(.plain)
          .font(Theme.ui(11, .medium))
          .foregroundStyle(Theme.blue)
      }
    }
  }

  private func box(_ shown: String) -> some View {
    let maxLines = max(1, Int(ceil((maxHeight - 22) / 16)))
    let lineCount = shown.utf8.split(separator: 10, maxSplits: maxLines - 1, omittingEmptySubsequences: false).count
    let estimatedHeight = min(maxHeight, CGFloat(lineCount) * 16 + 22)
    return ZStack(alignment: .topTrailing) {
      GeometryReader { geo in
        ScrollView([.vertical, .horizontal]) {
          Text(shown)
            .font(Theme.mono(11.5))
            .foregroundStyle(Theme.textDim)
            .textSelection(.enabled)
            .fixedSize()
            .padding(10)
            .frame(minWidth: geo.size.width, minHeight: estimatedHeight, alignment: .topLeading)
        }
      }
      .frame(height: estimatedHeight)

      CopyTextButton(text: text, copied: $copied) { icon in
        icon.font(.system(size: 10))
          .padding(5)
          .outlined(Theme.panel.opacity(0.9))
      }
      .padding(6)
      .help("Copy output")
    }
    .outlined(Theme.sidebar, radius: Theme.radius)
  }
}

struct ToolRow: View {
  @Environment(AppModel.self) private var model
  let tool: ToolInfo
  var cwd: String? = nil
  var onOpenFile: ((String) -> Void)? = nil
  @State var disclosure = RowDisclosure()

  private var hasDetail: Bool {
    !(tool.rawInput ?? "").isEmpty || !tool.displayedContent.isEmpty
  }

  /// A remounted historical edit starts at its expanded height on the first layout.
  private var expanded: Bool { disclosure.expanded ?? (tool.hasDiff || tool.status == "failed") }

  private func toggleExpanded() {
    withAnimation(.easeOut(duration: 0.14)) { disclosure.expanded = !expanded }
  }

  var body: some View {
    if let info = tool.subagent {
      SubagentCard(toolID: tool.id, info: info)  // Agent/Task launches: see Views/Subagents
    } else if let childID = WalrusSubagentLink.extractThreadID(from: tool),
      let child = model.threadInfo(for: childID)
    {
      CrossSubagentCard(thread: child)
    } else {
      row
    }
  }

  private var row: some View {
    VStack(alignment: .leading, spacing: 6) {
      ToolRowHeader(
        tool: tool, cwd: cwd, onOpenFile: onOpenFile, expanded: expanded, hasDetail: hasDetail,
        toggle: toggleExpanded)

      if expanded && hasDetail {
        ToolBody(tool: tool, cwd: cwd, onOpenFile: onOpenFile, disclosure: disclosure)
          .padding(.leading, 18)
          .padding(.bottom, 4)
      }
    }
    .onChange(of: tool.hasDiff) { _, nowHasDiff in
      if nowHasDiff { disclosure.expanded = true }
    }
    .onChange(of: tool.status) { _, newStatus in
      if newStatus == "failed" { disclosure.expanded = true }
    }
  }
}

/// Its own view so hovering doesn't rebuild an expanded row's output or diff text.
private struct ToolRowHeader: View {
  let tool: ToolInfo
  let cwd: String?
  let onOpenFile: ((String) -> Void)?
  let expanded: Bool
  let hasDetail: Bool
  let toggle: () -> Void
  @State private var hover = false
  @State private var chipHover = false

  var body: some View {
    HStack(spacing: 6) {
      Button {
        if hasDetail { toggle() }
      } label: {
        HStack(spacing: 8) {
          Image(systemName: toolIcon(tool.kind))
            .font(.system(size: 10.5))
            .foregroundStyle(tool.status == "failed" ? Theme.red : toolTint(tool.kind))
            .frame(width: 15)
          Text(tool.title)
            .font(Theme.ui(12, .medium))
            .lineLimit(1).truncationMode(.middle)
            .foregroundStyle(tool.status == "failed" ? Theme.red : Theme.textDim)
          Spacer(minLength: 4)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if let loc = tool.locations.first, onOpenFile != nil || !tool.title.contains(lastComponent(loc)) {
        if let onOpenFile {
          Button {
            FileActions.open(FileReference.resolve(loc, cwd: cwd ?? "/")?.absolutePath ?? loc) { _ in
              onOpenFile(normalizePath(loc, cwd: cwd))
            }
          } label: {
            // Beside a title that names the file, a second copy of the name only squeezes it.
            Group {
              if tool.title.contains(lastComponent(loc)) {
                Image(systemName: "arrow.up.forward.square")
              } else {
                Text(lastComponent(loc))
              }
            }
              .font(Theme.mono(11))
              .foregroundStyle(chipHover ? Theme.text : Theme.textMuted)
              .padding(.horizontal, 5).padding(.vertical, 1)
              .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
              .fileHoverStyle($chipHover)
          }
          .buttonStyle(.plain)
          .fileContextMenu(path: loc, cwd: cwd)
          .help("Open \(loc) in the viewer (⌘-click: default app)")
          .accessibilityLabel("Open \(lastComponent(loc))")
        } else {
          Text(lastComponent(loc))
            .font(Theme.mono(11))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
        }
      }

      ToolStatusIcon(status: tool.status)

      if hasDetail {
        Button(action: toggle) {
          Image(systemName: "chevron.right")
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(Theme.textFaint)
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .frame(width: 14, height: 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 9).padding(.vertical, 5)
    .background(
      expanded ? Theme.panel : (hover ? Theme.raised.opacity(0.65) : Theme.sidebar.opacity(0.45)),
      in: RoundedRectangle(cornerRadius: Theme.radius)
    )
    .overlay(
      RoundedRectangle(cornerRadius: Theme.radius)
        .stroke(expanded ? Theme.border : (hover ? Theme.border.opacity(0.6) : .clear), lineWidth: 1)
    )
    .onHover { hover = $0 }
  }

  private func lastComponent(_ p: String) -> String {
    (p as NSString).lastPathComponent
  }
}

struct PlanCard: View {
  let entries: [PlanEntry]

  var body: some View {
    let doneCount = entries.count { $0.status == "completed" }
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: "list.bullet.clipboard")
          .font(.system(size: 11))
          .foregroundStyle(Theme.accent)
        Text("PLAN")
          .font(Theme.mono(10, .semibold))
          .foregroundStyle(Theme.textMuted)
        Spacer()
        Text("\(doneCount)/\(entries.count)")
          .font(Theme.mono(10.5))
          .foregroundStyle(doneCount == entries.count && !entries.isEmpty ? Theme.green : Theme.textMuted)
      }

      if !entries.isEmpty {
        GeometryReader { geo in
          ZStack(alignment: .leading) {
            Capsule().fill(Theme.raised)
            Capsule().fill(doneCount == entries.count ? Theme.green : Theme.accent)
              .frame(width: geo.size.width * CGFloat(doneCount) / CGFloat(entries.count))
          }
        }
        .frame(height: 3)
      }

      VStack(alignment: .leading, spacing: 6) {
        ForEach(Array(entries.enumerated()), id: \.offset) { _, e in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            icon(e.status)
            Text(e.content)
              .strikethrough(e.status == "completed", color: Theme.textMuted)
              .foregroundStyle(
                e.status == "completed" ? Theme.textMuted
                  : (e.status == "in_progress" ? Theme.text : Theme.textDim)
              )
              .font(Theme.ui(12.5, e.status == "in_progress" ? .medium : .regular))
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .outlined(Theme.panel, radius: Theme.radiusLarge)
    // Not `.textSelection`: many small selectable Texts are costly to mount (see DiffView.block).
    .contextMenu {
      Button("Copy Plan") { NSPasteboard.copyText(planText) }
    }
  }

  private var planText: String {
    entries.map { "- [\($0.status == "completed" ? "x" : " ")] \($0.content)" }.joined(separator: "\n")
  }

  private func icon(_ status: String) -> some View {
    let (symbol, color) = switch status {
    case "completed": ("checkmark.circle.fill", Theme.green)
    case "in_progress": ("circle.lefthalf.filled", Theme.accent)
    default: ("circle", Theme.textFaint)
    }
    return Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(color)
  }
}

/// The fields sent beside a command, one per line.
private struct CommandFields: View {
  let fields: [CommandRequest.Field]

  var body: some View {
    if !fields.isEmpty {
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
        ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
          GridRow {
            Text(field.name).font(Theme.mono(11)).foregroundStyle(Theme.textMuted)
            Text(field.value).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
      .textSelection(.enabled)
    }
  }
}

/// In full: long lines wrap, and text too long for the card says how much there is.
private struct ApprovalText: View {
  let text: String
  private static let maxLines = 24

  var body: some View {
    let lines = 1 + text.count(where: \.isNewline)
    let long = lines > Self.maxLines || text.count > 2_000
    VStack(alignment: .leading, spacing: 6) {
      Group {
        if long { ScrollView { content }.scrollIndicators(.visible).frame(height: 360) } else { content }
      }
      .outlined(Theme.sidebar, radius: Theme.radius)
      if long {
        Text(lines > 1 ? "\(lines) lines. Scroll to read them all before you allow it." : "Long text. Scroll to read it all before you allow it.")
          .font(Theme.ui(11, .medium)).foregroundStyle(Theme.amber)
      }
    }
  }

  private var content: some View {
    Text(text)
      .font(Theme.mono(12)).foregroundStyle(Theme.text)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(10)
  }
}

/// A plan as Markdown, with its source a click away.
private struct PlanText: View {
  let request: PlanRequest
  let id: String
  var approving = false
  let disclosure: RowDisclosure
  private static let maxLines = 24

  private var source: Bool { disclosure.showsSource(request) }

  var body: some View {
    // Blank lines count: the source shows them.
    let long = request.plan.count > 1_600 || 1 + request.plan.count(where: \.isNewline) > Self.maxLines
    VStack(alignment: .leading, spacing: 6) {
      Group {
        // A fixed height: the row must not grow once the Markdown is laid out.
        if long { ScrollView { content }.scrollIndicators(.visible).frame(height: 400) } else { content }
      }
      .outlined(Theme.sidebar, radius: Theme.radius)
      HStack(spacing: 8) {
        if approving, long {
          Text("Scroll to read it all before you allow it.")
            .font(Theme.ui(11, .medium)).foregroundStyle(Theme.amber)
        }
        Spacer(minLength: 0)
        Button(source ? "Show formatted" : "Show source") { disclosure.showSource(!source, of: request) }
          .buttonStyle(.plain)
          .font(Theme.ui(11, .medium))
          .foregroundStyle(Theme.blue)
      }
    }
    CommandFields(fields: request.fields)
  }

  @ViewBuilder private var content: some View {
    if source {
      Text(request.plan)
        .font(Theme.mono(12)).foregroundStyle(Theme.text)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
    } else {
      MarkdownView(text: request.plan, messageID: "plan/\(id)", selectableProse: true)
        .padding(12)
        .environment(\.isLazyTranscriptHistory, true)  // parsed before it shows, not a frame later
    }
  }
}

struct PermissionCard: View {
  let prompt: PermissionPrompt
  /// Where it would run, when that isn't this Mac.
  var device: String?
  /// Nil when it wouldn't answer this request.
  var approveAll: (() -> Void)?
  let respond: (String) -> Void
  @State private var disclosures = TranscriptDisclosures()

  private var firstAllow: PermissionOption? { prompt.options.first { $0.kind.hasPrefix("allow") } }
  private var firstReject: PermissionOption? { prompt.options.first { $0.kind.hasPrefix("reject") } }
  /// ⌥⌘⏎ in the message box picks this one. Hidden when it is already what ⏎ picks.
  private var alwaysAllow: PermissionOption? {
    let o = prompt.options.first { $0.kind == "allow_always" }
    return o?.id == firstAllow?.id ? nil : o
  }

  /// Agents often use the cut command as the title; the whole command is right below.
  private func title(for request: CommandRequest?) -> String {
    guard request != nil else { return prompt.tool?.title ?? "Permission requested" }
    return device.map { "Run this command on \($0)?" } ?? "Run this command?"
  }

  private func content(besides request: CommandRequest) -> ToolInfo? {
    let shown = Set(request.fields.map(\.value) + [request.command])
    return content { shown.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
  }

  private func content(leavingOut shown: (String) -> Bool) -> ToolInfo? {
    guard var tool = prompt.tool else { return nil }
    tool.content.removeAll {
      if case .text(let t) = $0 { return shown(t) }
      return false
    }
    return tool.content.isEmpty ? nil : tool
  }

  var body: some View {
    let request = prompt.tool.flatMap(CommandRequest.init)
    let disclosure = disclosures[prompt.id]
    HStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 8) {
          Image(systemName: toolIcon(prompt.tool?.kind))
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.amber)
          Text(title(for: request))
            .font(Theme.ui(12.5, .semibold))
            .foregroundStyle(Theme.text)
            .lineLimit(2)
          Spacer()
          // A command's title says it already.
          if let device, request == nil {
            ChromeChip(text: ThreadTitleCluster.middleTruncate(device, 22), symbol: DeviceBadge.symbol)
              .fixedSize()
              .help("This would happen on \(device), not on this Mac")
              .accessibilityLabel("On \(device)")
          }
          Text("Needs approval")
            .font(Theme.ui(11, .semibold))
            .foregroundStyle(Theme.amber)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Theme.amber.opacity(0.14), in: Capsule())
        }
        if let request {
          ApprovalText(text: request.command)
          CommandFields(fields: request.fields)
          // Agents repeat the description as content; anything else they attach still shows.
          if let extra = content(besides: request) { ToolBody(tool: extra, showRaw: false) }
        } else if let plan = prompt.tool.flatMap(disclosure.plan) {
          PlanText(request: plan, id: prompt.id, approving: true, disclosure: disclosure)
          if let extra = content(leavingOut: plan.repeats) { ToolBody(tool: extra, showRaw: false) }
        } else if let t = prompt.tool {
          // A diff keeps its raw input behind "Show input".
          ToolBody(tool: t, showRaw: t.hasDiff)
          if !t.hasDiff, let raw = t.rawInput, !raw.isEmpty {
            SectionLabel("Input")
            ApprovalText(text: CommandRequest.visible(raw))
          }
        }
        HStack(spacing: 8) {
          ForEach(prompt.options) { o in
            let isAllow = o.kind.hasPrefix("allow")
            let isPrimary = o.id == firstAllow?.id
            Button { respond(o.id) } label: {
              Text(o.name)
                .font(Theme.ui(12, .medium))
                .foregroundStyle(isPrimary ? Theme.amber.contrastingInk : (isAllow ? Theme.text : Theme.textDim))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(
                  isPrimary ? Theme.amber : Theme.raised,
                  in: RoundedRectangle(cornerRadius: Theme.radius)
                )
                .overlay(
                  RoundedRectangle(cornerRadius: Theme.radius)
                    .stroke(isPrimary ? .clear : Theme.borderStrong, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
          }
          Spacer()
          if firstAllow != nil || firstReject != nil {
            HStack(spacing: 6) {
              if firstAllow != nil { keyHint("⏎", "Allow") }
              if alwaysAllow != nil { keyHint("⌥⌘⏎", "Always") }
              // Named as its button is, unless that is too long for a hint.
              if let reject = firstReject { keyHint("⎋", reject.name.count <= 16 ? reject.name : "Reject") }
            }
            .help("When the message box is focused and empty")
          }
        }
        // On its own line, away from the answers to this one request.
        if let approveAll {
          HStack(spacing: 8) {
            Button(action: approveAll) {
              Label("Approve all for this session", systemImage: "checkmark.circle")
                .font(Theme.ui(12, .medium))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
                .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.borderStrong, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Allow this, everything else waiting, and later requests in this chat")
            Text("Stops asking in this chat, except about plans")
              .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
          }
        }
      }
      .padding(14)
      // The next request starts afresh, not scrolled or opened up like this one. Inside the stack:
      // on the card itself it would also replace the marker that says where the card is.
      .id(prompt.id)
    }
    .outlined(Theme.panel, stroke: Theme.amber.opacity(0.5), radius: Theme.radiusLarge)
    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLarge))
  }

  private func keyHint(_ key: String, _ label: String) -> some View {
    HStack(spacing: 3) {
      KeyHint(key)
      Text(label).font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
    }
  }
}
