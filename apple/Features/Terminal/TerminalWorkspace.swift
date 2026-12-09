import SwiftUI

struct TerminalWorkspace: View {
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.horizontalSizeClass) private var sizeClass
  var showTabs = true
  var compact = false
  @State private var splitRatio = 0.5
  @State private var dragStart: Double?

  private struct FocusContext: Equatable {
    let selection: UUID
    let split: TerminalSplit?
    let supportsSplit: Bool
  }

  private var supportsSplit: Bool {
    #if os(macOS)
      true
    #else
      sizeClass == .regular
    #endif
  }

  var body: some View {
    VStack(spacing: 0) {
      if showTabs { TerminalTabBar() }
      if supportsSplit, let split = workspace.selectedSplit {
        #if os(macOS)
          if split.axis == .horizontal {
            HSplitView { panes }
          } else {
            VSplitView { panes }
          }
        #else
          GeometryReader { geometry in
            let horizontal = split.axis == .horizontal
            let length = horizontal ? geometry.size.width : geometry.size.height
            let layout =
              horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
              if let first = workspace.visibleTerminalTabs.first {
                TerminalPane(tab: first, compact: compact, showsPaneHeader: true)
                  .frame(
                    width: horizontal ? max(0, length - 12) * splitRatio : nil,
                    height: horizontal ? nil : max(0, length - 12) * splitRatio)
              }
              mobileDivider(horizontal: horizontal, length: length)
              if let last = workspace.visibleTerminalTabs.last {
                TerminalPane(tab: last, compact: compact, showsPaneHeader: true)
                  .frame(maxWidth: .infinity, maxHeight: .infinity)
              }
            }
          }
        #endif
      } else if let tab = workspace.selectedTab {
        TerminalPane(tab: tab, compact: compact)
      }
      #if os(macOS)
        if let session = workspace.selectedSession, !session.connectionOptions.filesOnly,
          !session.isConnectionTest
        {
          TerminalCommandBar(tabID: workspace.selection, session: session)
            .id(session.id)
        }
      #endif
    }
    .task(
      id: FocusContext(
        selection: workspace.selection, split: workspace.selectedSplit, supportsSplit: supportsSplit
      )
    ) {
      let selected = workspace.selection
      await Task.yield()
      guard !Task.isCancelled, workspace.selection == selected,
        !workspace.showNewHost, !workspace.showQuickConnect, !workspace.showGroupEditor,
        workspace.trustPrompt == nil,
        workspace.terminalFindRequest == nil
      else { return }
      workspace.activateTerminal(selected)
    }
  }

  @ViewBuilder private var panes: some View {
    ForEach(workspace.visibleTerminalTabs) { tab in
      TerminalPane(tab: tab, compact: compact, showsPaneHeader: true)
        .frame(minWidth: 160, maxWidth: .infinity, minHeight: 100, maxHeight: .infinity)
        .id(tab.id)
    }
  }

  #if os(iOS)
    private func mobileDivider(horizontal: Bool, length: CGFloat) -> some View {
      Rectangle().fill(Color.secondary.opacity(0.2))
        .frame(width: horizontal ? 12 : nil, height: horizontal ? nil : 12)
        .overlay {
          Capsule().fill(.secondary)
            .frame(width: horizontal ? 3 : 32, height: horizontal ? 32 : 3)
        }
        .contentShape(Rectangle())
        .gesture(
          DragGesture().onChanged { value in
            if dragStart == nil { dragStart = splitRatio }
            let distance = horizontal ? value.translation.width : value.translation.height
            splitRatio = min(0.8, max(0.2, (dragStart ?? 0.5) + distance / max(1, length - 12)))
          }.onEnded { _ in dragStart = nil }
        )
        .accessibilityLabel(Text("terminal.split.resize", bundle: .module))
        .accessibilityAdjustableAction { direction in
          splitRatio = min(0.8, max(0.2, splitRatio + (direction == .increment ? 0.1 : -0.1)))
        }
    }
  #endif
}

