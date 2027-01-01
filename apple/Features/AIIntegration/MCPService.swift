#if os(macOS)
  import AppKit
  import CryptoKit
  import Foundation
  import Observation
  import SSHCoreBridge

  struct MCPSource: Sendable { let pid: Int32 }

  struct MCPApproval: Identifiable {
    let id: UUID
    let target: ConnectionTarget
    let jump: ConnectionTarget?
    let command: String
    let timeout: UInt32
    let source: MCPSource
    let expiresAt: Date
  }

  struct MCPAuditEntry: Codable, Identifiable {
    let id: UUID
    let time: Date
    let tool: MCPTool?
    let hostID: UUID?
    let result: String
    let durationMilliseconds: Int
    let commandHash: String?
    let connectionTimeoutSeconds: UInt32?
  }

  @MainActor
  final class MCPExecutionControl {
    let operation = RemoteOperation()
    private(set) var failure: MCPFailure?
    var jumpConnection: SshConnection?
    var connection: SshConnection?
    var checkAuthorization: (() throws -> Void)?
    func check() throws {
      if let failure { throw failure }
      try Task.checkCancellation()
      try checkAuthorization?()
    }
    func cancel(_ code: String = "CANCELLED") {
      guard failure == nil else { return }
      failure = MCPFailure(code)
      close()
    }
    func close() {
      operation.cancel()
      connection?.disconnect()
      connection = nil
      jumpConnection?.disconnect()
      jumpConnection = nil
    }
  }

  /// Transient UI state. No command text, paths or credentials are retained.
  @MainActor @Observable
  final class MCPActivity: Identifiable {
    enum Phase { case approval, preparing, jump, connecting, executing }
    let id: UUID
    let tool: MCPTool
    let hostTitle: String
    let timeoutSeconds: UInt32
    private(set) var phase: Phase
    private(set) var phaseStart = ContinuousClock.now

    init(id: UUID, tool: MCPTool, hostTitle: String, timeoutSeconds: UInt32) {
      self.id = id
      self.tool = tool
      self.hostTitle = hostTitle
      self.timeoutSeconds = timeoutSeconds
      phase = tool == .sshExec ? .approval : .preparing
    }

    func begin(_ phase: Phase) {
      self.phase = phase
      phaseStart = .now
    }

    var connectionDeadline: ContinuousClock.Instant? {
      guard phase == .connecting || phase == .jump else { return nil }
      return phaseStart + .seconds(timeoutSeconds)
    }
  }

  struct MCPInvocation {
    let activity: MCPActivity
    let request: MCPRequest
    let host: StoredHost
    let target: ConnectionTarget
    let grant: MCPHostGrant
    let library: HostLibrary
  }

  @MainActor
  protocol MCPExecuting {
    func execute(_ invocation: MCPInvocation, control: MCPExecutionControl) async throws -> MCPValue
  }

  @MainActor @Observable
  final class MCPService {
    private(set) var policy: MCPPolicy
    static let timeoutChoices: [UInt32] = [5, 10, 15, 20, 30]
    private static let defaultTimeout: UInt32 = 10
    private static let timeoutKey = "mcp.connectionTimeoutSeconds"
    private(set) var connectionTimeoutSeconds: UInt32
    private(set) var activities: [MCPActivity] = []
    private(set) var approvals: [MCPApproval] = []
    private(set) var audit: [MCPAuditEntry]
    private(set) var failure: MCPFailure?
    private(set) var testResult: MCPFailure?
    private(set) var testing = false
    enum LockReason: Hashable { case session, protectedData, sleep }
    private var lockReasons: Set<LockReason> = []
    var locked: Bool { !lockReasons.isEmpty }
    private var stopped = false
    var isEnabled: Bool { policy.enabled }
    var activeRequestCount: Int { controls.count }
    @ObservationIgnored let library: HostLibrary
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let executor: any MCPExecuting
    @ObservationIgnored private let listens: Bool
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var controls: [UUID: MCPExecutionControl] = [:]
    @ObservationIgnored private var decisions: [UUID: CheckedContinuation<Void, any Error>] = [:]
    @ObservationIgnored private var ipc: MCPIPCServer?
    @ObservationIgnored private var approvalPresenter: MCPApprovalPresenter?
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var testTask: Task<Void, Never>?
    @ObservationIgnored private var testProcess: Process?
    @ObservationIgnored private let now: () -> Date
    private static let policyKey = "mcp.policy.v1"
    private static let auditKey = "mcp.audit.v1"

    init(
      library: HostLibrary, defaults: UserDefaults = .standard,
      executor: (any MCPExecuting)? = nil, listens: Bool = true,
      now: @escaping () -> Date = Date.init
    ) {
      self.now = now
      self.library = library
      self.defaults = defaults
      let saved = UInt32(clamping: defaults.integer(forKey: Self.timeoutKey))
      connectionTimeoutSeconds = Self.timeoutChoices.contains(saved) ? saved : Self.defaultTimeout
      self.executor = executor ?? MCPRemoteExecutor()
      self.listens = listens
      policy =
        defaults.data(forKey: Self.policyKey).flatMap {
          try? JSONDecoder().decode(MCPPolicy.self, from: $0)
        } ?? MCPPolicy()
      audit = Array(
        (defaults.data(forKey: Self.auditKey).flatMap {
          try? JSONDecoder().decode([MCPAuditEntry].self, from: $0)
        } ?? []).prefix(200))
      library.onHostConfigurationChanged = { [weak self] in self?.discardStaleGrants() }
      discardStaleGrants()
      if listens {
        observeSession()
        if policy.enabled { startListener() }
      }
    }

    isolated deinit { shutdown() }

    private func discardStaleGrants() {
      let valid = policy.grants.filter { key, grant in
        guard let id = UUID(uuidString: key), let host = library.host(id), host.deletedAt == nil
        else {
          return false
        }
        return grant.identity == MCPHostGrant.identity(host, library: library)
      }
      if valid.count != policy.grants.count {
        policy.grants = valid
        persistPolicy()
        for (id, control) in controls {
          do { try control.checkAuthorization?() } catch {
            cancel(id, code: (error as? MCPFailure)?.code ?? "AUTHORIZATION_CHANGED")
          }
        }
      }
    }

    var helperURL: URL {
      Bundle.main.bundleURL.appendingPathComponent(
        "Contents/Helpers/ConnDockMCP.app/Contents/MacOS/conndock-mcp")
    }
    var socketURL: URL { MCPIPCServer.socketURL }
    var installationCommand: String {
      let quote: (String) -> String = {
        "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'"
      }
      return "codex mcp add conndock -- \(quote(helperURL.path)) --socket \(quote(socketURL.path))"
    }

    func configureUI(preferences: AppPreferences) {
      if approvalPresenter == nil {
        approvalPresenter = MCPApprovalPresenter(service: self, preferences: preferences)
      }
    }

    func setConnectionTimeout(_ seconds: UInt32) {
      guard Self.timeoutChoices.contains(seconds) else { return }
      connectionTimeoutSeconds = seconds
      defaults.set(Int(seconds), forKey: Self.timeoutKey)
    }

    func setEnabled(_ enabled: Bool) {
      guard !stopped else { return }
      if !enabled { cancelTest() }
      invalidate(enabled ? "AUTHORIZATION_CHANGED" : "MCP_DISABLED")
      policy.enabled = enabled
      persistPolicy()
      ipc?.stop()
      ipc = nil
      failure = nil
      if enabled && listens { startListener() }
    }
    func setGrant(_ grant: MCPHostGrant?, for id: UUID) {
      invalidate("AUTHORIZATION_CHANGED")
      policy.grants[id.uuidString] = grant
      persistPolicy()
    }
    func revokeAll() {
      invalidate("HOST_NOT_AUTHORIZED")
      policy.grants.removeAll()
      persistPolicy()
    }
    func setLocked(_ value: Bool, reason: LockReason = .session) {
      if value {
        if lockReasons.insert(reason).inserted { invalidate("APP_LOCKED") }
      } else {
        lockReasons.remove(reason)
      }
    }
    func shutdown() {
      guard !stopped else { return }
      stopped = true
      for (center, token) in observers { center.removeObserver(token) }
      observers.removeAll()
      cancelTest()
      invalidate("APP_UNAVAILABLE")
      ipc?.stop()
      ipc = nil
    }
    func clearAudit() {
      audit.removeAll()
      defaults.removeObject(forKey: Self.auditKey)
    }

    func resolveApproval(_ id: UUID, allow: Bool) {
      guard let decision = decisions.removeValue(forKey: id) else { return }
      let approval = approvals.first { $0.id == id }
      approvals.removeAll { $0.id == id }
      if !allow {
        decision.resume(throwing: MCPFailure("APPROVAL_DENIED"))
      } else if let approval, now() < approval.expiresAt {
        decision.resume()
      } else {
        decision.resume(throwing: MCPFailure("APPROVAL_TIMEOUT"))
      }
      approvalPresenter?.update()
    }

    private func invalidate(_ code: String) {
      generation = UUID()
      activities.removeAll()
      for control in controls.values { control.cancel(code) }
      let pending = decisions
      decisions.removeAll()
      approvals.removeAll()
      for decision in pending.values { decision.resume(throwing: MCPFailure(code)) }
      approvalPresenter?.update()
    }
    private func cancel(_ id: UUID, code: String) {
      activities.removeAll { $0.id == id }
      controls[id]?.cancel(code)
      if let decision = decisions.removeValue(forKey: id) {
        decision.resume(throwing: MCPFailure(code))
      }
      approvals.removeAll { $0.id == id }
      approvalPresenter?.update()
    }

    private func persistPolicy() {
      defaults.set(try? JSONEncoder().encode(policy), forKey: Self.policyKey)
    }
    private func startListener() {
      do {
        let listener = MCPIPCServer()
        try listener.start { [weak self] tool, arguments, source in
          guard let self else { return .failure("APP_UNAVAILABLE") }
          return await self.handle(tool: tool, arguments: arguments, source: source)
        }
        ipc = listener
      } catch {
        failure = MCPFailure("IPC_UNAVAILABLE")
        policy.enabled = false
        persistPolicy()
      }
    }

    func handle(tool name: String, arguments: [String: MCPValue], source: MCPSource) async
      -> MCPResponse
    {
      let started = Date()
      let id = UUID()
      var request: MCPRequest?
      var result: MCPResponse
      var connectionTimeout: UInt32?
      do {
        guard !stopped else { throw MCPFailure("APP_UNAVAILABLE") }
        guard policy.enabled else { throw MCPFailure("MCP_DISABLED") }
        guard !locked, !listens || NSApplication.shared.isProtectedDataAvailable else {
          throw MCPFailure("APP_LOCKED")
        }
        guard controls.count < 4 else { throw MCPFailure("BUSY") }
        let parsed = try MCPRequest.parse(tool: name, arguments: arguments)
        request = parsed
        let token = generation
        let host = try authorizedHost(parsed)
        let target = host?.target
        let reference = host?.credentialRef
        let routeOptions = host.map { library.connectionOptions(for: $0.id) }
        guard routeOptions?.additionalJumps.isEmpty != false else {
          throw MCPFailure("UNSUPPORTED_ROUTE")
        }
        let jumpID = routeOptions?.jumpHostID
        let jump = jumpID.flatMap { library.host($0) }
        let jumpReference = jump?.credentialRef
        let control = MCPExecutionControl()
        controls[id] = control
        defer {
          if let activity = activities.first(where: { $0.id == id }) {
            if activity.connectionDeadline != nil { connectionTimeout = activity.timeoutSeconds }
            activities.removeAll { $0.id == id }
          }
          control.close()
          controls.removeValue(forKey: id)
        }
        control.checkAuthorization = { [weak self] in
          guard let self else { throw MCPFailure("APP_UNAVAILABLE") }
          guard self.policy.enabled else { throw MCPFailure("MCP_DISABLED") }
          guard !self.locked, !self.listens || NSApplication.shared.isProtectedDataAvailable else {
            throw MCPFailure("APP_LOCKED")
          }
          guard self.generation == token else { throw MCPFailure("AUTHORIZATION_CHANGED") }
          if let host, let target {
            if let jumpID {
              guard let jump, self.library.host(jumpID) != nil, jump.credentialRef == jumpReference,
                self.policy.allows(parsed.tool, host: jump, library: self.library)
              else { throw MCPFailure("JUMP_NOT_AUTHORIZED") }
            }
            guard self.library.host(host.id) != nil, host.credentialRef == reference,
              host.target.hasSameIdentity(as: target),
              self.policy.allows(parsed.tool, host: host, library: self.library)
            else { throw MCPFailure("HOST_NOT_AUTHORIZED") }
          }
        }
        let monitor = Task { [weak self] in
          while !Task.isCancelled {
            do {
              try await Task.sleep(for: .milliseconds(100))
              try control.check()
              if Date().timeIntervalSince(started) > 150 { throw MCPFailure("TIMEOUT") }
            } catch {
              if !Task.isCancelled {
                self?.cancel(id, code: (error as? MCPFailure)?.code ?? "CANCELLED")
              }
              return
            }
          }
        }
        defer { monitor.cancel() }
        result = try await withTaskCancellationHandler {
          let value = try await run(
            parsed, id: id, host: host, target: target, source: source, control: control)
          try control.check()
          return .success(value)
        } onCancel: {
          Task { @MainActor [weak self] in self?.cancel(id, code: "CANCELLED") }
        }
      } catch let error as MCPFailure { result = .failure(error.code) } catch is CancellationError {
        result = .failure("CANCELLED")
      } catch { result = .failure("REMOTE_FAILURE") }
      // Never persist unrecognized tool strings or arguments supplied by the peer.
      let hostID = arguments["host_id"]?.text.flatMap {
        $0.utf8.count == 36 ? UUID(uuidString: $0) : nil
      }
      let hash =
        result.ok
        ? request?.command.map {
          SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()
        } : nil
      audit.insert(
        MCPAuditEntry(
          id: id, time: started, tool: MCPTool(rawValue: name), hostID: hostID,
          result: result.error?.code ?? "OK",
          durationMilliseconds: Int(Date().timeIntervalSince(started) * 1000), commandHash: hash,
          connectionTimeoutSeconds: result.error?.code == "TIMEOUT" ? connectionTimeout : nil),
        at: 0)
      audit = Array(audit.prefix(200))
      defaults.set(try? JSONEncoder().encode(audit), forKey: Self.auditKey)
      return result
    }

    private func authorizedHost(_ request: MCPRequest) throws -> StoredHost? {
      if request.tool == .listHosts { return nil }
      guard let id = request.hostID, let host = library.host(id),
        policy.allows(request.tool, host: host, library: library)
      else {
        throw MCPFailure("HOST_NOT_AUTHORIZED")
      }
      guard let grant = policy.grants[id.uuidString] else {
        throw MCPFailure("HOST_NOT_AUTHORIZED")
      }
      if request.tool == .sftpList {
        guard let path = request.path, MCPPathPolicy.allows(path, roots: grant.roots) else {
          throw MCPFailure("PATH_NOT_AUTHORIZED")
        }
      }
      if request.tool == .getServiceStatus {
        guard let service = request.serviceName,
          grant.services.map({ $0.hasSuffix(".service") ? $0 : $0 + ".service" }).contains(service)
        else { throw MCPFailure("SERVICE_NOT_AUTHORIZED") }
      }
      return host
    }

    private func run(
      _ request: MCPRequest, id: UUID, host: StoredHost?, target: ConnectionTarget?,
      source: MCPSource, control: MCPExecutionControl
    ) async throws -> MCPValue {
      try control.check()
      if request.tool == .listHosts {
        return .object([
          "hosts": .array(
            library.hosts.filter { policy.allows(.listHosts, host: $0, library: library) }.map {
              .object([
                "host_id": .string($0.id.uuidString), "name": .string($0.title),
                "group": $0.groupID.flatMap { id in library.groups.first { $0.id == id }?.name }
                  .map(MCPValue.string) ?? .null,
              ])
            })
        ])
      }
      guard let host, let target, let grant = policy.grants[host.id.uuidString] else {
        throw MCPFailure("HOST_NOT_AUTHORIZED")
      }
      if request.tool == .getHostInfo {
        return .object([
          "host_id": .string(host.id.uuidString), "name": .string(host.title),
          "port": .number(Double(host.port)), "authentication": .string(host.authMethodRaw),
          "credential_available": .bool(host.credentialRef != nil),
          "tools": .array(
            grant.tools.sorted { $0.rawValue < $1.rawValue }.map { .string($0.rawValue) }),
        ])
      }
      let activity = MCPActivity(
        id: id, tool: request.tool, hostTitle: host.title, timeoutSeconds: connectionTimeoutSeconds)
      activities.append(activity)
      if request.tool == .sshExec {
        guard !listens || approvalPresenter != nil else { throw MCPFailure("UI_UNAVAILABLE") }
        let approval = MCPApproval(
          id: id, target: target,
          jump: library.connectionOptions(for: host.id).jumpHostID.flatMap {
            library.host($0)?.target
          }, command: request.command ?? "", timeout: request.timeout,
          source: source, expiresAt: now().addingTimeInterval(60))
        let deadline = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(60)) } catch { return }
          self?.cancel(id, code: "APPROVAL_TIMEOUT")
        }
        defer { deadline.cancel() }
        try await withCheckedThrowingContinuation { continuation in
          decisions[id] = continuation
          approvals.append(approval)
          approvalPresenter?.update()
        }
        try control.check()
        activity.begin(.preparing)
      }
      return try await executor.execute(
        MCPInvocation(
          activity: activity, request: request, host: host, target: target, grant: grant,
          library: library),
        control: control)
    }

    func testConnection() {
      guard !testing, !stopped else { return }
      guard isEnabled else {
        testResult = MCPFailure("MCP_DISABLED")
        return
      }
      testResult = nil
      let process = Process()
      process.executableURL = helperURL
      process.arguments = ["--socket", socketURL.path, "--check"]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      do { try process.run() } catch {
        testResult = MCPFailure("IPC_UNAVAILABLE")
        return
      }
      testing = true
      testProcess = process
      testTask = Task { [weak self] in
        let deadline = ContinuousClock.now + .seconds(8)
        while process.isRunning && ContinuousClock.now < deadline && !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(50))
        }
        let timedOut = process.isRunning && !Task.isCancelled
        if timedOut { process.terminate() }
        // Reap even on cancellation. Never wait for a subprocess on the main actor.
        await withCheckedContinuation { done in
          DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            done.resume()
          }
        }
        guard let self, !Task.isCancelled, self.testProcess === process else { return }
        self.testResult = MCPFailure(
          timedOut ? "TIMEOUT" : process.terminationStatus == 0 ? "TEST_OK" : "IPC_UNAVAILABLE")
        self.testProcess = nil
        self.testTask = nil
        self.testing = false
      }
    }

    private func cancelTest() {
      testTask?.cancel()
      if let testProcess, testProcess.isRunning { testProcess.terminate() }
      testProcess = nil
      testTask = nil
      testing = false
      testResult = nil
    }

    private func observeSession() {
      func observe(
        _ center: NotificationCenter, _ name: Notification.Name,
        _ action: @escaping @MainActor @Sendable (MCPService) -> Void
      ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { if let self { action(self) } }
        }
        observers.append((center, token))
      }
      let center = NSWorkspace.shared.notificationCenter
      observe(center, NSWorkspace.sessionDidResignActiveNotification) { $0.setLocked(true) }
      observe(center, NSWorkspace.sessionDidBecomeActiveNotification) { $0.setLocked(false) }
      observe(center, NSWorkspace.willSleepNotification) { $0.setLocked(true, reason: .sleep) }
      observe(center, NSWorkspace.didWakeNotification) { $0.setLocked(false, reason: .sleep) }
      observe(.default, .NSApplicationProtectedDataWillBecomeUnavailable) {
        $0.setLocked(true, reason: .protectedData)
      }
      observe(.default, .NSApplicationProtectedDataDidBecomeAvailable) {
        $0.setLocked(false, reason: .protectedData)
      }
      observe(.default, NSApplication.willTerminateNotification) { $0.shutdown() }
      setLocked(!NSApplication.shared.isProtectedDataAvailable, reason: .protectedData)
    }
  }
#endif
