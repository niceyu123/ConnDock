import SwiftUI

/// Cohesive blue-slate dark palette and clean native light palette.
/// Terminal surfaces are always opaque.
struct WorkspacePalette {
  let scheme: ColorScheme

  var canvas: Color {
    scheme == .dark ? Self.rgb(0x0D1117) : .white
  }
  var panel: Color {
    scheme == .dark ? Self.rgb(0x131A24) : Self.rgb(0xFAFBFD)
  }
  var tabBar: Color {
    scheme == .dark ? Self.rgb(0x0E141C) : Self.rgb(0xEEF2F7)
  }
  var activeTab: Color {
    scheme == .dark ? Self.rgb(0x192332) : .white
  }
  var sidebar: Color {
    scheme == .dark ? Self.rgb(0x10161F) : Self.rgb(0xF5F7FA)
  }
  var raised: Color {
    scheme == .dark ? Self.rgb(0x1A2332) : Self.rgb(0xEFF3F8)
  }
  var selection: Color {
    scheme == .dark ? Self.rgb(0x23334B) : Self.rgb(0xE1ECFC)
  }
  var hover: Color {
    scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)
  }
  var terminal: Color {
    scheme == .dark ? Color(red: 24 / 255.0, green: 24 / 255.0, blue: 37 / 255.0) : .white
  }
  var terminalText: Color {
    scheme == .dark ? Color(white: 0.92) : Color(white: 0.1)
  }
  var terminalSecondary: Color {
    scheme == .dark ? Color(white: 0.65) : Color(white: 0.4)
  }
  var accent: Color {
    scheme == .dark ? Self.rgb(0x4C9AFF) : Self.rgb(0x2563EB)
  }
  var onAccent: Color {
    .white
  }
  var border: Color {
    scheme == .dark ? Self.rgb(0x243042) : Self.rgb(0xDFE5EE)
  }

  private static func rgb(_ hex: UInt32) -> Color {
    Color(
      red: Double((hex >> 16) & 0xFF) / 255.0,
      green: Double((hex >> 8) & 0xFF) / 255.0,
      blue: Double(hex & 0xFF) / 255.0
    )
  }
}

extension HostEnvironmentBadge {
  var tintColor: Color {
    switch self {
    case .production: .red
    case .staging: .orange
    case .testing: .green
    case .development: .blue
    }
  }
}
