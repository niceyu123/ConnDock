import SSHCoreBridge
import SwiftUI

public struct WorkspaceRoot: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @State private var hostEditorDismissed = true
  @State private var quickConnectDismissed = true
  @State private var afterQuickConnect: (() -> Void)?
  @State private var afterAssets: (() -> Void)?
  @State private var groupEditorDismissed = true
  public init() {}

  #if os(macOS)
    private func bulkCloseSheet(_ request: WorkspaceState.BulkClose) -> some View {
      VStack(alignment: .leading, spacing: 14) {
        Text(
          verbatim: String(
            format: preferences.text("terminal.tab.closeCount"), request.entries.count)
        )
        .font(.headline)
        Copy("terminal.tab.closeDetail").foregroundStyle(.secondary).fixedSize(
          horizontal: false, vertical: true)
        ScrollView {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(request.entries) { entry in
              VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: entry.tab.displayTitle(preferences)).fontWeight(.medium)
                if let endpoint = entry.endpoint {
                  Text(verbatim: endpoint).foregroundStyle(.secondary)
                }
                if !entry.transfers.isEmpty {
                  Text(
                    verbatim: String(
                      format: preferences.text("terminal.end.transfers"), entry.transfers.count))
                }
                if !entry.forwards.isEmpty {
                  Text(
                    verbatim: String(
                      format: preferences.text("terminal.end.forwards"), entry.forwards.count))
                }
                if !entry.unsaved.isEmpty {
                  Copy("terminal.end.unsavedDownloads").foregroundStyle(.red)
                }
              }
              Divider()
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: min(280, CGFloat(request.entries.count) * 82 + 40))
        HStack {
          Spacer()
          Button(preferences.text("action.cancel")) { workspace.pendingBulkClose = nil }
            .keyboardShortcut(.cancelAction)
          Button(preferences.text("terminal.tab.closeConfirm"), role: .destructive) {
            workspace.confirmBulkClose(request)
          }.accessibilityIdentifier("terminal.confirmBulkClose")
        }
      }.padding(20).frame(width: 460)
    }

    private func sessionEndMessage(_ request: WorkspaceState.SessionEndRequest) -> String {
      var lines = [
        request.endpoint,
        preferences.text(
          !request.unsavedDownloads.isEmpty
            ? "terminal.end.unsavedDownloads"
            : (request.closesTab ? "terminal.end.closeDetail" : "terminal.end.disconnectDetail")),
      ]
      if request.transfers > 0 {
        lines.append(
          String(format: preferences.text("terminal.end.transfers"), Int32(request.transfers)))
      }
      if request.forwards > 0 {
        lines.append(
          String(format: preferences.text("terminal.end.forwards"), Int32(request.forwards)))
      }
      return lines.joined(separator: "\n")
    }
  #endif

  public var body: some View {
    @Bindable var workspace = workspace
    Group {
      #if os(macOS)
        DesktopWorkspace()
          .sheet(item: $workspace.detailTab) { item in
            if let session = workspace.session(for: item.id) { RouteDetails(session: session) }
          }
          .sheet(
            item: $workspace.assetBrowser,
            onDismiss: {
              let action = afterAssets
              afterAssets = nil
              action?()
            }
          ) { browser in
            if let host = workspace.library?.host(browser.id) {
              JumpServerAssets(
                gateway: host, listing: workspace.library?.jumpDirectory.listing(for: host),
                selection: browser.selection,
                local: browser.selection.flatMap { id in
                  workspace.assetRows(for: host).first { $0.id == id && $0.valid }
                }
              ) { asset in
                let revision = host.syncRevision
                let origin = workspace.selectionRevision
                afterAssets = {
                  Task { @MainActor in
                    guard workspace.selectionRevision == origin,
                      workspace.library?.host(browser.id)?.syncRevision == revision
                    else { return }
                    await workspace.connectSavedHost(browser.id, newTab: true, asset: asset)
                  }
                }
              }
            }
          }
          .sheet(item: $workspace.pendingBulkClose) { request in bulkCloseSheet(request) }
          .alert(
            preferences.text(
              workspace.pendingSessionEnd?.unsavedDownloads.isEmpty == false
                ? "terminal.end.discardDownloads"
                : (workspace.pendingSessionEnd?.closesTab == true
                  ? "terminal.end.close" : "terminal.end.disconnect")),
            isPresented: Binding(
              get: { workspace.pendingSessionEnd != nil },
              set: { if !$0 { workspace.pendingSessionEnd = nil } }),
            presenting: workspace.pendingSessionEnd
          ) { request in
            Button(preferences.text("action.cancel"), role: .cancel) {}
            Button(
              preferences.text(request.closesTab ? "action.closeTab" : "action.disconnect"),
              role: .destructive
            ) {
              workspace.confirmEnd(request)
            }
          } message: { request in
            Text(verbatim: sessionEndMessage(request))
          }
          .onChange(of: preferences.rememberJumpPath) { _, enabled in
            if !enabled { workspace.library?.jumpDirectory.clearPaths() }
          }
          .task { await workspace.observeNetwork() }
          .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
          ) { _ in
            workspace.systemWillSleep()
          }
          .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
          ) { _ in
            workspace.systemDidWake()
          }
      #else
        MobileWorkspace()
      #endif
    }
    .sheet(
      isPresented: $workspace.showNewHost,
      onDismiss: {
        workspace.finishHostEditing()
        hostEditorDismissed = true
      }
    ) {
      NewHostSheet(
        host: workspace.editingHostID.flatMap { workspace.library?.host($0) },
        target: workspace.reconnectTarget, requireCredential: workspace.requireCredentialInput,
        testOnly: workspace.editorTestOnly, persistenceAvailable: workspace.library != nil,
        connectionOptions: workspace.reconnectOptions, initialGroupID: workspace.newHostGroupID)
    }
    .sheet(
      isPresented: $workspace.showQuickConnect,
      onDismiss: {
        quickConnectDismissed = true
        let action = afterQuickConnect
        afterQuickConnect = nil
        action?()
      }
    ) {
      #if os(macOS)
        QuickConnectSheet(afterDismiss: $afterQuickConnect)
      #endif
    }
    .sheet(
      isPresented: $workspace.showGroupEditor,
      onDismiss: {
        workspace.editingGroupID = nil
        groupEditorDismissed = true
      }
    ) {
      HostGroupSheet(group: workspace.library?.groups.first { $0.id == workspace.editingGroupID })
    }
    .sheet(
      item: Binding(
        get: {
          !workspace.presentingEditor && quickConnectDismissed && hostEditorDismissed
            && groupEditorDismissed
            ? workspace.trustPrompt : nil
        },
        set: { _ in })
    ) { challenge in HostKeySheet(challenge: challenge) }
    .sheet(
      item: Binding(
        get: {
          !workspace.presentingEditor && quickConnectDismissed && hostEditorDismissed
            && groupEditorDismissed
            && workspace.trustPrompt == nil ? workspace.authenticationPrompt : nil
        }, set: { _ in })
    ) { challenge in
      InteractiveAuthenticationSheet(challenge: challenge).id(challenge.id)
    }
    .sheet(
      item: Binding(
        get: { workspace.loginChoice },
        set: {
          if $0 == nil, let choice = workspace.loginChoice { workspace.cancelMenu(choice.hostID) }
        }
      )
    ) { choice in
      VStack(alignment: .leading, spacing: 12) {
        Copy("jms.chooseLogin").font(.headline)
        Text(verbatim: choice.title).lineLimit(2)
        ForEach(choice.logins, id: \.self) { username in
          Button {
            choice.choose(username)
          } label: {
            Text(verbatim: username).frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        Button(preferences.text("action.cancel")) { workspace.cancelMenu(choice.hostID) }
          .keyboardShortcut(.cancelAction)
      }.padding(20).frame(width: 340)
    }
    .onChange(of: workspace.showQuickConnect) { _, value in
      if value { quickConnectDismissed = false }
    }
    .onChange(of: workspace.showNewHost) { _, value in if value { hostEditorDismissed = false } }
    .onChange(of: workspace.showGroupEditor) { _, value in if value { groupEditorDismissed = false }
    }
    .alert(
      preferences.text("common.error"),
      isPresented: Binding(
        get: { workspace.operationErrorKey != nil },
        set: { if !$0 { workspace.operationErrorKey = nil } }
      )
    ) {
      Button(preferences.text("action.done")) { workspace.operationErrorKey = nil }
    } message: {
      Copy(workspace.operationErrorKey ?? "storage.error.unavailable")
    }
    .task {
      #if os(macOS)
        workspace.sessionPreferences = preferences
        workspace.configureMCP(preferences: preferences)
      #endif
      await workspace.library?.retryCredentialCleanup()
    }
    .environment(\.locale, preferences.language.locale)
    .environment(\.workspaceAccent, preferences.workspaceAccent)
    .preferredColorScheme(preferences.appearance.colorScheme)
  }
}

