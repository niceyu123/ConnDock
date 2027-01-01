import Foundation
import Observation
import SwiftData

enum HostLibraryError: Error {
  case invalidHost, invalidGroup, duplicateGroup, conflict, notFound, busy, unavailable, credential,
    jumpCredential, jumpInUse
  var localizationKey: String {
    switch self {
    case .invalidHost: "storage.error.invalidHost"
    case .invalidGroup: "storage.error.invalidGroup"
    case .duplicateGroup: "storage.error.duplicateGroup"
    case .conflict: "storage.error.conflict"
    case .notFound: "storage.error.notFound"
    case .busy: "storage.error.busy"
    case .unavailable: "storage.error.unavailable"
    case .credential: "storage.error.credential"
    case .jumpInUse: "storage.error.jumpInUse"
    case .jumpCredential: "ssh.error.jumpCredential"
    }
  }
}

@MainActor @Observable
final class HostLibrary {
  let jumpDirectory: JumpAssetDirectory
  private(set) var duplicateTitles = Set<String>()
  private(set) var hosts: [StoredHost] = []
  private(set) var groups: [StoredHostGroup] = []
  private(set) var hostTags: [UUID: [String]] = [:]
  private(set) var connectionProfiles: [UUID: HostConnectionOptions] = [:]
  private(set) var isBusy = false
  private(set) var cleanupPending = false
  private(set) var refreshErrorKey: String?
  @ObservationIgnored private let container: ModelContainer
  @ObservationIgnored let context: ModelContext
  @ObservationIgnored private let vault: any CredentialStorage
  @ObservationIgnored let cleanupDefaults: UserDefaults
  @ObservationIgnored private var pendingConnections: [UUID: Date] = [:]
  @ObservationIgnored var onHostConfigurationChanged: (() -> Void)?
  @ObservationIgnored private let cleanupKey = "credentials.pendingDeletion.v1"

