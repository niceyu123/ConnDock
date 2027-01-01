import Foundation
import Observation
import SSHCoreBridge
import SwiftTerm

struct ConnectionTarget: Equatable, Sendable {
  var displayName: String
  var host: String
  var port: UInt16
  var username: String
  var usesPrivateKey: Bool
  var authenticationMethod: HostAuthMethod? = nil
  var resolvedAuthenticationMethod: HostAuthMethod {
    authenticationMethod ?? (usesPrivateKey ? .ed25519 : .password)
  }

  var title: String {
    displayName.isEmpty ? (QuickConnectSpec.assetParts(username)?.address ?? host) : displayName
  }
  var compactEndpoint: String {
    let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    return "\(username)@\(address)" + (port == 22 ? "" : ":\(port)")
  }

  func hasSameIdentity(as other: Self) -> Bool {
    host.lowercased() == other.host.lowercased() && port == other.port
      && username == other.username
      && resolvedAuthenticationMethod == other.resolvedAuthenticationMethod
  }
}

struct HostKeyChallenge: Identifiable {
  let id: UUID
  let target: ConnectionTarget
  let algorithm: String
  let fingerprint: String
}

@MainActor @Observable
final class TerminalSession {
  let id: UUID
  let target: ConnectionTarget
  let sourceHostID: UUID?
  let isConnectionTest: Bool
  let connectionOptions: HostConnectionOptions
  private(set) var jumpSession: TerminalSession?
  var jumpAsset: JumpAsset?
  var openFilesOnConnect = false
  var preloadFiles = false
  var initialAssetPath: String?
  var onAssetDirectory: ((String) -> Void)?
  enum AssetStage { case waiting, unconfirmed, ready, rejected }
  private(set) var assetStage: AssetStage?
  var terminalReady: Bool { isConnected && (assetStage == nil || assetStage == .ready) }
  @ObservationIgnored private(set) var lastTerminalOutputAt: Date?
  private(set) var endedAt: Date?
  private(set) var assetReadyMilliseconds: Int?
  nonisolated static func looksLikePrompt(_ greeting: String) -> Bool {
    let normalized = greeting.replacingOccurrences(
      of: #"\x1B\][^\x07\r\n]*(?:\x07|\x1B\\)|\x1B\[[0-?]*[ -/]*[@-~]"#, with: "",
      options: .regularExpression)
    let line =
      normalized.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces) ?? ""
    guard let last = line.last, ["$", "#", "%", "❯", "➜"].contains(last) else { return false }
    guard line.count <= 512, !line.localizedCaseInsensitiveContains("jumpserver") else {
      return false
    }
    if last == "%", line.dropLast().last?.isNumber == true { return false }
    if last == "#", line.count > 1, line.allSatisfy({ $0 == "#" }) { return false }
    return true
  }
  var assetLogin: String? {
    jumpAsset?.account
      ?? (connectionOptions.bastionMode
        ? QuickConnectSpec.assetParts(target.username)?.account : nil)
  }
  var displayEndpoint: String {
    guard let address = assetAddress, let login = assetLogin else { return target.compactEndpoint }
    return "\(login)@\(address)"
  }
  @ObservationIgnored private var assetReadyTask: Task<Void, Never>?
  @ObservationIgnored private var earlyMessage = Data()
  @ObservationIgnored private var assetIssue: String?
  private func inspectAssetGreeting(_ bytes: Data) {
    guard connectedAt != nil, assetStage == .waiting || assetStage == .unconfirmed else { return }
    let limit = 4096
    if bytes.count >= limit {
      earlyMessage = Data(bytes.suffix(limit))
    } else {
      if earlyMessage.count + bytes.count > limit {
        earlyMessage.removeFirst(earlyMessage.count + bytes.count - limit)
      }
      earlyMessage.append(bytes)
    }
    let raw = String(decoding: earlyMessage, as: UTF8.self)
    let greeting = raw.lowercased()
    if [
      "account not found", "no matching account", "invalid account", "账号不存在", "未找到账号", "账号不唯一",
      "没有匹配的账号", "no matched account", "no account found", "no available account", "无法找到账号",
      "账号未找到", "没有可用的账号",
    ].contains(where: greeting.contains) {
      assetIssue = "jms.wrongAccount"
    } else if [
      "asset not found", "no matching asset", "no matched asset", "no asset found",
      "no available asset", "资产未找到", "资产不存在", "未找到资产", "资产不唯一", "没有匹配的资产",
    ]
    .contains(where: greeting.contains) {
      assetIssue = "jms.missingAsset"
    } else if ["authentication failed", "unable to authenticate", "认证失败", "验证失败"].contains(
      where: greeting.contains)
    {
      assetIssue = "jms.authentication"
    } else if [
      "permission denied", "no permission", "not authorized", "无权访问", "没有权限", "无权限", "未授权",
    ].contains(where: greeting.contains) {
      assetIssue = "jms.accessDenied"
    }
    if let assetIssue {
      assetStage = .rejected
      earlyMessage.removeAll()
      localErrorKey = assetIssue
      failureStage = "jms.assetLogin"
      if isConnectionTest { disconnect() }
    } else if Self.looksLikePrompt(raw) {
      assetStage = .ready
      assetReadyTask?.cancel()
      assetReadyTask = nil
      earlyMessage.removeAll()
      if let startedAt { assetReadyMilliseconds = Self.elapsedMilliseconds(from: startedAt) }
      if preloadFiles, !isConnectionTest, canSendInput, let files, !files.isLoading,
        files.path == nil, files.errorKey == nil
      {
        files.browse()
      }
      publishConnection()
    } else if assetStage == .unconfirmed || sentBytes > 0 {
      earlyMessage.removeAll()
    }
  }
  private func publishConnection() {
    onConnected?()
    onConnected = nil
    testSucceeded = isConnectionTest
    if isConnectionTest { disconnect() }
  }
  private func transportReady() {
    guard assetAddress != nil, !connectionOptions.filesOnly else {
      publishConnection()
      return
    }
    guard assetStage == nil else { return }
    assetStage = .waiting
    assetReadyTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(10)) } catch { return }
      guard let self, self.isConnected, self.assetStage == .waiting else { return }
      self.assetStage = .unconfirmed
      self.earlyMessage.removeAll()
      self.assetReadyTask = nil
      if self.isConnectionTest {
        self.localErrorKey = "jms.unconfirmed"
        self.failureStage = "jms.assetLogin"
        self.disconnect()
      }
    }
  }
  private(set) var failedHop: ConnectionTarget?
  private(set) var failureStage: String?
  var routeTargets: [ConnectionTarget] = []
  func matchesSource(_ source: ConnectionTarget) -> Bool {
    guard let jumpAsset else { return target.hasSameIdentity(as: source) }
    return jumpAsset.target(via: source)?.hasSameIdentity(as: target) == true
  }
  var assetAddress: String? {
    jumpAsset?.address
      ?? (connectionOptions.bastionMode
        ? QuickConnectSpec.assetParts(target.username)?.address : nil)
  }
  var endpointDescription: String {
    let current = activeStage
    return current === self ? target.compactEndpoint : current.target.compactEndpoint
  }
  var chain: [TerminalSession] {
    var result = [self]
    while let parent = result.last?.jumpSession { result.append(parent) }
    return result
  }
  var activeStage: TerminalSession {
    chain.reversed().first { !$0.isConnected } ?? self
  }
  private func recordJumpError(_ jump: TerminalSession) {
    failedHop = jump.failedHop ?? jump.target
    failureStage = jump.failureStage ?? jump.statusKey
    localErrorKey = jump.localErrorKey ?? jump.failure?.localizationKey ?? "ssh.error.jumpFailed"
  }
  private(set) var authenticationChallenge: InteractiveChallenge?
  var agentAccess: AgentSocketAccess?
  var authenticatedConnection: SshConnection? { isConnected ? connection : nil }
  @ObservationIgnored private var startup: Task<Void, Never>?
  private(set) var state: SessionState = .connecting {
    didSet {
      #if os(macOS)
        if state != .connected {
          clearCommandHistory()
          cancelProbe()
          pasteReview = nil
          stagedPaste = nil
        }
      #endif
    }
  }
  private(set) var failure: FailureCode?
  private(set) var endReason: DisconnectReason?
  private(set) var exitStatus: UInt32?
  private(set) var isSuspended = false
  private(set) var isCheckingConnection = false
  @ObservationIgnored private var startedAt: ContinuousClock.Instant?
  private(set) var connectMilliseconds: Int?
  private(set) var connectedAt: Date?
  #if os(macOS)
    enum Health: Equatable {
      case idle, checking
      case verified(Int)
      case uncertain
    }
    private(set) var health: Health = .idle
    private(set) var checkedAt: Date?
    private(set) var needsManualCheck = false
    private var networkInputPaused = false
    func noteNetworkChange(available: Bool) {
      cancelProbe()
      needsManualCheck =
        isConnected && (connectionOptions.bastionMode || connectionOptions.filesOnly)
      let shouldPause = !available && connectionOptions.bastionMode
      guard networkInputPaused != shouldPause else { return }
      networkInputPaused = shouldPause
      updateInputAvailability()
    }

    private func updateInputAvailability() {
      guard state == .connected else { return }
      let paused = sleeping || networkInputPaused || isSuspended
      connection?.setInputSuspended(suspended: paused)
      if paused {
        pendingInput.removeAll(keepingCapacity: false)
        pasteReview = nil
        inputRetry?.cancel()
        inputRetry = nil
      }
    }
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var probeOperation: RemoteOperation?
    var autoReconnect = false
    var waitingToReconnect = false
    var reconnectCountdown: Int?
    private var sleeping = false
    var reconnectIssue: String?
    @ObservationIgnored var reconnectTask: Task<Void, Never>?
  #endif
  @ObservationIgnored private var recovery: Task<Void, Never>?
  @ObservationIgnored private var recoveryOperation: RemoteOperation?
  @ObservationIgnored private var lifecycleRevision = 0
  var showsScrollToBottom = false
  var hasUnreadOutput = false
  @ObservationIgnored var onOutput: (() -> Void)?
  #if os(macOS)
    var pasteReview: TerminalPasteReview?
    var commandBarOverride: Bool?
    func showsCommandBar(pinned: Bool) -> Bool { commandBarOverride ?? pinned }
    var stagedPaste: String? {
      didSet {
        if stagedPaste != nil { commandBarOverride = true }
      }
    }
    @ObservationIgnored var onPasteLimit: (() -> Void)?
  #endif
  @ObservationIgnored private var feedBuffer: [UInt8] = []
  @ObservationIgnored private(set) var receivedBytes = 0
  @ObservationIgnored private(set) var sentBytes = 0
  private(set) var hasOutput = false
  private(set) var columns: UInt32 = 80
  private(set) var rows: UInt32 = 24
  @ObservationIgnored private var resizePending = false
  private(set) var remoteTitle: String?
  private(set) var remoteDirectory: String?
  var selectedTool = "files"
  var commandDraft = "" {
    didSet {
      #if os(macOS)
        historyCursor = nil
      #endif
    }
  }

  #if os(macOS)
    private(set) var commandHistory: [String] = []
    @ObservationIgnored private var historyCursor: (index: Int, draft: String)?

    func recordSubmittedCommand(_ text: String) {
      guard canSendInput, TerminalInput.command(text) != nil else { return }
      historyCursor = nil
      // Preserve whitespace and distinct byte spellings of remote paths.
      commandHistory.removeAll { $0.utf8.elementsEqual(text.utf8) }
      commandHistory.insert(text, at: 0)
      if commandHistory.count > 100 { commandHistory.removeLast() }
    }

    func clearCommandHistory() {
      historyCursor = nil
      commandHistory.removeAll()
    }

    func stepCommandHistory(older: Bool) -> Bool {
      guard canSendInput, !commandHistory.isEmpty else { return false }
      guard older || historyCursor != nil else { return false }
      let draft = historyCursor?.draft ?? commandDraft
      let index = (historyCursor?.index ?? -1) + (older ? 1 : -1)
      if index < 0 {
        commandDraft = draft
      } else if index < commandHistory.count {
        commandDraft = commandHistory[index]
        historyCursor = (index, draft)
      }
      return true
    }
  #endif
  var localErrorKey: String?
  var onHostKey: ((HostKeyChallenge) -> Void)?
  var onEnded: ((UUID) -> Void)?
  var onConnected: (() -> Void)?
  var onFocus: (() -> Void)?
  var onAuthentication: ((UUID) -> Void)?
  @ObservationIgnored private var jumpStateWatchers: [UUID: () -> Void] = [:]
  private(set) var testSucceeded = false
  private(set) var files: RemoteFilesModel?
  private(set) var monitor: ServerMonitorModel?
  private(set) var tunnels: TunnelSessionModel?
  @ObservationIgnored private var connection: SshConnection?
  @ObservationIgnored private var polling: Task<Void, Never>?
  @ObservationIgnored private var inputRetry: Task<Void, Never>?
  @ObservationIgnored private var pendingInput = Data()
  @ObservationIgnored private var terminalSurface: TerminalSurface?
  @ObservationIgnored private var receivedEnd = false

  init(
    id: UUID, target: ConnectionTarget, sourceHostID: UUID? = nil, isConnectionTest: Bool = false,
    connectionOptions: HostConnectionOptions = HostConnectionOptions()
  ) {
    self.id = id
    self.target = target
    self.sourceHostID = sourceHostID
    self.isConnectionTest = isConnectionTest
    self.connectionOptions = connectionOptions
  }

  deinit {
    connection?.disconnect()
    polling?.cancel()
    inputRetry?.cancel()
    recovery?.cancel()
    recoveryOperation?.cancel()
    startup?.cancel()
    #if os(macOS)
      probeTask?.cancel()
      probeOperation?.cancel()
      reconnectTask?.cancel()
    #endif
  }

  // Focus changes must not allocate a terminal for a transport-only or empty ended tab.
  var focusSurface: TerminalSurface? {
    guard !connectionOptions.filesOnly else { return nil }
    return isActive || hasOutput ? surface : terminalSurface
  }

  var surface: TerminalSurface {
    if let terminalSurface { return terminalSurface }
    let created = TerminalSurface(session: self)
    terminalSurface = created
    return created
  }

  var isConnected: Bool { state == .connected && !isSuspended && !isCheckingConnection }
  var shouldDeferInitialSFTP: Bool {
    guard !connectionOptions.filesOnly, !hasOutput, let connectedAt else { return false }
    return Date().timeIntervalSince(connectedAt) < 0.08
  }
  var canSendInput: Bool {
    #if os(macOS)
      if sleeping || networkInputPaused { return false }
    #endif
    return isConnected && !connectionOptions.filesOnly
  }
  var isActive: Bool {
    return switch state {
    case .connecting, .verifyingHostKey, .authenticating, .connected, .disconnecting: true
    case .disconnected, .failed: false
    }
  }
  var statusKey: String {
    if state == .connecting, let jumpSession, !jumpSession.isConnected {
      return "ssh.jump.connecting"
    }
    if isCheckingConnection { return "ssh.state.checkingConnection" }
    if isSuspended { return "ssh.state.background" }
    if state == .connected, let assetStage {
      switch assetStage {
      case .waiting: return "jms.waitingShell"
      case .ready: return "jms.shellReady"
      case .unconfirmed: return "jms.quiet"
      case .rejected: return "jms.rejected"
      }
    }
    if isConnectionTest && testSucceeded && state == .disconnected { return "hosts.testSucceeded" }
    return switch state {
    case .connecting: "ssh.state.connecting"
    case .verifyingHostKey: "ssh.state.verifying"
    case .authenticating: "ssh.state.authenticating"
    case .connected: "ssh.state.connected"
    case .disconnecting: "ssh.state.disconnecting"
    case .disconnected: endReason == .remote ? "ssh.state.remoteClosed" : "ssh.state.disconnected"
    case .failed: "ssh.state.failed"
    }
  }

  private var canAwaitTransport: Bool {
    state == .connecting || state == .verifyingHostKey || state == .authenticating
  }

  private func notifyJumpStateWatchers() {
    let watchers = Array(jumpStateWatchers.values)
    jumpStateWatchers.removeAll()
    for notify in watchers { notify() }
  }

  func connect(
    authentication: AuthenticationRequest, trustedFingerprint: String?, jump: TerminalSession? = nil
  ) {
    startedAt = .now
    jumpSession = jump
    routeTargets = (jump?.routeTargets ?? []) + (jump.map { [$0.target] } ?? [])
    if let jump {
      if let transport = jump.authenticatedConnection {
        startConnection(
          authentication: authentication, trustedFingerprint: trustedFingerprint, jump: transport)
        return
      }
      guard jump.canAwaitTransport else {
        recordJumpError(jump)
        close()
        return
      }
      let waiterID = UUID()
      let (signal, continuation) = AsyncStream<Void>.makeStream()
      jump.jumpStateWatchers[waiterID] = { continuation.finish() }
      startup = Task { [weak self, weak jump] in
        defer {
          jump?.jumpStateWatchers.removeValue(forKey: waiterID)
          self?.startup = nil
        }
        // next() also completes on cancellation, even if the jump was deallocated.
        var iterator = signal.makeAsyncIterator()
        _ = await iterator.next()
        guard !Task.isCancelled, let self, !self.receivedEnd else { return }
        guard let transport = jump?.authenticatedConnection else {
          if let jump {
            self.recordJumpError(jump)
          } else {
            self.localErrorKey = "ssh.error.jumpFailed"
          }
          self.close()
          return
        }
        self.startConnection(
          authentication: authentication, trustedFingerprint: trustedFingerprint, jump: transport)
      }
    } else {
      startConnection(
        authentication: authentication, trustedFingerprint: trustedFingerprint, jump: nil)
    }
  }

  private func startConnection(
    authentication: AuthenticationRequest, trustedFingerprint: String?, jump: SshConnection?
  ) {
    do {
      let connection = try connectWithKeepalive(
        request: ConnectionRequest(
          host: target.host, port: target.port, username: target.username,
          trustedFingerprint: trustedFingerprint, columns: columns, rows: rows, timeoutSeconds: 20),
        authentication: authentication, transportOnly: connectionOptions.filesOnly,
        allowInteractive: connectionOptions.allowInteractive
          || target.resolvedAuthenticationMethod == .keyboardInteractive, jump: jump,
        keepaliveSeconds: UInt32(connectionOptions.keepaliveSeconds))
      self.connection = connection
      resizePending = false
      if !isConnectionTest {
        files = RemoteFilesModel(
          connection: connection, target: target, directAsset: assetAddress != nil)
        files?.initialAssetPath = initialAssetPath
        files?.onAssetDirectory = onAssetDirectory
        monitor = ServerMonitorModel(connection: connection)
        tunnels = TunnelSessionModel(connection: connection)
      }
      startPolling(connection)
    } catch {
      endReason = .failure
      finishSession(userInitiated: false)
      fail(error)
    }
  }

  private var canBatchSmallWrites: Bool {
    if hasUnreadOutput { return true }
    #if os(macOS)
      if let window = terminalSurface?.view.window {
        return !window.occlusionState.contains(.visible)
      }
    #endif
    return false
  }

  private func startPolling(_ connection: SshConnection) {
    guard polling == nil, !receivedEnd else { return }
    polling = Task { [weak self, connection] in
      while !Task.isCancelled {
        guard self != nil else {
          connection.disconnect()
          return
        }
        var events = await connection.waitEvents()
        guard !Task.isCancelled else { return }
        // The core may publish its final event between the empty read and the finished flag.
        if events.isEmpty && connection.isFinished() {
          events = connection.pollEvents()
          guard !events.isEmpty else { return }
        }
        self?.consume(events)
        self?.flushInput()
        if self?.receivedEnd == true { return }
        if events.isEmpty {
          do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        } else if events.count == 1, case .output(let bytes) = events[0],
          bytes.count < 8192, self?.canBatchSmallWrites == true
        {
          // Coalesce only hidden tabs or obscured windows. Drain full batches immediately.
          do { try await Task.sleep(for: .milliseconds(8)) } catch { return }
        } else if events.contains(where: {
          if case .output = $0 { return true }
          return false
        }) {
          await Task.yield()
        }
      }
    }
  }

  func updateRemoteTitle(_ raw: String) {
    let sanitized = raw.unicodeScalars.filter { $0.value >= 32 && !(127...159).contains($0.value) }
    let trimmed = String(String.UnicodeScalarView(sanitized)).trimmingCharacters(
      in: .whitespacesAndNewlines)
    let bounded = trimmed.count > 120 ? String(trimmed.prefix(120)) : trimmed
    let next = bounded.isEmpty ? nil : bounded
    if remoteTitle != next { remoteTitle = next }
  }

  func updateRemoteDirectory(_ raw: String?) {
    let resolved = Self.terminalDirectory(raw, host: target.host)
    if remoteDirectory.map({ RemoteNameID($0) }) != resolved.map({ RemoteNameID($0) }) {
      remoteDirectory = resolved
    }
  }

  static func terminalDirectory(_ raw: String?, host: String) -> String? {
    guard let raw, raw.utf8.count <= 16_384 else { return nil }
    let path: String
    if raw.hasPrefix("/") {
      path = raw
    } else {
      guard let url = URLComponents(string: raw), url.scheme?.lowercased() == "file",
        url.user == nil, url.password == nil, url.port == nil,
        url.query == nil, url.fragment == nil
      else { return nil }
      // OSC 7 may refer to a nested SSH session. Never follow another authority.
      if let authority = url.host, !authority.isEmpty {
        let expected = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        guard authority.caseInsensitiveCompare(expected) == .orderedSame else { return nil }
      }
      guard let decoded = url.percentEncodedPath.removingPercentEncoding else { return nil }
      path = decoded
    }
    guard path.hasPrefix("/"), path.utf8.count <= 4096,
      !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { return nil }
    return RemoteFilesModel.normalizeTreePath(path)
  }

  private static func elapsedMilliseconds(from start: ContinuousClock.Instant) -> Int {
    let duration = start.duration(to: ContinuousClock.now).components
    return max(1, Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000))
  }

  #if os(macOS)
    // A refused auxiliary channel can coexist with a healthy PTY.
    func checkTransport() {
      guard isConnected, !isConnectionTest, let connection, probeTask == nil else { return }
      let operation = RemoteOperation()
      probeOperation = operation
      needsManualCheck = false
      health = .checking
      probeTask = Task { [weak self] in
        let start = ContinuousClock.now
        let result: Health
        do {
          try await connection.checkConnection(operation: operation)
          result = .verified(Self.elapsedMilliseconds(from: start))
        } catch {
          result = .uncertain
        }
        guard let self, !Task.isCancelled, self.probeOperation === operation else { return }
        self.probeTask = nil
        self.probeOperation = nil
        guard self.isConnected else { return }
        self.checkedAt = Date()
        self.health = result
      }
    }

    func cancelProbe() {
      probeTask?.cancel()
      probeTask = nil
      probeOperation?.cancel()
      probeOperation = nil
      health = .idle
      checkedAt = nil
    }

    func prepareForSleep() {
      cancelProbe()
      guard isActive else { return }
      needsManualCheck =
        isConnected && (connectionOptions.bastionMode || connectionOptions.filesOnly)
      sleeping = true
      updateInputAvailability()
    }

    func resumeAfterSleep() {
      guard sleeping else { return }
      sleeping = false
      updateInputAvailability()
    }

    func cancelReconnect() {
      waitingToReconnect = false
      reconnectTask?.cancel()
      reconnectTask = nil
      reconnectCountdown = nil
      autoReconnect = false
    }
  #endif

  func enterBackground() {
    #if os(macOS)
      cancelProbe()
      cancelReconnect()
      pasteReview = nil
      stagedPaste = nil
    #endif
    guard isActive else { return }
    if state != .connected {
      close()
      localErrorKey = "ssh.error.backgroundCancelled"
      return
    }
    cancelRecovery()
    isSuspended = true
    connection?.setInputSuspended(suspended: true)
    pendingInput.removeAll(keepingCapacity: false)
    inputRetry?.cancel()
    inputRetry = nil
    polling?.cancel()
    polling = nil
    files?.setConnected(false, userInitiated: true)
    monitor?.setForeground(false)
    tunnels?.setConnected(false)
  }

  func restoreForeground() {
    guard isSuspended, !isCheckingConnection, !receivedEnd else { return }
    guard state == .connected, let connection else {
      recoveryFailed()
      return
    }
    startPolling(connection)
    isCheckingConnection = true
    let operation = RemoteOperation()
    recoveryOperation = operation
    let revision = lifecycleRevision
    recovery = Task { [weak self, connection] in
      do {
        try await connection.checkConnection(operation: operation)
        guard !Task.isCancelled, self?.lifecycleRevision == revision,
          self?.state == .connected, self?.receivedEnd == false
        else { return }
        connection.setInputSuspended(suspended: false)
        self?.isSuspended = false
        self?.isCheckingConnection = false
        self?.sendPendingResize()
        guard self?.state == .connected else { return }
        self?.recoveryOperation = nil
        self?.recovery = nil
        self?.files?.setConnected(true)
        self?.monitor?.setForeground(true)
        self?.tunnels?.setConnected(true)
      } catch {
        guard !Task.isCancelled, self?.lifecycleRevision == revision else { return }
        self?.recoveryFailed()
      }
    }
  }

  private func cancelRecovery() {
    lifecycleRevision += 1
    recoveryOperation?.cancel()
    recoveryOperation = nil
    recovery?.cancel()
    recovery = nil
    isCheckingConnection = false
  }

  private func recoveryFailed() {
    close()
    state = .failed
    failure = .connectionLost
    localErrorKey = "ssh.error.resumeFailed"
  }

  func consume(_ events: [SshEvent]) {
    for event in events {
      guard !receivedEnd else { return }
      switch event {
      case .authenticationChallenge(let requestID, let name, let instructions, let prompts):
        guard state == .connecting || state == .authenticating, !isSuspended else {
          connection?.disconnect()
          continue
        }
        authenticationChallenge = InteractiveChallenge(
          sessionID: id, requestID: requestID, target: target, name: name,
          instructions: instructions, prompts: prompts)
        onAuthentication?(id)
      case .stateChanged(let state):
        if self.state != .disconnecting && failure == nil { self.state = state }
        if state == .connected && self.state == .connected {
          #if os(macOS)
            if networkInputPaused || sleeping { updateInputAvailability() }
          #endif
          sendPendingResize()
          guard self.state == .connected else { continue }
          if connectedAt == nil { connectedAt = Date() }
          if let startedAt, connectMilliseconds == nil {
            connectMilliseconds = Self.elapsedMilliseconds(from: startedAt)
          }
          files?.setConnected(true)
          monitor?.setConnected(true)
          tunnels?.setConnected(true)
          if openFilesOnConnect && !isConnectionTest {
            openFilesOnConnect = false
            files?.browse()
          }
          notifyJumpStateWatchers()
          transportReady()
        }
      case .hostKey(let algorithm, let fingerprint):
        if state != .disconnecting {
          onHostKey?(
            HostKeyChallenge(id: id, target: target, algorithm: algorithm, fingerprint: fingerprint)
          )
        }
      case .output(let data):
        guard !data.isEmpty else { continue }
        #if os(macOS)
          if needsManualCheck && !networkInputPaused && !sleeping { needsManualCheck = false }
        #endif
        lastTerminalOutputAt = Date()
        receivedBytes += data.count
        if !hasOutput { hasOutput = true }
        if assetStage == .waiting || assetStage == .unconfirmed { inspectAssetGreeting(data) }
        if !hasUnreadOutput { onOutput?() }
        feedBuffer.append(contentsOf: data)
        surface.view.feed(byteArray: feedBuffer[...])
        feedBuffer.removeAll(keepingCapacity: true)
      case .ended(let reason, let error, let status):
        if assetAddress != nil, state != .disconnecting, localErrorKey == nil, reason != .user {
          if error == .authenticationFailed, connectedAt != nil {
            localErrorKey = "jms.authentication"
            failureStage = "jms.assetLogin"
          } else if assetStage != .ready, let connectedAt,
            Date().timeIntervalSince(connectedAt) < 10, sentBytes == 0,
            reason == .remote || (error != nil && assetIssue != nil)
          {
            localErrorKey = assetIssue ?? "jms.earlyClose"
            failureStage = "jms.assetLogin"
          }
        }
        if connectionOptions.bastionMode, error == .connectionLost, connectedAt != nil,
          localErrorKey == nil, reason != .user
        {
          localErrorKey = "jms.transportLost"
        }
        if error != nil || failure != nil {
          failureStage =
            failureStage ?? (state == .connected ? "route.transportInterrupted" : statusKey)
        }
        failure = error ?? failure
        endReason = failure == nil ? reason : .failure
        exitStatus = status
        state = failure == nil ? .disconnected : .failed
        finishSession(userInitiated: false)
      }
    }
  }

  func confirmHostKey(_ fingerprint: String, accept: Bool) {
    do { try connection?.confirmHostKey(fingerprint: fingerprint, accept: accept) } catch {
      fail(error)
      connection?.disconnect()
    }
  }

  private static let inputLimit = 256 * 1024

  #if os(macOS)
    // Leave room for both six-byte bracketed paste delimiters even if the remote
    // application switches modes while the review sheet is open.
    private static let pasteLimit = inputLimit - 12

    func requestPaste(_ value: String) {
      guard canSendInput, pasteReview == nil, !value.isEmpty else { return }
      guard value.utf8.count <= Self.pasteLimit else {
        onPasteLimit?()
        return
      }
      let needsReview = value.unicodeScalars.contains {
        CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0)
      }
      if needsReview || !pasteText(value) {
        pasteReview = TerminalPasteReview(text: value, fromDraft: false)
      }
    }

    func pasteText(_ value: String) -> Bool {
      guard canSendInput, !value.isEmpty, terminalPasteError(value) == nil else { return false }
      let view = surface.view
      let bracketed = view.getTerminal().bracketedPasteMode
      var bytes: [UInt8] = bracketed ? Array("\u{1B}[200~".utf8) : []
      bytes.append(contentsOf: value.utf8)
      if bracketed { bytes.append(contentsOf: "\u{1B}[201~".utf8) }
      guard pendingInput.count + bytes.count <= Self.inputLimit else { return false }
      view.scrollTo(row: .max)
      send(bytes)
      return true
    }

    func terminalPasteError(_ value: String) -> String? {
      if value.utf8.count > Self.pasteLimit { return "terminal.paste.tooLarge" }
      if value.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\r" && $0 != "\t"
      }) {
        return "terminal.paste.control"
      }
      return nil
    }
  #endif

  func send(_ bytes: some Collection<UInt8>) {
    guard canSendInput, !bytes.isEmpty else { return }
    guard pendingInput.count + bytes.count <= Self.inputLimit else {
      localErrorKey = "ssh.error.inputBackpressure"
      disconnect()
      return
    }
    pendingInput.append(contentsOf: bytes)
    flushInput()
  }

  private func flushInput() {
    guard isConnected, let connection else { return }
    for _ in 0..<4 {
      guard !pendingInput.isEmpty else { return }
      let chunk = pendingInput.prefix(16 * 1024)
      do {
        try connection.sendInput(bytes: chunk)
        sentBytes += chunk.count
        pendingInput.removeFirst(chunk.count)
      } catch SshError.Failure(let code) where code == .inputBackpressure {
        scheduleInputRetry()
        return  // Preserve every byte and retry on the next UI frame.
      } catch {
        fail(error)
        connection.disconnect()
        return
      }
    }
    if !pendingInput.isEmpty { scheduleInputRetry() }
  }

  private func scheduleInputRetry() {
    guard inputRetry == nil, !pendingInput.isEmpty, isConnected else { return }
    inputRetry = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
      guard let self else { return }
      self.inputRetry = nil
      self.flushInput()
    }
  }

  func resize(columns: Int, rows: Int) {
    let columns = UInt32(max(1, min(1000, columns)))
    let rows = UInt32(max(1, min(1000, rows)))
    guard self.columns != columns || self.rows != rows else { return }
    self.columns = columns
    self.rows = rows
    resizePending = true
    sendPendingResize()
  }

  private func sendPendingResize() {
    guard resizePending, state == .connected, !isSuspended, !connectionOptions.filesOnly else {
      return
    }
    resizePending = false
    do { try connection?.resize(columns: columns, rows: rows) } catch {
      fail(error)
      connection?.disconnect()
    }
  }

  func disconnect() {
    guard isActive, state != .disconnecting else { return }
    #if os(macOS)
      cancelReconnect()
    #endif
    commandDraft = ""
    if connection == nil {
      close()
      return
    }
    authenticationChallenge = nil
    startup?.cancel()
    jumpSession?.close()
    cancelRecovery()
    isSuspended = false
    if let connection { startPolling(connection) }
    state = .disconnecting
    notifyJumpStateWatchers()
    files?.setConnected(false, userInitiated: true)
    monitor?.setConnected(false)
    tunnels?.setConnected(false)
    pendingInput.removeAll(keepingCapacity: false)
    inputRetry?.cancel()
    inputRetry = nil
    connection?.disconnect()
  }

  func close() {
    #if os(macOS)
      cancelProbe()
      cancelReconnect()
      pasteReview = nil
      stagedPaste = nil
    #endif
    connection?.disconnect()
    polling?.cancel()
    finishSession(userInitiated: true)
    state = .disconnected
  }

  // Keep scrollback and pending local exports available on a disconnected tab.
  private func finishSession(userInitiated: Bool) {
    endedAt = endedAt ?? Date()
    onAssetDirectory = nil
    assetReadyTask?.cancel()
    assetReadyTask = nil
    earlyMessage.removeAll()
    assetIssue = nil
    agentAccess = nil
    authenticationChallenge = nil
    startup?.cancel()
    startup = nil
    jumpSession?.close()
    jumpSession = nil
    cancelRecovery()
    isSuspended = false
    receivedEnd = true
    if !hasOutput && !isConnectionTest { terminalSurface = nil }
    files?.endSession(userInitiated: userInitiated)
    monitor?.setConnected(false)
    monitor = nil
    tunnels?.endSession()
    polling = nil
    inputRetry?.cancel()
    inputRetry = nil
    connection = nil
    pendingInput.removeAll(keepingCapacity: false)
    commandDraft = ""
    onHostKey = nil
    onAuthentication = nil
    onOutput = nil
    // Disconnected panes still display scrollback. WorkspaceState ignores focus from closed tabs.
    #if os(macOS)
      onPasteLimit = nil
    #endif
    onConnected = nil
    notifyJumpStateWatchers()
    let ended = onEnded
    onEnded = nil
    ended?(id)
  }

  private func fail(_ error: Error) {
    failureStage = failureStage ?? (state == .connected ? "route.transportInterrupted" : statusKey)
    if case SshError.Failure(let code) = error { failure = code } else { failure = .internal }
    state = .failed
  }

  func respondAuthentication(_ challenge: InteractiveChallenge, responses: [String]?) {
    guard authenticationChallenge?.id == challenge.id,
      state == .connecting || state == .authenticating,
      !isSuspended
    else { return }
    authenticationChallenge = nil
    guard let responses else {
      localErrorKey = "route.mfaCancelled"
      disconnect()
      return
    }
    do {
      try connection?.respondAuthentication(id: challenge.requestID, responses: responses)
    } catch {
      fail(error)
      connection?.disconnect()
    }
  }
}

extension FailureCode {
  var localizationKey: String {
    switch self {
    case .invalidConfiguration: "ssh.error.invalidConfiguration"
    case .connectionFailed: "ssh.error.connectionFailed"
    case .timeout: "ssh.error.timeout"
    case .hostKeyRejected: "ssh.error.hostKeyRejected"
    case .hostKeyChanged: "ssh.error.hostKeyChanged"
    case .unsupportedHostKey: "ssh.error.unsupportedHostKey"
    case .authenticationFailed: "ssh.error.authenticationFailed"
    case .agentUnavailable: "ssh.error.agentUnavailable"
    case .agentAccessDenied: "ssh.error.agentAccessDenied"
    case .invalidPrivateKey: "ssh.error.invalidPrivateKey"
    case .unsupportedPrivateKey: "ssh.error.unsupportedPrivateKey"
    case .ptyFailed: "ssh.error.ptyFailed"
    case .connectionLost: "ssh.error.connectionLost"
    case .notConnected: "ssh.error.notConnected"
    case .inputBackpressure: "ssh.error.inputBackpressure"
    case .internal: "ssh.error.internal"
    }
  }
}