#if os(macOS)
  private struct TerminalCommandBar: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.colorScheme) private var scheme
    @FocusState private var inputFocused: Bool
    @State private var showHistory = false
    @State private var historyIndex: Int?
    @State private var draftBeforeHistory = ""
    @State private var applyingHistory = false
    let tabID: UUID
    @Bindable var session: TerminalSession

    private var isCurrent: Bool {
      workspace.selection == tabID && workspace.selectedSession?.id == session.id
    }

    var body: some View {
      let terminalScheme = preferences.terminalTheme.resolvedScheme(appScheme: scheme)
      let palette = WorkspacePalette(scheme: terminalScheme)
      let terminalBackground = Color(
        nsColor: MacTerminalPalette(
          scheme: terminalScheme, preset: preferences.terminalColorPreset
        ).background)
      let pillFill =
        terminalScheme == .dark
        ? Color(red: 0.11, green: 0.12, blue: 0.14).opacity(0.95)
        : Color.white.opacity(0.96)
      let pillBorder =
        inputFocused
        ? palette.accentText.opacity(0.6)
        : (terminalScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.10))
      let command = session.commandDraft
      let hasCommand = TerminalInput.command(command) != nil
      let invalidCommand =
        !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !hasCommand
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 4) {
          Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(session.canSendInput ? .primary : .secondary)
            .accessibilityHidden(true)

          TextField(
            preferences.text("terminal.commandInput.title"), text: $session.commandDraft,
            prompt: Text(
              verbatim: preferences.text(
                session.canSendInput ? "terminal.commandInput.prompt" : session.statusKey))
          )
          .textFieldStyle(.plain)
          .autocorrectionDisabled()
          .font(.system(size: 12, design: .monospaced))
          .focused($inputFocused)
          .onSubmit(submit)
          .onKeyPress(.upArrow) {
            guard inputFocused, isCurrent, session.canSendInput else { return .ignored }
            return stepHistory(older: true) ? .handled : .ignored
          }
          .onKeyPress(.downArrow) {
            guard inputFocused, isCurrent, session.canSendInput else { return .ignored }
            return stepHistory(older: false) ? .handled : .ignored
          }
          .onKeyPress(.escape) {
            guard inputFocused, isCurrent else { return .ignored }
            inputFocused = false
            workspace.activateTerminal(tabID)
            return .handled
          }
          .disabled(!session.canSendInput)
          .accessibilityIdentifier("terminalCommandInput")

          if !command.isEmpty && session.canSendInput {
            Button {
              session.commandDraft = ""
              historyIndex = nil
            } label: {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(preferences.text("sftp.clearFilter"))
          }

          HStack(spacing: 2) {
            Button(action: submit) {
              Image(systemName: "arrow.up")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(
                  session.canSendInput && hasCommand ? palette.onPrimaryButton : .secondary
                )
                .frame(width: 22, height: 22)
                .background(
                  session.canSendInput && hasCommand ? palette.primaryButton : palette.raised,
                  in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(preferences.text("terminal.commandInput.send"))
            .help(preferences.text("terminal.commandInput.send"))
            .disabled(!session.canSendInput || !hasCommand)
            .accessibilityIdentifier("terminalCommandSend")

            Rectangle()
              .fill(palette.border)
              .frame(width: 1, height: 13)
              .padding(.horizontal, 2)

            IconButton(
              key: session.isActive ? "action.disconnect" : "ssh.action.reconnect",
              symbol: "bolt.fill",
              macSize: 22
            ) {
              guard isCurrent else { return }
              if session.isActive {
                workspace.disconnectSelected()
              } else {
                workspace.requestReconnect()
              }
            }
            .buttonStyle(SidebarButtonStyle())
            .font(.system(size: 12))
            .foregroundStyle(
              session.isConnected
                ? Color.green
                : (session.isActive ? Color.orange : Color.red.opacity(0.9))
            )
            .disabled(!session.isActive && workspace.openingHostID != nil)
            .accessibilityIdentifier(session.isActive ? "terminalDisconnect" : "terminalReconnect")

            IconButton(
              key: "terminal.history.title", symbol: "clock.arrow.circlepath", macSize: 22
            ) {
              showHistory.toggle()
            }
            .buttonStyle(SidebarButtonStyle(selected: showHistory))
            .font(.system(size: 11.5))
            .foregroundStyle(showHistory ? .primary : .secondary)
            .accessibilityIdentifier("terminalCommandHistory")
            .popover(isPresented: $showHistory, arrowEdge: .top) {
              SessionCommandHistoryPopover(session: session) { selected in
                applyingHistory = true
                session.commandDraft = selected
                historyIndex = nil
                showHistory = false
                inputFocused = true
              }
            }

            Menu {
              if workspace.commandLibrary.commands.isEmpty {
                Text(verbatim: preferences.text("commands.empty"))
              } else {
                ForEach(workspace.commandLibrary.commands) { item in
                  Button {
                    guard isCurrent, session.canSendInput else { return }
                    applyingHistory = true
                    session.commandDraft = item.command
                    historyIndex = nil
                    inputFocused = true
                  } label: {
                    Text(verbatim: "\(item.name) — \(item.command)")
                  }
                }
              }
            } label: {
              Image(systemName: "list.bullet.rectangle")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .modifier(SidebarHighlight())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(.secondary)
            .fixedSize()
            .disabled(!session.canSendInput)
            .accessibilityLabel(preferences.text("commands.title"))
            .help(preferences.text("commands.title"))

            IconButton(key: "terminal.commandInput.copy", symbol: "doc.on.doc", macSize: 22) {
              guard isCurrent, session.surface.view.selectionActive else { return }
              session.surface.view.copy(session.surface.view)
            }
            .buttonStyle(SidebarButtonStyle())
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)

            IconButton(
              key: "terminal.commandInput.paste", symbol: "doc.on.clipboard", macSize: 22
            ) {
              guard isCurrent, session.canSendInput else { return }
              workspace.activateTerminal(tabID)
              session.surface.view.paste(session.surface.view)
            }
            .buttonStyle(SidebarButtonStyle())
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .disabled(!session.canSendInput)

            IconButton(key: "terminal.find.title", symbol: "magnifyingglass", macSize: 22) {
              guard isCurrent else { return }
              workspace.showTerminalFind()
            }
            .buttonStyle(SidebarButtonStyle())
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .disabled(!workspace.canFindTerminal)

            IconButton(
              key: "terminal.commandInput.latest", symbol: "arrow.down.to.line", macSize: 22
            ) {
              guard isCurrent else { return }
              session.surface.view.scrollTo(row: .max)
            }
            .buttonStyle(SidebarButtonStyle())
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .disabled(session.receivedBytes == 0)

            IconButton(
              key: preferences.filesVisible ? "layout.hideFiles" : "layout.showFiles",
              symbol: "rectangle.bottomthird.inset.filled",
              macSize: 22
            ) {
              withAnimation(.easeInOut(duration: 0.2)) {
                preferences.filesVisible.toggle()
              }
            }
            .buttonStyle(SidebarButtonStyle())
            .font(.system(size: 11.5))
            .foregroundStyle(preferences.filesVisible ? .primary : .secondary)
          }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, minHeight: 34)
        .background(pillFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(pillBorder, lineWidth: 1)
        }
        .shadow(
          color: Color.black.opacity(terminalScheme == .dark ? 0.55 : 0.10),
          radius: 8, x: 0, y: 3)
        if invalidCommand {
          Copy("terminal.commandInput.invalid")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.leading, 10)
        }
      }
      .environment(\.colorScheme, terminalScheme)
      .font(.callout)
      .controlSize(.small)
      .padding(.horizontal, 14)
      .padding(.top, 6)
      .padding(.bottom, 10)
      .background(terminalBackground)
      .task {
        if !workspace.commandLibrary.isLoaded {
          await workspace.commandLibrary.load()
        }
      }
      .onChange(of: session.commandDraft) { _, _ in
        if applyingHistory {
          applyingHistory = false
        } else {
          historyIndex = nil
        }
      }
      .onChange(of: session.canSendInput) { _, canSend in
        if !canSend {
          session.commandDraft = ""
          historyIndex = nil
        }
      }
    }

    private func stepHistory(older: Bool) -> Bool {
      let history = session.commandHistory
      guard !history.isEmpty else { return false }
      if older {
        if let current = historyIndex {
          let next = min(history.count - 1, current + 1)
          historyIndex = next
          applyingHistory = true
          session.commandDraft = history[next]
        } else {
          draftBeforeHistory = session.commandDraft
          historyIndex = 0
          applyingHistory = true
          session.commandDraft = history[0]
        }
        return true
      } else {
        guard let current = historyIndex else { return false }
        if current == 0 {
          historyIndex = nil
          applyingHistory = true
          session.commandDraft = draftBeforeHistory
        } else {
          let next = current - 1
          historyIndex = next
          applyingHistory = true
          session.commandDraft = history[next]
        }
        return true
      }
    }

    private func submit() {
      guard isCurrent, session.canSendInput,
        let bytes = TerminalInput.command(session.commandDraft)
      else {
        return
      }
      session.recordCommand(session.commandDraft)
      session.commandDraft = ""
      historyIndex = nil
      draftBeforeHistory = ""
      session.surface.view.scrollTo(row: .max)
      session.send(bytes)
    }
  }

  private struct SessionCommandHistoryPopover: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.colorScheme) private var scheme
    let session: TerminalSession
    let onSelect: (String) -> Void
    @State private var filter = ""
    @State private var savedCommand: String?

    private var filtered: [String] {
      let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !query.isEmpty else { return session.commandHistory }
      return session.commandHistory.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
      let palette = WorkspacePalette(scheme: scheme)
      VStack(spacing: 0) {
        HStack(spacing: 8) {
          Copy("terminal.history.title")
            .font(.system(size: 12, weight: .semibold))
          Spacer()
          if !session.commandHistory.isEmpty {
            Button(preferences.text("terminal.history.clear")) {
              session.clearCommandHistory()
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.panel)

        Rectangle().fill(palette.border).frame(height: 1)

        if session.commandHistory.isEmpty {
          EmptyPanel(
            symbol: "clock.arrow.circlepath", title: "terminal.history.empty",
            detail: "terminal.history.emptyDetail", compact: true)
        } else {
          HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
            TextField(preferences.text("terminal.history.search"), text: $filter)
              .textFieldStyle(.plain)
              .font(.system(size: 11.5))
              .autocorrectionDisabled()
          }
          .padding(.horizontal, 8)
          .frame(height: 26)
          .background(palette.raised, in: RoundedRectangle(cornerRadius: 6))
          .padding(8)

          Rectangle().fill(palette.border).frame(height: 1)

          if filtered.isEmpty {
            Copy("sftp.noFilterResults")
              .font(.caption)
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          } else {
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(Array(filtered.enumerated()), id: \.offset) { _, cmd in
                  HStack(spacing: 6) {
                    Button {
                      onSelect(cmd)
                    } label: {
                      Text(verbatim: cmd)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if workspace.commandLibrary.isLoaded {
                      IconButton(
                        key: "commands.add",
                        symbol: savedCommand == cmd ? "checkmark" : "star",
                        macSize: 20
                      ) {
                        Task {
                          let title = String(cmd.prefix(32))
                          let item = SavedCommand(name: title, command: cmd)
                          if await workspace.commandLibrary.save(item) {
                            savedCommand = cmd
                            try? await Task.sleep(for: .seconds(1.2))
                            if savedCommand == cmd { savedCommand = nil }
                          }
                        }
                      }
                      .buttonStyle(SidebarButtonStyle())
                      .font(.system(size: 10.5))
                      .foregroundStyle(savedCommand == cmd ? .green : .secondary)
                    }
                  }
                  .padding(.horizontal, 8)
                  .padding(.vertical, 5)
                  .modifier(SidebarHighlight())
                }
              }
              .padding(6)
            }
          }
        }

        Rectangle().fill(palette.border).frame(height: 1)
        HStack(spacing: 5) {
          Image(systemName: "lock.shield")
            .font(.system(size: 9.5))
          Copy("terminal.history.memoryOnly")
            .font(.caption2)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.panel)
      }
      .frame(width: 340, height: 290)
      .background(palette.listBackground)
      .preferredColorScheme(preferences.appearance.colorScheme)
    }
  }
