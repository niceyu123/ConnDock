import Foundation
import SSHCoreBridge
import XCTest

@testable import ConnDockKit

#if os(macOS)
  import AppKit
  import SwiftUI
#endif

private final class TestRemoteFile: RemoteFile, @unchecked Sendable {
  override func size() -> UInt64? { 0 }
  override func readChunk() async throws -> Data { Data() }
  override func writeChunk(bytes: Data) async throws {}
  override func finish() async throws {}
  override func cancel() {}
}

private final class TestDirectory: RemoteFiles, @unchecked Sendable {
  private let lock = NSLock()
  private var closed = false
  private var loseChannel = false
  func interruptNextListing() { lock.withLock { loseChannel = true } }
  var wasClosed: Bool { lock.withLock { closed } }
  private var pending: CheckedContinuation<Void, Never>?
  var isWaiting: Bool { lock.withLock { pending != nil } }

  func releaseListing() {
    lock.withLock {
      pending?.resume()
      pending = nil
    }
  }

  override func close() { lock.withLock { closed = true } }
  override func remove(path: String) async throws {}
  override func rename(source: String, destination: String) async throws {}
  override func listDirectory(path: String) async throws -> RemoteDirectoryListing {
    if lock.withLock({
      defer { loseChannel = false }
      return loseChannel
    }) {
      throw RemoteFailure.Failure(code: .connectionLost)
    }
    if path == "/gone" { throw RemoteFailure.Failure(code: .notFound) }
    if path == "/blocked" { throw RemoteFailure.Failure(code: .permissionDenied) }
    if path == "/large" {
      let rows = (1...512).map {
        RemoteFileEntry(
          name: "file\($0)", kind: .regular, size: UInt64($0), modifiedSeconds: nil,
          permissions: nil, uid: nil, gid: nil, ownerName: nil, groupName: nil)
      }
      return RemoteDirectoryListing(path: path, entries: rows)
    }
    if path == "/delayed" {
      await withCheckedContinuation { continuation in
        lock.withLock { pending = continuation }
      }
      throw RemoteFailure.Failure(code: .connectionLost)
    }
    return RemoteDirectoryListing(path: path, entries: [])
  }

  override func openReaderCancellable(path: String, operation: RemoteOperation) async throws
    -> RemoteFile
  {
    TestRemoteFile(noHandle: .init())
  }

  override func openWriterCancellable(
    path: String, size: UInt64, overwrite: Bool, operation: RemoteOperation
  ) async throws -> RemoteFile {
    if overwrite { throw RemoteFailure.Failure(code: .commitUnknown) }
    return TestRemoteFile(noHandle: .init())
  }
}

private final class TestTunnel: LocalTunnel, @unchecked Sendable {
  private let lock = NSLock()
  private var active = true
  override func boundPort() -> UInt16 { 1080 }
  override func stop() { lock.withLock { active = false } }
  override func stats() -> TunnelStats {
    TunnelStats(
      activeConnections: 0, totalConnections: 0, bytesSent: 0, bytesReceived: 0,
      isActive: lock.withLock { active })
  }
}

private final class TestMonitor: RemoteMonitor, @unchecked Sendable {
  override func stop() {}
  override func sample() async throws -> ServerMetrics {
    ServerMetrics(
      logicalCpus: 1, loadAverage: [], swapTotal: nil, swapUsed: nil, mounts: [],
      interfaces: [], system: "test", uptimeSeconds: 1, cpuPercent: 81,
      memoryTotal: 10, memoryUsed: 4, diskTotal: 0, diskUsed: 0, diskPercent: 0,
      receiveBytesPerSecond: 1200, transmitBytesPerSecond: 600)
  }
}

private final class TestServiceConnection: SshConnection, @unchecked Sendable {
  private let lock = NSLock()
  private var opened: [TestDirectory] = []
  var clients: [TestDirectory] { lock.withLock { opened } }
  let tunnel = TestTunnel(noHandle: .init())

  override func openAssetBrowser(operation: RemoteOperation) async throws -> RemoteFiles {
    try await openFilesCancellable(operation: operation)
  }

  override func openFilesCancellable(operation: RemoteOperation) async throws -> RemoteFiles {
    let client = TestDirectory(noHandle: .init())
    lock.withLock { opened.append(client) }
    await Task.yield()
    return client
  }

  override func startLinuxMonitor() throws -> RemoteMonitor { TestMonitor(noHandle: .init()) }

  override func startSocks5Forward(localPort: UInt16) async throws -> LocalTunnel {
    try await Task.sleep(for: .milliseconds(30))
    return tunnel
  }
}

@MainActor
final class RemoteServicesTests: XCTestCase {
  // Deterministic workload, with no filesystem or SSH access. Compare medians
  // from the same build configuration, without a hardware-dependent time limit.
  func testWorkspaceDataWorkload() {
    let rows = (0..<10_000).map {
      RemoteFileEntry(
        name: "report-\(($0 * 7919) % 10_000).txt", kind: .regular, size: UInt64($0 * 71 % 10000),
        modifiedSeconds: nil, permissions: nil, uid: nil, gid: nil, ownerName: nil, groupName: nil)
    }
    let revision = UUID()
    func request(_ key: RemoteFileSortKey, _ query: String = "") -> ListingRequest {
      ListingRequest(
        revision: revision, sort: key, ascending: true,
        filter: RemoteFileFilter(query: query, hideDotFiles: false))
    }
    var times = [String: [Double]]()
    func sample<T>(_ label: String, _ body: () -> T) -> T {
      let start = ProcessInfo.processInfo.systemUptime
      let result = body()
      times[label, default: []].append((ProcessInfo.processInfo.systemUptime - start) * 1000)
      return result
    }
    let history = (0..<120).map { _ in
      MonitorPoint(
        date: Date(),
        metrics: ServerMetrics(
          logicalCpus: 1, loadAverage: [], swapTotal: nil, swapUsed: nil, mounts: [],
          interfaces: [], system: "test", uptimeSeconds: 1, cpuPercent: 77,
          memoryTotal: 10, memoryUsed: 4, diskTotal: 0, diskUsed: 0, diskPercent: 0,
          receiveBytesPerSecond: 1200, transmitBytesPerSecond: 600))
    }
    for _ in 0..<5 {
      let initial = sample("name") { PreparedListing(rows, request: request(.name), previous: nil) }
      let filtered = sample("filter") {
        PreparedListing(rows, request: request(.name, "REPORT-9"), previous: initial)
      }
      XCTAssertEqual(filtered.listing.rows.count, 1111)
      let sorted = sample("size") {
        PreparedListing(rows, request: request(.size), previous: initial)
      }
      XCTAssertEqual(sorted.listing.rows.last?.size, 9999)
      let names = Set(rows.prefix(5000).map(\.remoteNameID))
      let selection = sample("selection10") {
        (0..<10).reduce(0) { total, _ in total + initial.listing.selection(names).count }
      }
      XCTAssertEqual(selection, 50_000)
      let charts = MonitorChartCache()
      sample("chart120") {
        for _ in 0..<120 { charts.update(history: history, limit: 120) }
      }
      XCTAssertEqual(charts.network.count, 240)
    }
    for label in times.keys.sorted() {
      print("WorkspaceData \(label) median_ms=\(times[label]!.sorted()[2])")
    }
  }

