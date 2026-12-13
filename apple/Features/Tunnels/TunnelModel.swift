import Foundation
import Observation
import SSHCoreBridge

enum TunnelMode: String, Codable, CaseIterable, Identifiable, Sendable {
  case local
  case socks5

  var id: String { rawValue }
  var titleKey: String {
    switch self {
    case .local: "tunnels.mode.local"
    case .socks5: "tunnels.mode.socks5"
    }
  }
}

struct TunnelRule: Codable, Identifiable, Equatable {
  let id: UUID
  let server: RemoteServerIdentity
  var name: String
  var mode: TunnelMode
  var localPort: UInt16
  var remoteHost: String
  var remotePort: UInt16

  init(
    id: UUID, server: RemoteServerIdentity, name: String, mode: TunnelMode = .local,
    localPort: UInt16, remoteHost: String = "127.0.0.1", remotePort: UInt16 = 0
  ) {
    self.id = id
    self.server = server
    self.name = name
    self.mode = mode
    self.localPort = localPort
    self.remoteHost = remoteHost
    self.remotePort = remotePort
  }

  private enum CodingKeys: String, CodingKey {
    case id, server, name, mode, localPort, remoteHost, remotePort
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    server = try container.decode(RemoteServerIdentity.self, forKey: .server)
    name = try container.decode(String.self, forKey: .name)
    mode = try container.decodeIfPresent(TunnelMode.self, forKey: .mode) ?? .local
    localPort = try container.decode(UInt16.self, forKey: .localPort)
    remoteHost = try container.decodeIfPresent(String.self, forKey: .remoteHost) ?? ""
    remotePort = try container.decodeIfPresent(UInt16.self, forKey: .remotePort) ?? 0
  }

  var title: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    if mode == .socks5 {
      return localPort == 0 ? "SOCKS5" : "SOCKS5 (:\(localPort))"
    }
    return "\(remoteHost):\(remotePort)"
  }

  func localAddress(port: UInt16) -> String {
    let prefix = mode == .socks5 ? "socks5://" : ""
    return "\(prefix)127.0.0.1:\(port)"
  }

  var isValid: Bool {
    if mode == .socks5 { return true }
    let host = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
    return !host.isEmpty && host.utf8.count <= 253
      && !host.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "/" || $0 == "@" })
      && !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      && remotePort > 0
  }
}

/// Saved per-server local port forwarding rules stay on this device.
@MainActor @Observable
final class TunnelRuleStore {
  private(set) var rules: [TunnelRule] = []
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let key = "tunnels.rules.v1"
  @ObservationIgnored private var unreadable = false

  init(defaults: UserDefaults) {
    self.defaults = defaults
    if let data = defaults.data(forKey: key) {
      do { rules = try JSONDecoder().decode([TunnelRule].self, from: data) } catch {
        unreadable = true
      }
    }
  }

  func items(for target: ConnectionTarget) -> [TunnelRule] {
    rules.filter { $0.server == RemoteServerIdentity(target) }
  }

  func save(_ rule: TunnelRule) throws {
    guard !unreadable, rule.isValid else { throw CocoaError(.fileReadCorruptFile) }
    var normalized = rule
    normalized.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
    normalized.remoteHost = rule.remoteHost
      .replacingOccurrences(of: "。", with: ".")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    var updated = rules
    if let index = updated.firstIndex(where: { $0.id == normalized.id }) {
      updated[index] = normalized
    } else {
      guard updated.count < 100 else { throw CocoaError(.fileWriteOutOfSpace) }
      updated.append(normalized)
    }
    try persist(updated)
  }

  func remove(_ id: UUID) throws {
    guard !unreadable else { throw CocoaError(.fileReadCorruptFile) }
    try persist(rules.filter { $0.id != id })
  }

  private func persist(_ updated: [TunnelRule]) throws {
    let data = try JSONEncoder().encode(updated)
    defaults.set(data, forKey: key)
    rules = updated
  }
}

struct ActiveTunnelState: Equatable {
  let boundPort: UInt16
  var activeConnections: UInt32
  var totalConnections: UInt64
  var bytesSent: UInt64
  var bytesReceived: UInt64
  var isActive: Bool

  let sampledAt: ContinuousClock.Instant
  var sendRate: UInt64?
  var receiveRate: UInt64?

  init(boundPort: UInt16, stats: TunnelStats, previous: ActiveTunnelState? = nil) {
    sampledAt = .now
    self.boundPort = boundPort
    activeConnections = stats.activeConnections
    totalConnections = stats.totalConnections
    bytesSent = stats.bytesSent
    bytesReceived = stats.bytesReceived
    isActive = stats.isActive
    guard let previous, previous.boundPort == boundPort,
      bytesSent >= previous.bytesSent, bytesReceived >= previous.bytesReceived
    else { return }
    let elapsed = previous.sampledAt.duration(to: sampledAt).components
    let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    // Skip stale samples when the panel reopens or the Mac wakes up.
    guard (0.25...5.0).contains(seconds) else { return }
    sendRate = UInt64(exactly: (Double(bytesSent - previous.bytesSent) / seconds).rounded())
    receiveRate = UInt64(
      exactly: (Double(bytesReceived - previous.bytesReceived) / seconds).rounded())
  }
}

