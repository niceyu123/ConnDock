import Foundation
import SSHCoreBridge
import SwiftData
import XCTest

@testable import ConnDockKit

@MainActor
final class AdvancedConnectionTests: XCTestCase {
  func testReconnectRetainsUnsavedRouteAndTransportMode() {
    let workspace = WorkspaceState()
    let target = ConnectionTarget(
      displayName: "Target", host: "example.invalid", port: 22, username: "test",
      usesPrivateKey: false)
    let options = HostConnectionOptions(filesOnly: true, jumpHostID: UUID(), allowInteractive: true)
    let jump = TerminalSession(id: UUID(), target: target)
    workspace.connect(
      target: target, authentication: .keyboardInteractive, options: options, jump: jump)
    workspace.selectedSession?.close()
    workspace.requestReconnect()
    XCTAssertEqual(workspace.reconnectOptions, options)
    workspace.finishHostEditing()
    XCTAssertNil(workspace.reconnectOptions)
  }

  func testRejectedConnectionClosesItsPreparedJump() throws {
    let workspace = WorkspaceState()
    workspace.setApplicationBackgrounded(true)
    let target = ConnectionTarget(
      displayName: "Target", host: "example.invalid", port: 22, username: "test",
      usesPrivateKey: false)
    let jump = TerminalSession(id: UUID(), target: target)
    workspace.connect(
      target: target, authentication: .keyboardInteractive,
      options: HostConnectionOptions(jumpHostID: UUID()), jump: jump)
    XCTAssertFalse(jump.isActive)
    XCTAssertNil(workspace.selectedSession)
  }

