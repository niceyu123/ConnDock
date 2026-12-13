import Foundation
import Observation
import SSHCoreBridge

enum RemotePaths {
  static func child(_ directory: String, name: String) throws -> String {
    guard !directory.isEmpty, !name.isEmpty, name != ".", name != "..",
      !name.contains("/"), !name.contains("\0"), name.utf8.count <= 1024
    else { throw RemoteFailure.Failure(code: .invalidPath) }
    let parent = directory == "/" ? "" : directory.trimmingTrailingSlashes
    let path = "\(parent)/\(name)"
    guard path.utf8.count <= 16_384 else { throw RemoteFailure.Failure(code: .invalidPath) }
    return path
  }

  static func parent(_ path: String) -> String {
    let path = path.trimmingTrailingSlashes
    guard let index = path.lastIndex(of: "/"), index != path.startIndex else { return "/" }
    return String(path[..<index])
  }

  static func navigationPath(_ input: String, relativeTo directory: String?) throws -> String {
    let path: String
    if input == "~" {
      path = "."
    } else if input.hasPrefix("~/") {
      path = "./\(input.dropFirst(2))"
    } else if input.hasPrefix("/") || directory == nil {
      path = input
    } else {
      path = "\(directory?.trimmingTrailingSlashes ?? "")/\(input)"
    }
    // Leave `..` and symlink resolution to the server and preserve literal whitespace.
    guard !input.isEmpty, !path.contains("\0"), path.utf8.count <= 16_384 else {
      throw RemoteFailure.Failure(code: .invalidPath)
    }
    return path
  }

  static func breadcrumbs(_ path: String) -> [String] {
    var ancestors = ["/"]
    var prefix = ""
    for component in path.split(separator: "/") {
      prefix += "/\(component)"
      ancestors.append(prefix)
    }
    return ancestors
  }

  static func shellSingleQuoted(_ value: String) -> String? {
    guard !value.isEmpty,
      !value.unicodeScalars.contains(where: {
        $0.value < 32 || (127...159).contains($0.value)
      })
    else { return nil }
    return "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
  }
}

extension String {
  fileprivate var trimmingTrailingSlashes: String {
    var value = self
    while value.last == "/" { value.removeLast() }
    return value
  }
}

enum TransferDirection { case upload, download }

struct UploadDestination: Equatable {
  let path: String
  let revision: Int
}

enum TransferStatus: String {
  case queued, running, finishing, cancelling, completed, cancelled, failed
  var key: String { "sftp.transfer.\(rawValue)" }
  var isActive: Bool { self == .running || self == .finishing || self == .cancelling }
}

@MainActor @Observable
final class FileTransfer: Identifiable {
  let id = UUID()
  let direction: TransferDirection
  let name: String
  let remotePath: String
  let source: URL?
  let sourceAccess: FileUploadSource?
  var overwrite: Bool
  var status: TransferStatus = .queued
  var bytesTransferred: UInt64 = 0
  var totalBytes: UInt64?
  var bytesPerSecond: Double?
  var estimatedRemainingSeconds: TimeInterval?
  var errorKey: String?
  var canOverwrite = false
  var downloadedURL: URL?
  var savedLocalURL: URL?
  let localDestination: URL?
  #if os(macOS)
    @ObservationIgnored let downloadDirectoryLease: DownloadDirectoryLease?
  #endif
  @ObservationIgnored var task: Task<Void, Never>?
  @ObservationIgnored var remoteFile: RemoteFile?
  @ObservationIgnored var opening: RemoteOperation?
  @ObservationIgnored var diskFile: TransferDiskFile?