@MainActor @Observable
final class TunnelSessionModel {
  static let maxActivePerSession = 8

  private(set) var isConnected = false
  private(set) var activeStates: [UUID: ActiveTunnelState] = [:]
  private(set) var startingPorts: [UUID: UInt16] = [:]
  var startingIDs: Dictionary<UUID, UInt16>.Keys { startingPorts.keys }
  private(set) var ruleErrors: [UUID: String] = [:]
  var errorKey: String?

  @ObservationIgnored private var connection: SshConnection?
  @ObservationIgnored private var handles: [UUID: LocalTunnel] = [:]
  @ObservationIgnored private var generation = 0

  init(connection: SshConnection) { self.connection = connection }

  deinit {
    for handle in handles.values { handle.stop() }
  }

  var activeCount: Int { activeStates.count }

  func endSession() {
    setConnected(false)
    connection = nil
  }

  func setConnected(_ connected: Bool) {
    isConnected = connected && connection != nil
    if !connected { stopAll() }
  }

  func isInUse(_ id: UUID) -> Bool {
    activeStates[id] != nil || startingPorts[id] != nil
  }

  func usesPort(_ port: UInt16) -> Bool {
    port != 0
      && (activeStates.values.contains { $0.boundPort == port }
        || startingPorts.values.contains(port))
  }

  func clearError(_ id: UUID) {
    ruleErrors[id] = nil
  }

  func start(_ rule: TunnelRule) async {
    guard isConnected, let connection else {
      errorKey = "remote.error.notConnected"
      return
    }
    guard !isInUse(rule.id) else { return }
    guard activeStates.count + startingIDs.count < Self.maxActivePerSession else {
      ruleErrors[rule.id] = "tunnels.error.limit"
      return
    }
    let revision = generation
    startingPorts[rule.id] = rule.localPort
    defer {
      if revision == generation { startingPorts[rule.id] = nil }
    }
    clearError(rule.id)
    errorKey = nil
    do {
      let handle: LocalTunnel
      switch rule.mode {
      case .local:
        handle = try await connection.startLocalForward(
          localPort: rule.localPort, remoteHost: rule.remoteHost, remotePort: rule.remotePort)
      case .socks5:
        handle = try await connection.startSocks5Forward(localPort: rule.localPort)
      }
      guard isConnected, revision == generation else {
        handle.stop()
        return
      }
      let state = ActiveTunnelState(boundPort: handle.boundPort(), stats: handle.stats())
      guard state.isActive else {
        handle.stop()
        ruleErrors[rule.id] = "tunnels.error.stopped"
        return
      }
      handles[rule.id] = handle
      activeStates[rule.id] = state
    } catch {
      if revision == generation {
        ruleErrors[rule.id] =
          remoteCode(error) == .alreadyExists
          ? "tunnels.error.portInUse" : remoteErrorKey(error)
      }
    }
  }

  func stop(_ ruleID: UUID) {
    clearError(ruleID)
    handles.removeValue(forKey: ruleID)?.stop()
    activeStates.removeValue(forKey: ruleID)
  }

  func stopAll() {
    generation += 1
    for handle in handles.values { handle.stop() }
    handles.removeAll()
    activeStates.removeAll()
    startingPorts.removeAll()
    ruleErrors.removeAll()
  }

  func refreshStats() {
    var stopped: [UUID] = []
    for (id, handle) in handles {
      let stats = handle.stats()
      if !stats.isActive {
        stopped.append(id)
      } else {
        activeStates[id] = ActiveTunnelState(
          boundPort: handle.boundPort(), stats: stats, previous: activeStates[id])
      }
    }
    for id in stopped {
      handles.removeValue(forKey: id)?.stop()
      activeStates.removeValue(forKey: id)
      ruleErrors[id] = "tunnels.error.stopped"
    }
  }
}

#if os(macOS)
  extension WorkspaceState {
    func tunnelInOtherSession(_ id: UUID, excluding current: TunnelSessionModel) -> Bool {
      tabs.contains { tab in
        guard let other = session(for: tab.id)?.tunnels, other !== current else { return false }
        return other.isInUse(id)
      }
    }

    func usesTunnelPort(_ port: UInt16) -> Bool {
      port != 0 && tabs.contains { session(for: $0.id)?.tunnels?.usesPort(port) == true }
    }
  }
#endif
