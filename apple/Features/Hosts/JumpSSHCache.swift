#if os(macOS)
  import Foundation

  // Separate from the configuration store and its exports. Never serialize a
  // session, a credential, an API response or the terminal screen.
  struct JumpSSHCache {
    struct Endpoint: Codable, Equatable {
      let id: UUID
      let hostname: String
      let port: Int
      let username: String
      let method: HostAuthMethod
      let agentFingerprint: String?

      @MainActor init(_ host: StoredHost, options: HostConnectionOptions) {
        id = host.id
        hostname = host.hostname.lowercased()
        port = host.port
        username = host.username
        method = host.authMethod
        agentFingerprint = options.agentFingerprint
      }
    }

    struct Row: Codable {
      let id: UUID
      let entry: JumpSSHMenu.Entry

      func asset() throws -> JumpAsset {
        let item = JumpAsset(
          id: id, name: entry.name, address: entry.address, account: "",
          group: entry.group, menuEntry: entry)
        guard item.valid else { throw HostLibraryError.invalidHost }
        return item
      }
    }

    struct Login: Codable {
      let entry: JumpSSHMenu.Entry
      let username: String
    }

    struct Snapshot: Codable {
      let version: Int
      let endpoints: [Endpoint]
      let updated: Date?
      let rows: [Row]
      let missing: [Row]
      let folds: [String]
      let logins: [Login]
    }

    let directory: URL
    private let sizeLimit = 16 * 1024 * 1024

    init(storeURL: URL) {
      directory = storeURL.appendingPathExtension("ssh-assets")
    }

    func file(_ id: UUID) -> URL {
      directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    func read(_ id: UUID) throws -> Snapshot? {
      let url = file(id)
      guard FileManager.default.fileExists(atPath: url.path) else { return nil }
      let info = try url.resourceValues(forKeys: [
        .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey,
      ])
      guard info.isRegularFile == true, info.isSymbolicLink != true,
        let size = info.fileSize, size <= sizeLimit
      else { throw HostLibraryError.invalidHost }
      let data = try Data(contentsOf: url)
      let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
      guard snapshot.version == 1, snapshot.rows.count <= 5000,
        snapshot.missing.count <= 5000, snapshot.logins.count <= 5000,
        snapshot.updated != nil || (snapshot.rows.isEmpty && snapshot.missing.isEmpty),
        Set((snapshot.rows + snapshot.missing).map(\.id)).count == snapshot.rows.count
          + snapshot.missing.count
      else { throw HostLibraryError.invalidHost }
      return snapshot
    }

    func write(_ snapshot: Snapshot, for id: UUID) throws {
      let data = try JSONEncoder().encode(snapshot)
      guard data.count <= sizeLimit else { throw HostLibraryError.invalidHost }
      var folder = directory
      let manager = FileManager.default
      try manager.createDirectory(
        at: folder, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try folder.setResourceValues(values)
      let url = file(id)
      try data.write(to: url, options: .atomic)
      try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func remove(_ id: UUID) throws {
      let url = file(id)
      if FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
      }
    }
  }
#endif
