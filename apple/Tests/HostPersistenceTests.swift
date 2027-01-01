import Foundation
import XCTest

@testable import ConnDockKit

private actor TestCredentialStorage: CredentialStorage {
  var items: [String: SavedCredential] = [:]
  var rejectWrites = false
  var rejectDeletes = false
  private var pauseWrite = false
  private var paused: CheckedContinuation<Void, Never>?
  func suspendNextWrite() { pauseWrite = true }
  func resume() {
    paused?.resume()
    paused = nil
  }
  func waitUntilPaused() async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while paused == nil {
      guard ContinuousClock.now < deadline else { throw CredentialStorageError.unavailable }
      try await Task.sleep(for: .milliseconds(5))
    }
  }
  func store(_ value: SavedCredential, reference: String) async throws {
    items[reference] = value
    if pauseWrite {
      pauseWrite = false
      await withCheckedContinuation { paused = $0 }
    }
    if rejectWrites { throw CredentialStorageError.unavailable }
  }
  func load(reference: String) -> SavedCredential? { items[reference] }
  func delete(reference: String) async throws {
    if reference == "paused" { await withCheckedContinuation { paused = $0 } }
    if rejectDeletes { throw CredentialStorageError.unavailable }
    items.removeValue(forKey: reference)
  }
  func setRejectWrites() { rejectWrites = true }
  func setRejectDeletes(_ value: Bool) { rejectDeletes = value }
}

@MainActor
final class HostPersistenceTests: XCTestCase {
  #if os(macOS)
    func testStartPagePrefersFavoritesThenRecentHostsWithoutDuplicates() {
      let hosts = (0..<5).map { index in
        StoredHost(
          displayName: "h\(index)", hostname: "fixture.invalid", port: 22,
          username: "test", authMethod: .password)
      }
      hosts[3].favorite = true
      let result = DesktopStartView.frequentHosts(hosts: hosts, recent: [hosts[3], hosts[2]])
      XCTAssertEqual(result.map(\.id), [hosts[3].id, hosts[2].id, hosts[0].id])
      let pinned = DesktopStartView.frequentHosts(
        hosts: hosts, recent: [hosts[2]], pins: [UUID(), hosts[4].id, hosts[4].id, hosts[1].id])
      XCTAssertEqual(pinned.map(\.id), [hosts[4].id, hosts[1].id, hosts[3].id])
      XCTAssertTrue(DesktopStartView.frequentHosts(hosts: [], recent: []).isEmpty)
    }

    func testQuickConnectRanksExactAndPrefixBeforeRecentWithoutChangingLibraryOrder() {
      func host(_ name: String) -> StoredHost {
        StoredHost(
          displayName: name, hostname: "fixture.invalid", port: 22,
          username: "test", authMethod: .password)
      }
      let recent = host("my-web")
      recent.lastConnectedAt = Date()
      let prefix = host("web-east")
      let favorite = host("my-web-2")
      favorite.favorite = true
      let exact = host("Web")
      let hosts = [recent, prefix, favorite, exact]
      XCTAssertEqual(
        HostSearch.ranked(hosts, query: "web").map(\.id),
        [exact.id, prefix.id, recent.id, favorite.id])
      XCTAssertEqual(
        HostSearch.ranked(hosts, query: "").map(\.id),
        [recent.id, favorite.id, prefix.id, exact.id])
      XCTAssertEqual(hosts.map(\.id), [recent.id, prefix.id, favorite.id, exact.id])
    }
  #endif

  private func isolatedDefaults() throws -> (UserDefaults, String) {
    let domain = "ConnDock.StoreTests.\(UUID().uuidString)"
    return (try XCTUnwrap(UserDefaults(suiteName: domain)), domain)
  }

