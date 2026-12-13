import SSHCoreBridge
import SwiftUI

public struct WorkspaceRoot: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @State private var hostEditorDismissed = true
  @State private var groupEditorDismissed = true
  public init() {}

  #if os(macOS)
    private func sessionEndMessage(_ request: WorkspaceState.SessionEndRequest) -> String {
      var lines = [
        request.endpoint,
        preferences.text(
          request.closesTab ? "terminal.end.closeDetail" : "terminal.end.disconnectDetail"),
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
          .alert(
            preferences.text(
              workspace.pendingSessionEnd?.closesTab == true
                ? "terminal.end.close" : "terminal.end.disconnect"),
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
    .sheet(isPresented: $workspace.showQuickConnect) {
      #if os(macOS)
        QuickConnectSheet()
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
          !workspace.showNewHost && !workspace.showGroupEditor && hostEditorDismissed
            && groupEditorDismissed
            ? workspace.trustPrompt : nil
        },
        set: { _ in })
    ) { challenge in HostKeySheet(challenge: challenge) }
    .sheet(
      item: Binding(
        get: {
          !workspace.showNewHost && !workspace.showGroupEditor && hostEditorDismissed
            && groupEditorDismissed
            && workspace.trustPrompt == nil ? workspace.authenticationPrompt : nil
        }, set: { _ in })
    ) { challenge in
      InteractiveAuthenticationSheet(challenge: challenge).id(challenge.id)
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
        workspace.configureMCP(preferences: preferences)
      #endif
      await workspace.library?.retryCredentialCleanup()
    }
    .environment(\.locale, preferences.language.locale)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var windowSize = CGSize(width: 1360, height: 820)

    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.colorScheme) private var scheme

    var body: some View {
      @Bindable var preferences = preferences
      let palette = WorkspacePalette(scheme: scheme)
      let sideLimit = max(200, min(340, (Double(windowSize.width) - 640) / 2))
      let inspectorLimit = max(240, min(360, (Double(windowSize.width) - 600) / 2))
      let bottomLimit = max(160, min(420, Double(windowSize.height) - 410))
      let sidebarWidth = min(preferences.sidebarWidth, sideLimit)
      let leftClusterWidth: CGFloat = preferences.sidebarVisible ? sidebarWidth + 6 : 139

      VStack(spacing: 0) {
        // 1. 顶部全局导航（与红绿灯同行紧邻排列，消除顶部多余空白）
        HStack(spacing: 0) {
          HStack(spacing: 3) {
            Color.clear.frame(width: 78, height: 1)  // Native traffic lights.
            BrandIcon(size: 20).padding(.trailing, 3)
            Button {
              withAnimation(.easeInOut(duration: 0.2)) {
                preferences.sidebarVisible.toggle()
              }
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

            Spacer(minLength: 0)
          }
          .frame(width: leftClusterWidth)
          .animation(.easeInOut(duration: 0.2), value: preferences.sidebarVisible)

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

              Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                  preferences.inspectorVisible.toggle()
                }
              } label: {
                Image(systemName: "sidebar.right")
                  .font(.system(size: 13, weight: .medium))
                  .foregroundStyle(preferences.inspectorVisible ? .primary : .secondary)
                  .frame(width: 26, height: 26)
              }
              .buttonStyle(SidebarButtonStyle())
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
        .background(WindowDragArea(workspace: workspace))

        // 2. 主体布局：左侧无缝侧边栏 + 右侧内嵌圆角工作区卡片
        HStack(spacing: 0) {
          if preferences.sidebarVisible {
            HostSidebar()
              .frame(width: sidebarWidth)
              .transition(.move(edge: .leading))
            ResizableDivider(
              dimension: $preferences.sidebarWidth, axis: .horizontal,
              range: 200...sideLimit, labelKey: "layout.resizeSidebar", showsLine: false)
          }

          HStack(spacing: 0) {
            VStack(spacing: 0) {
              TerminalWorkspace(showTabs: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

              if preferences.filesVisible {
                ResizableDivider(
                  dimension: $preferences.filesHeight, axis: .vertical,
                  range: 160...bottomLimit, direction: -1,
                  labelKey: "layout.resizeFiles")
              }
              FilesPanel()
                .frame(
                  height: preferences.focusMode
                    ? 0
                    : (preferences.filesVisible ? min(preferences.filesHeight, bottomLimit) : 34)
                )
                .clipped()
                .allowsHitTesting(!preferences.focusMode)
                .accessibilityHidden(preferences.focusMode)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if preferences.inspectorVisible {
              ResizableDivider(
                dimension: $preferences.inspectorWidth, axis: .horizontal,
                range: 240...inspectorLimit, direction: -1,
                labelKey: "layout.resizeInspector")
              MonitorPanel()
                .frame(width: min(preferences.inspectorWidth, inspectorLimit))
                .transition(.move(edge: .trailing))
            }
          }
          .background(palette.canvas)
          .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
          .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .strokeBorder(palette.border, lineWidth: 0.9)
          }
          .padding(.leading, preferences.sidebarVisible ? 0 : 8)
          .padding(.trailing, 8)
          .padding(.bottom, 8)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.easeInOut(duration: 0.2), value: preferences.sidebarVisible)
        .animation(.easeInOut(duration: 0.2), value: preferences.filesVisible)
        .animation(.easeInOut(duration: 0.2), value: preferences.inspectorVisible)
      }
      .background(palette.shell)
      .ignoresSafeArea(.container, edges: .top)
      .tint(palette.accent)
      .frame(minWidth: 1040, minHeight: 680)
      .onGeometryChange(for: CGSize.self) {
        $0.size
      } action: { size in
        windowSize = size
        preferences.compactWorkspace = size.width < 1200
      }
      .onChange(
        of: workspace.selectedSession != nil || workspace.selectedSplit != nil, initial: true
      ) { _, active in
        preferences.hasWorkspaceSession = active
      }
      .transaction { transaction in
        if reduceMotion {
          transaction.disablesAnimations = true
          transaction.animation = nil
        }
      }
      .focusedSceneValue(\.sshWorkspaceActive, true)
    }
  }

  struct WindowDragArea: NSViewRepresentable {
    let workspace: WorkspaceState
    func makeNSView(context: Context) -> NSView {
      let view = DragView()
      view.workspace = workspace
      return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private class DragView: NSView {
      weak var workspace: WorkspaceState?
      override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        workspace?.workspaceWindow = window
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
      }

      override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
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

    public var body: some Commands {
      CommandGroup(replacing: .newItem) {
        Button(preferences.text("action.newHost")) { workspace.showNewHost = true }
          .keyboardShortcut("n")
        Button(preferences.text("action.findHost")) {
          preferences.sidebarVisible = true
          workspace.searchFocused = true
        }.keyboardShortcut("k")
        Button(preferences.text("quickConnect.title")) {
          workspace.showQuickConnect = true
        }.keyboardShortcut("p")
        Button(preferences.text("action.newTerminal")) { workspace.addTerminal() }.keyboardShortcut(
          "t")
      }
      CommandGroup(replacing: .appSettings) {
        SettingsLink { Text(verbatim: preferences.text("settings.menu")) }.keyboardShortcut(",")
      }
      CommandGroup(after: .newItem) {
        if workspaceActive == true {
          Button(preferences.text("action.closeTab")) {
            workspace.requestSessionEnd(workspace.selection)
          }
          .keyboardShortcut("w")
        }
      }
      CommandGroup(after: .pasteboard) {
        Button(preferences.text("terminal.find.title")) { workspace.showTerminalFind() }
          .keyboardShortcut("f")
          .disabled(workspaceActive != true || !workspace.canFindTerminal)
      }
      CommandMenu(preferences.text("layout.title")) {
        Button(preferences.text("terminal.split.horizontal")) {
          workspace.splitSelected(axis: .horizontal)
        }.keyboardShortcut("d")
        Button(preferences.text("terminal.split.vertical")) {
          workspace.splitSelected(axis: .vertical)
        }.keyboardShortcut("d", modifiers: [.command, .shift])
        Button(preferences.text("terminal.split.other")) { workspace.focusOtherPane() }
          .keyboardShortcut("]", modifiers: [.command, .option])
          .disabled(workspaceActive != true || workspace.selectedSplit == nil)
        Button(preferences.text("terminal.split.swap")) { workspace.swapSelectedPanes() }
          .keyboardShortcut("s", modifiers: [.command, .option])
          .disabled(workspaceActive != true || workspace.selectedSplit == nil)
        Menu(preferences.text("terminal.split.title")) {
          TerminalSplitMenu().environment(preferences).environment(workspace)
        }
        Divider()
        Button(preferences.text(preferences.focusMode ? "layout.exitFocus" : "layout.enterFocus")) {
          preferences.focusMode.toggle()
        }.keyboardShortcut("f", modifiers: [.command, .shift])
        Toggle(preferences.text("layout.sidebar"), isOn: $preferences.sidebarVisible)
          .keyboardShortcut("b")
        Toggle(preferences.text("layout.inspector"), isOn: $preferences.inspectorVisible)
          .keyboardShortcut("i")
        Toggle(preferences.text("layout.files"), isOn: $preferences.filesVisible).keyboardShortcut(
          "j")
        Divider()
        Button(preferences.text("terminal.tab.previous")) { selectAdjacentTab(offset: -1) }
          .keyboardShortcut("[", modifiers: [.command, .shift])
          .disabled(workspace.tabs.count < 2)
        Button(preferences.text("terminal.tab.next")) { selectAdjacentTab(offset: 1) }
          .keyboardShortcut("]", modifiers: [.command, .shift])
          .disabled(workspace.tabs.count < 2)
        ForEach(1...9, id: \.self) { index in
          Button {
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
      }
    }

    private func selectAdjacentTab(offset: Int) {
      guard workspace.tabs.count > 1,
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