  private func waitFor(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !condition() {
      guard ContinuousClock.now < deadline else { throw CocoaError(.userCancelled) }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  private func entry(_ name: String, kind: RemoteEntryKind) -> RemoteFileEntry {
    RemoteFileEntry(
      name: name, kind: kind, size: nil, modifiedSeconds: nil, permissions: nil,
      uid: nil, gid: nil, ownerName: nil, groupName: nil)
  }

  func testRememberedAssetDirectoryFallsBackOnce() async throws {
    for start in ["/large", "/gone", "/blocked"] {
      let connection = TestServiceConnection(noHandle: .init())
      let files = RemoteFilesModel(connection: connection, directAsset: true)
      files.initialAssetPath = start
      var visited = [String]()
      files.onAssetDirectory = { visited.append($0) }
      files.setConnected(true)
      files.browse()
      try await waitFor { !files.isLoading }
      XCTAssertEqual(visited, [start == "/large" ? "/large" : "."])
      XCTAssertNil(files.errorKey)
      XCTAssertEqual(connection.clients.count, 1)
      files.endSession(userInitiated: true)
      XCTAssertNil(files.onAssetDirectory)
    }
  }

  func testDirectAssetFirstListingCanFinishWhenCollapsedAndReusesChannel() async throws {
    let connection = TestServiceConnection(noHandle: .init())
    let files = RemoteFilesModel(connection: connection, directAsset: true)
    files.setConnected(true)
    files.browse("/large")
    files.pauseBrowser()
    XCTAssertTrue(files.isLoading)
    try await waitFor { !files.isLoading }
    XCTAssertEqual(files.entries.count, 512)
    XCTAssertNotNil(files.firstOpenMilliseconds)
    XCTAssertNotNil(files.firstListMilliseconds)
    let client = try XCTUnwrap(connection.clients.first)
    files.resumeBrowser()
    XCTAssertFalse(files.isLoading)
    files.browse("/large")
    try await waitFor { !files.isLoading }
    XCTAssertEqual(connection.clients.count, 1)
    XCTAssertFalse(client.wasClosed)
    files.setConnected(false)
    XCTAssertTrue(client.wasClosed)
  }

  func testDirectAssetReopensInterruptedListingWithoutRetryingPermissionDenial() async throws {
    let connection = TestServiceConnection(noHandle: .init())
    let files = RemoteFilesModel(connection: connection, directAsset: true)
    files.setConnected(true)
    defer { files.setConnected(false) }
    files.browse("/large")
    try await waitFor { !files.isLoading }
    let original = try XCTUnwrap(connection.clients.first)
    files.selectAll(Array(files.entries.prefix(3)))
    let selection = files.selectedNames
    original.interruptNextListing()
    files.browse("/large")
    try await waitFor { !files.isLoading }
    XCTAssertTrue(original.wasClosed)
    XCTAssertEqual(connection.clients.count, 2)
    XCTAssertEqual(files.selectedNames, selection)
    XCTAssertNil(files.errorKey)
    files.browse("/blocked")
    try await waitFor { !files.isLoading }
    XCTAssertNotNil(files.errorKey)
    XCTAssertEqual(files.path, "/large")
    XCTAssertEqual(connection.clients.count, 2)
  }

  func testSFTPChannelRetryRetainsListingAndMultipleSelection() async throws {
    let connection = TestServiceConnection(noHandle: .init())
    let files = RemoteFilesModel(connection: connection)
    files.setConnected(true)
    defer { files.setConnected(false) }
    files.browse("/large")
    try await waitFor { !files.isLoading }
    files.selectAll(Array(files.entries.prefix(3)))
    let selection = files.selectedNames
    XCTAssertEqual(selection.count, 3)
    let client = try XCTUnwrap(connection.clients.first)
    client.interruptNextListing()
    files.browse("/large")
    try await waitFor { !files.isLoading }
    XCTAssertNotNil(files.channelIssue)
    XCTAssertTrue(client.wasClosed)
    XCTAssertEqual(files.selectedNames, selection)
    XCTAssertEqual(files.entries.count, 512)
    files.retryBrowse()
    try await waitFor { !files.isLoading }
    XCTAssertNil(files.channelIssue)
    XCTAssertNil(files.errorKey)
    XCTAssertEqual(files.path, "/large")
    XCTAssertEqual(files.selectedNames, selection)
    XCTAssertEqual(connection.clients.count, 2)
  }

  func testReturningToFileBrowserRestoresPositionAndSelectionAfterReopeningChannel() async throws {
    let files = RemoteFilesModel(connection: TestServiceConnection(noHandle: .init()))
    files.setConnected(true)
    defer { files.setConnected(false) }
    files.browse("/large")
    try await waitFor { !files.isLoading }
    files.selectAll(Array(files.entries.prefix(3)))
    let names = files.selectedNames
    XCTAssertEqual(names.count, 3)
    let top = RemoteNameID("file250")
    files.topVisibleEntry = top
    files.browse("/large")
    files.pauseBrowser()
    files.resumeBrowser()
    try await waitFor { !files.isLoading }
    XCTAssertEqual(files.selectedNames, names)
    XCTAssertEqual(files.topVisibleEntry, top)
    files.browse("/other")
    try await waitFor { !files.isLoading }
    XCTAssertTrue(files.selectedNames.isEmpty)
    XCTAssertNil(files.topVisibleEntry)
  }

  func testSharedTreeOpeningAndLateCancelledFailureRespectReplacement() async throws {
    let connection = TestServiceConnection(noHandle: .init())
    let files = RemoteFilesModel(connection: connection)
    files.setConnected(true)
    files.loadSubdirectories(of: "/delayed")
    files.loadSubdirectories(of: "/second")
    try await waitFor {
      files.loadedTreePaths.contains("/second") && connection.clients.first?.isWaiting == true
    }
    XCTAssertEqual(connection.clients.count, 1)
    let old = try XCTUnwrap(connection.clients.first)
    defer { old.releaseListing() }
    files.pauseBrowser()
    files.resumeBrowser()
    files.loadSubdirectories(of: "/new")
    try await waitFor { files.loadedTreePaths.contains("/new") }
    let replacement = try XCTUnwrap(connection.clients.last)
    XCTAssertFalse(old === replacement)
    XCTAssertTrue(old.wasClosed)
    old.releaseListing()
    await Task.yield()
    files.loadSubdirectories(of: "/after")
    try await waitFor { files.loadedTreePaths.contains("/after") }
    XCTAssertEqual(connection.clients.count, 2)
    XCTAssertFalse(replacement.wasClosed)
  }

  func testTreeInvalidationUsesDirectoryBoundariesAndPreservesExpandedAncestors() async throws {
    let files = RemoteFilesModel(connection: TestServiceConnection(noHandle: .init()))
    files.setConnected(true)
    files.browse("/")
    try await waitFor { !files.isLoading }
    files.expandedTreePaths = ["/keep/child"]
    for path in ["/keep", "/keep/child"] + (0...130).map({ "/dir\($0)" }) {
      files.loadSubdirectories(of: path)
    }
    try await waitFor { files.loadingTreePaths.isEmpty }
    XCTAssertTrue(files.loadedTreePaths.contains("/keep"))
    XCTAssertTrue(files.loadedTreePaths.contains("/keep/child"))
    files.expandedTreePaths = ["/a/b", "/ab", "/other/d"]
    for path in ["/a", "/a/b", "/ab", "/other/d"] { files.loadSubdirectories(of: path) }
    try await waitFor { files.loadingTreePaths.isEmpty }
    await files.rename(entry("a", kind: .directory), to: "renamed")
    try await waitFor { !files.isLoading }
    XCTAssertNil(files.subdirectoriesByPath["/a/b"])
    XCTAssertFalse(files.loadedTreePaths.contains("/a"))
    XCTAssertTrue(files.loadedTreePaths.contains("/ab"))
    await files.remove(entry("other", kind: .directory))
    try await waitFor { !files.isLoading }
    XCTAssertFalse(files.loadedTreePaths.contains("/other/d"))
    XCTAssertNil(files.subdirectoriesByPath["/other"])
  }

  func testRefreshAgeAndEditorBoundaries() {
    let now = ContinuousClock.now
    XCTAssertFalse(RemoteFilesModel.isStale(now.advanced(by: .seconds(-29)), now: now))
    XCTAssertTrue(RemoteFilesModel.isStale(now.advanced(by: .seconds(-30)), now: now))
    let length = ("A🙂" as NSString).length
    XCTAssertEqual(
      NativeCodeTextView.clampedSelection(NSRange(location: 1, length: Int.max), length: length),
      NSRange(location: 1, length: 2))
    XCTAssertEqual(
      NativeCodeTextView.clampedSelection(NSRange(location: NSNotFound, length: 10), length: 0),
      NSRange(location: 0, length: 0))
    XCTAssertTrue(
      RemoteEditRequest(
        entry: entry("link", kind: .symlink), remotePath: "/link", previewOnly: false
      )
      .previewOnly)
  }

  func testWriteQueueSerializesExactBytesAndReleasesCancelledWaiters() async throws {
    let queue = RemoteWriteQueue()
    let key = RemoteWriteQueue.Key(server: nil, path: "/é")
    let distinct = RemoteWriteQueue.Key(server: nil, path: "/e\u{301}")
    try await queue.acquire(key)
    try await queue.acquire(distinct)
    queue.release(distinct)
    let blocked = Task { try await queue.acquire(key) }
    await Task.yield()
    blocked.cancel()
    do {
      try await blocked.value
      XCTFail("Cancelled write must not acquire the path")
    } catch is CancellationError {}
    var acquired = false
    let next = Task {
      try await queue.acquire(key)
      acquired = true
      queue.release(key)
    }
    await Task.yield()
    XCTAssertFalse(acquired)
    queue.release(key)
    try await next.value
    XCTAssertTrue(acquired)
  }

  func testPauseRetainsDelayedUploadRefreshAndSamePathWritersQueue() async throws {
    let files = RemoteFilesModel(connection: TestServiceConnection(noHandle: .init()))
    files.setConnected(true)
    files.browse("/")
    try await waitFor { !files.isLoading }
    let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data().write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    let key = RemoteWriteQueue.Key(server: nil, path: RemoteNameID("/" + source.lastPathComponent))
    try await RemoteWriteQueue.shared.acquire(key)
    defer { RemoteWriteQueue.shared.release(key) }
    files.upload(source)
    files.upload(source)
    XCTAssertEqual(files.transfers.map(\.status), [.running, .queued])
    let other = source.appendingPathExtension("other")
    try Data().write(to: other)
    defer { try? FileManager.default.removeItem(at: other) }
    files.upload(other)
    try await waitFor { files.transfers.last?.status == .completed }
    let revision = files.directoryRevision
    files.pauseBrowser()
    files.resumeBrowser()
    XCTAssertGreaterThan(files.directoryRevision, revision)
    for transfer in files.transfers { files.cancel(transfer) }
    try await waitFor { files.transfers.allSatisfy { $0.task == nil } }
  }

  func testDownloadRetryRefreshesDirectoryGrantAfterReconnect() async throws {
    let files = RemoteFilesModel(connection: TestServiceConnection(noHandle: .init()))
    files.setConnected(true)
    let old = DownloadDirectoryLease(url: FileManager.default.temporaryDirectory, scoped: false)
    files.download(entry("retry", kind: .regular), toDirectory: old)
    let transfer = try XCTUnwrap(files.transfers.first)
    files.setConnected(false)
    try await waitFor { transfer.task == nil }
    XCTAssertNil(transfer.downloadDirectoryLease)
    files.setConnected(true)
    let domain = "ConnDock.Retry." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    files.retry(transfer, preferences: AppPreferences(defaults: defaults))
    XCTAssertNotNil(transfer.downloadDirectoryLease)
    XCTAssertFalse(transfer.downloadDirectoryLease === old)
    files.cancel(transfer)
    try await waitFor { transfer.task == nil }
  }

  func testCommitUnknownRetryRequiresNewOverwriteApproval() async throws {
    let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data().write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    let files = RemoteFilesModel(connection: TestServiceConnection(noHandle: .init()))
    files.setConnected(true)
    files.upload(source, overwrite: true)
    let transfer = try XCTUnwrap(files.transfers.first)
    try await waitFor { transfer.task == nil }
    XCTAssertEqual(transfer.errorKey, "remote.error.commitUnknown")
    files.retry(transfer)
    XCTAssertFalse(transfer.overwrite)
    try await waitFor { transfer.task == nil }
    XCTAssertEqual(transfer.status, .completed)
  }

  func testFailedLocalExportPreservesCompletedDownloadForManualSave() async throws {
    let files = RemoteFilesModel(connection: TestServiceConnection(noHandle: .init()))
    files.setConnected(true)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data().write(to: folder)
    defer { try? FileManager.default.removeItem(at: folder) }
    files.download(entry("copy", kind: .regular), to: folder.appendingPathComponent("copy"))
    let transfer = try XCTUnwrap(files.transfers.first)
    try await waitFor { transfer.task == nil }
    XCTAssertTrue(transfer.needsExport)
    XCTAssertEqual(transfer.errorKey, "sftp.error.export")
    XCTAssertTrue(files.unsavedDownloadIDs.contains(transfer.id))
    files.endSession(userInitiated: false)
    files.clearFinishedTransfers()
    XCTAssertEqual(files.transfers.count, 1)
    let cache = try XCTUnwrap(transfer.downloadedURL)
    XCTAssertEqual(try Data(contentsOf: cache), Data())
    try await FileExportIO.copy(source: cache, destination: folder)
    transfer.didExport(to: folder)
    XCTAssertFalse(transfer.needsExport)
    XCTAssertNil(transfer.errorKey)
    try await waitFor { !FileManager.default.fileExists(atPath: cache.path) }
  }

  func testTransferCacheSkipsActiveAndUnrelatedDirectories() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    let unrelated = root.appendingPathComponent("keep")
    let orphan = root.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(at: unrelated, withIntermediateDirectories: true)
    try manager.createDirectory(at: orphan, withIntermediateDirectories: true)
    let first = try TransferCache.prepare(root)
    defer { try? first.close() }
    XCTAssertFalse(manager.fileExists(atPath: orphan.path))
    XCTAssertTrue(manager.fileExists(atPath: unrelated.path))
    try manager.createDirectory(at: orphan, withIntermediateDirectories: true)
    let second = try TransferCache.prepare(root)
    defer { try? second.close() }
    XCTAssertTrue(manager.fileExists(atPath: orphan.path))
  }

  func testTunnelStartCancellationPortConflictAndHiddenLiveness() async throws {
    let connection = TestServiceConnection(noHandle: .init())
    let model = TunnelSessionModel(connection: connection)
    let server = RemoteServerIdentity(
      ConnectionTarget(
        displayName: "", host: "example.invalid", port: 22, username: "test",
        usesPrivateKey: false))
    let rule = TunnelRule(id: UUID(), server: server, name: "", mode: .socks5, localPort: 1080)
    let other = TunnelRule(id: UUID(), server: server, name: "", mode: .socks5, localPort: 1080)
    model.setConnected(true)
    let first = Task { await model.start(rule) }
    try await waitFor { model.startingIDs.contains(rule.id) }
    await model.start(other)
    XCTAssertEqual(model.ruleErrors[other.id], "tunnels.error.portInUse")
    model.stop(rule.id)
    await first.value
    XCTAssertFalse(model.isInUse(rule.id))
    XCTAssertNil(model.ruleErrors[rule.id])
    await model.start(rule)
    XCTAssertEqual(model.activeCount, 1)
    connection.tunnel.stop()
    try await waitFor { model.activeCount == 0 }
    XCTAssertEqual(model.ruleErrors[rule.id], "tunnels.error.stopped")
  }

  #if os(macOS)
    func testOverviewTrendRetentionRangesAndWorkload() async throws {
      let model = ServerMonitorModel(connection: TestServiceConnection(noHandle: .init()))
      model.intervalSeconds = 0
      model.setConnected(true)
      defer { model.setConnected(false) }
      model.setVisible(true, on: .overview)
      model.start()
      try await waitFor { model.trendHistory.count == 451 }
      model.togglePaused()
      XCTAssertEqual(model.trendHistory.count, 451)
      XCTAssertEqual(model.history.count, 120)
      let end = Date()
      var metrics = try XCTUnwrap(model.history.last?.metrics)
      metrics.receiveBytesPerSecond = 1024
      metrics.transmitBytesPerSecond = 2048
      let samples = (0...450).map { index in
        metrics.cpuPercent = Double(index % 100)
        let point = MonitorPoint(
          date: end.addingTimeInterval(Double(index - 450) * 2), metrics: metrics)
        return TrendSample(point, segment: index < 300 ? 1 : 2)
      }
      let minute = MonitorUsage.readings(samples, kind: .cpu, minutes: 1, endingAt: end)
      XCTAssertEqual(minute.count, 31)
      XCTAssertEqual(minute.map(\.value).max(), 50)
      XCTAssertEqual(minute.map(\.value).reduce(0, +) / Double(minute.count), 35)
      XCTAssertEqual(
        MonitorUsage.readings(samples, kind: .memory, minutes: 5, endingAt: end).count, 151)
      let full = MonitorUsage.readings(samples, kind: .network, minutes: 15, endingAt: end)
      XCTAssertEqual(Set(full.map(\.segment)), [1, 2])
      XCTAssertEqual(full.last?.value, 3072)
      var times: [Double] = []
      for _ in 0..<21 {
        let start = ProcessInfo.processInfo.systemUptime
        var count = 0
        for _ in 0..<8 {
          count += MonitorUsage.readings(samples, kind: .cpu, minutes: 15, endingAt: end).count
        }
        times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        XCTAssertEqual(count, 8 * 451)
      }
      print("WorkspaceOverview eight_series_451_points_ms=\(times.sorted()[10])")
    }

    func testMonitorRedrawAtChangingPanelWidths() async throws {
      let model = ServerMonitorModel(connection: TestServiceConnection(noHandle: .init()))
      model.intervalSeconds = 0
      model.setConnected(true)
      model.setVisible(true)
      model.start()
      defer { model.setConnected(false) }
      try await waitFor { model.history.count == 120 }
      model.togglePaused()
      let domain = "ConnDock.Redraw.\(UUID())"
      let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
      defer { defaults.removePersistentDomain(forName: domain) }
      let root = LiveMonitorContent(model: model).environment(AppPreferences(defaults: defaults))
      let host = NSHostingView(rootView: root)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 280, height: 640),
        styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = host
      defer { window.close() }
      var times = [Double]()
      for step in 0...30 {
        try autoreleasepool {
          let start = ProcessInfo.processInfo.systemUptime
          window.setContentSize(NSSize(width: 240 + step * 3, height: 640))
          host.layoutSubtreeIfNeeded()
          let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
          host.cacheDisplay(in: host.bounds, to: rep)
          if step > 0 { times.append((ProcessInfo.processInfo.systemUptime - start) * 1000) }
          XCTAssertGreaterThan(rep.pixelsWide, 0)
        }
      }
      print("WorkspaceData chartResize median_ms=\(times.sorted()[15])")
    }
  #endif

