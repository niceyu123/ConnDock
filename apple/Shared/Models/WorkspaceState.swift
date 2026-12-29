import Foundation
import Observation
import SSHCoreBridge
import SwiftTerm

#if os(macOS)
  import AppKit
  import Network
#endif

public struct WorkspaceTab: Identifiable, Equatable {
  public let id: UUID
  public let ordinal: Int
  public var title: String?
  var isPinned = false
  public var isWelcome: Bool { ordinal == 0 && title == nil }

  public init(id: UUID, ordinal: Int, title: String? = nil) {
    self.id = id
    self.ordinal = ordinal
    self.title = title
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
  private(set) var selectionRevision: UInt64 = 0
  public var selection: UUID {
    didSet {
      if selection != oldValue {
        selectionRevision &+= 1
        #if os(macOS)
          sessions[oldValue]?.pasteReview = nil
          if let old = sessions[oldValue], old.reconnectTask != nil { old.cancelReconnect() }
        #endif
        sessions[selection]?.hasUnreadOutput = false
        terminalFindRequest = nil
        #if os(macOS)
          draftRequest = nil
          commandToReveal = nil
        #endif
      }
    }
  }
  private(set) var terminalFindRequest: UUID?
  private(set) var terminalSplits: [TerminalSplit] = [] {
    didSet {
      for tab in visibleTerminalTabs { sessions[tab.id]?.hasUnreadOutput = false }
    }
  }
  public var showNewHost = false
  public var showQuickConnect = false
  var presentingEditor: Bool {
    showNewHost || showQuickConnect || showGroupEditor || showSSHConfigImport
  }

  var hasActiveModal: Bool {
    if presentingEditor || trustPrompt != nil || authenticationPrompt != nil
      || operationErrorKey != nil
    {
      return true
    }
    #if os(macOS)
      return pendingSessionEnd != nil || selectedSession?.pasteReview != nil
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
  var selectedHostID: UUID?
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
    if backgrounded { terminalFindRequest = nil }
    for session in sessions.values {
      if backgrounded { session.enterBackground() } else { session.restoreForeground() }
    }
  }
  private var queuedTrust: [HostKeyChallenge] = []
  var reconnectTarget: ConnectionTarget?
  var reconnectOptions: HostConnectionOptions?
  private(set) var connectionRevision = 0
  private var sessions: [UUID: TerminalSession] = [:]
  private var ownedSessions: [TerminalSession] {
    sessions.values.flatMap { session in [session] + (session.jumpSession.map { [$0] } ?? []) }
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
    let tab = WorkspaceTab(id: UUID(), ordinal: nextOrdinal)
    nextOrdinal += 1
    tabs.append(tab)
    selection = tab.id
  }

  var selectedSplit: TerminalSplit? { terminalSplits.first { $0.contains(selection) } }

  var visibleTerminalTabs: [WorkspaceTab] {
    let ids = selectedSplit.map { [$0.first, $0.second] } ?? [selection]
    return ids.compactMap { id in tabs.first { $0.id == id } }
  }

  func splitSelected(axis: TerminalSplitAxis) {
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
    guard tabID != selection, tabs.contains(where: { $0.id == tabID }),
      tabs.contains(where: { $0.id == selection })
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
      guard pendingSessionEnd == nil else { return }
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
    let companion = terminalSplits.first(where: { $0.contains(id) })?.companion(of: id)
    terminalSplits.removeAll { $0.contains(id) }
    if let sessionID = sessions[id]?.id { removeTrustPrompt(for: sessionID) }
    sessions.removeValue(forKey: id)?.close()
    tabs.remove(at: index)
    if tabs.isEmpty {
      let welcome = WorkspaceTab(id: UUID(), ordinal: 0)
      tabs = [welcome]
      selection = welcome.id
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
    options: HostConnectionOptions = HostConnectionOptions(), jump: TerminalSession? = nil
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
    if let index = tabs.firstIndex(where: { $0.id == id }) { tabs[index].title = target.title }
    let session = TerminalSession(
      id: UUID(), target: target, sourceHostID: sourceHostID, isConnectionTest: testOnly,
      connectionOptions: options)
    sessions[id] = session
    session.onFocus = { [weak self] in self?.focusTerminal(id) }
    #if os(macOS)
      session.onPasteLimit = { [weak self] in self?.operationErrorKey = "terminal.paste.tooLarge" }
    #endif
    session.onOutput = { [weak self, weak session] in
      guard let self, let session, self.sessions[id] === session,
        self.selection != id, self.selectedSplit?.contains(id) != true
      else { return }
      session.hasUnreadOutput = true
    }
    session.onAuthentication = { [weak self] id in self?.queueAuthentication(id) }
    session.onHostKey = { [weak self] challenge in self?.enqueueTrust(challenge) }
    session.onEnded = { [weak self, weak session] id in
      self?.removeTrustPrompt(for: id)
      #if os(macOS)
        if let session, session.autoReconnect { self?.scheduleReconnect(session) }
      #endif
    }
    if let sourceHostID, !testOnly {
      session.onConnected = { [weak self] in
        do { try self?.library?.markConnected(sourceHostID) } catch {
          self?.operationErrorKey = "storage.error.unavailable"
        }
      }
    }
    do {
      let fingerprint = try trustStore.fingerprint(host: target.host, port: target.port)
      session.connect(authentication: authentication, trustedFingerprint: fingerprint, jump: jump)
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
        networkAvailable = available
        if !first {
          for session in sessions.values { session.cancelProbe() }
          scheduleChecks()
        }
        first = false
      }
    }

    func systemWillSleep() {
      sleeping = true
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
        library.connectionOptions(for: id) == session.connectionOptions,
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
    guard openingHostID == nil, !isBackgrounded, !hasActiveModal,
      selectedSession?.isActive != true
    else { return }
    #if os(macOS)
      selectedSession?.cancelReconnect()
      selectedSession?.reconnectIssue = nil
    #endif
    if let selectedHostID, selectedSession == nil {
      Task { await connectSavedHost(selectedHostID) }
      return
    }
    if let session = selectedSession, let hostID = session.sourceHostID,
      let host = library?.host(hostID), host.target.hasSameIdentity(as: session.target)
    {
      let tab = selection
      Task {
        guard selection == tab else { return }
        await connectSavedHost(
          hostID, newTab: session.files?.unsavedDownloadIDs.isEmpty == false,
          testOnly: session.isConnectionTest, replacingSessionID: session.id)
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
      var targets: [UUID: [ConnectionTarget]] = [:]
      for session in sessions.values where session.isConnected {
        guard let id = session.sourceHostID else { continue }
        targets[id, default: []].append(session.target)
      }
      guard !targets.isEmpty else { return [] }
      return Set(
        hosts.compactMap { host -> UUID? in
          guard let candidates = targets[host.id] else { return nil }
          let target = host.target
          return candidates.contains { $0.hasSameIdentity(as: target) } ? host.id : nil
        })
    }
  #endif

  func isConnected(_ host: StoredHost) -> Bool {
    sessions.values.contains {
      $0.sourceHostID == host.id && $0.target.hasSameIdentity(as: host.target) && $0.isConnected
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
    newHostGroupID = nil
    editingHostID = nil
    reconnectTarget = nil
    reconnectOptions = nil
    requireCredentialInput = false
    editorTestOnly = false
  }

  func connectSavedHost(
    _ id: UUID, newTab: Bool = false, testOnly: Bool = false, replacingSessionID: UUID? = nil
  ) async {
    guard openingHostID == nil, !isBackgrounded else { return }
    if let replacingSessionID {
      guard selectedSession?.id == replacingSessionID, selectedSession?.isActive == false else {
        return
      }
    }
    guard let library, let host = library.host(id) else {
      operationErrorKey = "storage.error.notFound"
      return
    }
    let target = host.target
    if replacingSessionID != nil, selectedSession?.target.hasSameIdentity(as: target) != true {
      operationErrorKey = "storage.error.conflict"
      return
    }
    let hostRevision = host.syncRevision
    let options = library.connectionOptions(for: id)
    if replacingSessionID == nil && !newTab && !testOnly,
      let active = sessions.first(where: {
        $0.value.sourceHostID == id && $0.value.target.hasSameIdentity(as: target)
          && $0.value.isActive && !$0.value.isConnectionTest
          && $0.value.connectionOptions == options
      })
    {
      selection = active.key
      connectionRevision += 1
      return
    }
    openingHostID = id
    let revision = applicationRevision
    let originatingTab = selection
    defer { openingHostID = nil }
    do {
      let authentication = try await library.authentication(for: host)
      guard selection == originatingTab, tabs.contains(where: { $0.id == originatingTab }) else {
        return
      }
      if let replacingSessionID, selectedSession?.id != replacingSessionID { return }
      guard revision == applicationRevision, !isBackgrounded else {
        operationErrorKey = "ssh.error.backgroundCancelled"
        return
      }
      guard let authentication else {
        requestEditHost(id, requireCredential: true, testOnly: testOnly)
        return
      }
      guard !isBackgrounded, library.host(id)?.target.hasSameIdentity(as: target) == true,
        library.host(id)?.syncRevision == hostRevision
      else {
        throw HostLibraryError.conflict
      }
      try await connectPrepared(
        target: target, authentication: authentication, sourceHostID: id,
        testOnly: testOnly, options: options, newTab: newTab, replacingSessionID: replacingSessionID
      )
    } catch {
      guard selection == originatingTab, tabs.contains(where: { $0.id == originatingTab }) else {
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

  func connectPrepared(
    target: ConnectionTarget, authentication: AuthenticationRequest,
    sourceHostID: UUID?, testOnly: Bool, options: HostConnectionOptions, newTab: Bool = false,
    agentDirectory: URL? = nil, replacingSessionID: UUID? = nil
  ) async throws {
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
    if let jumpID = options.jumpHostID {
      guard let library, let host = library.host(jumpID), jumpID != sourceHostID,
        library.connectionOptions(for: jumpID).jumpHostID == nil
      else { throw HostLibraryError.invalidHost }
      let jumpTarget = host.target
      let jumpRevision = host.syncRevision
      guard let auth = try await library.authentication(for: host) else {
        throw HostLibraryError.jumpCredential
      }
      guard selection == origin, tabs.contains(where: { $0.id == origin }), !isBackgrounded,
        revision == applicationRevision, library.host(jumpID)?.syncRevision == jumpRevision,
        library.host(jumpID)?.target.hasSameIdentity(as: jumpTarget) == true
      else { throw HostLibraryError.conflict }
      var jumpOptions = library.connectionOptions(for: jumpID)
      jumpOptions.filesOnly = true
      let parent = TerminalSession(id: UUID(), target: jumpTarget, connectionOptions: jumpOptions)
      if case .agent(let socket, _) = auth {
        parent.agentAccess = try library.agentAccess(for: jumpID, socketPath: socket)
      }
      parent.onHostKey = { [weak self] in self?.enqueueTrust($0) }
      parent.onAuthentication = { [weak self] id in self?.queueAuthentication(id) }
      parent.onEnded = { [weak self] in self?.removeTrustPrompt(for: $0) }
      let fingerprint = try trustStore.fingerprint(host: jumpTarget.host, port: jumpTarget.port)
      parent.connect(authentication: auth, trustedFingerprint: fingerprint)
      jumpSession = parent
    }
    guard selection == origin, tabs.contains(where: { $0.id == origin }),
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
      guard library?.host(sourceHostID)?.syncRevision == hostRevision,
        library?.host(sourceHostID)?.target.hasSameIdentity(as: target) == true
      else {
        jumpSession?.close()
        throw HostLibraryError.conflict
      }
    }
    if newTab { addTerminal() }
    selectedHostID = sourceHostID
    connect(
      target: target, authentication: authentication, sourceHostID: sourceHostID,
      testOnly: testOnly,
      options: options, jump: jumpSession)
    if selectedSession?.isActive == true { selectedSession?.agentAccess = agentAccess }
  }

  func rememberTrustedHostKey(_ challenge: HostKeyChallenge) throws {
    try trustStore.remember(
      host: challenge.target.host, port: challenge.target.port,
      algorithm: challenge.algorithm, fingerprint: challenge.fingerprint)
  }

  func prepareInlineTestSession(
    target: ConnectionTarget, authentication: AuthenticationRequest,
    sourceHostID: UUID?, options: HostConnectionOptions, agentDirectory: URL? = nil,
    onHostKey: @escaping (HostKeyChallenge) -> Void,
    onAuthentication: @escaping (TerminalSession) -> Void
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
    var jumpSession: TerminalSession?
    if let jumpID = options.jumpHostID {
      guard let library, let host = library.host(jumpID), jumpID != sourceHostID,
        library.connectionOptions(for: jumpID).jumpHostID == nil
      else { throw HostLibraryError.invalidHost }
      guard let jumpAuth = try await library.authentication(for: host) else {
        throw HostLibraryError.jumpCredential
      }
      try Task.checkCancellation()
      var jumpOptions = library.connectionOptions(for: jumpID)
      jumpOptions.filesOnly = true
      let parent = TerminalSession(id: UUID(), target: host.target, connectionOptions: jumpOptions)
      if case .agent(let socket, _) = jumpAuth {
        parent.agentAccess = try library.agentAccess(for: jumpID, socketPath: socket)
      }
      parent.onHostKey = onHostKey
      parent.onAuthentication = { _ in onAuthentication(parent) }
      let jumpFingerprint = try trustStore.fingerprint(
        host: host.target.host, port: host.target.port)
      parent.connect(authentication: jumpAuth, trustedFingerprint: jumpFingerprint)
      jumpSession = parent
    }
    let session = TerminalSession(
      id: UUID(), target: target, sourceHostID: sourceHostID, isConnectionTest: true,
      connectionOptions: options)
    session.agentAccess = agentAccess
    session.onHostKey = onHostKey
    session.onAuthentication = { _ in onAuthentication(session) }
    let fingerprint = try trustStore.fingerprint(host: target.host, port: target.port)
    session.connect(
      authentication: authentication, trustedFingerprint: fingerprint, jump: jumpSession)
    return session
  }

  func requestGroupEditor(_ id: UUID? = nil) {
    editingGroupID = id
    showGroupEditor = true
  }
}
