#if os(macOS)
  import Foundation
  import Observation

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
    // Keep SSH menu snapshots separate from API grants. Menu rows have no UUID
    // or account metadata and must never clear an API conflict or denial.
    private struct MenuListing {
      let gateway: ConnectionTarget
      let entries: [JumpAsset]
      let missing: [JumpAsset]
      let updated: Date
      let byAddress: [String: [JumpAsset]]

      init(gateway: ConnectionTarget, entries: [JumpAsset], previous: [JumpAsset], updated: Date) {
        self.gateway = gateway
        self.entries = entries
        self.updated = updated
        let index = Dictionary(grouping: entries) { $0.address.lowercased() }
        byAddress = index
        var seen = Set(index.keys)
        var removed: [JumpAsset] = []
        for row in previous where seen.insert(row.address.lowercased()).inserted {
          removed.append(row)
          if removed.count == 5000 { break }
        }
        missing = removed
      }
    }
    private var menus: [UUID: MenuListing] = [:]
    @ObservationIgnored private let cache: JumpSSHCache?
    @ObservationIgnored private var bindings: [UUID: [JumpSSHCache.Endpoint]] = [:]
    @ObservationIgnored private var savedRows: [UUID: [JumpAsset]] = [:]
    private(set) var cacheErrors = Set<UUID>()
    private var saveAssets: Bool { defaults.object(forKey: "jump.saveAssets") as? Bool ?? true }
    private var saveLogins: Bool { defaults.object(forKey: "jump.saveLogins") as? Bool ?? true }

    func synchronize(hosts: [StoredHost], profiles: [UUID: HostConnectionOptions]) {
      let gateways = hosts.filter { profiles[$0.id]?.bastionMode == true }
      let active = Set(gateways.map(\.id))
      for id in Set(bindings.keys).subtracting(active) {
        clearOnline(id)
        bindings[id] = nil
        savedRows[id] = nil
      }
      guard !gateways.isEmpty else { return }
      let lookup = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      for host in gateways {
        let id = host.id
        guard let options = profiles[id] else { continue }
        savedRows[id] = options.assets
        let path = [id] + options.route
        let endpoints = path.compactMap { key in
          lookup[key].map { JumpSSHCache.Endpoint($0, options: profiles[key] ?? .init()) }
        }
        guard endpoints.count == path.count else {
          clearOnline(id)
          bindings[id] = nil
          continue
        }
        if let old = bindings[id] {
          if old != endpoints { clearOnline(id) }
          bindings[id] = endpoints
          continue
        }
        bindings[id] = endpoints
        guard let cache else { continue }
        do {
          guard let snapshot = try cache.read(id) else { continue }
          guard snapshot.endpoints == endpoints else { throw HostLibraryError.conflict }
          if saveAssets, let updated = snapshot.updated {
            let menu = try MenuListing(
              gateway: host.target, entries: snapshot.rows.map { try $0.asset() },
              previous: snapshot.missing.map { try $0.asset() }, updated: updated)
            menus[id] = menu
            sessionFolds[id] = Set(snapshot.folds).intersection(
              Set((menu.entries + menu.missing).flatMap { JumpAssetSection.paths($0.group) }))
          }
          if saveLogins {
            let local = Dictionary(grouping: options.assets) { $0.address.lowercased() }
            for record in snapshot.logins {
              let address = record.entry.address.lowercased()
              guard let rows = menus[id]?.byAddress[address] ?? local[address], rows.count == 1,
                let row = rows.first, row.menuEntry == record.entry,
                let direct = row.directLogin(record.username),
                direct.target(via: host.target) != nil,
                issue(for: row, host: host) == nil, logins[id]?[address] == nil
              else { continue }
              logins[id, default: [:]][address] = Login(
                gateway: host.target, route: options.route,
                entry: record.entry, username: record.username)
            }
          }
          invalidate(id)
          if !saveAssets && snapshot.updated != nil || !saveLogins && !snapshot.logins.isEmpty {
            persist(id)
          }
        } catch {
          clearOnline(id)
        }
      }
    }

    private func persist(_ id: UUID) {
      guard let cache, let endpoints = bindings[id] else { return }
      let menu = saveAssets ? menus[id] : nil
      let local = Set((savedRows[id] ?? []).filter(\.viaMenu).map { $0.address.lowercased() })
      let route = endpoints.dropFirst().map(\.id)
      let names: [JumpSSHCache.Login] =
        saveLogins
        ? (logins[id] ?? [:]).compactMap { address, login in
          guard login.route == route,
            menu != nil || local.contains(address)
          else { return nil }
          return .init(entry: login.entry, username: login.username)
        } : []
      guard menu != nil || !names.isEmpty else {
        removeCache(id)
        return
      }
      func encode(_ rows: [JumpAsset]) -> [JumpSSHCache.Row] {
        rows.compactMap { item in item.menuEntry.map { .init(id: item.id, entry: $0) } }
      }
      var folds = sessionFolds[id] ?? []
      if let menu, !folds.isEmpty {
        folds.formIntersection(
          (menu.entries + menu.missing).flatMap { JumpAssetSection.paths($0.group) })
      }
      let snapshot = JumpSSHCache.Snapshot(
        version: 1, endpoints: endpoints, updated: menu?.updated,
        rows: encode(menu?.entries ?? []), missing: encode(menu?.missing ?? []),
        folds: menu == nil ? [] : Array(folds), logins: names)
      do {
        try cache.write(snapshot, for: id)
        cacheErrors.remove(id)
      } catch {
        try? cache.remove(id)
        cacheErrors.insert(id)
      }
    }

    private func removeCache(_ id: UUID) {
      do {
        try cache?.remove(id)
        cacheErrors.remove(id)
      } catch {
        cacheErrors.insert(id)
      }
    }

    func applyCachePreferences() {
      if !saveLogins { logins.removeAll() }
      for id in bindings.keys { persist(id) }
    }

    func clearSSHCache() {
      for id in bindings.keys {
        menus[id] = nil
        logins[id] = nil
        sessionFolds[id] = nil
        if latest[id]?.viaMenu == true { latest[id] = nil }
        ephemeral[id] = ephemeral[id]?.filter { !$0.value.0.viaMenu }
        invalidate(id)
        removeCache(id)
      }
    }

    private func menu(for host: StoredHost) -> MenuListing? {
      guard let menu = menus[host.id], menu.gateway.hasSameIdentity(as: host.target) else {
        return nil
      }
      return menu
    }

    func lastRefresh(for host: StoredHost) -> Date? { menu(for: host)?.updated }

    func needsRefresh(for host: StoredHost, minutes: Int, now: Date = Date()) -> Bool {
      guard let last = lastRefresh(for: host) else { return true }
      return last > now || now.timeIntervalSince(last) >= Double(minutes) * 60
    }

    func refreshMenu(_ entries: [JumpSSHMenu.Entry], for host: StoredHost) throws {
      guard entries.count <= 5000 else { throw HostLibraryError.invalidHost }
      let old = menu(for: host)
      let previous = (old?.entries ?? []) + (old?.missing ?? [])
      let prior = Dictionary(grouping: previous) { $0.address.lowercased() }
      var reused = Set<UUID>()
      let rows = try entries.map { entry in
        let matches = prior[entry.address.lowercased()]
        let id: UUID
        if matches?.count == 1, let first = matches?.first, first.menuEntry == entry,
          reused.insert(first.id).inserted
        {
          id = first.id
        } else {
          id = UUID()
        }
        return try JumpSSHCache.Row(id: id, entry: entry).asset()
      }
      let updated = MenuListing(
        gateway: host.target, entries: rows, previous: previous, updated: Date())
      menus[host.id] = updated
      logins[host.id] = logins[host.id]?.filter { address, login in
        let matches = updated.byAddress[address]
        return matches?.count == 1 && matches?.first?.menuEntry == login.entry
      }
      invalidate(host.id)
      if let last = latest[host.id], issue(for: last, host: host) != nil { latest[host.id] = nil }
      persist(host.id)
    }
    private var listings: [UUID: Listing] = [:]
    // Only validated usernames are retained. Keep the original
    // menu row for editing, favorites and history. Never serialize a probe.
    private struct Login {
      let gateway: ConnectionTarget
      let route: [UUID]
      let entry: JumpSSHMenu.Entry
      let username: String
    }
    private var logins: [UUID: [String: Login]] = [:]

    func cacheLogin(_ username: String, for item: JumpAsset, host: StoredHost, route: [UUID]) {
      guard let entry = item.menuEntry, issue(for: item, host: host) == nil,
        let direct = item.directLogin(username), direct.target(via: host.target) != nil,
        issue(for: direct, host: host) == nil
      else { return }
      if !cacheErrors.contains(host.id),
        cachedLogin(for: item, host: host, route: route) == username
      {
        return
      }
      logins[host.id, default: [:]][item.address.lowercased()] = Login(
        gateway: host.target, route: route, entry: entry, username: username)
      persist(host.id)
    }

    func cachedLogin(for item: JumpAsset, host: StoredHost, route: [UUID]) -> String? {
      guard let login = logins[host.id]?[item.address.lowercased()],
        login.gateway.hasSameIdentity(as: host.target), login.route == route,
        login.entry == item.menuEntry, issue(for: item, host: host) == nil,
        let direct = item.directLogin(login.username), issue(for: direct, host: host) == nil
      else { return nil }
      return login.username
    }

    func forgetLogin(for item: JumpAsset, gateway: UUID, matching username: String? = nil) {
      let address = item.address.lowercased()
      guard let login = logins[gateway]?[address], login.entry == item.menuEntry,
        username == nil || username == login.username
      else { return }
      logins[gateway]?[address] = nil
      persist(gateway)
    }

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
      if menus[host.id] != nil { persist(host.id) }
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
      let address = item.address.lowercased()
      if let menu = menu(for: host) {
        guard let matches = menu.byAddress[address] else { return "jms.notListed" }
        guard matches.count == 1 else { return "jms.ambiguous" }
        if let entry = item.menuEntry, entry != matches[0].menuEntry { return "jms.changed" }
      }
      guard let list = listing(for: host) else { return nil }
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
      logins[host.id]?[item.address.lowercased()] = nil
      persist(host.id)
      listings[host.id]?.accounts[item.id] = nil
      listings[host.id]?.denied[item.id] = key
      invalidate(host.id)
    }
    private let defaults: UserDefaults
    private var saved: [String: String]
    private static let recentKey = "jump.lastSavedAsset.v1"
    init(defaults: UserDefaults, cache: JumpSSHCache? = nil) {
      self.cache = cache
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
      logins[host.id] = nil
      persist(host.id)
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
      logins[host.id]?[item.address.lowercased()] = nil
      persist(host.id)
      listings[host.id]?.accounts[item.id] = accounts
      listings[host.id]?.denied[item.id] = nil
      invalidate(host.id)
      if let last = latest[host.id], issue(for: last, host: host) != nil { latest[host.id] = nil }
    }
    func clearAPI(_ id: UUID) {
      listings[id] = nil
      if latest[id]?.viaMenu == false { latest[id] = nil }
      ephemeral[id] = ephemeral[id]?.filter { $0.value.0.viaMenu }
      invalidate(id)
    }
    func clearOnline(_ id: UUID) {
      removeCache(id)
      logins[id] = nil
      menus[id] = nil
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
      // An explicit save takes precedence over the ephemeral menu row, even
      // when the user just supplied its SSH login for the first time.
      let addresses = Set(updated.map { $0.address.lowercased() })
      if let last = latest[id], last.viaMenu, addresses.contains(last.address.lowercased()) {
        latest[id] = nil
      }
      for address in addresses { ephemeral[id]?["@" + address] = nil }
      let current = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
      for item in previous
      where current[item.id]?.matches(item) != true || current[item.id]?.remoteID != item.remoteID {
        logins[id]?[item.address.lowercased()] = nil
        history[key]?[item.id.uuidString] = nil
        visits[id]?[item.account + "@" + item.address.lowercased()] = nil
        if saved[key] == item.id.uuidString { forgetRecent(id) }
      }
      persist(id)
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
      if let menu = menu(for: host) {
        let known = Set(result.filter(\.valid).map { $0.address.lowercased() })
        result.removeAll { !$0.valid && menu.byAddress[$0.address.lowercased()] != nil }
        result.append(
          contentsOf: (menu.entries + menu.missing).filter {
            !known.contains($0.address.lowercased())
          })
      }
      if let recent = recent(for: host, options: options),
        let index = result.firstIndex(where: { $0.matches(recent) })
      {
        let row = result.remove(at: index)
        result.insert(row, at: 0)
      }
      return result
    }
  }
#endif
