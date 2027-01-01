import Foundation
import XCTest

@testable import ConnDockKit

@MainActor
final class JumpSSHMenuTests: XCTestCase {
  private let first = JumpSSHMenu.Entry(name: "Server A", address: "one.example", group: "QA")
  private let second = JumpSSHMenu.Entry(name: "Server B", address: "two.example", group: "QA")

  private func page(_ rows: [JumpSSHMenu.Entry], start: Int = 1, total: Int = 2, selected: Int = 0)
    -> Data
  {
    var page =
      "\u{1b}[2J\u{1b}[HMy Assets · JumpServer\u{1b}[3;1HNumber  Name              Address             Organization"
    for (index, entry) in rows.enumerated() {
      page += "\u{1b}[\(4+index);1H"
      if selected == index { page += "\u{1b}[7m" }
      page +=
        "\(start+index)\u{1b}[9G\(entry.name)\u{1b}[27G\(entry.address)\u{1b}[47G\(entry.group)\u{1b}[0m"
    }
    page += "\u{1b}[\(JumpSSHMenu.height-1);1H\(start)-\(start+rows.count-1)/\(total)"
    page += "\u{1b}[\(JumpSSHMenu.height);1Henter:Connect c:Direct g:Tree q:Quit"
    return Data(page.utf8)
  }

  func testPartialScreenAndPagination() {
    let menu = JumpSSHMenu()
    let data = page([first])
    menu.feed(data.prefix(45))
    XCTAssertEqual(menu.next(), .wait)
    menu.feed(data.dropFirst(45))
    XCTAssertEqual(menu.next(), .move(Data("\u{1b}[C".utf8)))
    XCTAssertEqual(menu.next(), .wait)
    menu.feed(page([second], start: 2))
    XCTAssertEqual(menu.next(), .list([first, second]))
    XCTAssertEqual(menu.next(), .reject)
  }

  func testPartialTargetPageCannotConnectEarly() {
    let menu = JumpSSHMenu(target: first)
    let partial = String(decoding: page([first]), as: UTF8.self).replacingOccurrences(
      of: "1-1/2", with: "1-2/2")
    menu.feed(Data(partial.utf8))
    XCTAssertEqual(menu.next(), .wait)
    menu.feed(page([first, first]))
    XCTAssertEqual(menu.next(), .reject)
  }

  func testFileRequestWaitsForDirectLoginAndProgressDoesNotHideOutput() throws {
    let item = JumpAsset(name: first.name, address: first.address, account: "", menuEntry: first)
    let gateway = ConnectionTarget(
      displayName: "Gateway", host: "example.invalid", port: 2222, username: "guest",
      usesPrivateKey: false)
    let options = HostConnectionOptions(bastionMode: true)
    let menu = TerminalSession(id: UUID(), target: gateway, connectionOptions: options)
    menu.jumpAsset = item
    menu.requestAssetFiles()
    XCTAssertFalse(menu.pendingAssetFiles)
    let direct = try XCTUnwrap(item.directLogin("reader"))
    let session = TerminalSession(
      id: UUID(), target: try XCTUnwrap(direct.target(via: gateway)), connectionOptions: options)
    session.jumpAsset = direct
    session.requestAssetFiles()
    XCTAssertTrue(session.pendingAssetFiles)
    session.consume([.stateChanged(state: .connected)])
    XCTAssertTrue(session.showsConnectionProgress)
    XCTAssertEqual(session.assetProgressKey, "jms.waitingShell")
    session.consume([.output(data: Data("Welcome to JumpServer\r\n".utf8))])
    XCTAssertFalse(session.showsConnectionProgress)
    XCTAssertEqual(session.assetStage, .waiting)
    session.consume([.output(data: Data("reader@host $ ".utf8))])
    XCTAssertNil(session.assetProgressKey)
    XCTAssertTrue(session.terminalReady)
    session.close()
    menu.close()
  }

