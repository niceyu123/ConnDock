import XCTest

#if os(iOS)
  import UIKit
#endif

@MainActor
final class AdvancedConnectionUITests: XCTestCase {
  func testFilesModeAndMFAOptionsPersistAcrossEditing() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchEnvironment["CONNDOCK_UI_TESTING"] = "1"
    app.launchEnvironment["CONNDOCK_RESET_PREFERENCES"] = "1"
    #if os(iOS)
      XCUIDevice.shared.orientation =
        UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
    #else
      app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
    #endif
    app.launch()
    #if os(macOS)
      let menu = app.descendants(matching: .any)["sidebarCreateMenu"].firstMatch
      XCTAssertTrue(menu.waitForExistence(timeout: 5))
      press(menu)
      menu.menuItems["sidebarNewHost"].click()
    #else
      let sidebar = app.buttons["sidebarNewHost"]
      let phone = app.buttons["phoneNewHost"]
      if sidebar.waitForExistence(timeout: 3) {
        press(sidebar)
      } else {
        XCTAssertTrue(phone.waitForExistence(timeout: 5))
        press(phone)
      }
    #endif
    let files = app.descendants(matching: .any)["connectionFilesOnly"].firstMatch
    let mfa = app.descendants(matching: .any)["connectionAllowInteractive"].firstMatch
    XCTAssertTrue(app.textFields["connectionHost"].waitForExistence(timeout: 5))
    fill(app.textFields["connectionName"], "Phase8")
    fill(app.textFields["connectionHost"], "example.invalid")
    fill(app.textFields["connectionUsername"], "fixture")
    let organization = app.buttons["hostOrganizationOptions"]
    #if os(iOS)
      if !organization.isHittable { app.collectionViews.firstMatch.swipeUp() }
    #endif
    XCTAssertTrue(app.descendants(matching: .any)["rememberCredentialToggle"].firstMatch.exists)
    XCTAssertFalse(app.textFields["hostTags"].exists)
    XCTAssertTrue(organization.exists)
    XCTAssertEqual(organization.value as? String, "已折叠")
    press(organization)
    XCTAssertEqual(organization.value as? String, "已展开")
    press(organization)
    XCTAssertFalse(mfa.exists, "A new direct SSH connection starts with advanced options closed")
    let advancedOptions = app.buttons["advancedConnectionOptions"]
    XCTAssertTrue(advancedOptions.exists)
    press(advancedOptions)
    XCTAssertTrue(files.waitForExistence(timeout: 5))
    turnOn(files, in: app)
    turnOn(mfa, in: app)
    let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    screenshot.name = "phase8-connection-options"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let save = app.buttons["connectionSave"]
    XCTAssertTrue(save.isEnabled)
    press(save)
    let row = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "savedHost.", "Phase8")
    ).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    #if os(macOS)
      row.doubleClick()
    #else
      row.tap()
    #endif
    #if os(iOS)
      if !mfa.exists {
        app.collectionViews.firstMatch.swipeUp()
      }
    #endif
    XCTAssertTrue(files.exists)
    XCTAssertEqual(String(describing: files.value ?? ""), "1")
    XCTAssertTrue(mfa.waitForExistence(timeout: 5))
    XCTAssertEqual(String(describing: mfa.value ?? ""), "1")
    app.terminate()
  }

  private func press(_ element: XCUIElement) {
    #if os(macOS)
      element.click()
    #else
      element.tap()
    #endif
  }
  private func turnOn(_ element: XCUIElement, in app: XCUIApplication) {
    #if os(macOS)
      let scroll = app.sheets.firstMatch.scrollViews.firstMatch
      let saveButton = app.buttons["connectionSave"]
      if scroll.exists && saveButton.exists {
        for _ in 0..<4 where element.frame.maxY > saveButton.frame.minY - 12 || !element.isHittable
        {
          scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).scroll(
            byDeltaX: 0, deltaY: -180)
        }
      }
      press(element)
    #else
      // A row may extend below the iPad sheet's viewport. A coordinate tap
      // there dismisses the sheet; first scroll within the actual Form.
      let form = app.collectionViews.containing(.switch, identifier: element.identifier).firstMatch
      XCTAssertTrue(form.exists)
      let center = CGPoint(x: element.frame.midX, y: element.frame.midY)
      if !form.frame.insetBy(dx: 0, dy: 24).contains(center) {
        let start = form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        start.press(
          forDuration: 0.05,
          thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
      }
      element.descendants(matching: .switch).firstMatch.tap()
    #endif
    XCTAssertEqual(String(describing: element.value ?? ""), "1")
  }
  private func fill(_ element: XCUIElement, _ value: String) {
    XCTAssertTrue(element.waitForExistence(timeout: 5))
    press(element)
    element.typeText(value)
  }
}
