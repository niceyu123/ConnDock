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

  var title: String { displayName.isEmpty ? host : displayName }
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
  private(set) var authenticationChallenge: InteractiveChallenge?
  var agentAccess: AgentSocketAccess?
  var authenticatedConnection: SshConnection? { isConnected ? connection : nil }
  @ObservationIgnored private var startup: Task<Void, Never>?
  private(set) var state: SessionState = .connecting
  private(set) var failure: FailureCode?
  private(set) var endReason: DisconnectReason?
  private(set) var exitStatus: UInt32?
  private(set) var isSuspended = false
  private(set) var isCheckingConnection = false
  @ObservationIgnored private var recovery: Task<Void, Never>?
  @ObservationIgnored private var recoveryOperation: RemoteOperation?
  @ObservationIgnored private var lifecycleRevision = 0
  private(set) var receivedBytes = 0
  private(set) var columns: UInt32 = 80
  private(set) var rows: UInt32 = 24
  private(set) var remoteTitle: String?
  private(set) var remoteDirectory: String?
  static let maxCommandHistory = 100
  var commandDraft = ""
  private(set) var commandHistory: [String] = []
  var localErrorKey: String?
  var onHostKey: ((HostKeyChallenge) -> Void)?
  var onEnded: ((UUID) -> Void)?
  var onConnected: (() -> Void)?
  var onFocus: (() -> Void)?
  var onAuthentication: ((UUID) -> Void)?
  private(set) var testSucceeded = false
  private(set) var files: RemoteFilesModel?
  private(set) var monitor: ServerMonitorModel?
  private(set) var tunnels: TunnelSessionModel?
  @ObservationIgnored private var connection: SshConnection?
  @ObservationIgnored private var polling: Task<Void, Never>?
  @ObservationIgnored private var inputRetry: Task<Void, Never>?
  @ObservationIgnored private var pendingInput = Data()
  @ObservationIgnored private var commandCapture = TerminalCommandCapture()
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
  }

  var surface: TerminalSurface {
    if let terminalSurface { return terminalSurface }
    let created = TerminalSurface(session: self)
    terminalSurface = created
    return created
  }

  var isConnected: Bool { state == .connected && !isSuspended && !isCheckingConnection }
  var canSendInput: Bool { isConnected && !connectionOptions.filesOnly }
  var isActive: Bool {
    return switch state {
    case .connecting, .verifyingHostKey, .authenticating, .connected, .disconnecting: true
    case .disconnected, .failed: false
    }
  }
  var statusKey: String {
    if isCheckingConnection { return "ssh.state.checkingConnection" }
    if isSuspended { return "ssh.state.background" }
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

  func connect(
    authentication: AuthenticationRequest, trustedFingerprint: String?, jump: TerminalSession? = nil
  ) {
    jumpSession = jump
    if let jump {
      startup = Task { [weak self] in
        while !Task.isCancelled, self?.receivedEnd == false {
          if let transport = jump.authenticatedConnection {
            self?.startConnection(
              authentication: authentication, trustedFingerprint: trustedFingerprint,
              jump: transport)
            self?.startup = nil
            return
          }
          if !jump.isActive {
            self?.localErrorKey = "ssh.error.jumpFailed"
            self?.close()
            return
          }
          do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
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
      let connection = try connectAdvanced(
        request: ConnectionRequest(
          host: target.host, port: target.port, username: target.username,
          trustedFingerprint: trustedFingerprint, columns: columns, rows: rows, timeoutSeconds: 20),
        authentication: authentication, transportOnly: connectionOptions.filesOnly,
        allowInteractive: connectionOptions.allowInteractive
          || target.resolvedAuthenticationMethod == .keyboardInteractive, jump: jump)
      self.connection = connection
      if !isConnectionTest {
        files = RemoteFilesModel(connection: connection)
        monitor = ServerMonitorModel(connection: connection)
        tunnels = TunnelSessionModel(connection: connection)
      }
      startPolling(connection)
    } catch {
      fail(error)
      jumpSession?.close()
      jumpSession = nil
    }
  }

  private func startPolling(_ connection: SshConnection) {
    guard polling == nil, !receivedEnd else { return }
    polling = Task { [weak self, connection] in
      while !Task.isCancelled {
        guard self != nil else {
          connection.disconnect()
          return
        }
        let events = await connection.waitEvents()
        guard !Task.isCancelled else { return }
        self?.consume(events)
        self?.flushInput()
        if self?.receivedEnd == true { return }
        if events.isEmpty {
          if connection.isFinished() { return }
          do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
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
    guard let raw, !raw.isEmpty else { return }
    let resolved: String
    if raw.hasPrefix("/") {
      resolved = raw
    } else if let url = URL(string: raw), url.scheme?.lowercased() == "file" {
      resolved = url.path
    } else {
      return
    }
    guard resolved.hasPrefix("/"), !resolved.contains("\0"), resolved.utf8.count <= 4096 else {
      return
    }
    if remoteDirectory != resolved { remoteDirectory = resolved }
  }

  func enterBackground() {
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
        if self.state != .disconnecting { self.state = state }
        if state == .connected && self.state == .connected {
          files?.setConnected(true)
          monitor?.setConnected(true)
          tunnels?.setConnected(true)
          testSucceeded = isConnectionTest
          onConnected?()
          onConnected = nil
          if isConnectionTest { disconnect() }
        }
      case .hostKey(let algorithm, let fingerprint):
        if state != .disconnecting {
          onHostKey?(
            HostKeyChallenge(id: id, target: target, algorithm: algorithm, fingerprint: fingerprint)
          )
        }
      case .output(let data):
        receivedBytes += data.count
        surface.view.feed(byteArray: Array(data)[...])
      case .ended(let reason, let error, let status):
        agentAccess = nil
        authenticationChallenge = nil
        jumpSession?.close()
        jumpSession = nil
        cancelRecovery()
        isSuspended = false
        receivedEnd = true
        endReason = reason
        failure = error
        exitStatus = status
        state = error == nil ? .disconnected : .failed
        files?.setConnected(false)
        monitor?.setConnected(false)
        tunnels?.setConnected(false)
        pendingInput.removeAll(keepingCapacity: false)
        inputRetry?.cancel()
        inputRetry = nil
        commandDraft = ""
        onHostKey = nil
        onEnded?(id)
        onEnded = nil
        onConnected = nil
      }
    }
  }

  func confirmHostKey(_ fingerprint: String, accept: Bool) {
    do { try connection?.confirmHostKey(fingerprint: fingerprint, accept: accept) } catch {
      fail(error)
      connection?.disconnect()
    }
  }

  func recordCommand(_ raw: String) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count < 16 * 1024 else { return }
    commandHistory.removeAll { $0 == trimmed }
    commandHistory.insert(trimmed, at: 0)
    if commandHistory.count > Self.maxCommandHistory {
      commandHistory.removeLast(commandHistory.count - Self.maxCommandHistory)
    }
  }

  func clearCommandHistory() {
    commandHistory.removeAll(keepingCapacity: false)
  }

  func observeDirectTerminalInput(_ bytes: [UInt8], from view: TerminalView) {
    guard canSendInput else { return }
    let terminal = view.getTerminal()
    if let command = commandCapture.consume(
      bytes, isAlternateScreen: terminal.isCurrentBufferAlternate,
      activeLine: { Self.logicalLine(at: terminal.getCursorLocation().y, in: terminal) })
    {
      recordCommand(command)
    }
  }

  private static func logicalLine(at cursorRow: Int, in terminal: Terminal) -> String {
    guard cursorRow >= 0 else { return "" }
    var startRow = cursorRow
    var steps = 0
    while startRow > 0, steps < 8, terminal.getLine(row: startRow)?.isWrapped == true {
      startRow -= 1
      steps += 1
    }
    var combined = ""
    for row in startRow...cursorRow {
      guard let line = terminal.getLine(row: row) else { continue }
      combined += line.translateToString(trimRight: row == cursorRow)
    }
    return combined
  }

  func send(_ bytes: [UInt8]) {
    guard isConnected, !connectionOptions.filesOnly, !bytes.isEmpty else { return }
    guard pendingInput.count + bytes.count <= 256 * 1024 else {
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
        try connection.sendInput(bytes: Data(chunk))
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
    do { try connection?.resize(columns: columns, rows: rows) } catch {
      fail(error)
      connection?.disconnect()
    }
  }

  func disconnect() {
    guard isActive else { return }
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
    files?.setConnected(false, userInitiated: true)
    monitor?.setConnected(false)
    tunnels?.setConnected(false)
    pendingInput.removeAll(keepingCapacity: false)
    inputRetry?.cancel()
    inputRetry = nil
    connection?.disconnect()
  }

  func close() {
    agentAccess = nil
    authenticationChallenge = nil
    startup?.cancel()
    startup = nil
    jumpSession?.close()
    jumpSession = nil
    cancelRecovery()
    isSuspended = false
    files?.setConnected(false, userInitiated: true)
    monitor?.setConnected(false)
    tunnels?.setConnected(false)
    receivedEnd = true
    connection?.disconnect()
    polling?.cancel()
    polling = nil
    inputRetry?.cancel()
    inputRetry = nil
    connection = nil
    onHostKey = nil
    onEnded?(id)
    onEnded = nil
    onConnected = nil
    state = .disconnected
    pendingInput.removeAll(keepingCapacity: false)
    commandDraft = ""
    commandHistory.removeAll(keepingCapacity: false)
    commandCapture.reset()
  }

  private func fail(_ error: Error) {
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

/// Captures shell commands typed directly in the terminal into session-only
/// memory while ignoring alternate-screen apps (vim/top/less) and non-echoed
/// secret prompts (sudo/passwd/ssh passwords).
struct TerminalCommandCapture: Sendable {
  private var typedBuffer = ""
  private var usedLineEditing = false

  mutating func reset() {
    typedBuffer.removeAll(keepingCapacity: false)
    usedLineEditing = false
  }

  mutating func consume(
    _ bytes: [UInt8], isAlternateScreen: Bool, activeLine: () -> String
  ) -> String? {
    if isAlternateScreen {
      reset()
      return nil
    }
    guard !bytes.isEmpty else { return nil }

    let newlineCount = bytes.reduce(0) { count, byte in
      count + ((byte == 0x0D || byte == 0x0A) ? 1 : 0)
    }
    if newlineCount > 1 {
      reset()
      return nil
    }

    if bytes.first == 0x1B {
      usedLineEditing = true
      return nil
    }

    var submitted = false
    var scalarBytes: [UInt8] = []
    for byte in bytes {
      switch byte {
      case 0x03, 0x04, 0x15:  // Ctrl+C, Ctrl+D, Ctrl+U
        reset()
        return nil
      case 0x09, 0x12:  // Tab completion, Ctrl+R reverse search
        usedLineEditing = true
      case 0x08, 0x7F:  // Backspace / DEL
        flushScalars(&scalarBytes)
        if !typedBuffer.isEmpty { typedBuffer.removeLast() }
      case 0x0D, 0x0A:  // Enter
        flushScalars(&scalarBytes)
        submitted = true
      case 0x00..<0x20:
        flushScalars(&scalarBytes)
        usedLineEditing = true
      default:
        scalarBytes.append(byte)
      }
    }
    flushScalars(&scalarBytes)

    guard submitted else {
      if typedBuffer.utf8.count > 4096 { reset() }
      return nil
    }

    let typed = typedBuffer
    let edited = usedLineEditing
    reset()

    return Self.extractCommand(typed: typed, usedLineEditing: edited, screenLine: activeLine())
  }

  private mutating func flushScalars(_ pending: inout [UInt8]) {
    guard !pending.isEmpty else { return }
    if let text = String(bytes: pending, encoding: .utf8) {
      typedBuffer.append(text)
    }
    pending.removeAll(keepingCapacity: true)
  }

  static func extractCommand(typed: String, usedLineEditing: Bool, screenLine: String) -> String? {
    guard !looksLikeSecretPrompt(screenLine) else { return nil }
    if typed.first == " " || typed.first == "\t" { return nil }

    let trimmedTyped = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    if !usedLineEditing {
      guard !trimmedTyped.isEmpty, screenLine.contains(trimmedTyped) else { return nil }
      return isRecordableCommand(trimmedTyped) ? trimmedTyped : nil
    }

    if let extracted = extractAfterPrompt(screenLine) {
      return isRecordableCommand(extracted) ? extracted : nil
    }

    if !trimmedTyped.isEmpty, screenLine.contains(trimmedTyped) {
      return isRecordableCommand(trimmedTyped) ? trimmedTyped : nil
    }
    return nil
  }

  private static func looksLikeSecretPrompt(_ line: String) -> Bool {
    let lower = line.lowercased()
    let markers = [
      "password", "passphrase", "passcode", "otp", "verification code",
      "mfa", "2fa", "secret", "pin:", "token:", "密码", "口令", "验证码",
    ]
    return markers.contains { lower.contains($0) }
  }

  private static func extractAfterPrompt(_ line: String) -> String? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let delimiters = ["$ ", "# ", "% ", "❯ ", "> "]
    var earliest: Range<String.Index>?
    for delimiter in delimiters {
      if let range = trimmed.range(of: delimiter) {
        let prefix = trimmed[..<range.lowerBound]
        guard prefix.count <= 96 else { continue }
        if let current = earliest {
          if range.lowerBound < current.lowerBound { earliest = range }
        } else {
          earliest = range
        }
      }
    }
    guard let earliest else { return nil }
    let after = String(trimmed[earliest.upperBound...])
    if after.first == " " || after.first == "\t" { return nil }
    let command = after.trimmingCharacters(in: .whitespacesAndNewlines)
    return command.isEmpty ? nil : command
  }

  private static func isRecordableCommand(_ command: String) -> Bool {
    guard command.count >= 2, command.utf8.count <= 4096 else { return false }
    guard
      !command.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) })
    else { return false }
    let lower = command.lowercased()
    if ["yes", "no"].contains(lower) { return false }
    if command.allSatisfy(\.isNumber) { return false }
    return true
  }
}