  func testAgentAuthorizationCannotBeReusedForAnotherSocketDirectory() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(
      "AgentFixture")
    XCTAssertNoThrow(
      try AgentSocketAccess(
        directory: directory, socketPath: directory.appendingPathComponent("agent.sock").path))
    XCTAssertThrowsError(
      try AgentSocketAccess(
        directory: directory, socketPath: directory.appendingPathComponent("other/agent.sock").path)
    )
    XCTAssertThrowsError(try HostConnectionOptions(agentFingerprint: "SHA256:invalid").validate())
  }
  func testV3StoreMigratesWithoutChangingExistingCredentialsOrTargets() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ConnDock.V3.\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Hosts.store")
    let id: UUID
    do {
      let schema = Schema(versionedSchema: HostSchemaV3.self)
      let configuration = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
      let container = try ModelContainer(for: schema, configurations: [configuration])
      let context = ModelContext(container)
      let host = StoredHost(
        displayName: "V3", hostname: "old.invalid", port: 22, username: "old", authMethod: .password
      )
      host.credentialRef = "opaque-reference"
      id = host.id
      context.insert(host)
      try context.save()
    }
    let store = try HostLibrary(storeURL: url)
    XCTAssertEqual(store.host(id)?.hostname, "old.invalid")
    XCTAssertEqual(store.host(id)?.credentialRef, "opaque-reference")
    XCTAssertEqual(store.connectionOptions(for: id), HostConnectionOptions())
  }

  func testV4StoreMigratesWithLocalConfigurationAndCredentialsIntact() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ConnDock.V4.\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Hosts.store")
    let vault = KeychainCredentialStorage(service: "ConnDock.Migration.\(UUID())")
    let reference = UUID().uuidString
    let secret = SavedCredential.password(UUID().uuidString)
    let hostID: UUID
    let groupID: UUID
    let jumpID: UUID
    do {
      let schema = Schema(versionedSchema: HostSchemaV4.self)
      let configuration = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
      let container = try ModelContainer(for: schema, configurations: [configuration])
      let context = ModelContext(container)
      let group = StoredHostGroup(name: "Legacy group")
      groupID = group.id
      let jump = StoredHost(
        displayName: "Jump", hostname: "jump.invalid", port: 22, username: "legacy",
        authMethod: .password)
      jumpID = jump.id
      let host = StoredHost(
        displayName: "Legacy host", hostname: "legacy.invalid", port: 2222, username: "legacy",
        authMethod: .password)
      hostID = host.id
      host.groupID = groupID
      host.credentialRef = reference
      host.lastConnectedAt = Date()
      context.insert(group)
      context.insert(jump)
      context.insert(host)
      context.insert(StoredHostLabels(hostID: hostID, labels: ["Legacy"]))
      context.insert(
        try StoredHostConnectionOptions(
          hostID: hostID, value: HostConnectionOptions(filesOnly: true, jumpHostID: jumpID)))
      let state = StoredSyncState()
      state.enabled = true
      context.insert(state)
      context.insert(StoredSyncRecord(recordName: "legacy", documentData: Data([1])))
      try context.save()
    }

    try await vault.store(secret, reference: reference)
    do {
      let migrated = try HostLibrary(storeURL: url, vault: vault)
      let host = try XCTUnwrap(migrated.host(hostID))
      XCTAssertEqual(host.groupID, groupID)
      XCTAssertEqual(host.credentialRef, reference)
      XCTAssertNotNil(host.lastConnectedAt)
      XCTAssertEqual(migrated.tags(for: hostID), ["Legacy"])
      XCTAssertEqual(
        migrated.connectionOptions(for: hostID),
        HostConnectionOptions(filesOnly: true, jumpHostID: jumpID))
      let credential = try await migrated.credential(for: host)
      XCTAssertTrue(credential == secret)
      let backup = try await ConfigurationSnapshot.capture(from: migrated)
      XCTAssertEqual(backup.credentialCount, 1)
      XCTAssertFalse(
        HostSchemaV5.models.contains { $0 == StoredSyncState.self || $0 == StoredSyncRecord.self })
    } catch {
      try? await vault.delete(reference: reference)
      throw error
    }
    try await vault.delete(reference: reference)
  }

  func testInteractiveAnswersStayBoundToCurrentRoundAndClosedSessionsIgnoreLatePrompts() {
    let session = TerminalSession(
      id: UUID(),
      target: ConnectionTarget(
        displayName: "MFA", host: "example.invalid", port: 22, username: "test",
        usesPrivateKey: false))
    let prompts = [AuthenticationPrompt(prompt: "Token", echo: false)]
    session.consume([
      .authenticationChallenge(id: 1, name: "One", instructions: "", prompts: prompts)
    ])
    let stale = session.authenticationChallenge!
    session.consume([
      .authenticationChallenge(id: 2, name: "Two", instructions: "", prompts: prompts)
    ])
    session.respondAuthentication(stale, responses: ["stale"])
    XCTAssertEqual(session.authenticationChallenge?.requestID, 2)
    session.enterBackground()
    XCTAssertNil(session.authenticationChallenge)
    session.consume([
      .authenticationChallenge(id: 3, name: "Late", instructions: "", prompts: prompts)
    ])
    XCTAssertNil(session.authenticationChallenge)
  }

  func testAdvancedOptionsPersistAndExportWithoutAgentSocketOrCredentials() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ConnDock.Advanced.\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Hosts.store")
    let store = try HostLibrary(storeURL: url)
    let jump = try await store.saveHost(
      HostDraft(displayName: "Jump", hostname: "jump.invalid", username: "jump"))
    var draft = HostDraft(
      displayName: "Files", hostname: "internal.invalid", username: "files",
      authMethod: .keyboardInteractive)
    draft.connectionOptions = HostConnectionOptions(
      filesOnly: true, jumpHostID: jump.id, allowInteractive: true)
    let host = try await store.saveHost(draft)
    let reopened = try HostLibrary(storeURL: url)
    XCTAssertEqual(reopened.connectionOptions(for: host.id), draft.connectionOptions)
    let snapshot = try await ConfigurationSnapshot.capture(from: reopened)
    let other = try HostLibrary(memoryOnly: true)
    _ = try await other.importConfiguration(snapshot)
    let imported = try XCTUnwrap(other.hosts.first { $0.hostname == host.hostname })
    let importedJump = try XCTUnwrap(other.hosts.first { $0.hostname == jump.hostname })
    var expected = try XCTUnwrap(draft.connectionOptions)
    expected.jumpHostID = importedJump.id
    XCTAssertEqual(other.connectionOptions(for: imported.id), expected)
    XCTAssertNil(imported.credentialRef)
    let json = String(decoding: try snapshot.encoded(), as: UTF8.self)
    XCTAssertFalse(json.contains("agentSocket"))
    XCTAssertFalse(json.contains("privateKey"))
    XCTAssertEqual(imported.authMethod, .keyboardInteractive)
  }

  func testMissingNestedAndSelfJumpAreRejectedWithoutDirectFallback() async throws {
    let store = try HostLibrary(memoryOnly: true)
    var draft = HostDraft(displayName: "Target", hostname: "target.invalid", username: "test")
    draft.connectionOptions = HostConnectionOptions(jumpHostID: UUID())
    do {
      _ = try await store.saveHost(draft)
      XCTFail("missing jump")
    } catch {}
    draft.connectionOptions = HostConnectionOptions()
    let first = try await store.saveHost(draft)
    var edit = HostDraft(host: first)
    edit.connectionOptions = HostConnectionOptions(jumpHostID: first.id)
    do {
      _ = try await store.saveHost(edit)
      XCTFail("self jump")
    } catch {}
    var second = HostDraft(displayName: "Second", hostname: "second.invalid", username: "test")
    second.connectionOptions = HostConnectionOptions(jumpHostID: first.id)
    let nested = try await store.saveHost(second)
    draft.connectionOptions = HostConnectionOptions(jumpHostID: nested.id)
    do {
      _ = try await store.saveHost(draft)
      XCTFail("nested jump")
    } catch {}
  }

  func testReferencedJumpCannotBecomeIndirectOrBeDeleted() async throws {
    let store = try HostLibrary(memoryOnly: true)
    let first = try await store.saveHost(
      HostDraft(displayName: "A", hostname: "a.invalid", username: "u"))
    var draft = HostDraft(displayName: "B", hostname: "b.invalid", username: "u")
    draft.connectionOptions = HostConnectionOptions(jumpHostID: first.id)
    let second = try await store.saveHost(draft)
    let third = try await store.saveHost(
      HostDraft(displayName: "C", hostname: "c.invalid", username: "u"))
    var edit = HostDraft(host: first)
    edit.connectionOptions = HostConnectionOptions(jumpHostID: third.id)
    do {
      _ = try await store.saveHost(edit)
      XCTFail("Reverse chain")
    } catch HostLibraryError.jumpInUse {}
    do {
      try await store.deleteHost(first.id)
      XCTFail("Jump in use")
    } catch HostLibraryError.jumpInUse {}
    XCTAssertEqual(store.connectionOptions(for: second.id).jumpHostID, first.id)
    try await store.deleteHost(second.id)
    XCTAssertNil(store.connectionProfiles[second.id])
    XCTAssertTrue(try store.context.fetch(FetchDescriptor<StoredHostConnectionOptions>()).isEmpty)
    try await store.deleteHost(first.id)
  }

  func testAgentPreferencesAndRememberChoiceFollowHostLifecycle() async throws {
    let domain = "ConnDock.AgentTests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    let store = try HostLibrary(memoryOnly: true, cleanupDefaults: defaults)
    let row = try await store.saveHost(
      HostDraft(displayName: "", hostname: "a.invalid", username: "u", authMethod: .agent))
    let id = row.id
    func seed() {
      store.storeAgentAuthorization(Data([1]), for: id)
      store.setAgentSocket("/tmp/example", for: id)
    }
    func assertRemoved() {
      XCTAssertNil(defaults.object(forKey: "ssh.agent.directory.\(id.uuidString)"))
      XCTAssertNil(defaults.object(forKey: "ssh.agent.socket.\(id.uuidString)"))
    }
    seed()
    var edited = HostDraft(host: row)
    edited.authMethod = .password
    _ = try await store.saveHost(edited)
    assertRemoved()
    XCTAssertTrue(NewHostSheet.defaultRememberCredential(for: nil))
    XCTAssertFalse(NewHostSheet.defaultRememberCredential(for: row))
    seed()
    try await store.deleteHost(id)
    assertRemoved()
  }

  func testHostConnectionOptionsBackwardCompatibleDecodingAndBastionFields() throws {
    let legacyJSON = Data(#"{"filesOnly":true,"allowInteractive":true}"#.utf8)
    let legacy = try JSONDecoder().decode(HostConnectionOptions.self, from: legacyJSON)
    XCTAssertTrue(legacy.filesOnly)
    XCTAssertTrue(legacy.allowInteractive)
    XCTAssertFalse(legacy.bastionMode)
    XCTAssertNil(legacy.environmentBadge)

    let bastion = HostConnectionOptions(
      allowInteractive: true, bastionMode: true, environmentBadge: .production)
    let encoded = try JSONEncoder().encode(bastion)
    let decoded = try JSONDecoder().decode(HostConnectionOptions.self, from: encoded)
    XCTAssertEqual(decoded, bastion)
    XCTAssertTrue(decoded.isAdvanced)
  }

  func testMultiHopBackupAssetReuseAndInvalidRoutes() async throws {
    let library = try HostLibrary(memoryOnly: true)
    let entry = try await library.saveHost(
      HostDraft(displayName: "One", hostname: "one.invalid", username: "ops"))
    let relay = try await library.saveHost(
      HostDraft(displayName: "Two", hostname: "two.invalid", username: "ops"))
    var draft = HostDraft(
      displayName: "JumpServer", hostname: "gateway.invalid", port: 2222,
      username: "user@example.org", authMethod: .keyboardInteractive)
    var options = HostConnectionOptions(
      jumpHostID: entry.id, allowInteractive: true, bastionMode: true)
    options.additionalJumps = [relay.id]
    options.keepaliveSeconds = 30
    draft.connectionOptions = options
    let gateway = try await library.saveHost(draft)
    let asset = JumpAsset(name: "Test", address: "db.internal", account: "ops", group: "DB")
    let revision = gateway.syncRevision
    try library.updateAssets([asset], for: gateway, revision: revision)
    XCTAssertThrowsError(try library.updateAssets([], for: gateway, revision: revision))
    XCTAssertEqual(asset.target(via: gateway.target)?.username, "user@example.org@ops@db.internal")
    XCTAssertTrue(library.isJumpHost(relay.id))
    let snapshot = try await ConfigurationSnapshot.capture(from: library)
    XCTAssertEqual(snapshot.version, 2)
    let restored = try HostLibrary(memoryOnly: true)
    _ = try await restored.importConfiguration(ConfigurationSnapshot.decode(snapshot.encoded()))
    let restoredID = try XCTUnwrap(restored.hosts.first { $0.hostname == "gateway.invalid" }?.id)
    let route = restored.connectionOptions(for: restoredID)
    XCTAssertEqual(
      route.route.compactMap { restored.host($0)?.hostname }, ["one.invalid", "two.invalid"])
    XCTAssertEqual(route.assets, [asset])
    XCTAssertEqual(route.keepaliveSeconds, 30)
    options.additionalJumps = [entry.id]
    XCTAssertThrowsError(try options.validate())
    options.jumpHostID = nil
    XCTAssertThrowsError(try options.validate())
    options.additionalJumps = []
    options.keepaliveSeconds = 1
    XCTAssertThrowsError(try options.validate())
  }

  func testJumpAssetDirectoryIdentityMergingAndRecent() async throws {
    let suite = "ConnDock.AssetTest.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = try HostLibrary(memoryOnly: true, cleanupDefaults: defaults)
    let directory = library.jumpDirectory
    var draft = HostDraft(
      displayName: "Gateway", hostname: "jump.invalid", port: 2222, username: "tester")
    draft.connectionOptions = HostConnectionOptions(bastionMode: true)
    let host = try await library.saveHost(draft)
    let item = JumpAsset(
      name: "Local alias", address: "db.internal", account: "reader", group: "QA",
      accountName: "Read only")
    let old = library.connectionOptions(for: host.id)
    try library.updateAssets([item], for: host, revision: host.syncRevision)
    let options = library.connectionOptions(for: host.id)
    XCTAssertTrue(old.sameSession(as: options))
    let origin = "https://fixture.invalid"
    func remote() throws -> PermittedAsset {
      try JSONDecoder().decode(
        PermittedAsset.self,
        from: Data(
          #"{"id":"\#(UUID())","name":"Cloud","address":"db.internal","nodes":["Platform"]}"#.utf8))
    }
    let cloud = try remote()
    directory.refresh([cloud], origin: origin, for: host)
    directory.setAccounts(
      [
        JumpAccount(username: "reader", name: "Read only"),
        JumpAccount(username: "deploy", name: "Release"),
      ], for: cloud, gateway: host, origin: origin)
    let rows = directory.rows(for: host, options: options)
    XCTAssertEqual(rows.map(\.account), ["reader", "deploy"])
    let live = try XCTUnwrap(
      directory.rows(for: host, options: options, search: "release platform").first)
    XCTAssertEqual(live.target(via: host.target)?.username, "tester@deploy@db.internal")
    XCTAssertEqual(live.target(via: host.target)?.title, "Cloud")
    directory.remember(live, for: host, options: options)
    XCTAssertEqual(directory.rows(for: host, options: options).first, live)
    XCTAssertNil(JumpAssetDirectory(defaults: defaults).recent(for: host, options: options))
    directory.remember(item, for: host, options: options)
    XCTAssertEqual(JumpAssetDirectory(defaults: defaults).recent(for: host, options: options), item)
    directory.refresh([cloud, try remote()], origin: origin, for: host)
    XCTAssertNil(directory.recent(for: host, options: options))
    let workspace = WorkspaceState(library: library, trustDefaults: defaults)
    await workspace.openAsset(item, host: host)
    XCTAssertEqual(workspace.operationErrorKey, "jms.ambiguous")
    workspace.operationErrorKey = nil
    directory.clearOnline(host.id)
    XCTAssertEqual(workspace.assetRows(for: host, search: "QA only"), [item])
    try library.updateAssets([], for: host, revision: host.syncRevision)
    XCTAssertNil(JumpAssetDirectory(defaults: defaults).recent(for: host, options: options))
    await workspace.openAsset(item, host: host)
    XCTAssertEqual(workspace.operationErrorKey, "jms.changed")
    XCTAssertNil(workspace.selectedSession)
  }

  func testSiblingTransportRequiresReadyPinnedSameAssetAndCurrentCredentials() throws {
    let host = UUID()
    let gateway = ConnectionTarget(
      displayName: "", host: "jump.invalid", port: 2222,
      username: "user", usesPrivateKey: false)
    let asset = JumpAsset(name: "Test", address: "asset.invalid", account: "reader")
    let target = try XCTUnwrap(asset.target(via: gateway))
    let options = HostConnectionOptions(bastionMode: true)
    func make(_ source: UUID, revision: Int64 = 1) -> TerminalSession {
      let s = TerminalSession(
        id: UUID(), target: target, sourceHostID: source, connectionOptions: options)
      s.jumpAsset = asset
      s.reuseIdentity = .init(
        credential: "reference", revision: revision, fingerprint: "pinned", cacheRevision: 1)
      return s
    }
    let original = make(host)
    let next = make(host)
    original.consume([.stateChanged(state: .connected)])
    XCTAssertFalse(original.canShareTransport(with: next))
    original.consume([.output(data: Data("reader@test:~$ ".utf8))])
    XCTAssertTrue(original.canShareTransport(with: next))
    XCTAssertFalse(original.canShareTransport(with: make(UUID())))
    XCTAssertFalse(original.canShareTransport(with: make(host, revision: 2)))
    next.jumpAsset?.account = "other"
    XCTAssertFalse(original.canShareTransport(with: next))
    next.jumpAsset = asset
    next.jumpAsset?.remoteID = UUID()
    XCTAssertFalse(original.canShareTransport(with: next))
    next.jumpAsset = asset
    original.noteNetworkChange(available: false)
    XCTAssertFalse(original.canShareTransport(with: next))
    original.noteNetworkChange(available: true)
    XCTAssertFalse(original.canShareTransport(with: next))
    original.close()
    XCTAssertFalse(original.canShareTransport(with: next))
  }

  func testSFTPStartupIsScopedToDirectAssets() throws {
    let gateway = ConnectionTarget(
      displayName: "Gateway", host: "gateway.invalid", port: 2222, username: "tester",
      usesPrivateKey: false)
    let entry = JumpSSHMenu.Entry(name: "DB", address: "db.invalid", group: "")
    let menu = JumpAsset(name: entry.name, address: entry.address, account: "", menuEntry: entry)
    let asset = try XCTUnwrap(menu.directLogin("reader"))
    let direct = try XCTUnwrap(asset.target(via: gateway))

    func pending(
      _ target: ConnectionTarget, asset: JumpAsset? = nil, test: Bool = false,
      startup: AppPreferences.JumpFileStartup = .defaultValue, used: Bool = false,
      requested: Bool = false, filesOnly: Bool = false
    ) -> Bool {
      let session = TerminalSession(
        id: UUID(), target: target, isConnectionTest: test,
        connectionOptions: HostConnectionOptions(filesOnly: filesOnly, bastionMode: true))
      session.jumpAsset = asset
      session.configureAssetFiles(startup: startup, previouslyUsed: used, requested: requested)
      return session.pendingAssetFiles
    }

    XCTAssertTrue(pending(direct, asset: asset))
    XCTAssertTrue(pending(direct))
    XCTAssertTrue(pending(direct, filesOnly: true))
    XCTAssertFalse(pending(gateway))
    XCTAssertFalse(pending(gateway, asset: menu, requested: true))
    XCTAssertFalse(pending(direct, test: true))
    XCTAssertFalse(pending(direct, startup: .manual))
    XCTAssertTrue(pending(direct, startup: .manual, requested: true))
    XCTAssertFalse(pending(direct, startup: .previous))
    XCTAssertTrue(pending(direct, startup: .previous, used: true))
  }

  func testAssetStageDoesNotTreatBannerOrMenuAsShell() {
    let target = ConnectionTarget(
      displayName: "Alias", host: "gateway.invalid", port: 2222, username: "user@reader@db.invalid",
      usesPrivateKey: false)
    let session = TerminalSession(
      id: UUID(), target: target, connectionOptions: HostConnectionOptions(bastionMode: true))
    var connected = 0
    session.onConnected = { connected += 1 }
    session.consume([
      .stateChanged(state: .connected), .output(data: Data("Welcome to JumpServer\r\nOpt> ".utf8)),
    ])
    XCTAssertEqual(session.assetStage, .waiting)
    XCTAssertFalse(session.terminalReady)
    XCTAssertFalse(TerminalSession.looksLikePrompt("Loading 100%"))
    XCTAssertFalse(TerminalSession.looksLikePrompt("########"))
    XCTAssertEqual(connected, 0)
    session.consume([
      .output(data: Data("\r\n\u{1B}[32mreader@db".utf8)),
      .output(data: Data(":~$ \u{1B}[0m".utf8)),
    ])
    XCTAssertEqual(session.assetStage, .ready)
    XCTAssertTrue(session.terminalReady)
    XCTAssertEqual(connected, 1)
    session.consume([
      .output(data: Data("permission denied".utf8)),
      .ended(reason: .remote, error: nil, exitStatus: 0),
    ])
    XCTAssertNil(session.localErrorKey)
    XCTAssertNotNil(session.lastTerminalOutputAt)
    XCTAssertNotNil(session.endedAt)
    XCTAssertEqual(connected, 1)
  }

  func testAmbiguousAccountsAndStaleGrantsDoNotConnect() async throws {
    let suite = "ConnDock.Ambiguity.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = try HostLibrary(memoryOnly: true, cleanupDefaults: defaults)
    var draft = HostDraft(displayName: "Test", hostname: "gateway.invalid", username: "user")
    draft.connectionOptions = HostConnectionOptions(bastionMode: true)
    let host = try await library.saveHost(draft)
    let id = UUID()
    let asset = JumpAsset(name: "Database", address: "db.invalid", account: "reader", remoteID: id)
    try library.updateAssets([asset], for: host, revision: host.syncRevision)
    let remote = try JSONDecoder().decode(
      PermittedAsset.self, from: Data(#"{"id":"\#(id)","name":"db","address":"db.invalid"}"#.utf8))
    let origin = "https://gateway.invalid"
    let client = try JumpServerClient(origin: origin, token: "test", scheme: .bearer) { _ in
      Data(
        #"{"id":"\#(id)","address":"db.invalid","permed_accounts":[{"id":"\#(UUID())","username":"reader","name":"Reader"},{"id":"\#(UUID())","username":"reader","name":"Reader"}]}"#
          .utf8)
    }
    let accounts = try await client.accounts(for: remote)
    XCTAssertTrue(try XCTUnwrap(accounts.first).ambiguous)
    let directory = library.jumpDirectory
    directory.refresh([remote], origin: origin, for: host)
    directory.setAccounts(accounts, for: remote, gateway: host, origin: origin)
    let workspace = WorkspaceState(library: library, trustDefaults: defaults)
    await workspace.openAsset(asset, host: host)
    XCTAssertEqual(workspace.operationErrorKey, "jms.accountConflict")
    XCTAssertFalse(workspace.showNewHost)
    XCTAssertNil(workspace.selectedSession)
    directory.setAccounts([], for: remote, gateway: host, origin: origin)
    XCTAssertEqual(directory.issue(for: asset, host: host), "jms.accountGone")
    directory.deny("jms.noSSH", item: remote, host: host, origin: origin)
    XCTAssertEqual(directory.issue(for: asset, host: host), "jms.noSSH")
    directory.refresh([], origin: origin, for: host)
    XCTAssertEqual(directory.issue(for: asset, host: host), "jms.notListed")
    directory.clearOnline(host.id)
    XCTAssertNil(directory.issue(for: asset, host: host))
  }

  func testAssetRecentHistoryFoldsFlagsAndIsolatedFileVisits() async throws {
    let suite = "ConnDock.AssetHistory.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = try HostLibrary(memoryOnly: true, cleanupDefaults: defaults)
    var draft = HostDraft(displayName: "Test", hostname: "gateway.invalid", username: "user")
    draft.connectionOptions = HostConnectionOptions(bastionMode: true)
    let host = try await library.saveHost(draft)
    let first = JumpAsset(
      name: "Alpha", address: "db.invalid", account: "reader", group: "Office / DB", note: "Finance"
    )
    let second = JumpAsset(
      name: "Beta", address: "db.invalid", account: "writer", group: "Office / DB")
    try library.updateAssets([first, second], for: host, revision: host.syncRevision)
    try library.markConnected(host.id)
    let directory = library.jumpDirectory
    let options = library.connectionOptions(for: host.id)
    directory.remember(first, for: host, options: options)
    directory.remember(second, for: host, options: options)
    let workspace = WorkspaceState(library: library, trustDefaults: defaults)
    XCTAssertEqual(
      workspace.recentDestinations().compactMap { $0.asset?.account }, ["writer", "reader"])
    XCTAssertEqual(workspace.recentDestinations(search: "finance").first?.asset, first)
    directory.toggleGroup("Office/DB", host: host, saved: options.assets)
    let restored = JumpAssetDirectory(defaults: defaults)
    XCTAssertEqual(restored.recentItems(for: host, options: options).count, 2)
    workspace.expandedGateways.insert(host.id)
    XCTAssertTrue(
      WorkspaceState(library: library, trustDefaults: defaults).expandedGateways.contains(host.id))
    let folded = JumpAssetSection.build(options.assets, collapsed: restored.collapsed(for: host.id))
    XCTAssertEqual(folded.map(\.name), ["Office", "Office/DB"])
    XCTAssertEqual(folded.map(\.count), [2, 2])
    XCTAssertEqual(
      JumpAssetSection.build(options.assets, collapsed: []).compactMap(\.asset), options.assets)
    workspace.toggleAsset(first, host: host, pin: true)
    workspace.toggleAsset(first, host: host, pin: false)
    let saved = library.connectionOptions(for: host.id).assets
    XCTAssertEqual(saved.first?.favorite, true)
    XCTAssertEqual(JumpAssetSection.build(saved, collapsed: ["Office"]).first?.asset?.id, first.id)
    let prefs = AppPreferences(defaults: defaults)
    XCTAssertEqual(prefs.jumpFileStartup, .afterLogin)
    prefs.jumpFileStartup = .manual
    XCTAssertEqual(AppPreferences(defaults: defaults).jumpFileStartup, .manual)
    XCTAssertFalse(prefs.rememberJumpPath)
    prefs.jumpFileStartup = .previous
    XCTAssertEqual(AppPreferences(defaults: defaults).jumpFileStartup, .previous)
    directory.usedDirectory(for: first, host: host, options: options, path: "/reports")
    XCTAssertEqual(
      directory.lastDirectory(for: first, host: host, options: options).path, "/reports")
    XCTAssertFalse(directory.lastDirectory(for: second, host: host, options: options).used)
    XCTAssertFalse(restored.lastDirectory(for: first, host: host, options: options).used)
    try library.updateAssets([second], for: host, revision: host.syncRevision)
    XCTAssertFalse(directory.lastDirectory(for: first, host: host, options: options).used)
    XCTAssertEqual(workspace.recentDestinations().compactMap { $0.asset?.account }, ["writer"])
  }

  func testAssetSearchIndexNarrowsAndResetsOnRefresh() async throws {
    let library = try HostLibrary(memoryOnly: true)
    var draft = HostDraft(displayName: "Test", hostname: "gateway.invalid", username: "user")
    draft.connectionOptions = HostConnectionOptions(bastionMode: true)
    let host = try await library.saveHost(draft)
    let directory = library.jumpDirectory
    let options = library.connectionOptions(for: host.id)
    let decoder = JSONDecoder()
    let remote = try (0..<5000).map { i in
      try decoder.decode(
        PermittedAsset.self,
        from: Data(
          #"{"id":"\#(UUID())","name":"Node-\#(i)","address":"host\#(i).invalid","nodes":["Office / DB"]}"#
            .utf8))
    }
    directory.refresh(remote, origin: "https://gateway.invalid", for: host)
    let start = ContinuousClock.now
    let all = directory.rows(for: host, options: options, search: "office node-49")
    let indexed = ContinuousClock.now
    let narrow = directory.rows(for: host, options: options, search: "Office node-4999")
    let finished = ContinuousClock.now
    print(
      "AssetSearch 5000 build", start.duration(to: indexed), "narrow",
      indexed.duration(to: finished))
    XCTAssertEqual(all.count, 111)
    XCTAssertEqual(narrow.count, 1)
    XCTAssertEqual(directory.rows(for: host, options: options, search: "Office node-49"), all)
    XCTAssertEqual(directory.refresh(remote, origin: "https://gateway.invalid", for: host), .init())
    let diff = directory.refresh(
      Array(remote.prefix(1)), origin: "https://gateway.invalid", for: host)
    XCTAssertEqual(diff.removed, 4999)
    XCTAssertTrue(directory.rows(for: host, options: options, search: "Office node-49").isEmpty)
  }

  func testAssetLoginDiagnosticsForFragmentedEarlyFailures() {
    let target = ConnectionTarget(
      displayName: "Alias", host: "jump.invalid", port: 2222, username: "tester@reader@db.internal",
      usesPrivateKey: false)
    for (message, key) in [
      ("Account not found", "jms.wrongAccount"), ("没有匹配的资产", "jms.missingAsset"),
      ("permission denied", "jms.accessDenied"), ("认证失败", "jms.authentication"),
      ("", "jms.earlyClose"),
    ] {
      let session = TerminalSession(
        id: UUID(), target: target, connectionOptions: HostConnectionOptions(bastionMode: true))
      XCTAssertEqual(session.displayEndpoint, "reader@db.internal")
      var published = false
      session.onConnected = { published = true }
      session.consume([.stateChanged(state: .connected)])
      for byte in message.utf8 { session.consume([.output(data: Data([byte]))]) }
      session.consume([.ended(reason: .remote, error: nil, exitStatus: nil)])
      XCTAssertEqual(session.localErrorKey, key)
      XCTAssertEqual(session.failureStage, "jms.assetLogin")
      XCTAssertFalse(published)
    }
  }

  func testBastionNetworkAndSleepEventsKeepTabAndRequireConfirmation() throws {
    let workspace = WorkspaceState()
    let tab = workspace.selection
    let gatewayID = UUID()
    workspace.expandedGateways.insert(gatewayID)
    let target = ConnectionTarget(
      displayName: "Gateway", host: "example.invalid", port: 2222, username: "tester",
      usesPrivateKey: false)
    workspace.connect(
      target: target, authentication: .password(password: ""),
      options: HostConnectionOptions(bastionMode: true))
    let session = try XCTUnwrap(workspace.selectedSession)
    defer { session.close() }
    session.consume([.stateChanged(state: .connected)])
    workspace.networkChanged(available: true, initial: true)
    XCTAssertFalse(session.needsManualCheck)
    workspace.networkChanged(available: false)
    XCTAssertFalse(workspace.networkAvailable)
    XCTAssertFalse(session.canSendInput)
    session.send([65])
    XCTAssertEqual(session.sentBytes, 0)
    XCTAssertTrue(session.needsManualCheck)
    workspace.systemWillSleep()
    XCTAssertFalse(session.canSendInput)
    workspace.networkChanged(available: true)
    XCTAssertFalse(session.canSendInput)
    workspace.systemDidWake()
    XCTAssertTrue(session.canSendInput)
    workspace.networkChanged(available: false)
    workspace.systemWillSleep()
    workspace.systemDidWake()
    XCTAssertFalse(session.canSendInput)
    workspace.networkChanged(available: true)
    XCTAssertTrue(session.canSendInput)
    XCTAssertEqual(workspace.selection, tab)
    XCTAssertTrue(workspace.expandedGateways.contains(gatewayID))
    XCTAssertTrue(session.needsManualCheck)
    XCTAssertEqual(session.sentBytes, 0)
    XCTAssertEqual(session.health, .idle)
    session.consume([.output(data: Data([65]))])
    XCTAssertFalse(session.needsManualCheck)
    workspace.networkChanged(available: true)
    XCTAssertTrue(session.needsManualCheck)
    session.consume([.ended(reason: .failure, error: .connectionLost, exitStatus: nil)])
    XCTAssertEqual(session.localErrorKey, "jms.transportLost")
    XCTAssertFalse(session.waitingToReconnect)
  }

  func testBastionNetworkChangeAndFailureStage() {
    let target = ConnectionTarget(
      displayName: "Gateway", host: "jump.invalid", port: 2222, username: "ops",
      usesPrivateKey: false)
    let session = TerminalSession(
      id: UUID(), target: target, connectionOptions: HostConnectionOptions(bastionMode: true))
    session.consume([.stateChanged(state: .connected)])
    session.prepareForSleep()
    XCTAssertFalse(session.canSendInput)
    session.resumeAfterSleep()
    XCTAssertTrue(session.needsManualCheck)
    XCTAssertEqual(session.health, .idle)
    session.consume([.ended(reason: .failure, error: .connectionLost, exitStatus: nil)])
    XCTAssertEqual(session.failureStage, "route.transportInterrupted")
    XCTAssertFalse(session.isActive)
  }

  func testJumpServerOriginPaginationAndPermittedAccounts() async throws {
    for invalid in [
      "http://fixture.invalid", "https://user@fixture.invalid", "https://fixture.invalid/path",
      "https://fixture.invalid?next=1",
    ] {
      XCTAssertThrowsError(try JumpServerClient(origin: invalid, token: "test", scheme: .bearer))
    }
    XCTAssertThrowsError(
      try JumpServerClient(origin: "https://fixture.invalid", token: "a\nb", scheme: .bearer))
    let id = UUID().uuidString.lowercased()
    let group = UUID().uuidString
    let client = try JumpServerClient(
      origin: "https://fixture.invalid", token: "test", scheme: .bearer
    ) { request in
      let url = try XCTUnwrap(request.url)
      XCTAssertEqual(url.host, "fixture.invalid")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
      let base = "/api/v1/perms/users/self/"
      if url.path == base + "assets" && url.query?.contains("offset=0") == true {
        return Data(
          #"{"count":2,"next":"https://other.invalid/","results":[{"id":"\#(id)","name":"db","address":"db.internal","nodes":["\#(group)"]}]}"#
            .utf8)
      }
      if url.path == base + "assets" {
        XCTAssertTrue(url.query?.contains("offset=1") == true)
        return Data(
          #"{"count":2,"results":[{"id":"\#(UUID())","name":"offline","address":"a.internal","is_active":false}]}"#
            .utf8)
      }
      if url.path == base + "nodes" {
        return Data(#"[{"id":"\#(group)","full_value":"Office / DB"}]"#.utf8)
      }
      XCTAssertEqual(url.path, base + "assets/" + id)
      return Data(
        #"{"id":"\#(id)","address":"db.internal","permed_protocols":[{"name":"ssh"}],"permed_accounts":[{"name":"Operations","username":"ops"},{"name":"Operations","username":"ops"},{"username":"invalid@user"}]}"#
          .utf8)
    }
    let assets = try await client.assets()
    XCTAssertEqual(assets.count, 1)
    let db = try XCTUnwrap(assets.first)
    XCTAssertEqual(db.groups, ["Office / DB"])
    let accounts = try await client.accounts(for: db)
    XCTAssertEqual(accounts.map(\.username), ["ops"])
    XCTAssertEqual(accounts.first?.label("%@ (%@)"), "Operations (ops)")
  }

  func testJumpServerRejectsChangedAddressAndMissingSSH() async throws {
    let id = UUID()
    let row = try JSONDecoder().decode(
      PermittedAsset.self,
      from: Data(
        #"{"id":"\#(id)","address":"db.internal","name":"DB"}"#.utf8))
    for (address, expected) in [("other.internal", "jms.changed"), ("db.internal", "jms.noSSH")] {
      let client = try JumpServerClient(
        origin: "https://gateway.invalid", token: "fixture", scheme: .token
      ) { request in
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Token fixture")
        return Data(
          #"{"id":"\#(id)","address":"\#(address)","permed_accounts":[{"username":"user"}],"permed_protocols":[{"name":"rdp"}]}"#
            .utf8)
      }
      do {
        _ = try await client.accounts(for: row)
        XCTFail("Unexpectedly offered an SSH account")
      } catch let issue as JumpServerClient.Issue {
        XCTAssertEqual(issue.key, expected)
      }
    }
  }

  func testQuickConnectParserSupportsStandardSSHAndJumpServerFormats() throws {
    let emailAsset = try XCTUnwrap(
      QuickConnectSpec.parse("dev@corp.example@root@db.test@jump.test"))
    XCTAssertTrue(emailAsset.isJumpServerFormat)
    XCTAssertEqual(emailAsset.port, 2222)
    XCTAssertEqual(QuickConnectSpec.parse("ssh -p 22 ops@root@db.test@jump.test")?.port, 22)
    XCTAssertEqual(QuickConnectSpec.parse("ops@root@db.test@jump.test:2200")?.port, 2200)
    let basic = try XCTUnwrap(QuickConnectSpec.parse("root@10.0.0.5"))
    XCTAssertEqual(basic.username, "root")
    XCTAssertEqual(basic.host, "10.0.0.5")
    XCTAssertEqual(basic.port, 22)
    XCTAssertFalse(basic.isJumpServerFormat)

    let email = try XCTUnwrap(QuickConnectSpec.parse("alice@corp.com@10.0.0.5"))
    XCTAssertEqual(email.username, "alice@corp.com")
    XCTAssertFalse(email.isJumpServerFormat)
    XCTAssertFalse(email.suggestedOptions.bastionMode)
    XCTAssertFalse(email.suggestedOptions.allowInteractive)
    for username in ["alice@@server", "@root@server", "alice@root@", "a@b@c@d"] {
      XCTAssertFalse(
        QuickConnectSpec(username: username, host: "jump", port: 22).isJumpServerFormat)
    }

    let withFlag = try XCTUnwrap(QuickConnectSpec.parse("ssh -p 2222 ops@prod.example.com"))
    XCTAssertEqual(withFlag.username, "ops")
    XCTAssertEqual(withFlag.host, "prod.example.com")
    XCTAssertEqual(withFlag.port, 2222)

    let ipv6 = try XCTUnwrap(QuickConnectSpec.parse("admin@[::1]:2200"))
    XCTAssertEqual(ipv6.host, "::1")
    XCTAssertEqual(ipv6.port, 2200)

    let jumpServer = try XCTUnwrap(
      QuickConnectSpec.parse("alice@root@10.0.1.25@jump.corp.com:2222"))
    XCTAssertEqual(jumpServer.username, "alice@root@10.0.1.25")
    XCTAssertEqual(jumpServer.host, "jump.corp.com")
    XCTAssertEqual(jumpServer.port, 2222)
    XCTAssertTrue(jumpServer.isJumpServerFormat)
    XCTAssertTrue(jumpServer.suggestedOptions.bastionMode)
    XCTAssertTrue(jumpServer.suggestedOptions.allowInteractive)

    XCTAssertNil(QuickConnectSpec.parse("just-a-hostname"))
    XCTAssertNil(QuickConnectSpec.parse("user@host:0"))
    XCTAssertNil(QuickConnectSpec.parse("ssh -o StrictHostKeyChecking=no user@host"))
  }
}
