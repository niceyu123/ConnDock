import Foundation
import Observation
import SSHCoreBridge
import SwiftTerm

#if os(macOS)
  import AppKit
  import Network
#endif

public struct WorkspaceTab: Identifiable, Equatable {
  enum Page { case start, terminal, monitor }
  public let id: UUID
  public let ordinal: Int
  public var title: String?
  var isPinned = false
  var page: Page
  public var isWelcome: Bool { page == .start && title == nil }
  var isMonitor: Bool { page == .monitor }

  @MainActor func displayTitle(_ preferences: AppPreferences) -> String {
    if isMonitor { return preferences.text("monitor.overview") }
    if isWelcome { return preferences.text("terminal.start") }
    return title ?? "\(preferences.text("terminal.tab")) \(ordinal)"
  }

  public init(id: UUID, ordinal: Int, title: String? = nil) {
    self.id = id
    self.ordinal = ordinal
    self.title = title
    page = ordinal == 0 ? .start : .terminal
  }
}

enum WorkspaceTool: String, Identifiable {
  case files, monitor
  var id: String { rawValue }
}

@MainActor @Observable
public final class WorkspaceState {
  let commandLibrary = CommandLibrary()
  public private(set) var tabs: [WorkspaceTab]
  private var overviewReturnTabID: UUID?
  @ObservationIgnored private var recentTabs: [UUID] = []
  var editorOpensNewTab = false
  #if os(macOS)
    var favoriteSelection: UUID?
    var zoomedPane: UUID?
    var overviewScope: Set<UUID>?
    var selectedMonitors = Set<UUID>()

    var isPaneZoomed: Bool {
      zoomedPane == selection && selectedSplit != nil
    }

    func togglePaneZoom(_ id: UUID) {
      guard selectedSplit?.contains(id) == true else { return }
      let restore = zoomedPane == id
      activateTerminal(id)
      zoomedPane = restore ? nil : id
    }
  #endif
  private(set) var selectionRevision: UInt64 = 0
  public var selection: UUID {
    didSet {
      if selection != oldValue {
        selectionRevision &+= 1
        cancelMenus()
        recentTabs.removeAll { $0 == oldValue }
        if tabs.contains(where: { $0.id == oldValue }) { recentTabs.insert(oldValue, at: 0) }
        #if os(macOS)
          favoriteSelection = nil
          zoomedPane = nil
          if selectedTab?.isMonitor == true { overviewReturnTabID = oldValue }
          sessions[oldValue]?.pasteReview = nil
          if let old = sessions[oldValue], old.reconnectTask != nil { old.cancelReconnect() }
        #endif
        sessions[selection]?.hasUnreadOutput = false
        terminalFindRequest = nil
        #if os(macOS)
          draftRequest = nil
          commandToReveal = nil
          if let session = sessions[selection], let hostID = session.sourceHostID,
            let host = library?.host(hostID), session.matchesSource(host.target)
          {
            selectedHostID = hostID
            selectedAsset = session.directoryAsset
          }
        #endif
      }
    }
  }
  private(set) var terminalFindRequest: UUID?
  private(set) var terminalSplits: [TerminalSplit] = [] {
    didSet {
      #if os(macOS)
        zoomedPane = nil
      #endif
      for tab in visibleTerminalTabs { sessions[tab.id]?.hasUnreadOutput = false }
    }
  }
  struct AssetBrowser: Identifiable {
    let id: UUID
    var selection: UUID? = nil
  }
  var assetBrowser: AssetBrowser?
  var detailTab: AssetBrowser?
  public var showNewHost = false
  public var showQuickConnect = false
  var presentingEditor: Bool {
    showNewHost || showQuickConnect || showGroupEditor || showSSHConfigImport || assetBrowser != nil
      || detailTab != nil
  }

  var hasActiveModal: Bool {
    if loginChoice != nil || presentingEditor || trustPrompt != nil || authenticationPrompt != nil
      || operationErrorKey != nil
    {
      return true
    }
    #if os(macOS)
      return pendingBulkClose != nil || pendingSessionEnd != nil
        || selectedSession?.pasteReview != nil
    #else
      return false
    #endif
  }
  public var showSSHConfigImport = false
  public var searchFocused = false
  public var search = ""
  #if os(macOS)
    var hostFilter: HostFilter = .all
    var hostEnvironmentFilter: HostEnvironmentBadge?
    var collapsedGroupIDs: Set<UUID> = []
    var favoritesExpanded = true

    struct DraftRequest: Identifiable {
      let id = UUID()
      let sessionID: UUID
      let text: String
    }
    var draftRequest: DraftRequest?
    var commandToReveal: UUID?

    func requestDraft(_ text: String, for sessionID: UUID) {
      guard let session = selectedSession, session.id == sessionID, session.canSendInput,
        TerminalInput.command(text) != nil
      else { return }
      draftRequest = DraftRequest(sessionID: sessionID, text: text)
    }

    func chooseSnippet(_ item: SavedCommand, for sessionID: UUID) {
      guard let session = selectedSession, session.id == sessionID, session.canSendInput else {
        return
      }
      if item.canInsert {
        requestDraft(item.command, for: sessionID)
      } else {
        commandToReveal = item.id
      }
    }
  #endif
  var selectedHostID: UUID? {
    didSet { if oldValue != selectedHostID { selectedAsset = nil } }
  }
  var selectedAsset: JumpAsset?
  private(set) var menuErrors: [UUID: String] = [:]
  private(set) var menuRequests: [UUID: UUID] = [:]
  private var menuSessions: [UUID: TerminalSession] = [:]
  @ObservationIgnored private var menuTasks: [UUID: Task<Void, Never>] = [:]

  struct LoginChoice: Identifiable {
    let id: UUID
    let hostID: UUID
    let title: String
    let logins: [String]
    let choose: (String) -> Void
  }
  private(set) var loginChoice: LoginChoice?
  private(set) var discoveringLogin: UUID?
  private var pendingLoginAsset: JumpAsset?
  private var openingAsset: JumpAsset?
  private var pendingLoginFiles = false

  func assetProgress(for item: JumpAsset, host: StoredHost) -> String? {
    if discoveringLogin == host.id, pendingLoginAsset?.id == item.id {
      return "jms.discoveringLogin"
    }
    if openingHostID == host.id, openingAsset?.id == item.id { return "jms.preparing" }
    guard let session = selectedSession, session.sourceHostID == host.id,
      session.directoryAsset?.id == item.id, session.directoryAsset?.matches(item) == true
    else { return nil }
    return session.assetProgressKey
  }

  func cachedLogin(for item: JumpAsset, host: StoredHost) -> String? {
    guard sessionPreferences?.jumpAutoLogin != false, item.viaMenu, let library else { return nil }
    return library.jumpDirectory.cachedLogin(
      for: item, host: host, route: library.connectionOptions(for: host.id).route)
  }

  // A private SSH connection resolves only the requested row. It owns the
  // gateway PTY until closed. A separate direct login owns all asset services.
  private func discoverLogin(
    item: JumpAsset, host: StoredHost, authentication: AuthenticationRequest,
    options: HostConnectionOptions, newTab: Bool, withFiles: Bool,
    agentDirectory: URL?, replacingSessionID: UUID?, savedCredential: Bool
  ) throws {
    guard let library, networkAvailable, !sleeping, !isBackgrounded,
      let target = item.target(via: host.target)
    else { throw HostLibraryError.conflict }
    let id = host.id
    if let pending = discoveringLogin { cancelMenu(pending) }
    cancelMenu(id)
    let token = UUID()
    let version = host.syncRevision
    let tab = selectionRevision
    let epoch = applicationRevision
    let hops = options.route.map { library.host($0)?.syncRevision }
    let started = ContinuousClock.now
    discoveringLogin = id
    pendingLoginAsset = item
    pendingLoginFiles = withFiles
    menuRequests[id] = token
    menuErrors[id] = nil
    let current: @MainActor () -> Bool = { [weak self, weak host] in
      guard let self, let host else { return false }
      return self.menuRequests[id] == token && self.selectionRevision == tab
        && self.applicationRevision == epoch && !self.sleeping && self.networkAvailable
        && !self.isBackgrounded && self.sessionPreferences?.jumpAutoLogin != false
        && library.host(id) === host && host.syncRevision == version
        && host.target.hasSameIdentity(as: target) && library.connectionOptions(for: id) == options
        && hops == options.route.map { library.host($0)?.syncRevision }
        && library.jumpDirectory.issue(for: item, host: host) == nil
        && self.assetRows(for: host).contains(where: {
          $0.id == item.id && $0.menuEntry == item.menuEntry
        })
    }
    menuTasks[id] = Task { [weak self] in
      guard let self else { return }
      defer {
        if self.menuRequests[id] == token {
          self.menuTasks[id] = nil
          self.cancelMenu(id)
        }
      }
      do {
        guard current() else { throw HostLibraryError.conflict }
        let (results, reply) = AsyncStream<[String]>.makeStream()
        let session = try await self.prepareInlineTestSession(
          target: target, authentication: authentication, sourceHostID: id, options: options,
          agentDirectory: agentDirectory,
          onHostKey: { [weak self] in self?.enqueueTrust($0) },
          onAuthentication: { [weak self] in self?.queueAuthentication($0.id) },
          configure: { [weak self] session in
            guard let self, current() else { throw HostLibraryError.conflict }
            self.menuSessions[id] = session
            session.jumpAsset = item
            session.menuIsCurrent = current
            session.onLogins = { reply.yield($0) }
            session.onEnded = { [weak self] sessionID in
              self?.removeTrustPrompt(for: sessionID)
              reply.finish()
            }
          })
        var iterator = results.makeAsyncIterator()
        let candidates = await iterator.next()
        guard current(), !Task.isCancelled else { throw HostLibraryError.conflict }
        self.menuSessions[id] = nil
        guard let candidates, let first = candidates.first else {
          self.operationErrorKey =
            session.localErrorKey ?? session.failure?.localizationKey ?? "jms.loginFailed"
          return
        }
        let username: String
        if candidates.count == 1 {
          username = first
        } else {
          let (choices, choice) = AsyncStream<String>.makeStream()
          self.loginChoice = LoginChoice(
            id: token, hostID: id, title: item.title, logins: candidates,
            choose: {
              choice.yield($0)
              choice.finish()
            })
          var selected = choices.makeAsyncIterator()
          guard let chosen = await selected.next(), candidates.contains(chosen), current(),
            !Task.isCancelled
          else { return }
          self.loginChoice = nil
          username = chosen
        }
        guard !self.hasActiveModal else { throw HostLibraryError.conflict }
        try await self.connectPrepared(
          target: target, authentication: authentication, sourceHostID: id,
          testOnly: false, options: options, newTab: newTab, agentDirectory: agentDirectory,
          replacingSessionID: replacingSessionID, asset: item, withFiles: self.pendingLoginFiles,
          detectedLogin: username,
          discoveryMilliseconds: TerminalSession.elapsedMilliseconds(from: started),
          savedCredential: savedCredential)
      } catch {
        guard self.menuRequests[id] == token, !Task.isCancelled else { return }
        self.operationErrorKey = (error as? HostLibraryError)?.localizationKey ?? "jms.loginFailed"
      }
    }
  }