  init(
    storeURL: URL? = nil, memoryOnly: Bool = false,
    vault: any CredentialStorage = KeychainCredentialStorage(),
    cleanupDefaults: UserDefaults = .standard
  ) throws {
    self.vault = vault
    self.cleanupDefaults = cleanupDefaults
    let schema = Schema(versionedSchema: HostSchemaV5.self)
    let configuration: ModelConfiguration
    if memoryOnly {
      jumpDirectory = JumpAssetDirectory(defaults: cleanupDefaults)
      configuration = ModelConfiguration(
        schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
    } else {
      let url: URL
      if let storeURL {
        url = storeURL
      } else {
        let directory = try FileManager.default.url(
          for: .applicationSupportDirectory, in: .userDomainMask,
          appropriateFor: nil, create: true
        ).appendingPathComponent("SSHClient", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("Hosts-v1.store")
      }
      jumpDirectory = JumpAssetDirectory(
        defaults: cleanupDefaults, cache: JumpSSHCache(storeURL: url))
      configuration = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
    }
    container = try ModelContainer(
      for: schema, migrationPlan: HostMigrationPlan.self, configurations: [configuration])
    context = ModelContext(container)
    context.autosaveEnabled = false
    try reload()
    cleanupPending = !(cleanupDefaults.stringArray(forKey: cleanupKey) ?? []).isEmpty
  }

  // Cache only searchable metadata, rebuilt on the first query after a store change.
  @ObservationIgnored private var searchFields: [UUID: [String]]?

  private func reload() throws {
    searchFields = nil
    var profiles: [UUID: HostConnectionOptions] = [:]
    for row in try context.fetch(FetchDescriptor<StoredHostConnectionOptions>()) {
      let value = try JSONDecoder().decode(HostConnectionOptions.self, from: row.data)
      try value.validate()
      guard profiles.updateValue(value, forKey: row.hostID) == nil else {
        throw HostLibraryError.unavailable
      }
    }
    connectionProfiles = profiles
    hostTags = [:]
    for row in try context.fetch(FetchDescriptor<StoredHostLabels>()) {
      guard hostTags.updateValue(row.labels, forKey: row.hostID) == nil else {
        throw HostLibraryError.unavailable
      }
    }
    hosts = try context.fetch(FetchDescriptor<StoredHost>()).filter { $0.deletedAt == nil }
      .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    jumpDirectory.synchronize(hosts: hosts, profiles: profiles)
    var seen = Set<String>()
    duplicateTitles = Set(
      hosts.compactMap { host in
        let title = host.title.lowercased()
        return seen.insert(title).inserted ? nil : title
      })
    groups = try context.fetch(FetchDescriptor<StoredHostGroup>()).filter { $0.deletedAt == nil }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  func commit() throws {
    do {
      try context.save()
    } catch {
      context.rollback()
      try? reload()
      throw HostLibraryError.unavailable
    }
    // A successful commit must not be treated as rolled back if only the
    // following UI refresh fails; its Keychain reference is already durable.
    do {
      try reload()
      refreshErrorKey = nil
    } catch { refreshErrorKey = "storage.error.unavailable" }
  }

  func setTags(_ tags: [String], for id: UUID) throws {
    let rows = try context.fetch(
      FetchDescriptor<StoredHostLabels>(predicate: #Predicate { $0.hostID == id }))
    guard rows.count <= 1 else { throw HostLibraryError.unavailable }
    if let row = rows.first {
      row.labels = tags
    } else if !tags.isEmpty {
      context.insert(StoredHostLabels(hostID: id, labels: tags))
    }
  }
  func refresh() throws {
    try reload()
    refreshErrorKey = nil
  }

  func beginConfigurationOperation() throws {
    guard !isBusy else { throw HostLibraryError.busy }
    isBusy = true
  }
  func endConfigurationOperation() {
    isBusy = false
    do { try flushConnections() } catch { refreshErrorKey = "storage.error.unavailable" }
  }

  func isJumpHost(_ id: UUID) -> Bool {
    hosts.contains {
      $0.id != id && $0.deletedAt == nil && connectionProfiles[$0.id]?.route.contains(id) == true
    }
  }

  func updateAssets(_ assets: [JumpAsset], for host: StoredHost, revision: Int64) throws {
    try beginConfigurationOperation()
    defer { endConfigurationOperation() }
    guard self.host(host.id) === host, host.syncRevision == revision else {
      throw HostLibraryError.conflict
    }
    var options = connectionOptions(for: host.id)
    let previous = options.assets
    options.assets = assets
    try options.validate(gatewayLogin: host.username)
    do {
      try setConnectionOptions(options, for: host.id)
      host.syncRevision += 1
      host.updatedAt = Date()
      try commit()
      jumpDirectory.prune(host.id, previous: previous, updated: assets)
    } catch {
      context.rollback()
      throw error
    }
  }

  private func clearAgentPreferences(_ id: UUID) {
    cleanupDefaults.removeObject(forKey: "ssh.agent.directory.\(id.uuidString)")
    cleanupDefaults.removeObject(forKey: "ssh.agent.socket.\(id.uuidString)")
  }

  func host(_ id: UUID) -> StoredHost? { hosts.first { $0.id == id } }
  func tags(for id: UUID) -> [String] { hostTags[id] ?? [] }

  func matching(search: String = "", favoritesOnly: Bool = false, recentOnly: Bool = false)
    -> [StoredHost]
  {
    let terms = search.split(whereSeparator: \.isWhitespace).map(String.init)
    if terms.isEmpty && !favoritesOnly && !recentOnly { return hosts }
    if !terms.isEmpty, searchFields == nil {
      let names = Dictionary(
        groups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
      var index: [UUID: [String]] = [:]
      index.reserveCapacity(hosts.count)
      for host in hosts {
        let group = host.groupID.flatMap { names[$0] } ?? ""
        let endpoint = "\(host.username)@\(host.hostname):\(host.port)"
        index[host.id] = [host.title, endpoint, group] + tags(for: host.id) + [host.notes]
      }
      searchFields = index
    }
    let result = hosts.filter { host in
      guard !favoritesOnly || host.favorite, !recentOnly || host.lastConnectedAt != nil else {
        return false
      }
      guard !terms.isEmpty else { return true }
      guard let fields = searchFields?[host.id] else { return false }
      return terms.allSatisfy { term in fields.contains { $0.localizedStandardContains(term) } }
    }
    return recentOnly
      ? result.sorted {
        ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast)
      } : result
  }

  private func validate(_ draft: HostDraft) throws {
    guard HostDraft.validHostname(draft.hostname), draft.port > 0,
      HostDraft.validUsername(draft.username),
      draft.notes.count <= 4096
    else { throw HostLibraryError.invalidHost }
    if let groupID = draft.groupID, !groups.contains(where: { $0.id == groupID }) {
      throw HostLibraryError.invalidGroup
    }
  }

  func saveHost(
    _ input: HostDraft, credential: SavedCredential? = nil,
    rememberCredential: Bool = false
  ) async throws -> StoredHost {
    try beginConfigurationOperation()
    defer { endConfigurationOperation() }
    try Task.checkCancellation()
    var draft = input
    draft.hostname = draft.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
    draft.username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
    guard HostDraft.validLabel(draft.displayName, limit: 256) else {
      throw HostLibraryError.invalidHost
    }
    draft.displayName = draft.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    try validate(draft)
    if let options = draft.connectionOptions {
      try options.validate(gatewayLogin: draft.username)
      for jumpID in options.route {
        if let id = draft.id, isJumpHost(id) { throw HostLibraryError.jumpInUse }
        guard jumpID != draft.id, let jump = host(jumpID),
          connectionOptions(for: jump.id).jumpHostID == nil
        else {
          throw HostLibraryError.invalidHost
        }
      }
    }
    let tags = try draft.tags.map { try HostTags.normalized($0) }
    let existing = draft.id.flatMap(host)
    if draft.id != nil && existing == nil { throw HostLibraryError.notFound }
    if let existing, draft.revision != existing.syncRevision { throw HostLibraryError.conflict }
    if let credential, credential.authMethod != draft.authMethod {
      throw HostLibraryError.credential
    }
    let leavingAgent = existing?.authMethod == .agent && draft.authMethod != .agent
    let oldReference = existing?.credentialRef
    let identityUnchanged =
      existing.map {
        $0.hostname.lowercased() == draft.hostname.lowercased()
          && $0.port == Int(draft.port) && $0.username == draft.username
          && $0.authMethod == draft.authMethod
      } ?? false
    var newReference = rememberCredential && identityUnchanged ? oldReference : nil
    var createdReference: String?
    if rememberCredential, let credential {
      let reference = UUID().uuidString
      do {
        try await vault.store(credential, reference: reference)
        try Task.checkCancellation()
      } catch {
        // A vault can report failure after it has already written the new item.
        await retire(reference)
        if Task.isCancelled || error is CancellationError { throw CancellationError() }
        throw HostLibraryError.credential
      }
      newReference = reference
      createdReference = reference
    }
    let row =
      existing
      ?? StoredHost(
        displayName: draft.displayName, hostname: draft.hostname,
        port: Int(draft.port), username: draft.username, authMethod: draft.authMethod)
    if existing == nil { context.insert(row) }
    row.displayName = draft.displayName
    row.hostname = draft.hostname
    row.port = Int(draft.port)
    row.username = draft.username
    row.authMethodRaw = draft.authMethod.rawValue
    row.groupID = draft.groupID
    row.notes = draft.notes
    row.favorite = draft.favorite
    row.credentialRef = newReference
    row.updatedAt = Date()
    if existing != nil { row.syncRevision += 1 }
    do {
      if let options = draft.connectionOptions { try setConnectionOptions(options, for: row.id) }
      if let tags { try setTags(tags, for: row.id) }
      try Task.checkCancellation()
      try commit()
    } catch {
      context.rollback()
      if let createdReference { await retire(createdReference) }
      throw error
    }
    if !identityUnchanged || !connectionOptions(for: row.id).bastionMode {
      jumpDirectory.forget(row.id)
    }
    if leavingAgent { clearAgentPreferences(row.id) }
    onHostConfigurationChanged?()
    if let oldReference, oldReference != newReference { await retire(oldReference) }
    return row
  }

  func credential(for host: StoredHost, allowsUserInteraction: Bool = true) async throws
    -> SavedCredential?
  {
    guard let reference = host.credentialRef else { return nil }
    let identity = host.target
    do {
      let value: SavedCredential?
      if allowsUserInteraction {
        value = try await vault.load(reference: reference)
      } else {
        value = try await vault.loadForAutomation(reference: reference)
      }
      guard host.deletedAt == nil, host.credentialRef == reference,
        host.target.hasSameIdentity(as: identity)
      else {
        throw HostLibraryError.conflict
      }
      guard value == nil || value?.authMethod == host.authMethod else {
        throw HostLibraryError.credential
      }
      return value
    } catch let error as HostLibraryError { throw error } catch {
      throw HostLibraryError.credential
    }
  }

  func deleteHost(_ id: UUID) async throws {
    guard !isBusy else { throw HostLibraryError.busy }
    guard let row = host(id) else { throw HostLibraryError.notFound }
    guard !isJumpHost(id) else { throw HostLibraryError.jumpInUse }
    isBusy = true
    defer { endConfigurationOperation() }
    let reference = row.credentialRef
    row.deletedAt = Date()
    row.updatedAt = Date()
    row.syncRevision += 1
    row.credentialRef = nil
    do {
      try setTags([], for: row.id)
      for options in try context.fetch(FetchDescriptor<StoredHostConnectionOptions>())
      where options.hostID == id {
        context.delete(options)
      }
      try commit()
    } catch {
      context.rollback()
      throw error
    }
    jumpDirectory.forget(id)
    clearAgentPreferences(id)
    onHostConfigurationChanged?()
    if let reference { await retire(reference) }
  }

  func toggleFavorite(_ id: UUID) throws {
    guard !isBusy else { throw HostLibraryError.busy }
    guard let row = host(id) else { throw HostLibraryError.notFound }
    row.favorite.toggle()
    row.updatedAt = Date()
    row.syncRevision += 1
    try commit()
  }

  func moveHost(_ id: UUID, toGroup groupID: UUID?) throws {
    guard !isBusy else { throw HostLibraryError.busy }
    guard let row = host(id) else { throw HostLibraryError.notFound }
    if let groupID, !groups.contains(where: { $0.id == groupID }) {
      throw HostLibraryError.invalidGroup
    }
    guard row.groupID != groupID else { return }
    row.groupID = groupID
    row.updatedAt = Date()
    row.syncRevision += 1
    try commit()
  }

  func markConnected(_ id: UUID) throws {
    pendingConnections[id] = Date()
    if !isBusy { try flushConnections() }
  }

  private func flushConnections() throws {
    guard !pendingConnections.isEmpty else { return }
    for (id, date) in pendingConnections {
      guard let row = host(id), row.deletedAt == nil else { continue }
      row.lastConnectedAt = date
    }
    do {
      if context.hasChanges { try context.save() }
      pendingConnections.removeAll()
    } catch {
      context.rollback()
      try? reload()
      throw HostLibraryError.unavailable
    }
  }

  private func groupName(_ name: String, excluding id: UUID? = nil) throws -> String {
    guard HostDraft.validLabel(name, limit: 64) else { throw HostLibraryError.invalidGroup }
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw HostLibraryError.invalidGroup }
    guard
      !groups.contains(where: {
        $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
      })
    else { throw HostLibraryError.duplicateGroup }
    return name
  }

  @discardableResult
  func createGroup(name: String) throws -> StoredHostGroup {
    guard !isBusy else { throw HostLibraryError.busy }
    let row = StoredHostGroup(name: try groupName(name))
    context.insert(row)
    try commit()
    return row
  }

  func renameGroup(_ id: UUID, name: String, expectedRevision: Int64) throws {
    guard !isBusy else { throw HostLibraryError.busy }
    guard let row = groups.first(where: { $0.id == id }) else { throw HostLibraryError.notFound }
    guard row.syncRevision == expectedRevision else { throw HostLibraryError.conflict }
    row.name = try groupName(name, excluding: id)
    row.updatedAt = Date()
    row.syncRevision += 1
    try commit()
  }

  func deleteGroup(_ id: UUID) throws {
    guard !isBusy else { throw HostLibraryError.busy }
    guard let row = groups.first(where: { $0.id == id }) else { throw HostLibraryError.notFound }
    let members = hosts.filter { $0.groupID == id }
    for host in members {
      host.groupID = nil
      host.updatedAt = Date()
      host.syncRevision += 1
    }
    row.deletedAt = Date()
    row.updatedAt = Date()
    row.syncRevision += 1
    try commit()
  }

  private var pendingDeletions: Set<String> {
    get { Set(cleanupDefaults.stringArray(forKey: cleanupKey) ?? []) }
    set {
      cleanupDefaults.set(Array(newValue), forKey: cleanupKey)
      cleanupPending = !newValue.isEmpty
    }
  }

  func retire(_ reference: String) async {
    pendingDeletions.insert(reference)
    do {
      try await vault.delete(reference: reference)
      // Other retirements can start while this deletion is suspended.
      pendingDeletions.remove(reference)
    } catch { cleanupPending = !pendingDeletions.isEmpty }
  }

  func retryCredentialCleanup() async {
    guard !isBusy else { return }
    isBusy = true
    defer { endConfigurationOperation() }
    pendingDeletions.subtract(hosts.compactMap(\.credentialRef))
    for reference in pendingDeletions { await retire(reference) }
  }

  /// Stage new Keychain items first, then commit all local metadata together.
  /// Existing hosts/credentials are never overwritten. New IDs cannot inherit MCP approvals.
  func importConfiguration(_ snapshot: ConfigurationSnapshot) async throws
    -> ConfigurationImportReport
  {
    try snapshot.validate()
    try beginConfigurationOperation()
    defer { endConfigurationOperation() }
    var stagedReferences: [String] = []
    do {
      var report = ConfigurationImportReport()
      var mapping: [UUID: UUID] = [:]
      let sourceByID = Dictionary(
        uniqueKeysWithValues: snapshot.hosts.map { ($0.id, $0.configuration) })
      var endpoints: [BackupHostConfiguration.Endpoint: UUID] = [:]
      var routes: [UUID: (auth: HostAuthMethod, jump: UUID?)] = [:]
      for host in hosts {
        let key = BackupHostConfiguration.Endpoint(
          host.hostname, port: host.port, username: host.username)
        if endpoints[key] == nil { endpoints[key] = host.id }
        routes[host.id] = (host.authMethod, connectionOptions(for: host.id).jumpHostID)
      }
      var newHosts: [(ConfigurationSnapshot.Host, StoredHost)] = []
      for item in snapshot.hosts {
        let value = item.configuration
        // Endpoint identity is deliberately independent of aliases and credentials.
        if let duplicate = endpoints[value.endpoint] {
          mapping[item.id] = duplicate
          report.skippedHosts += 1
        } else {
          let row = StoredHost(
            displayName: value.displayName, hostname: value.hostname, port: value.port,
            username: value.username, authMethod: value.authMethod,
            notes: value.notes, favorite: value.favorite)
          row.sortIndex = value.sortIndex
          mapping[item.id] = row.id
          endpoints[value.endpoint] = row.id
          routes[row.id] = (row.authMethod, value.connectionOptions?.jumpHostID)
          newHosts.append((item, row))
        }
      }
      for (item, _) in newHosts {
        for jumpID in item.configuration.connectionOptions?.route ?? [] {
          // Neither local nor intra-archive duplicates may introduce an extra hop.
          guard let mappedID = mapping[jumpID], let route = routes[mappedID],
            route.jump == nil, route.auth == sourceByID[jumpID]?.authMethod
          else { throw ConfigurationArchiveError.route }
        }
      }
      var groupMapping: [UUID: UUID] = [:]
      var newGroups: [StoredHostGroup] = []
      let locale = Locale.current
      var byName = Dictionary(
        groups.map { ($0.name.folding(options: .caseInsensitive, locale: locale), $0) },
        uniquingKeysWith: { first, _ in first })
      for item in snapshot.groups {
        let key = item.configuration.name.folding(options: .caseInsensitive, locale: locale)
        if let existing = byName[key] {
          groupMapping[item.id] = existing.id
        } else {
          let row = StoredHostGroup(name: item.configuration.name)
          row.sortIndex = item.configuration.sortIndex
          groupMapping[item.id] = row.id
          byName[key] = row
          newGroups.append(row)
        }
      }
      for (item, row) in newHosts {
        try Task.checkCancellation()
        if let credential = item.credential {
          let reference = UUID().uuidString
          // Also retire the attempted reference if a vault reports a failure after writing.
          stagedReferences.append(reference)
          do { try await vault.store(credential, reference: reference) } catch {
            throw HostLibraryError.credential
          }
          row.credentialRef = reference
          report.importedCredentials += 1
        }
      }
      try Task.checkCancellation()
      for row in newGroups { context.insert(row) }
      for (item, row) in newHosts {
        context.insert(row)
        row.groupID = item.configuration.groupID.flatMap { groupMapping[$0] }
        var options = item.configuration.connectionOptions ?? HostConnectionOptions()
        let mapped = try options.route.map { id in
          guard let newID = mapping[id], newID != row.id else {
            throw ConfigurationArchiveError.route
          }
          return newID
        }
        guard Set(mapped).count == mapped.count else { throw ConfigurationArchiveError.route }
        options.jumpHostID = mapped.first
        options.additionalJumps = Array(mapped.dropFirst())
        // Imported rows have fresh IDs. No existing option or label row can belong to them.
        try options.validate()
        if options.isAdvanced {
          context.insert(try StoredHostConnectionOptions(hostID: row.id, value: options))
        }
        let tags = try HostTags.normalized(item.configuration.tags ?? [])
        if !tags.isEmpty { context.insert(StoredHostLabels(hostID: row.id, labels: tags)) }
      }
      try commit()
      report.importedHosts = newHosts.count
      report.importedGroups = newGroups.count
      return report
    } catch {
      context.rollback()
      for reference in stagedReferences { await retire(reference) }
      throw error
    }
  }
}