  #if os(macOS)
    init(
      direction: TransferDirection, name: String, remotePath: String, source: URL?,
      overwrite: Bool, sourceAccess: FileUploadSource? = nil, localDestination: URL? = nil,
      downloadDirectoryLease: DownloadDirectoryLease? = nil
    ) {
      self.direction = direction
      self.name = name
      self.remotePath = remotePath
      self.source = source
      self.sourceAccess = sourceAccess
      self.overwrite = overwrite
      self.localDestination = localDestination
      self.downloadDirectoryLease = downloadDirectoryLease
    }
  #else
    init(
      direction: TransferDirection, name: String, remotePath: String, source: URL?,
      overwrite: Bool, sourceAccess: FileUploadSource? = nil, localDestination: URL? = nil
    ) {
      self.direction = direction
      self.name = name
      self.remotePath = remotePath
      self.source = source
      self.sourceAccess = sourceAccess
      self.overwrite = overwrite
      self.localDestination = localDestination
    }
  #endif

  var fractionCompleted: Double? {
    guard let totalBytes else { return nil }
    guard totalBytes > 0 else { return status == .completed ? 1 : 0 }
    return min(1, Double(bytesTransferred) / Double(totalBytes))
  }

  func connectionEnded(userInitiated: Bool) {
    guard status.isActive || status == .queued else { return }
    if status == .finishing, direction == .upload {
      status = .failed
      errorKey = "remote.error.commitUnknown"
      opening?.cancel()
      task?.cancel()
      return
    }
    status = userInitiated || status == .cancelling ? .cancelled : .failed
    errorKey = status == .failed ? "remote.error.connectionLost" : nil
    remoteFile?.cancel()
    opening?.cancel()
    task?.cancel()
  }
}

/// Owns only runtime transfer state; paths, file contents and tasks are never put
/// in SwiftData, preferences, logs, or the sync model.
@MainActor @Observable
final class RemoteFilesModel {
  private(set) var entries: [RemoteFileEntry] = []
  private(set) var path: String?
  private(set) var isConnected = false
  private(set) var isLoading = false
  private(set) var transfers: [FileTransfer] = []
  private(set) var failedBrowsePath: String?
  private(set) var subdirectoriesByPath: [String: [String]] = [:]
  private(set) var loadedTreePaths: Set<String> = []
  private(set) var loadingTreePaths: Set<String> = []
  var selectedName: String?
  var errorKey: String?
  var showUploadImporter = false
  @ObservationIgnored private let connection: SshConnection
  @ObservationIgnored private var browser: RemoteFiles?
  @ObservationIgnored private var browsing: Task<Void, Never>?
  @ObservationIgnored private var opening: RemoteOperation?
  @ObservationIgnored private var treeTasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var treeOperations: [String: RemoteOperation] = [:]
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var locationRevision = 0

  init(connection: SshConnection) { self.connection = connection }

  var selectedEntry: RemoteFileEntry? { entries.first { $0.name == selectedName } }
  var canDownloadSelection: Bool {
    isConnected && (selectedEntry?.kind == .regular || selectedEntry?.kind == .symlink)
  }

  var uploadDestination: UploadDestination? {
    guard isConnected, !isLoading, let path else { return nil }
    return UploadDestination(path: path, revision: locationRevision)
  }

  func isCurrentUploadDestination(_ destination: UploadDestination) -> Bool {
    isConnected && path == destination.path && locationRevision == destination.revision
  }

  func setConnected(_ connected: Bool, userInitiated: Bool = false) {
    isConnected = connected
    if !connected {
      suspendBrowser()
      entries = []
      selectedName = nil
      subdirectoriesByPath.removeAll()
      loadedTreePaths.removeAll()
      for transfer in transfers where transfer.status == .queued || transfer.status.isActive {
        transfer.connectionEnded(userInitiated: userInitiated)
      }
    }
  }

  func suspendBrowser() {
    generation += 1
    locationRevision += 1
    opening?.cancel()
    opening = nil
    browsing?.cancel()
    browsing = nil
    cancelTreeLoads()
    browser?.close()
    browser = nil
    isLoading = false
  }

  private func cancelTreeLoads() {
    for operation in treeOperations.values { operation.cancel() }
    treeOperations.removeAll()
    for task in treeTasks.values { task.cancel() }
    treeTasks.removeAll()
    loadingTreePaths.removeAll()
  }