#endif

struct TerminalSplitMenu: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace

  var body: some View {
    ForEach(TerminalSplitAxis.allCases, id: \.rawValue) { axis in
      Button {
        workspace.splitSelected(axis: axis)
      } label: {
        SymbolLabel(key: axis.key, symbol: axis.symbol)
      }
    }
    if workspace.tabs.count > 1 {
      Menu(preferences.text("terminal.split.existing")) {
        ForEach(workspace.tabs.filter { $0.id != workspace.selection }) { tab in
          Button {
            workspace.splitSelected(
              with: tab.id, axis: workspace.selectedSplit?.axis ?? .horizontal)
          } label: {
            if let title = tab.title {
              Text(verbatim: title)
            } else if tab.isWelcome {
              Copy("terminal.disconnected")
            } else {
              Text(verbatim: "\(preferences.text("terminal.tab")) \(tab.ordinal)")
            }
          }
        }
      }
    }
    Button(preferences.text("terminal.split.join")) { workspace.joinSelectedSplit() }
      .disabled(workspace.selectedSplit == nil)
  }
}

private struct TerminalPane: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  let tab: WorkspaceTab
  var compact = false
  var showsPaneHeader = false

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    let terminalScheme = preferences.terminalTheme.resolvedScheme(appScheme: scheme)
    #if os(macOS)
      let terminalBackground = Color(
        nsColor: MacTerminalPalette(
          scheme: terminalScheme, preset: preferences.terminalColorPreset
        ).background)
    #else
      let terminalBackground = WorkspacePalette(scheme: terminalScheme).terminal
    #endif
    let session = workspace.session(for: tab.id)

    VStack(spacing: 0) {
      if showsPaneHeader { paneHeader }

      if tab.id == workspace.selection, let request = workspace.terminalFindRequest,
        let terminal = workspace.terminalFindView
      {
        TerminalFindBar(terminal: terminal, request: request, close: workspace.dismissTerminalFind)
          .background(palette.panel)
        Divider()
      }

      if let session, session.isActive {
        let envBadge = session.connectionOptions.environmentBadge
        VStack(spacing: 0) {
          if envBadge == .production {
            Rectangle().fill(Color.red).frame(height: 2)
          }
          HStack(spacing: 8) {
            Circle()
              .fill(session.isConnected ? Color.green : Color.orange)
              .frame(width: 6.5, height: 6.5)
            Copy(session.statusKey)
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(session.isConnected ? Color.secondary : Color.orange)
              .accessibilityIdentifier("connectionStatus")
            if let envBadge {
              Copy(envBadge.titleKey)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(envBadge.tintColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(
                  envBadge.tintColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4)
                )
                .accessibilityIdentifier("terminalEnvironmentBadge")
            }
            if session.connectionOptions.bastionMode {
              HStack(spacing: 3) {
                Image(systemName: "shield.lefthalf.filled")
                  .font(.system(size: 9.5))
                Copy("host.bastionMode.badge")
                  .font(.system(size: 10, weight: .medium))
              }
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5.5)
              .padding(.vertical, 1.5)
              .background(palette.raised, in: RoundedRectangle(cornerRadius: 4))
            }
            Text(
              verbatim: "\(session.target.username)@\(session.target.host):\(session.target.port)"
            )
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.primary)
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 4))
            if let remoteTitle = session.remoteTitle, remoteTitle != session.target.title {
              Text(verbatim: remoteTitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            #if os(macOS)
              Menu {
                TerminalSplitMenu()
              } label: {
                Image(systemName: "rectangle.split.2x1")
                  .font(.system(size: 12))
                  .foregroundStyle(.secondary)
                  .frame(width: 24, height: 24)
                  .modifier(SidebarHighlight())
              }
              .menuStyle(.borderlessButton)
              .menuIndicator(.hidden)
              .fixedSize()
              .accessibilityLabel(preferences.text("terminal.split.title"))
              .help(preferences.text("terminal.split.title"))
            #endif
            if session.connectionOptions.filesOnly {
              IconButton(key: "action.disconnect", symbol: "bolt.fill", macSize: 24) {
                workspace.selection = tab.id
                workspace.disconnectSelected()
              }
              #if os(macOS)
                .buttonStyle(SidebarButtonStyle())
              #endif
              .font(.system(size: 11.5))
              .foregroundStyle(session.isConnected ? Color.green : Color.orange)
              .accessibilityIdentifier("terminalDisconnect")
            }
          }
          .padding(.horizontal, 10)
          .frame(height: 32)
          .background(palette.panel)
        }
        Rectangle().fill(palette.border).frame(height: 1)
      } else if let session, !session.isConnectionTest {
        HStack(spacing: 8) {
          Circle()
            .fill(session.state == .failed ? Color.red : Color.secondary.opacity(0.55))
            .frame(width: 6.5, height: 6.5)
          Copy(session.statusKey)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.primary)
          Text(verbatim: "\(session.target.username)@\(session.target.host):\(session.target.port)")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
          Spacer(minLength: 4)
          if session.connectionOptions.filesOnly {
            IconButton(key: "ssh.action.reconnect", symbol: "bolt.fill", macSize: 24) {
              workspace.selection = tab.id
              workspace.requestReconnect()
            }
            #if os(macOS)
              .buttonStyle(SidebarButtonStyle())
            #endif
            .font(.system(size: 11.5))
            .foregroundStyle(Color.red.opacity(0.9))
            .disabled(workspace.openingHostID != nil)
            .accessibilityIdentifier("terminalBannerReconnect")
          }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(palette.panel)
        Rectangle().fill(palette.border).frame(height: 1)
      }

      if let key = session?.localErrorKey ?? session?.failure?.localizationKey {
        HStack {
          Image(systemName: "exclamationmark.triangle")
          Copy(key).fixedSize(horizontal: false, vertical: true)
          Spacer()
        }
        .font(.callout).foregroundStyle(.red).padding(10).background(palette.panel)
        .accessibilityIdentifier("terminalError")
        Divider()
      }

      GeometryReader { geometry in
        ZStack {
          if session?.connectionOptions.filesOnly == true {
            VStack(spacing: 14) {
              EmptyPanel(
                symbol: "folder.badge.gearshape", title: "host.filesOnly",
                detail: "host.filesOnlyDetail", compact: true)
              Button(preferences.text("sftp.files")) {
                workspace.selection = tab.id
                #if os(macOS)
                  preferences.filesVisible = true
                #else
                  workspace.presentedTool = .files
                #endif
              }
              .buttonStyle(.bordered).disabled(session?.isConnected != true)
            }
          } else if session != nil {
            NativeTerminalView(
              scheme: terminalScheme, accessibilityText: preferences.text("terminal.nativeCanvas"),
              session: session, fontSize: CGFloat(preferences.terminalFontSize),
              font: preferences.terminalFont,
              preset: preferences.terminalColorPreset,
              copyOnSelect: preferences.terminalCopyOnSelect,
              onRequestFind: {
                workspace.selection = tab.id
                workspace.showTerminalFind()
              },
              localizedText: { preferences.text($0) }
            )
            .id(session?.id.uuidString ?? "empty.\(tab.id.uuidString)")
            .accessibilityIdentifier("sshTerminal")
            #if os(macOS)
              .padding(.leading, 12)
              .padding(.top, 8)
            #endif
          } else {
            ScrollView {
              VStack(spacing: 18) {
                ZStack {
                  RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(palette.raised)
                    .frame(width: 68, height: 68)
                    .overlay {
                      RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                    }
                  Text(verbatim: ">_")
                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.accentText)
                }
                VStack(spacing: 6) {
                  Copy("terminal.ready")
                    .font(compact ? .title3.weight(.bold) : .title2.weight(.bold))
                    .foregroundStyle(.primary)
                  Copy("terminal.emptyDetail")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 340)
                }
                HStack(spacing: 10) {
                  Button {
                    workspace.selection = tab.id
                    workspace.showNewHost = true
                  } label: {
                    HStack(spacing: 6) {
                      Image(systemName: "plus").font(.system(size: 11, weight: .bold))
                      Copy("action.newHost").font(.system(size: 12.5, weight: .medium))
                      Text(verbatim: "⌘N")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1.5)
                        .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .foregroundStyle(palette.onPrimaryButton)
                    .background(palette.primaryButton, in: RoundedRectangle(cornerRadius: 8))
                  }
                  .buttonStyle(.plain)
                  .accessibilityIdentifier("terminalNewHost")

                  #if os(macOS)
                    Button {
                      workspace.showQuickConnect = true
                    } label: {
                      HStack(spacing: 6) {
                        Image(systemName: "bolt.horizontal")
                          .font(.system(size: 11, weight: .semibold))
                        Copy("quickConnect.directConnect").font(
                          .system(size: 12.5, weight: .medium))
                        Text(verbatim: "⌘P")
                          .font(.system(size: 10, weight: .medium, design: .rounded))
                          .foregroundStyle(.secondary)
                          .padding(.horizontal, 4.5)
                          .padding(.vertical, 1.5)
                          .background(
                            palette.border.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                      }
                      .padding(.horizontal, 13)
                      .frame(height: 32)
                      .foregroundStyle(.primary)
                      .background(palette.raised, in: RoundedRectangle(cornerRadius: 8))
                      .overlay {
                        RoundedRectangle(cornerRadius: 8)
                          .strokeBorder(palette.border, lineWidth: 0.85)
                      }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("terminalQuickConnect")
                  #endif
                }
                Copy("ssh.readyNotice")
                  .font(.caption)
                  .foregroundStyle(.tertiary)
                  .padding(.top, 2)
              }
              .padding(24)
              .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
          }

          if session?.isActive == true && session?.isConnected == false {
            VStack(spacing: 12) {
              ProgressView()
              Copy(session?.statusKey ?? "ssh.state.connecting")
              Button(preferences.text("action.cancel")) {
                workspace.selection = tab.id
                workspace.disconnectSelected()
              }
            }.padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
          }
        }
      }
      .background(terminalBackground)
      .accessibilityIdentifier(
        terminalScheme == .dark ? "terminalCanvas.dark" : "terminalCanvas.light")
    }
    .background(terminalBackground)
  }

  private var paneHeader: some View {
    let palette = WorkspacePalette(scheme: scheme)
    let isActive = workspace.selection == tab.id
    return HStack(spacing: 8) {
      Button {
        workspace.activateTerminal(tab.id)
      } label: {
        HStack(spacing: 6) {
          Circle()
            .fill(isActive ? palette.accent : Color.secondary.opacity(0.4))
            .frame(width: 6, height: 6)
          if let title = tab.title {
            Text(verbatim: title)
          } else if tab.isWelcome {
            Copy("terminal.disconnected")
          } else {
            Copy("terminal.tab")
            Text(tab.ordinal, format: .number)
          }
        }
        .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("terminalPaneFocus.\(tab.id.uuidString)")
      .accessibilityAddTraits(isActive ? .isSelected : [])
      IconButton(key: "terminal.split.join", symbol: "rectangle") {
        workspace.selection = tab.id
        workspace.joinSelectedSplit()
      }.buttonStyle(.plain).font(.system(size: 10.5)).accessibilityIdentifier("terminalUnsplit")
      IconButton(key: "action.closeTab", symbol: "xmark") { workspace.closeTab(tab.id) }
        .buttonStyle(.plain).font(.system(size: 10))
    }
    .padding(.horizontal, 10)
    .frame(height: 28)
    .foregroundStyle(isActive ? .primary : .secondary)
    .background(isActive ? palette.activeTab : palette.panel)
    .overlay(alignment: .top) {
      if isActive {
        Rectangle().fill(palette.accent).frame(height: 2)
      }
    }
    .overlay(alignment: .bottom) { Rectangle().fill(palette.border).frame(height: 1) }
  }
}