  func testConnectionRequiresMatchingSelectionAndIsOneShot() {
    let menu = JumpSSHMenu(target: second)
    menu.feed(page([first, second]))
    XCTAssertEqual(menu.next(), .move(Data("\u{1b}[B".utf8)))
    XCTAssertEqual(menu.next(), .wait)
    menu.feed(page([first, second], selected: 1))
    XCTAssertEqual(menu.next(), .connect)
    XCTAssertEqual(menu.next(), .reject)
    let changed = JumpSSHMenu(target: first)
    changed.feed(page([second], total: 1))
    XCTAssertEqual(changed.next(), .reject)
    let duplicate = JumpSSHMenu(target: first)
    duplicate.feed(page([first, first]))
    XCTAssertEqual(duplicate.next(), .reject)
    let shell = JumpSSHMenu(target: first)
    shell.feed(Data("JumpServer shell $".utf8))
    XCTAssertEqual(shell.next(), .wait)
  }

  func testMenuMergesLocalRowsAndRefusesChangedIdentity() async throws {
    let suite = "ConnDock.Menu.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = try HostLibrary(memoryOnly: true, cleanupDefaults: defaults)
    var draft = HostDraft(
      displayName: "Gateway", hostname: "example.invalid", port: 2222, username: "tester")
    draft.connectionOptions = HostConnectionOptions(bastionMode: true)
    let host = try await library.saveHost(draft)
    let local = JumpAsset(
      name: "Local", address: first.address, account: "reader", group: "Local/Group", note: "keep",
      favorite: true)
    try library.updateAssets([local], for: host, revision: host.syncRevision)
    let workspace = WorkspaceState(library: library, trustDefaults: defaults)
    let directory = library.jumpDirectory
    try directory.refreshMenu([first, second], for: host)
    let rows = workspace.assetRows(for: host)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows.first, local)
    let live = try XCTUnwrap(rows.last)
    XCTAssertTrue(live.viaMenu)
    XCTAssertEqual(live.target(via: host.target)?.username, host.username)
    try directory.refreshMenu([second, first], for: host)
    XCTAssertEqual(workspace.assetRows(for: host).last, live)
    directory.remember(live, for: host, options: library.connectionOptions(for: host.id))
    var direct = live
    direct.account = "reader"
    direct.menuEntry = nil
    try library.updateAssets([local, direct], for: host, revision: host.syncRevision)
    XCTAssertEqual(workspace.assetRows(for: host), [local, direct])
    XCTAssertTrue(workspace.recentDestinations().allSatisfy { $0.asset != live })
    try library.updateAssets([local], for: host, revision: host.syncRevision)
    workspace.toggleAsset(live, host: host, pin: true)
    XCTAssertTrue(workspace.assetRows(for: host).last?.pinned == true)
    try directory.refreshMenu([first, first], for: host)
    XCTAssertEqual(directory.issue(for: local, host: host), "jms.ambiguous")
    XCTAssertEqual(directory.issue(for: live, host: host), "jms.notListed")
    try directory.refreshMenu(
      [.init(name: "Other", address: second.address, group: "QA")], for: host)
    XCTAssertEqual(directory.issue(for: live, host: host), "jms.changed")
    workspace.refreshMenu(for: host)
    workspace.cancelMenu(host.id)
    await Task.yield()
    XCTAssertNil(workspace.menuRequests[host.id])
    XCTAssertNil(workspace.menuErrors[host.id])
  }

  func testProbeRequiresMenuExitAndValidatesOnlyACompleteFramedResult() throws {
    let probe = JumpLoginProbe(first)
    probe.feed(Data("banner@example $ ".utf8))
    XCTAssertEqual(probe.next(), .wait)
    probe.feed(Data("\u{1b}[?1049l\r\n\u{1b}[32mguest@one $ \u{1b}[0m".utf8))
    guard case .send(let command) = probe.next() else { return XCTFail("Missing probe") }
    XCTAssertEqual(probe.settleDelay, .zero)
    let text = String(decoding: command, as: UTF8.self)
    XCTAssertTrue(text.contains("id -un"))
    XCTAssertFalse(text.contains(first.address))
    XCTAssertFalse(text.contains(probe.nonce))
    probe.feed(command)
    probe.feed(Data("\r\n\(probe.nonce)|actual-login|one.example|192.0.".utf8))
    XCTAssertEqual(probe.next(), .wait)
    probe.feed(Data("2.1 |END\r\n".utf8))
    XCTAssertEqual(probe.next(), .accounts(["actual-login"]))
    XCTAssertEqual(probe.next(), .reject)
  }

  func testProbeRejectsWrongServerMalformedUserAndInteractivePrompt() {
    for value in [
      "bad@name|one.example", "root|other.example", "bad;name|one.example",
      "user|extra|one.example", "root|one.example.test",
    ] {
      let probe = JumpLoginProbe(first)
      probe.feed(Data("\u{1b}[?1049l\r\nhost $ ".utf8))
      guard case .send = probe.next() else { return XCTFail() }
      probe.feed(Data("\r\n\(probe.nonce)|\(value)|192.0.2.1|END\r\n".utf8))
      XCTAssertEqual(probe.next(), .reject)
    }
    let prompt = JumpLoginProbe(first)
    prompt.feed(Data("\u{1b}[?1049lPassword: \r\n# ".utf8))
    XCTAssertEqual(prompt.next(), .reject)
    let large = JumpLoginProbe(first)
    large.feed(Data(repeating: 0, count: 262145))
    XCTAssertEqual(large.next(), .reject)
  }

  func testAccountChooserUsesLoginNotManagedLabelAndRejectsConflicts() {
    func result(_ other: String) -> JumpLoginProbe.Action {
      let probe = JumpLoginProbe(first)
      var screen = ""
      let line = String(repeating: "─", count: 70)
      for (offset, value) in [
        0: "┌" + line + "┐", 1: "│  Connect - Server A", 4: "│    ssh  telnet",
        6: "│  Account", 7: "│    Administrator (admin)", 8: "│    " + other,
        11: "│  enter:Connect esc:Cancel", 12: "└" + line + "┘",
      ] {
        screen += "\u{1b}[\(34+offset);145H" + value
      }
      probe.feed(Data(screen.utf8))
      return probe.next()
    }
    XCTAssertEqual(result("Viewer (guest)"), .accounts(["admin", "guest"]))
    XCTAssertEqual(result("Other (admin)"), .reject)
    XCTAssertEqual(result("bad@name"), .reject)
  }

  func testLoginCacheIsBoundToMenuIdentityAndRouteAndNeverEditsSavedRows() async throws {
    let suite = "ConnDock.Login.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = try HostLibrary(memoryOnly: true, cleanupDefaults: defaults)
    var draft = HostDraft(
      displayName: "Gateway", hostname: "example.invalid", port: 2222, username: "tester")
    draft.connectionOptions = HostConnectionOptions(bastionMode: true)
    let host = try await library.saveHost(draft)
    let workspace = WorkspaceState(library: library, trustDefaults: defaults)
    let directory = library.jumpDirectory
    try directory.refreshMenu([first], for: host)
    var item = try XCTUnwrap(workspace.assetRows(for: host).first)
    item.name = "Alias"
    item.group = "Personal"
    item.favorite = true
    try library.updateAssets([item], for: host, revision: host.syncRevision)
    let resolved = try XCTUnwrap(item.directLogin("reader"))
    XCTAssertEqual(resolved.target(via: host.target)?.username, "tester@reader@one.example")
    XCTAssertEqual(resolved.name, item.name)
    XCTAssertNil(resolved.directLogin("other"))
    XCTAssertNil(item.directLogin("bad@login"))
    directory.cacheLogin("reader", for: item, host: host, route: [])
    XCTAssertEqual(workspace.cachedLogin(for: item, host: host), "reader")
    XCTAssertNil(directory.cachedLogin(for: item, host: host, route: [UUID()]))
    XCTAssertEqual(workspace.assetRows(for: host), [item])
    try directory.refreshMenu([second, first], for: host)
    XCTAssertEqual(workspace.cachedLogin(for: item, host: host), "reader")
    directory.forgetLogin(for: item, gateway: host.id, matching: "different")
    XCTAssertEqual(workspace.cachedLogin(for: item, host: host), "reader")
    try directory.refreshMenu([first, first], for: host)
    try directory.refreshMenu([first], for: host)
    XCTAssertNil(workspace.cachedLogin(for: item, host: host))
    directory.cacheLogin("reader", for: item, host: host, route: [])
    directory.clearOnline(host.id)
    XCTAssertNil(workspace.cachedLogin(for: item, host: host))
    XCTAssertEqual(library.connectionOptions(for: host.id).assets, [item])
  }

  func testDiscoveryCancelsWhenOriginatingTabChanges() async throws {
    let suite = "ConnDock.LoginCancel.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = try HostLibrary(memoryOnly: true, cleanupDefaults: defaults)
    var draft = HostDraft(displayName: "Gateway", hostname: "example.invalid", username: "guest")
    let options = HostConnectionOptions(bastionMode: true)
    draft.connectionOptions = options
    let host = try await library.saveHost(draft)
    let workspace = WorkspaceState(library: library, trustDefaults: defaults)
    try library.jumpDirectory.refreshMenu([first], for: host)
    let item = try XCTUnwrap(workspace.assetRows(for: host).first)
    try await workspace.connectPrepared(
      target: try XCTUnwrap(item.target(via: host.target)), authentication: .password(password: ""),
      sourceHostID: host.id, testOnly: false, options: options, asset: item)
    XCTAssertEqual(workspace.discoveringLogin, host.id)
    XCTAssertEqual(workspace.assetProgress(for: item, host: host), "jms.discoveringLogin")
    let request = workspace.menuRequests[host.id]
    await workspace.openAsset(item, host: host, withFiles: true)
    XCTAssertEqual(workspace.menuRequests[host.id], request)
    workspace.addTerminal()
    await Task.yield()
    XCTAssertNil(workspace.discoveringLogin)
    XCTAssertNil(workspace.loginChoice)
    XCTAssertNil(workspace.selectedSession)
    XCTAssertNil(workspace.operationErrorKey)
    XCTAssertNil(workspace.cachedLogin(for: item, host: host))
  }

  func testDetectedLoginRequiresCurrentSourceBeforePublishing() throws {
    let source = JumpAsset(name: first.name, address: first.address, account: "", menuEntry: first)
    let direct = try XCTUnwrap(source.directLogin("reader"))
    let gateway = ConnectionTarget(
      displayName: "Gateway", host: "gateway.invalid", port: 2222, username: "guest",
      usesPrivateKey: false)
    for current in [false, true] {
      let session = TerminalSession(
        id: UUID(), target: try XCTUnwrap(direct.target(via: gateway)),
        connectionOptions: HostConnectionOptions(bastionMode: true))
      session.loginSource = source
      session.jumpAsset = direct
      session.menuIsCurrent = { current }
      var ready = false
      session.onConnected = { ready = true }
      session.consume([.stateChanged(state: .connected)])
      XCTAssertFalse(session.canSendInput)
      session.consume([.output(data: Data("reader@one $ ".utf8))])
      XCTAssertEqual(ready, current)
      XCTAssertEqual(session.canSendInput, current)
      XCTAssertEqual(session.directoryAsset, source)
      XCTAssertEqual(session.assetLogin, "reader")
      session.close()
    }
  }
}