  func recordDirectoryListing(path directoryPath: String, entries: [RemoteFileEntry]) {
    let normalized = Self.normalizeTreePath(directoryPath)
    let folders =
      entries
      .filter { $0.kind == .directory }
      .map(\.name)
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    subdirectoriesByPath[normalized] = folders
    loadedTreePaths.insert(normalized)

    // Ensure every ancestor along the current path points to its next segment
    // so the tree displays the full chain from `/` without extra round-trips.
    let ancestors = RemotePaths.breadcrumbs(normalized)
    if ancestors.count >= 2 {
      for idx in 0..<(ancestors.count - 1) {
        let parent = ancestors[idx]
        let childPath = ancestors[idx + 1]
        if let childName = childPath.split(separator: "/").last.map(String.init) {
          var existing = subdirectoriesByPath[parent] ?? []
          if !existing.contains(childName) {
            existing.append(childName)
            existing.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            subdirectoriesByPath[parent] = existing
          }
        }
      }
    }

    if subdirectoriesByPath.count > 128 {
      let protected = Set(ancestors)
      for key in subdirectoriesByPath.keys where !protected.contains(key) {
        subdirectoriesByPath.removeValue(forKey: key)
        loadedTreePaths.remove(key)
        if subdirectoriesByPath.count <= 128 { break }
      }
    }
  }

  func loadSubdirectories(of directoryPath: String, force: Bool = false) {
    let normalized = Self.normalizeTreePath(directoryPath)
    guard isConnected, !loadingTreePaths.contains(normalized) else { return }
    if !force && loadedTreePaths.contains(normalized) { return }
    let revision = generation
    let operation = RemoteOperation()
    treeOperations[normalized] = operation
    loadingTreePaths.insert(normalized)
    treeTasks[normalized] = Task { [weak self] in
      guard let self else { return }
      defer {
        self.treeOperations.removeValue(forKey: normalized)
        self.treeTasks.removeValue(forKey: normalized)
        self.loadingTreePaths.remove(normalized)
      }
      do {
        let client = try await connection.openFilesCancellable(operation: operation)
        defer { client.close() }
        let directory = try await client.listDirectory(path: normalized)
        guard !Task.isCancelled, self.isConnected, self.generation == revision else { return }
        self.recordDirectoryListing(path: directory.path, entries: directory.entries)
      } catch {
        // Leave partial/existing tree nodes intact; main browser reports SFTP errors.
      }
    }
  }

  static func normalizeTreePath(_ raw: String) -> String {
    let trimmed = raw.trimmingTrailingSlashes
    return trimmed.isEmpty ? "/" : trimmed
  }

  func retryBrowse() { browse(failedBrowsePath) }

  func browse(_ requestedPath: String? = nil, selecting name: String? = nil) {
    guard isConnected else { return }
    if let requestedPath, requestedPath != path { locationRevision += 1 }
    generation += 1
    let revision = generation
    let destination = requestedPath ?? path ?? "."
    opening?.cancel()
    let operation = RemoteOperation()
    opening = operation
    if browsing != nil {
      browser?.close()
      browser = nil
    }
    browsing?.cancel()
    isLoading = true
    errorKey = nil
    failedBrowsePath = nil
    browsing = Task { [weak self] in
      guard let self else { return }
      do {
        let client: RemoteFiles
        if let existing = browser {
          client = existing
        } else {
          client = try await connection.openFilesCancellable(operation: operation)
          guard revision == generation, !Task.isCancelled else {
            client.close()
            return
          }
          browser = client
        }
        let directory = try await client.listDirectory(path: destination)
        guard revision == generation, !Task.isCancelled else { return }
        entries = directory.entries
        path = directory.path
        recordDirectoryListing(path: directory.path, entries: directory.entries)
        selectedName = name.flatMap { candidate in
          directory.entries.contains { $0.name == candidate } ? candidate : nil
        }
      } catch {
        guard revision == generation, !Task.isCancelled else { return }
        if path == nil || destination == path {
          entries = []
          selectedName = nil
        }
        failedBrowsePath = destination
        errorKey = remoteErrorKey(error)
        let code = remoteCode(error)
        if code != .notFound && code != .permissionDenied && code != .invalidPath {
          browser?.close()
          browser = nil
        }
      }
      if revision == generation {
        isLoading = false
        browsing = nil
      }
    }
  }

