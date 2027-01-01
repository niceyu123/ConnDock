import SwiftUI

struct TerminalWorkspace: View {
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.horizontalSizeClass) private var sizeClass
  var showTabs = true
  var compact = false
  @State private var splitRatio = 0.5
  #if os(macOS)
    @State private var splitPreview: Double?
  #endif
  @State private var dragStart: Double?

  private struct FocusContext: Equatable {
    let selection: UUID
    let split: TerminalSplit?
    let supportsSplit: Bool
    let zoomed: Bool
  }

  private var zoomed: Bool {
    #if os(macOS)
      workspace.isPaneZoomed
    #else
      false
    #endif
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
          if zoomed, let tab = workspace.selectedTab {
            TerminalPane(tab: tab, compact: compact, showsPaneHeader: true)
          } else {
            desktopSplit(split)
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
        #if os(macOS)
          if tab.isMonitor {
            MonitorOverview()
          } else {
            TerminalPane(tab: tab, compact: compact)
          }
        #else
          TerminalPane(tab: tab, compact: compact)
        #endif
      }
      #if os(macOS)
        if let session = workspace.selectedSession, session.isActive,
          !session.connectionOptions.filesOnly,
          !session.isConnectionTest
        {
          TerminalCommandBar(tabID: workspace.selection, session: session)
            .id(session.id)
        }
      #endif
    }
    .task(
      id: FocusContext(
        selection: workspace.selection, split: workspace.selectedSplit,
        supportsSplit: supportsSplit, zoomed: zoomed
      )
    ) {
      let selected = workspace.selection
      await Task.yield()
      guard !Task.isCancelled, workspace.selection == selected,
        !workspace.hasActiveModal,
        workspace.terminalFindRequest == nil
      else { return }
      workspace.activateTerminal(selected)
    }
  }

  #if os(macOS)
    private func desktopSplit(_ split: TerminalSplit) -> some View {
      GeometryReader { geometry in
        let horizontal = split.axis == .horizontal
        let length = horizontal ? geometry.size.width : geometry.size.height
        let available = max(0, Double(length - ResizableDivider.handleThickness))
        let minimum = min(available / 2, horizontal ? 160 : 100)
        let range = minimum...(available - minimum)
        let dimension = Binding<Double>(
          get: { available * splitRatio },
          set: { if available > 0 { splitRatio = $0 / available } })
        let first = min(range.upperBound, max(minimum, splitPreview ?? dimension.wrappedValue))
        let layout =
          horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
          ForEach(workspace.visibleTerminalTabs) { tab in
            let size = tab.id == split.first ? first : available - first
            TerminalPane(tab: tab, compact: compact, showsPaneHeader: true)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .frame(width: horizontal ? size : nil, height: horizontal ? nil : size)
              .clipped()
            if tab.id == split.first {
              ResizableDivider(
                dimension: dimension, preview: $splitPreview,
                axis: horizontal ? .horizontal : .vertical,
                range: range, labelKey: "terminal.split.resize", resetDimension: available / 2)
            }
          }
        }
      }
      .onChange(of: split.axis) { _, _ in
        splitPreview = nil
        splitRatio = 0.5
      }
    }
  #endif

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
    @State private var editingSnippet: SavedCommand?
    @State private var productionReview: CommandExecution?
    @State private var replacement: WorkspaceState.DraftRequest?
    let tabID: UUID
    @Bindable var session: TerminalSession

    private var isCurrent: Bool {
      workspace.selection == tabID && workspace.selectedSession?.id == session.id
    }

    var body: some View {
      let terminalScheme = preferences.terminalTheme.resolvedScheme(appScheme: scheme)
      let palette = WorkspacePalette(
        scheme: terminalScheme, accentStyle: preferences.workspaceAccent)
      let terminalBackground = Color(
        nsColor: MacTerminalPalette(
          scheme: terminalScheme, preset: preferences.terminalColorPreset
        ).background)
      let expanded = session.showsCommandBar(pinned: preferences.commandBarPinned)
      let pillFill = palette.activeTab
      let pillBorder = inputFocused ? palette.accentForeground : palette.activeTabBorder
      let command = session.commandDraft
      let hasCommand = TerminalInput.command(command) != nil
      let canSubmit = session.canSendInput && hasCommand && replacement == nil
      let invalidCommand =
        !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !hasCommand
      // Keep paste review and draft handling mounted when the input is collapsed.
      VStack(spacing: 0) {
        if expanded {
          VStack(alignment: .leading, spacing: 3) {
            if let replacement {
              HStack(spacing: 8) {
                Copy("commands.replaceDraft").font(.callout).fixedSize()
                Text(verbatim: replacement.text)
                  .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button(preferences.text("action.cancel")) { self.replacement = nil }
                Button(preferences.text("commands.replace")) { applyDraft(replacement) }
              }
              .padding(.horizontal, 6).padding(.bottom, 5)
            }
            if let split = workspace.selectedSplit {
              HStack(spacing: 6) {
                Image(systemName: split.first == tabID ? "1.square.fill" : "2.square.fill")
                  .foregroundStyle(palette.accentForeground)
                Copy("terminal.commandTarget")
                if let badge = session.connectionOptions.environmentBadge {
                  HostEnvironmentLabel(badge: badge, compact: true)
                }
                if let name = workspace.selectedTab?.title, name != session.target.host {
                  Text(verbatim: name).fontWeight(.medium).lineLimit(1).frame(
                    maxWidth: 150, alignment: .leading)
                }
                Text(
                  verbatim:
                    "\(session.target.username)@\(session.target.host):\(session.target.port)"
                )
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .layoutPriority(1)
              }
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(palette.terminalText)
              .padding(.bottom, 2)
            }
            HStack(spacing: 4) {
              Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(session.canSendInput ? .primary : .secondary)
                .accessibilityHidden(true)

              TextField(
                preferences.text("terminal.commandInput.title"), text: $session.commandDraft,
                prompt: Text(
                  verbatim: preferences.text(
                    session.canSendInput ? "terminal.commandInput.prompt" : session.statusKey)),
                axis: .horizontal
              )
              .textFieldStyle(.plain)
              .lineLimit(1)
              .frame(minWidth: 0, maxWidth: .infinity)
              .layoutPriority(1)
              .autocorrectionDisabled()
              .font(.system(size: 12, design: .monospaced))
              .focused($inputFocused)
              .onSubmit(submit)
              .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard inputFocused, isCurrent, replacement == nil,
                  press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
                  session.stepCommandHistory(older: press.key == .upArrow)
                else { return .ignored }
                revealDraftEnd()
                return .handled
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
                } label: {
                  Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preferences.text("terminal.commandInput.clear"))
              }

              HStack(spacing: 2) {
                if let staged = session.stagedPaste {
                  IconButton(key: "terminal.paste.draft", symbol: "doc.on.clipboard", macSize: 26) {
                    guard isCurrent, session.canSendInput else { return }
                    session.pasteReview = TerminalPasteReview(text: staged, fromDraft: true)
                  }
                  .buttonStyle(SidebarButtonStyle(selected: true))
                  .foregroundStyle(palette.accentForeground)
                }
                if !command.isEmpty {
                  IconButton(key: "commands.add", symbol: "text.badge.plus", macSize: 26) {
                    guard isCurrent, session.canSendInput else { return }
                    editingSnippet = SavedCommand(name: "", command: session.commandDraft)
                  }
                  .buttonStyle(SidebarButtonStyle())
                  .disabled(!workspace.commandLibrary.isLoaded || workspace.commandLibrary.isBusy)
                }

                IconButton(key: "terminal.history.title", symbol: "clock.arrow.circlepath") {
                  showHistory.toggle()
                }
                .buttonStyle(SidebarButtonStyle(selected: showHistory))
                .foregroundStyle(.secondary)
                .disabled(!session.canSendInput || replacement != nil)
                .accessibilityIdentifier("terminalCommandHistory")
                .popover(isPresented: $showHistory, arrowEdge: .bottom) {
                  SessionCommandHistoryPopover(session: session) { text in
                    showHistory = false
                    guard isCurrent, session.canSendInput, replacement == nil else { return }
                    session.commandDraft = text
                    inputFocused = true
                    revealDraftEnd()
                  }
                }

                Menu {
                  if workspace.commandLibrary.commands.isEmpty {
                    Text(verbatim: preferences.text("commands.empty"))
                  } else {
                    ForEach(workspace.commandLibrary.matching()) { item in
                      Button {
                        guard isCurrent, session.canSendInput else { return }
                        workspace.chooseSnippet(item, for: session.id)
                      } label: {
                        Label {
                          Text(
                            verbatim: [item.category, item.name].compactMap { $0 }.joined(
                              separator: " · "))
                        } icon: {
                          Image(
                            systemName: item.isFavorite
                              ? "star.fill"
                              : (item.canInsert ? "arrow.turn.down.left" : "text.alignleft"))
                        }
                      }
                    }
                  }
                } label: {
                  Image(systemName: "list.bullet.rectangle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .modifier(SidebarHighlight())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(.secondary)
                .fixedSize()
                .disabled(!session.canSendInput)
                .accessibilityLabel(preferences.text("commands.title"))
                .help(preferences.text("commands.title"))

                Button(action: submit) {
                  Image(systemName: "arrow.up")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(
                      canSubmit ? palette.onPrimaryButton : .secondary
                    )
                    .frame(width: 26, height: 26)
                    .background(
                      canSubmit ? palette.primaryButton : palette.raised,
                      in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preferences.text("terminal.commandInput.send"))
                .help(
                  preferences.text(
                    session.connectionOptions.environmentBadge == .production
                      ? "commands.confirmRun" : "terminal.commandInput.send")
                )
                .disabled(!canSubmit)
                .accessibilityIdentifier("terminalCommandSend")
              }
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(pillFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(pillBorder, lineWidth: 1)
            }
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
        }
      }
      .onChange(of: expanded) { _, visible in
        guard isCurrent else { return }
        if visible {
          inputFocused = true
        } else {
          showHistory = false
          workspace.activateTerminal(tabID)
        }
      }
      .sheet(
        item: $session.pasteReview,
        onDismiss: {
          if isCurrent && session.canSendInput { workspace.activateTerminal(tabID) }
        }
      ) { request in
        TerminalPasteSheet(request: request, session: session)
      }
      .sheet(item: $productionReview) { request in
        CommandExecutionSheet(request: request) {
          session.recordSubmittedCommand(request.command.command)
          if session.commandDraft.utf8.elementsEqual(request.command.command.utf8) {
            session.commandDraft = ""
          }
          session.surface.view.scrollTo(row: .max)
        }
      }
      .sheet(item: $editingSnippet) { item in
        CommandEditor(initial: item, library: workspace.commandLibrary)
      }
      .task {
        if !workspace.commandLibrary.isLoaded {
          await workspace.commandLibrary.load()
        }
      }
      .onDisappear {
        if workspace.draftRequest?.sessionID == session.id { workspace.draftRequest = nil }
      }
      .task(id: workspace.showQuickConnect ? nil : workspace.draftRequest?.id) {
        guard !workspace.showQuickConnect,
          let request = workspace.draftRequest, request.sessionID == session.id
        else { return }
        await Task.yield()
        guard !Task.isCancelled, workspace.draftRequest?.id == request.id, isCurrent else { return }
        workspace.draftRequest = nil
        guard session.canSendInput else { return }
        session.commandBarOverride = true
        if session.commandDraft.isEmpty
          || session.commandDraft.utf8.elementsEqual(request.text.utf8)
        {
          applyDraft(request)
        } else {
          replacement = request
        }
      }
      .onChange(of: session.commandDraft) { _, _ in
        replacement = nil
      }
      .onChange(of: session.canSendInput) { _, canSend in
        if !canSend {
          showHistory = false
          replacement = nil
          if workspace.draftRequest?.sessionID == session.id { workspace.draftRequest = nil }
          session.commandDraft = ""
        }
      }
    }

    private func applyDraft(_ request: WorkspaceState.DraftRequest) {
      replacement = nil
      guard isCurrent, session.canSendInput, request.sessionID == session.id else { return }
      session.commandDraft = request.text
      inputFocused = true
      revealDraftEnd()
    }

    private func revealDraftEnd() {
      // Let the field editor receive a recalled value without disturbing typing or IME composition.
      let draft = session.commandDraft
      DispatchQueue.main.async {
        guard isCurrent, inputFocused, session.canSendInput, session.commandDraft == draft,
          let editor = workspace.workspaceWindow?.firstResponder as? NSTextView,
          editor.isFieldEditor, !editor.hasMarkedText(),
          editor.string.utf8.elementsEqual(draft.utf8)
        else { return }
        let end = NSRange(location: draft.utf16.count, length: 0)
        editor.setSelectedRange(end)
        editor.scrollRangeToVisible(end)
      }
    }

    private func submit() {
      guard replacement == nil, isCurrent, session.canSendInput,
        let bytes = TerminalInput.command(session.commandDraft)
      else {
        return
      }
      if session.connectionOptions.environmentBadge == .production {
        productionReview = CommandExecution(
          command: SavedCommand(
            name: preferences.text("terminal.commandInput.title"), command: session.commandDraft),
          sessionID: session.id, selectionRevision: workspace.selectionRevision,
          target: session.target)
        return
      }
      let submitted = session.commandDraft
      session.commandDraft = ""
      session.surface.view.scrollTo(row: .max)
      session.send(bytes)
      session.recordSubmittedCommand(submitted)
    }
  }

  private struct SessionCommandHistoryPopover: View {
    @Environment(AppPreferences.self) private var preferences
    let session: TerminalSession
    let onSelect: (String) -> Void
    @State private var query = ""

    var body: some View {
      let matches = session.commandHistory.filter {
        query.isEmpty || $0.localizedCaseInsensitiveContains(query)
      }
      VStack(spacing: 8) {
        HStack {
          Copy("terminal.history.title").font(.headline)
          Spacer()
          Button(preferences.text("terminal.history.clear")) {
            session.clearCommandHistory()
            query = ""
          }
          .disabled(session.commandHistory.isEmpty)
        }
        TextField(preferences.text("terminal.history.search"), text: $query)
          .textFieldStyle(.roundedBorder)
          .autocorrectionDisabled()
        if matches.isEmpty {
          Copy(
            session.commandHistory.isEmpty ? "terminal.history.empty" : "terminal.history.noMatch"
          )
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
              ForEach(matches.indices, id: \.self) { index in
                let text = matches[index]
                Button {
                  onSelect(text)
                } label: {
                  Text(verbatim: text)
                    .font(.callout.monospaced())
                    .lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SidebarButtonStyle())
              }
            }
          }
        }
        Copy("terminal.history.hint").font(.caption).foregroundStyle(.secondary)
      }
      .padding(12)
      .frame(width: 380, height: 280)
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
    let targets = workspace.tabs.filter { $0.id != workspace.selection && !$0.isMonitor }
    if !targets.isEmpty {
      let titles = workspace.distinctSessionTitles
      Menu(preferences.text("terminal.split.existing")) {
        ForEach(targets) { tab in
          Button {
            workspace.splitSelected(
              with: tab.id, axis: workspace.selectedSplit?.axis ?? .horizontal)
          } label: {
            Text(verbatim: titles[tab.id] ?? tab.displayTitle(preferences))
          }
        }
      }
    }
    if workspace.selectedSplit != nil {
      Divider()
      #if os(macOS)
        Button(
          preferences.text(
            workspace.isPaneZoomed ? "terminal.split.restore" : "terminal.split.zoom")
        ) {
          workspace.togglePaneZoom(workspace.selection)
        }
      #endif
      Button(preferences.text("terminal.split.other")) { workspace.focusOtherPane() }
      Button(preferences.text("terminal.split.swap")) { workspace.swapSelectedPanes() }
      Button(preferences.text("terminal.split.join")) { workspace.joinSelectedSplit() }
    }
  }
}