extension JumpSSHMenuTests {
  private func withStore(
    _ test: @MainActor (URL, UserDefaults, HostLibrary, StoredHost) async throws -> Void
  )
    async throws
  {
    let suite = "ConnDock.Cache.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: folder)
    }
    let url = folder.appendingPathComponent("Test.store")
    let library = try HostLibrary(storeURL: url, cleanupDefaults: defaults)
    var draft = HostDraft(displayName: "Bastion", hostname: "jump.example", username: "tester")
    draft.connectionOptions = HostConnectionOptions(bastionMode: true)
    let host = try await library.saveHost(draft)
    try await test(url, defaults, library, host)
  }

  func testRestoresCompleteSSHListAndVerifiedNameWithoutMenuRequests() async throws {
    try await withStore { url, defaults, library, host in
      let before = WorkspaceState(library: library, trustDefaults: defaults)
      let directory = library.jumpDirectory
      before.expandedGateways.insert(host.id)
      try directory.refreshMenu([first, second], for: host)
      let items = before.assetRows(for: host)
      let item = try XCTUnwrap(items.first)
      directory.cacheLogin("reader", for: item, host: host, route: [])
      directory.toggleGroup("QA", host: host, saved: [])
      let updated = try XCTUnwrap(directory.lastRefresh(for: host))
      XCTAssertFalse(
        directory.needsRefresh(for: host, minutes: 30, now: updated.addingTimeInterval(1799)))
      XCTAssertTrue(
        directory.needsRefresh(for: host, minutes: 30, now: updated.addingTimeInterval(1800)))
      XCTAssertTrue(directory.cacheErrors.isEmpty)
      let file = JumpSSHCache(storeURL: url).file(host.id)
      let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
      XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
      var rename = HostDraft(host: host)
      rename.displayName = "Alias"
      _ = try await library.saveHost(rename)
      let reopened = try HostLibrary(storeURL: url, cleanupDefaults: defaults)
      let gateway = try XCTUnwrap(reopened.host(host.id))
      let workspace = WorkspaceState(library: reopened, trustDefaults: defaults)
      let preferences = AppPreferences(defaults: defaults)
      workspace.sessionPreferences = preferences
      XCTAssertEqual(workspace.assetRows(for: gateway), items)
      XCTAssertTrue(reopened.connectionOptions(for: host.id).assets.isEmpty)
      XCTAssertTrue(workspace.expandedGateways.contains(host.id))
      XCTAssertEqual(reopened.jumpDirectory.collapsed(for: host.id), ["QA"])
      XCTAssertEqual(workspace.cachedLogin(for: item, host: gateway), "reader")
      XCTAssertNil(workspace.cachedLogin(for: items[1], host: gateway))
      workspace.refreshMenuIfNeeded(for: gateway, onExpansion: true)
      XCTAssertTrue(workspace.menuRequests.isEmpty)
      workspace.refreshMenu(for: gateway)
      XCTAssertNotNil(workspace.menuRequests[host.id])
      for _ in 0..<50 where workspace.menuRequests[host.id] != nil { await Task.yield() }
      XCTAssertEqual(workspace.menuErrors[host.id], "jms.menuCredential")
      XCTAssertEqual(workspace.assetRows(for: gateway), items)
      reopened.jumpDirectory.forgetLogin(for: item, gateway: host.id)
      XCTAssertEqual(try JumpSSHCache(storeURL: url).read(host.id)?.logins.count, 0)
    }
  }

  func testMissingAssetsRemainBlockedAcrossRestartAndRecoveryNeedsNewLogin() async throws {
    try await withStore { url, defaults, library, host in
      let directory = library.jumpDirectory
      let options = library.connectionOptions(for: host.id)
      try directory.refreshMenu([first], for: host)
      let item = try XCTUnwrap(directory.rows(for: host, options: options).first)
      directory.cacheLogin("reader", for: item, host: host, route: [])
      XCTAssertThrowsError(
        try directory.refreshMenu([.init(name: "", address: "", group: "")], for: host))
      XCTAssertEqual(directory.cachedLogin(for: item, host: host, route: []), "reader")
      try directory.refreshMenu([second], for: host)
      XCTAssertEqual(directory.rows(for: host, options: options).count, 2)
      try directory.refreshMenu([], for: host)
      let reopened = try HostLibrary(storeURL: url, cleanupDefaults: defaults)
      let gateway = try XCTUnwrap(reopened.host(host.id))
      let workspace = WorkspaceState(library: reopened, trustDefaults: defaults)
      XCTAssertTrue(workspace.assetRows(for: gateway).contains(item))
      await workspace.openAsset(item, host: gateway)
      XCTAssertEqual(workspace.operationErrorKey, "jms.notListed")
      XCTAssertTrue(workspace.menuRequests.isEmpty)
      try reopened.jumpDirectory.refreshMenu([first, second], for: gateway)
      XCTAssertNil(reopened.jumpDirectory.issue(for: item, host: gateway))
      XCTAssertNil(workspace.cachedLogin(for: item, host: gateway))
      XCTAssertEqual(workspace.assetRows(for: gateway).first, item)
    }
  }

  func testCacheOptionsAndClearPreserveManualMetadata() async throws {
    try await withStore { url, defaults, library, host in
      let directory = library.jumpDirectory
      let workspace = WorkspaceState(library: library, trustDefaults: defaults)
      let preferences = AppPreferences(defaults: defaults)
      workspace.sessionPreferences = preferences
      try directory.refreshMenu([first, second], for: host)
      var local = try XCTUnwrap(workspace.assetRows(for: host).first)
      local.name = "Alias"
      local.note = "local note"
      local.pinned = true
      local.favorite = true
      try library.updateAssets([local], for: host, revision: host.syncRevision)
      directory.cacheLogin("reader", for: local, host: host, route: [])
      let cache = JumpSSHCache(storeURL: url)
      preferences.jumpSaveLogins = false
      directory.applyCachePreferences()
      XCTAssertTrue(try XCTUnwrap(cache.read(host.id)).logins.isEmpty)
      XCTAssertNil(workspace.cachedLogin(for: local, host: host))
      preferences.jumpSaveAssets = false
      directory.applyCachePreferences()
      XCTAssertNil(try cache.read(host.id))
      preferences.jumpSaveLogins = true
      directory.cacheLogin("reader", for: local, host: host, route: [])
      let restored = try HostLibrary(storeURL: url, cleanupDefaults: defaults)
      let gateway = try XCTUnwrap(restored.host(host.id))
      let after = WorkspaceState(library: restored, trustDefaults: defaults)
      XCTAssertEqual(after.assetRows(for: gateway), [local])
      XCTAssertEqual(after.cachedLogin(for: local, host: gateway), "reader")
      workspace.refreshMenu(for: host)
      workspace.clearAssetCache()
      await Task.yield()
      XCTAssertTrue(workspace.menuRequests.isEmpty)
      XCTAssertEqual(workspace.assetRows(for: host), [local])
      XCTAssertNil(try cache.read(host.id))
      XCTAssertNil(workspace.cachedLogin(for: local, host: host))
    }
  }

  func testRouteAndIdentityChangesDiscardSnapshotsAndCorruptionIsIsolated() async throws {
    try await withStore { url, defaults, library, host in
      let hop = try await library.saveHost(
        HostDraft(displayName: "Hop", hostname: "hop.example", username: "tester"))
      let directory = library.jumpDirectory
      let cache = JumpSSHCache(storeURL: url)
      try directory.refreshMenu([first], for: host)
      var edit = HostDraft(host: host)
      edit.connectionOptions = HostConnectionOptions(jumpHostID: hop.id, bastionMode: true)
      _ = try await library.saveHost(edit)
      XCTAssertNil(try cache.read(host.id))
      try directory.refreshMenu([second], for: host)
      var change = HostDraft(host: hop)
      change.username = "different"
      _ = try await library.saveHost(change)
      XCTAssertNil(try cache.read(host.id))
      XCTAssertNil(directory.lastRefresh(for: host))
      try directory.refreshMenu([first], for: host)
      try Data("broken".utf8).write(to: cache.file(host.id))
      let reopened = try HostLibrary(storeURL: url, cleanupDefaults: defaults)
      let gateway = try XCTUnwrap(reopened.host(host.id))
      XCTAssertNil(reopened.jumpDirectory.lastRefresh(for: gateway))
      XCTAssertNil(try cache.read(host.id))
      try reopened.jumpDirectory.refreshMenu([second], for: gateway)
      try await reopened.deleteHost(host.id)
      XCTAssertNil(try cache.read(host.id))
    }
  }
}
