import Foundation
import SSHCoreBridge
import SwiftData

enum HostEnvironmentBadge: String, CaseIterable, Codable, Identifiable, Sendable {
  case production
  case staging
  case testing
  case development

  var id: String { rawValue }
  var titleKey: String { "host.env.\(rawValue)" }
  var shortKey: String { "host.env.\(rawValue).short" }
}

struct JumpAsset: Codable, Equatable, Sendable, Identifiable {
  var id = UUID()
  var name: String
  var address: String
  var account: String
  var group = ""
  // The managed label can differ from the actual SSH login.
  var accountName: String?
  var remoteID: UUID?
  var note: String?
  var favorite: Bool?
  var pinned: Bool?
  // Original SSH menu identity is independent of the user's alias and grouping.
  var menuEntry: JumpSSHMenu.Entry?
  var viaMenu: Bool { menuEntry != nil && account.isEmpty }
  func directLogin(_ username: String) -> Self? {
    guard viaMenu, JumpLoginProbe.valid(username) else { return nil }
    var direct = self
    direct.account = username
    direct.menuEntry = nil
    return direct.valid ? direct : nil
  }
  private var validLogin: Bool {
    if let entry = menuEntry {
      return account.isEmpty && remoteID == nil && entry.address == address && !entry.name.isEmpty
        && HostDraft.validLabel(entry.name, limit: 256)
        && HostDraft.validLabel(entry.group, limit: 256)
    }
    return HostDraft.validUsername(account) && !account.contains("@")
      && !account.contains(where: \.isWhitespace)
  }
  var searchableText: String {
    [title, address, account, accountName ?? "", group, note ?? ""].joined(separator: "\n")
  }
  var title: String { name.isEmpty ? address : name }
  func accountLabel(_ format: String) -> String {
    JumpAccount(username: account, name: accountName).label(format)
  }
  func matches(_ other: Self) -> Bool {
    account == other.account && address.caseInsensitiveCompare(other.address) == .orderedSame
  }
  func matches(search: String) -> Bool {
    let fields = [name, address, account, accountName ?? "", group, note ?? ""]
    return search.split(whereSeparator: \.isWhitespace).allSatisfy { term in
      fields.contains { $0.localizedStandardContains(String(term)) }
    }
  }
  var valid: Bool {
    HostDraft.validHostname(address) && HostDraft.validLabel(address, limit: 253)
      && validLogin
      && HostDraft.validLabel(account, limit: 256) && HostDraft.validLabel(name, limit: 256)
      && HostDraft.validLabel(group, limit: 256)
      && HostDraft.validLabel(accountName ?? "", limit: 256)
      && HostDraft.validLabel(note ?? "", limit: 256)
  }
  func target(via gateway: ConnectionTarget) -> ConnectionTarget? {
    guard valid, !gateway.username.isEmpty, gateway.username.filter({ $0 == "@" }).count <= 1 else {
      return nil
    }
    var target = gateway
    target.displayName = title
    if viaMenu { return target }
    target.username = "\(gateway.username)@\(account)@\(address)"
    return HostDraft.validUsername(target.username) ? target : nil
  }
}

struct HostConnectionOptions: Codable, Equatable, Sendable {
  var filesOnly = false
  var jumpHostID: UUID?
  var additionalJumps: [UUID] = []
  var route: [UUID] { (jumpHostID.map { [$0] } ?? []) + additionalJumps }
  var keepaliveSeconds = 15
  var assets: [JumpAsset] = []
  var allowInteractive = false
  var agentFingerprint: String?
  var bastionMode = false
  var environmentBadge: HostEnvironmentBadge?

  init(
    filesOnly: Bool = false, jumpHostID: UUID? = nil, allowInteractive: Bool = false,
    agentFingerprint: String? = nil, bastionMode: Bool = false,
    environmentBadge: HostEnvironmentBadge? = nil
  ) {
    self.filesOnly = filesOnly
    self.jumpHostID = jumpHostID
    self.allowInteractive = allowInteractive
    self.agentFingerprint = agentFingerprint
    self.bastionMode = bastionMode
    self.environmentBadge = environmentBadge
  }