private struct TerminalPane: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  let tab: WorkspaceTab
  var compact = false
  var showsPaneHeader = false
  @State private var narrowPane = false

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme, accentStyle: preferences.workspaceAccent)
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
    #if os(macOS)
      let condensed = showsPaneHeader && session?.isConnected == true
    #else
      let condensed = false
    #endif

    VStack(spacing: 0) {
      if showsPaneHeader && !condensed { paneHeader }

      if tab.id == workspace.selection, let request = workspace.terminalFindRequest,
        let session, let terminal = workspace.terminalFindView
      {
        TerminalFindBar(
          terminal: terminal, session: session, request: request,
          close: workspace.dismissTerminalFind
        )
        .background(palette.panel)
        Divider()
      }

      if let session, session.isActive {
        let envBadge = session.connectionOptions.environmentBadge
        VStack(spacing: 0) {
          if envBadge == .production {
            Rectangle()
              .fill(palette.productionStripe)
              .frame(height: 2)
          }
          HStack(spacing: narrowPane ? 4 : 8) {
            Circle()
              .fill(session.terminalReady ? palette.success : palette.warning)
              .frame(width: 6.5, height: 6.5)
              .animation(WorkspaceMotion.selection, value: session.terminalReady)
              .accessibilityLabel(preferences.text(session.statusKey))
              .accessibilityIdentifier("connectionStatus")
              .accessibilityHidden(!session.isConnected && !narrowPane)
              .help(preferences.text(session.statusKey))
            if !session.isConnected && !narrowPane {
              Copy(session.statusKey)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.warning)
                .accessibilityIdentifier("connectionStatus")
            }
            if condensed {
              paneFocusButton
                .help(Text(verbatim: session.target.compactEndpoint))
              #if os(macOS)
                if !narrowPane || workspace.isPaneZoomed { zoomButton }
              #endif
            }
            if let envBadge {
              HostEnvironmentLabel(badge: envBadge, compact: narrowPane)
                .layoutPriority(1)
                .accessibilityIdentifier("terminalEnvironmentBadge")
            }
            if session.connectionOptions.bastionMode {
              HStack(spacing: 3) {
                Image(systemName: "shield.lefthalf.filled")
                  .font(.system(size: 9.5))
                if !narrowPane {
                  Copy(session.assetStage == nil ? "host.bastionMode.badge" : session.statusKey)
                    .font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(session.terminalReady ? Color.secondary : palette.warning)
                    .help(preferences.text(session.statusKey))
                }
              }
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5.5)
              .padding(.vertical, 1.5)
              .background(palette.raised, in: RoundedRectangle(cornerRadius: 4))
            }
            if !condensed {
              Text(verbatim: session.displayEndpoint)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1).truncationMode(.middle)
                .help(Text(verbatim: session.target.compactEndpoint))
              Spacer(minLength: 4)
            }
            #if os(macOS)
              if session.isConnected
                && (session.health == .uncertain || session.health == .checking)
              {
                transportIndicator(session)
              }
              if !narrowPane && !session.connectionOptions.filesOnly
                && workspace.selection == tab.id
              {
                IconButton(key: "terminal.find.title", symbol: "magnifyingglass", macSize: 26) {
                  workspace.showTerminalFind()
                }
                .buttonStyle(SidebarButtonStyle())
                .foregroundStyle(.secondary)
                .disabled(!workspace.canFindTerminal)
              }
              if condensed ? workspace.selection == tab.id : !narrowPane {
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
                .disabled(workspace.selection != tab.id)
              }
            #endif
            if !session.isConnectionTest && session.isConnected {
              IconButton(key: "action.disconnect", symbol: "bolt.slash", macSize: 26) {
                guard workspace.session(for: tab.id)?.id == session.id, session.isConnected else {
                  return
                }
                #if !os(macOS)
                  workspace.selection = tab.id
                #endif
                workspace.requestSessionEnd(tab.id, closesTab: false)
              }
              #if os(macOS)
                .buttonStyle(SidebarButtonStyle())
              #endif
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .accessibilityIdentifier("terminalDisconnect")
            }
          }
          .padding(.horizontal, 10)
          .frame(height: 32)
          .lineLimit(1)
          .background(
            condensed && workspace.selection == tab.id ? palette.selection : palette.panel)
        }
        Rectangle().fill(palette.border).frame(height: 1)
      } else if let session, !session.isConnectionTest {
        disconnectedBar(session, palette: palette)
      }

      #if os(macOS)
        if let session, session.waitingToReconnect {
          HStack {
            ProgressView().controlSize(.mini)
            if let remaining = session.reconnectCountdown {
              Copy(remaining > 0 ? "ssh.recovery.countdown" : "ssh.recovery.preparing")
              if remaining > 0 {
                Text(remaining, format: .number).monospacedDigit()
                  .contentTransition(.numericText(value: Double(remaining)))
                  .animation(WorkspaceMotion.number, value: remaining)
                  .foregroundStyle(palette.accentForeground)
              }
            } else {
              Copy("ssh.recovery.waiting")
            }
            Spacer()
            Button(preferences.text("action.cancel")) { session.cancelReconnect() }
          }
          .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
          .background(palette.accentForeground.opacity(0.07)).background(palette.panel)
        } else if let issue = session?.reconnectIssue {
          Copy(issue).font(.callout).padding(8)
            .frame(maxWidth: .infinity, alignment: .leading).background(palette.panel)
        } else if let session, session.isConnected, !workspace.networkAvailable {
          SymbolLabel(key: "ssh.recovery.offline", symbol: "network.slash")
            .font(.callout).padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.warning.opacity(0.10)).background(palette.panel)
        }
      #endif

      #if os(macOS)
        if let session, session.isConnected,
          session.needsManualCheck || session.health == .uncertain
        {
          HStack {
            Copy(session.needsManualCheck ? "route.networkChanged" : "ssh.recovery.uncertain")
            Spacer()
            if workspace.networkAvailable {
              Button(preferences.text("ssh.recovery.check")) { session.checkTransport() }
            }
          }.font(.callout).padding(.horizontal, 12).padding(.vertical, 5).background(palette.panel)
        }
      #endif
      if let key = session?.localErrorKey ?? session?.failure?.localizationKey {
        if let session, let phase = session.failureStage {
          HStack {
            Copy(session.failedHop == nil ? "route.target" : "route.hop")
            Text(verbatim: (session.failedHop ?? session.target).compactEndpoint).lineLimit(1)
              .truncationMode(.middle)
            Copy(phase)
          }.font(.callout).padding(.horizontal, 10).padding(.top, 5)
        }
        PanelNotice(key: key)
          .textSelection(.enabled)
          .padding(.horizontal, 10).padding(.vertical, 6)
          .background(palette.panel)
          .accessibilityIdentifier("terminalError")
        Divider()
      }

      GeometryReader { geometry in
        ZStack {
          if let session, !session.isActive, !session.isConnectionTest, !session.hasOutput {
            endedSession(session, palette: palette)
          } else if session?.connectionOptions.filesOnly == true {
            VStack(spacing: 14) {
              EmptyPanel(
                symbol: "folder.badge.gearshape", title: "host.filesOnly",
                detail: "host.filesOnlyDetail", compact: true)
              Button(preferences.text("sftp.files")) {
                workspace.selection = tab.id
                #if os(macOS)
                  session?.selectedTool = "files"
                  preferences.filesVisible = true
                #else
                  workspace.presentedTool = .files
                #endif
              }
              .buttonStyle(.bordered).disabled(session?.isConnected != true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(palette.canvas)
          } else if let session {
            NativeTerminalView(
              scheme: terminalScheme, accessibilityText: preferences.text("terminal.nativeCanvas"),
              session: session, fontSize: CGFloat(preferences.terminalFontSize),
              font: preferences.terminalFont,
              preset: preferences.terminalColorPreset,
              copyOnSelect: preferences.terminalCopyOnSelect,
              onRequestFind: {
                [weak workspace = self.workspace, id = tab.id, sessionID = session.id] in
                guard let workspace, workspace.selection == id,
                  workspace.selectedSession?.id == sessionID
                else { return }
                workspace.showTerminalFind()
              },
              onPaste: { [weak workspace = self.workspace, weak session, id = tab.id] value in
                #if os(macOS)
                  guard let workspace, let session, workspace.selection == id,
                    workspace.selectedSession === session, !workspace.isBackgrounded
                  else { return }
                  session.requestPaste(value)
                #endif
              },
              onSplit: {
                [weak workspace = self.workspace, id = tab.id, sessionID = session.id] axis in
                guard let workspace, workspace.selection == id,
                  workspace.selectedSession?.id == sessionID
                else { return }
                workspace.splitSelected(axis: axis)
              },
              onReconnect: {
                [weak workspace = self.workspace, id = tab.id, sessionID = session.id] in
                guard let workspace, workspace.selection == id,
                  workspace.selectedSession?.id == sessionID
                else { return }
                workspace.requestReconnect()
              },
              localizedText: { [preferences] in preferences.text($0) }
            )
            .id(session.id)
            .accessibilityIdentifier("sshTerminal")
            #if os(macOS)
              .padding(.leading, 12)
              .padding(.top, 8)
              .overlay(alignment: .topTrailing) {
                TerminalSizeIndicator(session: session, fontSize: preferences.terminalFontSize)
                .allowsHitTesting(false)
              }
              .overlay(alignment: .bottomTrailing) {
                if session.showsScrollToBottom {
                  IconButton(
                    key: "terminal.commandInput.latest", symbol: "arrow.down.to.line", macSize: 30
                  ) {
                    session.surface.view.scrollTo(row: .max)
                    session.showsScrollToBottom = false
                  }
                  .buttonStyle(SidebarButtonStyle())
                  .background(.regularMaterial, in: Circle())
                  .overlay {
                    Circle()
                    .strokeBorder(palette.activeTabBorder, lineWidth: 0.75)
                    .allowsHitTesting(false)
                  }
                  .shadow(
                    color: Color.black.opacity(scheme == .dark ? 0.42 : 0.14), radius: 6, y: 2
                  )
                  .padding(12)
                  .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
              }
              .animation(.easeOut(duration: 0.16), value: session.showsScrollToBottom)
            #endif
          } else {
            #if os(macOS)
              if showsPaneHeader {
                emptyPane(geometry: geometry, palette: palette)
              } else {
                DesktopStartView(tabID: tab.id).id(tab.id)
              }
            #else
              emptyPane(geometry: geometry, palette: palette)
            #endif
          }

          if let session, session.isActive && !session.isConnected {
            VStack(spacing: 10) {
              HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Copy(session.statusKey)
                  .font(.callout.weight(.semibold))
                  .id(session.statusKey)
                  .transition(.opacity)
              }
              .animation(WorkspaceMotion.selection, value: session.statusKey)
              if session.activeStage !== session {
                Copy(session.activeStage.statusKey).font(.caption)
              }
              Text(verbatim: session.endpointDescription)
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
              if session.state != .disconnecting {
                Button(preferences.text("action.cancel")) {
                  guard workspace.session(for: tab.id)?.id == session.id else {
                    return
                  }
                  workspace.selection = tab.id
                  workspace.disconnectSelected()
                }
              }
            }
            .padding(16)
            .frame(maxWidth: 288)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border) }
            .padding(.horizontal, 10)
          }
        }
      }
      .background(terminalBackground)
      .accessibilityIdentifier(
        terminalScheme == .dark ? "terminalCanvas.dark" : "terminalCanvas.light")
    }
    .background(terminalBackground)
    #if os(macOS)
      .overlay {
        if showsPaneHeader && workspace.selection == tab.id {
          Rectangle().strokeBorder(palette.accentForeground.opacity(0.65), lineWidth: 1)
          .allowsHitTesting(false).accessibilityHidden(true)
        }
      }
    #endif
    .onGeometryChange(for: Bool.self) {
      $0.size.width < 460
    } action: { narrow in
      narrowPane = narrow
    }
  }

  #if os(macOS)
    private func transportIndicator(_ session: TerminalSession) -> some View {
      Button {
        session.checkTransport()
      } label: {
        Group {
          switch session.health {
          case .idle:
            Image(systemName: "waveform.path.ecg").foregroundStyle(.secondary)
          case .checking:
            ProgressView().controlSize(.mini)
          case .uncertain:
            Image(systemName: "exclamationmark.triangle").foregroundStyle(
              WorkspacePalette(scheme: scheme).warning)
          case .verified(let ms):
            Text(verbatim: "\(ms) ms").monospacedDigit()
              .foregroundStyle(.secondary)
          }
        }
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 4)
        .frame(minWidth: 26, minHeight: 26)
      }
      .buttonStyle(SidebarButtonStyle())
      .disabled(session.health == .checking)
      .accessibilityLabel(preferences.text("ssh.recovery.check"))
      .help(
        preferences.text(
          session.health == .uncertain ? "ssh.recovery.uncertain" : "ssh.recovery.checkHint"))
    }
  #endif

  private func disconnectedBar(_ session: TerminalSession, palette: WorkspacePalette) -> some View {
    let endpoint = session.displayEndpoint
    return HStack(spacing: 7) {
      Image(systemName: session.state == .failed ? "exclamationmark.circle.fill" : "bolt.slash")
        .foregroundStyle(session.state == .failed ? Color.red : Color.secondary)
      Copy(session.statusKey).font(.system(size: 11.5, weight: .medium))
      Text(verbatim: endpoint)
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.secondary).truncationMode(.middle)
        .help(Text(verbatim: endpoint))
      Spacer(minLength: 0)
      if !narrowPane, session.hasOutput, workspace.selection == tab.id {
        IconButton(key: "terminal.find.title", symbol: "magnifyingglass", macSize: 26) {
          workspace.showTerminalFind()
        }
        .buttonStyle(.plain)
        .disabled(!workspace.canFindTerminal)
      }
      if let status = session.exitStatus, !narrowPane {
        HStack(spacing: 4) {
          Copy("terminal.exitStatus")
          Text(status, format: .number.grouping(.never))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(status == 0 ? Color.secondary : palette.warning)
      }
      Button {
        guard workspace.session(for: tab.id)?.id == session.id, !session.isActive else { return }
        workspace.selection = tab.id
        workspace.requestReconnect()
      } label: {
        HStack(spacing: 4) {
          Image(systemName: "arrow.clockwise")
          if !narrowPane { Copy("ssh.action.reconnect") }
        }
        .frame(minWidth: 22, minHeight: 22)
      }
      .buttonStyle(.borderless)
      .foregroundStyle(palette.accentForeground)
      .disabled(workspace.openingHostID != nil)
      .accessibilityLabel(preferences.text("ssh.action.reconnect"))
      .help(preferences.text("ssh.action.reconnect"))
      .accessibilityIdentifier(
        session.connectionOptions.filesOnly ? "terminalBannerReconnect" : "terminalReconnect")
    }
    .lineLimit(1)
    .padding(.horizontal, 10)
    .frame(height: 32)
    .background(palette.panel)
    .overlay(alignment: .bottom) { Rectangle().fill(palette.border).frame(height: 1) }
  }

  private func endedSession(_ session: TerminalSession, palette: WorkspacePalette) -> some View {
    VStack(spacing: 10) {
      #if os(macOS)
        EmptyStateSymbol(
          symbol: session.state == .failed ? "exclamationmark.triangle" : "network.slash", size: 22)
      #else
        Image(systemName: "network.slash")
          .font(.system(size: 24, weight: .light)).foregroundStyle(.secondary)
      #endif
      Text(verbatim: session.target.title)
        .font(.headline).lineLimit(1).truncationMode(.middle)
      if let badge = session.connectionOptions.environmentBadge {
        HostEnvironmentLabel(badge: badge)
      }
      if let hostID = session.sourceHostID,
        workspace.library?.host(hostID).map({ session.matchesSource($0.target) }) == true
      {
        Button(preferences.text("host.edit")) {
          guard workspace.session(for: tab.id)?.id == session.id,
            workspace.library?.host(hostID).map({ session.matchesSource($0.target) }) == true
          else { return }
          workspace.selection = tab.id
          workspace.requestEditHost(hostID)
        }
        .disabled(workspace.openingHostID != nil || workspace.library?.isBusy == true)
      }
    }
    .padding(.horizontal, 12)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(palette.canvas)
  }

  private func emptyPane(geometry: GeometryProxy, palette: WorkspacePalette) -> some View {
    ScrollView {
      VStack(spacing: 16) {
        BrandIcon(size: geometry.size.height < 360 ? 32 : 46)
          .foregroundStyle(palette.accentForeground)
        VStack(spacing: 6) {
          Copy("app.displayName")
            .font(compact ? .title3.weight(.bold) : .title2.weight(.bold))
            .foregroundStyle(.primary)
          Copy("terminal.emptyDetail")
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 340)
        }
        let buttons =
          geometry.size.width < 440
          ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        buttons {
          Button {
            workspace.selection = tab.id
            workspace.showNewHost = true
          } label: {
            HStack(spacing: 6) {
              Image(systemName: "plus").font(.system(size: 11, weight: .bold))
              Copy("action.newHost").font(.system(size: 12.5, weight: .medium))
              if geometry.size.width >= 260 {
                ShortcutHint(keys: "⌘N", ink: palette.onPrimaryButton)
              }
            }
          }
          .buttonStyle(WorkspaceActionButtonStyle(prominent: true))
          .accessibilityIdentifier("terminalNewHost")

          #if os(macOS)
            Button {
              workspace.selection = tab.id
              workspace.showQuickConnect = true
            } label: {
              HStack(spacing: 6) {
                Image(systemName: "bolt.horizontal")
                  .font(.system(size: 11, weight: .semibold))
                Copy("quickConnect.directConnect").font(
                  .system(size: 12.5, weight: .medium))
                if geometry.size.width >= 260 {
                  ShortcutHint(keys: "⌘P").foregroundStyle(.secondary)
                }
              }
            }
            .buttonStyle(WorkspaceActionButtonStyle(prominent: false))
            .accessibilityIdentifier("terminalQuickConnect")
          #endif
        }
      }
      .padding(.vertical, 20)
      .padding(.horizontal, geometry.size.width < 300 ? 8 : 24)
      .frame(maxWidth: .infinity, minHeight: geometry.size.height)
    }
    .background(palette.canvas)
  }

  #if os(macOS)
    private var zoomButton: some View {
      let zoomed = workspace.isPaneZoomed
      return IconButton(
        key: zoomed ? "terminal.split.restore" : "terminal.split.zoom",
        symbol: zoomed
          ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
        macSize: 24
      ) { workspace.togglePaneZoom(tab.id) }
      .buttonStyle(SidebarButtonStyle())
      .accessibilityIdentifier("terminal.zoomPane")
    }
  #endif

  private var paneFocusButton: some View {
    let palette = WorkspacePalette(scheme: scheme, accentStyle: preferences.workspaceAccent)
    let isActive = workspace.selection == tab.id
    return Button {
      workspace.activateTerminal(tab.id)
    } label: {
      HStack(spacing: 6) {
        if let split = workspace.selectedSplit {
          Image(systemName: split.first == tab.id ? "1.square.fill" : "2.square.fill")
            .font(.system(size: 13))
            .foregroundStyle(isActive ? palette.accentForeground : Color.secondary)
        }
        Text(verbatim: workspace.distinctSessionTitles[tab.id] ?? tab.displayTitle(preferences))
      }
      .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
      .truncationMode(.middle)
      .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    #if os(macOS)
      .simultaneousGesture(TapGesture(count: 2).onEnded { workspace.togglePaneZoom(tab.id) })
    #endif
    .accessibilityIdentifier("terminalPaneFocus.\(tab.id.uuidString)")
    .accessibilityAddTraits(isActive ? .isSelected : [])
  }

  private var paneHeader: some View {
    let palette = WorkspacePalette(scheme: scheme, accentStyle: preferences.workspaceAccent)
    let isActive = workspace.selection == tab.id
    let split = workspace.selectedSplit
    return HStack(spacing: 4) {
      paneFocusButton
      #if os(macOS)
        if isActive && !narrowPane {
          Copy("terminal.split.active")
            .font(.caption2.weight(.medium)).foregroundStyle(palette.accentForeground)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(palette.accent.opacity(0.12), in: Capsule())
        }
        zoomButton
        if let split, !narrowPane {
          IconButton(
            key: "terminal.split.swap",
            symbol: split.axis == .horizontal ? "arrow.left.arrow.right" : "arrow.up.arrow.down",
            macSize: 24
          ) { workspace.swapSelectedPanes() }
          .buttonStyle(SidebarButtonStyle())
        }
      #endif
      IconButton(key: "terminal.split.join", symbol: "rectangle") {
        workspace.selection = tab.id
        workspace.joinSelectedSplit()
      }.buttonStyle(.plain).font(.system(size: 11)).accessibilityIdentifier("terminalUnsplit")
      IconButton(key: "action.closeTab", symbol: "xmark") { workspace.requestSessionEnd(tab.id) }
        .buttonStyle(.plain).font(.system(size: 10))
    }
    .padding(.horizontal, 10)
    .frame(height: 28)
    .foregroundStyle(isActive ? .primary : .secondary)
    .background(isActive ? palette.selection : palette.panel)
    .accessibilityValue(isActive ? preferences.text("terminal.split.active") : "")
    .overlay(alignment: .top) {
      if isActive {
        Rectangle().fill(palette.accent).frame(height: 2)
      }
    }
    .overlay(alignment: .bottom) { Rectangle().fill(palette.border).frame(height: 1) }
  }
}

#if os(macOS)
  private struct TerminalSizeIndicator: View {
    let session: TerminalSession
    let fontSize: Double
    @State private var visible = false
    @State private var initialized = false

    var body: some View {
      let label = "\(session.columns) × \(session.rows)  ·  \(Int(fontSize)) pt"
      Text(verbatim: label)
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .fixedSize()
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .padding(10)
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(true)
        .task(id: label) {
          guard initialized else {
            initialized = true
            return
          }
          visible = true
          do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
          visible = false
        }
    }
  }
#endif
