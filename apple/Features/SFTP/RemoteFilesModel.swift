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
  @ObservationIgnored private(set) var sourceAccess: FileUploadSource?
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
    @ObservationIgnored private(set) var downloadDirectoryLease: DownloadDirectoryLease?
    private let usesDownloadDirectory: Bool

    func renewDownloadDirectory(using preferences: AppPreferences?) {
      if usesDownloadDirectory { downloadDirectoryLease = preferences?.resolveDownloadDirectory() }
    }
  #endif
  var task: Task<Void, Never>?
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
      usesDownloadDirectory = downloadDirectoryLease != nil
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

  var inProgress: Bool { status.isActive || status == .queued }
  var needsExport: Bool { status == .completed && downloadedURL != nil && savedLocalURL == nil }
  var canClear: Bool { task == nil && !inProgress && !needsExport }
  var canRetry: Bool { task == nil && (status == .failed || status == .cancelled) }

  func releaseAccess() {
    sourceAccess = nil
    #if os(macOS)
      downloadDirectoryLease = nil
    #endif
  }

  func didExport(to destination: URL) {
    guard needsExport else { return }
    savedLocalURL = destination
    downloadedURL = nil
    errorKey = nil
    if let diskFile {
      self.diskFile = nil
      Task { await diskFile.close(removeDownload: true) }
    }
  }

  var fractionCompleted: Double? {
    guard let totalBytes else { return nil }
    guard totalBytes > 0 else { return status == .completed ? 1 : 0 }
    return min(1, Double(bytesTransferred) / Double(totalBytes))
  }

  func connectionEnded(userInitiated: Bool) {
    guard status.isActive || status == .queued else { return }
    bytesPerSecond = nil
    estimatedRemainingSeconds = nil
    overwrite = false
    if direction == .download, task == nil { releaseAccess() }
    if status == .finishing, direction == .download {
      // Remote CLOSE will report a lost connection. A completed remote read
      // can still be synchronized and exported locally without the session.
      return
    }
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

// Swift String equality folds canonical Unicode equivalents. Remote paths do not.
struct RemoteNameID: Hashable, Sendable, ExpressibleByStringLiteral {
  init(stringLiteral value: String) { name = value }
  let name: String
  init(_ name: String) { self.name = name }
  static func == (lhs: Self, rhs: Self) -> Bool { lhs.name.utf8.elementsEqual(rhs.name.utf8) }
  func hash(into hasher: inout Hasher) {
    // Hash the contiguous bytes in one pass. Equality still distinguishes
    // canonically equivalent names stored separately by a remote filesystem.
    if name.utf8.withContiguousStorageIfAvailable({
      hasher.combine(bytes: UnsafeRawBufferPointer($0))
    }) == nil {
      let bytes = Array(name.utf8)
      bytes.withUnsafeBytes { hasher.combine(bytes: $0) }
    }
  }
}

// Serialize remote writes across tabs for the same account. Waiting is FIFO
// and cancellable, and distinct byte spellings remain independent.
@MainActor
final class RemoteWriteQueue {
  struct Key: Hashable {
    let server: RemoteServerIdentity?
    let path: RemoteNameID
  }

  static let shared = RemoteWriteQueue()
  private struct Waiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, Error>
  }
  private var waiting: [Key: [Waiter]] = [:]

  func acquire(_ key: Key) async throws {
    try Task.checkCancellation()
    guard waiting[key] != nil else {
      waiting[key] = []
      return
    }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        waiting[key]?.append(Waiter(id: id, continuation: continuation))
      }
    } onCancel: {
      Task { @MainActor in
        guard let index = self.waiting[key]?.firstIndex(where: { $0.id == id }) else { return }
        let waiter = self.waiting[key]?.remove(at: index)
        waiter?.continuation.resume(throwing: CancellationError())
      }
    }
  }

  func release(_ key: Key) {
    if waiting[key]?.isEmpty == false {
      waiting[key]?.removeFirst().continuation.resume()
    } else {
      waiting.removeValue(forKey: key)
    }
  }
}

extension RemoteFileEntry {
  var remoteNameID: RemoteNameID { RemoteNameID(name) }
}

enum RemoteFileSortKey {
  case name, size, modified

  func sortedEntries(_ entries: [RemoteFileEntry], ascending: Bool) -> [RemoteFileEntry] {
    entries.sorted { lhs, rhs in
      let lhsDir = lhs.kind == .directory
      let rhsDir = rhs.kind == .directory
      if lhsDir != rhsDir { return lhsDir }
      let comparison: ComparisonResult
      switch self {
      case .name:
        comparison = lhs.name.localizedStandardCompare(rhs.name)
      case .size:
        let l = lhs.size ?? 0
        let r = rhs.size ?? 0
        comparison =
          l == r
          ? lhs.name.localizedStandardCompare(rhs.name)
          : (l < r ? .orderedAscending : .orderedDescending)
      case .modified:
        let l = lhs.modifiedSeconds ?? 0
        let r = rhs.modifiedSeconds ?? 0
        comparison =
          l == r
          ? lhs.name.localizedStandardCompare(rhs.name)
          : (l < r ? .orderedAscending : .orderedDescending)
      }
      return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
    }
  }
}

struct RemoteFileFilter: Equatable {
  let query: String
  let hideDotFiles: Bool

  func matches(_ name: String) -> Bool {
    if hideDotFiles && name.hasPrefix(".") { return false }
    return query.isEmpty || name.localizedCaseInsensitiveContains(query)
  }
}

struct TerminalDirectoryFollow {
  private(set) var pending: String?

  mutating func update(_ directory: String?, enabled: Bool, bastionMode: Bool) {
    pending = enabled && !bastionMode ? directory : nil
  }

