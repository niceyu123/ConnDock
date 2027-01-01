import XCTest

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

@MainActor
final class PhaseZeroUITests: XCTestCase {
  private let app = XCUIApplication()
  private var originalDeviceAppearance: XCUIDevice.Appearance?

  override func tearDown() {
    if let originalDeviceAppearance { XCUIDevice.shared.appearance = originalDeviceAppearance }
    super.tearDown()
  }

  private var platformName: String {
    #if os(macOS)
      "macos"
    #else
      UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    #endif
  }

  private func launch(reset: Bool, placeOnPrimaryDisplay: Bool = true) {
    continueAfterFailure = false
    app.launchEnvironment["CONNDOCK_UI_TESTING"] = "1"
    app.launchEnvironment["CONNDOCK_RESET_PREFERENCES"] = reset ? "1" : "0"
    app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    #if os(macOS)
      app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    #else
      XCUIDevice.shared.orientation = platformName == "ipad" ? .landscapeLeft : .portrait
    #endif
    app.launch()
    app.activate()
    #if os(macOS)
      if placeOnPrimaryDisplay { placeWindowOnPrimaryDisplay() }
    #endif
  }

  #if os(macOS)
    private func placeWindowOnPrimaryDisplay() {
      let window = app.windows["workspace"]
      XCTAssertTrue(window.waitForExistence(timeout: 5))
      guard let screen = NSScreen.screens.first else { return XCTFail("No desktop display") }
      let frame = window.frame
      let visible = screen.visibleFrame
      let targetX = visible.minX + max(0, (visible.width - frame.width) / 2)
      // AX screen coordinates start at the top; AppKit screen coordinates at the bottom.
      let targetY = screen.frame.maxY - visible.maxY + max(0, (visible.height - frame.height) / 2)
      guard abs(frame.minX - targetX) > 2 || abs(frame.minY - targetY) > 2 else { return }
      let title = window.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.01))
      title.click(
        forDuration: 0.1,
        thenDragTo: title.withOffset(CGVector(dx: targetX - frame.minX, dy: targetY - frame.minY)))
      // AppKit may adjust the titlebar position. The acceptance condition is
      // that the complete window is on this display, not an exact center pixel.
      XCTAssertGreaterThanOrEqual(window.frame.minX, visible.minX)
      XCTAssertLessThanOrEqual(window.frame.maxX, visible.maxX)
      XCTAssertGreaterThanOrEqual(window.frame.minY, screen.frame.maxY - visible.maxY)
      XCTAssertLessThanOrEqual(window.frame.maxY, screen.frame.maxY - visible.minY)
    }
  #endif

  private func openSettings(chinese: Bool) {
    #if os(macOS)
      app.buttons["openSettings"].click()
    #else
      if platformName == "ipad" {
        app.buttons["tabletSettings"].tap()
      } else {
        app.tabBars.buttons[chinese ? "设置" : "Settings"].tap()
      }
    #endif
    showSettingsCategory("general")
    XCTAssertTrue(
      app.descendants(matching: .any)["languagePicker"].firstMatch.waitForExistence(timeout: 5))
  }

  private func showSettingsCategory(_ category: String) {
    let item = app.descendants(matching: .any)["settingsCategory.\(category)"].firstMatch
    #if os(iOS)
      if !item.exists {
        let back = app.navigationBars.buttons.matching(
          NSPredicate(format: "label IN %@", ["设置", "Settings"])
        ).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
      }
    #endif
    XCTAssertTrue(item.waitForExistence(timeout: 5))
    press(item)
  }

  private func press(_ element: XCUIElement) {
    #if os(macOS)
      app.activate()
      element.click()
    #else
      element.tap()
    #endif
  }

  private func visibleText(_ value: String) -> XCUIElement {
    // AppKit exposes combined SwiftUI text as an AX group/value, whereas UIKit
    // generally exposes individual static-text labels.
    app.descendants(matching: .any).matching(
      NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", value, value)
    ).firstMatch
  }

  private func choose(_ picker: String, _ title: String) {
    showSettingsCategory(picker == "languagePicker" ? "general" : "appearance")
    #if os(macOS)
      let settings = app.windows["com_apple_SwiftUI_Settings_window"]
      if picker == "languagePicker" {
        press(settings.radioButtons[title])
      } else {
        press(settings.buttons[title])
      }
    #else
      press(app.segmentedControls[picker].buttons[title])
    #endif
  }

  private func closeSettings(chinese: Bool) {
    #if os(macOS)
      app.windows["com_apple_SwiftUI_Settings_window"].buttons[XCUIIdentifierCloseWindow].click()
    #else
      if platformName == "ipad" {
        app.buttons["closeSettings"].tap()
      } else {
        app.tabBars.buttons[chinese ? "服务器" : "Servers"].tap()
      }
    #endif
  }

  private func capture(_ name: String) {
    // Functional UI checks can run when the desktop screenshot service is
    // unavailable. Keep that limitation separate from the persistence result.
    guard ProcessInfo.processInfo.environment["CONNDOCK_UI_CAPTURE_SCREENSHOTS"] != "0" else {
      return
    }
    let screenshot: XCUIScreenshot
    #if os(macOS)
      let settings = app.windows["com_apple_SwiftUI_Settings_window"]
      screenshot = (settings.exists ? settings : app.windows["workspace"]).screenshot()
    #else
      screenshot = XCUIScreen.main.screenshot()
    #endif
    let attachment = XCTAttachment(screenshot: screenshot)
    attachment.name = "\(platformName)-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testPrivacyVersionAndBackgroundRecovery() {
    launch(reset: true)
    openSettings(chinese: true)
    choose("appearancePicker", "浅色")
    showSettingsCategory("security")
    XCTAssertTrue(visibleText("应用遥测").waitForExistence(timeout: 5))
    XCTAssertTrue(app.descendants(matching: .any)["privacyLocalData"].firstMatch.exists)
    capture("phase6-privacy-zh-light")
    showSettingsCategory("about")
    XCTAssertTrue(visibleText("ConnDock").waitForExistence(timeout: 5))
    XCTAssertTrue(visibleText("0.1.1 (1)").waitForExistence(timeout: 5))
    XCTAssertTrue(
      app.descendants(matching: .any).matching(
        NSPredicate(format: "label == %@ OR value == %@", "0.1.0", "0.1.0")
      ).firstMatch.waitForExistence(timeout: 5))
    XCTAssertTrue(visibleText("Local 本机验证").exists)
    choose("languagePicker", "English")
    choose("appearancePicker", "Dark")
    showSettingsCategory("security")
    XCTAssertTrue(visibleText("App telemetry").waitForExistence(timeout: 5))
    capture("phase6-privacy-en-dark")
    closeSettings(chinese: false)
    #if os(iOS)
      XCUIDevice.shared.press(.home)
      XCTAssertTrue(
        app.wait(for: .runningBackground, timeout: 2) || app.state == .runningBackgroundSuspended)
      app.activate()
    #endif
    app.terminate()
    launch(reset: false)
    openSettings(chinese: false)
    #if os(macOS)
      XCTAssertEqual(String(describing: app.radioButtons["English"].value ?? ""), "1")
    #else
      XCTAssertTrue(app.segmentedControls["languagePicker"].buttons["English"].isSelected)
    #endif
    showSettingsCategory("security")
    XCTAssertTrue(visibleText("App telemetry").waitForExistence(timeout: 5))
    showSettingsCategory("about")
    XCTAssertTrue(visibleText("0.1.1 (1)").exists)
    XCTAssertTrue(visibleText("Local verification").exists)
    XCTAssertTrue(
      app.descendants(matching: .any).matching(
        NSPredicate(format: "label == %@ OR value == %@", "0.1.0", "0.1.0")
      ).firstMatch.waitForExistence(timeout: 5))
    capture("phase6-about-en-dark")
  }

  #if os(macOS)
    func testMCPSettingsPermissionsAndLocalizedAppearance() {
      launch(reset: true)
      openSettings(chinese: true)
      choose("appearancePicker", "浅色")
      showSettingsCategory("mcp")
      let enabled = app.descendants(matching: .any)["mcpEnabled"].firstMatch
      XCTAssertTrue(enabled.waitForExistence(timeout: 5))
      XCTAssertEqual(String(describing: enabled.value ?? ""), "0")
      XCTAssertTrue(visibleText("先添加主机").exists)
      let timeout = app.popUpButtons["mcpConnectTimeout"]
      XCTAssertEqual(timeout.value as? String, "10 秒")
      press(timeout)
      press(app.menuItems["5 秒"])
      XCTAssertEqual(timeout.value as? String, "5 秒")
      press(enabled)
      let confirm = app.windows["com_apple_SwiftUI_Settings_window"].sheets.buttons["启用并配置权限"]
        .firstMatch
      XCTAssertTrue(confirm.waitForExistence(timeout: 5))
      press(confirm)
      XCTAssertEqual(String(describing: enabled.value ?? ""), "1")
      let test = app.buttons["mcpTestConnection"]
      XCTAssertTrue(test.waitForExistence(timeout: 5))
      press(test)
      XCTAssertTrue(visibleText("已通过签名 helper").waitForExistence(timeout: 10))
      capture("phase5-zh-light-mcp")
      choose("languagePicker", "English")
      choose("appearancePicker", "Dark")
      showSettingsCategory("mcp")
      XCTAssertTrue(visibleText("Enable MCP").waitForExistence(timeout: 5))
      XCTAssertEqual(timeout.value as? String, "5 s")
      capture("phase5-en-dark-mcp")
      press(enabled)
      XCTAssertEqual(String(describing: enabled.value ?? ""), "0")
      app.terminate()
      launch(reset: false)
      openSettings(chinese: false)
      showSettingsCategory("mcp")
      XCTAssertEqual(app.popUpButtons["mcpConnectTimeout"].value as? String, "5 s")
      XCTAssertEqual(
        String(describing: app.descendants(matching: .any)["mcpEnabled"].firstMatch.value ?? ""),
        "0")
    }
  #endif

  func testLanguageAppearancePersistenceAndScreenshots() {
    launch(reset: true)
    #if os(macOS)
      XCTAssertTrue(sidebarCreateMenu.waitForExistence(timeout: 5))
      XCTAssertTrue(app.buttons["terminalNewHost"].exists)
      XCTAssertTrue(visibleText("开始").exists)
    #else
      XCTAssertTrue(app.staticTexts["服务器"].firstMatch.waitForExistence(timeout: 5))
    #endif
    openSettings(chinese: true)
    choose("appearancePicker", "浅色")
    showSettingsCategory("general")
    capture("zh-light-settings")
    choose("languagePicker", "English")
    XCTAssertTrue(visibleText("General").waitForExistence(timeout: 5))
    choose("appearancePicker", "Dark")
    capture("en-dark-settings")
    closeSettings(chinese: false)
    capture("en-dark-workspace")
    #if os(macOS)
      XCTAssertTrue(visibleText("Start").exists)
      XCTAssertTrue(app.buttons["terminalNewHost"].exists)
      XCTAssertTrue(app.descendants(matching: .any)["terminalCanvas.dark"].firstMatch.exists)
      app.menuBars.menuBarItems["Layout"].click()
      XCTAssertTrue(app.menuItems["Reset Layout"].exists)
      app.typeKey(.escape, modifierFlags: [])
    #endif

    app.terminate()
    launch(reset: false)
    #if os(macOS)
      XCTAssertTrue(app.descendants(matching: .any)["terminalCanvas.dark"].firstMatch.exists)
    #else
      if platformName == "iphone" { app.tabBars.buttons["Terminal"].tap() }
      XCTAssertTrue(app.descendants(matching: .any)["terminalCanvas.dark"].firstMatch.exists)
    #endif
    openSettings(chinese: false)
    XCTAssertTrue(visibleText("General").exists)
    choose("appearancePicker", "System")
    choose("appearancePicker", "Light")
    choose("languagePicker", "简体中文")
    XCTAssertTrue(visibleText("通用").waitForExistence(timeout: 5))
    closeSettings(chinese: true)
    capture("zh-light-workspace")
    #if os(iOS)
      if platformName == "iphone" {
        app.tabBars.buttons["终端"].tap()
        XCTAssertTrue(visibleText("未连接").exists)
        capture("zh-light-terminal")
        app.buttons["openFiles"].tap()
        XCTAssertTrue(visibleText("还没有远程文件").waitForExistence(timeout: 5))
        capture("zh-light-files")
        app.buttons["完成"].tap()
      }
    #endif
  }

  func testSettingsOfferLocalBackupWithoutCloudSync() {
    launch(reset: true)
    openSettings(chinese: true)
    let cloudCategory = app.descendants(matching: .any)["settingsCategory.iCloud"].firstMatch
    XCTAssertFalse(cloudCategory.exists)
    showSettingsCategory("general")
    XCTAssertTrue(app.buttons["exportConfiguration"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["exportConfiguration"].isEnabled)
    XCTAssertTrue(app.buttons["importConfiguration"].isEnabled)
  }

  func testNavigationDoesNotCreateFakeConnections() {
    launch(reset: true)
    XCTAssertFalse(app.buttons["headerLocalTerminal"].exists)
    XCTAssertFalse(app.buttons["terminalOpenLocal"].exists)
    #if os(macOS)
      app.buttons["newTerminalTab"].click()
      app.buttons["newTerminalTab"].click()
      XCTAssertTrue(app.buttons["terminalNewHost"].exists)
      XCTAssertFalse(app.buttons["terminalDisconnect"].exists)
      openNewGroup(chinese: true)
      XCTAssertTrue(app.textFields["groupName"].waitForExistence(timeout: 5))
      press(app.buttons["取消"])
      openDesktopCreationItem()
    #else
      if platformName == "ipad" {
        app.buttons["sidebarNewHost"].tap()
      } else {
        app.buttons["phoneNewHost"].tap()
      }
    #endif
    XCTAssertTrue(app.buttons["connectionConnect"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["connectionConnect"].isEnabled)
    press(app.buttons["connectionClose"])
  }

  func testSavedConfigurationPersistsWithoutConnecting() {
    launch(reset: true)
    openSettings(chinese: true)
    choose("appearancePicker", "浅色")
    closeSettings(chinese: true)
    openNewGroup(chinese: true)
    let groupName = app.textFields["groupName"]
    XCTAssertTrue(groupName.waitForExistence(timeout: 5))
    press(groupName)
    groupName.typeText("Persistence Group")
    capture("phase2-zh-light-group-form")
    press(app.buttons["groupSave"])
    #if os(macOS)
      openDesktopCreationItem()
    #else
      press(app.buttons[platformName == "ipad" ? "sidebarNewHost" : "phoneNewHost"])
    #endif
    for (identifier, value) in [
      ("connectionName", "Persistence Validation"),
      ("connectionHost", "example.invalid"),
      ("connectionUsername", "tester"),
    ] {
      let field = app.textFields[identifier]
      XCTAssertTrue(field.waitForExistence(timeout: 5))
      press(field)
      field.typeText(value)
    }
    #if os(macOS)
      let organization = app.buttons["hostOrganizationOptions"]
      scrollIntoSheetView(organization)
      press(organization)
      let groupPicker = app.descendants(matching: .any)["hostGroupPicker"].firstMatch
      XCTAssertTrue(groupPicker.waitForExistence(timeout: 5))
      scrollIntoSheetView(groupPicker)
      press(groupPicker)
      let groupItem = app.menuItems["Persistence Group"].firstMatch
      XCTAssertTrue(groupItem.waitForExistence(timeout: 5))
      groupItem.click()
    #endif
    if ProcessInfo.processInfo.environment["CONNDOCK_UI_DIAGNOSTICS"] == "1" {
      let hierarchy = XCTAttachment(string: app.debugDescription)
      hierarchy.name = "SavedHostForm-Accessibility"
      hierarchy.lifetime = .keepAlways
      add(hierarchy)
    }
    XCTAssertFalse(app.buttons["connectionConnect"].isEnabled)
    XCTAssertTrue(app.buttons["connectionSave"].isEnabled)
    capture("phase2-zh-light-host-form")
    press(app.buttons["connectionSave"])
    XCTAssertTrue(visibleText("Persistence Validation").waitForExistence(timeout: 5))
    #if os(macOS)
      let group = app.buttons["Persistence Group"]
      let host = app.buttons.matching(
        NSPredicate(format: "identifier BEGINSWITH %@", "savedHost.")
      ).firstMatch
      XCTAssertTrue(group.exists)
      XCTAssertTrue(host.exists)
      press(group)
      XCTAssertFalse(host.exists)
      press(group)
      XCTAssertTrue(host.exists)
      host.rightClick()
      app.menuItems["收藏"].click()
      let favorites = app.buttons["sidebarFavorites"]
      XCTAssertTrue(favorites.waitForExistence(timeout: 5))
      let favoriteHost = app.buttons.matching(
        NSPredicate(format: "identifier BEGINSWITH %@", "favoriteHost.")
      ).firstMatch
      capture("phase2-zh-light-favorites")
      XCTAssertTrue(favoriteHost.waitForExistence(timeout: 5))
      press(favorites)
      XCTAssertFalse(favoriteHost.exists)
      XCTAssertTrue(host.exists)
      press(favorites)
      XCTAssertTrue(favoriteHost.exists)
      press(favoriteHost)
      XCTAssertTrue(favoriteHost.isSelected)
      XCTAssertFalse(host.isSelected)
      press(host)
      XCTAssertTrue(host.isSelected)
      XCTAssertFalse(favoriteHost.isSelected)
      let search = app.textFields["start.search"]
      press(search)
      search.typeText("Persistence")
      search.typeKey(.downArrow, modifierFlags: [])
      search.typeKey(.return, modifierFlags: .command)
      let prefilled = app.textFields["connectionHost"]
      XCTAssertTrue(prefilled.waitForExistence(timeout: 5))
      XCTAssertEqual(prefilled.value as? String, "example.invalid")
      XCTAssertFalse(app.buttons["terminalDisconnect"].exists)
      press(app.buttons["connectionClose"])
      press(search)
      search.typeKey(.escape, modifierFlags: [])
    #endif
    capture("phase2-zh-light-saved-hosts")
    app.terminate()
    launch(reset: false)
    XCTAssertTrue(visibleText("Persistence Validation").waitForExistence(timeout: 5))
    #if !os(macOS)
      XCTAssertTrue(visibleText("tester@example.invalid:22").exists)
    #endif
    openSettings(chinese: true)
    choose("languagePicker", "English")
    choose("appearancePicker", "Dark")
    closeSettings(chinese: false)
    XCTAssertTrue(visibleText("Persistence Validation").exists)
    capture("phase2-en-dark-saved-hosts")
    #if os(macOS)
      openDesktopCreationItem()
    #else
      press(app.buttons[platformName == "ipad" ? "sidebarNewHost" : "phoneNewHost"])
    #endif
    XCTAssertTrue(app.buttons["connectionSave"].waitForExistence(timeout: 5))
    capture("phase2-en-dark-host-form")
    press(app.buttons["connectionClose"])
    openNewGroup(chinese: false)
    XCTAssertTrue(app.textFields["groupName"].waitForExistence(timeout: 5))
    capture("phase2-en-dark-group-form")
    press(app.buttons["Cancel"])
    #if os(macOS)
      group.rightClick()
      app.menuItems["Rename Group"].click()
      XCTAssertTrue(groupName.waitForExistence(timeout: 5))
      press(groupName)
      groupName.typeKey("a", modifierFlags: .command)
      groupName.typeKey(.delete, modifierFlags: [])
      XCTAssertEqual(groupName.value as? String, "")
      groupName.typeText("Renamed Group")
      XCTAssertEqual(groupName.value as? String, "Renamed Group")
      press(app.buttons["groupSave"])

      let renamed = app.buttons["Renamed Group"]
      XCTAssertTrue(renamed.waitForExistence(timeout: 5))
      renamed.rightClick()
      app.windows["workspace"].menuItems["Delete"].click()
      let confirmDelete = app.buttons["Delete"]
      XCTAssertTrue(confirmDelete.waitForExistence(timeout: 5))
      press(confirmDelete)
      XCTAssertFalse(renamed.exists)
      XCTAssertTrue(host.exists)
    #endif
  }

  #if os(macOS)
    private var sidebarCreateMenu: XCUIElement {
      app.descendants(matching: .any)["sidebarCreateMenu"].firstMatch
    }

    private func openDesktopCreationItem(
      _ identifier: String = "sidebarNewHost", expectedTitle: String? = nil
    ) {
      XCTAssertTrue(sidebarCreateMenu.waitForExistence(timeout: 5))
      press(sidebarCreateMenu)
      let item = sidebarCreateMenu.menuItems[identifier]
      XCTAssertTrue(item.waitForExistence(timeout: 5))
      if let expectedTitle { XCTAssertTrue(sidebarCreateMenu.menuItems[expectedTitle].exists) }
      item.click()
    }

    private func scrollIntoSheetView(_ element: XCUIElement) {
      let scroll = app.sheets.firstMatch.scrollViews.firstMatch
      let saveButton = app.buttons["connectionSave"]
      guard scroll.exists && saveButton.exists else { return }
      for _ in 0..<4 where element.frame.maxY > saveButton.frame.minY - 12 || !element.isHittable {
        scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).scroll(
          byDeltaX: 0, deltaY: -180)
      }
    }
  #endif

  private func openNewGroup(chinese: Bool) {
    #if os(macOS)
      openDesktopCreationItem("newHostGroup", expectedTitle: chinese ? "新建分组" : "New Group")
    #else
      if platformName == "iphone" {
        press(app.buttons["phoneGroups"])
        press(app.buttons[chinese ? "新建分组" : "New Group"])
        return
      }
      press(app.buttons["newHostGroup"])
    #endif
  }

  func testSystemAppearanceFollowsDevice() {
    originalDeviceAppearance = XCUIDevice.shared.appearance
    XCUIDevice.shared.appearance = .light
    launch(reset: true)
    #if os(iOS)
      if platformName == "iphone" { app.tabBars.buttons["终端"].tap() }
    #endif
    XCTAssertTrue(
      app.descendants(matching: .any)["terminalCanvas.light"].firstMatch.waitForExistence(
        timeout: 5))
    capture("zh-system-light-workspace")
    XCUIDevice.shared.appearance = .dark
    XCTAssertTrue(
      app.descendants(matching: .any)["terminalCanvas.dark"].firstMatch.waitForExistence(timeout: 5)
    )
    capture("zh-system-dark-workspace")
  }

  func testIndependentTerminalThemePersists() {
    launch(reset: true)
    openSettings(chinese: true)
    choose("appearancePicker", "浅色")
    showSettingsCategory("terminal")
    press(app.descendants(matching: .any)["terminalThemePicker"].firstMatch)
    #if os(macOS)
      app.menuItems["深色终端"].click()
    #else
      app.buttons["深色终端"].tap()
    #endif
    closeSettings(chinese: true)
    #if os(iOS)
      if platformName == "iphone" { app.tabBars.buttons["终端"].tap() }
    #endif
    XCTAssertTrue(
      app.descendants(matching: .any)["terminalCanvas.dark"].firstMatch.waitForExistence(timeout: 5)
    )
    capture("zh-light-dark-terminal")
    app.terminate()
    launch(reset: false)
    #if os(iOS)
      if platformName == "iphone" { app.tabBars.buttons["终端"].tap() }
    #endif
    XCTAssertTrue(
      app.descendants(matching: .any)["terminalCanvas.dark"].firstMatch.waitForExistence(timeout: 5)
    )
    openSettings(chinese: true)
    showSettingsCategory("terminal")
    press(app.descendants(matching: .any)["terminalThemePicker"].firstMatch)
    #if os(macOS)
      app.menuItems["跟随应用"].click()
    #else
      app.buttons["跟随应用"].tap()
    #endif
    closeSettings(chinese: true)
    #if os(iOS)
      if platformName == "iphone" { app.tabBars.buttons["终端"].tap() }
    #endif
    XCTAssertTrue(
      app.descendants(matching: .any)["terminalCanvas.light"].firstMatch.waitForExistence(
        timeout: 5))
  }

  #if os(macOS)
    func testSavedHostWithoutPasswordExplainsWhyItPromptsAgain() {
      launch(reset: true)
      openDesktopCreationItem()
      let hint = app.staticTexts["connectionPasswordReconnectHint"]
      XCTAssertFalse(hint.exists)
      let remember = app.descendants(matching: .any)["rememberCredentialToggle"].firstMatch
      XCTAssertTrue(remember.exists)
      XCTAssertTrue(visibleText("记住凭据").exists)
      XCTAssertEqual(String(describing: remember.value ?? ""), "1")
      press(remember)
      XCTAssertEqual(String(describing: remember.value ?? ""), "0")
      for (identifier, value) in [
        ("connectionName", "No Password Fixture"),
        ("connectionHost", "example.invalid"),
        ("connectionUsername", "tester"),
      ] {
        let field = app.textFields[identifier]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        press(field)
        field.typeText(value)
      }
      press(app.buttons["connectionSave"])
      let host = app.buttons.matching(
        NSPredicate(format: "identifier BEGINSWITH %@", "savedHost.")
      ).firstMatch
      XCTAssertTrue(host.waitForExistence(timeout: 5))
      host.doubleClick()
      XCTAssertTrue(hint.waitForExistence(timeout: 5))
      XCTAssertTrue(remember.exists)
      XCTAssertEqual(String(describing: remember.value ?? ""), "0")
      XCTAssertFalse(app.buttons["connectionConnect"].isEnabled)
    }

    func testNewConnectionPasswordCanBeRevealedAndHidden() {
      launch(reset: true)
      openDesktopCreationItem()
      let masked = app.secureTextFields["connectionPassword"]
      let revealed = app.textFields["connectionPassword"]
      let visibility = app.buttons["connectionPasswordVisibility"]
      XCTAssertTrue(masked.waitForExistence(timeout: 5))
      XCTAssertEqual(visibility.label, "显示密码")
      let sample = "fixture-only"
      press(masked)
      masked.typeText(sample)
      press(visibility)
      XCTAssertTrue(revealed.waitForExistence(timeout: 5))
      XCTAssertTrue((revealed.value as? String) == sample)
      XCTAssertEqual(visibility.label, "隐藏密码")
      press(visibility)
      XCTAssertTrue(masked.waitForExistence(timeout: 5))
      XCTAssertFalse(revealed.exists)
      press(visibility)
      XCTAssertTrue(revealed.waitForExistence(timeout: 5))
      XCTAssertTrue((revealed.value as? String) == sample)
      press(app.buttons["connectionClose"])
      openDesktopCreationItem()
      XCTAssertTrue(masked.waitForExistence(timeout: 5))
      XCTAssertEqual(visibility.label, "显示密码")
    }

    private struct SSHUIConfiguration: Decodable {
      let host: String
      let port: UInt16
      let username: String
      let fingerprint: String
      let privateKeyPath: String
      let workingDirectory: String
      let phase: String?
      let expectLinux: Bool?
      let uploadFilePath: String?
      let exportDirectoryPath: String?
      let agentSocket: String?
      let agentFingerprint: String?
    }

    func testAgentConnectionThroughForm() throws {
      guard let path = ProcessInfo.processInfo.environment["CONNDOCK_UI_SSH_CONFIGURATION"] else {
        throw XCTSkip("Requires isolated agent fixture")
      }
      let configuration = try JSONDecoder().decode(
        SSHUIConfiguration.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
      let socket = try XCTUnwrap(configuration.agentSocket)
      let fingerprint = try XCTUnwrap(configuration.agentFingerprint)
      guard configuration.host == "127.0.0.1" else { throw SSHUIError.invalidConfiguration }
      launch(reset: true)
      openDesktopCreationItem()
      for (identifier, value) in [
        ("connectionName", "Agent Fixture"), ("connectionHost", configuration.host),
        ("connectionPort", String(configuration.port)),
        ("connectionUsername", configuration.username),
      ] {
        let field = app.textFields[identifier]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        press(field)
        field.typeKey("a", modifierFlags: .command)
        field.typeText(value)
      }
      // Set this before the longer Agent setup section moves it below the
      // macOS sheet viewport. It stays selected when the auth form changes.
      press(app.buttons["advancedConnectionOptions"])
      let filesOnly = app.descendants(matching: .any)["connectionFilesOnly"].firstMatch
      press(filesOnly)
      XCTAssertEqual(String(describing: filesOnly.value ?? ""), "1")
      press(app.popUpButtons["connectionAuthentication"])
      press(app.menuItems["SSH Agent（仅 Mac）"])
      app.textFields["agentSocket"].click()
      app.textFields["agentSocket"].typeText(socket)
      app.textFields["agentFingerprint"].click()
      app.textFields["agentFingerprint"].typeText(fingerprint)
      press(app.buttons["authorizeAgentDirectory"])
      app.typeKey("g", modifierFlags: [.command, .shift])
      app.typeText(URL(fileURLWithPath: socket).deletingLastPathComponent().path)
      app.typeKey(.return, modifierFlags: [])
      let open = app.buttons["OKButton"]
      XCTAssertTrue(open.waitForExistence(timeout: 5))
      press(open)
      let connect = app.buttons["connectionConnect"]
      XCTAssertTrue(connect.waitForExistence(timeout: 5))
      press(connect)
      let trust = app.buttons["trustHostKey"]
      let trustVisible = trust.waitForExistence(timeout: 10)
      if !trustVisible {
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "phase8-agent-before-trust"
        tree.lifetime = .keepAlways
        add(tree)
        capture("phase8-agent-before-trust")
      }
      XCTAssertTrue(trustVisible)
      press(trust)
      let status = app.descendants(matching: .any)["connectionStatus"].firstMatch
      let connected = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "label == %@ OR value == %@", "已连接", "已连接"), object: status)
      let result = XCTWaiter.wait(for: [connected], timeout: 15)
      capture("phase8-agent-authorized")
      if result != .completed {
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "phase8-agent-diagnostics"
        tree.lifetime = .keepAlways
        add(tree)
      }
      XCTAssertEqual(result, .completed)
      app.terminate()
    }

    func testRealSSHConnectionFormAndScreenshots() throws {
      guard let path = ProcessInfo.processInfo.environment["CONNDOCK_UI_SSH_CONFIGURATION"] else {
        throw XCTSkip("Run scripts/test-local-ssh.sh --apple-only with the UI SSH method")
      }
      let url = URL(fileURLWithPath: path)
      let configuration = try JSONDecoder().decode(
        SSHUIConfiguration.self, from: Data(contentsOf: url))
      let phase = configuration.phase ?? "phase2"
      // Xcode's UI runner can read external files but cannot delete them.
      // This input contains only paths/metadata; its owning script removes it
      // after the run. Private-key bytes are imported through NSOpenPanel.
      // This opt-in UI fixture may only operate on the isolated loopback sshd.
      guard configuration.host == "127.0.0.1", configuration.port > 0,
        FileManager.default.fileExists(atPath: configuration.privateKeyPath),
        FileManager.default.fileExists(atPath: configuration.workingDirectory)
      else { throw SSHUIError.invalidConfiguration }
      launch(reset: true, placeOnPrimaryDisplay: false)
      openSettings(chinese: true)
      if phase == "phase3" {
        guard let directory = configuration.exportDirectoryPath else {
          throw SSHUIError.invalidConfiguration
        }
        // Toolbar downloads use the saved destination. Keep them inside this fixture.
        press(app.buttons["settings.chooseDownloadFolder"])
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(directory)
        app.typeKey(.return, modifierFlags: [])
        let chooseFolder = app.buttons["OKButton"]
        XCTAssertTrue(chooseFolder.waitForExistence(timeout: 5))
        press(chooseFolder)
        XCTAssertTrue(app.buttons["settings.resetDownloadFolder"].waitForExistence(timeout: 5))
        let suffix = URL(fileURLWithPath: directory).pathComponents.suffix(2).joined(separator: "/")
        XCTAssertTrue(visibleText(suffix).waitForExistence(timeout: 5))
      }
      choose("appearancePicker", "浅色")
      closeSettings(chinese: true)
      openDesktopCreationItem()
      for (identifier, value) in [
        ("connectionName", "OpenSSH UI Validation"), ("connectionHost", configuration.host),
        ("connectionPort", String(configuration.port)),
        ("connectionUsername", configuration.username),
      ] {
        let field = app.textFields[identifier]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        press(field)
        field.typeKey("a", modifierFlags: .command)
        field.typeText(value)
      }
      press(app.popUpButtons["connectionAuthentication"])
      press(app.menuItems["SSH 密钥"])
      press(app.buttons["importPrivateKey"])
      app.typeKey("g", modifierFlags: [.command, .shift])
      app.typeText(configuration.privateKeyPath)
      app.typeKey(.return, modifierFlags: [])
      let open = app.buttons["OKButton"]
      XCTAssertTrue(open.waitForExistence(timeout: 5))
      press(open)
      let connect = app.buttons["connectionConnect"]
      XCTAssertTrue(connect.waitForExistence(timeout: 5))
      let imported = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in !open.exists && connect.isEnabled }, object: nil)
      let importResult = XCTWaiter.wait(for: [imported], timeout: 10)
      if importResult != .completed {
        let importError = app.descendants(matching: .any)["connectionError"].firstMatch
        let diagnostic = XCTAttachment(
          string:
            "panelOpen=\(open.exists), connectEnabled=\(connect.isEnabled), "
            + "host=\(app.textFields["connectionHost"].value ?? ""), "
            + "port=\(app.textFields["connectionPort"].value ?? ""), "
            + "username=\(app.textFields["connectionUsername"].value ?? ""), "
            + "importError=\(importError.exists ? importError.label : "none")")
        diagnostic.name = "PrivateKeyImport-State"
        diagnostic.lifetime = .keepAlways
        add(diagnostic)
      }
      XCTAssertEqual(importResult, .completed)
      capture("\(phase)-zh-light-key-form")
      press(connect)
      let fingerprint = app.descendants(matching: .any)["hostKeyFingerprint"].firstMatch
      XCTAssertTrue(fingerprint.waitForExistence(timeout: 10))
      XCTAssertTrue(
        fingerprint.label.contains(configuration.fingerprint)
          || (fingerprint.value as? String)?.contains(configuration.fingerprint) == true,
        "Trust must match the independently generated OpenSSH host key")
      capture("\(phase)-zh-light-host-trust")
      press(app.buttons["trustHostKey"])
      XCTAssertTrue(app.buttons["terminalDisconnect"].waitForExistence(timeout: 10))
      sendSSHUICommand(configuration: configuration, scheme: "light", marker: "ui-light-ready")
      press(app.buttons["monitor.showOverview"])
      press(app.buttons["monitor.expandOverview"])
      XCTAssertTrue(visibleText("未启动").waitForExistence(timeout: 5))
      capture("monitor-connected-idle")
      if phase == "phase2", configuration.expectLinux == true {
        validateOverviewSampling(startFromOverview: true)
      }
      app.typeKey("w", modifierFlags: .command)
      XCTAssertTrue(app.buttons["terminalDisconnect"].waitForExistence(timeout: 5))
      XCTAssertFalse(app.descendants(matching: .any)["layout.resizeFiles"].firstMatch.exists)
      XCTAssertFalse(app.descendants(matching: .any)["layout.resizeInspector"].firstMatch.exists)
      if phase == "phase3" { try validateRemoteServicesUI(configuration) }
      capture("\(phase)-zh-light-ssh-ui")
      if phase == "phase2", configuration.expectLinux == true {
        validateLiveWorkspaceLayout()
      }
      openSettings(chinese: true)
      choose("languagePicker", "English")
      choose("appearancePicker", "Dark")
      closeSettings(chinese: false)
      XCTAssertTrue(app.buttons["terminalDisconnect"].waitForExistence(timeout: 5))
      sendSSHUICommand(
        configuration: configuration, scheme: "dark", marker: "ui-dark-ready", usingCommandBar: true
      )
      capture("\(phase)-en-dark-ssh-ui")
      let command = app.textFields["terminalCommandInput"]
      press(command)
      command.typeText("exit")
      command.typeKey(.return, modifierFlags: [])
      let reconnect = app.buttons["terminalReconnect"]
      XCTAssertTrue(reconnect.waitForExistence(timeout: 10))
      XCTAssertFalse(command.exists)
      press(reconnect)
      XCTAssertTrue(app.buttons["terminalDisconnect"].waitForExistence(timeout: 10))
      sendSSHUICommand(
        configuration: configuration, scheme: "dark", marker: "ui-reconnected-ready",
        usingCommandBar: true)
      press(app.buttons["terminalDisconnect"])
      let confirm = app.sheets.buttons["Disconnect"]
      XCTAssertTrue(confirm.waitForExistence(timeout: 5))
      press(confirm)
      XCTAssertTrue(visibleText("Disconnected").waitForExistence(timeout: 10))
    }

    private func validateLiveWorkspaceLayout() {
      let files = app.descendants(matching: .any)["layout.resizeFiles"].firstMatch
      let inspector = app.descendants(matching: .any)["layout.resizeInspector"].firstMatch
      press(app.buttons["sftp.togglePanel"])
      XCTAssertTrue(files.waitForExistence(timeout: 5))
      XCTAssertTrue(
        app.descendants(matching: .any)["sftp.entry.ConnDock-Test"].firstMatch
          .waitForExistence(timeout: 10))
      capture("workspace-live-files")
      press(app.buttons["layout.toggleRightPanel"])
      XCTAssertTrue(inspector.waitForExistence(timeout: 5))
      XCTAssertTrue(app.buttons["monitor.togglePause"].waitForExistence(timeout: 5))
      press(app.buttons["sftp.togglePanel"])
      XCTAssertTrue(files.waitForNonExistence(timeout: 5))
      capture("workspace-live-inspector")
      press(app.buttons["layout.toggleRightPanel"])
      XCTAssertTrue(inspector.waitForNonExistence(timeout: 5))

      app.typeKey("d", modifierFlags: .command)
      let panes = app.buttons.matching(
        NSPredicate(format: "identifier BEGINSWITH 'terminalPaneFocus.'"))
      XCTAssertTrue(panes.firstMatch.waitForExistence(timeout: 5))
      XCTAssertEqual(panes.count, 2)
      press(panes.element(boundBy: 0))
      XCTAssertTrue(panes.element(boundBy: 0).isSelected)
      app.typeKey(.return, modifierFlags: [.command, .shift])
      waitForUI { panes.count == 1 && self.app.buttons["terminalDisconnect"].exists }
      press(app.buttons["terminal.zoomPane"])
      waitForUI { panes.count == 2 }
      press(panes.element(boundBy: 1))
      XCTAssertTrue(panes.element(boundBy: 1).isSelected)
      app.typeKey("w", modifierFlags: .command)
      XCTAssertTrue(panes.firstMatch.waitForNonExistence(timeout: 5))
      XCTAssertTrue(app.buttons["terminalDisconnect"].exists)
      XCTAssertFalse(files.exists)
      XCTAssertFalse(inspector.exists)
    }

    private func validateOverviewSampling(startFromOverview: Bool) {
      let toggle = app.buttons.matching(
        NSPredicate(format: "identifier BEGINSWITH 'monitor.overviewToggle.'")
      ).firstMatch
      XCTAssertTrue(toggle.waitForExistence(timeout: 5))
      if startFromOverview {
        let start = app.buttons["monitor.startSelected"]
        XCTAssertFalse(start.isEnabled)
        press(app.buttons["monitor.selectAll"])
        XCTAssertTrue(start.isEnabled)
        XCTAssertTrue(visibleText("未启动").exists)
        press(start)
      }
      XCTAssertTrue(visibleText("峰值").waitForExistence(timeout: 15))
      capture("monitor-overview-live")
      press(startFromOverview ? app.buttons["monitor.pauseSelected"] : toggle)
      XCTAssertTrue(visibleText("已暂停更新").waitForExistence(timeout: 5))
      press(toggle)
      XCTAssertTrue(visibleText("峰值").waitForExistence(timeout: 15))
    }

    private func validateRemoteServicesUI(_ configuration: SSHUIConfiguration) throws {
      guard let sourcePath = configuration.uploadFilePath,
        let exportDirectory = configuration.exportDirectoryPath
      else {
        throw SSHUIError.invalidConfiguration
      }
      press(app.buttons["sftp.togglePanel"])
      let divider = app.descendants(matching: .any)["layout.resizeFiles"].firstMatch
      XCTAssertTrue(divider.waitForExistence(timeout: 5))
      let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      start.click(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -90)))
      let link = app.descendants(matching: .any)["sftp.entry.ConnDock-Test"].firstMatch
      XCTAssertTrue(link.waitForExistence(timeout: 10))
      link.doubleClick()
      let currentPath = app.descendants(matching: .any)["sftp.currentPath"].firstMatch
      waitForUI {
        currentPath.exists
          && (currentPath.label == configuration.workingDirectory
            || (currentPath.value as? String) == configuration.workingDirectory)
      }
      press(app.buttons["sftp.editPath"])
      let pathField = app.textFields["sftp.pathField"]
      XCTAssertTrue(pathField.waitForExistence(timeout: 5))
      pathField.click()
      app.typeKey("a", modifierFlags: .command)
      pathField.typeText("missing-\(UUID().uuidString)")
      press(app.buttons["sftp.pathSubmit"])
      XCTAssertTrue(
        app.descendants(matching: .any)["sftp.error"].firstMatch.waitForExistence(timeout: 5))
      XCTAssertEqual(
        currentPath.value as? String ?? currentPath.label, configuration.workingDirectory)
      press(app.buttons["sftp.editPath"])
      pathField.click()
      app.typeKey("a", modifierFlags: .command)
      pathField.typeText(".")
      app.typeKey(.return, modifierFlags: [])
      let createDirectory = app.buttons["sftp.newDirectory"]
      waitForUI { !pathField.exists && createDirectory.isEnabled }
      press(app.buttons["sftp.filterToggle"])
      let filter = app.textFields["sftp.filterField"]
      XCTAssertTrue(filter.waitForExistence(timeout: 5))
      press(filter)
      filter.typeText("readme")
      XCTAssertTrue(app.descendants(matching: .any)["sftp.entry.README.txt"].firstMatch.exists)
      XCTAssertFalse(link.exists)
      press(app.buttons["sftp.filterToggle"])
      XCTAssertTrue(link.waitForExistence(timeout: 5))
      let readme = app.descendants(matching: .any)["sftp.entry.README.txt"].firstMatch
      press(readme)
      // Single-click selection can settle after the double-click gesture.
      // Wait for the actual list state before sending the next command.
      waitForUI { readme.isSelected && !link.isSelected }
      app.typeKey("a", modifierFlags: .command)
      let clearSelection = app.buttons["sftp.clearSelection"]
      waitForUI { clearSelection.exists && readme.isSelected && link.isSelected }
      capture("phase3-sftp-multi-selection")
      press(clearSelection)
      XCTAssertTrue(clearSelection.waitForNonExistence(timeout: 3))
      readme.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        .click(
          forDuration: 0.12,
          thenDragTo: link.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)))
      waitForUI { clearSelection.exists && readme.isSelected && link.isSelected }
      let list = app.scrollViews["sftp.directoryList"].firstMatch
      XCTAssertTrue(list.waitForExistence(timeout: 3))
      list.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.94)).click()
      waitForUI { !clearSelection.exists && !readme.isSelected && !link.isSelected }
      press(app.buttons["layout.toggleRightPanel"])
      let startMonitor = app.buttons["monitor.start"]
      XCTAssertTrue(startMonitor.waitForExistence(timeout: 5))
      press(startMonitor)
      if configuration.expectLinux != false {
        XCTAssertTrue(
          app.descendants(matching: .any)["monitor.value.cpu"].firstMatch.waitForExistence(
            timeout: 15))
        press(app.buttons["monitor.inspectorOverview"])
        press(app.buttons["monitor.expandOverview"])
        validateOverviewSampling(startFromOverview: false)
        let sessionRow = app.buttons.matching(
          NSPredicate(format: "identifier BEGINSWITH 'monitor.openSession.'")
        ).firstMatch
        press(sessionRow)
        XCTAssertTrue(divider.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["monitor.togglePause"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["terminalDisconnect"].exists)
      } else {
        XCTAssertTrue(
          app.descendants(matching: .any)["monitor.error"].firstMatch.waitForExistence(timeout: 15))
      }
      press(app.buttons["sftp.newDirectory"])
      let name = app.textFields["sftp.nameField"]
      XCTAssertTrue(name.waitForExistence(timeout: 5))
      name.typeText("UI-目录验收")
      XCTAssertEqual(name.value as? String, "UI-目录验收")
      capture("phase3-zh-light-directory-form")
      press(app.buttons["保存"])
      let remoteFolder = URL(fileURLWithPath: configuration.workingDirectory)
        .appendingPathComponent("UI-目录验收")
      waitForUI { FileManager.default.fileExists(atPath: remoteFolder.path) }
      press(app.buttons["sftp.upload"])
      app.typeKey("g", modifierFlags: [.command, .shift])
      app.typeText(sourcePath)
      app.typeKey(.return, modifierFlags: [])
      let open = app.buttons["OKButton"]
      XCTAssertTrue(open.waitForExistence(timeout: 5))
      press(open)
      let nameOnServer = URL(fileURLWithPath: sourcePath).lastPathComponent
      let uploaded = app.descendants(matching: .any)["sftp.entry.\(nameOnServer)"].firstMatch
      XCTAssertTrue(uploaded.waitForExistence(timeout: 15))
      XCTAssertTrue(app.buttons["sftp.showTransfers"].exists)
      // Delete only the disposable fixture's upload, then re-create it by a real
      // Finder drag. This verifies file URL delivery and sandbox access together.
      uploaded.rightClick()
      press(app.menuItems["删除"].firstMatch)
      let deleteUpload = app.windows.descendants(matching: .button).matching(
        NSPredicate(format: "label == %@", "删除")
      ).firstMatch
      XCTAssertTrue(deleteUpload.waitForExistence(timeout: 5))
      press(deleteUpload)
      let remoteUpload = URL(fileURLWithPath: configuration.workingDirectory)
        .appendingPathComponent(nameOnServer)
      waitForUI { !FileManager.default.fileExists(atPath: remoteUpload.path) }
      try dragFileFromFinder(URL(fileURLWithPath: sourcePath))
      XCTAssertTrue(uploaded.waitForExistence(timeout: 15))
      XCTAssertEqual(
        try Data(contentsOf: remoteUpload), try Data(contentsOf: URL(fileURLWithPath: sourcePath)))
      capture("sftp-zh-light-drop-upload")
      press(uploaded)
      press(app.buttons["sftp.download"])
      XCTAssertTrue(app.buttons["sftp.showTransfers"].waitForExistence(timeout: 5))
      press(app.buttons["sftp.tab.transfers"])
      let exported = URL(fileURLWithPath: exportDirectory).appendingPathComponent(nameOnServer)
      waitForUI { FileManager.default.fileExists(atPath: exported.path) }
      XCTAssertTrue(app.buttons["sftp.revealInFinder"].waitForExistence(timeout: 5))
      XCTAssertFalse(visibleText("待保存").exists)
      XCTAssertEqual(
        try Data(contentsOf: exported), try Data(contentsOf: URL(fileURLWithPath: sourcePath)))
      capture("sftp-zh-light-transfers")
      let reveal = app.buttons["sftp.revealInFinder"]
      if reveal.frame.maxX - app.buttons["sftp.tab.files"].frame.minX >= 620 {
        let completed = app.staticTexts.matching(identifier: "sftp.transfer.completed")
          .allElementsBoundByIndex
        XCTAssertEqual(completed.count, 3)
        let rightEdge = try XCTUnwrap(completed.first).frame.maxX
        for status in completed.dropFirst() {
          XCTAssertEqual(status.frame.maxX, rightEdge, accuracy: 1)
        }
      }
      let toggleCompleted = app.buttons["sftp.toggleCompleted"]
      press(toggleCompleted)
      waitForUI { !reveal.exists }
      press(toggleCompleted)
      waitForUI { reveal.exists }
      press(app.buttons["sftp.tab.files"])
      let folder = app.descendants(matching: .any)["sftp.entry.UI-目录验收"].firstMatch
      XCTAssertTrue(folder.waitForExistence(timeout: 5))
      folder.rightClick()
      press(app.menuItems["删除"].firstMatch)
      // Touch Bar mirrors may share the title but cannot receive mouse events.
      let deleteConfirmation = app.windows.descendants(matching: .button).matching(
        NSPredicate(format: "label == %@", "删除")
      ).firstMatch
      XCTAssertTrue(deleteConfirmation.waitForExistence(timeout: 5))
      press(deleteConfirmation)
      waitForUI { !FileManager.default.fileExists(atPath: remoteFolder.path) }
    }

    private func dragFileFromFinder(_ url: URL) throws {
      let workspace = app.windows["workspace"]
      let originalX = workspace.frame.minX
      let blank = CGVector(dx: 0.68, dy: 0.01)
      if let screen = NSScreen.screens.first {
        let title = workspace.coordinate(withNormalizedOffset: blank)
        let left = screen.visibleFrame.minX + 12
        title.click(
          forDuration: 0.1, thenDragTo: title.withOffset(CGVector(dx: left - originalX, dy: 0)))
      }
      defer {
        app.activate()
        let title = workspace.coordinate(withNormalizedOffset: blank)
        let dx = originalX - workspace.frame.minX
        title.click(forDuration: 0.1, thenDragTo: title.withOffset(CGVector(dx: dx, dy: 0)))
      }
      NSWorkspace.shared.activateFileViewerSelecting([url])
      let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
      finder.activate()
      let window = finder.windows.firstMatch
      XCTAssertTrue(window.waitForExistence(timeout: 5))
      if let screen = NSScreen.screens.first {
        let title = window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.01))
        let right = screen.frame.maxX - window.frame.width - 10
        title.click(
          forDuration: 0.1,
          thenDragTo: title.withOffset(CGVector(dx: right - window.frame.minX, dy: 0)))
      }
      let file = window.descendants(matching: .any).matching(
        NSPredicate(
          format: "label == %@ OR value == %@ OR label == %@ OR value == %@",
          url.lastPathComponent, url.lastPathComponent,
          url.deletingPathExtension().lastPathComponent,
          url.deletingPathExtension().lastPathComponent)
      ).firstMatch
      XCTAssertTrue(file.waitForExistence(timeout: 5))
      let target = app.descendants(matching: .any)["sftp.directoryList"].firstMatch
      XCTAssertTrue(target.exists)
      let destination = target.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.8))
      // A wide Finder sidebar can cover the SFTP list and intercept the drop.
      guard target.frame.contains(destination.screenPoint),
        !window.frame.contains(destination.screenPoint)
      else { return XCTFail("Finder obscures the SFTP drop target") }
      file.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click(
        forDuration: 0.2, thenDragTo: destination)
    }

    private func waitForUI(_ condition: @escaping () -> Bool) {
      let expectation = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in condition() }, object: nil)
      let result = XCTWaiter.wait(for: [expectation], timeout: 15)
      if result != .completed {
        let snapshot = XCTAttachment(string: app.debugDescription)
        snapshot.name = "RemoteServices-AX-Diagnostic"
        snapshot.lifetime = .keepAlways
        add(snapshot)
        capture("phase3-diagnostic")
      }
      XCTAssertEqual(result, .completed)
    }

    private func sendSSHUICommand(
      configuration: SSHUIConfiguration, scheme: String, marker: String,
      usingCommandBar: Bool = false
    ) {
      // SwiftUI folds the native view into the canvas and supplies its final AX identifier.
      let canvas = app.textViews["terminalCanvas.\(scheme)"]
      XCTAssertTrue(canvas.waitForExistence(timeout: 5))
      XCTAssertTrue(canvas.isEnabled)
      let directory = configuration.workingDirectory.replacingOccurrences(of: "'", with: "'\\''")
      // The marker is written by the remote shell on the loopback SSH service,
      // proving that keyboard input traversed the actual UI/PTY/network path.
      let input =
        "stty -echo; cd '\(directory)'; printf '\\033[32mConnDock \\344\\270\\255\\346\\226\\207 \\360\\237\\231\\202\\033[0m\\n'; pwd; ls -la; touch '\(marker)'"
      if usingCommandBar {
        let command = app.textFields["terminalCommandInput"]
        if !command.exists { app.typeKey("j", modifierFlags: [.command, .shift]) }
        XCTAssertTrue(command.waitForExistence(timeout: 5))
        press(command)
        command.typeText(input)
        press(app.buttons["terminalCommandSend"])
      } else {
        press(canvas)
        app.typeText(input + "\n")
      }
      let markerPath = URL(fileURLWithPath: configuration.workingDirectory).appendingPathComponent(
        marker
      ).path
      let executed = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          FileManager.default.fileExists(atPath: markerPath)
        }, object: nil)
      XCTAssertEqual(XCTWaiter.wait(for: [executed], timeout: 10), .completed)
      if usingCommandBar {
        let command = app.textFields["terminalCommandInput"]
        press(command)
        command.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue((command.value as? String)?.contains(marker) == true)
        command.typeKey(.downArrow, modifierFlags: [])
        XCTAssertFalse((command.value as? String)?.contains(marker) == true)
        command.typeKey(.upArrow, modifierFlags: [])
        command.typeText("x")
        XCTAssertEqual(command.value as? String, input + "x")
        command.typeKey("a", modifierFlags: .command)
        command.typeKey(.delete, modifierFlags: [])
        press(app.buttons["terminalCommandHistory"])
        let clear = app.buttons["Clear History"]
        XCTAssertTrue(clear.waitForExistence(timeout: 3))
        press(clear)
        XCTAssertTrue(visibleText("No commands sent in this session").waitForExistence(timeout: 3))
        app.typeKey(.escape, modifierFlags: [])
      }
    }

    private enum SSHUIError: Error { case invalidConfiguration }

    func testEnglishNewConnectionFitsNarrowSidebar() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      openSettings(chinese: true)
      choose("languagePicker", "English")
      closeSettings(chinese: false)

      let divider = app.descendants(matching: .any)["layout.resizeSidebar"].firstMatch
      XCTAssertTrue(divider.waitForExistence(timeout: 5))
      let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      start.click(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -40, dy: 0)))
      XCTAssertEqual(divider.value as? String, "200")

      let search = app.textFields["hostSearch"]
      XCTAssertEqual(search.placeholderValue, "Search")
      XCTAssertLessThanOrEqual(sidebarCreateMenu.frame.width, 36)
      XCTAssertTrue(app.buttons["openSettings"].isHittable)
      XCTAssertFalse(app.buttons["sidebarFavorites"].exists)
      XCTAssertFalse(app.buttons["filter.recent"].exists)
      capture("en-narrow-sidebar")
      openDesktopCreationItem(expectedTitle: "New Connection")
      XCTAssertTrue(app.textFields["connectionHost"].waitForExistence(timeout: 5))
    }

    func testSidebarSearchAndCreationShortcuts() {
      launch(reset: true)
      let list = app.scrollViews["savedHostList"]
      XCTAssertTrue(list.waitForExistence(timeout: 5))
      list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)).rightClick()
      let newGroup = app.menuItems["新建分组"]
      XCTAssertTrue(newGroup.waitForExistence(timeout: 5))
      XCTAssertTrue(app.menuItems["新建连接"].exists)
      newGroup.click()
      XCTAssertTrue(app.textFields["groupName"].waitForExistence(timeout: 5))
      press(app.buttons["取消"])

      let toggle = app.buttons["toggleSidebar"]
      press(toggle)
      let search = app.textFields["hostSearch"]
      XCTAssertFalse(search.exists)
      app.typeKey("k", modifierFlags: .command)
      XCTAssertTrue(search.waitForExistence(timeout: 5))
      app.typeText("fixture")
      XCTAssertEqual(search.value as? String, "fixture")
      let reset = app.links["sidebarResetFilter"]
      XCTAssertTrue(reset.waitForExistence(timeout: 3))
      press(reset)
      XCTAssertTrue(reset.waitForNonExistence(timeout: 3))
      XCTAssertEqual(search.value as? String, "")
      app.typeKey("n", modifierFlags: .command)
      XCTAssertTrue(app.textFields["connectionHost"].waitForExistence(timeout: 5))
    }

    func testCrowdedTabStripCanRevealFirstTabFromPicker() {
      launch(reset: true)
      let window = app.windows["workspace"]
      XCTAssertTrue(window.waitForExistence(timeout: 5))
      let count = Int(window.frame.width / 104) + 1
      press(app.buttons["newTerminalTab"])
      for _ in 1..<count { app.typeKey("t", modifierFlags: .command) }
      let last = app.buttons["terminalTab.\(count)"]
      XCTAssertTrue(last.waitForExistence(timeout: 5))
      XCTAssertTrue(last.isSelected)
      let picker = app.buttons["terminalTabList"]
      XCTAssertTrue(picker.isHittable)
      capture("crowded-tabs")
      press(picker)
      let search = app.textFields["terminalTabSearch"]
      XCTAssertTrue(search.waitForExistence(timeout: 5))
      press(search)
      // Exercise the empty state without switching the system input source
      // while the transient popover owns keyboard focus.
      search.typeText("no-match")
      XCTAssertEqual(search.value as? String, "no-match")
      XCTAssertEqual(app.state, .runningForeground)
      search.typeKey(.escape, modifierFlags: [])
      XCTAssertEqual(search.value as? String, "")
      // The selection is the last tab. Down wraps to the offscreen first tab.
      search.typeKey(.downArrow, modifierFlags: [])
      search.typeKey(.return, modifierFlags: [])
      XCTAssertTrue(search.waitForNonExistence(timeout: 3))
      let first = app.buttons["terminalTab.0"]
      waitForUI { first.isSelected && first.isHittable }
      // Hold at the right edge until a previously hidden tab is revealed.
      let moving = app.buttons["terminalTab.1"]
      XCTAssertFalse(last.isHittable)
      let origin = window.frame.origin
      moving.hover()
      let edge = picker.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
        .withOffset(CGVector(dx: -14, dy: 0))
      moving.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        .click(forDuration: 0.2, thenDragTo: edge, withVelocity: .fast, thenHoldForDuration: 2.1)
      XCTAssertEqual(window.frame.origin, origin)
      waitForUI { last.isHittable && moving.frame.midX > last.frame.midX }
      XCTAssertTrue(first.isSelected)
      let blank = window.coordinate(withNormalizedOffset: .zero)
        .withOffset(CGVector(dx: 180, dy: 16))
      blank.click(forDuration: 0.1, thenDragTo: blank.withOffset(CGVector(dx: -32, dy: 0)))
      XCTAssertLessThan(window.frame.minX, origin.x - 15)
    }

    func testQuickConnectMovesBetweenTabsWithKeyboard() {
      launch(reset: true)
      let add = app.buttons["newTerminalTab"]
      XCTAssertTrue(add.waitForExistence(timeout: 5))
      press(add)
      press(add)
      app.typeKey("p", modifierFlags: .command)
      let field = app.textFields["quickConnectField"]
      XCTAssertTrue(field.waitForExistence(timeout: 5))
      press(field)
      field.typeKey(.pageDown, modifierFlags: [])
      field.typeKey(.upArrow, modifierFlags: [])
      field.typeKey(.return, modifierFlags: [])
      waitForUI { !field.exists && self.app.buttons["terminalTab.1"].isSelected }
    }

    func testBulkCloseAndQuickConnectFromEmptyTabStrip() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      let add = app.buttons["newTerminalTab"]
      XCTAssertTrue(add.waitForExistence(timeout: 5))
      let empty = add.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(
        CGVector(dx: 48, dy: 0))
      empty.doubleClick()
      let quick = app.textFields["quickConnectField"]
      XCTAssertTrue(quick.waitForExistence(timeout: 4))
      app.typeKey(.escape, modifierFlags: [])
      XCTAssertTrue(quick.waitForNonExistence(timeout: 4))
      press(add)
      press(add)
      let first = app.buttons["terminalTab.1"]
      let second = app.buttons["terminalTab.2"]
      XCTAssertTrue(second.waitForExistence(timeout: 5))
      first.rightClick()
      let close = app.menuItems["关闭右侧标签页"]
      XCTAssertTrue(close.waitForExistence(timeout: 5))
      close.click()
      let confirm = app.buttons["terminal.confirmBulkClose"]
      XCTAssertTrue(confirm.waitForExistence(timeout: 5))
      press(confirm)
      waitForUI { !second.exists && first.isSelected }
    }

    func testTabDragReordersBothWaysAndCancelsOutsideStrip() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      let add = app.buttons["newTerminalTab"]
      XCTAssertTrue(add.waitForExistence(timeout: 5))
      press(add)
      press(add)
      let first = app.buttons["terminalTab.1"]
      let second = app.buttons["terminalTab.2"]
      XCTAssertTrue(second.waitForExistence(timeout: 5))
      XCTAssertLessThan(first.frame.midX, second.frame.midX)
      let center = CGVector(dx: 0.5, dy: 0.5)
      let from = first.coordinate(withNormalizedOffset: center)
      let to = second.coordinate(withNormalizedOffset: center)
      let window = app.windows["workspace"]
      let origin = window.frame.origin
      from.click(forDuration: 0.2, thenDragTo: to.withOffset(CGVector(dx: 22, dy: 0)))
      XCTAssertEqual(window.frame.origin, origin)
      waitForUI { first.frame.midX > second.frame.midX }
      XCTAssertTrue(second.isSelected)
      first.coordinate(withNormalizedOffset: center).click(
        forDuration: 0.2,
        thenDragTo: second.coordinate(withNormalizedOffset: center)
          .withOffset(CGVector(dx: -14, dy: 0)))
      waitForUI { first.frame.midX < second.frame.midX }
      first.coordinate(withNormalizedOffset: center).click(
        forDuration: 0.2,
        thenDragTo: second.coordinate(withNormalizedOffset: center)
          .withOffset(CGVector(dx: 25, dy: 85)))
      XCTAssertLessThan(first.frame.midX, second.frame.midX)
      XCTAssertTrue(second.isSelected)
      press(first)
      XCTAssertTrue(first.isSelected)
      XCTAssertEqual(window.frame.origin, origin)

      // The empty part of the title bar must still move the window after a cancelled drag.
      let blank = CGVector(dx: 0.70, dy: 0.01)
      let title = window.coordinate(withNormalizedOffset: blank)
      title.click(forDuration: 0.1, thenDragTo: title.withOffset(CGVector(dx: -36, dy: 0)))
      let offset = origin.x - window.frame.minX
      XCTAssertGreaterThan(offset, 15)
      let moved = window.coordinate(withNormalizedOffset: blank)
      moved.click(forDuration: 0.1, thenDragTo: moved.withOffset(CGVector(dx: offset, dy: 0)))
    }

    func testSavedHostDragBetweenGroupAndUngrouped() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      openNewGroup(chinese: true)
      let name = app.textFields["groupName"]
      XCTAssertTrue(name.waitForExistence(timeout: 5))
      press(name)
      name.typeText("Drag Group")
      press(app.buttons["groupSave"])
      openDesktopCreationItem()
      for (key, value) in [("connectionHost", "drag.invalid"), ("connectionUsername", "fixture")] {
        let field = app.textFields[key]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        press(field)
        field.typeText(value)
      }
      press(app.buttons["connectionSave"])
      let host = app.buttons.matching(
        NSPredicate(format: "identifier BEGINSWITH %@", "savedHost.")
      ).firstMatch
      let group = app.buttons["Drag Group"]
      let tray = app.descendants(matching: .any)["sidebarUngrouped"].firstMatch
      XCTAssertTrue(host.waitForExistence(timeout: 5))
      XCTAssertTrue(tray.waitForExistence(timeout: 5))
      XCTAssertGreaterThan(host.frame.midY, tray.frame.midY)
      let center = CGVector(dx: 0.5, dy: 0.5)
      host.coordinate(withNormalizedOffset: center).click(
        forDuration: 0.2, thenDragTo: group.coordinate(withNormalizedOffset: center))
      waitForUI { host.frame.midY < tray.frame.midY }
      press(group)
      XCTAssertTrue(host.waitForNonExistence(timeout: 3))
      press(group)
      XCTAssertTrue(host.waitForExistence(timeout: 3))
      host.coordinate(withNormalizedOffset: center).click(
        forDuration: 0.2, thenDragTo: tray.coordinate(withNormalizedOffset: center))
      waitForUI { host.frame.midY > tray.frame.midY }
    }

    func testStartAndOverviewPreserveCollapsedAndExpandedPanels() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      let search = app.textFields["start.search"]
      XCTAssertTrue(search.waitForExistence(timeout: 5))
      let inspector = app.descendants(matching: .any)["layout.resizeInspector"].firstMatch
      let files = app.descendants(matching: .any)["layout.resizeFiles"].firstMatch
      XCTAssertFalse(inspector.exists)
      XCTAssertFalse(files.exists)
      capture("workspace-start")
      press(app.buttons["monitor.showOverview"])
      XCTAssertTrue(app.buttons["monitor.goToStart"].waitForExistence(timeout: 5))
      XCTAssertTrue(search.exists)
      XCTAssertTrue(inspector.exists)
      XCTAssertTrue(app.buttons["sftp.togglePanel"].exists)
      XCTAssertTrue(app.buttons["layout.toggleRightPanel"].isEnabled)
      capture("workspace-overview")
      press(app.buttons["monitor.goToStart"])
      XCTAssertTrue(search.waitForExistence(timeout: 5))
      XCTAssertFalse(inspector.exists)
      XCTAssertFalse(files.exists)
      XCTAssertTrue(app.buttons["layout.toggleRightPanel"].isEnabled)
      press(app.buttons["layout.toggleRightPanel"])
      capture("workspace-inspector")
      XCTAssertTrue(inspector.waitForExistence(timeout: 5))
      press(app.buttons["sftp.togglePanel"])
      XCTAssertTrue(files.waitForExistence(timeout: 5))
      capture("workspace-expanded")
      press(app.buttons["monitor.inspectorOverview"])
      XCTAssertTrue(app.buttons["monitor.goToStart"].waitForExistence(timeout: 5))
      XCTAssertTrue(inspector.exists)
      XCTAssertTrue(files.exists)
      press(app.buttons["monitor.expandOverview"])
      XCTAssertTrue(inspector.waitForNonExistence(timeout: 5))
      XCTAssertFalse(files.exists)
      app.typeKey("w", modifierFlags: .command)
      XCTAssertTrue(app.windows["workspace"].exists)
      XCTAssertTrue(search.waitForExistence(timeout: 5))
      XCTAssertTrue(inspector.waitForExistence(timeout: 5))
      XCTAssertTrue(files.waitForExistence(timeout: 5))
      press(app.buttons["layout.focusMode"])
      XCTAssertTrue(inspector.waitForNonExistence(timeout: 3))
      XCTAssertTrue(files.waitForNonExistence(timeout: 3))
      press(app.buttons["layout.focusMode"])
      XCTAssertTrue(inspector.waitForExistence(timeout: 5))
      XCTAssertTrue(files.waitForExistence(timeout: 5))
    }

    func testJumpServerQuickConnectWithoutNetwork() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      let search = app.textFields["start.search"]
      XCTAssertTrue(search.waitForExistence(timeout: 5))
      press(search)
      search.typeText("alice@root@db.internal@jump.invalid")
      search.typeKey(.return, modifierFlags: [])
      XCTAssertTrue(app.textFields["connectionHost"].waitForExistence(timeout: 5))
      XCTAssertEqual(app.textFields["connectionHost"].value as? String, "jump.invalid")
      XCTAssertEqual(app.textFields["connectionPort"].value as? String, "2222")
      XCTAssertEqual(
        app.textFields["connectionUsername"].value as? String, "alice@root@db.internal")
      XCTAssertFalse(app.buttons["terminalDisconnect"].exists)
      press(app.buttons["connectionClose"])
    }

    func testJumpServerSharedAssetsWithoutNetwork() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      openDesktopCreationItem()
      let mode = app.radioButtons["JumpServer"].firstMatch
      XCTAssertTrue(mode.waitForExistence(timeout: 5))
      press(mode)
      XCTAssertEqual(app.textFields["connectionPort"].value as? String, "2222")
      for (identifier, value) in [
        ("connectionName", "Gateway"), ("connectionHost", "gateway.invalid"),
        ("connectionUsername", "tester"),
      ] {
        let field = app.textFields[identifier]
        press(field)
        field.typeText(value)
      }
      press(app.buttons["connectionSave"])
      let host = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "savedHost."))
        .firstMatch
      XCTAssertTrue(host.waitForExistence(timeout: 5))
      host.rightClick()
      app.menuItems["JumpServer 资产"].click()
      for (identifier, value) in [
        ("host.name", "Analytics"), ("host.jumpserver.assetHost", "db.internal"),
        ("jms.login", "reader"), ("jms.group", "QA"),
      ] {
        let field = app.textFields["asset." + identifier]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        press(field)
        field.typeText(value)
      }
      press(app.buttons["保存到本机"])
      XCTAssertTrue(visibleText("Analytics").waitForExistence(timeout: 5))
      press(app.buttons["同步资产"])
      capture("jump-assets")
      app.typeKey(.escape, modifierFlags: [])
      let expand = app.buttons["jms.expand"].firstMatch
      XCTAssertTrue(expand.waitForExistence(timeout: 5))
      let row = app.buttons.matching(
        NSPredicate(format: "identifier BEGINSWITH %@", "jms.assetRow.")
      ).firstMatch
      XCTAssertFalse(row.exists)
      press(expand)
      XCTAssertTrue(row.waitForExistence(timeout: 5))
      capture("jump-tree")
      press(expand)
      XCTAssertTrue(row.waitForNonExistence(timeout: 5))
      press(expand)
      XCTAssertTrue(row.waitForExistence(timeout: 5))
      press(row)
      let login = app.textFields["connectionUsername"]
      XCTAssertTrue(login.waitForExistence(timeout: 5))
      XCTAssertEqual(login.value as? String, "tester@reader@db.internal")
      press(app.buttons["connectionClose"])
      XCTAssertFalse(app.buttons["terminalDisconnect"].exists)
    }

    func testStartParsesSSHIntoEditorWithoutConnecting() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      let search = app.textFields["start.search"]
      XCTAssertTrue(search.waitForExistence(timeout: 5))
      press(search)
      search.typeText("ssh -p 2222 tester@fixture.invalid")
      search.typeKey(.return, modifierFlags: [])
      let host = app.textFields["connectionHost"]
      XCTAssertTrue(host.waitForExistence(timeout: 5))
      XCTAssertEqual(host.value as? String, "fixture.invalid")
      XCTAssertEqual(app.textFields["connectionPort"].value as? String, "2222")
      XCTAssertEqual(app.textFields["connectionUsername"].value as? String, "tester")
      XCTAssertFalse(app.buttons["terminalDisconnect"].exists)
      press(app.buttons["connectionClose"])
    }

    func testAccentSelectionAndSidebarAppearanceShortcut() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      openSettings(chinese: true)
      choose("appearancePicker", "浅色")
      let teal = app.radioButtons["青绿"]
      XCTAssertTrue(teal.waitForExistence(timeout: 5))
      press(teal)
      capture("workspace-accent")
      closeSettings(chinese: true)
      press(app.buttons["sidebar.toggleAppearance"])
      XCTAssertTrue(
        app.descendants(matching: .any)["terminalCanvas.dark"].firstMatch.waitForExistence(
          timeout: 5))
      capture("workspace-teal")
      app.terminate()
      launch(reset: false, placeOnPrimaryDisplay: false)
      openSettings(chinese: true)
      showSettingsCategory("appearance")
      XCTAssertTrue(teal.waitForExistence(timeout: 5))
      XCTAssertEqual(String(describing: teal.value ?? ""), "1")
      closeSettings(chinese: true)
    }

    func testLayoutResizeAndVisibilityPersist() {
      launch(reset: true, placeOnPrimaryDisplay: false)
      let divider = app.descendants(matching: .any)["layout.resizeSidebar"].firstMatch
      XCTAssertTrue(divider.waitForExistence(timeout: 5))
      let before = divider.frame.minX
      let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      // press(forDuration:) synthesizes touch events, even when it compiles on macOS.
      start.click(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 40, dy: 0)))
      XCTAssertGreaterThan(divider.frame.minX, before + 20)
      let sidebarWidth = divider.value as? String
      let inspector = app.descendants(matching: .any)["layout.resizeInspector"].firstMatch
      XCTAssertFalse(inspector.exists)
      press(app.buttons["layout.toggleRightPanel"])
      XCTAssertTrue(inspector.waitForExistence(timeout: 5))
      let inspectorBefore = inspector.frame.minX
      let inspectorStart = inspector.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      inspectorStart.click(
        forDuration: 0.1, thenDragTo: inspectorStart.withOffset(CGVector(dx: -30, dy: 0)))
      XCTAssertLessThan(inspector.frame.minX, inspectorBefore - 15)
      let inspectorWidth = inspector.value as? String
      let files = app.descendants(matching: .any)["layout.resizeFiles"].firstMatch
      XCTAssertFalse(files.exists)
      press(app.buttons["sftp.togglePanel"])
      XCTAssertTrue(files.waitForExistence(timeout: 5))
      let filesBefore = files.frame.minY
      let filesStart = files.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      filesStart.click(
        forDuration: 0.1, thenDragTo: filesStart.withOffset(CGVector(dx: 0, dy: -30)))
      XCTAssertLessThan(files.frame.minY, filesBefore - 15)
      let filesHeight = files.value as? String
      press(app.buttons["sftp.togglePanel"])
      XCTAssertFalse(visibleText("还没有远程文件").exists)
      app.terminate()
      launch(reset: false, placeOnPrimaryDisplay: false)
      XCTAssertFalse(visibleText("还没有远程文件").exists)
      XCTAssertEqual(
        app.descendants(matching: .any)["layout.resizeSidebar"].firstMatch.value as? String,
        sidebarWidth)
      XCTAssertEqual(
        app.descendants(matching: .any)["layout.resizeInspector"].firstMatch.value as? String,
        inspectorWidth)
      press(app.buttons["sftp.togglePanel"])
      XCTAssertEqual(
        app.descendants(matching: .any)["layout.resizeFiles"].firstMatch.value as? String,
        filesHeight)
      app.menuBars.menuBarItems["布局"].click()
      app.menuItems["恢复默认布局"].click()
      XCTAssertTrue(files.waitForNonExistence(timeout: 5))
      XCTAssertTrue(inspector.waitForNonExistence(timeout: 5))
    }
  #endif
}
