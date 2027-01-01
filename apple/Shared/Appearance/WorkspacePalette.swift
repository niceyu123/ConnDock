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

  // Match the native terminal to the workspace, including its SwiftUI margins.
  static let lightEditorBackground: UInt32 = 0xFFFFFF
  static let lightEditorForeground: UInt32 = 0x242629
  static let darkEditorBackground: UInt32 = 0x1E1F22
  static let darkEditorForeground: UInt32 = 0xBCBEC4

  /// Seamless outer window shell (titlebar, sidebar, footer).
  var shell: Color {
    scheme == .dark ? Self.rgb(0x2B2D30) : Self.rgb(0xF2F2F3)
  }
  /// Primary inset workspace card background.
  var canvas: Color {
    Self.rgb(scheme == .dark ? Self.darkEditorBackground : Self.lightEditorBackground)
  }
  var panel: Color {
    scheme == .dark ? Self.rgb(0x27282B) : Self.rgb(0xF7F7F8)
  }
  var activeTab: Color {
    scheme == .dark ? Self.rgb(0x393B40) : .white
  }
  var activeTabBorder: Color {
    scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
  }
  var sidebar: Color { shell }
  var listBackground: Color {
    canvas
  }
  var raised: Color {
    scheme == .dark ? Self.rgb(0x34363A) : Self.rgb(0xE6E7E9)
  }
  var selection: Color {
    if accentStyle == .teal { return Self.rgb(scheme == .dark ? 0x354843 : 0xDCEFE9) }
    return Self.rgb(scheme == .dark ? 0x3C4149 : 0xDCE6F5)
  }
  var hover: Color {
    scheme == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.065)
  }
  var warning: Color {
    scheme == .dark ? Self.rgb(0xE5AE68) : Self.rgb(0x91510C)
  }
  var success: Color {
    scheme == .dark ? Self.rgb(0x81BD86) : Self.rgb(0x25703C)
  }
  var critical: Color {
    scheme == .dark ? Self.rgb(0xFF9692) : Self.rgb(0xBA3036)
  }
  var terminal: Color { canvas }
  var terminalText: Color {
    Self.rgb(scheme == .dark ? Self.darkEditorForeground : Self.lightEditorForeground)
  }
  var terminalSecondary: Color {
    Self.rgb(scheme == .dark ? 0xA8ABB2 : 0x60646C)
  }
  /// Native controls and filled buttons use a darker blue than small foreground symbols.
  var accent: Color {
    if accentStyle == .teal { return Self.rgb(scheme == .dark ? 0x08745F : 0x007864) }
    return Self.rgb(scheme == .dark ? 0x3968BD : 0x2E62BD)
  }
  var accentForeground: Color {
    if accentStyle == .teal { return Self.rgb(scheme == .dark ? 0x84D1BE : 0x006657) }
    return Self.rgb(scheme == .dark ? 0x9DBBEA : 0x2153A3)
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
    scheme == .dark ? Self.rgb(0xB4B7BD) : Self.rgb(0x6C7078)
  }
  var violet: Color {
    Self.rgb(scheme == .dark ? 0xC5A6E8 : 0x754998)
  }
  var productionStripe: Color {
    Self.rgb(scheme == .dark ? 0xE77A68 : 0xCA5340)
  }
  var onAccent: Color {
    .white
  }
  var border: Color {
    Self.rgb(scheme == .dark ? 0x414348 : 0xD9DADE)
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
