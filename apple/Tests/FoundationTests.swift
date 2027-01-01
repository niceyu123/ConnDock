import SSHCoreBridge
import SwiftUI
import XCTest

@testable import ConnDockKit

@MainActor
final class FoundationTests: XCTestCase {
  private func isolatedPreferences() -> (AppPreferences, UserDefaults, String) {
    let domain = "ConnDock.Tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: domain)!
    return (AppPreferences(defaults: defaults), defaults, domain)
  }

  func testCompactEndpointKeepsNonstandardPortsAndBracketsIPv6() {
    var target = ConnectionTarget(
      displayName: "", host: "example.test", port: 22, username: "user", usesPrivateKey: false)
    XCTAssertEqual(target.compactEndpoint, "user@example.test")
    target.host = "2001:db8::1"
    target.port = 2222
    XCTAssertEqual(target.compactEndpoint, "user@[2001:db8::1]:2222")
  }

  func testDefaultsAreChineseSystemAndFollowApp() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    XCTAssertEqual(preferences.language, .simplifiedChinese)
    XCTAssertEqual(preferences.appearance, .system)
    XCTAssertNil(preferences.appearance.colorScheme)
    XCTAssertEqual(preferences.terminalTheme, .followApp)
  }

  func testTransientOverviewAndJumpClickPreferences() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    XCTAssertTrue(preferences.jumpAutoLogin)
    XCTAssertTrue(preferences.jumpAutoRefresh)
    XCTAssertTrue(preferences.jumpSaveAssets)
    XCTAssertTrue(preferences.jumpSaveLogins)
    XCTAssertEqual(preferences.jumpRefreshMinutes, 30)
    preferences.jumpRefreshMinutes = 15
    preferences.jumpSaveAssets = false
    preferences.jumpSaveLogins = false
    XCTAssertTrue(preferences.jumpSingleClick)
    preferences.jumpAutoLogin = false
    preferences.jumpAutoRefresh = false
    preferences.jumpSingleClick = false
    preferences.filesVisible = true
    preferences.showInspectorOverview()
    XCTAssertTrue(preferences.inspectorVisible)
    XCTAssertTrue(preferences.filesVisible)
    let restored = AppPreferences(defaults: defaults)
    XCTAssertFalse(restored.jumpAutoLogin)
    XCTAssertFalse(restored.jumpAutoRefresh)
    XCTAssertFalse(restored.jumpSaveAssets)
    XCTAssertFalse(restored.jumpSaveLogins)
    XCTAssertEqual(restored.jumpRefreshMinutes, 15)
    XCTAssertFalse(restored.jumpSingleClick)
    XCTAssertFalse(restored.inspectorVisible)
    preferences.inspectorVisible = false
    XCTAssertFalse(preferences.inspectorOverview)
    preferences.inspectorVisible = true
    preferences.showInspectorOverview()
    preferences.inspectorOverview = false
    XCTAssertTrue(preferences.inspectorVisible)
  }

  func testFilePanelDefaultsFollowSessionUntilUserChoosesLayout() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    XCTAssertTrue(preferences.compactHostRows)
    XCTAssertFalse(preferences.inspectorVisible)
    XCTAssertFalse(preferences.commandBarPinned)
    preferences.inspectorVisible = true
    preferences.compactHostRows = false
    preferences.commandBarPinned = true
    XCTAssertFalse(preferences.filesVisible)
    preferences.filesOnlySession = true
    XCTAssertTrue(preferences.filesVisible)
    preferences.focusMode = true
    XCTAssertFalse(preferences.filesVisible)
    preferences.focusMode = false
    XCTAssertTrue(preferences.filesVisible)
    preferences.filesVisible = false
    XCTAssertFalse(preferences.filesVisible)
    preferences.filesVisible = true
    let restored = AppPreferences(defaults: defaults)
    XCTAssertTrue(restored.inspectorVisible)
    XCTAssertFalse(restored.compactHostRows)
    XCTAssertTrue(restored.commandBarPinned)
    XCTAssertTrue(restored.filesVisible)
    restored.resetLayout()
    XCTAssertFalse(restored.inspectorVisible)
    XCTAssertFalse(restored.commandBarPinned)
    XCTAssertFalse(restored.filesVisible)
  }

  func testWorkspaceOrderAndTrendPreferences() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    let ids = [UUID(), UUID(), UUID(), UUID()]
    preferences.pinnedHosts = Array(ids.prefix(3))
    preferences.favoriteOrder = AppPreferences.moving(ids[0], to: ids[2], in: ids)
    preferences.groupOrder = AppPreferences.moving(ids[3], to: ids[0], in: ids)
    preferences.trendKind = .network
    preferences.trendMinutes = 15
    preferences.highUsageFirst = false
    let restored = AppPreferences(defaults: defaults)
    XCTAssertEqual(restored.pinnedHosts, Array(ids.prefix(3)))
    XCTAssertEqual(restored.favoriteOrder, [ids[1], ids[2], ids[0], ids[3]])
    XCTAssertEqual(restored.groupOrder, [ids[3], ids[0], ids[1], ids[2]])
    XCTAssertEqual(
      AppPreferences.ordered(ids, by: [ids[3], UUID(), ids[3]], id: \.self), restored.groupOrder)
    XCTAssertEqual(restored.trendKind, .network)
    XCTAssertEqual(restored.trendMinutes, 15)
    XCTAssertFalse(restored.highUsageFirst)
    defaults.set(["bad", ids[0].uuidString] + ids.map(\.uuidString), forKey: "start.pins")
    defaults.set(3, forKey: "monitor.minutes")
    defaults.set("disk", forKey: "monitor.trend")
    let recovered = AppPreferences(defaults: defaults)
    XCTAssertEqual(recovered.pinnedHosts, Array(ids.prefix(3)))
    XCTAssertEqual(recovered.trendMinutes, 1)
    XCTAssertEqual(recovered.trendKind, .cpu)
  }

  func testWorkspaceAccentDoesNotChangeTerminalOrLayoutPreferences() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    XCTAssertEqual(preferences.workspaceAccent, .blue)
    preferences.terminalColorPreset = .nord
    preferences.inspectorVisible = true
    preferences.filesVisible = false
    preferences.workspaceAccent = .teal
    let restored = AppPreferences(defaults: defaults)
    XCTAssertEqual(restored.workspaceAccent, .teal)
    XCTAssertEqual(restored.terminalColorPreset, .nord)
    XCTAssertTrue(restored.inspectorVisible)
    XCTAssertFalse(restored.filesVisible)
    defaults.set("unknown", forKey: "app.workspaceAccent")
    XCTAssertEqual(AppPreferences(defaults: defaults).workspaceAccent, .blue)
  }

  func testPreferencesPersistIndependentlyAcrossInstances() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    preferences.language = .english
    preferences.appearance = .dark
    preferences.terminalTheme = .light
    preferences.inspectorVisible = false
    preferences.sidebarWidth = 280
    let restored = AppPreferences(defaults: defaults)
    XCTAssertEqual(restored.language, .english)
    XCTAssertEqual(restored.appearance, .dark)
    XCTAssertEqual(restored.terminalTheme, .light)
    XCTAssertFalse(restored.inspectorVisible)
    XCTAssertEqual(restored.sidebarWidth, 280)
    restored.language = .simplifiedChinese
    XCTAssertEqual(restored.appearance, .dark)
    XCTAssertEqual(restored.terminalTheme, .light)
  }

  func testCorruptPreferencesFallBackToUsableDefaults() {
    let (_, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    defaults.set("invalid", forKey: "app.language")
    defaults.set("invalid", forKey: "app.appearance")
    defaults.set(-500, forKey: "layout.sidebarWidth")
    defaults.set(99999, forKey: "layout.filesHeight")
    let preferences = AppPreferences(defaults: defaults)
    XCTAssertEqual(preferences.language, .simplifiedChinese)
    XCTAssertEqual(preferences.appearance, .system)
    XCTAssertEqual(preferences.sidebarWidth, 228)
    XCTAssertEqual(preferences.filesHeight, 230)
  }

  func testTerminalThemeResolvesWithoutChangingAppAppearance() {
    XCTAssertEqual(TerminalTheme.followApp.resolvedScheme(appScheme: .light), .light)
    XCTAssertEqual(TerminalTheme.followApp.resolvedScheme(appScheme: .dark), .dark)
    XCTAssertEqual(TerminalTheme.light.resolvedScheme(appScheme: .dark), .light)
    XCTAssertEqual(TerminalTheme.dark.resolvedScheme(appScheme: .light), .dark)
  }

  #if os(macOS)
    func testNativeTerminalExposesAnAccessibleInputSurface() {
      let session = TerminalSession(
        id: UUID(),
        target: ConnectionTarget(
          displayName: "", host: "example.invalid", port: 22, username: "tester",
          usesPrivateKey: false))
      let view = session.surface.view
      XCTAssertFalse(view.acceptsTerminalInput)
      XCTAssertTrue(view.isAccessibilityEnabled())
      XCTAssertTrue(view.isAccessibilityElement())
      XCTAssertEqual(view.accessibilityRole(), .textArea)
      XCTAssertEqual(view.accessibilityIdentifier(), "sshTerminal")
      XCTAssertNil(
        view.accessibilityValue(), "Do not expose raw terminal contents through AX values")
      session.close()
    }
  #endif

  func testTerminalFontSizePersistsAndCorruptValuesFallBack() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    XCTAssertEqual(preferences.terminalFontSize, 13)
    preferences.terminalFontSize = 16
    let restored = AppPreferences(defaults: defaults)
    XCTAssertEqual(restored.terminalFontSize, 16)
    XCTAssertEqual(restored.appearance, .system)
    preferences.terminalFontSize = .nan
    XCTAssertEqual(preferences.terminalFontSize, 13)
    defaults.set(200, forKey: "terminal.fontSize")
    XCTAssertEqual(AppPreferences(defaults: defaults).terminalFontSize, 13)
  }

  func testTerminalFontPersistsAndInvalidChoiceFallsBack() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    XCTAssertEqual(preferences.terminalFont, .system)
    preferences.terminalFont = .courier
    XCTAssertEqual(AppPreferences(defaults: defaults).terminalFont, .courier)
    defaults.set("invalid", forKey: "terminal.font")
    XCTAssertEqual(AppPreferences(defaults: defaults).terminalFont, .system)
  }

  func testWorkspaceAndDefaultTerminalContrastInBothAppearances() throws {
    func components(_ color: NSColor) throws -> [Double] {
      let rgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
      return [Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent)]
    }
    func luminance(_ color: NSColor) throws -> Double {
      let linear = try components(color).map {
        $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4)
      }
      return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
    }
    func contrast(_ first: NSColor, _ second: NSColor) throws -> Double {
      let a = try luminance(first) + 0.05
      let b = try luminance(second) + 0.05
      return max(a, b) / min(a, b)
    }
    for scheme in [ColorScheme.light, .dark] {
      let palette = WorkspacePalette(scheme: scheme)
      let terminal = MacTerminalPalette(scheme: scheme)
      for surface in [
        palette.shell, palette.canvas, palette.panel, palette.activeTab, palette.raised,
        palette.border,
      ] {
        let rgb = try components(NSColor(surface))
        XCTAssertLessThanOrEqual(try XCTUnwrap(rgb.max()) - XCTUnwrap(rgb.min()), 8.0 / 255.0)
      }
      XCTAssertEqual(try contrast(terminal.background, NSColor(palette.canvas)), 1, accuracy: 0.001)
      XCTAssertEqual(
        try luminance(terminal.background) < luminance(NSColor(palette.shell)), scheme == .dark)
      XCTAssertGreaterThan(try contrast(terminal.foreground, terminal.background), 7)
      XCTAssertGreaterThan(try contrast(terminal.foreground, terminal.selection), 4.5)
      for accent in WorkspaceAccent.allCases {
        let style = WorkspacePalette(scheme: scheme, accentStyle: accent)
        XCTAssertGreaterThan(
          try contrast(NSColor(style.onPrimaryButton), NSColor(style.primaryButton)), 4.5)
        XCTAssertGreaterThan(
          try contrast(NSColor(style.accentForeground), NSColor(style.selection)), 4.5)
      }
    }
  }

  func testTerminalPresetAndCopyOnSelectPersist() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    XCTAssertEqual(preferences.terminalColorPreset, .conndock)
    XCTAssertFalse(preferences.terminalCopyOnSelect)
    preferences.terminalColorPreset = .tokyoNight
    preferences.terminalCopyOnSelect = true
    let restored = AppPreferences(defaults: defaults)
    XCTAssertEqual(restored.terminalColorPreset, .tokyoNight)
    XCTAssertTrue(restored.terminalCopyOnSelect)
    defaults.set("unknown", forKey: "terminal.colorPreset")
    XCTAssertEqual(AppPreferences(defaults: defaults).terminalColorPreset, .conndock)
  }

  func testTunnelRuleStorePersistsPerServerAndValidates() throws {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    let targetA = ConnectionTarget(
      displayName: "Prod", host: "prod.example.invalid", port: 22, username: "ops",
      usesPrivateKey: true)
    let targetB = ConnectionTarget(
      displayName: "Dev", host: "dev.example.invalid", port: 22, username: "ops",
      usesPrivateKey: true)
    let rule = TunnelRule(
      id: UUID(), server: RemoteServerIdentity(targetA), name: "MySQL", localPort: 13306,
      remoteHost: "127.0.0.1", remotePort: 3306)
    try preferences.tunnelRules.save(rule)
    XCTAssertEqual(preferences.tunnelRules.items(for: targetA).count, 1)
    XCTAssertTrue(preferences.tunnelRules.items(for: targetB).isEmpty)

    let restored = AppPreferences(defaults: defaults)
    XCTAssertEqual(restored.tunnelRules.items(for: targetA).first?.localPort, 13306)

    let invalid = TunnelRule(
      id: UUID(), server: RemoteServerIdentity(targetA), name: "Bad", localPort: 8080,
      remoteHost: "bad host", remotePort: 0)
    XCTAssertFalse(invalid.isValid)
    XCTAssertThrowsError(try preferences.tunnelRules.save(invalid))

    try preferences.tunnelRules.remove(rule.id)
    XCTAssertTrue(preferences.tunnelRules.items(for: targetA).isEmpty)
  }

  func testBundledJetBrainsMonoIsAvailable() {
    XCTAssertTrue(TerminalFont.available.contains(.jetBrainsMono))
    XCTAssertEqual(
      TerminalFont.jetBrainsMono.nativeFont(size: 16).fontName, "JetBrainsMono-Regular")
  }

  func testLayoutResetDoesNotResetLanguageOrTheme() {
    let (preferences, defaults, domain) = isolatedPreferences()
    defer { defaults.removePersistentDomain(forName: domain) }
    preferences.language = .english
    preferences.appearance = .dark
    preferences.sidebarVisible = false
    preferences.filesHeight = 400
    preferences.resetLayout()
    XCTAssertTrue(preferences.sidebarVisible)
    XCTAssertEqual(preferences.filesHeight, 230)
    XCTAssertEqual(preferences.language, .english)
    XCTAssertEqual(preferences.appearance, .dark)
  }

  func testClosingTabsSelectsNeighborAndNeverLeavesInvalidSelection() {
    let workspace = WorkspaceState()
    let welcomeID = workspace.selection
    workspace.addTerminal()
    let secondID = workspace.selection
    workspace.addTerminal()
    workspace.closeTab(secondID)
    XCTAssertEqual(workspace.tabs.count, 2)
    XCTAssertTrue(workspace.tabs.contains { $0.id == workspace.selection })
    workspace.closeTab(workspace.selection)
    XCTAssertEqual(workspace.selection, welcomeID)
    workspace.closeTab(welcomeID)
    XCTAssertEqual(workspace.tabs.count, 1)
    XCTAssertTrue(workspace.tabs[0].isWelcome)
    XCTAssertEqual(workspace.selection, workspace.tabs[0].id)
  }

  func testLocalizationSwitchUsesActualCompiledCatalog() {
    for language in [AppLanguage.simplifiedChinese, .english, .simplifiedChinese] {
      for key in ["CFBundleName", "CFBundleDisplayName"] {
        XCTAssertEqual(L10n.text(key, language: language), "ConnDock")
      }
      XCTAssertEqual(
        L10n.text("settings.saveRemoteFile", language: language),
        language == .english ? "Save in Remote File Editor" : "在远程文件编辑器中保存")
      XCTAssertNotNil(DurationDisplay.uptime.string(3600, language: language))
    }
    XCTAssertEqual(L10n.text("settings.title", language: .simplifiedChinese), "设置")
    XCTAssertEqual(L10n.text("settings.title", language: .english), "Settings")
    XCTAssertEqual(L10n.text("terminal.disconnected", language: .english), "Not Connected")
    XCTAssertEqual(L10n.text("action.newHost", language: .simplifiedChinese), "新建连接")
    XCTAssertEqual(L10n.text("language.chinese", language: .english), "简体中文")
  }

  func testShortcutAliasesIncludeSpecialKeys() {
    XCTAssertEqual(SettingsScreen.shortcutAliases("⌘−"), "cmd -")
    XCTAssertEqual(SettingsScreen.shortcutAliases("␣"), "space")
    XCTAssertEqual(SettingsScreen.shortcutAliases("↩"), "enter")
    XCTAssertEqual(SettingsScreen.shortcutAliases("⌘⌫"), "cmd delete")
    XCTAssertEqual(SettingsScreen.shortcutAliases("⇧⌘J"), "shift cmd J")
  }

  func testQuickConnectIsModalAndCommandsRequireAnActiveWorkspaceWindow() throws {
    let store = try HostLibrary(memoryOnly: true)
    let workspace = WorkspaceState(library: store, trustDefaults: .standard)
    XCTAssertFalse(workspace.hasActiveModal)
    XCTAssertFalse(workspace.acceptsWorkspaceCommands)
    workspace.showQuickConnect = true
    XCTAssertTrue(workspace.hasActiveModal)
    XCTAssertTrue(workspace.presentingEditor)
    workspace.showQuickConnect = false
    XCTAssertFalse(workspace.hasActiveModal)
  }

  func testActualRustBridgeReturnsExpectedContract() async {
    let info = await BridgeProbe.shared.readInfo()
    XCTAssertEqual(info.version, "0.1.0")
    XCTAssertEqual(info.bridgeProtocol, 2)
    XCTAssertTrue(info.networkEnabled)
  }
}