struct TerminalTabBar: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  @Environment(\.horizontalSizeClass) private var sizeClass
  var toolbarCompact = false

  var body: some View {
    HStack(spacing: 0) {
      ScrollViewReader { scroll in
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 3) {
            ForEach(workspace.tabs) { tab in
              TerminalTabItem(
                tab: tab,
                toolbarCompact: toolbarCompact,
                contextActions: {
                  #if os(macOS)
                    tabSplitActions(tab)
                  #else
                    if sizeClass == .regular { tabSplitActions(tab) }
                  #endif
                }
              )
              .id(tab.id)
            }

            newTabButton.padding(.leading, 3).id("newTerminalTab")
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 5)
        }
        .onChange(of: workspace.selection) { _, selection in
          scroll.scrollTo(selection, anchor: .trailing)
        }
        .onChange(of: workspace.tabs.count) { oldCount, count in
          if count > oldCount {
            scroll.scrollTo("newTerminalTab", anchor: .trailing)
          }
        }
      }
    }
    .frame(height: 38)
  }

  private var newTabButton: some View {
    IconButton(key: "action.newTerminal", symbol: "plus", macSize: 26) { workspace.addTerminal() }
      #if os(macOS)
        .buttonStyle(SidebarButtonStyle())
      #else
        .buttonStyle(.plain)
      #endif
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(.secondary)
      .accessibilityIdentifier("newTerminalTab")
  }

  @ViewBuilder private func tabSplitActions(_ tab: WorkspaceTab) -> some View {
    ForEach(TerminalSplitAxis.allCases, id: \.rawValue) { axis in
      Button {
        workspace.selection = tab.id
        workspace.splitSelected(axis: axis)
      } label: {
        SymbolLabel(key: axis.key, symbol: axis.symbol)
      }
    }
    Button(preferences.text("terminal.split.join")) {
      workspace.selection = tab.id
      workspace.joinSelectedSplit()
    }
  }
}