  func open(_ entry: RemoteFileEntry) {
    selectedName = entry.name
    guard entry.kind == .directory || entry.kind == .symlink else { return }
    do { browse(try RemotePaths.child(path ?? ".", name: entry.name)) } catch {
      errorKey = remoteErrorKey(error)
    }
  }

  func createDirectory(name: String, in directory: String? = nil) async {
    await mutate(in: directory) { client, parent in
      try await client.createDirectory(path: RemotePaths.child(parent, name: name))
    }
  }

  func rename(_ entry: RemoteFileEntry, to name: String, in directory: String? = nil) async {
    await mutate(in: directory) { client, parent in
      try await client.rename(
        source: RemotePaths.child(parent, name: entry.name),
        destination: RemotePaths.child(parent, name: name))
    }
  }

  func remove(_ entry: RemoteFileEntry, in directory: String? = nil) async {
    await mutate(in: directory) { client, parent in
      try await client.remove(path: RemotePaths.child(parent, name: entry.name))
    }
  }

  func setPermissions(_ entry: RemoteFileEntry, mode: UInt32, in directory: String? = nil) async {
    await mutate(in: directory) { client, parent in
      try await client.setPermissions(
        path: RemotePaths.child(parent, name: entry.name), permissions: mode & 0o7777)
    }
  }

  private func mutate(
    in directory: String?, _ operation: (RemoteFiles, String) async throws -> Void
  ) async {
    if let directory, directory != path || isLoading {
      errorKey = "sftp.error.staleSelection"
      return
    }
    guard isConnected, let path, !isLoading else { return }
    let revision = generation
    isLoading = true
    errorKey = nil
    do {
      let client: RemoteFiles
      if let existing = browser {
        client = existing
      } else {
        let openOp = RemoteOperation()
        let opened = try await connection.openFilesCancellable(operation: openOp)
        guard revision == generation else {
          opened.close()
          return
        }
        browser = opened
        client = opened
      }
      try await operation(client, path)
    } catch {
      if revision == generation { errorKey = remoteErrorKey(error) }
    }
    guard revision == generation else { return }
    isLoading = false
    if errorKey == nil { browse() }
  }

  func upload(_ source: URL, overwrite: Bool = false) {
    enqueue(
      direction: .upload, name: source.lastPathComponent, source: source, overwrite: overwrite)
  }

  @discardableResult
  func upload(
    _ source: FileUploadSource, to destination: UploadDestination, overwrite: Bool = false
  )
    -> Bool
  {
    guard isCurrentUploadDestination(destination) else {
      errorKey = "sftp.error.staleSelection"
      return false
    }
    return enqueue(
      direction: .upload, name: source.url.lastPathComponent, source: source.url,
      overwrite: overwrite, sourceAccess: source, directory: destination.path)
  }

  static let maxEditableFileBytes = 512 * 1024

