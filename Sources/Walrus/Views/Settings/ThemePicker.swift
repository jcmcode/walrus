import SwiftUI
import WalrusCore

extension AppModel {
  /// Switch theme: store the id (which re-applies the theme live) and reset the accent to the
  /// theme's own, so every theme opens with its intended look. Users can re-tint afterwards.
  func selectTheme(_ id: String) {
    var cfg = config
    cfg.appearance = id
    cfg.accentHex = ThemePalette.resolve(id).accentHex
    config = cfg
  }

  /// Step through `ThemePalette.all` (wrapping); "system" steps from the theme it resolves to.
  func cycleTheme(by step: Int = 1) {
    let all = ThemePalette.all
    let current = ThemePalette.resolve(config.appearance).id
    let i = all.firstIndex { $0.id == current } ?? 0
    selectTheme(all[(i + step + all.count) % all.count].id)
  }
}

/// Appearance → Theme: a "Match System" banner over a grid of live preview cards, each a
/// miniature of the app drawn entirely from that theme's own palette. Card chrome (labels,
/// outlines, selection ring) uses system colors so the grid stays crisp inside the native
/// Settings form whichever theme is active.
struct ThemePicker: View {
  @Environment(AppModel.self) private var model

  private let columns = Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: 3)

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      SystemThemeCard(
        selected: model.config.appearance == ThemePalette.systemID,
        accent: model.config.appearance == ThemePalette.systemID ? Theme.accent : nil
      ) { model.selectTheme(ThemePalette.systemID) }

      LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
        ForEach(ThemePalette.all) { palette in
          let selected = model.config.appearance == palette.id
          ThemeCard(palette: palette, selected: selected, accent: selected ? Theme.accent : nil) {
            model.selectTheme(palette.id)
          }
        }
      }
    }
    .padding(.vertical, 4)
  }
}

// MARK: - Cards

/// Shared selection chrome: a ring in the system accent (matching the Form's own controls)
/// plus a check badge.
private struct SelectionChrome: ViewModifier {
  let selected: Bool
  let hovering: Bool
  let radius: CGFloat

  func body(content: Content) -> some View {
    content
      .overlay {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
          .strokeBorder(Color.primary.opacity(hovering ? 0.28 : 0.14), lineWidth: 1)
      }
      .overlay {
        if selected {
          RoundedRectangle(cornerRadius: radius + 3.5, style: .continuous)
            .strokeBorder(Color.accentColor, lineWidth: 2.5)
            .padding(-3.5)
        }
      }
      .overlay(alignment: .topTrailing) {
        if selected {
          Image(systemName: "checkmark.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, Color.accentColor)
            .font(.system(size: 15, weight: .semibold))
            .background(Circle().fill(.white).padding(2))
            .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
            .padding(5)
            .transition(.scale(scale: 0.6).combined(with: .opacity))
        }
      }
      .shadow(color: .black.opacity(hovering ? 0.16 : 0.07), radius: hovering ? 6 : 2, y: hovering ? 3 : 1)
  }
}

private struct ThemeCard: View {
  let palette: ThemePalette
  let selected: Bool
  /// The live accent when this card is the active theme, so the preview reflects a custom tint.
  let accent: Color?
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      VStack(alignment: .leading, spacing: 7) {
        ThemeMock(palette: palette, accent: accent ?? palette.defaultAccent)
          .aspectRatio(16 / 10, contentMode: .fit)
          .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
          .modifier(SelectionChrome(selected: selected, hovering: hovering, radius: 8))

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 5) {
            Text(palette.name)
              .font(.system(size: 12.5, weight: .semibold))
              .foregroundStyle(.primary)
            Spacer(minLength: 0)
            ThemeBadges(palette: palette)
          }
          Text(palette.tagline)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(2, reservesSpace: true)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 2)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
    .animation(.easeOut(duration: 0.15), value: selected)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(palette.name) theme")
    .accessibilityHint(palette.tagline)
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    .help(palette.tagline)
  }
}

/// Tiny glyphs for a theme's traits (light/dark, glass), in secondary tint.
private struct ThemeBadges: View {
  let palette: ThemePalette
  var body: some View {
    HStack(spacing: 4) {
      if palette.material == .glass {
        Image(systemName: "drop.halffull").help("Liquid Glass")
      }
      Image(systemName: palette.isLight ? "sun.max" : "moon")
        .help(palette.isLight ? "Light" : "Dark")
    }
    .font(.system(size: 10, weight: .medium))
    .foregroundStyle(.tertiary)
  }
}

/// "Match System": a wide card whose preview is split diagonally between the dark and light
/// themes it alternates between.
private struct SystemThemeCard: View {
  let selected: Bool
  let accent: Color?
  let action: () -> Void
  @State private var hovering = false

