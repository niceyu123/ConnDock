import SwiftUI

#if os(macOS)
  import AppKit
  import UniformTypeIdentifiers

  enum TabStripLayout {
    /// Keep the add button next to the tabs. Once the minimum is reached
    /// the strip scrolls instead of squeezing the title and close control.
    static func itemWidth(viewport: CGFloat, count: Int) -> CGFloat? {
      guard count >= 4, viewport > 0 else { return nil }
      let available = viewport - 16 - 29 - CGFloat(count) * 3
      return min(164, max(104, (available / CGFloat(count)).rounded(.down)))
    }
  }

  /// Use the original midpoints for the entire drag. Measuring the moving
  /// neighbors would repeatedly swap them back and forth under a still cursor.
  struct TabDragLayout {
    let source: UUID
    let frames: [UUID: CGRect]

    func destination(at x: CGFloat, in tabs: [WorkspaceTab]) -> UUID? {
      guard let origin = frames[source], tabs.contains(where: { $0.id == source }) else {
        return nil
      }
      if x > origin.midX {
        return tabs.last { tab in
          guard let mid = frames[tab.id]?.midX else { return false }
          return mid > origin.midX && mid <= x
        }?.id
      }
      return tabs.first { tab in
        guard let mid = frames[tab.id]?.midX else { return false }
        return mid < origin.midX && mid >= x
      }?.id
    }
  }

  private struct TabDropDelegate: DropDelegate {
    static let type = UTType(exportedAs: "com.ruohai.conndock.terminal-tab", conformingTo: .data)
    let workspace: WorkspaceState
    @Binding var drag: TabDragLayout?
    @Binding var target: UUID?

    func validateDrop(info: DropInfo) -> Bool {
      guard let drag else { return false }
      return workspace.tabs.contains { $0.id == drag.source }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
      let destination = drag?.destination(at: info.location.x, in: workspace.tabs)
      if target != destination { target = destination }
      return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
      target = nil
    }

    func performDrop(info: DropInfo) -> Bool {
      defer {
        target = nil
        drag = nil
      }
      guard let drag, let destination = drag.destination(at: info.location.x, in: workspace.tabs)
      else { return false }
      return workspace.moveTab(drag.source, to: destination)
    }
  }
#endif

