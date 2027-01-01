import Foundation

/// This payload exists only in memory and inside the authenticated ciphertext.
/// Never write its encoded representation to a file, database, log.
struct ConfigurationSnapshot: Codable, Sendable {
  struct Host: Codable, Sendable {
    let id: UUID
    var configuration: BackupHostConfiguration
    var credential: SavedCredential?
  }
  struct Group: Codable, Sendable {
    let id: UUID
    let configuration: BackupGroupConfiguration
  }
  var version = 1
  var groups: [Group]
  var hosts: [Host]

  var credentialCount: Int { hosts.filter { $0.credential != nil }.count }

  func validate() throws {
    guard
      version
        == (hosts.contains { $0.configuration.connectionOptions?.additionalJumps.isEmpty == false }
          ? 2 : 1)
    else { throw ConfigurationArchiveError.version }
    guard hosts.count <= 1000, groups.count <= 256 else { throw ConfigurationArchiveError.limit }
    let hostIDs = Set(hosts.map(\.id))
    let groupIDs = Set(groups.map(\.id))
    guard hostIDs.count == hosts.count, groupIDs.count == groups.count else {
      throw ConfigurationArchiveError.invalid
    }
    let hostsByID = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
    for group in groups {
      let name = group.configuration.name
      guard !name.isEmpty,
        name == name.trimmingCharacters(in: .whitespacesAndNewlines),
        HostDraft.validLabel(name, limit: 64)
      else { throw ConfigurationArchiveError.invalid }
    }
    for host in hosts {
      let value = host.configuration
      try value.validate()
      guard value.hostname == value.hostname.trimmingCharacters(in: .whitespacesAndNewlines),
        value.username == value.username.trimmingCharacters(in: .whitespacesAndNewlines),
        value.groupID.map({ groupIDs.contains($0) }) ?? true
      else { throw ConfigurationArchiveError.invalid }
      if let credential = host.credential {
        guard credential.authMethod == value.authMethod else {
          throw ConfigurationArchiveError.invalid
        }
        switch credential {
        case .password(let password):
          guard password.utf8.count <= 64 * 1024 else { throw ConfigurationArchiveError.limit }
        case .ed25519(let key, let passphrase):
          guard key.utf8.count <= 1024 * 1024, (passphrase?.utf8.count ?? 0) <= 64 * 1024 else {
            throw ConfigurationArchiveError.limit
          }
        }
      }
      for jumpID in value.connectionOptions?.route ?? [] {
        guard jumpID != host.id, let jump = hostsByID[jumpID],
          jump.configuration.connectionOptions?.jumpHostID == nil
        else { throw ConfigurationArchiveError.route }
      }
    }
  }

  func encoded() throws -> Data {
    try validate()
    var result = try JSONEncoder().encode(self)
    guard result.count <= ConfigurationArchiveCryptor.maximumPlaintextBytes else {
      result.resetBytes(in: result.indices)
      throw ConfigurationArchiveError.limit
    }
    return result
  }

  static func decode(_ data: Data) throws -> Self {
    guard data.count <= ConfigurationArchiveCryptor.maximumPlaintextBytes else {
      throw ConfigurationArchiveError.limit
    }
    do {
      let result = try JSONDecoder().decode(Self.self, from: data)
      try result.validate()
      return result
    } catch let error as ConfigurationArchiveError { throw error } catch {
      throw ConfigurationArchiveError.invalid
    }
  }

  @MainActor
  static func capture(from library: HostLibrary) async throws -> Self {
    guard library.hosts.count <= 1000, library.groups.count <= 256 else {
      throw ConfigurationArchiveError.limit
    }
    try library.beginConfigurationOperation()
    defer { library.endConfigurationOperation() }
    var hosts: [Host] = []
    for row in library.hosts {
      try Task.checkCancellation()
      var configuration = BackupHostConfiguration(row)
      configuration.tags = library.tags(for: row.id)
      configuration.connectionOptions = library.connectionOptions(for: row.id)
      let credential = try await library.credential(for: row)
      try Task.checkCancellation()
      guard row.credentialRef == nil || credential != nil else { throw HostLibraryError.credential }
      hosts.append(Host(id: row.id, configuration: configuration, credential: credential))
    }
    let result = Self(
      version: hosts.contains {
        $0.configuration.connectionOptions?.additionalJumps.isEmpty == false
      } ? 2 : 1,
      groups: library.groups.map {
        Group(
          id: $0.id, configuration: BackupGroupConfiguration(name: $0.name, sortIndex: $0.sortIndex)
        )
      }, hosts: hosts)
    try result.validate()
    return result
  }
}

struct ConfigurationImportReport {
  var importedHosts = 0
  var importedGroups = 0
  var importedCredentials = 0
  var skippedHosts = 0
}

struct BackupHostConfiguration: Codable, Equatable, Sendable {
  var displayName: String
  var hostname: String
  var port: Int
  var username: String
  var authMethod: HostAuthMethod
  var groupID: UUID?
  var notes: String
  var favorite: Bool
  var sortIndex: Int
  var tags: [String]? = nil
  var connectionOptions: HostConnectionOptions? = nil

  struct Endpoint: Hashable, Sendable {
    let host: String
    let port: Int
    let username: String

    init(_ hostname: String, port: Int, username: String) {
      host = hostname.folding(options: .caseInsensitive, locale: nil)
      self.port = port
      self.username = username
    }
  }

  var endpoint: Endpoint { Endpoint(hostname, port: port, username: username) }

  @MainActor init(_ host: StoredHost) {
    displayName = host.displayName
    hostname = host.hostname
    port = host.port
    username = host.username
    authMethod = host.authMethod
    groupID = host.groupID
    notes = host.notes
    favorite = host.favorite
    sortIndex = host.sortIndex
  }

  func validate() throws {
    guard HostDraft.validHostname(hostname), HostDraft.validUsername(username),
      (1...65535).contains(port), HostDraft.validLabel(displayName, limit: 256), notes.count <= 4096
    else { throw ConfigurationArchiveError.invalid }
    if let tags { _ = try HostTags.normalized(tags) }
    try connectionOptions?.validate(gatewayLogin: username)
  }
}

struct BackupGroupConfiguration: Codable, Equatable, Sendable {
  var name: String
  var sortIndex: Int
}