  private var resolved: ThemePalette { ThemePalette.resolve(ThemePalette.systemID) }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 14) {
        ZStack {
          ThemeMock(palette: .walrus, accent: resolved == .walrus ? (accent ?? ThemePalette.walrus.defaultAccent) : ThemePalette.walrus.defaultAccent)
          ThemeMock(palette: .daylight, accent: resolved == .daylight ? (accent ?? ThemePalette.daylight.defaultAccent) : ThemePalette.daylight.defaultAccent)
            .mask(DiagonalHalf())
        }
        .frame(width: 136, height: 85)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .modifier(SelectionChrome(selected: selected, hovering: hovering, radius: 8))

        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 6) {
            Image(systemName: "circle.lefthalf.filled")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.secondary)
            Text("Match System")
              .font(.system(size: 13, weight: .semibold))
          }
          Text("Follows macOS: Walrus when it's dark, Daylight when it's light.")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Text("Now showing \(resolved.name)")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.tertiary)
            .padding(.top, 2)
        }
        Spacer(minLength: 0)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
    .animation(.easeOut(duration: 0.15), value: selected)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Match System theme")
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
  }
}

/// The lower-right triangle of a rect, used to split the Match System preview.
private struct DiagonalHalf: Shape {
  func path(in r: CGRect) -> Path {
    var p = Path()
    p.move(to: CGPoint(x: r.maxX * 0.62, y: r.minY))
    p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
    p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
    p.addLine(to: CGPoint(x: r.maxX * 0.38, y: r.maxY))
    p.closeSubpath()
    return p
  }
}

// MARK: - Mock

/// A miniature Walrus window painted from one palette: title bar with traffic lights, sidebar
/// with a selected thread, a chat with a user bubble, an agent reply with a code block, and a
/// composer. Everything scales with the card, and respects the theme's radius, glow and glass.
struct ThemeMock: View {
  let palette: ThemePalette
  let accent: Color

  var body: some View {
    GeometryReader { geo in
      let w = geo.size.width
      let h = geo.size.height
      let u = w / 160  // design unit: mock is drawn on a 160pt-wide grid
      let r = max(0.5, 2.2 * palette.radiusScale) * u
      let sideW = 44 * u
      let barH = 10 * u

      ZStack(alignment: .topLeading) {
        // Glass themes float over a "desktop" so their translucency reads.
        if palette.material == .glass { wallpaper }
        palette.bg

        VStack(spacing: 0) {
          // Title bar
          HStack(spacing: 2.4 * u) {
            ForEach([palette.red, palette.amber, palette.green], id: \.self) { c in
              Circle().fill(c.opacity(0.9)).frame(width: 3.2 * u, height: 3.2 * u)
            }
            Spacer()
            line(18, palette.textFaint, u)
            Spacer()
          }
          .padding(.horizontal, 4 * u)
          .frame(height: barH)
          .background(palette.sidebar)
          .overlay(alignment: .bottom) { palette.border.frame(height: max(0.5, 0.6 * u)) }

          HStack(spacing: 0) {
            sidebar(u: u, r: r).frame(width: sideW)
            palette.border.frame(width: max(0.5, 0.6 * u))
            chat(u: u, r: r)
          }
        }
      }
      .frame(width: w, height: h)
    }
  }

  private var wallpaper: some View {
    LinearGradient(
      colors: palette.isLight
        ? [Color(hex: 0x9EC5FF), Color(hex: 0xF3B7D9), Color(hex: 0xFFE3A8)]
        : [Color(hex: 0x1C2F6B), Color(hex: 0x5A2A7A), Color(hex: 0x0E5A6A)],
      startPoint: .topLeading, endPoint: .bottomTrailing)
  }

  private func line(_ width: CGFloat, _ color: Color, _ u: CGFloat, height: CGFloat = 2.2) -> some View {
    Capsule().fill(color).frame(width: width * u, height: height * u)
  }

  private func sidebar(u: CGFloat, r: CGFloat) -> some View {
    VStack(alignment: .leading, spacing: 2.4 * u) {
      line(16, palette.textFaint, u, height: 1.8).padding(.leading, 3 * u).padding(.bottom, 0.6 * u)
      row(u: u, r: r, dot: palette.green, width: 26, selected: false)
      row(u: u, r: r, dot: accent, width: 22, selected: true)
      row(u: u, r: r, dot: palette.amber, width: 28, selected: false)
      row(u: u, r: r, dot: palette.textFaint, width: 18, selected: false)
      Spacer(minLength: 0)
      // Usage gauge
      VStack(alignment: .leading, spacing: 1.4 * u) {
        line(12, palette.textFaint, u, height: 1.6)
        ZStack(alignment: .leading) {
          Capsule().fill(palette.raised)
          Capsule().fill(accent).frame(width: 20 * u)
            .themeMockGlow(palette, accent, u)
        }
        .frame(height: 1.8 * u)
      }
      .padding(.horizontal, 3 * u)
      .padding(.bottom, 3.5 * u)
    }
    .padding(.top, 3.5 * u)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(palette.sidebar)
  }