  func testMonitorSwitchesSurfacesWithoutStartingOrDuplicatingCollection() async throws {
    let model = ServerMonitorModel(connection: TestServiceConnection(noHandle: .init()))
    model.setConnected(true)
    defer { model.setConnected(false) }
    model.setVisible(true, on: .overview)
    XCTAssertTrue(model.isPaused)
    XCTAssertFalse(model.isCollecting)
    model.start()
    try await waitFor { model.history.count == 1 }
    model.setVisible(true, on: .inspector)
    model.setVisible(false, on: .overview)
    XCTAssertTrue(model.isCollecting)
    XCTAssertTrue(model.hasCurrentSample)
    XCTAssertEqual(model.history.count, 1)
    model.setForeground(false)
    XCTAssertFalse(model.isCollecting)
    XCTAssertFalse(model.hasCurrentSample)
    model.setForeground(true)
    XCTAssertTrue(model.isCollecting)
    model.setVisible(false, on: .inspector)
    XCTAssertFalse(model.isCollecting)
    model.togglePaused()
    model.setVisible(true, on: .overview)
    XCTAssertFalse(model.isCollecting)
    model.setConnected(false)
    XCTAssertNil(model.latest)
    XCTAssertTrue(model.history.isEmpty)
  }

  func testIntervalChangeWakesLongSleep() async throws {
    let model = ServerMonitorModel(connection: TestServiceConnection(noHandle: .init()))
    model.intervalSeconds = 60
    model.setConnected(true)
    model.setVisible(true)
    model.start()
    defer { model.setConnected(false) }
    try await waitFor { model.history.count == 1 }
    model.intervalSeconds = 30
    try await waitFor { model.history.count == 2 }
    XCTAssertTrue(model.isCollecting)
  }

