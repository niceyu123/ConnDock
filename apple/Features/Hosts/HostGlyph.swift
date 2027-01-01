#if os(macOS)
  import SwiftUI

  /// Decorative only. Environment warnings always come from the saved connection options.
  struct HostGlyph: View {
    @Environment(\.workspacePalette) private var palette
    let title: String
    let options: HostConnectionOptions?
    var tile = false

    private var appearance: (symbol: String, tint: Color) {
      if options?.bastionMode == true {
        return ("shield.lefthalf.filled", palette.accentForeground)
      }
      if options?.filesOnly == true { return ("folder", palette.accentForeground) }
      for word in title.lowercased().split(whereSeparator: { !$0.isLetter }) {
        switch word {
        case "gateway", "gw", "proxy", "jump": return ("network", palette.accentForeground)
        case "db", "mysql", "postgres", "数据库": return ("cylinder", palette.success)
        case "cache", "redis", "缓存": return ("square.3.layers.3d", palette.violet)
        case "web", "www": return ("globe", palette.accentForeground)
        case "api": return ("chevron.left.forwardslash.chevron.right", palette.violet)
        case "build", "ci": return ("shippingbox", palette.success)
        default: continue
        }
      }
      return ("server.rack", palette.terminalSecondary)
    }

    var body: some View {
      let style = appearance
      Image(systemName: style.symbol)
        .font(.system(size: tile ? 16 : 13, weight: .medium))
        .foregroundStyle(style.tint)
        .frame(width: tile ? 36 : 18, height: tile ? 36 : 18)
        .background(tile ? style.tint.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }
  }
#endif
