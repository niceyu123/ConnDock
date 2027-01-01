import SwiftUI

#if os(macOS)
  import AppKit
  import UniformTypeIdentifiers

  enum TabStripLayout {
    static let inset: CGFloat = 8
    static func edge(at x: CGFloat, width: CGFloat) -> Edge? {
      guard width > 0, x >= 0, x <= width else { return nil }
      let margin = min(30, width / 4)
      if x <= margin { return .leading }
      if x >= width - margin { return .trailing }
      return nil
    }

    /// Keep the add button next to the tabs. Once the minimum is reached
    /// the strip scrolls instead of squeezing the title and close control.
    static func itemWidth(viewport: CGFloat, count: Int, reserved: CGFloat = 0) -> CGFloat? {
      guard count >= 4, viewport > 0 else { return nil }
      let available = viewport - reserved - 16 - 29 - CGFloat(count) * 3
      return min(164, max(104, (available / CGFloat(count)).rounded(.down)))
    }
  }

  /// Use the original midpoints for the entire drag. Measuring the moving
  /// neighbors would repeatedly swap them back and forth under a still cursor.
  struct TabDragLayout {
    let source: UUID
    let frames: [UUID: CGRect]

    /// Locate a clipped slot in the frozen layout, including partially visible tabs.
    func nextSlot(at edge: Edge, visible: ClosedRange<CGFloat>, in tabs: [WorkspaceTab]) -> Int? {
      if edge == .leading {
        return tabs.lastIndex { tab in
          guard let frame = frames[tab.id] else { return false }
          return frame.minX < visible.lowerBound - 1
        }
      }
      return tabs.firstIndex { tab in
        guard let frame = frames[tab.id] else { return false }
        return frame.maxX > visible.upperBound + 1
      }
    }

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
    @Binding var origin: CGFloat
    @Binding var edgeX: CGFloat?
    let viewport: CGFloat

    func validateDrop(info: DropInfo) -> Bool {
      guard let drag else { return false }
      return workspace.tabs.contains { $0.id == drag.source }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
      let x = info.location.x
      let next = TabStripLayout.edge(at: x, width: viewport) == nil ? nil : x
      if edgeX != next { edgeX = next }
      let destination = drag?.destination(at: x - origin, in: workspace.tabs)
      if target != destination { target = destination }
      return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
      target = nil
      edgeX = nil
    }

    func performDrop(info: DropInfo) -> Bool {
      defer {
        edgeX = nil
        target = nil
        drag = nil
      }
      guard let drag,
        let destination = drag.destination(at: info.location.x - origin, in: workspace.tabs)
      else { return false }
      return workspace.moveTab(drag.source, to: destination)
    }
  }
#endif