  private enum CodingKeys: String, CodingKey {
    case additionalJumps, keepaliveSeconds, assets
    case filesOnly, jumpHostID, allowInteractive, agentFingerprint, bastionMode, environmentBadge
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    filesOnly = try container.decodeIfPresent(Bool.self, forKey: .filesOnly) ?? false
    jumpHostID = try container.decodeIfPresent(UUID.self, forKey: .jumpHostID)
    additionalJumps = try container.decodeIfPresent([UUID].self, forKey: .additionalJumps) ?? []
    keepaliveSeconds = try container.decodeIfPresent(Int.self, forKey: .keepaliveSeconds) ?? 15
    assets = try container.decodeIfPresent([JumpAsset].self, forKey: .assets) ?? []
    allowInteractive = try container.decodeIfPresent(Bool.self, forKey: .allowInteractive) ?? false
    agentFingerprint = try container.decodeIfPresent(String.self, forKey: .agentFingerprint)
    bastionMode = try container.decodeIfPresent(Bool.self, forKey: .bastionMode) ?? false
    environmentBadge = try container.decodeIfPresent(
      HostEnvironmentBadge.self, forKey: .environmentBadge)
  }

  func sameSession(as other: Self) -> Bool {
    var a = self
    var b = other
    a.assets = []
    b.assets = []
    return a == b
  }
  var isAdvanced: Bool { self != Self() }
  var hasAdvancedConnectionSettings: Bool {
    filesOnly || jumpHostID != nil || allowInteractive || agentFingerprint != nil || bastionMode
      || keepaliveSeconds != 15
  }
  func validate(gatewayLogin: String? = nil) throws {
    guard [0, 15, 30, 60, 120].contains(keepaliveSeconds),
      additionalJumps.isEmpty || jumpHostID != nil,
      Set(route).count == route.count,
      assets.isEmpty || (bastionMode && (gatewayLogin ?? "").filter { $0 == "@" }.count <= 1),
      assets.allSatisfy(\.valid),
      Set(assets.map(\.id)).count == assets.count
    else { throw HostLibraryError.invalidHost }
    if let fingerprint = agentFingerprint {
      let suffix = fingerprint.dropFirst(7)
      guard fingerprint.hasPrefix("SHA256:"), suffix.utf8.count == 43,
        suffix.utf8.allSatisfy({
          (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 43
            || $0 == 47
        })
      else { throw HostLibraryError.invalidHost }
    }
  }
}

@Model final class StoredHostConnectionOptions {
  var hostID: UUID
  var data: Data
  init(hostID: UUID, value: HostConnectionOptions) throws {
    self.hostID = hostID
    data = try JSONEncoder().encode(value)
  }
}

enum HostSchemaV4: VersionedSchema {
  static var versionIdentifier: Schema.Version { .init(4, 0, 0) }
  static var models: [any PersistentModel.Type] {
    HostSchemaV3.models + [StoredHostConnectionOptions.self]
  }
}

extension HostLibrary {
  func storeAgentAuthorization(_ data: Data, for id: UUID) {
    cleanupDefaults.set(data, forKey: "ssh.agent.directory.\(id.uuidString)")
  }
  func agentAccess(for id: UUID, socketPath: String) throws -> AgentSocketAccess {
    guard let bookmark = cleanupDefaults.data(forKey: "ssh.agent.directory.\(id.uuidString)")
    else { throw HostLibraryError.credential }
    return try AgentSocketAccess(bookmark: bookmark, socketPath: socketPath)
  }
  func setAgentSocket(_ path: String, for id: UUID) {
    cleanupDefaults.set(path, forKey: "ssh.agent.socket.\(id.uuidString)")
  }
  func agentSocket(for id: UUID) -> String {
    cleanupDefaults.string(forKey: "ssh.agent.socket.\(id.uuidString)") ?? ""
  }
  func authentication(for host: StoredHost) async throws -> AuthenticationRequest? {
    switch host.authMethod {
    case .password, .ed25519: return try await credential(for: host)?.request
    case .keyboardInteractive: return .keyboardInteractive
    case .agent:
      #if os(macOS)
        let path = agentSocket(for: host.id)
        guard path.hasPrefix("/"),
          let fingerprint = connectionOptions(for: host.id).agentFingerprint
        else { return nil }
        guard (try? agentAccess(for: host.id, socketPath: path)) != nil else { return nil }
        return .agent(socketPath: path, fingerprint: fingerprint)
      #else
        throw HostLibraryError.credential
      #endif
    }
  }
  func connectionOptions(for id: UUID) -> HostConnectionOptions {
    connectionProfiles[id] ?? HostConnectionOptions()
  }

  func setConnectionOptions(_ value: HostConnectionOptions, for id: UUID) throws {
    try value.validate()
    let rows = try context.fetch(
      FetchDescriptor<StoredHostConnectionOptions>(
        predicate: #Predicate { $0.hostID == id }))
    guard rows.count <= 1 else { throw HostLibraryError.unavailable }
    if let row = rows.first {
      row.data = try JSONEncoder().encode(value)
    } else if value.isAdvanced {
      context.insert(try StoredHostConnectionOptions(hostID: id, value: value))
    }
  }
}
