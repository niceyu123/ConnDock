import SwiftUI

struct TerminalTabBar: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  @Environment(\.horizontalSizeClass) private var sizeClass
  var toolbarCompact = false
  #if os(macOS)
    @State private var showsTabList = false
    @State private var dropTarget: UUID?
    @State private var renameTarget: RenameTarget?
    @State private var proposedTitle = ""
    private struct RenameTarget: Identifiable {
      let id: UUID
      let sessionID: UUID
      let original: String
    }
  #endif

  var body: some View {
    HStack(spacing: 0) {
      ScrollViewReader { scroll in
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 3) {
            ForEach(workspace.tabs) { tab in
              TerminalTabItem(
                tab: tab,
                toolbarCompact: toolbarCompact,
                rename: {
                  #if os(macOS)
                    beginRename(tab)
                  #endif
                },
                contextActions: {
                  #if os(macOS)
                    Button(
                      preferences.text(tab.isPinned ? "terminal.tab.unpin" : "terminal.tab.pin")
                    ) {
                      workspace.togglePin(tab.id)
                    }
                    if let session = workspace.session(for: tab.id) {
                      Button(preferences.text("terminal.tab.rename")) {
                        beginRename(tab)
                      }
                      if tab.title != session.target.title {
                        Button(preferences.text("terminal.tab.restoreTitle")) {
                          workspace.renameTab(tab.id, sessionID: session.id, to: "")
                        }
                      }
                      Divider()
                    }
                    tabSplitActions(tab)
                    Divider()
                    Button(preferences.text("action.closeTab")) {
                      workspace.requestSessionEnd(tab.id)
                    }
                    .disabled(tab.isWelcome && workspace.tabs.count == 1)
                  #else
                    if sizeClass == .regular { tabSplitActions(tab) }
                  #endif
                }
              )
              .id(tab.id)
              #if os(macOS)
                .overlay(alignment: .leading) {
                  if dropTarget == tab.id {
                    Capsule()
                    .fill(WorkspacePalette(scheme: scheme).accentForeground)
                    .frame(width: 2.5, height: 20)
                    .offset(x: -2.5)
                    .allowsHitTesting(false)
                  }
                }
                .draggable("conndock.tab.\(tab.id.uuidString)")
                .dropDestination(for: String.self) { values, _ in
                  guard let value = values.first,
                    let source = workspace.tabs.first(where: {
                      value == "conndock.tab.\($0.id.uuidString)"
                    }), source.id != tab.id
                  else { return false }
                  return workspace.moveTab(source.id, to: tab.id)
                } isTargeted: { active in
                  if active {
                    dropTarget = tab.id
                  } else if dropTarget == tab.id {
                    dropTarget = nil
                  }
                }
              #endif
            }

            newTabButton.padding(.leading, 3).id("newTerminalTab")
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 5)
        }
        #if os(macOS)
          .mask {
            HStack(spacing: 0) {
              LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
              .frame(width: 8)
              Rectangle().fill(.black)
              LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
              .frame(width: 12)
            }
          }
        #endif
        .onChange(of: workspace.selection, initial: true) { _, selection in
          scroll.scrollTo(selection)
        }
        .onChange(of: workspace.tabs.map(\.isPinned)) { old, new in
          if old.count == new.count { scroll.scrollTo(workspace.selection) }
        }
        .onChange(of: workspace.tabs.count) { oldCount, count in
          if count > oldCount {
            scroll.scrollTo("newTerminalTab", anchor: .trailing)
          }
        }
      }
      #if os(macOS)
        if workspace.tabs.count > 1 { tabSwitcher }
      #endif
    }
    .frame(height: 38)
    #if os(macOS)
      .alert(
        preferences.text("terminal.tab.rename"),
        isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } }),
        presenting: renameTarget
      ) { target in
        TextField(target.original, text: $proposedTitle)
        Button(preferences.text("action.cancel"), role: .cancel) {}
        Button(preferences.text("action.save")) {
          workspace.renameTab(target.id, sessionID: target.sessionID, to: proposedTitle)
        }.disabled(
          proposedTitle.trimmingCharacters(in: .whitespacesAndNewlines).count > 64
            || proposedTitle.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        )
      } message: { _ in
        Copy("terminal.tab.renameDetail")
      }
    #endif
  }

  #if os(macOS)
    private func beginRename(_ tab: WorkspaceTab) {
      guard let session = workspace.session(for: tab.id) else { return }
      proposedTitle = tab.title ?? session.target.title
      renameTarget = RenameTarget(id: tab.id, sessionID: session.id, original: session.target.title)
    }

    private var tabSwitcher: some View {
      Button {
        guard workspace.acceptsWorkspaceCommands else { return }
        showsTabList.toggle()
      } label: {
        HStack(spacing: 4) {
          Text(workspace.tabs.count, format: .number).monospacedDigit()
          Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7).frame(height: 26)
        .modifier(SidebarHighlight())
      }
      .buttonStyle(.plain).fixedSize()
      .keyboardShortcut("t", modifiers: [.command, .shift])
      .popover(isPresented: $showsTabList) {
        TerminalTabPicker { id in
          showsTabList = false
          workspace.activateTerminal(id)
        }
      }
      .accessibilityLabel(preferences.text("terminal.tab.list"))
      .accessibilityIdentifier("terminalTabList")
      .help(preferences.text("terminal.tab.list"))
    }
  #endif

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
    if workspace.terminalSplits.contains(where: { $0.contains(tab.id) }) {
      Button(preferences.text("terminal.split.join")) {
        workspace.selection = tab.id
        workspace.joinSelectedSplit()
      }
    }
  }
}

