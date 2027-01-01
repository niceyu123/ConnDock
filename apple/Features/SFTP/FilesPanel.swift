import SSHCoreBridge
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

struct FilesPanel: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.workspacePalette) private var palette
  @State private var fallbackTool = "files"
  private var selected: String {
    get { workspace.selectedSession?.selectedTool ?? fallbackTool }
    nonmutating set {
      if let session = workspace.selectedSession {
        session.selectedTool = newValue
      } else {
        fallbackTool = newValue
      }
    }
  }
  #if os(macOS)
    @Namespace private var tabSelection
  #endif

  private var isExpanded: Bool {
    #if os(macOS)
      preferences.filesVisible && workspace.selectedTab?.isMonitor != true
    #else
      true
    #endif
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        #if os(macOS)
          ViewThatFits(in: .horizontal) {
            panelTabs(.all).fixedSize()
            panelTabs(.current).fixedSize()
            panelTabs(.icons)
          }
        #else
          panelTabs(.all)
        #endif
        Spacer(minLength: 0)
        #if os(macOS)
          if let session = workspace.selectedSession, session.isActive,
            !session.isConnectionTest, !session.connectionOptions.filesOnly
          {
            let visible = session.showsCommandBar(pinned: preferences.commandBarPinned)
            IconButton(key: "terminal.commandInput.title", symbol: "text.cursor", macSize: 24) {
              session.commandBarOverride = !visible
            }
            .buttonStyle(SidebarButtonStyle(selected: visible))
            .accessibilityAddTraits(visible ? .isSelected : [])
            .accessibilityIdentifier("terminal.toggleCommandInput")

            Rectangle()
              .fill(palette.border)
              .frame(width: 1, height: 12)
              .padding(.horizontal, 2)
          }
          IconButton(
            key: isExpanded ? "layout.hideFiles" : "layout.showFiles",
            symbol: isExpanded ? "chevron.down" : "chevron.up",
            macSize: 24
          ) {
            preferences.filesVisible.toggle()
          }
          .buttonStyle(SidebarButtonStyle())
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("sftp.togglePanel")
        #endif
      }
      .padding(.horizontal, 10).frame(height: 34)
      if isExpanded {
        Rectangle().fill(palette.border).frame(height: 1)
        if selected == "commands" {
          CommandsPanel()
        } else if selected == "tunnels" {
          TunnelsPanel().id(workspace.selectedSession?.id)
        } else if let session = workspace.selectedSession, let model = session.files {
          if selected == "files", session.pendingAssetFiles, session.isConnected,
            session.assetStage == .waiting
          {
            PanelLoading(key: "jms.waitingShell")
          } else if selected == "files" {
            ZStack(alignment: .bottomTrailing) {
              RemoteFileBrowser(
                model: model, target: session.target, terminalDirectory: session.remoteDirectory,
                bastionMode: session.connectionOptions.bastionMode,
                shouldDeferInitialSFTP: session.shouldDeferInitialSFTP
              )
              .id(session.id)

              if let transfer = model.transfers.first(where: { $0.status.isActive })
                ?? model.transfers.first(where: { $0.status == .queued })
                ?? model.transfers.last(where: \.needsExport)
                ?? model.transfers.last(where: { $0.status == .failed })
                ?? model.transfers.last
              {
                FloatingTransferToast(
                  model: model,
                  transfer: transfer,
                  activeCount: model.transfers.filter(\.inProgress).count,
                  onShowAll: { selected = "transfers" }
                )
                .id(transfer.id)
                .padding(.trailing, 14)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
              }
            }
            .animation(WorkspaceMotion.selection, value: model.transfers.count)
          } else {
            TransferList(model: model).id(session.id)
          }
        } else {
          EmptyPanel(
            symbol: "folder.badge.questionmark", title: "sftp.empty", detail: "sftp.emptyDetail",
            compact: true)
        }
      }
    }
    .background(palette.panel)
    #if os(macOS)
      .onChange(of: workspace.commandToReveal) { _, id in
        if id != nil { select("commands") }
      }
    #endif
    .onChange(of: workspace.selectedSession?.files?.showUploadImporter) { _, value in
      if value == true {
        selected = "files"
        preferences.filesVisible = true
      }
    }
  }

  private enum PanelLabels { case all, current, icons }

  private func activityCount(_ count: Int, palette: WorkspacePalette) -> some View {
    Text(count, format: .number)
      .font(.system(size: 10, weight: .semibold).monospacedDigit())
      .foregroundStyle(palette.onPrimaryButton)
      .padding(.horizontal, 5).padding(.vertical, 1)
      .background(palette.primaryButton, in: Capsule())
      .fixedSize()
  }

  private func panelTabs(_ labels: PanelLabels) -> some View {
    return HStack(spacing: 4) {
      ForEach(["files", "transfers", "commands", "tunnels"], id: \.self) { tab in
        let active = selected == tab && isExpanded
        let titleKey =
          tab == "commands" ? "commands.title" : tab == "tunnels" ? "tunnels.title" : "sftp.\(tab)"
        let symbol =
          tab == "files"
          ? "folder"
          : tab == "transfers"
            ? "arrow.up.arrow.down" : tab == "commands" ? "terminal" : "arrow.left.arrow.right"
        Button {
          select(tab)
        } label: {
          HStack(spacing: 5) {
            if labels == .all || (labels == .current && selected == tab) {
              SymbolLabel(key: titleKey, symbol: symbol)
            } else {
              Image(systemName: symbol).frame(minWidth: 18)
                .accessibilityLabel(preferences.text(titleKey))
            }
            if tab == "transfers", let model = workspace.selectedSession?.files {
              let running = model.transfers.filter(\.inProgress)
              let count = running.count
              if count > 0 {
                activityCount(count, palette: palette)
                if labels != .icons, !isExpanded, count == 1,
                  let fraction = running.first?.fractionCompleted
                {
                  TransferPercentage(fraction: fraction)
                    .id(running.first?.id)
                }
              }
              let failed = model.transfers.filter { $0.status == .failed }.count
              let pending = model.transfers.filter(\.needsExport).count
              if failed + pending > 0 {
                let tint = failed > 0 ? palette.critical : palette.warning
                let detail = String(
                  format: preferences.text("sftp.queue.summary"), Int32(failed), Int32(pending))
                HStack(spacing: 3) {
                  Image(
                    systemName: failed > 0 ? "exclamationmark.circle.fill" : "square.and.arrow.down"
                  )
                  Text(failed + pending, format: .number).monospacedDigit()
                }
                .font(.caption.weight(.semibold)).foregroundStyle(tint)
                .padding(.horizontal, 5).padding(.vertical, 2).background(
                  tint.opacity(0.12), in: Capsule()
                )
                .accessibilityElement(children: .ignore).accessibilityLabel(detail).help(detail)
              }
            } else if tab == "tunnels",
              let count = workspace.selectedSession?.tunnels?.activeCount,
              count > 0
            {
              activityCount(count, palette: palette)
            }
          }
          .lineLimit(1)
          .font(.system(size: 11.5, weight: active ? .semibold : .regular))
          .foregroundStyle(active ? palette.accentForeground : Color.secondary)
          .padding(.horizontal, preferences.compactWorkspace ? 5 : 9)
          .frame(height: 34)
          .overlay(alignment: .bottom) {
            if active {
              Capsule()
                .fill(palette.accentForeground)
                .frame(height: 2)
                #if os(macOS)
                  .matchedGeometryEffect(id: labels, in: tabSelection)
                #endif
                .padding(.horizontal, 6)
            }
          }
          .contentShape(Rectangle())
        }
        #if os(macOS)
          .buttonStyle(SidebarButtonStyle())
          .help(preferences.text(titleKey))
        #else
          .buttonStyle(.plain)
        #endif
        .accessibilityIdentifier("sftp.tab.\(tab)")
        .accessibilityAddTraits(active ? .isSelected : [])
      }
    }
    #if os(macOS)
      .animation(WorkspaceMotion.selection, value: selected)
    #endif
  }

  private func select(_ tab: String) {
    #if os(macOS)
      preferences.filesVisible = true
    #endif
    selected = tab
  }
}

#if os(macOS)
  private struct RefreshingDirectory: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turning = false

    var body: some View {
      if reduceMotion {
        ProgressView().controlSize(.mini)
      } else {
        Image(systemName: "arrow.clockwise")
          .rotationEffect(.degrees(turning ? 360 : 0))
          .onAppear {
            withAnimation(.linear(duration: 0.85).repeatForever(autoreverses: false)) {
              turning = true
            }
          }
      }
    }
  }
#endif

#if os(macOS)
  struct FileDragRange: Equatable {
    static let rowHeight: CGFloat = 26
    let start: Int
    let end: Int

    init?(from: CGFloat, to: CGFloat, count: Int) {
      guard count > 0, from.isFinite, to.isFinite,
        max(from, to) >= 0, min(from, to) < CGFloat(count) * Self.rowHeight
      else { return nil }
      func index(_ y: CGFloat) -> Int {
        Int(min(CGFloat(count - 1), max(0, y / Self.rowHeight)))
      }
      start = index(from)
      end = index(to)
    }
  }

  // Draw the preview independently of the rows. No selection sets, toolbar
  // changes or per-file geometry are needed while the pointer is moving.
  private struct FileMarquee: ViewModifier {
    let count: Int
    let request: ListingRequest
    let context: FileActionContext?
    let tint: Color
    let commit: (FileDragRange?, FileActionContext, ListingRequest, Bool) -> Void
    @State private var preview: Preview?
    @GestureState private var dragging = false
    private struct Preview {
      let origin: CGPoint
      var point: CGPoint
      let context: FileActionContext
      let request: ListingRequest
      let adding: Bool
    }

    func body(content: Content) -> some View {
      content
        .overlay(alignment: .topLeading) {
          if dragging, let preview {
            let a = preview.origin
            let b = preview.point
            ZStack(alignment: .topLeading) {
              if let range = FileDragRange(from: a.y, to: b.y, count: count) {
                Rectangle().fill(tint.opacity(0.10))
                  .frame(
                    height: CGFloat(abs(range.end - range.start) + 1) * FileDragRange.rowHeight
                  )
                  .offset(y: CGFloat(min(range.start, range.end)) * FileDragRange.rowHeight)
              }
              Rectangle().fill(tint.opacity(0.12))
                .overlay { Rectangle().strokeBorder(tint.opacity(0.8)) }
                .frame(width: max(1, abs(b.x - a.x)), height: max(1, abs(b.y - a.y)))
                .offset(x: min(a.x, b.x), y: min(a.y, b.y))
            }
            .allowsHitTesting(false).accessibilityHidden(true)
          }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
          DragGesture(minimumDistance: 5)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
              guard let context else { return }
              if preview == nil {
                preview = Preview(
                  origin: value.startLocation, point: value.location, context: context,
                  request: request,
                  adding: !NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty)
              }
              preview?.point = value.location
            }
            .onEnded { value in
              guard let preview else { return }
              self.preview = nil
              let range = FileDragRange(from: preview.origin.y, to: value.location.y, count: count)
              commit(range, preview.context, preview.request, preview.adding)
            }
        )
        .onChange(of: dragging) { _, active in if !active { preview = nil } }
    }
  }