  func cancelMenu(_ id: UUID) {
    if discoveringLogin == id {
      discoveringLogin = nil
      pendingLoginAsset = nil
      pendingLoginFiles = false
    }
    if loginChoice?.hostID == id { loginChoice = nil }
    menuRequests[id] = nil
    backgroundMenus.remove(id)
    menuTasks.removeValue(forKey: id)?.cancel()
    menuSessions.removeValue(forKey: id)?.close()
  }

  private func cancelMenus() {
    for id in Array(menuRequests.keys) { cancelMenu(id) }
  }

  @ObservationIgnored private var autoRefreshAttempts: [UUID: Date] = [:]
  @ObservationIgnored private var backgroundMenus = Set<UUID>()
  @ObservationIgnored private var cacheRevision = 0

  func clearAssetCache() {
    cacheRevision += 1
    cancelMenus()
    menuErrors.removeAll()
    autoRefreshAttempts.removeAll()
    if selectedAsset?.viaMenu == true { selectedAsset = nil }
    library?.jumpDirectory.clearSSHCache()
  }

  func refreshMenuIfNeeded(for host: StoredHost, onExpansion: Bool = false) {
    guard let library, let preferences = sessionPreferences, preferences.jumpAutoRefresh,
      expandedGateways.contains(host.id), openingHostID == nil, !library.isBusy,
      menuRequests.isEmpty, !hasActiveModal, !sleeping, networkAvailable, !isBackgrounded,
      library.jumpDirectory.needsRefresh(for: host, minutes: preferences.jumpRefreshMinutes)
    else { return }
    // The first explicit expansion can ask for credentials. Restoring a window
    // or clearing the cache must never start a new discovery on its own.
    guard library.jumpDirectory.lastRefresh(for: host) != nil else {
      if onExpansion { refreshMenu(for: host) }
      return
    }
    guard workspaceIsActive, preferences.sidebarVisible, hostFilter == .all, search.isEmpty,
      menuErrors[host.id].map({
        [
          "jms.noAssets", "ssh.error.connectionLost", "ssh.error.timeout",
          "ssh.error.connectionFailed", "jms.transportLost",
        ].contains($0)
      }) ?? true,
      !sessions.values.contains(where: {
        $0.sourceHostID == host.id && $0.isActive && !$0.isConnected
      }),
      autoRefreshAttempts[host.id].map({
        Date().timeIntervalSince($0) >= Double(preferences.jumpRefreshMinutes * 60)
      }) ?? true
    else { return }
    let options = library.connectionOptions(for: host.id)
    for id in [host.id] + options.route {
      guard let row = library.host(id), row.authMethod.needsCredential, row.credentialRef != nil,
        (try? trustStore.fingerprint(host: row.hostname, port: row.target.port)) != nil
      else { return }
    }
    autoRefreshAttempts[host.id] = Date()
    refreshMenu(for: host, background: true)
  }

  func cancelBackgroundMenus() {
    for id in backgroundMenus { cancelMenu(id) }
  }