  func testDiskReopenPersistsMetadataAndKeepsSecretsOutsideSwiftData() async throws {
    let (defaults, domain) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: domain) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ConnDock.StoreTests.\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    // Do not unlink SQLite files while SwiftData retains open store handles.
    // This per-run temporary directory contains metadata, never credentials.
    let vault = TestCredentialStorage()
    let secret = UUID().uuidString + UUID().uuidString
    let store = try HostLibrary(
      storeURL: folder.appendingPathComponent("hosts.store"), vault: vault,
      cleanupDefaults: defaults)
    let group = try store.createGroup(name: "Test group")
    var draft = HostDraft(
      displayName: "Saved connection", hostname: "example.invalid", username: "tester")
    draft.groupID = group.id
    let saved = try await store.saveHost(
      draft, credential: .password(secret), rememberCredential: true)
    let reference = try XCTUnwrap(saved.credentialRef)
    let credential = try await store.credential(for: saved)
    XCTAssertEqual(credential, .password(secret))
    let reopened = try HostLibrary(
      storeURL: folder.appendingPathComponent("hosts.store"), vault: vault,
      cleanupDefaults: defaults)
    XCTAssertEqual(reopened.hosts.count, 1)
    XCTAssertEqual(reopened.hosts.first?.id, saved.id)
    XCTAssertEqual(reopened.hosts.first?.groupID, group.id)
    XCTAssertEqual(reopened.hosts.first?.credentialRef, reference)
    for file in try FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: nil)
    {
      let bytes = try Data(contentsOf: file)
      XCTAssertNil(
        bytes.range(of: Data(secret.utf8)), "SwiftData files must never contain an SSH password")
    }
  }

  func testIdentityChangeInvalidatesSavedCredentialAndGroupDeletionPreservesHost() async throws {
    let (defaults, domain) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: domain) }
    let vault = TestCredentialStorage()
    let store = try HostLibrary(memoryOnly: true, vault: vault, cleanupDefaults: defaults)
    let group = try store.createGroup(name: "Test group")
    var draft = HostDraft(displayName: "Saved", hostname: "example.invalid", username: "tester")
    draft.groupID = group.id
    let saved = try await store.saveHost(
      draft, credential: .password(UUID().uuidString), rememberCredential: true)
    let oldReference = try XCTUnwrap(saved.credentialRef)
    var changed = HostDraft(host: saved)
    changed.hostname = "other.invalid"
    let updated = try await store.saveHost(changed, rememberCredential: true)
    XCTAssertNil(updated.credentialRef, "A secret must not silently follow a changed SSH identity")
    let oldCredential = await vault.load(reference: oldReference)
    XCTAssertNil(oldCredential)
    try store.deleteGroup(group.id)
    XCTAssertEqual(store.hosts.count, 1)
    XCTAssertNil(store.hosts.first?.groupID)
  }

  func testCredentialWriteFailureCannotCommitHostAndStaleEditsAreRejected() async throws {
    let (defaults, domain) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: domain) }
    let vault = TestCredentialStorage()
    let store = try HostLibrary(memoryOnly: true, vault: vault, cleanupDefaults: defaults)
    let draft = HostDraft(displayName: "Saved", hostname: "example.invalid", username: "tester")
    await vault.setRejectWrites()
    do {
      _ = try await store.saveHost(
        draft, credential: .password(UUID().uuidString), rememberCredential: true)
      XCTFail("A failed Keychain write must fail the save")
    } catch {}
    XCTAssertTrue(store.hosts.isEmpty)
    let itemsAfterFailure = await vault.items.count
    XCTAssertEqual(itemsAfterFailure, 0)
    let saved = try await store.saveHost(draft)
    let stale = HostDraft(host: saved)
    try store.toggleFavorite(saved.id)
    do {
      _ = try await store.saveHost(stale)
      XCTFail("A stale edit must not overwrite a newer configuration")
    } catch HostLibraryError.conflict {}
  }

  func testSearchFavoritesAndDeletionUseRealPersistedRows() async throws {
    let (defaults, domain) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: domain) }
    let store = try HostLibrary(
      memoryOnly: true, vault: TestCredentialStorage(), cleanupDefaults: defaults)
    let saved = try await store.saveHost(
      HostDraft(displayName: "中文 Server", hostname: "example.invalid", username: "tester"))
    XCTAssertEqual(store.matching(search: "server").map(\.id), [saved.id])
    XCTAssertTrue(store.matching(favoritesOnly: true).isEmpty)
    try store.toggleFavorite(saved.id)
    XCTAssertEqual(store.matching(favoritesOnly: true).count, 1)
    try store.markConnected(saved.id)
    XCTAssertEqual(store.matching(recentOnly: true).count, 1)
    let other = try await store.saveHost(
      HostDraft(displayName: "中文 SERVER", hostname: "other.invalid", username: "tester"))
    XCTAssertTrue(store.duplicateTitles.contains(saved.title.lowercased()))
    try await store.deleteHost(other.id)
    XCTAssertTrue(store.duplicateTitles.isEmpty)
    try await store.deleteHost(saved.id)
    XCTAssertTrue(store.hosts.isEmpty)
  }

  func testCredentialRemovalRetriesAfterKeychainFailureAndGroupEditsDetectConflicts() async throws {
    let (defaults, domain) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: domain) }
    let vault = TestCredentialStorage()
    let store = try HostLibrary(memoryOnly: true, vault: vault, cleanupDefaults: defaults)
    let saved = try await store.saveHost(
      HostDraft(displayName: "Saved", hostname: "example.invalid", username: "tester"),
      credential: .password(UUID().uuidString), rememberCredential: true)
    let reference = try XCTUnwrap(saved.credentialRef)
    await vault.setRejectDeletes(true)
    try await store.deleteHost(saved.id)
    XCTAssertTrue(store.hosts.isEmpty)
    XCTAssertTrue(store.cleanupPending)
    await vault.setRejectDeletes(false)
    await store.retryCredentialCleanup()
    XCTAssertFalse(store.cleanupPending)
    let remaining = await vault.load(reference: reference)
    XCTAssertNil(remaining)

    let group = try store.createGroup(name: "Original")
    let originalRevision = group.syncRevision
    try store.renameGroup(group.id, name: "Renamed", expectedRevision: originalRevision)
    XCTAssertThrowsError(
      try store.renameGroup(group.id, name: "Stale", expectedRevision: originalRevision))
    XCTAssertThrowsError(try store.createGroup(name: "renamed"))
    XCTAssertEqual(store.groups.first?.name, "Renamed")
  }

  func testCancelledSaveRetiresNewKeyAndFlushesDeferredConnections() async throws {
    let (defaults, domain) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: domain) }
    let vault = TestCredentialStorage()
    let store = try HostLibrary(memoryOnly: true, vault: vault, cleanupDefaults: defaults)
    let host = try await store.saveHost(
      HostDraft(displayName: "before", hostname: "a.invalid", username: "u"),
      credential: .password(UUID().uuidString), rememberCredential: true)
    let original = host.credentialRef
    XCTAssertTrue(NewHostSheet.defaultRememberCredential(for: host))
    await vault.suspendNextWrite()
    let saving = Task {
      var draft = HostDraft(host: host)
      draft.displayName = "after"
      _ = try await store.saveHost(
        draft, credential: .password(UUID().uuidString), rememberCredential: true)
    }
    try await vault.waitUntilPaused()
    try store.markConnected(host.id)
    let latest = Date()
    try store.markConnected(host.id)
    XCTAssertNil(host.lastConnectedAt)
    saving.cancel()
    await vault.resume()
    do {
      try await saving.value
      XCTFail("Cancelled save")
    } catch is CancellationError {}
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.lastConnectedAt), latest)
    XCTAssertFalse(store.context.hasChanges)
    XCTAssertEqual(host.displayName, "before")
    XCTAssertEqual(host.credentialRef, original)
    let count = await vault.items.count
    XCTAssertEqual(count, 1)
  }

  func testHostAndBackupRejectInvalidLabelsAndEmbeddedPorts() async throws {
    let store = try HostLibrary(memoryOnly: true)
    _ = try await store.saveHost(
      HostDraft(displayName: "valid", hostname: "a.invalid", username: "u"))
    let original = try await ConfigurationSnapshot.capture(from: store)
    let password = UUID().uuidString
    let encrypted = try ConfigurationArchiveCryptor.sealSnapshot(original, password: password)
    var snapshot = try ConfigurationArchiveCryptor.openSnapshot(encrypted, password: password)
    for text in ["A\tB", "A\u{202e}B", "A\u{2029}B"] {
      XCTAssertThrowsError(try store.createGroup(name: text))
      do {
        _ = try await store.saveHost(
          HostDraft(displayName: text, hostname: "a.invalid", username: "u"))
        XCTFail("Invalid name")
      } catch HostLibraryError.invalidHost {}
      snapshot.hosts[0].configuration.displayName = text
      XCTAssertThrowsError(try snapshot.validate())
    }
    snapshot.hosts[0].configuration.displayName = "ok"
    snapshot.hosts[0].configuration.hostname = "example.invalid:2222"
    XCTAssertThrowsError(try snapshot.validate())
    XCTAssertFalse(HostDraft.validHostname("example.invalid:2222"))
    XCTAssertTrue(HostDraft.validHostname("2001:db8::1"))
  }

  func testRetireMergesConcurrentFailuresAndDropsReferencedPendingItems() async throws {
    let (defaults, domain) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: domain) }
    let vault = TestCredentialStorage()
    let store = try HostLibrary(memoryOnly: true, vault: vault, cleanupDefaults: defaults)
    let row = try await store.saveHost(
      HostDraft(displayName: "A", hostname: "a.invalid", username: "u"),
      credential: .password(UUID().uuidString), rememberCredential: true)
    let key = "credentials.pendingDeletion.v1"
    let first = Task { await store.retire("paused") }
    try await vault.waitUntilPaused()
    await vault.setRejectDeletes(true)
    await store.retire("failed")
    await vault.setRejectDeletes(false)
    await vault.resume()
    await first.value
    XCTAssertEqual(defaults.stringArray(forKey: key), ["failed"])
    defaults.set(["failed", try XCTUnwrap(row.credentialRef)], forKey: key)
    await store.retryCredentialCleanup()
    XCTAssertFalse(store.cleanupPending)
    let saved = try await store.credential(for: row)
    XCTAssertNotNil(saved)
  }

  func testMoveHostBetweenGroupsAndUngrouped() async throws {
    let (defaults, domain) = try isolatedDefaults()
    defer { defaults.removePersistentDomain(forName: domain) }
    let store = try HostLibrary(
      memoryOnly: true, vault: TestCredentialStorage(), cleanupDefaults: defaults)
    let group = try store.createGroup(name: "Production")
    let saved = try await store.saveHost(
      HostDraft(displayName: "Web-01", hostname: "web.example.invalid", username: "ops"),
      credential: nil, rememberCredential: false)
    XCTAssertNil(store.host(saved.id)?.groupID)

    XCTAssertTrue(store.matching(search: "Production").isEmpty)
    try store.moveHost(saved.id, toGroup: group.id)
    XCTAssertEqual(store.matching(search: "production ops@web").map(\.id), [saved.id])
    try store.renameGroup(group.id, name: "Staging", expectedRevision: group.syncRevision)
    XCTAssertTrue(store.matching(search: "Production").isEmpty)
    XCTAssertEqual(store.matching(search: "staging").map(\.id), [saved.id])
    XCTAssertEqual(store.host(saved.id)?.groupID, group.id)

    try store.moveHost(saved.id, toGroup: nil)
    XCTAssertTrue(store.matching(search: "staging").isEmpty)
    XCTAssertNil(store.host(saved.id)?.groupID)

    XCTAssertThrowsError(try store.moveHost(saved.id, toGroup: UUID()))
  }
}
