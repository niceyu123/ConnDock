import AppKit
import ConnDockKit
import SwiftUI

@main
struct ConnDockApp: App {
  @State private var preferences = AppPreferences.forCurrentProcess()
  @State private var workspace = WorkspaceState()

  var body: some Scene {
    Window(preferences.text("app.displayName"), id: "workspace") {
      WorkspaceRoot()
        .environment(preferences)
        .environment(workspace)
        .preferredColorScheme(preferences.appearance.colorScheme)
        .onChange(of: preferences.appearance, initial: true) { _, appearance in
          applyAppearance(appearance)
        }
    }
    .windowStyle(.hiddenTitleBar)
    .defaultSize(width: 1360, height: 820)
    .defaultPosition(.center)
    .windowResizability(.contentMinSize)
    .commands { WorkspaceCommands(preferences: preferences, workspace: workspace) }

    Settings {
      SettingsScreen()
        .environment(preferences)
        .environment(workspace)
        .environment(\.locale, preferences.language.locale)
        .preferredColorScheme(preferences.appearance.colorScheme)
    }
  }

  private func applyAppearance(_ appearance: AppAppearance) {
    NSApp?.appearance =
      switch appearance {
      case .system: nil
      case .light: NSAppearance(named: .aqua)
      case .dark: NSAppearance(named: .darkAqua)
      }
  }
}
