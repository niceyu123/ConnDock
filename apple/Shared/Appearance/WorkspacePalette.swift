import SwiftUI

/// Shared chrome for the macOS workspace. The terminal has its own opaque palette.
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
    scheme == .dark ? Self.rgb(0x26354B) : Self.rgb(0xE0EBFD)
  }
  var hover: Color {
    scheme == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.065)
  }
  var warning: Color {
    scheme == .dark ? Self.rgb(0xFFCA75) : Self.rgb(0x904400)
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
  /// Native controls and filled buttons use a darker blue than small foreground symbols.
  var accent: Color {
    scheme == .dark ? Self.rgb(0x3265C6) : Self.rgb(0x225AD0)
  }
  var accentForeground: Color {
    scheme == .dark ? Self.rgb(0x94BEFF) : Self.rgb(0x154DB6)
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

  fileprivate static func rgb(_ hex: UInt32) -> Color {
    Color(
      red: Double((hex >> 16) & 0xFF) / 255.0,
      green: Double((hex >> 8) & 0xFF) / 255.0,
      blue: Double(hex & 0xFF) / 255.0
    )
  }
}

extension HostEnvironmentBadge {
  func tintColor(in scheme: ColorScheme) -> Color {
    let dark = scheme == .dark
    switch self {
    case .production: return WorkspacePalette.rgb(dark ? 0xFCA5A5 : 0xB91C1C)
    case .staging: return WorkspacePalette.rgb(dark ? 0xFCD34D : 0x92400E)
    case .testing: return WorkspacePalette.rgb(dark ? 0x86EFAC : 0x166534)
    case .development: return WorkspacePalette.rgb(dark ? 0x93C5FD : 0x1D4ED8)
    }
  }
}
