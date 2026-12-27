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

  func testQuickConnectParserSupportsStandardSSHAndJumpServerFormats() throws {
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