  func testFollowTerminalKeepsOnlyLatestPendingDirectoryUntilReady() {
    var follow = TerminalDirectoryFollow()
    follow.update("/first", enabled: true, bastionMode: false)
    XCTAssertNil(follow.takeDestination(current: "/", ready: false))
    follow.update("/latest///", enabled: true, bastionMode: false)
    XCTAssertEqual(follow.takeDestination(current: "/", ready: true), "/latest")
    XCTAssertNil(follow.takeDestination(current: "/", ready: true))
    follow.update("/latest", enabled: true, bastionMode: false)
    XCTAssertNil(follow.takeDestination(current: "/latest/", ready: true))
    follow.update("/private", enabled: true, bastionMode: true)
    XCTAssertNil(follow.takeDestination(current: "/", ready: true))
    follow.update("/private", enabled: false, bastionMode: false)
    XCTAssertNil(follow.takeDestination(current: "/", ready: true))
  }

  #if os(macOS)
    func testFileMarqueeHandlesReverseBlankAndExactNames() throws {
      XCTAssertNil(FileDragRange(from: 82, to: 113, count: 3))
      XCTAssertNil(FileDragRange(from: -12, to: -1, count: 3))
      XCTAssertNil(FileDragRange(from: 1, to: 2, count: 0))
      let drag = try XCTUnwrap(FileDragRange(from: 102, to: 30, count: 3))
      XCTAssertEqual(drag.start, 2)
      XCTAssertEqual(drag.end, 1)
      let model = RemoteFilesModel(connection: TestServiceConnection(noHandle: .init()))
      let rows = ["a", "é", "e\u{301}"].map {
        RemoteFileEntry(
          name: $0, kind: .regular, size: nil, modifiedSeconds: nil,
          permissions: nil, uid: nil, gid: nil, ownerName: nil, groupName: nil)
      }
      let listing = RemoteFileListing(rows, filter: .init(query: "", hideDotFiles: false))
      model.selectRange(from: drag.start, to: drag.end, in: listing, adding: false)
      XCTAssertEqual(model.selectedNames.count, 2)
      XCTAssertEqual(model.selectedName.map { RemoteNameID($0) }, rows[1].remoteNameID)
      model.selectRange(from: 0, to: 0, in: listing, adding: true)
      XCTAssertEqual(model.selectedNames.count, 3)
      model.selectRange(from: 0, to: 5, in: listing, adding: false)
      XCTAssertEqual(model.selectedNames.count, 3)
    }
  #endif