private struct TerminalTabItem<ContextContent: View>: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  let tab: WorkspaceTab
  let toolbarCompact: Bool
  @ViewBuilder let contextActions: () -> ContextContent
  @State private var hovered = false

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    let isSelected = workspace.selection == tab.id
    let session = workspace.session(for: tab.id)
    let envBadge = session?.connectionOptions.environmentBadge
    let dotColor: Color = {
      if let envBadge { return envBadge.tintColor }
      if let session, session.isConnected { return .green }
      if let session, session.isActive { return .orange }
      return .secondary.opacity(tab.isWelcome ? 0.35 : 0.5)
    }()

    HStack(spacing: 6) {
      Button {
        workspace.activateTerminal(tab.id)
      } label: {
        HStack(spacing: 6) {
          Circle().fill(dotColor).frame(width: 6, height: 6)
          if let title = tab.title {
            Text(verbatim: title)
              .lineLimit(1)
              .frame(maxWidth: toolbarCompact ? 156 : nil)
          } else if tab.isWelcome {
            Text(preferences.text("terminal.disconnected"))
          } else {
            Copy("terminal.tab")
            Text(tab.ordinal, format: .number).font(.caption2.monospacedDigit())
          }
        }
        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(isSelected ? .isSelected : [])

      if !tab.isWelcome || workspace.tabs.count > 1 {
        IconButton(key: "action.closeTab", symbol: "xmark", macSize: 18) {
          workspace.closeTab(tab.id)
        }
        .font(.system(size: 9, weight: .semibold))
        #if os(macOS)
          .buttonStyle(SidebarButtonStyle())
        #else
          .buttonStyle(.plain)
        #endif
        .foregroundStyle(.secondary)
        .opacity(isSelected || hovered ? 0.9 : 0.45)
      }
    }
    .padding(.leading, 10)
    .padding(.trailing, (!tab.isWelcome || workspace.tabs.count > 1) ? 6 : 10)
    .frame(minWidth: tab.isWelcome ? nil : 104, minHeight: 28, maxHeight: 28)
    .background {
      if isSelected {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(palette.activeTab)
          .shadow(
            color: Color.black.opacity(scheme == .dark ? 0.25 : 0.05), radius: 2, x: 0, y: 1)
      } else if hovered {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(palette.hover)
      }
    }
    .overlay(alignment: .top) {
      if isSelected, let envBadge {
        Capsule()
          .fill(envBadge.tintColor)
          .frame(height: 2)
          .padding(.horizontal, 8)
      }
    }
    .overlay {
      if isSelected {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(
            envBadge?.tintColor.opacity(0.55) ?? palette.activeTabBorder, lineWidth: 0.75)
      }
    }
    .foregroundStyle(isSelected ? .primary : .secondary)
    .onHover { hovered = $0 }
    .contextMenu { contextActions() }
  }
}