struct TerminalTabBar: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Namespace private var selectionIndicator
  var toolbarCompact = false
  #if os(macOS)
    @State private var showsTabList = false
    @State private var viewport: CGFloat = 0
    private struct Clipping: Equatable {
      var left = false
      var right = false
    }
    @State private var clipping = Clipping()
    @Namespace private var stripSpace
    @State private var frames: [UUID: CGRect] = [:]
    @State private var suppressesWindowDrag = false
    @State private var drag: TabDragLayout?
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
    #if os(macOS)
      let preview = drag.flatMap { drag in
        dropTarget.flatMap { workspace.tabOrder(moving: drag.source, to: $0) }
      }
      let tabs = preview ?? workspace.tabs
      let itemWidth = TabStripLayout.itemWidth(viewport: viewport, count: tabs.count)
    #else
      let tabs = workspace.tabs
      let itemWidth: CGFloat? = nil
    #endif
    HStack(spacing: 0) {
      ScrollViewReader { scroll in
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 3) {
            ForEach(tabs) { tab in
              TerminalTabItem(
                tab: tab,
                itemWidth: tab.isWelcome ? nil : itemWidth,
                selectionIndicator: selectionIndicator,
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
                .opacity(preview != nil && drag?.source == tab.id ? 0.18 : 1)
                .overlay {
                  if preview != nil && drag?.source == tab.id {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(WorkspacePalette(scheme: scheme).accentForeground, lineWidth: 1.5)
                    .allowsHitTesting(false)
                  }
                }
                .onGeometryChange(for: CGRect.self) { [selectionIndicator] proxy in
                  proxy.frame(in: .named(selectionIndicator))
                } action: {
                  frames[tab.id] = $0
                }
                .contentShape(Rectangle())
                .onDrag {
                  drag = TabDragLayout(source: tab.id, frames: frames)
                  dropTarget = nil
                  let provider = NSItemProvider()
                  // Only the local delegate needs the drag marker. Keep session data private.
                  provider.registerDataRepresentation(
                    forTypeIdentifier: TabDropDelegate.type.identifier, visibility: .ownProcess
                  ) { completion in
                    completion(Data(), nil)
                    return nil
                  }
                  return provider
                }
                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .leading)))
              #endif
            }

            newTabButton.padding(.leading, 3).id("newTerminalTab")
          }
          #if os(macOS)
            .coordinateSpace(name: selectionIndicator)
            // Keep titlebar dragging on the empty background. AppKit can
            // otherwise drag the window and a tab during the same gesture.
            .onHover { setTabHover($0) }
            .onDisappear { setTabHover(false) }
            .contentShape(Rectangle())
            .onDrop(
              of: [TabDropDelegate.type],
              delegate: TabDropDelegate(workspace: workspace, drag: $drag, target: $dropTarget)
            )
            .animation(WorkspaceMotion.reorder, value: tabs.map(\.id))
            .animation(WorkspaceMotion.selection, value: workspace.selection)
            .animation(WorkspaceMotion.hover, value: preview != nil)
            .onChange(of: workspace.tabs.map(\.id)) { _, ids in
              let liveIDs = Set(ids)
              frames = frames.filter { liveIDs.contains($0.key) }
              drag = nil
              dropTarget = nil
            }
          #endif
          .padding(.horizontal, 8)
          .padding(.vertical, 5)
          #if os(macOS)
            .onGeometryChange(for: Clipping.self) { [stripSpace, viewport] proxy in
              let bounds = proxy.frame(in: .named(stripSpace))
              return Clipping(
                left: bounds.minX < -1, right: viewport > 0 && bounds.maxX > viewport + 1)
            } action: { edges in
              clipping = edges
            }
          #endif
        }
        #if os(macOS)
          .coordinateSpace(name: stripSpace)
          .onGeometryChange(for: CGFloat.self) {
            $0.size.width
          } action: { width in
            viewport = width
          }
          .onChange(of: viewport) { old, width in
            if width < old { scroll.scrollTo(workspace.selection) }
          }
          .mask {
            HStack(spacing: 0) {
              if clipping.left {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: 18)
              }
              Rectangle().fill(.black)
              if clipping.right {
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: 18)
              }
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
    private func setTabHover(_ hovering: Bool) {
      guard let window = workspace.workspaceWindow else { return }
      if hovering && window.isMovable {
        suppressesWindowDrag = true
        window.isMovable = false
      } else if !hovering && suppressesWindowDrag {
        suppressesWindowDrag = false
        window.isMovable = true
      }
    }

    private func beginRename(_ tab: WorkspaceTab) {
      guard let session = workspace.session(for: tab.id) else { return }
      proposedTitle = tab.title ?? session.target.title
      renameTarget = RenameTarget(id: tab.id, sessionID: session.id, original: session.target.title)
    }

    private var tabSwitcher: some View {
      let overflow = clipping.left || clipping.right
      return Button {
        guard workspace.acceptsWorkspaceCommands else { return }
        showsTabList.toggle()
      } label: {
        HStack(spacing: 4) {
          Text(workspace.tabs.count, format: .number).monospacedDigit()
          Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(overflow ? WorkspacePalette(scheme: scheme).accentForeground : .secondary)
        .padding(.horizontal, 7).frame(height: 26)
        .modifier(SidebarHighlight(selected: overflow))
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
      .accessibilityValue(
        preferences.text(overflow ? "terminal.tab.overflow" : "terminal.tab.list")
      )
      .accessibilityIdentifier("terminalTabList")
      .help(preferences.text(overflow ? "terminal.tab.overflow" : "terminal.tab.list"))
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
  let itemWidth: CGFloat?
  let selectionIndicator: Namespace.ID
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
              .fixedSize()
              .accessibilityLabel(preferences.text("terminal.tab.pinned"))
          }
          if let session, session.isActive && !session.isConnected {
            ProgressView().controlSize(.mini).frame(width: 12, height: 12)
              .accessibilityLabel(preferences.text(session.statusKey))
          } else if session?.hasUnreadOutput == true {
            Image(systemName: "waveform")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(palette.accentForeground)
              .accessibilityLabel(preferences.text("terminal.tab.unread"))
              .help(preferences.text("terminal.tab.unread"))
          } else {
            Circle().fill(dotColor).frame(width: 6, height: 6)
              .animation(WorkspaceMotion.selection, value: dotColor)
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
        .lineLimit(1)
        .frame(maxWidth: itemWidth == nil ? nil : .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("terminalTab.\(tab.ordinal)")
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
        .fixedSize()
        #if os(macOS)
          .buttonStyle(SidebarButtonStyle())
        #else
          .buttonStyle(.plain)
        #endif
        .foregroundStyle(.secondary)
        #if os(macOS)
          .opacity(isSelected || hovered ? 0.9 : 0)
          .allowsHitTesting(isSelected || hovered)
          .animation(WorkspaceMotion.hover, value: hovered)
        #else
          .opacity(isSelected || hovered ? 0.9 : 0.45)
        #endif
      }
    }
    .padding(.leading, 10)
    .padding(.trailing, (!tab.isWelcome || workspace.tabs.count > 1) ? 6 : 10)
    .frame(
      minWidth: tab.isWelcome ? nil : (itemWidth ?? 104), maxWidth: itemWidth, minHeight: 28,
      maxHeight: 28
    )
    .background {
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(isSelected ? palette.activeTab : hovered ? palette.hover : Color.clear)
        .animation(WorkspaceMotion.hover, value: hovered)
    }
    .overlay(alignment: .top) {
      if isSelected {
        Capsule()
          .fill(envBadge?.tintColor(in: scheme) ?? palette.accentForeground)
          .frame(height: 2)
          #if os(macOS)
            .matchedGeometryEffect(id: "activeTab", in: selectionIndicator)
          #endif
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