struct TerminalTabBar: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.workspacePalette) private var palette
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Namespace private var selectionIndicator
  var toolbarCompact = false
  #if os(macOS)
    @State private var showsTabList = false
    @State private var viewport: CGFloat = 0
    private struct Clipping: Equatable {
      var origin: CGFloat = TabStripLayout.inset
      var end: CGFloat = 0
      var left = false
      var right = false
    }
    @State private var clipping = Clipping()
    @Namespace private var stripSpace
    @State private var frames: [UUID: CGRect] = [:]
    @State private var suppressesWindowDrag = false
    @State private var drag: TabDragLayout?
    @State private var dropTarget: UUID?
    @State private var edgeX: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
      let terminalCount = tabs.filter { !$0.isWelcome && !$0.isMonitor }.count
      let reserved: CGFloat =
        (tabs.contains(where: \.isWelcome) ? 100 : 78)
        + (tabs.contains(where: \.isMonitor) ? 130 : 108)
      let itemWidth = TabStripLayout.itemWidth(
        viewport: viewport, count: terminalCount, reserved: reserved + 24)
    #else
      let tabs = workspace.tabs
      let itemWidth: CGFloat? = nil
    #endif
    let titles = workspace.distinctSessionTitles
    HStack(spacing: 0) {
      ScrollViewReader { scroll in
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 3) {
            #if os(macOS)
              if !tabs.contains(where: \.isWelcome) {
                pageButton("terminal.start", symbol: "square.grid.2x2", action: workspace.showStart)
                  .accessibilityIdentifier("terminal.showStart")
              }
            #endif
            ForEach(tabs) { tab in
              TerminalTabItem(
                tab: tab,
                title: titles[tab.id] ?? tab.displayTitle(preferences),
                itemWidth: tab.isWelcome || tab.isMonitor
                  ? nil : itemWidth.map { $0 + (tab.id == workspace.selection ? 24 : 0) },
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
                      if !session.isConnectionTest {
                        Button(preferences.text("terminal.tab.duplicate")) {
                          Task { await workspace.duplicateSession(tab.id, sessionID: session.id) }
                        }
                      }
                      Button(preferences.text("route.details")) {
                        workspace.detailTab = .init(id: tab.id)
                      }
                      if !session.isActive && !session.isConnectionTest {
                        Button(preferences.text("ssh.action.reconnect")) {
                          workspace.activateTerminal(tab.id)
                          workspace.requestReconnect()
                        }
                      }
                      if let address = session.assetAddress {
                        Button(preferences.text("route.copyAsset")) {
                          _ = copyToPasteboard(address)
                        }
                      }
                      Button(preferences.text("hosts.copyEndpoint")) {
                        _ = copyToPasteboard(session.target.compactEndpoint)
                      }
                      if let id = session.sourceHostID, workspace.library?.host(id) != nil,
                        session.connectionOptions.bastionMode
                      {
                        Button(preferences.text("route.editGateway")) {
                          workspace.requestEditHost(id)
                        }
                      }
                      if !session.connectionOptions.route.isEmpty {
                        Menu(preferences.text("route.editHop")) {
                          ForEach(session.connectionOptions.route, id: \.self) { id in
                            if let host = workspace.library?.host(id) {
                              Button {
                                workspace.requestEditHost(id)
                              } label: {
                                Text(verbatim: host.title)
                              }
                            }
                          }
                        }
                      }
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
                    if !tab.isMonitor { tabSplitActions(tab) }
                    Divider()
                    Button(preferences.text("action.closeTab")) {
                      workspace.requestSessionEnd(tab.id)
                    }
                    .disabled(tab.isWelcome && workspace.tabs.count == 1)
                    Button(preferences.text("terminal.tab.closeOthers")) {
                      workspace.requestBulkClose(relativeTo: tab.id, rightOnly: false)
                    }
                    .disabled(workspace.closeTargets(relativeTo: tab.id, rightOnly: false).isEmpty)
                    Button(preferences.text("terminal.tab.closeRight")) {
                      workspace.requestBulkClose(relativeTo: tab.id, rightOnly: true)
                    }
                    .disabled(workspace.closeTargets(relativeTo: tab.id, rightOnly: true).isEmpty)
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
                    .strokeBorder(palette.accentForeground, lineWidth: 1.5)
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

            #if os(macOS)
              if !tabs.contains(where: \.isMonitor) {
                pageButton(
                  "monitor.overview", symbol: "waveform.path.ecg",
                  action: workspace.showMonitorOverview
                )
                .accessibilityIdentifier("monitor.showOverview")
              }
            #endif
            newTabButton.padding(.leading, 3).id("newTerminalTab")
          }
          #if os(macOS)
            .coordinateSpace(name: selectionIndicator)
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : WorkspaceMotion.reorder, value: tabs.map(\.id))
            .animation(WorkspaceMotion.selection, value: workspace.selection)
            .animation(WorkspaceMotion.hover, value: preview != nil)
            .onChange(of: workspace.tabs.map(\.id)) { _, ids in
              let liveIDs = Set(ids)
              frames = frames.filter { liveIDs.contains($0.key) }
              drag = nil
              edgeX = nil
              dropTarget = nil
            }
          #endif
          #if os(macOS)
            .padding(.horizontal, TabStripLayout.inset)
          #else
            .padding(.horizontal, 8)
          #endif
          .padding(.vertical, 5)
          #if os(macOS)
            .onGeometryChange(for: Clipping.self) { [stripSpace, viewport] proxy in
              let bounds = proxy.frame(in: .named(stripSpace))
              return Clipping(
                origin: bounds.minX + TabStripLayout.inset, end: bounds.maxX,
                left: bounds.minX < -1, right: viewport > 0 && bounds.maxX > viewport + 1)
            } action: { edges in
              clipping = edges
              if let drag, let edgeX {
                dropTarget = drag.destination(at: edgeX - edges.origin, in: workspace.tabs)
              }
            }
          #endif
        }
        #if os(macOS)
          .coordinateSpace(name: stripSpace)
          .simultaneousGesture(
            SpatialTapGesture(count: 2).onEnded { event in
              guard !clipping.right, clipping.end > 0, event.location.x > clipping.end,
                workspace.acceptsWorkspaceCommands
              else { return }
              workspace.showQuickConnect = true
            }
          )
          // Keep the drop region stationary while the tab content scrolls.
          .onDrop(
            of: [TabDropDelegate.type],
            delegate: TabDropDelegate(
              workspace: workspace, drag: $drag, target: $dropTarget,
              origin: $clipping.origin, edgeX: $edgeX, viewport: viewport)
          )
          .task(id: edgeX.flatMap { TabStripLayout.edge(at: $0, width: viewport) }) {
            guard let edgeX, let edge = TabStripLayout.edge(at: edgeX, width: viewport) else {
              return
            }
            // A short dwell keeps ordinary drops at the end of a tab stable.
            while !Task.isCancelled {
              do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
              guard let drag, self.edgeX != nil else { return }
              let visible = (-clipping.origin)...(viewport - clipping.origin)
              // The tab order on screen is a preview. Scroll to the slot,
              // not the identity of a neighbor that has already moved aside.
              guard let index = drag.nextSlot(at: edge, visible: visible, in: workspace.tabs) else {
                return
              }
              let order = dropTarget.flatMap { workspace.tabOrder(moving: drag.source, to: $0) }
              let id = (order ?? workspace.tabs)[index].id
              withAnimation(reduceMotion ? nil : WorkspaceMotion.hover) {
                scroll.scrollTo(id, anchor: edge == .leading ? .leading : .trailing)
              }
            }
          }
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
          // Track the stationary viewport, not the clipped HStack. Scrolling
          // or moving a neighbor must not hand a tab drag over to the window.
          .onContinuousHover { phase in
            guard !clipping.left, !clipping.right else { return }
            switch phase {
            case .active(let point):
              setTabHover(point.x >= clipping.origin && point.x <= clipping.end)
            case .ended:
              setTabHover(false)
            }
          }
          // A fully occupied strip has no window drag area. AppKit may
          // drop hover tracking when a scroll or a popover moves content.
          .onChange(of: clipping.left || clipping.right) { _, full in
            setTabHover(full)
          }
          .onDisappear { setTabHover(false) }
        #endif
        .onChange(of: workspace.selection, initial: true) { _, selection in
          scroll.scrollTo(selection)
        }
        .onChange(of: workspace.tabs.map(\.isPinned)) { old, new in
          if old.count == new.count { scroll.scrollTo(workspace.selection) }
        }
        .onChange(of: workspace.tabs.count) { oldCount, count in
          if count > oldCount {
            if workspace.selectedTab?.isWelcome == true {
              scroll.scrollTo(workspace.selection)
            } else {
              scroll.scrollTo("newTerminalTab", anchor: .trailing)
            }
          } else if count < oldCount {
            #if os(macOS)
              withAnimation(reduceMotion ? nil : WorkspaceMotion.reorder) {
                scroll.scrollTo(workspace.selection)
              }
            #endif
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
    private func pageButton(_ key: String, symbol: String, action: @escaping () -> Void)
      -> some View
    {
      Button(action: action) {
        HStack(spacing: 6) {
          Image(systemName: symbol).accessibilityHidden(true)
          Copy(key)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10).frame(height: 28)
      }
      .fixedSize().buttonStyle(SidebarButtonStyle())
    }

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
        .foregroundStyle(overflow ? palette.accentForeground : .secondary)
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
  @Environment(\.workspacePalette) private var palette
  let tab: WorkspaceTab
  let title: String
  let itemWidth: CGFloat?
  let selectionIndicator: Namespace.ID
  let toolbarCompact: Bool
  let rename: () -> Void
  @ViewBuilder let contextActions: () -> ContextContent
  @State private var hovered = false

  var body: some View {
    let isSelected = workspace.selection == tab.id
    let session = workspace.session(for: tab.id)
    let symbol: String = {
      if session?.state == .failed { return "exclamationmark.triangle" }
      if tab.isMonitor { return "waveform.path.ecg" }
      if let split = workspace.terminalSplits.first(where: { $0.contains(tab.id) }) {
        return split.axis.symbol
      }
      if tab.isWelcome { return "square.grid.2x2" }
      return "terminal"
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
          if let session,
            session.isActive && (!session.isConnected || session.assetStage == .waiting)
          {
            ProgressView().controlSize(.mini).frame(width: 12, height: 12)
              .accessibilityLabel(preferences.text(session.statusKey))
          } else if session?.hasUnreadOutput == true {
            Image(systemName: "waveform")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(palette.accentForeground)
              .accessibilityLabel(preferences.text("terminal.tab.unread"))
              .help(preferences.text("terminal.tab.unread"))
          } else {
            Image(systemName: symbol)
              .foregroundStyle(
                session?.state == .failed
                  ? palette.critical : (isSelected ? palette.accentForeground : Color.secondary)
              )
              .frame(width: 14)
              .accessibilityHidden(true)
          }
          Text(verbatim: title)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: toolbarCompact ? 156 : 220, alignment: .leading)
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
            [
              title, $0.displayEndpoint,
              $0.assetAddress == nil ? nil : $0.target.host + ":" + String($0.target.port),
              preferences.text($0.statusKey),
            ].compactMap { $0 }.joined(separator: "\n")
          } ?? title))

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
      minWidth: tab.isWelcome || tab.isMonitor ? nil : (itemWidth ?? 104), maxWidth: itemWidth,
      minHeight: 28,
      maxHeight: 28
    )
    .background {
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(isSelected ? palette.activeTab : hovered ? palette.hover : Color.clear)
        .animation(WorkspaceMotion.hover, value: hovered)
    }
    .overlay(alignment: .bottom) {
      if isSelected {
        Capsule()
          .fill(palette.accentForeground)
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
          .strokeBorder(palette.activeTabBorder, lineWidth: 0.75)
      }
    }
    .foregroundStyle(isSelected ? .primary : .secondary)
    .onHover { hovered = $0 }
    .contextMenu { contextActions() }
  }
}