#endif

private struct FileActionContext {
  let directory: String
  let directoryRevision: Int
  let selectionRevision: UInt64
}

private struct EntryRequest: Identifiable {
  let id = UUID()
  let entry: RemoteFileEntry
  let context: FileActionContext
}

struct UploadCollisionRequest {
  let destination: UploadDestination
  let sources: [FileUploadSource]
  let collisions: Set<RemoteNameID>

  func collides(_ source: FileUploadSource) -> Bool {
    collisions.contains(RemoteNameID(source.url.lastPathComponent))
  }
}

private struct RemoteFileBrowser: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.workspacePalette) private var palette
  @Bindable var model: RemoteFilesModel
  let target: ConnectionTarget
  var terminalDirectory: String? = nil
  var bastionMode = false
  var shouldDeferInitialSFTP = false
  private struct NameEditorRequest: Identifiable {
    let id = UUID()
    let entry: RemoteFileEntry?
    let context: FileActionContext
  }

  @State private var nameEditorRequest: NameEditorRequest?
  @State private var editRequest: RemoteEditRequest?
  @State private var chmodRequest: EntryRequest?
  @State private var deletingEntry: EntryRequest?
  @State private var uploadCollision: UploadCollisionRequest?
  @State private var uploadDestination: UploadDestination?
  @State private var isDropTargeted = false
  @State private var pathDraft: String?
  #if os(macOS)
    private struct FileDetails: Identifiable {
      let id = UUID()
      let entry: RemoteFileEntry
      let path: String
    }
    @State private var fileDetails: FileDetails?
    @State private var detailsCopyReceipt: UUID?
    @State private var copyReceipt: UUID?
    @State private var productionReview: CommandExecution?
    @State private var deletionBatch: RemoteFilesModel.Batch?
  #endif
  #if os(macOS)
    @State private var topRow: RemoteNameID?
    @State private var treePreview: Double?
    @State private var browserWidth: CGFloat = 800
    private var treeLimit: Double { min(320, max(140, Double(browserWidth) - 406)) }
    private var treeAvailable: Bool { browserWidth >= 546 }
    private var showsTree: Bool { treeAvailable && preferences.sftpTreeVisible }
    @State private var sizeColWidth: CGFloat = 68
    @State private var typeColWidth: CGFloat = 62
    @State private var modifiedColWidth: CGFloat = 136
    @State private var permissionsColWidth: CGFloat = 82
    @State private var ownerColWidth: CGFloat = 82
  #endif
  @FocusState private var field: BrowserField?

  private var directAddress: String? {
    bastionMode ? QuickConnectSpec.assetParts(target.username)?.address : nil
  }
  private var locationKey: String { directAddress == nil ? "jms.virtualRoot" : "jms.assetRoot" }
  private var usesSecondAddressRow: Bool {
    #if os(macOS)
      browserWidth < (bastionMode ? 740 : 640)
    #else
      false
    #endif
  }

  private enum BrowserField { case path, filter, list }

  private func actionContext(in directory: String?) -> FileActionContext? {
    guard let directory, let path = model.path, path.utf8.elementsEqual(directory.utf8),
      workspace.selectedSession?.files === model, model.isConnected, !model.isLoading
    else { return nil }
    return FileActionContext(
      directory: directory, directoryRevision: model.directoryRevision,
      selectionRevision: workspace.selectionRevision)
  }

  private func canSubmit(_ context: FileActionContext) -> Bool {
    guard workspace.selectedSession?.files === model,
      workspace.selectionRevision == context.selectionRevision,
      model.isConnected
    else { return false }
    guard model.directoryRevision == context.directoryRevision, !model.isLoading,
      let path = model.path, path.utf8.elementsEqual(context.directory.utf8)
    else {
      model.errorKey = "sftp.error.staleSelection"
      return false
    }
    return true
  }

  private func matchesFilter(_ name: String) -> Bool {
    RemoteFileFilter(query: model.fileFilter, hideDotFiles: model.listingHideDotFiles).matches(name)
  }

  private func toggleSort(_ key: RemoteFileSortKey) {
    if model.listingSort == key {
      model.listingAscending.toggle()
    } else {
      model.listingSort = key
      model.listingAscending = true
    }
  }

  private var browserContent: some View {
    let destination = model.uploadDestination
    let request = ListingRequest(
      revision: model.listingRevision, sort: model.listingSort, ascending: model.listingAscending,
      filter: RemoteFileFilter(query: model.fileFilter, hideDotFiles: model.listingHideDotFiles))
    let preparing = model.needsListing(request)
    let prepared = model.listing(request)
    let listing = prepared ?? RemoteFileListing([], filter: request.filter)
    let visibleEntries = listing.rows
    let selection = listing.selection(model.selectedNames)
    let downloadable =
      !selection.isEmpty && selection.allSatisfy { $0.kind == .regular || $0.kind == .symlink }
    let actionsDisabled =
      !model.isConnected || model.isLoading || model.path == nil
    return VStack(spacing: 0) {
      Group {
        HStack(spacing: 6) {
          HStack(spacing: 3) {
            #if os(macOS)
              IconButton(
                key: showsTree ? "sftp.hideTree" : "sftp.showTree",
                symbol: "sidebar.squares.left",
                macSize: 26
              ) {
                preferences.sftpTreeVisible.toggle()
              }
              .foregroundStyle(showsTree ? .primary : .secondary)
              .background(
                showsTree ? palette.selection : .clear,
                in: RoundedRectangle(cornerRadius: 6)
              )
              .accessibilityAddTraits(showsTree ? .isSelected : [])
              .accessibilityIdentifier("sftp.toggleTree")
              .disabled(!treeAvailable)
              IconButton(key: "sftp.back", symbol: "chevron.left", macSize: 24) {
                model.moveInHistory(by: -1)
              }.disabled(!model.canGoBack)
              IconButton(key: "sftp.forward", symbol: "chevron.right", macSize: 24) {
                model.moveInHistory(by: 1)
              }.disabled(!model.canGoForward)
            #endif
            IconButton(key: "sftp.parent", symbol: "arrow.up") {
              model.browse(RemotePaths.parent(model.path ?? "/"))
            }
            .disabled(model.path == nil || model.path == "/")
            #if !os(macOS)
              IconButton(key: "sftp.home", symbol: "house") { model.browse(".") }
            #endif
          }
          #if os(macOS)
            .buttonStyle(SidebarButtonStyle())
          #endif
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .disabled(!model.isConnected || model.isLoading)

          if !usesSecondAddressRow {
            addressBar(palette: palette)
              .disabled(!model.isConnected || model.isLoading)
          } else {
            Spacer(minLength: 0)
          }

          HStack(spacing: 3) {
            bookmarkControls
              .disabled(!model.isConnected || model.isLoading)

            Rectangle()
              .fill(palette.border)
              .frame(width: 1, height: 14)
              .padding(.horizontal, 3)

            Group {
              IconButton(key: "sftp.newDirectory", symbol: "folder.badge.plus") {
                guard let context = actionContext(in: model.path) else { return }
                nameEditorRequest = NameEditorRequest(entry: nil, context: context)
              }
              .disabled(actionsDisabled || destination == nil)
              .accessibilityIdentifier("sftp.newDirectory")

              IconButton(key: "action.upload", symbol: "square.and.arrow.up") {
                model.showUploadImporter = true
                uploadDestination = model.uploadDestination
              }
              .disabled(actionsDisabled || destination == nil)
              .accessibilityIdentifier("sftp.upload")

              IconButton(
                key: selection.count > 1 ? "sftp.batch.download" : "action.download",
                symbol: "square.and.arrow.down"
              ) {
                #if os(macOS)
                  downloadSelection(selection)
                #else
                  model.download()
                #endif
              }
              .disabled(actionsDisabled || !downloadable)
              .accessibilityIdentifier("sftp.download")

            }

            Rectangle()
              .fill(palette.border)
              .frame(width: 1, height: 14)
              .padding(.horizontal, 3)

            IconButton(key: "sftp.filter", symbol: "line.3.horizontal.decrease") {
              model.showsFilter.toggle()
              if !model.showsFilter { clearFilter() }
            }
            .foregroundStyle(model.showsFilter ? .primary : .secondary)
            .background(
              model.showsFilter ? palette.selection : .clear, in: RoundedRectangle(cornerRadius: 6)
            )
            .disabled(actionsDisabled)
            .accessibilityAddTraits(model.showsFilter ? .isSelected : [])
            .accessibilityIdentifier("sftp.filterToggle")

            #if os(macOS)
              Menu {
                Button(preferences.text("sftp.home")) { model.browse(".") }
                  .disabled(!model.isConnected || model.isLoading)
                Button(preferences.text("sftp.editFile")) {
                  if let entry = model.selectedEntry { beginEdit(entry, in: model.path) }
                }
                .disabled(
                  actionsDisabled || selection.count != 1 || selection.first?.kind != .regular
                )
                .accessibilityIdentifier("sftp.editFile")
                Divider()
                Toggle(
                  preferences.text("sftp.followTerminal"),
                  isOn: Binding(
                    get: { preferences.followTerminalDirectory },
                    set: { preferences.followTerminalDirectory = $0 })
                )
                .disabled(!model.isConnected || bastionMode)
                .accessibilityIdentifier("sftp.followTerminal")
              } label: {
                Image(systemName: "ellipsis.circle")
                  .foregroundStyle(
                    !bastionMode && preferences.followTerminalDirectory
                      ? palette.accentForeground : Color.secondary
                  )
                  .frame(width: 26, height: 26)
              }
              .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
              .accessibilityLabel(preferences.text("sftp.moreActions"))
              .help(preferences.text("sftp.moreActions"))
            #endif

            if model.isLoading || preparing {
              #if os(macOS)
                RefreshingDirectory()
                  .frame(width: 26, height: 26)
                  .accessibilityLabel(preferences.text("sftp.loading"))
              #else
                ProgressView().controlSize(.mini).frame(width: 26, height: 26)
              #endif
            } else {
              IconButton(key: "sftp.refresh", symbol: "arrow.clockwise") {
                model.browse()
              }
              .disabled(!model.isConnected || model.isLoading)
              .accessibilityIdentifier("sftp.refresh")
            }
          }
          #if os(macOS)
            .buttonStyle(SidebarButtonStyle())
          #endif
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 10).padding(.vertical, 6)
      if usesSecondAddressRow {
        addressBar(palette: palette)
          .disabled(!model.isConnected || model.isLoading)
          .padding(.horizontal, 10).padding(.bottom, 6)
      }
      if model.showsFilter, pathDraft == nil { filterEditor(count: visibleEntries.count) }
      #if os(macOS)
        if selection.count > 1 {
          selectionBar(selection, downloadable: downloadable)
            .disabled(actionsDisabled)
        }
      #endif
      Rectangle().fill(palette.border).frame(height: 1)
      if let error = model.errorKey {
        Group {
          if model.failedBrowsePath != nil && model.isConnected {
            let key =
              bastionMode && model.channelIssue != nil
                && [
                  "remote.error.unsupported", "remote.error.remoteFailure",
                  "remote.error.malformedData",
                ].contains(error) ? "route.sftpUnavailable" : error
            PanelNotice(key: key, retry: { model.retryBrowse() })
          } else {
            PanelNotice(key: error, close: { model.errorKey = nil })
          }
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .accessibilityIdentifier("sftp.error")
      }
      #if os(macOS)
        @Bindable var preferences = preferences
        HStack(spacing: 0) {
          if showsTree, model.isConnected, model.path != nil {
            RemoteDirectoryTree(
              model: model, expandedPaths: $model.expandedTreePaths,
              shortcuts: Array(
                preferences.remoteBookmarks.items(for: target).filter { $0.selectedName == nil }
                  .prefix(3))
            )
            .frame(width: min(treePreview ?? preferences.sftpTreeWidth, treeLimit))
            .transition(.move(edge: .leading))
            ResizableDivider(
              dimension: $preferences.sftpTreeWidth, preview: $treePreview, axis: .horizontal,
              range: 140...treeLimit, labelKey: "sftp.resizeTree")
          }
          GeometryReader { geometry in
            let layout = columnLayout(width: geometry.size.width)
            VStack(spacing: 0) {
              if model.isConnected, model.path != nil {
                fileHeaderRow(layout: layout)
                  .padding(.horizontal, 12)
                  .frame(height: 24)
                  .background(palette.panel)
                Rectangle().fill(palette.border).frame(height: 1)
              }
              Group {
                if prepared == nil {
                  PanelLoading(key: "sftp.loading")
                } else {
                  fileListContent(
                    listing: listing, request: request, layout: layout, palette: palette)
                }
              }
              .background(palette.listBackground)
            }
          }
        }
        .onGeometryChange(for: CGFloat.self) {
          $0.size.width
        } action: {
          browserWidth = $0
        }
        .animation(WorkspaceMotion.disclosure, value: showsTree)
      #else
        fileListContent(visibleEntries: visibleEntries, palette: palette)
      #endif
    }
    .task(id: request) {
      if preparing { await model.prepareListing(request) }
    }
  }

  private var observedBrowser: some View {
    browserContent
      .onChange(of: model.path.map { RemoteNameID($0) }, initial: true) { _, newID in
        let newPath = newID?.name
        #if os(macOS)
          if let newPath {
            let normalized = RemoteFilesModel.normalizeTreePath(newPath)
            for ancestor in RemotePaths.breadcrumbs(normalized) {
              model.expandedTreePaths.insert(RemoteNameID(ancestor))
            }
          }
        #endif
      }
      .onChange(of: terminalDirectory.map { RemoteNameID($0) }) { _, _ in queueFollow() }
      .onChange(of: preferences.followTerminalDirectory) { _, _ in queueFollow() }
      .onChange(of: model.isLoading) { _, loading in
        if !loading { followIfReady() }
      }
      .onChange(of: pathDraft == nil) { _, ready in
        if ready { followIfReady() }
      }
      .onChange(of: model.isConnected) { _, connected in
        if !connected { pathDraft = nil }
      }
      .onChange(of: field) { oldValue, newValue in
        if oldValue == .path, newValue != .path {
          pathDraft = nil
        }
      }
      .onChange(of: model.fileFilter) { _, _ in
        model.retainSelection(matching: matchesFilter)
      }
      .onChange(of: model.selectedName.map { RemoteNameID($0) }) { _, name in
        if let name, !matchesFilter(name.name) { clearFilter() }
      }
      #if os(macOS)
        .successFeedback(
          $copyReceipt, showNotice: fileDetails == nil && model.selectedNames.count <= 1
        )
        .onChange(of: model.listingHideDotFiles) { _, _ in
          model.retainSelection(matching: matchesFilter)
        }
        .onChange(of: workspace.selectionRevision) { _, _ in deletionBatch = nil }
        .sheet(item: $deletionBatch) { batch in
          BatchDeletionSheet(model: model, batch: batch, target: target)
        }
        .sheet(item: $productionReview) { request in
          CommandExecutionSheet(request: request) {
            guard let session = workspace.selectedSession, session.id == request.sessionID else {
              return
            }
            session.surface.view.scrollTo(row: .max)
            workspace.activateTerminal(workspace.selection)
          }
        }
        .sheet(item: $fileDetails, onDismiss: { detailsCopyReceipt = nil }, content: detailsSheet)
      #endif
  }

  private var uploadTarget: some View {
    let destination = model.uploadDestination
    return
      observedBrowser
      .contentShape(Rectangle())
      .dropDestination(for: URL.self) { urls, _ in
        guard let destination, uploadCollision == nil, !urls.isEmpty, !model.isLoading else {
          return false
        }
        return acceptUploads(urls, to: destination)
      } isTargeted: {
        isDropTargeted = $0
      }
      .overlay {
        if isDropTargeted, let destination, uploadCollision == nil, !model.isLoading {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(palette.accent.opacity(0.11))
            .overlay {
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                  palette.accentForeground, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
            .overlay {
              VStack(spacing: 6) {
                SymbolLabel(key: "sftp.dropUpload", symbol: "arrow.up.doc.fill")
                  .font(.headline).foregroundStyle(palette.accentForeground)
                Text(verbatim: "\(target.username)@\(target.host):\(target.port)")
                  .font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                Text(verbatim: destination.path).font(.caption.monospaced().weight(.semibold))
                  .lineLimit(2)
                  .truncationMode(.middle)
                Copy("sftp.drop.filesOnly").font(.caption).foregroundStyle(.secondary)
              }
              .padding(14)
              .background(
                palette.canvas, in: RoundedRectangle(cornerRadius: 10, style: .continuous)
              )
              .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                  .strokeBorder(palette.activeTabBorder, lineWidth: 0.75)
                  .allowsHitTesting(false)
              }
              .shadow(
                color: Color.black.opacity(palette.scheme == .dark ? 0.35 : 0.12), radius: 10, y: 3
              )
              .padding(12)
            }
            .transition(.opacity)
            .allowsHitTesting(false)
        }
      }
      .animation(WorkspaceMotion.selection, value: isDropTargeted)
  }

  var body: some View {
    presentedBrowser
      .task(id: model.isConnected) { await activateBrowser() }
      .onDisappear {
        model.pauseBrowser()
        uploadCollision = nil
      }
  }

  private func activateBrowser() async {
    guard !Task.isCancelled, workspace.selectedSession?.files === model, model.isConnected else {
      return
    }
    model.resumeBrowser()
    guard !bastionMode else { return }
    if shouldDeferInitialSFTP && model.path == nil {
      // Let the interactive shell prompt arrive before opening the auxiliary SFTP channel.
      try? await Task.sleep(for: .milliseconds(80))
      guard !Task.isCancelled, model.isConnected, model.path == nil, !model.isLoading else {
        return
      }
    }
    queueFollow()
    if model.path == nil && !model.isLoading { model.browse() }
  }

  private func queueFollow() {
    model.directoryFollow.update(
      terminalDirectory, enabled: preferences.followTerminalDirectory,
      bastionMode: bastionMode)
    followIfReady()
  }

  private func followIfReady() {
    guard workspace.selectedSession?.files === model, preferences.followTerminalDirectory,
      !bastionMode,
      let destination = model.directoryFollow.takeDestination(
        current: model.path,
        ready: model.isConnected && !model.isLoading && pathDraft == nil)
    else { return }
    model.browse(destination)
  }

  private var presentedBrowser: some View {
    uploadTarget
      .fileImporter(
        isPresented: $model.showUploadImporter, allowedContentTypes: [.data],
        allowsMultipleSelection: true
      ) { result in
        switch result {
        case .success(let urls):
          if let uploadDestination { _ = acceptUploads(urls, to: uploadDestination) }
        case .failure(let error):
          if (error as? CocoaError)?.code != .userCancelled {
            model.errorKey = "sftp.error.localFile"
          }
        }
      }
      .sheet(item: $editRequest) { request in
        RemoteFileEditorSheet(model: model, request: request, target: target)
      }
      .sheet(item: $chmodRequest) { request in
        FilePermissionsSheet(request: request) { mode in
          chmodRequest = nil
          Task {
            guard canSubmit(request.context) else { return }
            await model.setPermissions(request.entry, mode: mode, in: request.context.directory)
          }
        }
      }
      .sheet(item: $nameEditorRequest) { request in
        FileNameEditor(
          titleKey: request.entry == nil ? "sftp.newDirectory" : "sftp.rename",
          initialName: request.entry?.name ?? ""
        ) { name in
          nameEditorRequest = nil
          Task {
            guard canSubmit(request.context) else { return }
            if let entry = request.entry {
              await model.rename(entry, to: name, in: request.context.directory)
            } else {
              await model.createDirectory(name: name, in: request.context.directory)
            }
          }
        }
      }
      .confirmationDialog(
        preferences.text("sftp.deleteTitle"),
        isPresented: Binding(
          get: { deletingEntry != nil }, set: { if !$0 { deletingEntry = nil } }),
        titleVisibility: .visible, presenting: deletingEntry
      ) { request in
        Button(preferences.text("action.delete"), role: .destructive) {
          Task {
            guard canSubmit(request.context) else { return }
            await model.remove(request.entry, in: request.context.directory)
          }
        }
      } message: { request in
        Text(
          verbatim: (try? RemotePaths.child(request.context.directory, name: request.entry.name))
            ?? request.entry.name)
        Copy("sftp.deleteDetail")
      }
      .confirmationDialog(
        preferences.text("sftp.overwriteTitle"),
        isPresented: Binding(
          get: { uploadCollision != nil }, set: { if !$0 { uploadCollision = nil } }),
        titleVisibility: .visible, presenting: uploadCollision
      ) { request in
        Button(preferences.text("sftp.batch.skip")) {
          continueUploads(request, overwrite: false)
        }
        Button(preferences.text("sftp.overwrite"), role: .destructive) {
          continueUploads(request, overwrite: true)
        }
        Button(preferences.text("action.cancel"), role: .cancel) {}
      } message: { request in
        Text(
          verbatim: request.sources.filter(request.collides)
            .map { $0.url.lastPathComponent }.joined(separator: "\n"))
        Copy("sftp.overwriteDetail")
      }
  }

  @ViewBuilder
  private func addressBar(palette: WorkspacePalette) -> some View {
    if let draft = pathDraft {
      let destination = try? RemotePaths.navigationPath(draft, relativeTo: model.path)
      let invalid = !draft.isEmpty && destination == nil
      let submit = {
        guard let destination else { return }
        pathDraft = nil
        field = nil
        model.browse(destination)
      }
      HStack(spacing: 4) {
        TextField(
          preferences.text("sftp.pathField"),
          text: Binding(get: { pathDraft ?? "" }, set: { pathDraft = $0 })
        )
        .textFieldStyle(.plain)
        .font(.caption.monospaced())
        .autocorrectionDisabled()
        .submitLabel(.go)
        #if os(iOS)
          .textInputAutocapitalization(.never)
        #endif
        .focused($field, equals: .path)
        .accessibilityIdentifier("sftp.pathField")
        .onSubmit(submit)
        .onKeyPress(.escape) {
          pathDraft = nil
          field = nil
          return .handled
        }

        IconButton(key: "sftp.goToPath", symbol: "arrow.right", macSize: 20, action: submit)
          .buttonStyle(.plain)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(destination == nil ? .tertiary : .primary)
          .disabled(destination == nil)
          .accessibilityIdentifier("sftp.pathSubmit")

        IconButton(key: "action.cancel", symbol: "xmark", macSize: 20) {
          pathDraft = nil
          field = nil
        }
        .buttonStyle(.plain)
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(.secondary)
      }
      .padding(.leading, 9)
      .padding(.trailing, 5)
      .frame(height: 26)
      .background(palette.canvas, in: RoundedRectangle(cornerRadius: 6))
      .overlay {
        RoundedRectangle(cornerRadius: 6)
          .strokeBorder(invalid ? Color.red.opacity(0.8) : palette.activeTabBorder, lineWidth: 1)
      }
      .task {
        await Task.yield()
        if !Task.isCancelled { field = .path }
      }
    } else {
      HStack(spacing: 4) {
        if bastionMode {
          Button {
            model.browse("/")
          } label: {
            HStack(spacing: 4) {
              Image(systemName: directAddress == nil ? "square.stack.3d.up" : "server.rack")
              if let directAddress {
                Text(verbatim: directAddress).lineLimit(1).truncationMode(.middle).frame(
                  maxWidth: 110)
              } else {
                Copy(locationKey).lineLimit(1)
              }
            }.font(.caption).foregroundStyle(palette.accentForeground)
          }.buttonStyle(.plain)
            .disabled(model.path == nil || model.path == "/")
            .help(preferences.text(locationKey))
            .accessibilityIdentifier("sftp.jumpRoot")
          Divider().frame(height: 12)
        }
        breadcrumbs
        Color.clear
          .frame(minWidth: 12, maxWidth: .infinity, maxHeight: .infinity)
          .contentShape(Rectangle())
          .onTapGesture {
            beginEditingPath()
          }
        #if os(macOS)
          if model.locations.count > 1 {
            Menu {
              ForEach(Array(model.locations.enumerated().reversed()), id: \.offset) { index, path in
                Button {
                  guard model.locations.indices.contains(index),
                    model.locations[index].utf8.elementsEqual(path.utf8)
                  else { return }
                  model.moveInHistory(by: index - model.locationIndex)
                } label: {
                  Label {
                    Text(verbatim: path)
                  } icon: {
                    Image(systemName: index == model.locationIndex ? "checkmark" : "folder")
                  }
                }
                .disabled(index == model.locationIndex)
              }
            } label: {
              Image(systemName: "clock.arrow.circlepath").frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(preferences.text("sftp.history"))
            .accessibilityLabel(preferences.text("sftp.history"))
            .disabled(model.isLoading || !model.isConnected)
          }
        #endif
        IconButton(key: "sftp.editPath", symbol: "pencil", macSize: 20) {
          beginEditingPath()
        }
        .buttonStyle(.plain)
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("sftp.editPath")
        #if os(macOS)
          .keyboardShortcut("l", modifiers: .command)
        #endif
      }
      .padding(.leading, 9)
      .padding(.trailing, 5)
      .frame(height: 26)
      .background(palette.raised, in: RoundedRectangle(cornerRadius: 6))
      .overlay {
        RoundedRectangle(cornerRadius: 6)
          .strokeBorder(palette.border.opacity(0.8), lineWidth: 0.8)
      }
      .contentShape(Rectangle())
      .onTapGesture {
        beginEditingPath()
      }
    }
  }

  private func beginEditingPath() {
    guard model.isConnected, !model.isLoading else { return }
    pathDraft = model.failedBrowsePath ?? model.path ?? "/"
  }

  private var breadcrumbs: some View {
    ScrollViewReader { scroll in
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 4) {
          if let path = model.path {
            let ancestors = RemotePaths.breadcrumbs(path)
            ForEach(ancestors.dropLast(), id: \.self) { ancestor in
              Button {
                model.browse(ancestor)
              } label: {
                Text(verbatim: pathComponent(ancestor))
                  .foregroundStyle(.secondary)
                  .lineLimit(1).truncationMode(.middle).frame(maxWidth: 150)
                  .padding(.vertical, 6)
              }
              .buttonStyle(.plain).help(ancestor)
              .accessibilityLabel(ancestor)
              Image(systemName: "chevron.right").font(.system(size: 7))
                .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            Text(verbatim: pathComponent(path)).fontWeight(.medium)
              .lineLimit(1).truncationMode(.middle).frame(maxWidth: 200)
              .accessibilityLabel(path).accessibilityValue(path)
              .accessibilityIdentifier("sftp.currentPath")
              .id(path)
              .help(path)
              .onTapGesture {
                beginEditingPath()
              }
              .contextMenu {
                Button(preferences.text("sftp.copyPath")) {
                  #if os(macOS)
                    copyRemoteText(path)
                  #else
                    UIPasteboard.general.string = path
                  #endif
                }
              }
          } else {
            Copy("sftp.noPath").foregroundStyle(.secondary).lineLimit(1)
          }
        }
        .font(.caption.monospaced())
      }
      .task(id: model.path.map { RemoteNameID($0) }) {
        if let path = model.path { scroll.scrollTo(path, anchor: .trailing) }
      }
    }
    .frame(maxWidth: .infinity)
  }

  private func pathComponent(_ path: String) -> String {
    path.split(separator: "/").last.map(String.init) ?? "/"
  }

  private func clearFilter() {
    model.fileFilter = ""
    #if os(macOS)
      model.listingHideDotFiles = false
    #endif
  }

  private func filterEditor(count: Int) -> some View {
    let format = IntegerFormatStyle<Int>(locale: preferences.language.locale)
    let summary = "\(count.formatted(format)) / \(model.entries.count.formatted(format))"
    return HStack(spacing: 6) {
      TextField(preferences.text("sftp.filter"), text: $model.fileFilter)
        .textFieldStyle(.roundedBorder).autocorrectionDisabled()
        #if os(iOS)
          .textInputAutocapitalization(.never)
        #endif
        .focused($field, equals: .filter)
        .accessibilityIdentifier("sftp.filterField")
        #if os(macOS)
          .onExitCommand {
            clearFilter()
            model.showsFilter = false
            field = .list
          }
        #endif
      Text(verbatim: summary)
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        .accessibilityLabel(preferences.text("sftp.filterCount"))
        .accessibilityValue(Text(verbatim: summary))
      #if os(macOS)
        Toggle(preferences.text("sftp.hideDotFiles"), isOn: $model.listingHideDotFiles)
          .toggleStyle(.checkbox).controlSize(.small)
      #endif
      IconButton(key: "sftp.clearFilter", symbol: "xmark.circle") { clearFilter() }
        #if os(macOS)
          .disabled(model.fileFilter.isEmpty && !model.listingHideDotFiles)
        #else
          .disabled(model.fileFilter.isEmpty)
        #endif
    }
    .padding(.horizontal, 12).padding(.vertical, 4)
    .task {
      await Task.yield()
      if !Task.isCancelled { field = .filter }
    }
  }

  private func acceptUploads(_ urls: [URL], to destination: UploadDestination) -> Bool {
    guard workspace.selectedSession?.files === model, model.isCurrentUploadDestination(destination)
    else {
      model.errorKey = "sftp.error.staleSelection"
      return false
    }
    guard model.transfers.count + urls.count <= RemoteFilesModel.transferLimit else {
      model.errorKey = "sftp.error.queueFull"
      return false
    }
    do {
      // Validate the whole selection before queueing any writes.
      guard Set(urls.map { RemoteNameID($0.lastPathComponent) }).count == urls.count else {
        model.errorKey = "sftp.batch.duplicate"
        return false
      }
      guard uploadCollision == nil else { return false }
      let sources = try urls.map { try FileUploadSource(url: $0) }
      let collisions = Set(model.entries.map(\.remoteNameID)).intersection(
        urls.map { RemoteNameID($0.lastPathComponent) })
      let request = UploadCollisionRequest(
        destination: destination, sources: sources, collisions: collisions)
      if collisions.isEmpty {
        continueUploads(request, overwrite: false)
      } else {
        uploadCollision = request
      }
      return true
    } catch {
      model.errorKey = "sftp.error.uploadFilesOnly"
      return false
    }
  }

  private func continueUploads(_ request: UploadCollisionRequest, overwrite: Bool) {
    guard workspace.selectedSession?.files === model,
      model.isCurrentUploadDestination(request.destination)
    else {
      model.errorKey = "sftp.error.staleSelection"
      return
    }
    let sources = request.sources.filter { overwrite || !request.collides($0) }
    guard model.transfers.count + sources.count <= RemoteFilesModel.transferLimit else {
      model.errorKey = "sftp.error.queueFull"
      return
    }
    for source in sources {
      guard
        model.upload(
          source, to: request.destination, overwrite: overwrite && request.collides(source))
      else { return }
    }
  }

  private var bookmarkControls: some View {
    let store = preferences.remoteBookmarks
    let saved = store.items(for: target)
    let currentSaved = model.path.map { store.contains($0, for: target) } ?? false
    return HStack(spacing: 3) {
      IconButton(
        key: currentSaved ? "sftp.removeBookmark" : "sftp.addBookmark",
        symbol: currentSaved ? "star.fill" : "star",
        macSize: 26
      ) {
        if let path = model.path { toggleBookmark(path) }
      }
      .foregroundStyle(currentSaved ? .orange : .secondary)
      .disabled(model.path == nil || model.isLoading)
      .accessibilityIdentifier("sftp.bookmarkCurrent")
      Menu {
        if saved.isEmpty { Text(verbatim: preferences.text("sftp.noBookmarks")) }
        ForEach(saved) { bookmark in
          Button {
            model.browse(bookmark.path, selecting: bookmark.selectedName)
          } label: {
            Text(verbatim: "\(bookmark.title) — \(bookmark.path)")
          }
        }
        if !saved.isEmpty {
          Divider()
          Menu(preferences.text("sftp.removeBookmark")) {
            ForEach(saved) { bookmark in
              Button(role: .destructive) {
                do { try store.remove(bookmark) } catch { model.errorKey = "sftp.bookmarkError" }
              } label: {
                Text(verbatim: "\(bookmark.title) — \(bookmark.path)")
              }
            }
          }
        }
      } label: {
        Image(systemName: "bookmark")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .frame(width: 26, height: 26)
          #if os(macOS)
            .modifier(SidebarHighlight())
          #endif
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .tint(.secondary)
      .fixedSize()
      .disabled(model.isLoading)
      .accessibilityLabel(preferences.text("sftp.bookmarks"))
      .help(preferences.text("sftp.bookmarks"))
      .accessibilityIdentifier("sftp.bookmarks")
    }
  }

  private func toggleBookmark(_ path: String, selectedName: String? = nil) {
    do {
      try preferences.remoteBookmarks.toggle(path, selectedName: selectedName, for: target)
    } catch { model.errorKey = "sftp.bookmarkError" }
  }

  private func fileExtension(of name: String) -> String {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
    let next = name.index(after: dot)
    guard next < name.endIndex else { return "" }
    return name[next...].lowercased()
  }

  private func fileIcon(_ entry: RemoteFileEntry) -> (symbol: String, color: Color) {
    switch entry.kind {
    case .directory: return ("folder.fill", palette.folder)
    case .symlink: return ("link", .cyan)
    case .other: return ("doc.questionmark", .secondary)
    case .regular:
      if entry.name == ".env" || entry.name.hasPrefix(".env.") {
        return ("slider.horizontal.3", palette.violet)
      }
      let ext = fileExtension(of: entry.name)
      switch ext {
      case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst", "war", "jar":
        return ("doc.zipper", palette.warning)
      case "sh", "zsh", "bash", "fish", "lua", "py", "rb", "js", "ts", "rs", "swift", "go", "c",
        "h":
        return ("chevron.left.forwardslash.chevron.right", palette.success)
      case "json", "yaml", "yml", "toml", "xml", "ini", "conf", "env", "cfg", "config",
        "properties", "plist", "service":
        return ("slider.horizontal.3", palette.violet)
      case "png", "jpg", "jpeg", "gif", "webp", "svg":
        return ("photo", .pink)
      case "log", "out": return ("list.bullet.rectangle", palette.accentForeground)
      case "txt", "md":
        return ("doc.text", .secondary)
      default:
        return ("doc", .secondary)
      }
    }
  }

  private func fileName(_ entry: RemoteFileEntry) -> some View {
    let icon = fileIcon(entry)
    return HStack(spacing: 8) {
      Image(systemName: icon.symbol)
        .font(.system(size: 12.5))
        .foregroundStyle(icon.color)
        .frame(width: 16)
        .accessibilityHidden(true)
      Text(verbatim: entry.name)

        .font(.system(size: 12))
        .lineLimit(1).truncationMode(.middle)
    }
  }

  #if os(macOS)
    private func fileHelp(_ entry: RemoteFileEntry) -> Text {
      let info = [
        preferences.text(fileTypeKey(entry.kind)), fileSize(entry), modificationDate(entry),
        entry.permissions.map { symbolicPermissions($0) },
      ].compactMap { $0 }
      return Text(verbatim: entry.name + "\n" + info.joined(separator: " · "))
    }
  #endif

  private func fileSize(_ entry: RemoteFileEntry) -> String? {
    guard let size = entry.size, entry.kind != .directory else { return nil }
    return Int64(clamping: size).formatted(
      .byteCount(style: .file).locale(preferences.language.locale))
  }

  #if os(macOS)
    private struct FileColumnLayout {
      let showModified: Bool
      let showPermissions: Bool
      let showType: Bool
      let showOwner: Bool
    }

    private func columnLayout(width: CGFloat) -> FileColumnLayout {
      // Reserve the filename, horizontal insets, size and each six-point resize handle.
      let modified = 110 + 24 + sizeColWidth + modifiedColWidth + 12
      let permissions = modified + permissionsColWidth + 6
      let type = permissions + typeColWidth + 6
      return FileColumnLayout(
        showModified: width >= modified, showPermissions: width >= permissions,
        showType: width >= type, showOwner: width >= type + ownerColWidth + 6)
    }

    private struct FileRowHighlight: ViewModifier {
      let selected: Bool
      let focused: Bool
      let palette: WorkspacePalette
      @State private var hovered = false

      func body(content: Content) -> some View {
        content
          .background {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
              .fill(
                selected
                  ? (focused ? palette.accentForeground.opacity(0.16) : palette.selection)
                  : (hovered ? palette.hover : Color.clear)
              )
              .padding(.horizontal, 4).padding(.vertical, 0.5)
              .animation(WorkspaceMotion.hover, value: hovered)
          }
          .overlay(alignment: .leading) {
            if selected {
              Capsule().fill(palette.accentForeground)
                .frame(width: 2.5).padding(.vertical, 4).padding(.leading, 5)
                .allowsHitTesting(false)
            }
          }
          .onHover { hovered = $0 }
      }
    }

    private var bastionPrompt: some View {
      let connect = Button(preferences.text("sftp.connectNow")) { model.browse() }
        .buttonStyle(.bordered).controlSize(.small).fixedSize()
        .accessibilityIdentifier("sftp.bastionConnect")
      let title = SymbolLabel(key: locationKey, symbol: "shield.lefthalf.filled")
        .font(.callout.weight(.semibold))
      return ViewThatFits(in: .vertical) {
        VStack(spacing: 7) {
          title
          Copy(directAddress == nil ? "jms.virtualHint" : "jms.assetHint")
            .font(.caption).foregroundStyle(.secondary)
            .multilineTextAlignment(.center).frame(maxWidth: 360)
          connect
        }.fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 12) {
          title
          connect
        }.help(preferences.text("sftp.bastionDeferredDetail"))
      }
      .padding(.horizontal, 14)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func fileListContent(
      listing: RemoteFileListing, request: ListingRequest, layout: FileColumnLayout,
      palette: WorkspacePalette
    ) -> some View {
      let visibleEntries = listing.rows
      if !model.isConnected {
        EmptyPanel(
          symbol: "network.slash", title: "ssh.state.disconnected", detail: "sftp.emptyDetail",
          compact: true)
      } else if bastionMode && !model.isLoading && model.path == nil && model.errorKey == nil {
        bastionPrompt
      } else if model.entries.isEmpty && model.errorKey != nil {
        // The error notice above owns the recovery action. An unread directory isn't empty.
        Color.clear.allowsHitTesting(false)
      } else if model.entries.isEmpty && (model.isLoading || model.path == nil) {
        PanelLoading(key: bastionMode && model.openingChannel ? "jms.openingFiles" : "sftp.loading")
      } else if model.entries.isEmpty {
        EmptyPanel(
          symbol: "folder", title: "sftp.emptyDirectory", detail: "sftp.emptyDirectoryDetail",
          compact: true)
      } else if visibleEntries.isEmpty {
        FilterEmptyState(message: "sftp.noFilterResults", reset: clearFilter)
      } else {
        ScrollViewReader { scroll in
          GeometryReader { viewport in
            ScrollView {
              LazyVStack(spacing: 0) {
                ForEach(visibleEntries, id: \.remoteNameID) { entry in
                  let isSelected = model.selectedNames.contains(entry.remoteNameID)
                  fileRow(entry, layout: layout, listing: listing)
                    .help(fileHelp(entry))
                    .padding(.horizontal, 12)
                    .frame(height: FileDragRange.rowHeight)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(
                      FileRowHighlight(
                        selected: isSelected, focused: field == .list, palette: palette)
                    )
                    .background(
                      (listing.position(of: entry.name) ?? 0).isMultiple(of: 2)
                        ? Color.clear : palette.raised.opacity(0.32)
                    )
                    .id(entry.remoteNameID)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
              }
              .scrollTargetLayout()
              .frame(minHeight: max(0, viewport.size.height - 4), alignment: .top)
              .background {
                Color.clear.contentShape(Rectangle()).onTapGesture {
                  field = .list
                  model.selectedName = nil
                }
              }
              .modifier(
                FileMarquee(
                  count: visibleEntries.count, request: request,
                  context: model.needsListing(request) ? nil : actionContext(in: model.path),
                  tint: palette.accentForeground
                ) { range, context, original, adding in
                  guard canSubmit(context), original == request,
                    original.revision == model.listingRevision, !model.needsListing(request)
                  else { return }
                  field = .list
                  if let range {
                    model.selectRange(from: range.start, to: range.end, in: listing, adding: adding)
                  } else if !adding {
                    model.selectedName = nil
                  }
                }
              )
              .padding(.vertical, 2)
            }
            .scrollPosition(id: $topRow, anchor: .top)
            .onAppear {
              if let top = model.topVisibleEntry, listing.position(of: top.name) != nil {
                topRow = top
              } else if let selected = model.selectedName {
                scroll.scrollTo(RemoteNameID(selected))
              }
            }
            .onChange(of: topRow) { _, row in
              if let row, request.revision == model.listingRevision { model.topVisibleEntry = row }
            }
            .onChange(of: model.path.map { RemoteNameID($0) }) { _, _ in
              topRow = visibleEntries.first?.remoteNameID
            }
            .disabled(model.isLoading)
            .focusable(true, interactions: .edit)
            .focused($field, equals: .list)
            .focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
              moveSelection(
                press.key == .upArrow ? -1 : 1, in: listing,
                extending: press.modifiers.contains(.shift))
            }
            // AppKit routes ⌘A through Edit > Select All before ordinary key
            // events. Scope the command to the focused list and its visible rows.
            .onCommand(#selector(NSResponder.selectAll(_:))) {
              guard !model.isLoading, model.isConnected,
                workspace.selectedSession?.files === model
              else { return }
              model.selectAll(visibleEntries)
            }
            .onKeyPress(keys: ["c"], phases: .down) { press in
              guard field == .list, press.modifiers == [.command, .option],
                !model.selectedNames.isEmpty
              else { return .ignored }
              copyPaths(listing.selection(model.selectedNames))
              return .handled
            }
            .onKeyPress(.escape) {
              guard field == .list else { return .ignored }
              model.selectedName = nil
              return .handled
            }
            .onKeyPress(keys: [.space, "i"], phases: .down) { press in
              guard field == .list, !model.isLoading, model.isConnected,
                let entry = model.selectedEntry, let directory = model.path,
                let path = try? RemotePaths.child(directory, name: entry.name)
              else { return .ignored }
              let preview = press.key == .space && press.modifiers.isEmpty
              guard preview || (press.key == "i" && press.modifiers == [.command, .option]) else {
                return .ignored
              }
              if preview && (entry.kind == .regular || entry.kind == .symlink) {
                beginEdit(entry, in: directory, previewOnly: true)
              } else {
                fileDetails = FileDetails(entry: entry, path: path)
              }
              return .handled
            }
            // AppKit encodes the F2 function key as U+F705.
            .onKeyPress(keys: [KeyEquivalent("\u{F705}")], phases: .down) { _ in
              guard field == .list, !model.isLoading, let entry = model.selectedEntry else {
                return .ignored
              }
              guard let context = actionContext(in: model.path) else { return .ignored }
              nameEditorRequest = NameEditorRequest(entry: entry, context: context)
              return .handled
            }
            .onKeyPress(keys: [.delete], phases: .down) { press in
              guard field == .list, press.modifiers == .command, !model.isLoading,
                !model.selectedNames.isEmpty
              else { return .ignored }
              deletionBatch = model.makeBatch(
                listing.selection(model.selectedNames))
              return .handled
            }
            .onKeyPress(.return) {
              guard field == .list, !model.isLoading, model.isConnected,
                let entry = model.selectedEntry, matchesFilter(entry.name)
              else { return .ignored }
              openEntry(entry, directory: model.path)
              return .handled
            }
            .onChange(of: model.selectedName.map { RemoteNameID($0) }) { _, name in
              if let name { scroll.scrollTo(name) }
            }
            .accessibilityIdentifier("sftp.directoryList")
          }
        }
      }
    }

    private func moveSelection(_ offset: Int, in listing: RemoteFileListing, extending: Bool)
      -> KeyPress.Result
    {
      let entries = listing.rows
      guard field == .list, !model.isLoading, model.isConnected, !entries.isEmpty else {
        return .ignored
      }
      let current = model.selectedName.flatMap { listing.position(of: $0) }
      let next = current.map { $0 + offset } ?? (offset > 0 ? 0 : entries.count - 1)
      let name = entries[min(max(0, next), entries.count - 1)].name
      model.select(name, among: listing, extending: extending, toggling: false)
      return .handled
    }

    private func downloadSelection(_ entries: [RemoteFileEntry]) {
      guard workspace.selectedSession?.files === model, let batch = model.makeBatch(entries) else {
        return
      }
      model.downloadBatch(batch, to: preferences.resolveDownloadDirectory())
    }

    private func copyPaths(_ entries: [RemoteFileEntry]) {
      guard let batch = model.makeBatch(entries) else { return }
      do {
        let paths = try entries.map { try RemotePaths.child(batch.directory, name: $0.name) }
        copyRemoteText(paths.joined(separator: "\n"))
      } catch { model.errorKey = remoteErrorKey(error) }
    }

    private func selectionBar(_ entries: [RemoteFileEntry], downloadable: Bool) -> some View {
      return HStack(spacing: 6) {
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(palette.accentForeground).accessibilityHidden(true)
        Copy("sftp.batch.selected")
        Text(entries.count, format: .number)
          .contentTransition(.numericText(value: Double(entries.count)))
          .animation(WorkspaceMotion.number, value: entries.count)
          .accessibilityIdentifier("sftp.selectionCount")
        Text(verbatim: selectionSize(entries))
          .foregroundStyle(.secondary)
        if !downloadable {
          Copy("sftp.batch.filesOnly").foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer(minLength: 4)
        IconButton(
          key: "sftp.batch.copyPaths", symbol: copyReceipt == nil ? "doc.on.doc" : "checkmark"
        ) { copyPaths(entries) }
        .foregroundStyle(copyReceipt == nil ? Color.primary : palette.success)
        .animation(WorkspaceMotion.selection, value: copyReceipt != nil)
        .accessibilityValue(copyReceipt == nil ? "" : preferences.text("action.copied"))
        IconButton(key: "sftp.batch.delete", symbol: "trash") {
          deletionBatch = model.makeBatch(entries)
        }
        .foregroundStyle(palette.critical)
        IconButton(key: "sftp.batch.clear", symbol: "xmark") { model.selectedName = nil }
          .accessibilityIdentifier("sftp.clearSelection")
      }
      .lineLimit(1)
      .font(.callout.monospacedDigit())
      .buttonStyle(SidebarButtonStyle())
      .padding(.horizontal, 10).padding(.vertical, 2)
      .background(palette.accentForeground.opacity(0.07))
    }

    private func selectionSize(_ entries: [RemoteFileEntry]) -> String {
      var total: UInt64 = 0
      for entry in entries {
        guard entry.kind == .regular, let size = entry.size,
          size <= UInt64(Int64.max) - total
        else { return preferences.text("sftp.batch.unknownSize") }
        total += size
      }
      return Int64(total).formatted(.byteCount(style: .file).locale(preferences.language.locale))
    }

    private func openEntry(_ entry: RemoteFileEntry, directory: String?) {
      guard !model.isLoading,
        directory.map({ RemoteNameID($0) }) == model.path.map({ RemoteNameID($0) }),
        model.isConnected
      else { return }
      switch entry.kind {
      case .directory, .symlink: model.open(entry)
      case .regular: beginEdit(entry, in: directory)
      case .other: break
      }
    }

    private func detailsSheet(_ details: FileDetails) -> some View {
      let entry = details.entry
      let missing = preferences.text("common.unavailable")
      func identity(_ name: String?, _ id: UInt32?) -> String {
        guard let name, !name.isEmpty else { return id.map(String.init) ?? missing }
        guard let id, name != String(id) else { return name }
        return "\(name) (\(id))"
      }
      let user = identity(entry.ownerName, entry.uid)
      let group = identity(entry.groupName, entry.gid)
      let permissions =
        entry.permissions.map {
          "\(symbolicPermissions($0))  (\(String(format: "%04o", $0 & 0o7777)))"
        } ?? missing
      return VStack(alignment: .leading, spacing: 14) {
        HStack {
          Image(systemName: fileIcon(entry).symbol).foregroundStyle(.secondary)
          Text(verbatim: entry.name).font(.headline).lineLimit(2).truncationMode(.middle)
        }
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "\(target.username)@\(target.host):\(target.port)")
              .font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: details.path).font(.callout.monospaced())
              .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            LabeledContent(
              preferences.text("sftp.columnType"), value: preferences.text(fileTypeKey(entry.kind)))
            if let size = fileSize(entry) {
              LabeledContent(preferences.text("sftp.columnSize"), value: size)
            }
            LabeledContent(preferences.text("sftp.columnModified"), value: modificationDate(entry))
            LabeledContent(preferences.text("sftp.info.owner"), value: user)
            LabeledContent(preferences.text("sftp.info.group"), value: group)
            LabeledContent(preferences.text("sftp.columnPermissions"), value: permissions)
              .monospaced()
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .textSelection(.enabled)
        Divider()
        HStack {
          Button(preferences.text("sftp.copyName")) {
            detailsCopyReceipt = copyToPasteboard(entry.name)
          }
          Button(preferences.text("sftp.copyFullPath")) {
            detailsCopyReceipt = copyToPasteboard(details.path)
          }
          Spacer()
          Button(preferences.text("action.done")) { fileDetails = nil }
            .keyboardShortcut(.defaultAction)
        }
      }
      .padding(20).frame(width: 480, height: 410)
      .successFeedback($detailsCopyReceipt)
      .workspaceSheetStyle()
    }

    private func modificationDate(_ entry: RemoteFileEntry) -> String {
      entry.modifiedSeconds.map {
        Date(timeIntervalSince1970: Double($0)).formatted(
          .dateTime.year().month(.abbreviated).day().hour().minute().locale(
            preferences.language.locale))
      } ?? preferences.text("common.unavailable")
    }

    private func copyRemoteText(_ value: String) {
      copyReceipt = copyToPasteboard(value)
    }

    private func sortHeaderButton(_ key: RemoteFileSortKey, titleKey: String, alignment: Alignment)
      -> some View
    {
      Button {
        toggleSort(key)
      } label: {
        HStack(spacing: 3) {
          if alignment == .trailing { Spacer(minLength: 0) }
          Copy(titleKey).lineLimit(1)
          if model.listingSort == key {
            Image(systemName: model.listingAscending ? "chevron.up" : "chevron.down")
              .font(.system(size: 8, weight: .semibold))
          }
          if alignment == .leading { Spacer(minLength: 0) }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
    }

    private func fileHeaderRow(layout: FileColumnLayout) -> some View {
      HStack(spacing: 0) {
        sortHeaderButton(.name, titleKey: "sftp.columnName", alignment: .center)
          .frame(minWidth: 110, maxWidth: .infinity, alignment: .center)
        SFTPColumnResizeHandle(
          width: $sizeColWidth, range: 48...140, defaultWidth: 68, invert: true)
        sortHeaderButton(.size, titleKey: "sftp.columnSize", alignment: .center)
          .frame(width: sizeColWidth, alignment: .center)
        if layout.showType {
          SFTPColumnResizeHandle(
            width: $typeColWidth, range: 46...120, defaultWidth: 62, invert: true)
          Copy("sftp.columnType").lineLimit(1)
            .frame(width: typeColWidth, alignment: .center)
        }
        if layout.showModified {
          SFTPColumnResizeHandle(
            width: $modifiedColWidth, range: 96...220, defaultWidth: 136, invert: true)
          sortHeaderButton(.modified, titleKey: "sftp.columnModified", alignment: .center)
            .frame(width: modifiedColWidth, alignment: .center)
        }
        if layout.showPermissions {
          SFTPColumnResizeHandle(
            width: $permissionsColWidth, range: 64...140, defaultWidth: 82, invert: true)
          Copy("sftp.columnPermissions").lineLimit(1)
            .frame(width: permissionsColWidth, alignment: .center)
        }
        if layout.showOwner {
          SFTPColumnResizeHandle(
            width: $ownerColWidth, range: 60...180, defaultWidth: 82, invert: true)
          Copy("sftp.columnOwner").lineLimit(1)
            .frame(width: ownerColWidth, alignment: .center)
        }
      }
      .font(.system(size: 11, weight: .medium))
      .foregroundStyle(.secondary)
    }

    private func fileTypeKey(_ kind: RemoteEntryKind) -> String {
      switch kind {
      case .directory: "sftp.typeFolder"
      case .regular: "sftp.typeFile"
      case .symlink: "sftp.typeLink"
      case .other: "sftp.typeOther"
      }
    }
  #else
    @ViewBuilder
    private func fileListContent(visibleEntries: [RemoteFileEntry], palette: WorkspacePalette)
      -> some View
    {
      if !model.isConnected {
        EmptyPanel(
          symbol: "network.slash", title: "ssh.state.disconnected", detail: "sftp.emptyDetail",
          compact: true)
      } else if bastionMode && !model.isLoading && model.path == nil && model.errorKey == nil {
        VStack(spacing: 10) {
          Image(systemName: "shield.lefthalf.filled")
            .font(.system(size: 24))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
          Copy("sftp.bastionDeferred")
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
          Copy("sftp.bastionDeferredDetail")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 320)
          Button(preferences.text("sftp.connectNow")) { model.browse() }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.top, 2)
            .accessibilityIdentifier("sftp.bastionConnect")
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if model.isLoading && model.entries.isEmpty {
        ProgressView(preferences.text("sftp.loading")).frame(
          maxWidth: .infinity, maxHeight: .infinity)
      } else if model.entries.isEmpty {
        EmptyPanel(
          symbol: "folder", title: "sftp.emptyDirectory", detail: "sftp.emptyDirectoryDetail",
          compact: true)
      } else if visibleEntries.isEmpty {
        Copy("sftp.noFilterResults").font(.callout).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List {
          ForEach(visibleEntries, id: \.remoteNameID) { entry in
            fileRow(entry)
              .listRowBackground(
                model.selectedName.map { RemoteNameID($0) } == entry.remoteNameID
                  ? palette.selection : Color.clear)
          }
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .disabled(model.isLoading || pathDraft != nil)
        .accessibilityIdentifier("sftp.directoryList")
      }
    }
  #endif

  #if os(macOS)
    private func fileRow(
      _ entry: RemoteFileEntry, layout: FileColumnLayout, listing: RemoteFileListing
    ) -> some View {
      fileRowContainer(entry, listing: listing) {
        let missing = preferences.text("common.unavailable")
        HStack(spacing: 6) {
          fileName(entry).frame(minWidth: 110, maxWidth: .infinity, alignment: .leading)
          Text(verbatim: fileSize(entry) ?? missing)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(width: sizeColWidth, alignment: .trailing)
          if layout.showType {
            Text(verbatim: preferences.text(fileTypeKey(entry.kind)))
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .frame(width: typeColWidth, alignment: .center)
          }
          if layout.showModified {
            Text(verbatim: modificationDate(entry))
              .font(.system(size: 11).monospacedDigit())
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .frame(width: modifiedColWidth, alignment: .center)
          }
          if layout.showPermissions {
            let permSymbolic = entry.permissions.map { symbolicPermissions($0) } ?? missing
            let permOctal = entry.permissions.map { String(format: "%04o", $0 & 0o7777) } ?? missing
            Text(verbatim: permSymbolic)
              .font(.system(size: 10.5, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .help(permOctal)
              .frame(width: permissionsColWidth, alignment: .center)
          }
          if layout.showOwner {
            let user = entry.ownerName ?? entry.uid.map(String.init)
            let group = entry.groupName ?? entry.gid.map(String.init)
            let owner =
              user == nil && group == nil ? missing : "\(user ?? missing)/\(group ?? missing)"
            Text(verbatim: owner)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .help(owner)
              .frame(width: ownerColWidth, alignment: .center)
          }
        }
      }
    }
  #else
    private func fileRow(_ entry: RemoteFileEntry) -> some View {
      fileRowContainer(entry) {
        HStack(spacing: 10) {
          fileName(entry)
          Spacer(minLength: 8)
          if let size = fileSize(entry) {
            Text(verbatim: size).foregroundStyle(.secondary).font(.caption.monospacedDigit())
          }
        }
      }
    }
  #endif

  private func fileRowContainer<Content: View>(
    _ entry: RemoteFileEntry, listing: RemoteFileListing? = nil, @ViewBuilder content: () -> Content
  ) -> some View {
    let directory = model.path
    return content()
      .font(.callout)
      .padding(.vertical, 4)
      .contentShape(Rectangle())
      .simultaneousGesture(
        TapGesture(count: 2).onEnded {
          #if os(macOS)
            guard NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty else { return }
          #endif
          pathDraft = nil
          model.selectedName = entry.name
          #if os(macOS)
            field = .list
            openEntry(entry, directory: directory)
          #else
            field = nil
            if entry.kind == .directory || entry.kind == .symlink { model.open(entry) }
          #endif
        }
      )
      .onTapGesture {
        pathDraft = nil
        #if os(macOS)
          field = .list
          guard let listing else { return }
          let modifiers = NSEvent.modifierFlags
          model.select(
            entry.name, among: listing, extending: modifiers.contains(.shift),
            toggling: modifiers.contains(.command))
        #else
          field = nil
          model.selectedName = entry.name
          if entry.kind == .directory { model.open(entry) }
        #endif
      }
      .contextMenu {
        #if os(macOS)
          if let listing,
            model.selectedNames.count > 1 && model.selectedNames.contains(entry.remoteNameID)
          {
            let selected = listing.selection(model.selectedNames)
            Button {
              downloadSelection(selected)
            } label: {
              SymbolLabel(key: "sftp.batch.download", symbol: "square.and.arrow.down")
            }
            .disabled(selected.contains { $0.kind != .regular && $0.kind != .symlink })
            Button {
              copyPaths(selected)
            } label: {
              SymbolLabel(key: "sftp.batch.copyPaths", symbol: "doc.on.doc")
            }
            Divider()
            Button(preferences.text("sftp.batch.delete"), role: .destructive) {
              deletionBatch = model.makeBatch(selected)
            }
          } else {
            itemActions(entry, directory: directory)
          }
          Divider()
          Button {
            guard let listing else { return }
            model.selectAll(listing.rows)
            field = .list
          } label: {
            SymbolLabel(key: "sftp.batch.selectAll", symbol: "checklist")
          }
        #else
          itemActions(entry, directory: directory)
        #endif
      }
      .accessibilityIdentifier("sftp.entry.\(entry.name)")
  }

  @ViewBuilder private func itemActions(_ entry: RemoteFileEntry, directory: String?) -> some View {
    if let directory {
      let bookmarkPath =
        entry.kind == .directory
        ? try? RemotePaths.child(directory, name: entry.name) : directory
      let selectedName = entry.kind == .directory ? nil : entry.name
      if let bookmarkPath {
        let saved = preferences.remoteBookmarks.contains(
          bookmarkPath, selectedName: selectedName, for: target)
        Button(preferences.text(saved ? "sftp.removeBookmark" : "sftp.addBookmark")) {
          toggleBookmark(bookmarkPath, selectedName: selectedName)
        }
        Divider()
      }
    }
    if entry.kind == .directory || entry.kind == .symlink {
      Button(preferences.text("sftp.openDirectory")) { model.open(entry) }
    }
    #if os(macOS)
      if let directory, let fullPath = try? RemotePaths.child(directory, name: entry.name) {
        if entry.kind == .regular || entry.kind == .symlink {
          Button(preferences.text("sftp.preview")) {
            beginEdit(entry, in: directory, previewOnly: true)
          }
        }
        Button(preferences.text("sftp.info")) {
          fileDetails = FileDetails(entry: entry, path: fullPath)
        }
        Button {
          copyRemoteText(entry.name)
        } label: {
          SymbolLabel(key: "sftp.copyName", symbol: "doc.on.doc")
        }
        Button {
          copyRemoteText(fullPath)
        } label: {
          SymbolLabel(key: "sftp.copyFullPath", symbol: "link")
        }
        Divider()
        if workspace.selectedSession?.files === model,
          workspace.selectedSession?.canSendInput == true,
          let quotedPath = RemotePaths.shellSingleQuoted(fullPath)
        {
          if entry.kind == .directory || entry.kind == .symlink {
            Button(preferences.text("sftp.openInTerminal")) {
              sendTerminalCommand("cd \(quotedPath)")
            }
          }
          if entry.kind == .regular || entry.kind == .symlink {
            Button(preferences.text("sftp.tailInTerminal")) {
              sendTerminalCommand("tail -f \(quotedPath)")
            }
          }
        }
      }
    #endif
    if entry.kind == .regular || entry.kind == .symlink {
      #if os(macOS)
        if entry.kind == .regular {
          Button(preferences.text("sftp.editFile")) { beginEdit(entry, in: directory) }
        }
        Button(preferences.text("action.download")) {
          model.download(
            entry, from: directory, toDirectory: preferences.resolveDownloadDirectory())
        }
      #else
        Button(preferences.text("action.download")) { model.download(entry, from: directory) }
      #endif
    }
    if let directory {
      Button(preferences.text("sftp.chmod")) {
        guard let context = actionContext(in: directory) else { return }
        chmodRequest = EntryRequest(entry: entry, context: context)
      }
      .disabled(model.uploadDestination == nil)
    }
    Button(preferences.text("sftp.rename")) {
      guard let context = actionContext(in: directory) else { return }
      nameEditorRequest = NameEditorRequest(entry: entry, context: context)
    }
    .disabled(model.uploadDestination == nil)
    Divider()
    Button(preferences.text("action.delete"), role: .destructive) {
      guard let context = actionContext(in: directory) else { return }
      deletingEntry = EntryRequest(entry: entry, context: context)
    }
    .disabled(model.uploadDestination == nil)
  }

  private func beginEdit(_ entry: RemoteFileEntry, in directory: String?, previewOnly: Bool = false)
  {
    guard let directory, let path = try? RemotePaths.child(directory, name: entry.name) else {
      model.errorKey = "remote.error.invalidPath"
      return
    }
    editRequest = RemoteEditRequest(entry: entry, remotePath: path, previewOnly: previewOnly)
  }

  #if os(macOS)
    private func sendTerminalCommand(_ command: String) {
      guard let session = workspace.selectedSession, session.files === model, session.canSendInput,
        let bytes = TerminalInput.command(command)
      else { return }
      if session.connectionOptions.environmentBadge == .production {
        productionReview = CommandExecution(
          command: SavedCommand(name: preferences.text("sftp.files"), command: command),
          sessionID: session.id, selectionRevision: workspace.selectionRevision,
          target: session.target)
        return
      }
      session.surface.view.scrollTo(row: .max)
      session.send(bytes)
      workspace.activateTerminal(workspace.selection)
    }
  #endif
}

private func symbolicPermissions(_ mode: UInt32) -> String {
  let bits: [(UInt32, Character)] = [
    (0o400, "r"), (0o200, "w"), (0o100, "x"),
    (0o040, "r"), (0o020, "w"), (0o010, "x"),
    (0o004, "r"), (0o002, "w"), (0o001, "x"),
  ]
  var symbols = bits.map { (mode & $0.0) != 0 ? $0.1 : "-" }
  if mode & 0o4000 != 0 { symbols[2] = mode & 0o100 != 0 ? "s" : "S" }
  if mode & 0o2000 != 0 { symbols[5] = mode & 0o010 != 0 ? "s" : "S" }
  if mode & 0o1000 != 0 { symbols[8] = mode & 0o001 != 0 ? "t" : "T" }
  return String(symbols)
}

private struct FilePermissionsSheet: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.workspacePalette) private var palette
  @Environment(\.dismiss) private var dismiss
  let request: EntryRequest
  let submit: (UInt32) -> Void

  @State private var mode: UInt32 = 0o644
  @State private var octalText = "0644"

  private var parsedOctal: UInt32? {
    let trimmed = octalText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 4, trimmed.utf8.allSatisfy({ (48...55).contains($0) }),
      let value = UInt32(trimmed, radix: 8), value <= 0o7777
    else { return nil }
    return value
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          LabeledContent(preferences.text("sftp.name")) {
            Text(verbatim: request.entry.name).font(.callout.monospaced())
          }
          HStack {
            TextField(preferences.text("sftp.chmod.octal"), text: $octalText)
              .font(.callout.monospaced())
              .autocorrectionDisabled()
              .onChange(of: octalText) { _, _ in
                if let parsedOctal { mode = parsedOctal }
              }
              .accessibilityIdentifier("sftp.chmod.octalField")
            Text(verbatim: parsedOctal.map(symbolicPermissions) ?? "—")
              .font(.callout.monospaced())
              .foregroundStyle(parsedOctal == nil ? Color.red : Color.primary)
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(palette.raised, in: RoundedRectangle(cornerRadius: 5))
          }
          if parsedOctal == nil {
            SymbolLabel(key: "sftp.chmod.invalid", symbol: "exclamationmark.triangle")
              .font(.callout).foregroundStyle(.red)
          }
        } header: {
          Copy("sftp.chmod")
        }

        Section {
          permissionRow("sftp.chmod.owner", read: 0o400, write: 0o200, execute: 0o100)
          permissionRow("sftp.chmod.group", read: 0o040, write: 0o020, execute: 0o010)
          permissionRow("sftp.chmod.other", read: 0o004, write: 0o002, execute: 0o001)
        } header: {
          Copy("sftp.chmod.matrix")
        }

        Section {
          HStack(spacing: 8) {
            presetButton("0644", value: 0o644)
            presetButton("0755", value: 0o755)
            presetButton("0600", value: 0o600)
            presetButton("0700", value: 0o700)
          }
        } header: {
          Copy("sftp.chmod.presets")
        }
      }
      .formStyle(.grouped)
      .navigationTitle(preferences.text("sftp.chmod"))
      #if os(macOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
          VStack(spacing: 0) {
            Divider()
            HStack {
              Button(preferences.text("action.cancel")) { dismiss() }
              .buttonStyle(.bordered)
              .keyboardShortcut(.cancelAction)
              Spacer()
              Button(preferences.text("action.save")) {
                if let value = parsedOctal { submit(value) }
              }
              .buttonStyle(.borderedProminent)
              .keyboardShortcut(.defaultAction)
              .disabled(parsedOctal == nil)
              .accessibilityIdentifier("sftp.chmod.save")
            }
            .padding(16)
          }
          .background(.bar)
        }
      #endif
    }
    #if os(macOS)
      .frame(minWidth: 460, idealWidth: 490, minHeight: 360, idealHeight: 450)
    #endif
    .tint(palette.accent)
    .preferredColorScheme(preferences.appearance.colorScheme)
    .onAppear {
      let initial =
        (request.entry.permissions ?? (request.entry.kind == .directory ? 0o755 : 0o644)) & 0o7777
      mode = initial
      octalText = String(format: "%04o", initial)
    }
  }

  private func permissionRow(
    _ labelKey: String, read: UInt32, write: UInt32, execute: UInt32
  ) -> some View {
    HStack {
      Copy(labelKey).frame(width: 74, alignment: .leading)
      Spacer()
      bitToggle("sftp.chmod.read", bit: read)
      bitToggle("sftp.chmod.write", bit: write)
      bitToggle("sftp.chmod.execute", bit: execute)
    }
  }

  private func bitToggle(_ key: String, bit: UInt32) -> some View {
    Toggle(
      preferences.text(key),
      isOn: Binding(
        get: { (mode & bit) != 0 },
        set: { enabled in
          if enabled { mode |= bit } else { mode &= ~bit }
          octalText = String(format: "%04o", mode)
        }
      )
    )
    #if os(macOS)
      .toggleStyle(.checkbox)
    #endif
  }

  private func presetButton(_ label: String, value: UInt32) -> some View {
    Button(label) {
      mode = value
      octalText = label
    }
    .buttonStyle(.bordered)
    .controlSize(.small)
  }
}