  private func row(u: CGFloat, r: CGFloat, dot: Color, width: CGFloat, selected: Bool) -> some View {
    HStack(spacing: 2.4 * u) {
      Circle().fill(dot).frame(width: 2.6 * u, height: 2.6 * u)
        .themeMockGlow(palette, dot, u)
      line(width, selected ? palette.text : palette.textMuted, u)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 2.4 * u)
    .frame(height: 6.4 * u)
    .background {
      if selected {
        RoundedRectangle(cornerRadius: r, style: .continuous).fill(palette.selected)
          .overlay(alignment: .leading) {
            Rectangle().fill(accent).frame(width: 0.9 * u).padding(.vertical, 1.2 * u)
              .themeMockGlow(palette, accent, u)
          }
      }
    }
    .padding(.horizontal, 2 * u)
  }

  private func chat(u: CGFloat, r: CGFloat) -> some View {
    VStack(alignment: .leading, spacing: 3.6 * u) {
      // User bubble
      HStack {
        Spacer(minLength: 0)
        VStack(alignment: .trailing, spacing: 1.6 * u) {
          line(40, palette.text, u)
          line(26, palette.textDim, u)
        }
        .padding(.horizontal, 3.4 * u).padding(.vertical, 2.8 * u)
        .background(RoundedRectangle(cornerRadius: r * 1.6, style: .continuous).fill(palette.panel))
        .overlay(RoundedRectangle(cornerRadius: r * 1.6, style: .continuous).stroke(palette.border, lineWidth: max(0.5, 0.5 * u)))
      }
      // Agent reply
      VStack(alignment: .leading, spacing: 1.8 * u) {
        HStack(spacing: 1.8 * u) {
          Circle().fill(accent).frame(width: 2.8 * u, height: 2.8 * u).themeMockGlow(palette, accent, u)
          line(14, palette.textDim, u, height: 1.8)
        }
        line(70, palette.text, u)
        line(56, palette.textDim, u)
        // Code block
        VStack(alignment: .leading, spacing: 1.5 * u) {
          HStack(spacing: 1.6 * u) {
            line(8, palette.purple, u, height: 1.8)
            line(14, palette.blue, u, height: 1.8)
            line(10, palette.textDim, u, height: 1.8)
          }
          HStack(spacing: 1.6 * u) {
            line(4, palette.textFaint, u, height: 1.8)
            line(18, palette.green, u, height: 1.8)
            line(8, palette.amber, u, height: 1.8)
          }
        }
        .padding(2.6 * u)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: r, style: .continuous).fill(palette.raised))
        .overlay(RoundedRectangle(cornerRadius: r, style: .continuous).stroke(palette.border, lineWidth: max(0.5, 0.5 * u)))
        .padding(.top, 0.6 * u)
        // Tool call rows: one done, one still running in the accent.
        HStack(spacing: 1.8 * u) {
          Circle().fill(palette.green).frame(width: 2.4 * u, height: 2.4 * u)
          line(10, palette.textMuted, u, height: 1.8)
          line(24, palette.textFaint, u, height: 1.8)
        }
        .padding(.top, 1.2 * u)
        HStack(spacing: 1.8 * u) {
          Circle().stroke(accent, lineWidth: 0.7 * u).frame(width: 2.4 * u, height: 2.4 * u)
            .themeMockGlow(palette, accent, u)
          line(14, palette.textMuted, u, height: 1.8)
          line(16, palette.textFaint, u, height: 1.8)
        }
      }
      Spacer(minLength: 0)
      // Composer
      HStack(spacing: 2 * u) {
        line(30, palette.textFaint, u, height: 1.8)
        Spacer(minLength: 0)
        Circle().fill(accent).frame(width: 4.6 * u, height: 4.6 * u)
          .themeMockGlow(palette, accent, u)
      }
      .padding(.leading, 3 * u).padding(.trailing, 1.6 * u)
      .frame(height: 8 * u)
      .background(RoundedRectangle(cornerRadius: r * 1.4, style: .continuous).fill(palette.panel))
      .overlay(RoundedRectangle(cornerRadius: r * 1.4, style: .continuous).stroke(palette.borderStrong, lineWidth: max(0.5, 0.5 * u)))
    }
    .padding(4 * u)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
}

extension View {
  /// Glow for mock accents in neon themes; mirrors `themeGlow` but for a given palette.
  fileprivate func themeMockGlow(_ palette: ThemePalette, _ color: Color, _ u: CGFloat) -> some View {
    shadow(color: palette.glow ? color.opacity(0.8) : .clear, radius: palette.glow ? 2 * u : 0)
  }
}
