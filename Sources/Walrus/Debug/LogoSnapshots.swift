import SwiftUI

/// Logo sheet: every agent mark at 9–64pt, brand, tinted, and on a raised chip, in the active theme.
@MainActor
enum LogoSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    r.shot("logos", CGSize(width: 560, height: 520)) {
      VStack(alignment: .leading, spacing: 14) {
        ForEach(["claude", "codex", "agy", "grok", "cursor", "other"], id: \.self) { a in
          HStack(spacing: 18) {
            Text(a).font(Theme.mono(11)).foregroundStyle(Theme.textDim).frame(width: 50, alignment: .leading)
            ForEach([9, 12, 16, 24, 32, 64] as [CGFloat], id: \.self) { s in AgentLogo(agent: a, size: s) }
            Rectangle().fill(Theme.textMuted).frame(width: 1, height: 30)
            AgentLogo(agent: a, size: 24, color: Theme.textDim)
            AgentLogo(agent: a, size: 24)
              .padding(4).background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
          }
        }
      }.padding(20)
    }
  }
}