#if os(macOS)
  import AppKit

  private struct WorkspaceActiveKey: FocusedValueKey { typealias Value = Bool }
  extension FocusedValues {
    fileprivate var sshWorkspaceActive: Bool? {
      get { self[WorkspaceActiveKey.self] }
      set { self[WorkspaceActiveKey.self] = newValue }
    }
  }

  struct DesktopWorkspace: View {
    @Environment(\.workspacePalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState
    @State private var sidebarPreview: Double?
    @State private var inspectorPreview: Double?
    @State private var filesPreview: Double?
    @State private var windowSize = CGSize(width: 1360, height: 820)

    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace

    var body: some View {
      @Bindable var preferences = preferences
      @Bindable var workspace = workspace
      let overview = workspace.selectedTab?.isMonitor == true
      let sideLimit = max(200, min(340, (Double(windowSize.width) - 640) / 2))
      let inspectorLimit = max(240, min(360, (Double(windowSize.width) - 600) / 2))
      let bottomLimit = max(160, min(420, Double(windowSize.height) - 410))
      let sidebarWidth = min(sidebarPreview ?? preferences.sidebarWidth, sideLimit)
      let leftClusterWidth: CGFloat = preferences.sidebarVisible ? sidebarWidth + 6 : 130
      let panelSpring = reduceMotion ? nil : WorkspaceMotion.panel

      VStack(spacing: 0) {
        // 1. 顶部全局导航（与红绿灯同行紧邻排列，消除顶部多余空白）
        HStack(spacing: 0) {
          HStack(spacing: 3) {
            Color.clear.frame(width: 78, height: 1)  // Native traffic lights.
            Button {
              preferences.sidebarVisible.toggle()
            } label: {
              Image(systemName: "sidebar.left")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(preferences.sidebarVisible ? .primary : .secondary)
                .frame(width: 26, height: 26)
            }
            .buttonStyle(SidebarButtonStyle())
            .accessibilityLabel(
              preferences.text(
                preferences.sidebarVisible ? "layout.hideSidebar" : "layout.showSidebar")
            )
            .help(
              preferences.text(
                preferences.sidebarVisible ? "layout.hideSidebar" : "layout.showSidebar")
            )
            .accessibilityIdentifier("toggleSidebar")

            if let service = workspace.mcp, !service.activities.isEmpty {
              MCPActivityButton(service: service)
            } else {
              BrandIcon(size: 18)
            }
            Spacer(minLength: 0)
          }
          .frame(width: leftClusterWidth)
          .animation(panelSpring, value: preferences.sidebarVisible)

          HStack(spacing: 0) {
            TerminalTabBar(toolbarCompact: true)

            Spacer(minLength: 8)

            HStack(spacing: 3) {
              IconButton(
                key: preferences.focusMode ? "layout.exitFocus" : "layout.enterFocus",
                symbol: preferences.focusMode
                  ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                macSize: 26
              ) {
                preferences.focusMode.toggle()
              }
              .buttonStyle(SidebarButtonStyle(selected: preferences.focusMode))
              .foregroundStyle(preferences.focusMode ? .primary : .secondary)
              .accessibilityIdentifier("layout.focusMode")

              IconButton(key: "monitor.overview", symbol: "waveform.path.ecg", macSize: 26) {
                if preferences.inspectorOverview && preferences.inspectorVisible {
                  preferences.inspectorOverview = false
                } else {
                  preferences.showInspectorOverview()
                }
              }
              .buttonStyle(SidebarButtonStyle(selected: preferences.inspectorOverview && !overview))
              .foregroundStyle(.secondary)
              .disabled(overview)
              .accessibilityIdentifier("monitor.showOverview")

              Button {
                preferences.inspectorVisible.toggle()
              } label: {
                Image(systemName: "sidebar.right")
                  .font(.system(size: 13, weight: .medium))
                  .foregroundStyle(preferences.inspectorVisible ? .primary : .secondary)
                  .frame(width: 26, height: 26)
              }
              .buttonStyle(SidebarButtonStyle(selected: preferences.inspectorVisible && !overview))
              .disabled(overview)
              .accessibilityLabel(
                preferences.text(
                  preferences.inspectorVisible ? "layout.hideInspector" : "layout.showInspector")
              )
              .help(
                preferences.text(
                  preferences.inspectorVisible ? "layout.hideInspector" : "layout.showInspector")
              )
              .accessibilityIdentifier("layout.toggleRightPanel")
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.trailing, 10)
          }
        }
        .frame(height: 38)
        .background(WindowDragArea(workspace: workspace, leadingWidth: leftClusterWidth))

        // 2. 主体布局：左侧无缝侧边栏 + 右侧内嵌圆角工作区卡片
        HStack(spacing: 0) {
          if preferences.sidebarVisible {
            HostSidebar()
              .frame(width: sidebarWidth)
              .transition(.move(edge: .leading))
            ResizableDivider(
              dimension: $preferences.sidebarWidth, preview: $sidebarPreview, axis: .horizontal,
              range: 200...sideLimit, labelKey: "layout.resizeSidebar", showsLine: false)
          }

          HStack(spacing: 0) {
            VStack(spacing: 0) {
              TerminalWorkspace(showTabs: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

              if preferences.filesVisible && !overview {
                ResizableDivider(
                  dimension: $preferences.filesHeight, preview: $filesPreview, axis: .vertical,
                  range: 160...bottomLimit, direction: -1,
                  labelKey: "layout.resizeFiles")
              }
              FilesPanel()
                .frame(
                  height: preferences.focusMode || overview
                    ? 0
                    : (preferences.filesVisible
                      ? min(filesPreview ?? preferences.filesHeight, bottomLimit) : 34)
                )
                .clipped()
                .allowsHitTesting(!preferences.focusMode && !overview)
                .accessibilityHidden(preferences.focusMode || overview)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if preferences.inspectorVisible && !overview {
              ResizableDivider(
                dimension: $preferences.inspectorWidth, preview: $inspectorPreview,
                axis: .horizontal,
                range: 240...inspectorLimit, direction: -1,
                labelKey: "layout.resizeInspector")
              Group {
                if preferences.inspectorOverview {
                  InspectorOverview()
                } else {
                  MonitorPanel()
                }
              }
              .frame(width: min(inspectorPreview ?? preferences.inspectorWidth, inspectorLimit))
              .transition(.move(edge: .trailing))
            }
          }
          .background(palette.canvas)
          .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
          .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(palette.border.opacity(0.85), lineWidth: 0.75)
              .allowsHitTesting(false)
          }
          .padding(.leading, preferences.sidebarVisible ? 0 : 8)
          .padding(.trailing, 8)
          .padding(.bottom, 8)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(panelSpring, value: preferences.sidebarVisible)
        .animation(panelSpring, value: preferences.filesVisible)
        .animation(panelSpring, value: preferences.inspectorVisible)
        .animation(panelSpring, value: preferences.focusMode)
        .successFeedback($workspace.saveReceipt, key: "action.saved")
      }
      .background(palette.shell)
      .ignoresSafeArea(.container, edges: .top)
      .tint(palette.accent)
      .frame(minWidth: 1040, minHeight: 680)
      .onGeometryChange(for: CGSize.self) {
        $0.size
      } action: { size in
        windowSize = size
        let compact = size.width < 1200
        if preferences.compactWorkspace != compact { preferences.compactWorkspace = compact }
      }
      .onChange(of: workspace.selectedSession?.connectionOptions.filesOnly == true, initial: true) {
        _, filesOnly in
        preferences.filesOnlySession = filesOnly
      }
      .transaction { transaction in
        if reduceMotion {
          transaction.disablesAnimations = true
          transaction.animation = nil
        }
      }
      .onChange(of: preferences.commandBarPinned) { _, _ in workspace.resetCommandBarOverrides() }
      .focusedSceneValue(\.sshWorkspaceActive, activeState == .key && !workspace.hasActiveModal)
    }
  }

  struct WindowDragArea: NSViewRepresentable {
    let workspace: WorkspaceState
    let leadingWidth: CGFloat
    func makeNSView(context: Context) -> NSView {
      let view = DragView()
      view.workspace = workspace
      return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
      (nsView as? DragView)?.leadingWidth = leadingWidth
    }

    private class DragView: NSView {
      weak var workspace: WorkspaceState?
      var leadingWidth: CGFloat = 0
      override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        workspace?.workspaceWindow = window
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
      }

      override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // AppKit can resolve the window's Close item before the SwiftUI tab command.
        // Handle only this workspace, leaving sheets and Settings to their own windows.
        if event.type == .keyDown, event.charactersIgnoringModifiers == "w",
          event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
          let workspace, workspace.acceptsWorkspaceCommands, window === workspace.workspaceWindow,
          workspace.tabs.count > 1 || workspace.selectedTab?.isWelcome != true
        {
          if !event.isARepeat { workspace.requestSessionEnd(workspace.selection) }
          return true
        }
        return super.performKeyEquivalent(with: event)
      }

      override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        // Even a full strip leaves a separate background beside the brand.
        // Only hand off presses that began in that space, never a tab drag.
        let protected = !window.isMovable
        guard !protected || convert(event.locationInWindow, from: nil).x < leadingWidth else {
          return
        }
        if event.clickCount < 2 {
          if protected { window.isMovable = true }
          window.performDrag(with: event)
          if protected { window.isMovable = false }
        } else {
          super.mouseDown(with: event)
        }
      }
    }
  }

  public struct WorkspaceCommands: Commands {
    @FocusedValue(\.sshWorkspaceActive) private var workspaceActive
    @Bindable private var preferences: AppPreferences
    @Bindable private var workspace: WorkspaceState

    public init(preferences: AppPreferences, workspace: WorkspaceState) {
      self.preferences = preferences
      self.workspace = workspace
    }

    private var enabled: Bool { workspaceActive == true && workspace.acceptsWorkspaceCommands }

    public var body: some Commands {
      CommandGroup(replacing: .newItem) {
        Group {
          Button(preferences.text("action.newHost")) {
            guard enabled else { return }
            workspace.showNewHost = true
          }
          .keyboardShortcut("n")
          Button(preferences.text("action.findHost")) {
            guard enabled else { return }
            preferences.sidebarVisible = true
            workspace.searchFocused = true
          }.keyboardShortcut("k")
          Button(preferences.text("quickConnect.title")) {
            guard enabled else { return }
            workspace.showQuickConnect = true
          }.keyboardShortcut("p")
          Button(preferences.text("action.newTerminal")) {
            guard enabled else { return }
            workspace.addTerminal()
          }.keyboardShortcut(
            "t")
        }.disabled(!enabled)
      }
      CommandGroup(replacing: .appSettings) {
        SettingsLink { Text(verbatim: preferences.text("settings.menu")) }.keyboardShortcut(",")
      }
      CommandGroup(after: .newItem) {
        if enabled, workspace.tabs.count > 1 || workspace.selectedTab?.isWelcome != true {
          Button(preferences.text("action.closeTab")) {
            guard enabled else { return }
            workspace.requestSessionEnd(workspace.selection)
          }
          .keyboardShortcut("w")
        }
      }
      CommandGroup(after: .pasteboard) {
        Button(preferences.text("terminal.find.title")) {
          guard enabled else { return }
          workspace.showTerminalFind()
        }
        .keyboardShortcut("f")
        .disabled(!enabled || !workspace.canFindTerminal)
      }
      CommandMenu(preferences.text("layout.title")) {
        Group {
          Button(preferences.text("terminal.split.horizontal")) {
            guard enabled else { return }
            workspace.splitSelected(axis: .horizontal)
          }.keyboardShortcut("d")
            .disabled(workspace.selectedTab?.isMonitor == true)
          Button(preferences.text("terminal.split.vertical")) {
            guard enabled else { return }
            workspace.splitSelected(axis: .vertical)
          }.keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(workspace.selectedTab?.isMonitor == true)
          Button(preferences.text("terminal.split.other")) {
            guard enabled else { return }
            workspace.focusOtherPane()
          }
          .keyboardShortcut("]", modifiers: [.command, .option])
          .disabled(workspace.selectedSplit == nil)
          Button(preferences.text("terminal.split.swap")) {
            guard enabled else { return }
            workspace.swapSelectedPanes()
          }
          .keyboardShortcut("s", modifiers: [.command, .option])
          .disabled(workspace.selectedSplit == nil)
          Button(
            preferences.text(
              workspace.isPaneZoomed ? "terminal.split.restore" : "terminal.split.zoom")
          ) {
            guard enabled else { return }
            workspace.togglePaneZoom(workspace.selection)
          }.keyboardShortcut(.return, modifiers: [.command, .shift])
            .disabled(workspace.selectedSplit == nil)
          Menu(preferences.text("terminal.split.title")) {
            TerminalSplitMenu().environment(preferences).environment(workspace)
          }
          .disabled(workspace.selectedTab?.isMonitor == true)
          Divider()
          Button(preferences.text(preferences.focusMode ? "layout.exitFocus" : "layout.enterFocus"))
          {
            preferences.focusMode.toggle()
          }.keyboardShortcut("f", modifiers: [.command, .shift])
          Toggle(preferences.text("layout.sidebar"), isOn: $preferences.sidebarVisible)
            .keyboardShortcut("b")
          Toggle(preferences.text("layout.inspector"), isOn: $preferences.inspectorVisible)
            .keyboardShortcut("i")
            .disabled(workspace.selectedTab?.isMonitor == true)
          Toggle(preferences.text("layout.files"), isOn: $preferences.filesVisible)
            .keyboardShortcut("j")
            .disabled(workspace.selectedTab?.isMonitor == true)
          Divider()
          Button(preferences.text("terminal.commandInput.title")) {
            guard enabled, let session = workspace.commandBarSession else { return }
            session.commandBarOverride = !session.showsCommandBar(
              pinned: preferences.commandBarPinned)
          }
          .keyboardShortcut("j", modifiers: [.command, .shift])
          .disabled(workspace.commandBarSession == nil)
          Button(preferences.text("terminal.tab.previous")) { selectAdjacentTab(offset: -1) }
            .keyboardShortcut("[", modifiers: [.command, .shift])
            .disabled(workspace.tabs.count < 2)
          Button(preferences.text("terminal.tab.next")) { selectAdjacentTab(offset: 1) }
            .keyboardShortcut("]", modifiers: [.command, .shift])
            .disabled(workspace.tabs.count < 2)
          ForEach(1...9, id: \.self) { index in
            Button {
              guard enabled else { return }
              selectTab(number: index)
            } label: {
              Text(verbatim: "\(preferences.text("terminal.tab")) \(index)")
            }
            .keyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
            .disabled(workspace.tabs.count < 2 || (index < 9 && index > workspace.tabs.count))
          }
          Divider()
          Button(preferences.text("terminal.font.increase")) { preferences.terminalFontSize += 1 }
            .keyboardShortcut("=", modifiers: .command)
            .disabled(preferences.terminalFontSize >= 24)
          Button(preferences.text("terminal.font.decrease")) { preferences.terminalFontSize -= 1 }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(preferences.terminalFontSize <= 10)
          Button(preferences.text("terminal.font.reset")) { preferences.terminalFontSize = 13 }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(preferences.terminalFontSize == 13)
          Divider()
          Button(preferences.text("layout.reset")) { preferences.resetLayout() }
        }.disabled(!enabled)
      }
    }

    private func selectAdjacentTab(offset: Int) {
      guard enabled, workspace.tabs.count > 1,
        let current = workspace.tabs.firstIndex(where: { $0.id == workspace.selection })
      else { return }
      let next = (current + offset + workspace.tabs.count) % workspace.tabs.count
      workspace.activateTerminal(workspace.tabs[next].id)
    }

    private func selectTab(number: Int) {
      guard !workspace.tabs.isEmpty else { return }
      let index = number == 9 ? workspace.tabs.count - 1 : number - 1
      guard workspace.tabs.indices.contains(index) else { return }
      workspace.activateTerminal(workspace.tabs[index].id)
    }
  }
#endif