  mutating func takeDestination(current: String?, ready: Bool) -> String? {
    guard ready, let pending else { return nil }
    self.pending = nil
    let destination = RemoteFilesModel.normalizeTreePath(pending)
    if let current, RemoteFilesModel.normalizeTreePath(current).utf8.elementsEqual(destination.utf8)
    {
      return nil
    }
    return destination
  }
}

struct ListingRequest: Equatable {
  let revision: UUID
  let sort: RemoteFileSortKey
  let ascending: Bool
  let filter: RemoteFileFilter
  let locale = Locale.current.identifier

  func sameOrder(as other: Self) -> Bool {
    revision == other.revision && sort == other.sort && ascending == other.ascending
      && locale == other.locale
  }
}

struct PreparedListing {
  let request: ListingRequest
  let sorted: [RemoteFileEntry]
  let listing: RemoteFileListing

  init(_ source: [RemoteFileEntry], request: ListingRequest, previous: Self?) {
    self.request = request
    if let previous, request.sameOrder(as: previous.request) {
      sorted = previous.sorted
    } else {
      sorted = request.sort.sortedEntries(source, ascending: request.ascending)
    }
    listing = RemoteFileListing(sorted, filter: request.filter)
  }

  static func unchanged(_ old: [RemoteFileEntry], _ new: [RemoteFileEntry]) -> Bool {
    old.count == new.count
      && zip(old, new).allSatisfy {
        $0.name.utf8.elementsEqual($1.name.utf8) && $0 == $1
      }
  }

  nonisolated static func prepare(
    _ source: [RemoteFileEntry], request: ListingRequest, previous: Self?
  ) async throws -> Self {
    if !request.filter.query.isEmpty {
      try await Task.sleep(for: .milliseconds(100))
    }
    try Task.checkCancellation()
    return Self(source, request: request, previous: previous)
  }
}

struct RemoteFileListing {
  let rows: [RemoteFileEntry]
  private let positions: [RemoteNameID: Int]

  init(_ sorted: [RemoteFileEntry], filter: RemoteFileFilter) {
    let visible =
      filter.query.isEmpty && !filter.hideDotFiles
      ? sorted : sorted.filter { filter.matches($0.name) }
    rows = visible
    positions = Dictionary(
      visible.indices.lazy.map { (visible[$0].remoteNameID, $0) },
      uniquingKeysWith: { first, _ in first })
  }

  func position(of name: String) -> Int? { positions[RemoteNameID(name)] }

  func selection(_ names: Set<RemoteNameID>) -> [RemoteFileEntry] {
    guard !names.isEmpty else { return [] }
    // Preserve listing order and avoid collapsing names with distinct UTF-8 spellings.
    if positions.count == rows.count {
      if names.count == 1, let name = names.first {
        guard let index = positions[name] else { return [] }
        return [rows[index]]
      }
      if names.count < rows.count / 8 {
        return names.compactMap { positions[$0] }.sorted().map { rows[$0] }
      }
    }
    return rows.filter { names.contains($0.remoteNameID) }
  }
}

/// Owns only runtime transfer state; paths, file contents and tasks are never put
/// in SwiftData, preferences, logs, or the sync model.
@MainActor @Observable
final class RemoteFilesModel {
  private(set) var entries: [RemoteFileEntry] = [] {
    didSet {
      invalidateListing()
    }
  }

  private(set) var listingRevision = UUID()
  @ObservationIgnored private var smallListing: PreparedListing?
  private var largeListing: PreparedListing?
  var listingSort: RemoteFileSortKey = .name
  var listingAscending = true
  var listingHideDotFiles = false
  var showsFilter = false
  var fileFilter = ""

  func needsListing(_ request: ListingRequest) -> Bool {
    entries.count >= Self.largeDirectoryThreshold && largeListing?.request != request
  }

  private func invalidateListing() {
    listingRevision = UUID()
    smallListing = nil
    largeListing = nil
  }

  nonisolated private static let largeDirectoryThreshold = 512

  func listing(_ request: ListingRequest) -> RemoteFileListing? {
    if entries.count >= Self.largeDirectoryThreshold {
      // Keep the mounted rows only for this directory revision.
      return largeListing?.request.revision == request.revision ? largeListing?.listing : nil
    }
    if smallListing?.request != request {
      smallListing = PreparedListing(entries, request: request, previous: smallListing)
    }
    return smallListing?.listing
  }

  func prepareListing(_ request: ListingRequest) async {
    guard request.revision == listingRevision, !Task.isCancelled,
      let result = try? await PreparedListing.prepare(
        entries, request: request, previous: largeListing),
      !Task.isCancelled, request.revision == listingRevision
    else { return }
    largeListing = result
  }

