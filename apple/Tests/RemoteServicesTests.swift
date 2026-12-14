import Foundation
import SSHCoreBridge
import XCTest

@testable import ConnDockKit

@MainActor
final class RemoteServicesTests: XCTestCase {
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
    cache.update(history: history, limit: 2)
    XCTAssertEqual(cache.cpu.map(\.id), [1])
    XCTAssertEqual(cache.network.map(\.index), [1, 1])
    XCTAssertEqual(cache.memory.map(\.value), [40, 40])
    cache.update(history: history, limit: 1)
    XCTAssertEqual(cache.cpu.map(\.id), [0])
    cache.update(history: [sample(120, .nan, nil)], limit: 1)
    XCTAssertEqual(cache.cpu.map(\.value), [100])
    XCTAssertTrue(cache.network.isEmpty)
    cache.update(history: [], limit: 1)
    XCTAssertTrue(cache.cpu.isEmpty)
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
}
