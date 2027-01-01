#if os(macOS)
  import Foundation
  import Observation

  // The API token never leaves the asset sheet. Only a directory for this app session
  // and the IDs of explicitly saved, successfully used assets survive closing it.
  @MainActor @Observable
  final class JumpAssetDirectory {
    struct Listing {
      let gateway: ConnectionTarget
      let origin: String
      let assets: [PermittedAsset]
      let ambiguous: Set<String>
      let byAddress: [String: UUID]
      var denied: [UUID: String] = [:]
      var accounts: [UUID: [JumpAccount]] = [:]
      init(gateway: ConnectionTarget, origin: String, assets: [PermittedAsset]) {
        self.gateway = gateway
        self.origin = origin
        self.assets = assets
        var seen = Set<String>()
        var conflicts = Set<String>()
        for asset in assets {
          let address = asset.address.lowercased()
          if !seen.insert(address).inserted { conflicts.insert(address) }
        }
        ambiguous = conflicts
        byAddress = Dictionary(
          assets.map { ($0.address.lowercased(), $0.id) }, uniquingKeysWith: { a, _ in a })
      }
    }
    private var listings: [UUID: Listing] = [:]
    private struct FileVisit {
      let route: [UUID]
      let remoteID: UUID?
      let path: String?
    }
    @ObservationIgnored private var visits: [UUID: [String: FileVisit]] = [:]
    func usedDirectory(
      for asset: JumpAsset, host: StoredHost, options: HostConnectionOptions, path: String?
    ) {
      let key = asset.account + "@" + asset.address.lowercased()
      let safe = path.flatMap { $0.hasPrefix("/") && $0.utf8.count <= 4096 && $0 != "." ? $0 : nil }
      if visits[host.id, default: [:]].count >= 100, visits[host.id]?[key] == nil {
        visits[host.id] = nil
      }
      visits[host.id, default: [:]][key] = FileVisit(
        route: options.route, remoteID: asset.remoteID, path: safe)
    }
    func lastDirectory(for asset: JumpAsset, host: StoredHost, options: HostConnectionOptions) -> (
      used: Bool, path: String?
    ) {
      let key = asset.account + "@" + asset.address.lowercased()
      guard let visit = visits[host.id]?[key], visit.remoteID == asset.remoteID,
        visit.route == options.route
      else { return (false, nil) }
      return (true, visit.path)
    }
    func clearPaths() { visits.removeAll() }
    private var localFolds: [String: [String]]
    private var sessionFolds: [UUID: Set<String>] = [:]
    private static let foldKey = "jump.collapsed.v1"
    func collapsed(for id: UUID) -> Set<String> {
      Set(localFolds[id.uuidString] ?? []).union(sessionFolds[id] ?? [])
    }
    func toggleGroup(_ group: String, host: StoredHost, saved: [JumpAsset]) {
      var folds = collapsed(for: host.id)
      if !folds.insert(group).inserted { folds.remove(group) }
      let local = Set(saved.flatMap { JumpAssetSection.paths($0.group) })
      localFolds[host.id.uuidString] = Array(folds.intersection(local))
      sessionFolds[host.id] = folds.subtracting(local)
      defaults.set(localFolds, forKey: Self.foldKey)
    }
    private var latest: [UUID: JumpAsset] = [:]
    private var history: [String: [String: Date]]
    private var ephemeral: [UUID: [String: (JumpAsset, Date)]] = [:]
    private static let historyKey = "jump.assetHistory.v1"
    private struct Index {
      let revision: Int64
      let local: [JumpAsset]
      let rows: [JumpAsset]
      let text: [String]
      var query = ""
      var matches: [Int] = []
    }
    @ObservationIgnored private var indices: [UUID: Index] = [:]
    private var versions: [UUID: Int] = [:]
    private func invalidate(_ id: UUID) {
      indices[id] = nil
      versions[id, default: 0] += 1
    }
    func issue(for item: JumpAsset, host: StoredHost) -> String? {
      guard let list = listing(for: host) else { return nil }
      let address = item.address.lowercased()
      if list.ambiguous.contains(address) { return "jms.ambiguous" }
      guard let id = list.byAddress[address] else { return "jms.notListed" }
      if let original = item.remoteID, original != id { return "jms.changed" }
      if let denial = list.denied[id] { return denial }
      guard !item.account.isEmpty, let accounts = list.accounts[id] else { return nil }
      guard let account = accounts.first(where: { $0.username == item.account }) else {
        return "jms.accountGone"
      }
      return account.ambiguous ? "jms.accountConflict" : nil
    }
    func deny(_ key: String, item: PermittedAsset, host: StoredHost, origin: String) {
      guard let list = listing(for: host), list.origin == origin,
        list.byAddress[item.address.lowercased()] == item.id
      else { return }
      listings[host.id]?.accounts[item.id] = nil
      listings[host.id]?.denied[item.id] = key
      invalidate(host.id)
    }
    private let defaults: UserDefaults
    private var saved: [String: String]
    private static let recentKey = "jump.lastSavedAsset.v1"
    init(defaults: UserDefaults) {
      self.defaults = defaults
      localFolds = defaults.dictionary(forKey: Self.foldKey) as? [String: [String]] ?? [:]
      history = defaults.dictionary(forKey: Self.historyKey) as? [String: [String: Date]] ?? [:]
      saved = defaults.dictionary(forKey: Self.recentKey) as? [String: String] ?? [:]
    }
    func listing(for host: StoredHost) -> Listing? {
      guard let listing = listings[host.id], listing.gateway.hasSameIdentity(as: host.target) else {
        return nil
      }
      return listing
    }
    struct ChangeCount: Equatable {
      var added = 0
      var changed = 0
      var removed = 0
    }
    @discardableResult
    func refresh(_ assets: [PermittedAsset], origin: String, for host: StoredHost) -> ChangeCount {
      let old = listing(for: host)
      var previous = Dictionary(
        (old?.origin == origin ? old?.assets ?? [] : []).map { ($0.id, $0) },
        uniquingKeysWith: { a, _ in a })
      var changes = ChangeCount()
      for item in assets {
        guard let prior = previous.removeValue(forKey: item.id) else {
          changes.added += 1
          continue
        }
        if prior.name != item.name || prior.groups != item.groups || prior.address != item.address {
          changes.changed += 1
        }
      }
      changes.removed = previous.count
      // A matching asset list does not prove account grants stayed unchanged.
      if let old, old.origin == origin, changes == ChangeCount(), old.accounts.isEmpty,
        old.denied.isEmpty, ephemeral[host.id] == nil
      {
        return changes
      }
      listings[host.id] = Listing(gateway: host.target, origin: origin, assets: assets)
      latest[host.id] = nil
      ephemeral[host.id] = nil
      invalidate(host.id)
      return changes
    }
    func setAccounts(
      _ accounts: [JumpAccount], for item: PermittedAsset, gateway host: StoredHost, origin: String
    ) {
      guard let listing = listing(for: host), listing.origin == origin,
        listing.byAddress[item.address.lowercased()] == item.id,
        !listing.ambiguous.contains(item.address.lowercased())
      else { return }
      listings[host.id]?.accounts[item.id] = accounts
      listings[host.id]?.denied[item.id] = nil
      invalidate(host.id)
      if let last = latest[host.id], issue(for: last, host: host) != nil { latest[host.id] = nil }
    }
    func clearOnline(_ id: UUID) {
      listings[id] = nil
      sessionFolds[id] = nil
      visits[id] = nil
      ephemeral[id] = nil
      invalidate(id)
      latest[id] = nil
    }
    func forget(_ id: UUID) {
      clearOnline(id)
      localFolds[id.uuidString] = nil
      defaults.set(localFolds, forKey: Self.foldKey)
      history[id.uuidString] = nil
      defaults.set(history, forKey: Self.historyKey)
      forgetRecent(id)
    }
    func forgetRecent(_ id: UUID) {
      latest[id] = nil
      invalidate(id)
      if saved.removeValue(forKey: id.uuidString) != nil {
        defaults.set(saved, forKey: Self.recentKey)
      }
    }
    func prune(_ id: UUID, previous: [JumpAsset], updated: [JumpAsset]) {
      invalidate(id)
      let key = id.uuidString
      let current = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
      for item in previous
      where current[item.id]?.matches(item) != true || current[item.id]?.remoteID != item.remoteID {
        history[key]?[item.id.uuidString] = nil
        visits[id]?[item.account + "@" + item.address.lowercased()] = nil
        if saved[key] == item.id.uuidString { forgetRecent(id) }
      }
      defaults.set(history, forKey: Self.historyKey)
    }

    func recentItems(for host: StoredHost, options: HostConnectionOptions) -> [(
      asset: JumpAsset, date: Date
    )] {
      guard options.bastionMode else { return [] }
      let key = host.id.uuidString
      var result: [(asset: JumpAsset, date: Date)] = []
      for asset in options.assets {
        let stamp =
          history[key]?[asset.id.uuidString]
          ?? (saved[key] == asset.id.uuidString ? host.lastConnectedAt : nil)
        if let stamp, issue(for: asset, host: host) == nil { result.append((asset, stamp)) }
      }
      if let temporary = ephemeral[host.id] {
        for (asset, date) in temporary.values
        where issue(for: asset, host: host) == nil
          && !options.assets.contains(where: { $0.matches(asset) })
        { result.append((asset, date)) }
      }
      return result.sorted { $0.date > $1.date }
    }
    func remember(_ asset: JumpAsset, for host: StoredHost, options: HostConnectionOptions) {
      guard options.bastionMode, asset.target(via: host.target) != nil,
        issue(for: asset, host: host) == nil
      else { return }
      forgetRecent(host.id)
      if let local = options.assets.first(where: { $0.matches(asset) }) {
        let key = host.id.uuidString
        history[key, default: [:]][local.id.uuidString] = Date()
        if let entries = history[key], entries.count > 30 {
          history[key] = Dictionary(
            uniqueKeysWithValues: entries.sorted { $0.value > $1.value }.prefix(30).map {
              ($0.key, $0.value)
            })
        }
        defaults.set(history, forKey: Self.historyKey)
        saved[host.id.uuidString] = local.id.uuidString
        defaults.set(saved, forKey: Self.recentKey)
      } else {
        latest[host.id] = asset
        let login = asset.account + "@" + asset.address.lowercased()
        ephemeral[host.id, default: [:]][login] = (asset, Date())
        if let items = ephemeral[host.id], items.count > 30,
          let first = items.min(by: { $0.value.1 < $1.value.1 })
        {
          ephemeral[host.id]?[first.key] = nil
        }
      }
    }
    func savedRecent(for host: StoredHost, options: HostConnectionOptions) -> JumpAsset? {
      guard let savedID = saved[host.id.uuidString] else { return nil }
      return options.assets.first(where: { $0.id.uuidString == savedID })
    }
    func recent(for host: StoredHost, options: HostConnectionOptions) -> JumpAsset? {
      guard options.bastionMode else { return nil }
      let value = latest[host.id] ?? savedRecent(for: host, options: options)
      guard let value, issue(for: value, host: host) == nil
      else { return nil }
      return value
    }

    // An online row without a resolved account must open the account chooser.
    func rows(for host: StoredHost, options: HostConnectionOptions, search: String = "")
      -> [JumpAsset]
    {
      guard options.bastionMode else { return [] }
      let id = host.id
      _ = versions[id]
      if indices[id]?.revision != host.syncRevision || indices[id]?.local != options.assets {
        let rows = merged(for: host, options: options)
        indices[id] = Index(
          revision: host.syncRevision, local: options.assets, rows: rows,
          text: rows.map {
            $0.searchableText.folding(
              options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
              locale: .current)
          })
      }
      guard var index = indices[id] else { return [] }
      let query = search.trimmingCharacters(in: .whitespacesAndNewlines).folding(
        options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
      if query.isEmpty { return index.rows }
      if query != index.query {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let candidates =
          !index.query.isEmpty && query.hasPrefix(index.query)
          ? index.matches : Array(index.text.indices)
        index.matches = candidates.filter { i in terms.allSatisfy { index.text[i].contains($0) } }
        index.query = query
        indices[id] = index
      }
      return index.matches.map { index.rows[$0] }
    }
    private func merged(for host: StoredHost, options: HostConnectionOptions) -> [JumpAsset] {
      var result = options.assets
      if let listing = listing(for: host) {
        let local = Dictionary(grouping: options.assets, by: { $0.address.lowercased() })
        for item in listing.assets {
          let address = item.address.lowercased()
          let known = listing.accounts[item.id] ?? []
          let group = item.groups.first ?? ""
          if known.isEmpty || listing.ambiguous.contains(address) {
            if local[address] == nil || listing.ambiguous.contains(address) {
              result.append(
                JumpAsset(
                  id: item.id, name: item.name, address: item.address, account: "", group: group))
            }
            continue
          }
          for login in known
          where local[address]?.contains(where: { $0.account == login.username }) != true {
            result.append(
              JumpAsset(
                id: item.id, name: item.name, address: item.address, account: login.username,
                group: group, accountName: login.name, remoteID: item.id))
          }
        }
      }
      if let recent = recent(for: host, options: options) {
        if let index = result.firstIndex(where: { $0.matches(recent) }) { result.remove(at: index) }
        result.insert(recent, at: 0)
      }
      return result
    }
  }
#endif