private struct TerminalTabItem<ContextContent: View>: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  let tab: WorkspaceTab
  let toolbarCompact: Bool
  let rename: () -> Void
  @ViewBuilder let contextActions: () -> ContextContent
  @State private var hovered = false

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    let isSelected = workspace.selection == tab.id
    let session = workspace.session(for: tab.id)
    let envBadge = session?.connectionOptions.environmentBadge
    let dotColor: Color = {
      if session?.state == .failed { return .red }
      if let session, session.isConnected { return .green }
      if let session, session.isActive { return palette.warning }
      return .secondary.opacity(tab.isWelcome ? 0.35 : 0.5)
    }()

    HStack(spacing: 6) {
      Button {
        workspace.activateTerminal(tab.id)
      } label: {
        HStack(spacing: 6) {
          if tab.isPinned {
            Image(systemName: "pin.fill").font(.system(size: 10))
              .accessibilityLabel(preferences.text("terminal.tab.pinned"))
          }
          if session?.hasUnreadOutput == true {
            Image(systemName: "waveform")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(palette.accentForeground)
              .accessibilityLabel(preferences.text("terminal.tab.unread"))
              .help(preferences.text("terminal.tab.unread"))
          } else {
            Circle().fill(dotColor).frame(width: 6, height: 6)
          }
          if let title = tab.title {
            Text(verbatim: title)
              .lineLimit(1)
              .truncationMode(.middle)
              .frame(maxWidth: toolbarCompact ? 156 : 220, alignment: .leading)
          } else if tab.isWelcome {
            Text(preferences.text("terminal.start"))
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
      #if os(macOS)
        .simultaneousGesture(TapGesture(count: 2).onEnded { rename() })
      #endif
      .help(
        Text(
          verbatim: session.map {
            "\($0.target.username)@\($0.target.host):\($0.target.port) · \(preferences.text($0.statusKey))"
          } ?? preferences.text(tab.isWelcome ? "terminal.start" : "terminal.tab")))

      if !tab.isWelcome || workspace.tabs.count > 1 {
        IconButton(key: "action.closeTab", symbol: "xmark", macSize: 18) {
          workspace.requestSessionEnd(tab.id)
        }
        .font(.system(size: 9, weight: .semibold))
        #if os(macOS)
          .buttonStyle(SidebarButtonStyle())
        #else
          .buttonStyle(.plain)
        #endif
        .foregroundStyle(.secondary)
        #if os(macOS)
          .opacity(isSelected || hovered ? 0.9 : 0)
          .allowsHitTesting(isSelected || hovered)
        #else
          .opacity(isSelected || hovered ? 0.9 : 0.45)
        #endif
      }
    }
    .padding(.leading, 10)
    .padding(.trailing, (!tab.isWelcome || workspace.tabs.count > 1) ? 6 : 10)
    .frame(minWidth: tab.isWelcome ? nil : 104, minHeight: 28, maxHeight: 28)
    .background {
      if isSelected {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(palette.activeTab)
      } else if hovered {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(palette.hover)
      }
    }
    .overlay(alignment: .top) {
      if isSelected {
        Capsule()
          .fill(envBadge?.tintColor(in: scheme) ?? palette.accentForeground)
          .frame(height: 2)
          .padding(.horizontal, 8)
      }
    }
    .overlay {
      if isSelected {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(
            envBadge?.tintColor(in: scheme).opacity(0.55) ?? palette.activeTabBorder,
            lineWidth: 0.75)
      }
    }
    .foregroundStyle(isSelected ? .primary : .secondary)
    .onHover { hovered = $0 }
    .contextMenu { contextActions() }
  }
}