  func testLargeDirectoryKeepsRowsDuringFilterAndStateAcrossPanelChanges() async throws {
    let model = RemoteFilesModel(connection: TestServiceConnection(noHandle: .init()))
    model.setConnected(true)
    defer { model.setConnected(false) }
    model.browse("/large")
    try await waitFor { !model.isLoading }
    model.listingSort = .size
    model.listingAscending = false
    model.fileFilter = "file512"
    model.expandedTreePaths = ["/large"]
    let request = ListingRequest(
      revision: model.listingRevision, sort: .size, ascending: false,
      filter: RemoteFileFilter(query: model.fileFilter, hideDotFiles: false))
    XCTAssertTrue(model.needsListing(request))
    XCTAssertEqual(model.listing(request)?.rows.count, 512)
    await model.prepareListing(request)
    XCTAssertFalse(model.needsListing(request))
    let visible = try XCTUnwrap(model.listing(request)).rows
    XCTAssertEqual(visible.map(\.name), ["file512"])
    model.selectAll(visible)
    XCTAssertEqual(model.selectedNames, [RemoteNameID("file512")])
    model.selectedName = nil
    XCTAssertTrue(model.selectedNames.isEmpty)
    model.pauseBrowser()
    model.resumeBrowser()
    XCTAssertEqual(model.fileFilter, "file512")
    XCTAssertEqual(model.listingSort, .size)
    XCTAssertFalse(model.listingAscending)
    XCTAssertEqual(model.expandedTreePaths, ["/large"])
    model.browse("/elsewhere")
    try await waitFor { !model.isLoading }
    XCTAssertTrue(model.fileFilter.isEmpty)
  }