  func readTextFile(at remotePath: String) async throws -> String {
    guard isConnected else { throw RemoteFailure.Failure(code: .notConnected) }
    let operation = RemoteOperation()
    let ownedClient: RemoteFiles?
    let client: RemoteFiles
    if let existing = browser {
      ownedClient = nil
      client = existing
    } else {
      let opened = try await connection.openFilesCancellable(operation: operation)
      ownedClient = opened
      client = opened
    }
    defer { ownedClient?.close() }
    let reader = try await client.openReaderCancellable(path: remotePath, operation: operation)
    if let size = reader.size(), size > UInt64(Self.maxEditableFileBytes) {
      reader.cancel()
      throw RemoteFileEditError.tooLarge
    }
    var bytes = Data()
    while true {
      try Task.checkCancellation()
      let chunk = try await reader.readChunk()
      if chunk.isEmpty { break }
      if bytes.count + chunk.count > Self.maxEditableFileBytes {
        reader.cancel()
        throw RemoteFileEditError.tooLarge
      }
      bytes.append(chunk)
    }
    try await reader.finish()
    guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
      throw RemoteFileEditError.binaryNotSupported
    }
    return text
  }

  func writeTextFile(_ content: String, to remotePath: String) async throws {
    guard isConnected else { throw RemoteFailure.Failure(code: .notConnected) }
    let bytes = Data(content.utf8)
    guard bytes.count <= Self.maxEditableFileBytes else { throw RemoteFileEditError.tooLarge }
    let operation = RemoteOperation()
    let ownedClient: RemoteFiles?
    let client: RemoteFiles
    if let existing = browser {
      ownedClient = nil
      client = existing
    } else {
      let opened = try await connection.openFilesCancellable(operation: operation)
      ownedClient = opened
      client = opened
    }
    defer { ownedClient?.close() }
    let writer = try await client.openWriterCancellable(
      path: remotePath, size: UInt64(bytes.count), overwrite: true, operation: operation)
    var offset = 0
    while offset < bytes.count {
      try Task.checkCancellation()
      let end = min(bytes.count, offset + TransferDiskFile.chunkBytes)
      try await writer.writeChunk(bytes: Data(bytes[offset..<end]))
      offset = end
    }
    try await writer.finish()
    if browser != nil { browse() }
  }

  #if os(macOS)
    func download(
      _ entry: RemoteFileEntry? = nil, from directory: String? = nil,
      to localDestination: URL? = nil, toDirectory lease: DownloadDirectoryLease? = nil
    ) {
      if let directory, directory != path || isLoading {
        errorKey = "sftp.error.staleSelection"
        return
      }
      guard let entry = entry ?? selectedEntry, entry.kind == .regular || entry.kind == .symlink
      else { return }
      enqueue(
        direction: .download, name: entry.name, source: nil, overwrite: false,
        localDestination: localDestination, downloadDirectoryLease: lease)
    }

    @discardableResult
    private func enqueue(
      direction: TransferDirection, name: String, source: URL?, overwrite: Bool,
      sourceAccess: FileUploadSource? = nil, directory: String? = nil,
      localDestination: URL? = nil, downloadDirectoryLease: DownloadDirectoryLease? = nil
    ) -> Bool {
      guard isConnected else {
        errorKey = "remote.error.notConnected"
        return false
      }
      guard transfers.count < 50 else {
        errorKey = "sftp.error.queueFull"
        return false
      }
      do {
        let remotePath = try RemotePaths.child(directory ?? path ?? ".", name: name)
        transfers.append(
          FileTransfer(
            direction: direction, name: name, remotePath: remotePath, source: source,
            overwrite: overwrite, sourceAccess: sourceAccess, localDestination: localDestination,
            downloadDirectoryLease: downloadDirectoryLease))
        startQueuedTransfers()
        return true
      } catch {
        errorKey = remoteErrorKey(error)
        return false
      }
    }
  #else
    func download(
      _ entry: RemoteFileEntry? = nil, from directory: String? = nil,
      to localDestination: URL? = nil
    ) {
      if let directory, directory != path || isLoading {
        errorKey = "sftp.error.staleSelection"
        return
      }
      guard let entry = entry ?? selectedEntry, entry.kind == .regular || entry.kind == .symlink
      else { return }
      enqueue(
        direction: .download, name: entry.name, source: nil, overwrite: false,
        localDestination: localDestination)
    }

    @discardableResult
    private func enqueue(
      direction: TransferDirection, name: String, source: URL?, overwrite: Bool,
      sourceAccess: FileUploadSource? = nil, directory: String? = nil,
      localDestination: URL? = nil
    ) -> Bool {
      guard isConnected else {
        errorKey = "remote.error.notConnected"
        return false
      }
      guard transfers.count < 50 else {
        errorKey = "sftp.error.queueFull"
        return false
      }
      do {
        let remotePath = try RemotePaths.child(directory ?? path ?? ".", name: name)
        transfers.append(
          FileTransfer(
            direction: direction, name: name, remotePath: remotePath, source: source,
            overwrite: overwrite, sourceAccess: sourceAccess, localDestination: localDestination))
        startQueuedTransfers()
        return true
      } catch {
        errorKey = remoteErrorKey(error)
        return false
      }
    }
  #endif

  func cancel(_ transfer: FileTransfer) {
    if transfer.status == .queued {
      transfer.status = .cancelled
      return
    }
    guard transfer.status == .running || transfer.status == .cancelling else { return }
    transfer.status = .cancelling
    transfer.remoteFile?.cancel()
    transfer.opening?.cancel()
    transfer.task?.cancel()
  }

  func retry(_ transfer: FileTransfer, overwrite: Bool = false) {
    guard isConnected, transfer.status == .failed || transfer.status == .cancelled else { return }
    transfer.overwrite = transfer.overwrite || overwrite
    transfer.bytesTransferred = 0
    transfer.totalBytes = nil
    transfer.bytesPerSecond = nil
    transfer.estimatedRemainingSeconds = nil
    transfer.errorKey = nil
    transfer.canOverwrite = false
    transfer.downloadedURL = nil
    transfer.savedLocalURL = nil
    transfer.diskFile = nil
    transfer.status = .queued
    startQueuedTransfers()
  }

  func clearFinishedTransfers() {
    transfers.removeAll { !$0.status.isActive && $0.status != .queued }
  }

  private func startQueuedTransfers() {
    guard isConnected else { return }
    var available = 2 - transfers.filter { $0.status.isActive }.count
    for transfer in transfers where transfer.status == .queued && available > 0 {
      available -= 1
      transfer.status = .running
      transfer.task = Task { [weak self, weak transfer] in
        guard let self, let transfer else { return }
        await run(transfer)
        transfer.task = nil
        transfer.remoteFile = nil
        transfer.opening = nil
        startQueuedTransfers()
      }
    }
  }

  private func run(_ transfer: FileTransfer) async {
    let disk = TransferDiskFile()
    let operation = RemoteOperation()
    transfer.opening = operation
    transfer.diskFile = disk
    do {
      try Task.checkCancellation()
      let ownedClient: RemoteFiles?
      let client: RemoteFiles
      if let existing = browser {
        ownedClient = nil
        client = existing
      } else {
        let opened = try await connection.openFilesCancellable(operation: operation)
        ownedClient = opened
        client = opened
      }
      defer { ownedClient?.close() }
      try Task.checkCancellation()
      let remote: RemoteFile
      if transfer.direction == .upload, let source = transfer.source {
        let size = try await disk.openUpload(source)
        try Task.checkCancellation()
        transfer.totalBytes = size
        remote = try await client.openWriterCancellable(
          path: transfer.remotePath, size: size, overwrite: transfer.overwrite, operation: operation
        )
      } else {
        _ = try await disk.openDownload(name: transfer.name)
        try Task.checkCancellation()
        remote = try await client.openReaderCancellable(
          path: transfer.remotePath, operation: operation)
        transfer.totalBytes = remote.size()
      }
      ownedClient?.close()
      transfer.remoteFile = remote
      if Task.isCancelled {
        remote.cancel()
        throw CancellationError()
      }
      var count: UInt64 = 0
      var lastReportedCount: UInt64 = 0
      var updated = ContinuousClock.now
      var smoothedRate: Double?
      while true {
        try Task.checkCancellation()
        let chunk: Data
        if transfer.direction == .upload {
          chunk = try await disk.readChunk()
          if chunk.isEmpty { break }
          try await remote.writeChunk(bytes: chunk)
        } else {
          chunk = try await remote.readChunk()
          if chunk.isEmpty { break }
          try await disk.writeChunk(chunk)
        }
        count += UInt64(chunk.count)
        let now = ContinuousClock.now
        let elapsed = updated.duration(to: now)
        if elapsed >= .milliseconds(100) {
          let seconds =
            Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000.0
          if seconds > 0 {
            let instantRate = Double(count - lastReportedCount) / seconds
            let rate = smoothedRate.map { $0 * 0.65 + instantRate * 0.35 } ?? instantRate
            smoothedRate = rate
            transfer.bytesPerSecond = rate
            if let total = transfer.totalBytes, total > count, rate > 1 {
              transfer.estimatedRemainingSeconds = Double(total - count) / rate
            } else {
              transfer.estimatedRemainingSeconds = nil
            }
          }
          transfer.bytesTransferred = count
          lastReportedCount = count
          updated = now
        }
      }
      try Task.checkCancellation()
      transfer.status = .finishing
      transfer.bytesPerSecond = nil
      transfer.estimatedRemainingSeconds = nil
      try await remote.finish()
      transfer.bytesTransferred = count
      if transfer.direction == .download {
        let tempURL = try await disk.finishDownload()
        #if os(macOS)
          if let destination = transfer.localDestination {
            try await FileExportIO.copy(source: tempURL, destination: destination)
            await disk.close(removeDownload: true)
            transfer.savedLocalURL = destination
            transfer.downloadedURL = nil
          } else if let lease = transfer.downloadDirectoryLease {
            let saved = try await FileExportIO.copyIntoDirectory(
              source: tempURL, directory: lease.url, fileName: transfer.name)
            await disk.close(removeDownload: true)
            transfer.savedLocalURL = saved
            transfer.downloadedURL = nil
          } else {
            transfer.downloadedURL = tempURL
          }
        #else
          transfer.downloadedURL = tempURL
        #endif
      } else {
        await disk.close(removeDownload: false)
      }
      transfer.status = .completed
      if transfer.direction == .upload, browser != nil { browse() }
    } catch {
      transfer.remoteFile?.cancel()
      transfer.bytesPerSecond = nil
      transfer.estimatedRemainingSeconds = nil
      await disk.close(removeDownload: true)
      if transfer.status == .failed,
        transfer.errorKey == "remote.error.connectionLost"
          || transfer.errorKey == "remote.error.commitUnknown"
      {
        return
      }
      if Task.isCancelled || (error as? CancellationError) != nil || remoteCode(error) == .cancelled
      {
        transfer.status = .cancelled
        transfer.errorKey = nil
      } else {
        transfer.status = .failed
        transfer.errorKey = remoteErrorKey(error, localKey: "sftp.error.localFile")
        transfer.canOverwrite = transfer.direction == .upload && remoteCode(error) == .alreadyExists
      }
    }
  }
}

func remoteCode(_ error: Error) -> RemoteFailureCode? {
  if case RemoteFailure.Failure(let code) = error { return code }
  return nil
}

func remoteErrorKey(_ error: Error, localKey: String = "remote.error.remoteFailure") -> String {
  guard let code = remoteCode(error) else { return localKey }
  return switch code {
  case .notConnected: "remote.error.notConnected"
  case .cancelled: "remote.error.cancelled"
  case .timeout: "remote.error.timeout"
  case .permissionDenied: "remote.error.permissionDenied"
  case .notFound: "remote.error.notFound"
  case .alreadyExists: "remote.error.alreadyExists"
  case .unsupported: "remote.error.unsupported"
  case .invalidPath: "remote.error.invalidPath"
  case .directoryTooLarge: "remote.error.directoryTooLarge"
  case .outputLimit: "remote.error.outputLimit"
  case .malformedData: "remote.error.malformedData"
  case .connectionLost: "remote.error.connectionLost"
  case .remoteFailure: "remote.error.remoteFailure"
  case .invalidTransfer: "remote.error.invalidTransfer"
  case .invalidCommand, .invalidServiceName: "ssh.error.invalidConfiguration"
  case .commitUnknown: "remote.error.commitUnknown"
  }
}