  func refreshMenu(for host: StoredHost, password: String? = nil, background: Bool = false) {
    let id = host.id
    guard menuRequests[id] == nil, let library, library.host(id) === host,
      !hasActiveModal, !isBackgrounded, !sleeping, networkAvailable,
      QuickConnectSpec.assetParts(host.username) == nil
    else { return }
    let options = library.connectionOptions(for: id)
    guard options.bastionMode, !options.filesOnly else { return }
    if background { backgroundMenus.insert(id) } else { autoRefreshAttempts[id] = nil }
    let hops = options.route.map { library.host($0)?.syncRevision }
    let token = UUID()
    let version = host.syncRevision
    let target = host.target
    let tab = selectionRevision
    let epoch = applicationRevision
    menuRequests[id] = token
    menuErrors[id] = nil
    let current: @MainActor () -> Bool = { [weak self, weak host] in
      guard let self, let host else { return false }
      return self.menuRequests[id] == token && self.selectionRevision == tab
        && self.applicationRevision == epoch && !self.sleeping && self.networkAvailable
        && !self.isBackgrounded
        && (!background
          || (self.sessionPreferences?.jumpAutoRefresh == true
            && self.expandedGateways.contains(id) && self.workspaceIsActive))
        && options.route.map({ library.host($0)?.syncRevision }) == hops
        && library.host(id) === host && host.syncRevision == version
        && host.target.hasSameIdentity(as: target) && library.connectionOptions(for: id) == options
    }
    let stopBackground: @MainActor () -> Void = { [weak self] in
      guard let self, self.menuRequests[id] == token else { return }
      self.cancelMenu(id)
      self.menuErrors[id] = "jms.refreshManually"
    }
    menuTasks[id] = Task { [weak self] in
      guard let self, current() else {
        self?.cancelMenuIfCurrent(id, token)
        return
      }
      defer {
        if self.menuRequests[id] == token || self.menuRequests[id] == nil {
          self.menuTasks[id] = nil
        }
      }
      do {
        let auth: AuthenticationRequest
        if background {
          guard let saved = try await library.credential(for: host, allowsUserInteraction: false)
          else {
            throw HostLibraryError.credential
          }
          auth = saved.request
        } else if let password, host.authMethod == .password, !password.isEmpty {
          auth = .password(password: password)
        } else if let saved = try await library.authentication(for: host) {
          auth = saved
        } else {
          throw HostLibraryError.credential
        }
        guard current() else { throw HostLibraryError.conflict }
        let session = try await self.prepareInlineTestSession(
          target: target, authentication: auth, sourceHostID: id, options: options,
          noninteractive: background,
          onHostKey: { [weak self] in
            if background { stopBackground() } else { self?.enqueueTrust($0) }
          },
          onAuthentication: { [weak self] in
            if background { stopBackground() } else { self?.queueAuthentication($0.id) }
          },
          configure: { [weak self] session in
            guard let self, current() else { throw HostLibraryError.conflict }
            self.menuSessions[id] = session
            session.menuIsCurrent = current
            session.onMenu = { [weak self] rows in
              guard let self, current() else { return }
              do {
                try library.jumpDirectory.refreshMenu(rows, for: host)
                self.menuErrors[id] = rows.isEmpty ? "jms.noAssets" : nil
              } catch { self.menuErrors[id] = "jms.menuFailed" }
              self.backgroundMenus.remove(id)
              self.menuRequests[id] = nil
              self.menuSessions[id] = nil
            }
            session.onEnded = { [weak self, weak session] sessionID in
              guard let self else { return }
              self.removeTrustPrompt(for: sessionID)
              guard self.menuRequests[id] == token else { return }
              self.menuErrors[id] =
                session?.localErrorKey ?? session?.failure?.localizationKey ?? "jms.menuFailed"
              self.menuSessions[id] = nil
              self.backgroundMenus.remove(id)
              self.menuRequests[id] = nil
            }
          })
        if !current() && session.isActive { session.close() }
      } catch {
        guard self.menuRequests[id] == token else { return }
        self.backgroundMenus.remove(id)
        self.menuErrors[id] =
          background
          ? "jms.refreshManually"
          : (error as? HostLibraryError) == .credential
            ? "jms.menuCredential"
            : (error as? HostLibraryError)?.localizationKey ?? "jms.menuFailed"
        self.menuRequests[id] = nil
      }
    }
  }
  private func cancelMenuIfCurrent(_ id: UUID, _ token: UUID) {
    if menuRequests[id] == token { cancelMenu(id) }
  }
  private static let expandedKey = "jump.expandedGateways.v1"
  var expandedGateways = Set<UUID>() {
    didSet {
      library?.cleanupDefaults.set(expandedGateways.map(\.uuidString), forKey: Self.expandedKey)
    }
  }
  private func restoreGatewayFolds() {
    guard let library else { return }
    expandedGateways = Set(
      (library.cleanupDefaults.stringArray(forKey: Self.expandedKey) ?? []).compactMap(
        UUID.init(uuidString:))
    ).intersection(library.hosts.map(\.id))
  }
  @ObservationIgnored weak var sessionPreferences: AppPreferences?
  struct RecentDestination {
    let host: StoredHost
    let asset: JumpAsset?
    let date: Date
  }
  func recentDestinations(search: String = "") -> [RecentDestination] {
    guard let library else { return [] }
    let hostMatches =
      search.isEmpty
      ? Set<UUID>() : Set(library.matching(search: search, recentOnly: true).map(\.id))
    var result: [RecentDestination] = []
    for host in library.matching(recentOnly: true) {
      let all = search.isEmpty || hostMatches.contains(host.id)
      let items = library.jumpDirectory.recentItems(
        for: host, options: library.connectionOptions(for: host.id))
      for (item, date) in items where all || item.matches(search: search) {
        result.append(.init(host: host, asset: item, date: date))
      }
      if all, let date = host.lastConnectedAt, lastAsset(for: host) == nil {
        result.append(.init(host: host, asset: nil, date: date))
      }
    }
    return result.sorted { $0.date > $1.date }
  }
  func toggleAsset(_ item: JumpAsset, host: StoredHost, pin: Bool) {
    guard let library, library.host(host.id) === host else { return }
    var assets = library.connectionOptions(for: host.id).assets
    if let i = assets.firstIndex(where: { $0.id == item.id && $0.matches(item) }) {
      if pin {
        assets[i].pinned = assets[i].pinned != true
      } else {
        assets[i].favorite = assets[i].favorite != true
      }
    } else {
      guard item.valid, library.jumpDirectory.issue(for: item, host: host) == nil,
        assetRows(for: host).contains(item)
      else {
        operationErrorKey = "jms.changed"
        return
      }
      var copy = item
      copy.id = UUID()
      if pin { copy.pinned = true } else { copy.favorite = true }
      assets.append(copy)
    }
    do { try library.updateAssets(assets, for: host, revision: host.syncRevision) } catch {
      operationErrorKey =
        (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
    }
  }
  var credentialAsset: (host: UUID, revision: Int64, asset: JumpAsset, withFiles: Bool)?
  func lastAsset(for host: StoredHost) -> JumpAsset? {
    guard let library else { return nil }
    return library.jumpDirectory.recent(for: host, options: library.connectionOptions(for: host.id))
  }
  func assetRows(for host: StoredHost, search: String = "") -> [JumpAsset] {
    guard let library else { return [] }
    return library.jumpDirectory.rows(
      for: host, options: library.connectionOptions(for: host.id), search: search)
  }
  func sidebarAssets(for host: StoredHost) -> [JumpAsset] {
    if hostFilter == .recent, let library {
      let rows = library.jumpDirectory.recentItems(
        for: host, options: library.connectionOptions(for: host.id))
      return rows.compactMap { search.isEmpty || $0.asset.matches(search: search) ? $0.asset : nil }
    }
    let rows = assetRows(for: host, search: search)
    return hostFilter == .favorites ? rows.filter { $0.favorite == true } : rows
  }
  func assetConnected(_ item: JumpAsset, host: StoredHost) -> Bool {
    guard
      let target = (cachedLogin(for: item, host: host).flatMap(item.directLogin) ?? item).target(
        via: host.target)
    else { return false }
    return sessions.values.contains {
      $0.sourceHostID == host.id && $0.target.hasSameIdentity(as: target) && $0.isConnected
        && $0.directoryAsset?.menuEntry == item.menuEntry
        && $0.assetStage != .rejected
    }
  }
  func openAsset(_ item: JumpAsset, host: StoredHost, newTab: Bool = false, withFiles: Bool = false)
    async
  {
    guard !hasActiveModal, let library, library.host(host.id) === host else { return }
    guard assetRows(for: host).contains(where: { $0.id == item.id && $0.matches(item) }) else {
      operationErrorKey = "jms.changed"
      return
    }
    guard item.valid else {
      assetBrowser = .init(id: host.id, selection: item.id)
      return
    }
    await connectSavedHost(host.id, newTab: newTab, asset: item, withFiles: withFiles)
  }
  var selectedGroupID: UUID?
  var newHostGroupID: UUID?
  var editingHostID: UUID?
  var editingGroupID: UUID?
  var showGroupEditor = false
  var requireCredentialInput = false
  var editorTestOnly = false
  var operationErrorKey: String?
  #if os(macOS)
    var saveReceipt: UUID?
  #endif
  var presentedTool: WorkspaceTool?
  private(set) var openingHostID: UUID?
  private(set) var library: HostLibrary?
  private(set) var libraryErrorKey: String?
  #if os(macOS)
    private(set) var mcp: MCPService?
    public func configureMCP(preferences: AppPreferences) {
      mcp?.configureUI(preferences: preferences)
    }
  #endif
  private(set) var trustPrompt: HostKeyChallenge?
  private(set) var isBackgrounded = false
  private var applicationRevision = 0
  var connectionLifecycleRevision: Int { applicationRevision }
  public func setApplicationBackgrounded(_ backgrounded: Bool) {
    guard isBackgrounded != backgrounded else { return }
    applicationRevision &+= 1
    isBackgrounded = backgrounded
    if backgrounded {
      terminalFindRequest = nil
      cancelMenus()
    }
    for session in ownedSessions {
      if backgrounded { session.enterBackground() } else { session.restoreForeground() }
    }
  }
  private var queuedTrust: [HostKeyChallenge] = []
  var reconnectTarget: ConnectionTarget?
  var reconnectOptions: HostConnectionOptions?
  private(set) var connectionRevision = 0
  private var sessions: [UUID: TerminalSession] = [:]
  private var ownedSessions: [TerminalSession] {
    sessions.values.flatMap { $0.chain } + menuSessions.values.flatMap { $0.chain }
  }
  private var authenticationOrder: [UUID] = []
  var authenticationPrompt: InteractiveChallenge? {
    authenticationOrder.compactMap { id in
      ownedSessions.first(where: { $0.id == id })?.authenticationChallenge
    }.first
  }
  func answerAuthentication(_ prompt: InteractiveChallenge, responses: [String]?) {
    guard let session = ownedSessions.first(where: { $0.id == prompt.sessionID }) else { return }
    session.respondAuthentication(prompt, responses: responses)
  }
  @ObservationIgnored private let trustStore: HostTrustStore
  @ObservationIgnored private var nextOrdinal = 1

  public init(trustDefaults: UserDefaults? = nil) {
    #if os(macOS)
      _ = TransferCache.startup
    #endif
    let isolated =
      ProcessInfo.processInfo.environment["CONNDOCK_UI_TESTING"] == "1"
      ? UserDefaults(suiteName: "ConnDock.UITesting") : nil
    trustStore = HostTrustStore(defaults: trustDefaults ?? isolated ?? .standard)
    let tab = WorkspaceTab(id: UUID(), ordinal: 0)
    tabs = [tab]
    selection = tab.id
    loadLibrary()
  }

  init(library: HostLibrary, trustDefaults: UserDefaults) {
    trustStore = HostTrustStore(defaults: trustDefaults)
    self.library = library
    #if os(macOS)
      mcp = MCPService(
        library: library, defaults: trustDefaults,
        executor: MCPRemoteExecutor(trustStore: trustStore), listens: false)
    #endif
    let tab = WorkspaceTab(id: UUID(), ordinal: 0)
    tabs = [tab]
    selection = tab.id
    restoreGatewayFolds()
  }

  func loadLibrary() {
    do {
      if ProcessInfo.processInfo.environment["CONNDOCK_UI_TESTING"] == "1" {
        let directory = try FileManager.default.url(
          for: .applicationSupportDirectory, in: .userDomainMask,
          appropriateFor: nil, create: true
        ).appendingPathComponent("ConnDock/UITesting", isDirectory: true)
        if ProcessInfo.processInfo.environment["CONNDOCK_RESET_PREFERENCES"] == "1",
          FileManager.default.fileExists(atPath: directory.path)
        {
          try FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let defaults = UserDefaults(suiteName: "ConnDock.UITesting") else {
          throw HostLibraryError.unavailable
        }
        library = try HostLibrary(
          storeURL: directory.appendingPathComponent("Hosts.store"),
          vault: KeychainCredentialStorage(service: "ConnDock.UITesting.Credentials.v1"),
          cleanupDefaults: defaults)
      } else {
        library = try HostLibrary()
      }
      libraryErrorKey = nil
      restoreGatewayFolds()
      #if os(macOS)
        if let library {
          let isolated =
            ProcessInfo.processInfo.environment["CONNDOCK_UI_TESTING"] == "1"
            ? UserDefaults(suiteName: "ConnDock.UITesting") : nil
          mcp = MCPService(
            library: library, defaults: isolated ?? .standard,
            executor: MCPRemoteExecutor(trustStore: trustStore))
        }
      #endif
    } catch { libraryErrorKey = "storage.error.unavailable" }
  }

  func togglePin(_ id: UUID) {
    guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
    var tab = tabs.remove(at: index)
    tab.isPinned.toggle()
    let boundary = tabs.firstIndex { !$0.isPinned } ?? tabs.endIndex
    tabs.insert(tab, at: boundary)
  }

  /// The strip previews the same order that a drop will commit. Neither
  /// previewing nor reordering changes the selected session or split panes.
  func tabOrder(moving id: UUID, to destination: UUID) -> [WorkspaceTab]? {
    guard id != destination, let source = tabs.firstIndex(where: { $0.id == id }),
      let target = tabs.firstIndex(where: { $0.id == destination })
    else { return nil }
    // A drag can reach the edge of the other group without changing pin state.
    let boundary = tabs.firstIndex { !$0.isPinned } ?? tabs.endIndex
    let newIndex = tabs[source].isPinned ? min(target, boundary - 1) : max(target, boundary)
    guard newIndex != source else { return nil }
    var order = tabs
    let moving = order.remove(at: source)
    order.insert(moving, at: newIndex)
    return order
  }

  func moveTab(_ id: UUID, to destination: UUID) -> Bool {
    guard let order = tabOrder(moving: id, to: destination) else { return false }
    tabs = order
    return true
  }

  public func addTerminal() {
    addTab(.terminal)
  }

  private func addTab(_ page: WorkspaceTab.Page) {
    var tab = WorkspaceTab(id: UUID(), ordinal: nextOrdinal)
    tab.page = page
    nextOrdinal += 1
    if page == .start {
      tabs.insert(tab, at: tabs.firstIndex { !$0.isPinned } ?? tabs.endIndex)
    } else {
      tabs.append(tab)
    }
    selection = tab.id
  }

  #if os(macOS)
    func showStart() {
      if let tab = tabs.first(where: \.isWelcome) {
        activateTerminal(tab.id)
      } else {
        addTab(.start)
      }
    }

    func showMonitorOverview() {
      if let tab = tabs.first(where: \.isMonitor) {
        activateTerminal(tab.id)
      } else {
        addTab(.monitor)
      }
    }

    var connectedTabs: [WorkspaceTab] {
      tabs.filter { tab in
        guard let session = sessions[tab.id] else { return false }
        return !session.isConnectionTest && session.isConnected
      }
    }
  #endif

  var selectedSplit: TerminalSplit? { terminalSplits.first { $0.contains(selection) } }

  var visibleTerminalTabs: [WorkspaceTab] {
    guard selectedTab?.isMonitor != true else { return [] }
    #if os(macOS)
      if isPaneZoomed { return selectedTab.map { [$0] } ?? [] }
    #endif
    let ids = selectedSplit.map { [$0.first, $0.second] } ?? [selection]
    return ids.compactMap { id in tabs.first { $0.id == id } }
  }

  func splitSelected(axis: TerminalSplitAxis) {
    guard selectedTab?.isMonitor != true else { return }
    if let index = terminalSplits.firstIndex(where: { $0.contains(selection) }) {
      terminalSplits[index].axis = axis
      return
    }
    let first = selection
    guard tabs.contains(where: { $0.id == first }) else { return }
    addTerminal()
    terminalSplits.append(TerminalSplit(first: first, second: selection, axis: axis))
  }

  func splitSelected(with tabID: UUID, axis: TerminalSplitAxis) {
    guard tabID != selection, tabs.contains(where: { $0.id == tabID && !$0.isMonitor }),
      tabs.contains(where: { $0.id == selection && !$0.isMonitor })
    else { return }
    terminalSplits.removeAll { $0.contains(selection) || $0.contains(tabID) }
    terminalSplits.append(TerminalSplit(first: selection, second: tabID, axis: axis))
  }

  func focusOtherPane() {
    guard let other = selectedSplit?.companion(of: selection) else { return }
    activateTerminal(other)
  }

  func swapSelectedPanes() {
    guard let index = terminalSplits.firstIndex(where: { $0.contains(selection) }) else { return }
    let pair = terminalSplits[index]
    terminalSplits[index] = TerminalSplit(first: pair.second, second: pair.first, axis: pair.axis)
  }

  func joinSelectedSplit() { terminalSplits.removeAll { $0.contains(selection) } }

  func focusTerminal(_ id: UUID) {
    // Native focus notifications can arrive after a tab was detached or closed.
    guard visibleTerminalTabs.contains(where: { $0.id == id }) else { return }
    selection = id
  }

  func activateTerminal(_ id: UUID) {
    guard tabs.contains(where: { $0.id == id }) else { return }
    selection = id
    #if os(macOS)
      let view: NSView? = sessions[id]?.focusSurface?.view
      if let view {
        let restore: () -> Void = { [weak self, weak view] in
          guard let self, let view, self.selection == id,
            self.tabs.contains(where: { $0.id == id }),
            !self.hasActiveModal, self.terminalFindRequest == nil,
            view.window?.attachedSheet == nil,
            self.sessions[id]?.focusSurface?.view === view
          else { return }
          view.window?.makeFirstResponder(view)
        }
        // SwiftUI may reparent a native surface after its layout task runs.
        // Keep the guarded request until the actual window attachment occurs.
        (view as? FocusedTerminalView)?.onWindowAttachment = view.window == nil ? restore : nil
        if view.window != nil { restore() }
      } else if sessions[id] == nil {
        NSApp.keyWindow?.makeFirstResponder(nil)
      }
    #else
      _ = sessions[id]?.focusSurface?.view.becomeFirstResponder()
    #endif
  }

  public var selectedTab: WorkspaceTab? {
    tabs.first(where: { $0.id == selection })
  }

  // The same host can have multiple shells. Keep the displayed suffix stable
  // across reordering without changing a user-supplied alias or a saved host.
  var distinctSessionTitles: [UUID: String] {
    var names: [UUID: String] = [:]
    for group in Dictionary(grouping: tabs, by: \.title).values where group.count > 1 {
      guard let title = group.first?.title else { continue }
      for (index, tab) in group.sorted(by: { $0.ordinal < $1.ordinal }).enumerated() {
        names[tab.id] = "\(title) · \(index + 1)"
      }
    }
    return names
  }

  // A display alias belongs to this session only. Connecting again sets the target title.
  func renameTab(_ id: UUID, sessionID: UUID, to name: String) {
    guard let session = sessions[id], session.id == sessionID,
      let index = tabs.firstIndex(where: { $0.id == id })
    else { return }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count <= 64,
      !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { return }
    tabs[index].title = trimmed.isEmpty ? session.target.title : trimmed
  }

  #if os(macOS)
    func duplicateSession(_ tabID: UUID, sessionID: UUID) async {
      guard !hasActiveModal, openingHostID == nil, !isBackgrounded,
        let session = sessions[tabID], session.id == sessionID, !session.isConnectionTest
      else { return }
      if let id = session.sourceHostID, let library, let host = library.host(id),
        session.matchesSource(host.target),
        library.connectionOptions(for: id).sameSession(as: session.connectionOptions),
        matchesRoute(session, session.connectionOptions), currentAssetMatches(session, host: host)
      {
        await connectSavedHost(id, newTab: true, asset: session.directoryAsset)
      } else {
        editorOpensNewTab = true
        requestQuickConnect(target: session.target, options: session.connectionOptions)
      }
    }

    struct BulkClose: Identifiable {
      struct Entry: Equatable, Identifiable {
        let tab: WorkspaceTab
        let sessionID: UUID?
        let endpoint: String?
        let state: SessionState?
        let transfers: Set<UUID>
        let unsaved: Set<UUID>
        let forwards: Set<UUID>
        var id: UUID { tab.id }
      }
      let id = UUID()
      let anchor: UUID
      let rightOnly: Bool
      let entries: [Entry]
    }
    var pendingBulkClose: BulkClose?

    func closeTargets(relativeTo anchor: UUID, rightOnly: Bool) -> [WorkspaceTab] {
      guard let index = tabs.firstIndex(where: { $0.id == anchor }) else { return [] }
      return tabs.dropFirst(rightOnly ? index + 1 : 0).filter { !$0.isPinned && $0.id != anchor }
    }

    private func closeEntries(relativeTo anchor: UUID, rightOnly: Bool) -> [BulkClose.Entry] {
      closeTargets(relativeTo: anchor, rightOnly: rightOnly).map { tab in
        let session = sessions[tab.id]
        let files = session?.files
        var forwards = Set<UUID>()
        if let tunnels = session?.tunnels {
          forwards.formUnion(tunnels.activeStates.keys)
          forwards.formUnion(tunnels.startingIDs)
        }
        return BulkClose.Entry(
          tab: tab, sessionID: session?.id, endpoint: session?.target.compactEndpoint,
          state: session?.state,
          transfers: Set(files?.transfers.filter(\.inProgress).map(\.id) ?? []),
          unsaved: files?.unsavedDownloadIDs ?? [], forwards: forwards)
      }
    }

    func requestBulkClose(relativeTo anchor: UUID, rightOnly: Bool) {
      guard !hasActiveModal else { return }
      let entries = closeEntries(relativeTo: anchor, rightOnly: rightOnly)
      guard !entries.isEmpty else { return }
      pendingBulkClose = BulkClose(anchor: anchor, rightOnly: rightOnly, entries: entries)
    }

    func confirmBulkClose(_ request: BulkClose) {
      guard pendingBulkClose?.id == request.id else { return }
      pendingBulkClose = nil
      // Validate the whole set before closing the first tab. A transfer may have
      // finished and become an unsaved download while the sheet was open.
      guard
        request.entries == closeEntries(relativeTo: request.anchor, rightOnly: request.rightOnly)
      else {
        operationErrorKey = "terminal.tab.closeChanged"
        return
      }
      if request.entries.contains(where: { $0.id == selection }) { selection = request.anchor }
      for entry in request.entries { removeTab(entry.id) }
    }

    struct SessionEndRequest {
      let tabID: UUID
      let sessionID: UUID
      let endpoint: String
      let closesTab: Bool
      let transfers: Int
      let unsavedDownloads: Set<UUID>
      let forwards: Int
    }
    var pendingSessionEnd: SessionEndRequest?

    func confirmEnd(_ request: SessionEndRequest) {
      guard let session = sessions[request.tabID], session.id == request.sessionID else { return }
      if request.closesTab {
        let remaining = session.files?.unsavedDownloadIDs ?? []
        guard remaining.isSubset(of: request.unsavedDownloads) else {
          pendingSessionEnd = nil
          requestSessionEnd(request.tabID)
          return
        }
        removeTab(request.tabID)
      } else if session.state == .connected {
        removeTrustPrompt(for: session.id)
        session.disconnect()
      }
    }
  #endif

  func requestSessionEnd(_ id: UUID, closesTab: Bool = true) {
    #if os(macOS)
      guard pendingBulkClose == nil, pendingSessionEnd == nil else { return }
      let unsaved = sessions[id]?.files?.unsavedDownloadIDs ?? []
      if let session = sessions[id], !session.isConnectionTest,
        session.state == .connected || (closesTab && !unsaved.isEmpty)
      {
        let target = session.target
        let forwards =
          (session.tunnels?.activeCount ?? 0) + (session.tunnels?.startingIDs.count ?? 0)
        pendingSessionEnd = SessionEndRequest(
          tabID: id, sessionID: session.id,
          endpoint: "\(target.username)@\(target.host):\(target.port)", closesTab: closesTab,
          transfers: session.files?.transfers.filter(\.inProgress).count ?? 0,
          unsavedDownloads: closesTab ? unsaved : [], forwards: forwards)
        return
      }
    #endif
    if closesTab { closeTab(id) } else if selection == id { disconnectSelected() }
  }

  public func closeTab(_ id: UUID) {
    #if os(macOS)
      if sessions[id]?.files?.unsavedDownloadIDs.isEmpty == false {
        requestSessionEnd(id)
        return
      }
    #endif
    removeTab(id)
  }

  private func removeTab(_ id: UUID) {
    guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
    let returnID = tabs[index].isMonitor ? overviewReturnTabID : nil
    recentTabs.removeAll { $0 == id }
    #if os(macOS)
      if tabs[index].isMonitor {
        overviewScope = nil
        selectedMonitors = []
      }
      if let removed = sessions[id] {
        selectedMonitors.remove(removed.id)
        overviewScope?.remove(removed.id)
        if overviewScope?.isEmpty == true { overviewScope = nil }
      }
    #endif
    let companion = terminalSplits.first(where: { $0.contains(id) })?.companion(of: id)
    terminalSplits.removeAll { $0.contains(id) }
    if let sessionID = sessions[id]?.id { removeTrustPrompt(for: sessionID) }
    sessions.removeValue(forKey: id)?.close()
    tabs.remove(at: index)
    if tabs.isEmpty {
      let welcome = WorkspaceTab(id: UUID(), ordinal: 0)
      tabs = [welcome]
      selection = welcome.id
    } else if selection == id, let returnID, tabs.contains(where: { $0.id == returnID }) {
      selection = returnID
    } else if selection == id {
      selection = companion ?? tabs[min(index, tabs.count - 1)].id
    }
  }

  var selectedSession: TerminalSession? { sessions[selection] }

  var canFindTerminal: Bool {
    guard let session = selectedSession, !session.connectionOptions.filesOnly else { return false }
    return session.isConnected || session.hasOutput
  }

  var terminalFindView: TerminalView? {
    guard terminalFindRequest != nil, canFindTerminal else { return nil }
    return selectedSession?.surface.view
  }

  func showTerminalFind() {
    guard canFindTerminal, !isBackgrounded else { return }
    terminalFindRequest = UUID()
  }

  func dismissTerminalFind() {
    terminalFindRequest = nil
    activateTerminal(selection)
  }

  func connect(
    target: ConnectionTarget, authentication: AuthenticationRequest,
    sourceHostID: UUID? = nil, testOnly: Bool = false,
    options: HostConnectionOptions = HostConnectionOptions(), jump: TerminalSession? = nil,
    asset: JumpAsset? = nil, withFiles: Bool = false, loginSource: JumpAsset? = nil,
    discoveryMilliseconds: Int? = nil, savedCredential: Bool = false
  ) {
    guard !isBackgrounded else {
      jump?.close()
      operationErrorKey = "ssh.error.backgroundCancelled"
      return
    }
    guard options.jumpHostID == nil || jump != nil else {
      operationErrorKey = "ssh.error.jumpFailed"
      return
    }
    // A connection initiated from the overview must never replace that page.
    if selectedTab?.isMonitor == true { addTerminal() }
    if let current = sessions[selection] {
      if current.isActive || current.files?.unsavedDownloadIDs.isEmpty == false {
        addTerminal()
      } else {
        current.close()
      }
    }
    let id = selection
    #if os(macOS)
      draftRequest = nil
      commandToReveal = nil
    #endif
    terminalFindRequest = nil
    if let index = tabs.firstIndex(where: { $0.id == id }) {
      tabs[index].page = .terminal
      tabs[index].title = target.title
    }
    let startingCacheRevision = cacheRevision
    let session = TerminalSession(
      id: UUID(), target: target, sourceHostID: sourceHostID, isConnectionTest: testOnly,
      connectionOptions: options)
    session.jumpAsset = asset
    session.loginSource = loginSource
    session.discoveryMilliseconds = discoveryMilliseconds
    if let item = session.directoryAsset, item.viaMenu {
      let originalRevision = sourceHostID.flatMap { library?.host($0)?.syncRevision }
      session.menuIsCurrent = { [weak self, weak session] in
        guard let self, let session, self.sessions[id] === session, let sourceHostID,
          let host = self.library?.host(sourceHostID), session.matchesSource(host.target),
          let latest = self.library?.connectionOptions(for: sourceHostID),
          latest.sameSession(as: options), self.matchesRoute(session, latest),
          self.currentAssetMatches(session, host: host),
          host.syncRevision == originalRevision,
          self.library?.jumpDirectory.issue(for: item, host: host) == nil,
          asset.flatMap({ self.library?.jumpDirectory.issue(for: $0, host: host) }) == nil,
          self.assetRows(for: host).contains(where: {
            $0.id == item.id && $0.menuEntry == item.menuEntry
          })
        else { return false }
        return true
      }
    }
    var previouslyUsedFiles = false
    if !testOnly, let asset, !asset.viaMenu, let hostID = sourceHostID, let library,
      let host = library.host(hostID)
    {
      let directory = library.jumpDirectory
      let prior = directory.lastDirectory(for: asset, host: host, options: options)
      previouslyUsedFiles = prior.used
      session.initialAssetPath = sessionPreferences?.rememberJumpPath == true ? prior.path : nil
      session.onAssetDirectory = { [weak self, weak session] path in
        guard let self, let session, self.sessions[id] === session, let library = self.library,
          let current = library.host(hostID),
          session.matchesSource(current.target), self.currentAssetMatches(session, host: current),
          self.matchesRoute(session, library.connectionOptions(for: hostID))
        else { return }
        library.jumpDirectory.usedDirectory(
          for: asset, host: current, options: options,
          path: self.sessionPreferences?.rememberJumpPath == true ? path : nil)
      }
    }
    session.configureAssetFiles(
      startup: sessionPreferences?.jumpFileStartup ?? .defaultValue,
      previouslyUsed: previouslyUsedFiles, requested: withFiles)
    sessions[id] = session
    session.onFocus = { [weak self] in self?.focusTerminal(id) }
    #if os(macOS)
      if !networkAvailable { session.noteNetworkChange(available: false) }
      session.onPasteLimit = { [weak self] in self?.operationErrorKey = "terminal.paste.tooLarge" }
    #endif
    session.onOutput = { [weak self, weak session] in
      guard let self, let session, self.sessions[id] === session,
        self.selection != id, !self.visibleTerminalTabs.contains(where: { $0.id == id })
      else { return }
      session.hasUnreadOutput = true
    }
    session.onAuthentication = { [weak self] id in self?.queueAuthentication(id) }
    session.onHostKey = { [weak self] challenge in self?.enqueueTrust(challenge) }
    session.onEnded = { [weak self, weak session] id in
      self?.removeTrustPrompt(for: id)
      if let loginSource, let sourceHostID, let session, session.assetStage != .ready,
        session.assetStage == .rejected || session.failureStage == "jms.assetLogin"
          || session.failure == .authenticationFailed
      {
        self?.library?.jumpDirectory.forgetLogin(
          for: loginSource, gateway: sourceHostID, matching: asset?.account)
      }
      #if os(macOS)
        if let session, session.autoReconnect { self?.scheduleReconnect(session) }
      #endif
    }
    if let sourceHostID, !testOnly {
      session.onConnected = { [weak self, weak session] in
        guard let self, let session, self.sessions[id] === session, let library = self.library,
          let source = library.host(sourceHostID), session.matchesSource(source.target),
          self.matchesRoute(session, library.connectionOptions(for: sourceHostID)),
          self.currentAssetMatches(session, host: source)
        else { return }
        do {
          try library.markConnected(sourceHostID)
          if let asset {
            if let loginSource, self.cacheRevision == startingCacheRevision {
              library.jumpDirectory.cacheLogin(
                asset.account, for: loginSource, host: source, route: options.route)
            }
            library.jumpDirectory.remember(
              loginSource ?? asset, for: source,
              options: library.connectionOptions(for: sourceHostID))
          } else {
            library.jumpDirectory.forgetRecent(sourceHostID)
          }
        } catch {
          self.operationErrorKey = "storage.error.unavailable"
        }
      }
    }
    do {
      let fingerprint = try trustStore.fingerprint(host: target.host, port: target.port)
      var sibling: SshConnection?
      if savedCredential, !testOnly, let sourceHostID, let host = library?.host(sourceHostID),
        let reference = host.credentialRef, let fingerprint, let asset, !asset.viaMenu,
        host.authMethod.needsCredential, options.bastionMode, !options.filesOnly,
        options.route.isEmpty, !options.allowInteractive,
        session.matchesSource(host.target), currentAssetMatches(session, host: host)
      {
        let identity = TerminalSession.ReuseIdentity(
          credential: reference, revision: host.syncRevision, fingerprint: fingerprint,
          cacheRevision: cacheRevision)
        session.reuseIdentity = identity
        if networkAvailable, !sleeping {
          sibling =
            sessions.values.first { other in
              other !== session && other.canShareTransport(with: session)
            }?.authenticatedConnection
        }
      }
      session.connect(
        authentication: authentication, trustedFingerprint: fingerprint, jump: jump,
        sibling: sibling)
    } catch {
      jump?.close()
      session.localErrorKey = "ssh.error.trustStore"
      session.close()
    }
    connectionRevision += 1
  }

  func enqueueTrust(_ challenge: HostKeyChallenge) {
    if trustPrompt == nil { trustPrompt = challenge } else { queuedTrust.append(challenge) }
  }

  @discardableResult
  func resolveTrust(challenge: HostKeyChallenge, accept: Bool) -> Bool {
    guard let current = trustPrompt, current.id == challenge.id,
      current.fingerprint == challenge.fingerprint, current.algorithm == challenge.algorithm
    else { return false }
    trustPrompt = queuedTrust.isEmpty ? nil : queuedTrust.removeFirst()
    guard let session = ownedSessions.first(where: { $0.id == challenge.id }) else {
      return false
    }
    if accept {
      do {
        try trustStore.remember(
          host: challenge.target.host, port: challenge.target.port,
          algorithm: challenge.algorithm, fingerprint: challenge.fingerprint)
      } catch {
        session.localErrorKey = "ssh.error.trustStore"
        session.confirmHostKey(challenge.fingerprint, accept: false)
        return false
      }
    }
    session.confirmHostKey(challenge.fingerprint, accept: accept)
    return true
  }

  #if os(macOS)
    @ObservationIgnored weak var workspaceWindow: NSWindow?
    private(set) var networkAvailable = true
    private var sleeping = false
    @ObservationIgnored private var pathCheck: Task<Void, Never>?

    func observeNetwork() async {
      let monitor = NWPathMonitor()
      let (changes, continuation) = AsyncStream<Bool>.makeStream(
        bufferingPolicy: .bufferingNewest(1))
      monitor.pathUpdateHandler = { path in continuation.yield(path.status == .satisfied) }
      monitor.start(queue: DispatchQueue(label: "ConnDock.network"))
      defer {
        monitor.cancel()
        continuation.finish()
        pathCheck?.cancel()
      }
      var first = true
      for await available in changes {
        networkChanged(available: available, initial: first)
        first = false
      }
    }

    func networkChanged(available: Bool, initial: Bool = false) {
      networkAvailable = available
      if !available { cancelMenus() }
      guard !initial || !available else { return }
      for session in sessions.values { session.noteNetworkChange(available: available) }
      scheduleChecks()
    }

    func systemWillSleep() {
      sleeping = true
      cancelMenus()
      pathCheck?.cancel()
      for session in sessions.values { session.prepareForSleep() }
    }

    func systemDidWake() {
      sleeping = false
      for session in sessions.values { session.resumeAfterSleep() }
      scheduleChecks()
    }

    private func scheduleChecks() {
      pathCheck?.cancel()
      guard !sleeping, networkAvailable else { return }
      pathCheck = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        guard let self, !self.sleeping, self.networkAvailable else { return }
        for session in self.sessions.values
        where !session.connectionOptions.bastionMode && !session.connectionOptions.filesOnly {
          session.checkTransport()
        }
      }
    }

    func allowsReconnect(_ session: TerminalSession) -> Bool {
      guard !session.isConnectionTest, let id = session.sourceHostID,
        let library, let host = library.host(id), host.credentialRef != nil,
        host.target.hasSameIdentity(as: session.target),
        host.authMethod.needsCredential,
        library.connectionOptions(for: id).sameSession(as: session.connectionOptions),
        !session.connectionOptions.bastionMode, !session.connectionOptions.allowInteractive,
        session.connectionOptions.jumpHostID == nil
      else { return false }
      return (try? trustStore.fingerprint(host: session.target.host, port: session.target.port))
        != nil
    }

    private func canRetry(_ session: TerminalSession) -> Bool {
      !Task.isCancelled && session.autoReconnect && selectedSession === session && !isBackgrounded
        && openingHostID == nil && !hasActiveModal
    }

    var acceptsWorkspaceCommands: Bool { workspaceIsActive && !hasActiveModal }

    var commandBarSession: TerminalSession? {
      guard let session = selectedSession, session.isActive, !session.isConnectionTest,
        !session.connectionOptions.filesOnly
      else { return nil }
      return session
    }

    func resetCommandBarOverrides() {
      for session in sessions.values { session.commandBarOverride = nil }
    }

    private var workspaceIsActive: Bool {
      guard let workspaceWindow else { return false }
      return NSApplication.shared.isActive && workspaceWindow.isKeyWindow
        && workspaceWindow.attachedSheet == nil
    }

    private func scheduleReconnect(_ session: TerminalSession) {
      guard session.endReason == .failure, session.failure == .connectionLost,
        session.connectMilliseconds != nil, session.localErrorKey == nil,
        let id = session.sourceHostID, canRetry(session), allowsReconnect(session),
        let library, let host = library.host(id),
        let fingerprint = try? trustStore.fingerprint(
          host: host.hostname, port: session.target.port)
      else {
        session.cancelReconnect()
        return
      }
      let revision = host.syncRevision
      let reference = host.credentialRef
      session.waitingToReconnect = true
      session.reconnectTask = Task { [weak self, weak session] in
        guard let self, let session else { return }
        defer {
          session.waitingToReconnect = false
          session.reconnectCountdown = nil
          session.reconnectTask = nil
          session.autoReconnect = false
        }
        let deadline = SuspendingClock.now.advanced(by: .seconds(65))
        var remaining = 5
        while remaining > 0 || self.sleeping || !self.networkAvailable || !self.workspaceIsActive {
          guard self.canRetry(session) else { return }
          guard SuspendingClock.now < deadline else {
            session.reconnectIssue = "ssh.recovery.manual"
            return
          }
          let ready = !self.sleeping && self.networkAvailable && self.workspaceIsActive
          session.reconnectCountdown = ready ? remaining : nil
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
          remaining =
            ready && !self.sleeping && self.networkAvailable && self.workspaceIsActive
            ? remaining - 1 : 5
        }
        guard self.canRetry(session), self.workspaceIsActive, !self.sleeping else { return }
        guard SuspendingClock.now < deadline else {
          session.reconnectIssue = "ssh.recovery.manual"
          return
        }
        session.reconnectCountdown = 0
        guard self.networkAvailable, !library.isBusy, self.allowsReconnect(session),
          let saved = library.host(id), saved.syncRevision == revision,
          saved.credentialRef == reference,
          let credential = try? await library.credential(for: saved, allowsUserInteraction: false),
          self.canRetry(session), !self.sleeping, self.workspaceIsActive, self.networkAvailable,
          !library.isBusy,
          library.host(id)?.syncRevision == revision, library.host(id)?.credentialRef == reference,
          self.allowsReconnect(session),
          (try? self.trustStore.fingerprint(host: saved.hostname, port: session.target.port))
            == fingerprint, SuspendingClock.now < deadline
        else {
          if self.canRetry(session) { session.reconnectIssue = "ssh.recovery.manual" }
          return
        }
        // Keep the old terminal and transfer results available for inspection.
        session.autoReconnect = false
        session.reconnectTask = nil
        self.addTerminal()
        self.selectedHostID = id
        self.connect(
          target: session.target, authentication: credential.request,
          sourceHostID: id, options: session.connectionOptions)
      }
    }
  #endif

  func requestReconnect() {
    guard selectedTab?.isMonitor != true, openingHostID == nil, !isBackgrounded, !hasActiveModal,
      selectedSession?.isActive != true
    else { return }
    #if os(macOS)
      selectedSession?.cancelReconnect()
      selectedSession?.reconnectIssue = nil
    #endif
    if let selectedHostID, selectedSession == nil {
      let currentAsset = selectedAsset
      Task {
        if let currentAsset, let host = library?.host(selectedHostID) {
          await openAsset(currentAsset, host: host)
        } else {
          await connectSavedHost(selectedHostID)
        }
      }
      return
    }
    if let session = selectedSession, let hostID = session.sourceHostID,
      let host = library?.host(hostID),
      session.matchesSource(host.target)
    {
      let tab = selection
      Task {
        guard selection == tab else { return }
        await connectSavedHost(
          hostID, newTab: session.files?.unsavedDownloadIDs.isEmpty == false,
          testOnly: session.isConnectionTest, replacingSessionID: session.id,
          asset: session.directoryAsset)
      }
      return
    }
    editingHostID = nil
    reconnectTarget = selectedSession?.target
    reconnectOptions = selectedSession?.connectionOptions
    editorTestOnly = selectedSession?.isConnectionTest ?? false
    showNewHost = true
  }

  func disconnectSelected() {
    if let id = selectedSession?.id { removeTrustPrompt(for: id) }
    selectedSession?.disconnect()
  }

  private func removeTrustPrompt(for id: UUID) {
    authenticationOrder.removeAll { $0 == id }
    queuedTrust.removeAll { $0.id == id }
    if trustPrompt?.id == id { trustPrompt = queuedTrust.isEmpty ? nil : queuedTrust.removeFirst() }
  }
  private func queueAuthentication(_ id: UUID) {
    if !authenticationOrder.contains(id) { authenticationOrder.append(id) }
  }

  func session(for tab: UUID) -> TerminalSession? { sessions[tab] }

  #if os(macOS)
    // A saved host may be open in several tabs, even after its endpoint was edited.
    func connectedHostIDs(in hosts: [StoredHost]) -> Set<UUID> {
      var targets: [UUID: [TerminalSession]] = [:]
      for session in sessions.values where session.isConnected {
        guard let id = session.sourceHostID else { continue }
        targets[id, default: []].append(session)
      }
      guard !targets.isEmpty else { return [] }
      return Set(
        hosts.compactMap { host -> UUID? in
          guard let candidates = targets[host.id] else { return nil }
          let target = host.target
          return candidates.contains { $0.matchesSource(target) } ? host.id : nil
        })
    }
  #endif

  func isConnected(_ host: StoredHost) -> Bool {
    sessions.values.contains {
      $0.sourceHostID == host.id && $0.matchesSource(host.target) && $0.isConnected
    }
  }

  func requestQuickConnect(
    target: ConnectionTarget, options: HostConnectionOptions = HostConnectionOptions()
  ) {
    editingHostID = nil
    reconnectTarget = target
    reconnectOptions = options
    requireCredentialInput = false
    editorTestOnly = false
    showNewHost = true
  }

  func requestEditHost(_ id: UUID, requireCredential: Bool = false, testOnly: Bool = false) {
    editingHostID = id
    reconnectTarget = nil
    reconnectOptions = nil
    requireCredentialInput = requireCredential
    editorTestOnly = testOnly
    showNewHost = true
  }

  func finishHostEditing() {
    credentialAsset = nil
    editorOpensNewTab = false
    newHostGroupID = nil
    editingHostID = nil
    reconnectTarget = nil
    reconnectOptions = nil
    requireCredentialInput = false
    editorTestOnly = false
  }

  private func currentAssetMatches(_ session: TerminalSession, host: StoredHost) -> Bool {
    guard let asset = session.directoryAsset,
      session.connectionOptions.assets.contains(where: { $0.matches(asset) })
    else { return true }
    return library?.connectionOptions(for: host.id).assets.contains(where: {
      $0.matches(asset) && $0.remoteID == asset.remoteID
    })
      == true
  }

  private func matchesRoute(_ session: TerminalSession, _ options: HostConnectionOptions) -> Bool {
    session.connectionOptions.route == options.route
      && session.routeTargets.count == options.route.count
      && zip(options.route, session.routeTargets).allSatisfy({
        library?.host($0)?.target.hasSameIdentity(as: $1) == true
      })
  }

  private func reusableTab(
    for hostID: UUID, target: ConnectionTarget, options: HostConnectionOptions, asset: JumpAsset?,
    withFiles: Bool
  ) -> UUID? {
    var opening: UUID?
    for id in [selection] + recentTabs {
      guard let session = sessions[id], session.sourceHostID == hostID,
        session.target.hasSameIdentity(as: target)
          || (asset?.viaMenu == true && session.loginSource != nil && session.assetStage != .ready
            && sessionPreferences?.jumpAutoLogin != false
            && session.matchesSource(library?.host(hostID)?.target ?? target)),
        !session.isConnectionTest,
        session.directoryAsset?.menuEntry == asset?.menuEntry,
        session.directoryAsset?.remoteID == asset?.remoteID, session.assetStage != .rejected,
        !withFiles || (session.jumpAsset?.viaMenu != true && session.assetStage != .unconfirmed),
        session.connectionOptions.sameSession(as: options), matchesRoute(session, options),
        session.isActive,
        session.state != .disconnecting
      else { continue }
      if session.isConnected { return id }
      if opening == nil { opening = id }
    }
    return opening
  }

  func connectSavedHost(
    _ id: UUID, newTab: Bool = false, testOnly: Bool = false, replacingSessionID: UUID? = nil,
    asset: JumpAsset? = nil, withFiles: Bool = false
  ) async {
    guard openingHostID == nil, !isBackgrounded else { return }
    if let pending = discoveringLogin {
      if pending == id && pendingLoginAsset == asset && !newTab && !testOnly {
        if withFiles { pendingLoginFiles = true }
        return
      }
      cancelMenu(pending)
    }
    if let replacingSessionID {
      guard selectedSession?.id == replacingSessionID, selectedSession?.isActive == false else {
        return
      }
    }
    if backgroundMenus.contains(id) { cancelMenu(id) }
    guard let library, let host = library.host(id) else {
      operationErrorKey = "storage.error.notFound"
      return
    }
    let gateway = host.target
    let options = library.connectionOptions(for: id)
    let target: ConnectionTarget
    if let asset {
      if let issue = library.jumpDirectory.issue(for: asset, host: host) {
        operationErrorKey = issue
        return
      }
      guard options.bastionMode,
        !asset.viaMenu
          || (!options.filesOnly && (!withFiles || sessionPreferences?.jumpAutoLogin != false)),
        let selected = asset.target(via: gateway)
      else {
        operationErrorKey = "storage.error.invalidHost"
        return
      }
      target = selected
    } else {
      target = gateway
    }
    let effectiveTarget =
      asset.flatMap { item in
        cachedLogin(for: item, host: host).flatMap(item.directLogin)?.target(via: gateway)
      } ?? target
    if replacingSessionID != nil {
      guard let original = selectedSession, original.matchesSource(gateway),
        original.directoryAsset?.menuEntry == asset?.menuEntry,
        original.target.hasSameIdentity(as: target)
          || (asset?.viaMenu == true && original.loginSource != nil),
        matchesRoute(original, options), currentAssetMatches(original, host: host),
        original.connectionOptions.bastionMode == options.bastionMode
      else {
        operationErrorKey = "route.changed"
        return
      }
    }
    let hostRevision = host.syncRevision
    if replacingSessionID == nil && !newTab && !testOnly,
      let active = reusableTab(
        for: id, target: effectiveTarget, options: options, asset: asset, withFiles: withFiles)
    {
      activateTerminal(active)
      if withFiles { sessions[active]?.requestAssetFiles() }
      selectedHostID = id
      selectedAsset = sessions[active]?.directoryAsset
      connectionRevision += 1
      return
    }
    openingHostID = id
    openingAsset = asset
    let revision = applicationRevision
    let originatingTab = selection
    let originatingRevision = selectionRevision
    defer {
      openingHostID = nil
      openingAsset = nil
    }
    do {
      let authentication = try await library.authentication(for: host)
      guard selectionRevision == originatingRevision, selection == originatingTab,
        tabs.contains(where: { $0.id == originatingTab })
      else {
        return
      }
      if let replacingSessionID, selectedSession?.id != replacingSessionID { return }
      guard revision == applicationRevision, !isBackgrounded else {
        operationErrorKey = "ssh.error.backgroundCancelled"
        return
      }
      guard let authentication else {
        editorOpensNewTab = newTab
        if asset != nil {
          var options = options
          options.assets = []
          requestQuickConnect(target: target, options: options)
          if let asset { credentialAsset = (id, hostRevision, asset, withFiles) }
        } else {
          requestEditHost(id, requireCredential: true, testOnly: testOnly)
        }
        return
      }
      guard !isBackgrounded, library.host(id)?.target.hasSameIdentity(as: gateway) == true,
        library.host(id)?.syncRevision == hostRevision
      else {
        throw HostLibraryError.conflict
      }
      try await connectPrepared(
        target: target, authentication: authentication, sourceHostID: id,
        testOnly: testOnly, options: options, newTab: newTab,
        replacingSessionID: replacingSessionID, asset: asset, withFiles: withFiles,
        savedCredential: replacingSessionID == nil
      )
    } catch {
      guard selectionRevision == originatingRevision, selection == originatingTab,
        tabs.contains(where: { $0.id == originatingTab })
      else {
        return
      }
      if let replacingSessionID, selectedSession?.id != replacingSessionID { return }
      guard revision == applicationRevision, !isBackgrounded else {
        operationErrorKey = "ssh.error.backgroundCancelled"
        return
      }
      operationErrorKey =
        (error as? HostLibraryError)?.localizationKey ?? "storage.error.credential"
    }
  }

  // No transport starts until every referenced profile has resolved and the
  // originating tab, lifecycle and profile revisions still match.
  private func prepareJumps(
    _ options: HostConnectionOptions, sourceHostID: UUID?, noninteractive: Bool = false,
    onHostKey: @escaping (HostKeyChallenge) -> Void,
    onAuthentication: @escaping (TerminalSession) -> Void
  ) async throws -> TerminalSession? {
    try options.validate()
    guard !options.route.isEmpty else { return nil }
    guard let library else { throw HostLibraryError.unavailable }
    let origin = selection
    let epoch = applicationRevision
    let selectedRevision = selectionRevision
    let revision = sourceHostID.flatMap { library.host($0)?.syncRevision }
    let hops = try options.route.map {
      id -> (StoredHost, Int64, ConnectionTarget, HostConnectionOptions) in
      guard id != sourceHostID, let host = library.host(id),
        library.connectionOptions(for: id).route.isEmpty
      else { throw HostLibraryError.invalidHost }
      return (host, host.syncRevision, host.target, library.connectionOptions(for: id))
    }
    func validate() throws {
      try Task.checkCancellation()
      guard !isBackgrounded, applicationRevision == epoch, selectionRevision == selectedRevision,
        selection == origin, tabs.contains(where: { $0.id == origin }),
        sourceHostID.flatMap({ library.host($0)?.syncRevision }) == revision,
        hops.allSatisfy({ row, version, target, options in
          library.host(row.id) === row && row.syncRevision == version
            && row.target.hasSameIdentity(as: target)
            && library.connectionOptions(for: row.id) == options
        })
      else { throw HostLibraryError.conflict }
    }
    var prepared: [(TerminalSession, AuthenticationRequest, String?)] = []
    for (row, _, target, hopOptions) in hops {
      try validate()
      let request: AuthenticationRequest?
      if noninteractive {
        request = try await library.credential(for: row, allowsUserInteraction: false)?.request
      } else {
        request = try await library.authentication(for: row)
      }
      guard let auth = request else {
        throw HostLibraryError.jumpCredential
      }
      try validate()
      var config = hopOptions
      config.filesOnly = true
      let hop = TerminalSession(
        id: UUID(), target: target, sourceHostID: row.id, connectionOptions: config)
      if case .agent(let socket, _) = auth {
        hop.agentAccess = try library.agentAccess(for: row.id, socketPath: socket)
      }
      hop.onHostKey = onHostKey
      hop.onAuthentication = { [weak hop] _ in if let hop { onAuthentication(hop) } }
      hop.onEnded = { [weak self] in self?.removeTrustPrompt(for: $0) }
      prepared.append((hop, auth, try trustStore.fingerprint(host: target.host, port: target.port)))
    }
    var parent: TerminalSession?
    for (hop, auth, fingerprint) in prepared {
      hop.connect(authentication: auth, trustedFingerprint: fingerprint, jump: parent)
      parent = hop
    }
    return parent
  }

  func connectPrepared(
    target: ConnectionTarget, authentication: AuthenticationRequest,
    sourceHostID: UUID?, testOnly: Bool, options: HostConnectionOptions, newTab: Bool = false,
    agentDirectory: URL? = nil, replacingSessionID: UUID? = nil, asset: JumpAsset? = nil,
    withFiles: Bool = false, detectedLogin: String? = nil, discoveryMilliseconds: Int? = nil,
    savedCredential: Bool = false
  ) async throws {
    var target = target
    var asset = asset
    var loginSource: JumpAsset?
    if let item = asset, item.viaMenu, !testOnly, sessionPreferences?.jumpAutoLogin != false {
      guard let sourceHostID, let library, let host = library.host(sourceHostID),
        item.target(via: host.target)?.hasSameIdentity(as: target) == true,
        options == library.connectionOptions(for: sourceHostID), !options.filesOnly,
        library.jumpDirectory.issue(for: item, host: host) == nil
      else { throw HostLibraryError.conflict }
      guard let username = detectedLogin ?? cachedLogin(for: item, host: host) else {
        try discoverLogin(
          item: item, host: host, authentication: authentication,
          options: options, newTab: newTab, withFiles: withFiles,
          agentDirectory: agentDirectory, replacingSessionID: replacingSessionID,
          savedCredential: savedCredential)
        return
      }
      guard let direct = item.directLogin(username),
        let destination = direct.target(via: host.target)
      else { throw HostLibraryError.invalidHost }
      if let issue = library.jumpDirectory.issue(for: direct, host: host) {
        operationErrorKey = issue
        return
      }
      target = destination
      asset = direct
      loginSource = item
    }
    if detectedLogin == nil, let pending = discoveringLogin { cancelMenu(pending) }
    let origin = selection
    let revision = applicationRevision
    let hostRevision = sourceHostID.flatMap { library?.host($0)?.syncRevision }
    var jumpSession: TerminalSession?
    let agentAccess: AgentSocketAccess?
    if case .agent(let socket, _) = authentication {
      if let agentDirectory {
        agentAccess = try AgentSocketAccess(directory: agentDirectory, socketPath: socket)
      } else if let sourceHostID {
        agentAccess = try library?.agentAccess(for: sourceHostID, socketPath: socket)
      } else {
        throw HostLibraryError.credential
      }
    } else {
      agentAccess = nil
    }
    jumpSession = try await prepareJumps(
      options, sourceHostID: sourceHostID,
      onHostKey: { [weak self] in self?.enqueueTrust($0) },
      onAuthentication: { [weak self] session in self?.queueAuthentication(session.id) })
    guard !Task.isCancelled, selection == origin, tabs.contains(where: { $0.id == origin }),
      revision == applicationRevision,
      !isBackgrounded,
      replacingSessionID == nil
        || (selectedSession?.id == replacingSessionID
          && selectedSession?.isActive == false)
    else {
      jumpSession?.close()
      throw HostLibraryError.conflict
    }
    if let sourceHostID {
      guard let source = library?.host(sourceHostID), source.syncRevision == hostRevision,
        loginSource.flatMap({ library?.jumpDirectory.issue(for: $0, host: source) }) == nil,
        asset.flatMap({ library?.jumpDirectory.issue(for: $0, host: source) }) == nil,
        (asset?.target(via: source.target) ?? source.target).hasSameIdentity(as: target)
      else {
        jumpSession?.close()
        throw HostLibraryError.conflict
      }
    }
    if newTab { addTerminal() }
    selectedHostID = sourceHostID
    selectedAsset = loginSource ?? asset
    connect(
      target: target, authentication: authentication, sourceHostID: sourceHostID,
      testOnly: testOnly,
      options: options, jump: jumpSession, asset: asset, withFiles: withFiles,
      loginSource: loginSource, discoveryMilliseconds: discoveryMilliseconds,
      savedCredential: savedCredential)
    if selectedSession?.isActive == true {
      selectedSession?.agentAccess = agentAccess
    }
  }

  func rememberTrustedHostKey(_ challenge: HostKeyChallenge) throws {
    try trustStore.remember(
      host: challenge.target.host, port: challenge.target.port,
      algorithm: challenge.algorithm, fingerprint: challenge.fingerprint)
  }

  func prepareInlineTestSession(
    target: ConnectionTarget, authentication: AuthenticationRequest,
    sourceHostID: UUID?, options: HostConnectionOptions, agentDirectory: URL? = nil,
    noninteractive: Bool = false,
    onHostKey: @escaping (HostKeyChallenge) -> Void,
    onAuthentication: @escaping (TerminalSession) -> Void,
    configure: ((TerminalSession) throws -> Void)? = nil
  ) async throws -> TerminalSession {
    guard !isBackgrounded else { throw HostLibraryError.conflict }
    let agentAccess: AgentSocketAccess?
    if case .agent(let socket, _) = authentication {
      if let agentDirectory {
        agentAccess = try AgentSocketAccess(directory: agentDirectory, socketPath: socket)
      } else if let sourceHostID {
        agentAccess = try library?.agentAccess(for: sourceHostID, socketPath: socket)
      } else {
        throw HostLibraryError.credential
      }
    } else {
      agentAccess = nil
    }
    let fingerprint = try trustStore.fingerprint(host: target.host, port: target.port)
    let jumpSession = try await prepareJumps(
      options, sourceHostID: sourceHostID, noninteractive: noninteractive, onHostKey: onHostKey,
      onAuthentication: onAuthentication)
    let session = TerminalSession(
      id: UUID(), target: target, sourceHostID: sourceHostID, isConnectionTest: true,
      connectionOptions: options)
    session.agentAccess = agentAccess
    session.onHostKey = onHostKey
    session.onAuthentication = { [weak session] _ in if let session { onAuthentication(session) } }
    do { try configure?(session) } catch {
      jumpSession?.close()
      throw error
    }
    session.connect(
      authentication: authentication, trustedFingerprint: fingerprint, jump: jumpSession)
    return session
  }

  func requestGroupEditor(_ id: UUID? = nil) {
    editingGroupID = id
    showGroupEditor = true
  }
}