  func testMonitorChartWindowTracksSampleChangesAndMissingRates() {
    let cache = MonitorChartCache()
    func sample(_ cpu: Double?, _ rx: Double?, _ tx: Double?) -> MonitorPoint {
      MonitorPoint(
        date: Date(),
        metrics: ServerMetrics(
          logicalCpus: 1, loadAverage: [], swapTotal: nil, swapUsed: nil, mounts: [],
          interfaces: [], system: "test", uptimeSeconds: 1, cpuPercent: cpu,
          memoryTotal: 10, memoryUsed: 4, diskTotal: 0, diskUsed: 0, diskPercent: 0,
          receiveBytesPerSecond: rx, transmitBytesPerSecond: tx))
    }
    let history = [sample(nil, nil, nil), sample(60, 10, 20)]
    let hovered = history[1].id
    XCTAssertEqual(MonitorChartCache.index(of: hovered, in: history, limit: 2), 1)
    let shifted = history + [sample(75, 30, 40)]
    XCTAssertEqual(MonitorChartCache.index(of: hovered, in: shifted, limit: 2), 0)
    XCTAssertNil(MonitorChartCache.index(of: hovered, in: shifted, limit: 1))
    cache.update(history: history, limit: 2)
    XCTAssertEqual(cache.cpu.map(\.id), [1])
    XCTAssertEqual(cache.network.map(\.index), [1, 1])
    XCTAssertEqual(cache.memory.map(\.value), [40, 40])
    XCTAssertTrue(cache.disk.isEmpty)
    var fullDisk = history[1].metrics
    fullDisk.diskTotal = 100
    fullDisk.diskPercent = 93
    let diskPoint = MonitorPoint(date: Date(), metrics: fullDisk)
    cache.update(history: history + [diskPoint], limit: 3)
    XCTAssertEqual(cache.disk.map(\.value), [93])
    #if os(macOS)
      XCTAssertNil(MonitorUsage(metrics: nil).highest)
      XCTAssertEqual(MonitorUsage(metrics: fullDisk).highest?.kind, .disk)
      XCTAssertEqual(MonitorUsage(metrics: history[0].metrics).highest?.kind, .memory)
      XCTAssertEqual(MonitorUsage(metrics: history[1].metrics).highest?.kind, .cpu)
      let now = Date()
      let old = MonitorPoint(date: now.addingTimeInterval(-61), metrics: history[1].metrics)
      let data = ([old] + history + [sample(.nan, nil, nil)]).map { TrendSample($0, segment: 0) }
      let points = MonitorUsage.readings(data, kind: .cpu, minutes: 1, endingAt: Date())
      XCTAssertEqual(
        MonitorUsage.readings(data, kind: .network, minutes: 1, endingAt: Date()).map(\.value), [30]
      )
      XCTAssertEqual(MonitorUsage.readings(data, kind: .cpu, minutes: 5, endingAt: Date()).count, 2)
      XCTAssertEqual(points.map(\.value), [60])
      let palette = WorkspacePalette(scheme: .dark)
      XCTAssertNil(MetricKind.cpu.alertColor(for: 74.9, palette: palette))
      XCTAssertEqual(MetricKind.memory.alertColor(for: 75, palette: palette), palette.warning)
      XCTAssertEqual(MetricKind.disk.alertColor(for: 90, palette: palette), palette.critical)
    #endif
    cache.update(history: history, limit: 1)
    XCTAssertEqual(cache.cpu.map(\.id), [0])
    cache.update(history: [sample(120, .nan, nil)], limit: 1)
    XCTAssertEqual(cache.cpu.map(\.value), [100])
    XCTAssertTrue(cache.network.isEmpty)
    cache.update(history: [], limit: 1)
    XCTAssertTrue(cache.cpu.isEmpty)
    XCTAssertTrue(cache.disk.isEmpty)
  }

  func testLargeListingReusesOnlyMatchingDirectoryAndOrder() async throws {
    let rows = (1...10000).reversed().map {
      RemoteFileEntry(
        name: "file\($0)", kind: .regular, size: UInt64($0),
        modifiedSeconds: nil, permissions: nil, uid: nil, gid: nil, ownerName: nil, groupName: nil)
    }
    let revision = UUID()
    let request = ListingRequest(
      revision: revision, sort: .name, ascending: true,
      filter: RemoteFileFilter(query: "", hideDotFiles: false))
    let initial = try await PreparedListing.prepare(rows, request: request, previous: nil)
    XCTAssertEqual(initial.listing.position(of: "file10"), 9)
    let filtered = ListingRequest(
      revision: revision, sort: .name, ascending: true,
      filter: RemoteFileFilter(query: "FILE10000", hideDotFiles: false))
    let result = try await PreparedListing.prepare(rows, request: filtered, previous: initial)
    XCTAssertEqual(result.listing.rows.map(\.name), ["file10000"])
    let next = ListingRequest(
      revision: UUID(), sort: .name, ascending: true, filter: request.filter)
    XCTAssertTrue(PreparedListing([], request: next, previous: result).listing.rows.isEmpty)
    let descending = ListingRequest(
      revision: revision, sort: .size, ascending: false, filter: request.filter)
    XCTAssertEqual(
      PreparedListing(rows, request: descending, previous: initial).listing.rows.first?.name,
      "file10000")
  }