  private(set) var path: String?
  private(set) var isConnected = false
  private(set) var isLoading = false
  static let transferLimit = 50
  private(set) var transfers: [FileTransfer] = []
  var unsavedDownloadIDs: Set<UUID> {
    Set(
      transfers.filter {
        $0.needsExport || ($0.direction == .download && $0.status == .finishing)
      }.map(\.id))
  }
  private(set) var failedBrowsePath: String?
  private(set) var channelIssue: String?
  private(set) var firstOpenMilliseconds: Int?
  private(set) var firstListMilliseconds: Int?
  @ObservationIgnored var initialAssetPath: String?
  @ObservationIgnored var onAssetDirectory: ((String) -> Void)?
  var openingChannel: Bool { isLoading && browser == nil }
  private static func elapsed(_ start: ContinuousClock.Instant) -> Int {
    let elapsed = start.duration(to: .now).components
    return max(1, Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
  }
  private(set) var openedBrowser = false
  private(set) var subdirectoriesByPath: [RemoteNameID: [String]] = [:] {
    didSet { treeCache = nil }
  }
  @ObservationIgnored private var treeCache:
    (expanded: Set<RemoteNameID>, nodes: [RemoteDirectoryTreeNode])?

  func treeNodes(expanded: Set<RemoteNameID>) -> [RemoteDirectoryTreeNode] {
    let directories = subdirectoriesByPath
    if let treeCache, treeCache.expanded == expanded { return treeCache.nodes }
    let nodes = RemoteDirectoryTreeNode.flattened(
      subdirectoriesByPath: directories, expandedPaths: expanded)
    treeCache = (expanded, nodes)
    return nodes
  }

  private(set) var loadedTreePaths: Set<RemoteNameID> = []
  private(set) var loadingTreePaths: Set<RemoteNameID> = []
  private(set) var selectedNames: Set<RemoteNameID> = []
  @ObservationIgnored var topVisibleEntry: RemoteNameID?
  private var selectionAnchor: String?
  private var cursor: String?
  var selectedName: String? {
    get { cursor }
    set {
      cursor = newValue
      selectionAnchor = newValue
      selectedNames = newValue.map { Set([RemoteNameID($0)]) } ?? []
    }
  }

  func select(_ name: String, among listing: RemoteFileListing, extending: Bool, toggling: Bool) {
    let visible = listing.rows
    if extending, let anchor = selectionAnchor,
      let start = listing.position(of: anchor),
      let end = listing.position(of: name)
    {
      let range = visible[min(start, end)...max(start, end)].map(\.remoteNameID)
      selectedNames = toggling ? selectedNames.union(range) : Set(range)
      cursor = name
    } else if toggling {
      if selectedNames.remove(RemoteNameID(name)) != nil {
        cursor = visible.first { selectedNames.contains($0.remoteNameID) }?.name
      } else {
        selectedNames.insert(RemoteNameID(name))
        cursor = name
      }
      selectionAnchor = cursor
    } else {
      selectedName = name
    }
  }

  func selectAll(_ visible: [RemoteFileEntry]) {
    selectedNames = Set(visible.map(\.remoteNameID))
    cursor = visible.first?.name
    selectionAnchor = cursor
  }

  #if os(macOS)
    func selectRange(from start: Int, to end: Int, in listing: RemoteFileListing, adding: Bool) {
      let rows = listing.rows
      guard rows.indices.contains(start), rows.indices.contains(end) else { return }
      let selected = rows[min(start, end)...max(start, end)].lazy.map(\.remoteNameID)
      selectedNames = adding ? selectedNames.union(selected) : Set(selected)
      selectionAnchor = rows[start].name
      cursor = rows[end].name
    }
  #endif

  func retainSelection(matching matches: (String) -> Bool) {
    selectedNames = selectedNames.filter { matches($0.name) }
    if let cursor, !selectedNames.contains(RemoteNameID(cursor)) {
      self.cursor = entries.first { selectedNames.contains($0.remoteNameID) }?.name
    }
    if let selectionAnchor, !selectedNames.contains(RemoteNameID(selectionAnchor)) {
      self.selectionAnchor = cursor
    }
  }

  // Retry belongs only to the failed directory request, never a later file operation.
  var errorKey: String? {
    didSet {
      failedBrowsePath = nil
      failedLocationIndex = nil
    }
  }
  var showUploadImporter = false
  @ObservationIgnored private var connection: SshConnection?
  @ObservationIgnored private var browser: RemoteFiles?
  @ObservationIgnored private var treeBrowser: RemoteFiles?
  @ObservationIgnored private var browsing: Task<Void, Never>?
  @ObservationIgnored private var opening: RemoteOperation?
  @ObservationIgnored private var treeTasks: [RemoteNameID: Task<Void, Never>] = [:]
  @ObservationIgnored private var treeOpening: Task<RemoteFiles, Error>?
  @ObservationIgnored private var treeOpenOperation: RemoteOperation?
  var expandedTreePaths: Set<RemoteNameID> = ["/"]
  @ObservationIgnored var directoryFollow = TerminalDirectoryFollow()
  @ObservationIgnored private var lastListingTime: ContinuousClock.Instant?
  @ObservationIgnored private var uploadRefresh: Task<Void, Never>?
  @ObservationIgnored private var pendingRefresh: Set<RemoteNameID> = []
  @ObservationIgnored private var browserSuspended = false
  private var generation = 0
  var directoryRevision: Int { generation }
  @ObservationIgnored private var locationRevision = 0

  private let server: RemoteServerIdentity?
  private let allowsBackgroundFirstListing: Bool

  init(connection: SshConnection, target: ConnectionTarget? = nil, directAsset: Bool = false) {
    allowsBackgroundFirstListing = directAsset
    self.connection = connection
    server = target.map(RemoteServerIdentity.init)
  }

  var selectedEntry: RemoteFileEntry? {
    guard selectedNames.count == 1, let selectedName else { return nil }
    return entries.first { $0.name.utf8.elementsEqual(selectedName.utf8) }
  }
  var uploadDestination: UploadDestination? {
    guard isConnected, !isLoading, let path else { return nil }
    return UploadDestination(path: path, revision: locationRevision)
  }

  func isCurrentUploadDestination(_ destination: UploadDestination) -> Bool {
    isConnected && path?.utf8.elementsEqual(destination.path.utf8) == true
      && locationRevision == destination.revision
  }

  private func openFiles(operation: RemoteOperation) async throws -> RemoteFiles {
    guard isConnected, let connection else { throw RemoteFailure.Failure(code: .notConnected) }
    return try await connection.openFilesCancellable(operation: operation)
  }

  // A suspended session can resume. Only a permanent end releases retry grants.
  func endSession(userInitiated: Bool) {
    setConnected(false, userInitiated: userInitiated)
    connection = nil
    onAssetDirectory = nil
    for transfer in transfers where transfer.task == nil { transfer.releaseAccess() }
  }

  func setConnected(_ connected: Bool, userInitiated: Bool = false) {
    guard connection != nil else { return }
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

  func resumeBrowser() {
    browserSuspended = false
    guard let path, isConnected, !isLoading else { return }
    if browser == nil || pendingRefresh.contains(RemoteNameID(path))
      || Self.isStale(lastListingTime, now: .now)
    {
      browse(path, selecting: selectedName, historyIndex: nil, keepListingOnError: true)
    }
  }

  static func isStale(_ last: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Bool {
    guard let last else { return true }
    return last.duration(to: now) >= .seconds(30)
  }

  /// Hides the browser UI while the SSH connection stays alive. Keeps an idle SFTP
  /// channel and cached listing warm so reopening SFTP or switching tabs is instant.
  func pauseBrowser() {
    browserSuspended = true
    if uploadRefresh != nil, let path { pendingRefresh.insert(RemoteNameID(path)) }
    cancelUploadRefresh()
    cancelTreeLoads()
    // Let an explicitly requested first asset listing finish across a quick
    // collapse or tab switch. Suspension and closing still invalidate it.
    if path == nil && isLoading && allowsBackgroundFirstListing { return }
    if browsing != nil {
      generation += 1
      opening?.cancel()
      opening = nil
      browsing?.cancel()
      browsing = nil
      browser?.close()
      browser = nil
      isLoading = false
    }
  }

  func suspendBrowser() {
    browserSuspended = true
    treeCache = nil
    topVisibleEntry = nil
    lastListingTime = nil
    cancelUploadRefresh()
    pendingRefresh.removeAll()
    invalidateListing()
    selectedName = nil
    generation += 1
    locationRevision += 1
    opening?.cancel()
    opening = nil
    browsing?.cancel()
    browsing = nil
    cancelTreeLoads()
    browser?.close()
    browser = nil
    treeBrowser?.close()
    treeBrowser = nil
    isLoading = false
  }

  private func cancelTreeLoads() {
    let hadActive = !treeTasks.isEmpty
    treeOpenOperation?.cancel()
    treeOpenOperation = nil
    treeOpening?.cancel()
    treeOpening = nil
    for task in treeTasks.values { task.cancel() }
    treeTasks.removeAll()
    loadingTreePaths.removeAll()
    if hadActive {
      treeBrowser?.close()
      treeBrowser = nil
    }
  }

  nonisolated private static func folderNames(_ entries: [RemoteFileEntry]) async -> [String] {
    entries
      .filter { $0.kind == .directory }
      .map(\.name)
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  private func recordDirectoryListing(path directoryPath: String, folders: [String]) {
    let normalized = Self.normalizeTreePath(directoryPath)
    let key = RemoteNameID(normalized)
    // Swift String equality folds distinct remote filenames.
    if subdirectoriesByPath[key]?.elementsEqual(
      folders,
      by: {
        $0.utf8.elementsEqual($1.utf8)
      }) != true
    {
      subdirectoriesByPath[key] = folders
    }
    if !loadedTreePaths.contains(key) { loadedTreePaths.insert(key) }

    // Ensure every ancestor along the current path points to its next segment
    // so the tree displays the full chain from `/` without extra round-trips.
    let ancestors = RemotePaths.breadcrumbs(normalized)
    if ancestors.count >= 2 {
      for idx in 0..<(ancestors.count - 1) {
        let parent = RemoteNameID(ancestors[idx])
        let childPath = ancestors[idx + 1]
        if let childName = childPath.split(separator: "/").last.map(String.init) {
          var existing = subdirectoriesByPath[parent] ?? []
          if !existing.contains(where: { $0.utf8.elementsEqual(childName.utf8) }) {
            existing.append(childName)
            existing.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            subdirectoriesByPath[parent] = existing
          }
        }
      }
    }

    if subdirectoriesByPath.count > 128 {
      var protected = Set(ancestors.map { RemoteNameID($0) })
      for expanded in expandedTreePaths {
        protected.formUnion(RemotePaths.breadcrumbs(expanded.name).map { RemoteNameID($0) })
      }
      if let path {
        protected.formUnion(RemotePaths.breadcrumbs(path).map { RemoteNameID($0) })
      }
      for key in subdirectoriesByPath.keys where !protected.contains(key) {
        subdirectoriesByPath.removeValue(forKey: key)
        loadedTreePaths.remove(key)
        if subdirectoriesByPath.count <= 128 { break }
      }
    }
  }

  private func sharedTreeBrowser() async throws -> RemoteFiles {
    if let treeBrowser { return treeBrowser }
    if let treeOpening { return try await treeOpening.value }
    guard let connection, isConnected else { throw CancellationError() }
    let operation = RemoteOperation()
    let revision = generation
    treeOpenOperation = operation
    let task = Task { [weak self] in
      defer {
        if self?.treeOpenOperation === operation {
          self?.treeOpenOperation = nil
          self?.treeOpening = nil
        }
      }
      try Task.checkCancellation()
      let opened = try await connection.openFilesCancellable(operation: operation)
      guard let self, !Task.isCancelled, self.generation == revision,
        self.treeOpenOperation === operation, self.isConnected
      else {
        opened.close()
        throw CancellationError()
      }
      self.treeBrowser = opened
      return opened
    }
    treeOpening = task
    return try await task.value
  }

  func loadSubdirectories(of directoryPath: String, force: Bool = false) {
    let normalized = Self.normalizeTreePath(directoryPath)
    let key = RemoteNameID(normalized)
    guard isConnected, !loadingTreePaths.contains(key) else { return }
    if !force && loadedTreePaths.contains(key) { return }
    let revision = generation
    loadingTreePaths.insert(key)
    treeTasks[key] = Task { [weak self] in
      guard let self, !Task.isCancelled else { return }
      defer {
        if !Task.isCancelled, self.generation == revision {
          self.treeTasks.removeValue(forKey: key)
          self.loadingTreePaths.remove(key)
        }
      }
      guard let client = try? await sharedTreeBrowser(), !Task.isCancelled,
        generation == revision, treeBrowser === client
      else { return }
      do {
        let directory = try await client.listDirectory(path: normalized)
        try Task.checkCancellation()
        let folders = await Self.folderNames(directory.entries)
        guard !Task.isCancelled, isConnected, generation == revision, treeBrowser === client
        else { return }
        recordDirectoryListing(path: directory.path, folders: folders)
      } catch {
        guard !Task.isCancelled, generation == revision, treeBrowser === client else { return }
        let code = remoteCode(error)
        if code != .notFound && code != .permissionDenied && code != .invalidPath {
          client.close()
          treeBrowser = nil
        }
      }
    }
  }

  private func invalidateTree(at target: String) {
    // A late listing must not recreate a removed branch, including on partial batch failure.
    cancelTreeLoads()
    let prefix = (target + "/").utf8
    let root = RemoteNameID(target)
    for key in subdirectoriesByPath.keys where key == root || key.name.utf8.starts(with: prefix) {
      subdirectoriesByPath.removeValue(forKey: key)
      loadedTreePaths.remove(key)
    }
    let parent = RemoteNameID(RemotePaths.parent(target))
    loadedTreePaths.remove(parent)
    subdirectoriesByPath[parent]?.removeAll { name in
      (try? RemotePaths.child(parent.name, name: name))?.utf8.elementsEqual(target.utf8) == true
    }
  }

  nonisolated static func normalizeTreePath(_ raw: String) -> String {
    let trimmed = raw.trimmingTrailingSlashes
    return trimmed.isEmpty ? "/" : trimmed
  }

  // Session-local navigation. Commit the cursor only after a successful listing.
  private(set) var locations: [String] = []
  private(set) var locationIndex = -1
  private var failedLocationIndex: Int?
  var canGoBack: Bool { locationIndex > 0 }
  var canGoForward: Bool { locationIndex + 1 < locations.count }

  func moveInHistory(by offset: Int) {
    let index = locationIndex + offset
    guard !isLoading, locations.indices.contains(index) else { return }
    browse(locations[index], selecting: nil, historyIndex: index)
  }

  func retryBrowse() {
    browse(
      failedBrowsePath, selecting: selectedName, historyIndex: failedLocationIndex,
      keepListingOnError: channelIssue != nil)
  }

  // Prepare the sorted listing and folder index off MainActor before publishing
  // entries, so bookmark jumps and large directories render without a loading flash.
  nonisolated static func prepareBrowseResult(
    _ source: [RemoteFileEntry],
    replacing old: [RemoteFileEntry]?,
    sort: RemoteFileSortKey,
    ascending: Bool,
    filter: RemoteFileFilter,
    needsFolders: Bool
  ) async -> (changed: Bool, ready: PreparedListing?, folders: [String]?) {
    if let old, PreparedListing.unchanged(old, source) {
      let folders = needsFolders ? await folderNames(source) : nil
      return (false, nil, folders)
    }
    let next = ListingRequest(
      revision: UUID(), sort: sort, ascending: ascending, filter: filter)
    let prepared = PreparedListing(source, request: next, previous: nil)
    let folders: [String]
    if sort == .name && ascending {
      var names: [String] = []
      for entry in prepared.sorted {
        guard entry.kind == .directory else { break }
        names.append(entry.name)
      }
      folders = names
    } else {
      folders = await folderNames(source)
    }
    return (true, prepared, folders)
  }

  func browse(_ requestedPath: String? = nil, selecting name: String? = nil) {
    browse(requestedPath, selecting: name, historyIndex: nil)
  }

  private func browse(
    _ requestedPath: String?, selecting name: String?, historyIndex: Int?,
    keepListingOnError: Bool = false
  ) {
    guard isConnected else { return }
    if let requestedPath, path?.utf8.elementsEqual(requestedPath.utf8) != true {
      locationRevision += 1
    } else if !keepListingOnError, let name,
      entries.contains(where: { $0.name.utf8.elementsEqual(name.utf8) })
    {
      selectedName = name
    }
    cancelUploadRefresh()
    pendingRefresh.removeAll()
    generation += 1
    let revision = generation
    cancelTreeLoads()
    let restored = requestedPath == nil && path == nil ? initialAssetPath : nil
    initialAssetPath = nil
    let destination = requestedPath ?? path ?? restored ?? "."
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
    browsing = Task { [weak self] in
      guard let self else { return }
      do {
        var client: RemoteFiles
        if let existing = browser {
          client = existing
        } else {
          let began = ContinuousClock.now
          if allowsBackgroundFirstListing, let connection {
            client = try await connection.openAssetBrowser(operation: operation)
          } else {
            client = try await openFiles(operation: operation)
          }
          guard revision == generation, !Task.isCancelled else {
            client.close()
            return
          }
          if firstOpenMilliseconds == nil { firstOpenMilliseconds = Self.elapsed(began) }
          browser = client
          openedBrowser = true
          channelIssue = nil
        }
        let start = ContinuousClock.now
        let directory: RemoteDirectoryListing
        var recoveredChannel = false
        do {
          do { directory = try await client.listDirectory(path: destination) } catch {
            // Only replay an interrupted directory read. Writes and transfers
            // retain their explicit retry and confirmation rules.
            guard allowsBackgroundFirstListing, revision == generation, !Task.isCancelled,
              isConnected,
              remoteCode(error) == .connectionLost || remoteCode(error) == .notConnected
                || remoteCode(error) == .timeout
            else { throw error }
            client.close()
            browser = nil
            client = try await openFiles(operation: operation)
            guard revision == generation, !Task.isCancelled, isConnected else {
              client.close()
              return
            }
            browser = client
            recoveredChannel = true
            directory = try await client.listDirectory(path: destination)
          }
        } catch {
          guard restored != nil, revision == generation, !Task.isCancelled,
            remoteCode(error) == .notFound || remoteCode(error) == .permissionDenied
          else { throw error }
          directory = try await client.listDirectory(path: ".")
        }
        try Task.checkCancellation()
        guard revision == generation else { return }
        if firstListMilliseconds == nil { firstListMilliseconds = Self.elapsed(start) }
        let samePath = path?.utf8.elementsEqual(directory.path.utf8) == true
        let activeFilter = RemoteFileFilter(
          query: samePath ? fileFilter : "",
          hideDotFiles: listingHideDotFiles)
        let needsFolders = !loadedTreePaths.contains(RemoteNameID(directory.path))
        let prepared = await Self.prepareBrowseResult(
          directory.entries, replacing: samePath && !entries.isEmpty ? entries : nil,
          sort: listingSort, ascending: listingAscending, filter: activeFilter,
          needsFolders: needsFolders)
        guard revision == generation, !Task.isCancelled else { return }
        if let folders = prepared.folders {
          recordDirectoryListing(path: directory.path, folders: folders)
        }
        if prepared.changed {
          entries = directory.entries
          if let ready = prepared.ready {
            listingRevision = ready.request.revision
            if directory.entries.count >= Self.largeDirectoryThreshold {
              largeListing = ready
            } else {
              smallListing = ready
            }
          }
        }
        if let historyIndex {
          locationIndex = historyIndex
          locations[historyIndex] = directory.path
        } else if path?.utf8.elementsEqual(directory.path.utf8) != true {
          locations.removeSubrange((locationIndex + 1)...)
          locations.append(directory.path)
          if locations.count > 50 { locations.removeFirst() }
          locationIndex = locations.count - 1
        }
        channelIssue = nil
        lastListingTime = .now
        onAssetDirectory?(directory.path)
        if !samePath {
          topVisibleEntry = nil
          fileFilter = ""
          path = directory.path
        }
        if samePath && (keepListingOnError || (recoveredChannel && name == nil)) {
          // Returning to a session or recovering its channel keeps surviving selections.
          if prepared.changed {
            let surviving = Set(directory.entries.lazy.map(\.remoteNameID))
            retainSelection { surviving.contains(RemoteNameID($0)) }
            if let topVisibleEntry, !surviving.contains(topVisibleEntry) {
              self.topVisibleEntry = nil
            }
          }
        } else {
          selectedName = name.flatMap { candidate in
            directory.entries.contains { $0.name.utf8.elementsEqual(candidate.utf8) }
              ? candidate : nil
          }
        }
      } catch {
        guard revision == generation, !Task.isCancelled else { return }
        let code = remoteCode(error)
        let channelFailed =
          browser == nil || code == .connectionLost || code == .timeout || code == .notConnected
        if channelFailed { channelIssue = remoteErrorKey(error) }
        if !keepListingOnError, !channelFailed,
          path == nil || path?.utf8.elementsEqual(destination.utf8) == true
        {
          entries = []
          selectedName = nil
        }
        errorKey = remoteErrorKey(error)
        failedBrowsePath = destination
        failedLocationIndex = historyIndex
        if code != .notFound && code != .permissionDenied && code != .invalidPath {
          browser?.close()
          browser = nil
        }
      }
      if revision == generation {
        isLoading = false
        browsing = nil
        let refreshCurrent = path.map { pendingRefresh.contains(RemoteNameID($0)) } ?? false
        pendingRefresh.removeAll()
        if refreshCurrent, errorKey == nil, !browserSuspended {
          browse(selecting: selectedName)
        }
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
      let source = try RemotePaths.child(parent, name: entry.name)
      try await client.rename(source: source, destination: RemotePaths.child(parent, name: name))
      if entry.kind == .directory { invalidateTree(at: source) }
    }
  }

  #if os(macOS)
    struct Batch: Identifiable {
      let id = UUID()
      let directory: String
      let entries: [RemoteFileEntry]
      fileprivate let revision: Int
    }

    func makeBatch(_ selection: [RemoteFileEntry]) -> Batch? {
      guard isConnected, !isLoading, let path, !selection.isEmpty else { return nil }
      let names = Set(selection.map(\.remoteNameID))
      let current = entries.filter { names.contains($0.remoteNameID) }
      guard names.count == selection.count, current.count == names.count,
        Dictionary(current.map { ($0.remoteNameID, $0) }, uniquingKeysWith: { first, _ in first })
          == Dictionary(uniqueKeysWithValues: selection.map { ($0.remoteNameID, $0) }),
        selection.allSatisfy({ (try? RemotePaths.child(path, name: $0.name)) != nil })
      else {
        errorKey = "sftp.error.staleSelection"
        return nil
      }
      return Batch(directory: path, entries: selection, revision: generation)
    }

    func isCurrent(_ batch: Batch) -> Bool {
      isConnected && generation == batch.revision
        && path?.utf8.elementsEqual(batch.directory.utf8) == true
    }

    func downloadBatch(_ batch: Batch, to lease: DownloadDirectoryLease) {
      guard isCurrent(batch), !isLoading else {
        errorKey = "sftp.error.staleSelection"
        return
      }
      guard batch.entries.allSatisfy({ $0.kind == .regular || $0.kind == .symlink }) else {
        errorKey = "sftp.batch.filesOnly"
        return
      }
      guard transfers.count + batch.entries.count <= Self.transferLimit else {
        errorKey = "sftp.error.queueFull"
        return
      }
      do {
        let queued = try batch.entries.map { entry in
          let path = try RemotePaths.child(batch.directory, name: entry.name)
          return FileTransfer(
            direction: .download, name: entry.name, remotePath: path,
            source: nil, overwrite: false, downloadDirectoryLease: lease)
        }
        transfers.append(contentsOf: queued)
        startQueuedTransfers()
      } catch { errorKey = remoteErrorKey(error) }
    }

    func removeBatch(_ batch: Batch, stillSelected: () -> Bool, progress: (Int) -> Void) async
      -> String?
    {
      guard isCurrent(batch), !isLoading, stillSelected() else {
        return "sftp.error.staleSelection"
      }
      var failure: String? = "sftp.batch.interrupted"
      await mutate(in: batch.directory) { client, parent in
        failure = nil
        for (index, entry) in batch.entries.enumerated() {
          guard isCurrent(batch), stillSelected(), !Task.isCancelled else {
            failure = "sftp.batch.interrupted"
            break
          }
          do {
            try await removeEntry(entry, in: parent, using: client)
            progress(index + 1)
          } catch {
            failure = remoteErrorKey(error)
            break
          }
        }
      }
      return errorKey ?? failure
    }
  #endif

  private func removeEntry(_ entry: RemoteFileEntry, in parent: String, using client: RemoteFiles)
    async throws
  {
    let target = try RemotePaths.child(parent, name: entry.name)
    try await client.remove(path: target)
    if entry.kind == .directory { invalidateTree(at: target) }
  }

  func remove(_ entry: RemoteFileEntry, in directory: String? = nil) async {
    await mutate(in: directory) { client, parent in
      try await removeEntry(entry, in: parent, using: client)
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
    if let directory, path?.utf8.elementsEqual(directory.utf8) != true || isLoading {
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
        opening = openOp
        defer { if opening === openOp { opening = nil } }
        let opened = try await openFiles(operation: openOp)
        guard revision == generation, isConnected else {
          opened.close()
          return
        }
        browser = opened
        client = opened
      }
      try Task.checkCancellation()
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

  private func openEditorFile(at path: String, writeSize: UInt64? = nil) async throws -> RemoteFile
  {
    _ = await TransferCache.startup.result
    guard isConnected else { throw RemoteFailure.Failure(code: .notConnected) }
    let operation = RemoteOperation()
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let client: RemoteFiles
      let owned = browser == nil
      if let browser {
        client = browser
      } else {
        client = try await openFiles(operation: operation)
      }
      // The returned file owns its own channel, independent of the directory client.
      defer { if owned { client.close() } }
      try Task.checkCancellation()
      if let writeSize {
        return try await client.openWriterCancellable(
          path: path, size: writeSize, overwrite: true, operation: operation)
      }
      return try await client.openReaderCancellable(path: path, operation: operation)
    } onCancel: {
      operation.cancel()
    }
  }

  func readTextFile(at remotePath: String) async throws -> String {
    let reader = try await openEditorFile(at: remotePath)
    return try await withTaskCancellationHandler {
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
    } onCancel: {
      reader.cancel()
    }
  }

  private func cancelUploadRefresh() {
    uploadRefresh?.cancel()
    uploadRefresh = nil
  }

  // One timer per visible directory. A failed or cancelled last upload also flushes
  // any earlier successes. Manual navigation supersedes the timer.
  private func uploadEnded(_ transfer: FileTransfer) {
    guard transfer.direction == .upload, isConnected else { return }
    if browserSuspended {
      if transfer.status == .completed {
        pendingRefresh.insert(RemoteNameID(RemotePaths.parent(transfer.remotePath)))
      }
      return
    }
    if isLoading {
      if transfer.status == .completed { refreshAfterWrite(to: transfer.remotePath) }
      return
    }
    guard let path, RemotePaths.parent(transfer.remotePath).utf8.elementsEqual(path.utf8),
      transfer.status == .completed || uploadRefresh != nil
    else { return }
    let more = transfers.contains {
      $0.direction == .upload && $0.inProgress
        && RemotePaths.parent($0.remotePath).utf8.elementsEqual(path.utf8)
    }
    let remotePath = transfer.remotePath
    if !more {
      cancelUploadRefresh()
      refreshAfterWrite(to: remotePath)
    } else if uploadRefresh == nil {
      uploadRefresh = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        guard let self, !Task.isCancelled else { return }
        uploadRefresh = nil
        refreshAfterWrite(to: remotePath)
      }
    }
  }

  private func refreshAfterWrite(to remotePath: String) {
    guard isConnected else { return }
    if browserSuspended || isLoading {
      // A hidden browser or concurrent listing may already have taken its snapshot.
      pendingRefresh.insert(RemoteNameID(RemotePaths.parent(remotePath)))
      return
    }
    guard let path, RemotePaths.parent(remotePath).utf8.elementsEqual(path.utf8) else { return }
    browse(selecting: selectedEntry?.name)
  }

  func writeTextFile(_ content: String, to remotePath: String) async throws {
    guard isConnected else { throw RemoteFailure.Failure(code: .notConnected) }
    let bytes = Data(content.utf8)
    guard bytes.count <= Self.maxEditableFileBytes else { throw RemoteFileEditError.tooLarge }
    let key = RemoteWriteQueue.Key(server: server, path: RemoteNameID(remotePath))
    try await RemoteWriteQueue.shared.acquire(key)
    defer { RemoteWriteQueue.shared.release(key) }
    try Task.checkCancellation()
    let writer = try await openEditorFile(at: remotePath, writeSize: UInt64(bytes.count))
    try await withTaskCancellationHandler {
      var offset = 0
      while offset < bytes.count {
        try Task.checkCancellation()
        let end = min(bytes.count, offset + TransferDiskFile.chunkBytes)
        try await writer.writeChunk(bytes: Data(bytes[offset..<end]))
        offset = end
      }
      try Task.checkCancellation()
      try await writer.finish()
    } onCancel: {
      writer.cancel()
    }
    if !Task.isCancelled { refreshAfterWrite(to: remotePath) }
  }

  #if os(macOS)
    func download(
      _ entry: RemoteFileEntry? = nil, from directory: String? = nil,
      to localDestination: URL? = nil, toDirectory lease: DownloadDirectoryLease? = nil
    ) {
      if let directory, path?.utf8.elementsEqual(directory.utf8) != true || isLoading {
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
      guard transfers.count < Self.transferLimit else {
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
      if let directory, path?.utf8.elementsEqual(directory.utf8) != true || isLoading {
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
      guard transfers.count < Self.transferLimit else {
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
      transfer.overwrite = false
      if transfer.direction == .download { transfer.releaseAccess() }
      uploadEnded(transfer)
      return
    }
    guard transfer.status == .running || transfer.status == .cancelling else { return }
    transfer.status = .cancelling
    transfer.remoteFile?.cancel()
    transfer.opening?.cancel()
    transfer.task?.cancel()
  }

  func retry(
    _ transfer: FileTransfer, overwrite: Bool = false, preferences: AppPreferences? = nil
  ) {
    guard isConnected, transfer.canRetry, transfers.contains(where: { $0 === transfer }) else {
      return
    }
    // Overwrite approval applies to one attempt only, especially after CommitUnknown.
    transfer.overwrite = overwrite && transfer.canOverwrite
    #if os(macOS)
      transfer.renewDownloadDirectory(using: preferences)
    #endif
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

  #if os(macOS)
    func queuePosition(_ transfer: FileTransfer) -> Int? {
      guard transfer.status == .queued else { return nil }
      var position = 0
      for item in transfers where item.status == .queued {
        position += 1
        if item === transfer { return position }
      }
      return nil
    }

    func moveToFront(_ transfer: FileTransfer) {
      guard isConnected, transfer.status == .queued,
        let first = transfers.firstIndex(where: { $0.status == .queued }),
        let index = transfers.firstIndex(where: { $0 === transfer }), index > first
      else { return }
      transfers.remove(at: index)
      transfers.insert(transfer, at: first)
    }
  #endif

  func clearFinishedTransfers() {
    transfers.removeAll { $0.canClear && $0.status == .completed }
  }

  func dismissTransfer(_ transfer: FileTransfer) {
    guard transfer.canClear else { return }
    transfers.removeAll { $0.id == transfer.id }
  }

  private func startQueuedTransfers() {
    guard isConnected else { return }
    var available = 2 - transfers.filter { $0.task != nil }.count
    for transfer in transfers where transfer.status == .queued && available > 0 {
      if transfer.direction == .upload,
        transfers.contains(where: {
          $0.task != nil && $0.direction == .upload
            && RemoteNameID($0.remotePath) == RemoteNameID(transfer.remotePath)
        })
      {
        continue
      }
      available -= 1
      transfer.status = .running
      transfer.task = Task { [weak self, weak transfer] in
        guard let self, let transfer else { return }
        await run(transfer)
        uploadEnded(transfer)
        transfer.remoteFile = nil
        transfer.opening = nil
        if !transfer.needsExport { transfer.diskFile = nil }
        if transfer.direction == .download || transfer.status == .completed || connection == nil {
          transfer.releaseAccess()
        }
        transfer.task = nil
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
      _ = await TransferCache.startup.result
      let key = RemoteWriteQueue.Key(server: server, path: RemoteNameID(transfer.remotePath))
      if transfer.direction == .upload { try await RemoteWriteQueue.shared.acquire(key) }
      defer { if transfer.direction == .upload { RemoteWriteQueue.shared.release(key) } }
      try Task.checkCancellation()
      let ownedClient: RemoteFiles?
      let client: RemoteFiles
      if let existing = browser {
        ownedClient = nil
        client = existing
      } else {
        let opened = try await openFiles(operation: operation)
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
        transfer.downloadedURL = tempURL
        #if os(macOS)
          let saved: URL?
          if let destination = transfer.localDestination {
            try await FileExportIO.copy(
              source: tempURL, destination: destination, consumeTemporary: true)
            saved = destination
          } else if let lease = transfer.downloadDirectoryLease {
            saved = try await FileExportIO.copyIntoDirectory(
              source: tempURL, directory: lease.url, fileName: transfer.name)
          } else {
            saved = nil
          }
          if let saved {
            transfer.savedLocalURL = saved
            transfer.downloadedURL = nil
            await disk.close(removeDownload: true)
          }
        #endif
      } else {
        await disk.close(removeDownload: false)
      }
      // A committed local export stays available even if SSH ended during the final move.
      guard
        transfer.status == .finishing || transfer.savedLocalURL != nil
          || transfer.downloadedURL != nil
      else { return }
      transfer.errorKey = nil
      transfer.status = .completed
    } catch {
      transfer.remoteFile?.cancel()
      transfer.bytesPerSecond = nil
      transfer.estimatedRemainingSeconds = nil
      if transfer.downloadedURL != nil {
        transfer.errorKey = "sftp.error.export"
        transfer.status = .completed
        return
      }
      transfer.overwrite = false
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
