import SwiftUI

/// Antigravity-inspired monochrome-first palette: seamless matte outer shell
/// paired with crisp inset rounded surfaces in both light and dark modes.
/// Terminal surfaces are always opaque.
struct WorkspacePalette {
  let scheme: ColorScheme

  /// Seamless outer window shell (titlebar, sidebar, footer).
  var shell: Color {
    scheme == .dark ? Self.rgb(0x141416) : Self.rgb(0xF6F6F7)
  }
  /// Primary inset workspace card background.
  var canvas: Color {
    scheme == .dark ? Self.rgb(0x0C0C0E) : .white
  }
  var panel: Color {
    scheme == .dark ? Self.rgb(0x18181B) : Self.rgb(0xFAFAFB)
  }
  var tabBar: Color { shell }
  var activeTab: Color {
    scheme == .dark ? Self.rgb(0x232328) : .white
  }
  var activeTabBorder: Color {
    scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
  }
  var sidebar: Color { shell }
  var listBackground: Color {
    scheme == .dark ? Self.rgb(0x111114) : .white
  }
  var raised: Color {
    scheme == .dark ? Self.rgb(0x202024) : Self.rgb(0xF1F1F4)
  }
  var selection: Color {
    scheme == .dark ? Self.rgb(0x26262B) : Self.rgb(0xEAEAEF)
  }
  var hover: Color {
    scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.045)
  }
  var terminal: Color {
    scheme == .dark ? .black : .white
  }
  var terminalText: Color {
    scheme == .dark ? Self.rgb(0xE5E7EB) : Self.rgb(0x18181B)
  }
  var terminalSecondary: Color {
    scheme == .dark ? Self.rgb(0x9CA3AF) : Self.rgb(0x71717A)
  }
  /// Native control tint (safe with system white labels on borderedProminent buttons).
  var accent: Color {
    scheme == .dark ? Self.rgb(0x3B7CE6) : Self.rgb(0x2563EB)
  }
  /// Monochrome high-contrast CTA fill (ink-black in Light, crisp off-white in Dark).
  var primaryButton: Color {
    scheme == .dark ? Self.rgb(0xF4F4F5) : Self.rgb(0x18181B)
  }
  var onPrimaryButton: Color {
    scheme == .dark ? Self.rgb(0x111113) : .white
  }
  /// Quiet, glare-free foreground emphasis.
  var accentText: Color {
    scheme == .dark ? Self.rgb(0xE4E4E7) : Self.rgb(0x18181B)
  }
  var folder: Color {
    scheme == .dark ? Self.rgb(0xA1A1AA) : Self.rgb(0x71717A)
  }
  var onAccent: Color {
    .white
  }
  var border: Color {
    scheme == .dark ? Self.rgb(0x26262B) : Self.rgb(0xE5E5E9)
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
    case .production: Color(red: 0.96, green: 0.42, blue: 0.42)
    case .staging: Color(red: 0.96, green: 0.65, blue: 0.28)
    case .testing: Color(red: 0.30, green: 0.78, blue: 0.48)
    case .development: Color(red: 0.52, green: 0.72, blue: 0.98)
    }
  }
}