  #if os(macOS)
    func testDownloadStagingRespectsManualSaveAndExistingNames() async throws {
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: folder) }
      let source = folder.appendingPathComponent("temporary")
      let target = folder.appendingPathComponent("report.txt")
      try Data([1]).write(to: source)
      try await FileExportIO.copy(source: source, destination: target)
      XCTAssertEqual(try Data(contentsOf: source), Data([1]))
      try Data([2]).write(to: source)
      let other = try await FileExportIO.copyIntoDirectory(
        source: source, directory: folder, fileName: "report.txt")
      XCTAssertEqual(try Data(contentsOf: target), Data([1]))
      XCTAssertEqual(try Data(contentsOf: other), Data([2]))
      XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }
  #endif

  func testUploadSelectionAcceptsRegularFilesAndRejectsDirectoriesAndWebURLs() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("空文件-中文.txt")
    try Data().write(to: file)
    let source = try FileUploadSource(url: file)
    XCTAssertEqual(source.url, file)
    XCTAssertThrowsError(try FileUploadSource(url: directory))
    XCTAssertThrowsError(try FileUploadSource(url: directory.appendingPathComponent("missing")))
    XCTAssertThrowsError(
      try FileUploadSource(url: XCTUnwrap(URL(string: "https://example.invalid/file"))))
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
  }

  func testTransferFeedbackDistinguishesPendingExportFromSavedDownload() {
    let transfer = FileTransfer(
      direction: .download, name: "progress.bin", remotePath: "/progress.bin", source: nil,
      overwrite: false)
    XCTAssertEqual(transfer.indicatorSymbol, "clock")
    transfer.status = .running
    XCTAssertNil(transfer.fractionCompleted)
    XCTAssertEqual(transfer.indicatorSymbol, "arrow.down.circle.fill")
    transfer.downloadedURL = URL(fileURLWithPath: "/cache/progress.bin")
    transfer.status = .completed
    XCTAssertTrue(transfer.needsExport)
    XCTAssertEqual(transfer.indicatorSymbol, "square.and.arrow.down")
    transfer.didExport(to: URL(fileURLWithPath: "/exports/progress.bin"))
    XCTAssertFalse(transfer.needsExport)
    XCTAssertEqual(transfer.indicatorSymbol, "checkmark.circle.fill")
  }

  func testTransferProgressHandlesUnknownZeroAndChangedSizes() {
    let transfer = FileTransfer(
      direction: .download, name: "progress.bin", remotePath: "/progress.bin", source: nil,
      overwrite: false)
    XCTAssertNil(transfer.fractionCompleted)
    transfer.totalBytes = 200
    transfer.bytesTransferred = 50
    XCTAssertEqual(transfer.fractionCompleted, 0.25)
    transfer.bytesTransferred = 250
    XCTAssertEqual(transfer.fractionCompleted, 1)
    transfer.totalBytes = 0
    transfer.bytesTransferred = 0
    transfer.status = .running
    XCTAssertEqual(transfer.fractionCompleted, 0)
    transfer.status = .completed
    XCTAssertEqual(transfer.fractionCompleted, 1)
  }

  func testRemotePathsKeepNamesLiteralAndRejectTraversal() throws {
    XCTAssertEqual(try RemotePaths.child("/tmp", name: "中文 ' ; $(id).txt"), "/tmp/中文 ' ; $(id).txt")
    XCTAssertEqual(try RemotePaths.child("/", name: "file"), "/file")
    XCTAssertEqual(RemotePaths.parent("/home/user/"), "/home")
    XCTAssertEqual(RemotePaths.parent("/home"), "/")
    for name in ["", ".", "..", "a/b", "a\0b"] {
      XCTAssertThrowsError(try RemotePaths.child("/tmp", name: name))
    }
  }

  func testSFTPPathEntryPreservesServerPathSemantics() throws {
    XCTAssertEqual(
      try RemotePaths.navigationPath("../ 中文 /", relativeTo: "/var/log/"),
      "/var/log/../ 中文 /")
    XCTAssertEqual(try RemotePaths.navigationPath("logs", relativeTo: "/"), "/logs")
    XCTAssertEqual(try RemotePaths.navigationPath("/var//log", relativeTo: "/home"), "/var//log")
    XCTAssertEqual(try RemotePaths.navigationPath("logs", relativeTo: nil), "logs")
    for path in ["", "a\0b", String(repeating: "界", count: 6000)] {
      XCTAssertThrowsError(try RemotePaths.navigationPath(path, relativeTo: "/"))
    }
    XCTAssertEqual(RemotePaths.breadcrumbs("/"), ["/"])
    XCTAssertEqual(RemotePaths.breadcrumbs("/var/中文 /"), ["/", "/var", "/var/中文 "])
  }

  func testDiskTransferReadsBoundedChunksAndCleansItsOwnDownload() async throws {
    let manager = FileManager.default
    let source = manager.temporaryDirectory.appendingPathComponent(
      "Phase3-\(UUID().uuidString).bin")
    let expected = Data((0..<(TransferDiskFile.chunkBytes * 3 + 17)).map { UInt8($0 % 251) })
    try expected.write(to: source)
    defer { try? manager.removeItem(at: source) }
    let reader = TransferDiskFile()
    let size = try await reader.openUpload(source)
    XCTAssertEqual(size, UInt64(expected.count))
    let writer = TransferDiskFile()
    let destination = try await writer.openDownload(name: "中文🙂.bin")
    var count = 0
    while true {
      let chunk = try await reader.readChunk()
      if chunk.isEmpty { break }
      XCTAssertLessThanOrEqual(chunk.count, TransferDiskFile.chunkBytes)
      try await writer.writeChunk(chunk)
      count += chunk.count
    }
    let finished = try await writer.finishDownload()
    XCTAssertEqual(finished, destination)
    XCTAssertEqual(count, expected.count)
    XCTAssertEqual(try Data(contentsOf: finished), expected)
    await reader.close(removeDownload: false)
    await writer.close(removeDownload: true)
    XCTAssertFalse(manager.fileExists(atPath: destination.path))
    XCTAssertTrue(
      manager.fileExists(atPath: source.path), "Cleanup must preserve the user's source file")
  }

  func testDiskWriterRejectsOversizedBridgeChunks() async throws {
    let writer = TransferDiskFile()
    _ = try await writer.openDownload(name: "bounded.bin")
    do {
      try await writer.writeChunk(Data(repeating: 0, count: TransferDiskFile.chunkBytes + 1))
      XCTFail("Oversized chunks must be rejected")
    } catch {}
    await writer.close(removeDownload: true)
  }

  func testRemoteErrorsExposeOnlyStableLocalizedCodes() {
    XCTAssertEqual(
      remoteErrorKey(RemoteFailure.Failure(code: .permissionDenied)),
      "remote.error.permissionDenied")
    XCTAssertEqual(
      remoteErrorKey(RemoteFailure.Failure(code: .connectionLost)), "remote.error.connectionLost")
    let error = NSError(
      domain: "untrusted", code: 1, userInfo: [NSLocalizedDescriptionKey: "untrusted remote text"])
    XCTAssertEqual(remoteErrorKey(error), "remote.error.remoteFailure")
  }

  func testConnectionLossReportsFailureWhileUserCancellationStaysCancelled() {
    let interrupted = FileTransfer(
      direction: .upload, name: "partial.bin", remotePath: "/partial.bin", source: nil,
      overwrite: false)
    interrupted.status = .running
    interrupted.connectionEnded(userInitiated: false)
    XCTAssertEqual(interrupted.status, .failed)
    XCTAssertEqual(interrupted.errorKey, "remote.error.connectionLost")
    let cancelled = FileTransfer(
      direction: .download, name: "file.bin", remotePath: "/file.bin", source: nil, overwrite: false
    )
    cancelled.connectionEnded(userInitiated: true)
    XCTAssertEqual(cancelled.status, .cancelled)
    XCTAssertNil(cancelled.errorKey)
    let complete = FileTransfer(
      direction: .download, name: "done.bin", remotePath: "/done.bin", source: nil, overwrite: false
    )
    complete.status = .completed
    complete.connectionEnded(userInitiated: false)
    XCTAssertEqual(complete.status, .completed)
    let committing = FileTransfer(
      direction: .upload, name: "commit.bin", remotePath: "/commit.bin", source: nil,
      overwrite: true)
    committing.status = .finishing
    committing.connectionEnded(userInitiated: true)
    XCTAssertEqual(committing.status, .failed)
    XCTAssertEqual(
      committing.errorKey, "remote.error.commitUnknown",
      "Disconnecting during a commit must never claim the remote change was undone")
  }

  func testShellSingleQuotedEscapesQuotesAndRejectsControlChars() {
    XCTAssertEqual(RemotePaths.shellSingleQuoted("/var/log/app.log"), "'/var/log/app.log'")
    XCTAssertEqual(
      RemotePaths.shellSingleQuoted("/tmp/it's $(id).log"), "'/tmp/it'\\''s $(id).log'")
    XCTAssertNil(RemotePaths.shellSingleQuoted(""))
    XCTAssertNil(RemotePaths.shellSingleQuoted("/tmp/bad\nline"))
    XCTAssertNil(RemotePaths.shellSingleQuoted("/tmp/bad\0nul"))
  }

  func testTunnelRuleSupportsSocks5AndLegacyLocalDecoding() throws {
    let suiteName = "ConnDock.TunnelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let id = UUID()
    let legacyJSON = Data(
      """
      [{"id":"\(id.uuidString)","server":{"host":"db.internal","port":22,"username":"ops"},"name":"DB","localPort":3306,"remoteHost":"127.0.0.1","remotePort":3306}]
      """.utf8)
    let decoded = try JSONDecoder().decode([TunnelRule].self, from: legacyJSON)
    XCTAssertEqual(decoded.count, 1)
    XCTAssertEqual(decoded[0].mode, .local)
    XCTAssertTrue(decoded[0].isValid)

    let store = TunnelRuleStore(defaults: defaults)
    let target = ConnectionTarget(
      displayName: "Jump", host: "jump.internal", port: 2222, username: "ops",
      usesPrivateKey: false)
    let socks = TunnelRule(
      id: UUID(), server: RemoteServerIdentity(target), name: "", mode: .socks5, localPort: 1080)
    XCTAssertTrue(socks.isValid)
    XCTAssertEqual(socks.title, "SOCKS5 (:1080)")
    try store.save(socks)
    let reloaded = TunnelRuleStore(defaults: defaults)
    XCTAssertEqual(reloaded.items(for: target), [socks])
  }

  func testRemoteDirectoryTreeFlattensExpandedHierarchyAndPersistsTreeLayout() throws {
    let nodes = RemoteDirectoryTreeNode.flattened(
      subdirectoriesByPath: [
        "/": ["home", "opt"],
        "/home": ["alice"],
        "/opt": ["app", "cache"],
        "/opt/app": ["logs"],
      ],
      expandedPaths: ["/", "/opt", "/opt/app"]
    )
    XCTAssertEqual(
      nodes.map { "\($0.depth):\($0.path)" },
      ["0:/", "1:/home", "1:/opt", "2:/opt/app", "3:/opt/app/logs", "2:/opt/cache"])

    let suiteName = "ConnDock.SFTPTreeTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let prefs = AppPreferences(defaults: defaults)
    XCTAssertTrue(prefs.sftpTreeVisible)
    XCTAssertEqual(prefs.sftpTreeWidth, 196)
    prefs.sftpTreeVisible = false
    prefs.sftpTreeWidth = 240

    let reopened = AppPreferences(defaults: defaults)
    XCTAssertFalse(reopened.sftpTreeVisible)
    XCTAssertEqual(reopened.sftpTreeWidth, 240)
    reopened.resetLayout()
    XCTAssertTrue(reopened.sftpTreeVisible)
    XCTAssertEqual(reopened.sftpTreeWidth, 196)
  }

  func testPrepareBrowseResultPrecomputesSortedListingAndFoldersForNavigation() async {
    var rows = (1...600).reversed().map {
      RemoteFileEntry(
        name: "file\($0).txt", kind: .regular, size: UInt64($0),
        modifiedSeconds: nil, permissions: nil, uid: nil, gid: nil, ownerName: nil, groupName: nil)
    }
    rows.append(
      RemoteFileEntry(
        name: "zeta", kind: .directory, size: nil,
        modifiedSeconds: nil, permissions: nil, uid: nil, gid: nil, ownerName: nil, groupName: nil))
    rows.append(
      RemoteFileEntry(
        name: "alpha", kind: .directory, size: nil,
        modifiedSeconds: nil, permissions: nil, uid: nil, gid: nil, ownerName: nil, groupName: nil))

    let prepared = await RemoteFilesModel.prepareBrowseResult(
      rows, replacing: nil, sort: .name, ascending: true,
      filter: RemoteFileFilter(query: "", hideDotFiles: false), needsFolders: true)
    XCTAssertTrue(prepared.changed)
    XCTAssertEqual(prepared.folders, ["alpha", "zeta"])
    XCTAssertEqual(prepared.ready?.listing.rows.count, 602)
    XCTAssertEqual(prepared.ready?.listing.rows.prefix(2).map(\.name), ["alpha", "zeta"])
    XCTAssertEqual(prepared.ready?.listing.position(of: "file10.txt"), 11)

    let unchanged = await RemoteFilesModel.prepareBrowseResult(
      rows, replacing: rows, sort: .name, ascending: true,
      filter: RemoteFileFilter(query: "", hideDotFiles: false), needsFolders: false)
    XCTAssertFalse(unchanged.changed)
    XCTAssertNil(unchanged.ready)
    XCTAssertNil(unchanged.folders)
  }
}
