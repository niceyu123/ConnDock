import SwiftUI

enum WorkspaceAccent: String, CaseIterable {
  case blue, teal
  var titleKey: String { "appearance.accent.\(rawValue)" }
}

private struct WorkspaceAccentKey: EnvironmentKey {
  static let defaultValue = WorkspaceAccent.blue
}

extension EnvironmentValues {
  var workspaceAccent: WorkspaceAccent {
    get { self[WorkspaceAccentKey.self] }
    set { self[WorkspaceAccentKey.self] = newValue }
  }
  var workspacePalette: WorkspacePalette {
    WorkspacePalette(scheme: colorScheme, accentStyle: workspaceAccent)
  }
}

/// Shared chrome for the macOS workspace. The terminal has its own opaque palette.
struct WorkspacePalette {
  let scheme: ColorScheme
  var accentStyle: WorkspaceAccent = .blue

  /// Seamless outer window shell (titlebar, sidebar, footer).
  var shell: Color {
    scheme == .dark ? Self.rgb(0x191E28) : Self.rgb(0xEEF1F6)
  }
  /// Primary inset workspace card background.
  var canvas: Color {
    scheme == .dark ? Self.rgb(0x141923) : .white
  }
  var panel: Color {
    scheme == .dark ? Self.rgb(0x181E28) : Self.rgb(0xF6F8FB)
  }
  var activeTab: Color {
    scheme == .dark ? Self.rgb(0x2A3444) : .white
  }
  var activeTabBorder: Color {
    scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
  }
  var sidebar: Color { shell }
  var listBackground: Color {
    canvas
  }
  var raised: Color {
    scheme == .dark ? Self.rgb(0x242D39) : Self.rgb(0xE2E7EE)
  }
  var selection: Color {
    if accentStyle == .teal { return Self.rgb(scheme == .dark ? 0x1C403B : 0xD6F3EA) }
    return Self.rgb(scheme == .dark ? 0x26354B : 0xE0EBFD)
  }
  var hover: Color {
    scheme == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.065)
  }
  var warning: Color {
    scheme == .dark ? Self.rgb(0xFFCA75) : Self.rgb(0x904400)
  }
  var success: Color {
    scheme == .dark ? Self.rgb(0x7BDBA2) : Self.rgb(0x187345)
  }
  var critical: Color {
    scheme == .dark ? Self.rgb(0xFF938B) : Self.rgb(0xB4232C)
  }
  var terminal: Color {
    Self.rgb(scheme == .dark ? 0x10151F : 0xFDFDFF)
  }
  var terminalText: Color {
    Self.rgb(scheme == .dark ? 0xE8EDF6 : 0x1A2332)
  }
  var terminalSecondary: Color {
    Self.rgb(scheme == .dark ? 0xA2B0C4 : 0x586679)
  }
  /// Native controls and filled buttons use a darker blue than small foreground symbols.
  var accent: Color {
    if accentStyle == .teal { return Self.rgb(scheme == .dark ? 0x08745F : 0x007864) }
    return Self.rgb(scheme == .dark ? 0x3265C6 : 0x225AD0)
  }
  var accentForeground: Color {
    if accentStyle == .teal { return Self.rgb(scheme == .dark ? 0x6DE2C6 : 0x006D5E) }
    return Self.rgb(scheme == .dark ? 0x94BEFF : 0x154DB6)
  }
  var primaryButton: Color {
    accent
  }
  var onPrimaryButton: Color {
    onAccent
  }
  /// Quiet, glare-free foreground emphasis.
  var accentText: Color {
    scheme == .dark ? Self.rgb(0xE4E4E7) : Self.rgb(0x18181B)
  }
  var folder: Color {
    accentForeground
  }
  var violet: Color {
    Self.rgb(scheme == .dark ? 0xBDADFF : 0x6A4BB7)
  }
  var productionStripe: Color {
    Self.rgb(scheme == .dark ? 0xE77A68 : 0xCA5340)
  }
  var onAccent: Color {
    .white
  }
  var border: Color {
    Self.rgb(scheme == .dark ? 0x2B3442 : 0xDFE5EE)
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