private struct FileNameEditor: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.dismiss) private var dismiss
  let titleKey: String
  let initialName: String
  let submit: (String) -> Void
  @State private var name: String
  @FocusState private var isFieldFocused: Bool

  init(titleKey: String, initialName: String, submit: @escaping (String) -> Void) {
    self.titleKey = titleKey
    self.initialName = initialName
    self.submit = submit
    _name = State(initialValue: initialName)
  }

  private var valid: Bool {
    (try? RemotePaths.child("/", name: name)) != nil
      && (initialName.isEmpty || name != initialName)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Copy(titleKey).font(.headline)
        if !initialName.isEmpty {
          Text(verbatim: initialName)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
        }
      }
      TextField(preferences.text("sftp.name"), text: $name)
        .textFieldStyle(.roundedBorder)
        .focused($isFieldFocused)
        .accessibilityIdentifier("sftp.nameField")
      HStack {
        Button(preferences.text("action.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button(preferences.text("action.save")) { submit(name) }.disabled(!valid).keyboardShortcut(
          .defaultAction)
      }
    }
    .padding(24)
    .frame(idealWidth: 400)
    .onAppear { isFieldFocused = true }
    .preferredColorScheme(preferences.appearance.colorScheme)
    .presentationDetents([.medium])
  }
}

#if os(macOS)
  private struct SFTPColumnResizeHandle: View {
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let defaultWidth: CGFloat
    var invert = false
    @State private var dragStartWidth: CGFloat?
    @State private var hovering = false

    var body: some View {
      Rectangle()
        .fill(
          hovering || dragStartWidth != nil
            ? Color.secondary.opacity(0.45) : Color.secondary.opacity(0.16)
        )
        .frame(width: 1, height: 12)
        .frame(width: 6, height: 18)
        .contentShape(Rectangle())
        .onHover { isHovering in
          hovering = isHovering
          if isHovering {
            NSCursor.resizeLeftRight.push()
          } else {
            NSCursor.pop()
          }
        }
        .onDisappear {
          if hovering {
            hovering = false
            NSCursor.pop()
          }
        }
        .onTapGesture(count: 2) {
          width = defaultWidth
        }
        .gesture(
          DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
              let base = dragStartWidth ?? width
              if dragStartWidth == nil { dragStartWidth = base }
              let delta = invert ? -value.translation.width : value.translation.width
              width = min(max(base + delta, range.lowerBound), range.upperBound)
            }
            .onEnded { _ in
              dragStartWidth = nil
            }
        )
    }
  }
#endif
