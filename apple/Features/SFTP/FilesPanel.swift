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
  @Environment(\.colorScheme) private var scheme
  @State private var selected = "files"

  private var isExpanded: Bool {
    #if os(macOS)
      preferences.filesVisible
    #else
      true
    #endif
  }

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        ForEach(["files", "transfers", "commands", "tunnels"], id: \.self) { tab in
          let active = selected == tab && isExpanded
          Button {
            select(tab)
          } label: {
            HStack(spacing: 5) {
              SymbolLabel(
                key: tab == "commands"
                  ? "commands.title" : tab == "tunnels" ? "tunnels.title" : "sftp.\(tab)",
                symbol: tab == "files"
                  ? "folder"
                  : tab == "transfers"
                    ? "arrow.up.arrow.down"
                    : tab == "commands" ? "terminal" : "arrow.left.arrow.right")
              if tab == "transfers", let model = workspace.selectedSession?.files {
                let count = model.transfers.filter { $0.status.isActive || $0.status == .queued }
                  .count
                if count > 0 {
                  Text(count, format: .number)
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(palette.onPrimaryButton)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(palette.primaryButton, in: Capsule())
                }
              } else if tab == "tunnels",
                let count = workspace.selectedSession?.tunnels?.activeCount,
                count > 0
              {
                Text(count, format: .number)
                  .font(.system(size: 10, weight: .semibold).monospacedDigit())
                  .foregroundStyle(.white)
                  .padding(.horizontal, 5)
                  .padding(.vertical, 1)
                  .background(Color.green, in: Capsule())
              }
            }
            .font(.system(size: 11.5, weight: active ? .semibold : .regular))
            .foregroundStyle(active ? .primary : .secondary)
            .padding(.horizontal, 9)
            .frame(height: 34)
            .overlay(alignment: .bottom) {
              if active {
                Capsule()
                  .fill(Color.primary.opacity(0.82))
                  .frame(height: 2)
                  .padding(.horizontal, 6)
              }
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("sftp.tab.\(tab)")
          .accessibilityAddTraits(active ? .isSelected : [])
        }
        Spacer(minLength: 0)
        #if os(macOS)
          IconButton(
            key: isExpanded ? "layout.hideFiles" : "layout.showFiles",
            symbol: isExpanded ? "chevron.down" : "chevron.up",
            macSize: 24
          ) {
            withAnimation(.easeInOut(duration: 0.2)) {
              preferences.filesVisible.toggle()
            }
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
          TunnelsPanel()
        } else if let session = workspace.selectedSession, let model = session.files {
          if selected == "files" {
            RemoteFileBrowser(
              model: model, target: session.target, terminalDirectory: session.remoteDirectory,
              bastionMode: session.connectionOptions.bastionMode
            )
            .id(session.id)
            if let transfer = model.transfers.first(where: {
              $0.status.isActive || $0.status == .queued
            })
              ?? model.transfers.last
            {
              Divider()
              VStack(spacing: 6) {
                HStack {
                  Button(preferences.text("sftp.showTransfers")) { selected = "transfers" }
                    .accessibilityIdentifier("sftp.showTransfers")
                  Spacer()
                  if !model.transfers.contains(where: { $0.status.isActive || $0.status == .queued }
                  ) {
                    IconButton(key: "sftp.clearFinished", symbol: "xmark") {
                      model.clearFinishedTransfers()
                    }
                  }
                }
                .font(.caption).buttonStyle(.plain)
                TransferRow(model: model, transfer: transfer).id(transfer.id)
              }
              .padding(.horizontal, 16).padding(.vertical, 8)
            }
          } else {
            TransferList(model: model)
          }
        } else {
          EmptyPanel(
            symbol: "folder.badge.questionmark", title: "sftp.empty", detail: "sftp.emptyDetail",
            compact: true)
        }
      }
    }
    .background(palette.panel)
    .onChange(of: workspace.selectedSession?.files?.transfers.count) { oldCount, newCount in
      #if os(macOS)
        if newCount ?? 0 > oldCount ?? 0 {
          preferences.filesHeight = max(preferences.filesHeight, 320)
        }
      #endif
    }
    .onChange(of: workspace.selectedSession?.files?.showUploadImporter) { _, value in
      if value == true {
        selected = "files"
        preferences.filesVisible = true
      }
    }
  }

  private func select(_ tab: String) {
    #if os(macOS)
      withAnimation(.easeInOut(duration: 0.2)) {
        preferences.filesVisible = true
      }
    #endif
    selected = tab
  }
}

private struct ChmodRequest: Identifiable {
  let id = UUID()
  let entry: RemoteFileEntry
  let directory: String
}

private struct RemoteFileBrowser: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  @Bindable var model: RemoteFilesModel
  let target: ConnectionTarget
  var terminalDirectory: String? = nil
  var bastionMode = false
  @State private var showNameEditor = false
  @State private var editingEntry: RemoteFileEntry?
  @State private var editRequest: RemoteEditRequest?
  @State private var chmodRequest: ChmodRequest?
  @State private var deletingEntry: RemoteFileEntry?
  @State private var uploadCollision: URL?
  @State private var editingDirectory: String?
  @State private var deletingDirectory: String?
  @State private var uploadDestination: UploadDestination?
  @State private var pendingUploads: [FileUploadSource] = []
  @State private var isDropTargeted = false
  @State private var pathDraft: String?
  @State private var showsFilter = false
  @State private var fileFilter = ""
  @State private var sortKey: FileSortKey = .name
  @State private var sortAscending = true
  #if os(macOS)
    @State private var expandedTreePaths: Set<String> = ["/"]
  #endif
  @FocusState private var field: BrowserField?

  private enum BrowserField { case path, filter }
  private enum FileSortKey { case name, size, modified }

  private func matchesFilter(_ name: String) -> Bool {
    fileFilter.isEmpty || name.localizedCaseInsensitiveContains(fileFilter)
  }

  private func sortedEntries(_ entries: [RemoteFileEntry]) -> [RemoteFileEntry] {
    entries.sorted { lhs, rhs in
      let lhsDir = lhs.kind == .directory
      let rhsDir = rhs.kind == .directory
      if lhsDir != rhsDir { return lhsDir }
      let comparison: ComparisonResult
      switch sortKey {
      case .name:
        comparison = lhs.name.localizedStandardCompare(rhs.name)
      case .size:
        let l = lhs.size ?? 0
        let r = rhs.size ?? 0
        comparison =
          l == r
          ? lhs.name.localizedStandardCompare(rhs.name)
          : (l < r ? .orderedAscending : .orderedDescending)
      case .modified:
        let l = lhs.modifiedSeconds ?? 0
        let r = rhs.modifiedSeconds ?? 0
        comparison =
          l == r
          ? lhs.name.localizedStandardCompare(rhs.name)
          : (l < r ? .orderedAscending : .orderedDescending)
      }
      return sortAscending ? comparison == .orderedAscending : comparison == .orderedDescending
    }
  }

  private func toggleSort(_ key: FileSortKey) {
    if sortKey == key {
      sortAscending.toggle()
    } else {
      sortKey = key
      sortAscending = true
    }
  }

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    let destination = model.uploadDestination
    let visibleEntries = sortedEntries(model.entries.filter { matchesFilter($0.name) })
    let actionsDisabled =
      !model.isConnected || model.isLoading || model.path == nil || pathDraft != nil
    VStack(spacing: 0) {
      Group {
        if let pathDraft {
          pathEditor(pathDraft)
        } else {
          HStack(spacing: 6) {
            HStack(spacing: 3) {
              #if os(macOS)
                IconButton(
                  key: preferences.sftpTreeVisible ? "sftp.hideTree" : "sftp.showTree",
                  symbol: "sidebar.squares.left",
                  macSize: 26
                ) {
                  withAnimation(.easeInOut(duration: 0.18)) {
                    preferences.sftpTreeVisible.toggle()
                  }
                }
                .foregroundStyle(preferences.sftpTreeVisible ? .primary : .secondary)
                .background(
                  preferences.sftpTreeVisible ? palette.selection : .clear,
                  in: RoundedRectangle(cornerRadius: 6)
                )
                .accessibilityAddTraits(preferences.sftpTreeVisible ? .isSelected : [])
                .accessibilityIdentifier("sftp.toggleTree")
              #endif
              IconButton(key: "sftp.parent", symbol: "arrow.up", macSize: 26) {
                model.browse(RemotePaths.parent(model.path ?? "/"))
              }
              .disabled(model.path == nil || model.path == "/")
              IconButton(key: "sftp.home", symbol: "house", macSize: 26) { model.browse(".") }
            }
            #if os(macOS)
              .buttonStyle(SidebarButtonStyle())
            #endif
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .disabled(!model.isConnected || model.isLoading)

            HStack(spacing: 4) {
              breadcrumbs
              IconButton(key: "sftp.editPath", symbol: "pencil", macSize: 20) {
                pathDraft = model.failedBrowsePath ?? model.path ?? "/"
              }
              .buttonStyle(.plain)
              .font(.system(size: 10))
              .foregroundStyle(.secondary)
              .accessibilityIdentifier("sftp.editPath")
            }
            .padding(.leading, 9)
            .padding(.trailing, 5)
            .frame(height: 26)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
              RoundedRectangle(cornerRadius: 6)
                .strokeBorder(palette.border.opacity(0.8), lineWidth: 0.8)
            }
            .disabled(!model.isConnected || model.isLoading)

            HStack(spacing: 3) {
              bookmarkControls
                .disabled(!model.isConnected || model.isLoading)

              Rectangle()
                .fill(palette.border)
                .frame(width: 1, height: 14)
                .padding(.horizontal, 3)

              Group {
                IconButton(key: "sftp.newDirectory", symbol: "folder.badge.plus", macSize: 26) {
                  editingEntry = nil
                  editingDirectory = model.path
                  showNameEditor = true
                }
                .disabled(actionsDisabled || destination == nil)
                .accessibilityIdentifier("sftp.newDirectory")

                IconButton(key: "action.upload", symbol: "square.and.arrow.up", macSize: 26) {
                  model.showUploadImporter = true
                  uploadDestination = model.uploadDestination
                }
                .disabled(actionsDisabled || destination == nil)
                .accessibilityIdentifier("sftp.upload")

                IconButton(key: "action.download", symbol: "square.and.arrow.down", macSize: 26) {
                  model.download()
                }
                .disabled(actionsDisabled || !model.canDownloadSelection)
                .accessibilityIdentifier("sftp.download")

                #if os(macOS)
                  IconButton(key: "sftp.editFile", symbol: "square.and.pencil", macSize: 26) {
                    if let entry = model.selectedEntry {
                      beginEdit(entry, in: model.path)
                    }
                  }
                  .disabled(actionsDisabled || !model.canDownloadSelection)
                  .accessibilityIdentifier("sftp.editFile")
                #endif
              }

              Rectangle()
                .fill(palette.border)
                .frame(width: 1, height: 14)
                .padding(.horizontal, 3)

              IconButton(key: "sftp.filter", symbol: "line.3.horizontal.decrease", macSize: 26) {
                showsFilter.toggle()
                if !showsFilter { fileFilter = "" }
              }
              .foregroundStyle(showsFilter ? .primary : .secondary)
              .background(
                showsFilter ? palette.selection : .clear, in: RoundedRectangle(cornerRadius: 6)
              )
              .disabled(actionsDisabled)
              .accessibilityAddTraits(showsFilter ? .isSelected : [])
              .accessibilityIdentifier("sftp.filterToggle")

              #if os(macOS)
                IconButton(key: "sftp.followTerminal", symbol: "scope", macSize: 26) {
                  preferences.followTerminalDirectory.toggle()
                  if preferences.followTerminalDirectory, let dir = terminalDirectory,
                    dir != model.path
                  {
                    model.browse(dir)
                  }
                }
                .foregroundStyle(preferences.followTerminalDirectory ? .primary : .secondary)
                .background(
                  preferences.followTerminalDirectory ? palette.selection : .clear,
                  in: RoundedRectangle(cornerRadius: 6)
                )
                .disabled(!model.isConnected)
                .accessibilityAddTraits(preferences.followTerminalDirectory ? .isSelected : [])
                .accessibilityIdentifier("sftp.followTerminal")
              #endif

              if model.isLoading {
                ProgressView().controlSize(.mini).frame(width: 26, height: 26)
              } else {
                IconButton(key: "sftp.refresh", symbol: "arrow.clockwise", macSize: 26) {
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
      }
      .padding(.horizontal, 10).padding(.vertical, 6)
      if showsFilter, pathDraft == nil { filterEditor }
      Rectangle().fill(palette.border).frame(height: 1)
      if let error = model.errorKey {
        HStack {
          Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
          Copy(error).font(.caption).fixedSize(horizontal: false, vertical: true)
          Spacer()
          Button(preferences.text("action.retry")) { model.retryBrowse() }
        }
        .padding(10).accessibilityIdentifier("sftp.error")
      }
      #if os(macOS)
        @Bindable var preferences = preferences
        HStack(spacing: 0) {
          if preferences.sftpTreeVisible, model.isConnected, model.path != nil {
            RemoteDirectoryTree(model: model, expandedPaths: $expandedTreePaths)
              .frame(width: preferences.sftpTreeWidth)
              .transition(.move(edge: .leading))
            ResizableDivider(
              dimension: $preferences.sftpTreeWidth, axis: .horizontal,
              range: 140...320, labelKey: "sftp.resizeTree")
          }
          GeometryReader { geometry in
            let layout = FileColumnLayout(width: geometry.size.width)
            VStack(spacing: 0) {
              if model.isConnected, model.path != nil {
                fileHeaderRow(layout: layout)
                  .padding(.horizontal, 12)
                  .frame(height: 24)
                  .background(palette.panel)
                Rectangle().fill(palette.border).frame(height: 1)
              }
              fileListContent(visibleEntries: visibleEntries, layout: layout, palette: palette)
                .background(palette.listBackground)
            }
          }
        }
        .animation(.easeInOut(duration: 0.18), value: preferences.sftpTreeVisible)
      #else
        fileListContent(visibleEntries: visibleEntries, palette: palette)
      #endif
    }
    .onChange(of: model.path, initial: true) { _, newPath in
      fileFilter = ""
      #if os(macOS)
        if let newPath {
          let normalized = RemoteFilesModel.normalizeTreePath(newPath)
          for ancestor in RemotePaths.breadcrumbs(normalized) {
            expandedTreePaths.insert(ancestor)
          }
        }
      #endif
    }
    .onChange(of: terminalDirectory) { _, directory in
      #if os(macOS)
        if preferences.followTerminalDirectory, model.isConnected, !model.isLoading,
          pathDraft == nil, let directory, directory != model.path
        {
          model.browse(directory)
        }
      #endif
    }
    .onChange(of: model.isConnected) { _, connected in
      if !connected { pathDraft = nil }
    }
    .onChange(of: fileFilter) { _, _ in
      if let name = model.selectedName, !matchesFilter(name) { model.selectedName = nil }
    }
    .onChange(of: model.selectedName) { _, name in
      if let name, !matchesFilter(name) { fileFilter = "" }
    }
    .contentShape(Rectangle())
    .dropDestination(for: URL.self) { urls, _ in
      guard let destination, pendingUploads.isEmpty, !urls.isEmpty else { return false }
      return acceptUploads(urls, to: destination)
    } isTargeted: {
      isDropTargeted = $0
    }
    .overlay {
      if isDropTargeted, let destination {
        RoundedRectangle(cornerRadius: 8)
          .fill(Color.accentColor.opacity(0.12))
          .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2)
          }
          .overlay {
            VStack(spacing: 6) {
              SymbolLabel(key: "sftp.dropUpload", symbol: "square.and.arrow.up")
                .font(.headline)
              Text(verbatim: destination.path).font(.caption.monospaced()).lineLimit(2)
            }
            .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(12)
          }
          .allowsHitTesting(false)
      }
    }
    .task(id: model.isConnected) {
      guard model.isConnected && !bastionMode else { return }
      // Let the interactive shell prompt arrive before opening the auxiliary SFTP channel.
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled, model.isConnected, model.path == nil, !model.isLoading else {
        return
      }
      model.browse()
    }
    .onDisappear {
      model.suspendBrowser()
      pendingUploads = []
      uploadCollision = nil
    }
    .onChange(of: uploadCollision) { _, collision in
      if collision == nil { pendingUploads = [] }
    }
    .fileImporter(
      isPresented: $model.showUploadImporter, allowedContentTypes: [.data],
      allowsMultipleSelection: false
    ) { result in
      switch result {
      case .success(let urls):
        if let uploadDestination { _ = acceptUploads(urls, to: uploadDestination) }
      case .failure: model.errorKey = "sftp.error.localFile"
      }
    }
    .sheet(item: $editRequest) { request in
      RemoteFileEditorSheet(model: model, request: request)
    }
    .sheet(item: $chmodRequest) { request in
      FilePermissionsSheet(request: request) { mode in
        chmodRequest = nil
        Task { await model.setPermissions(request.entry, mode: mode, in: request.directory) }
      }
    }
    .sheet(isPresented: $showNameEditor) {
      FileNameEditor(
        titleKey: editingEntry == nil ? "sftp.newDirectory" : "sftp.rename",
        initialName: editingEntry?.name ?? ""
      ) { name in
        let entry = editingEntry
        let directory = editingDirectory
        showNameEditor = false
        Task {
          if let entry {
            await model.rename(entry, to: name, in: directory)
          } else {
            await model.createDirectory(name: name, in: directory)
          }
        }
      }
    }
    .confirmationDialog(
      preferences.text("sftp.deleteTitle"),
      isPresented: Binding(get: { deletingEntry != nil }, set: { if !$0 { deletingEntry = nil } }),
      titleVisibility: .visible
    ) {
      if let entry = deletingEntry {
        let directory = deletingDirectory
        Button(preferences.text("action.delete"), role: .destructive) {
          Task { await model.remove(entry, in: directory) }
          deletingEntry = nil
        }
      }
    } message: {
      if let entry = deletingEntry {
        Text(
          verbatim: (try? RemotePaths.child(deletingDirectory ?? ".", name: entry.name))
            ?? entry.name)
      }
      Copy("sftp.deleteDetail")
    }
    .confirmationDialog(
      preferences.text("sftp.overwriteTitle"),
      isPresented: Binding(
        get: { uploadCollision != nil }, set: { if !$0 { uploadCollision = nil } }),
      titleVisibility: .visible
    ) {
      if uploadCollision != nil {
        Button(preferences.text("sftp.overwrite"), role: .destructive) {
          continueUploads(overwrite: true)
        }
        Button(preferences.text("action.cancel"), role: .cancel) { pendingUploads = [] }
      }
    } message: {
      Text(
        verbatim: pendingUploads.filter { source in
          model.entries.contains { $0.name == source.url.lastPathComponent }
        }.map { $0.url.lastPathComponent }.joined(separator: "\n"))
      Copy("sftp.overwriteDetail")
    }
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
              .contextMenu {
                Button(preferences.text("sftp.copyPath")) {
                  #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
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
      .task(id: model.path) {
        if let path = model.path { scroll.scrollTo(path, anchor: .trailing) }
      }
    }
    .frame(maxWidth: .infinity)
  }

  private func pathComponent(_ path: String) -> String {
    path.split(separator: "/").last.map(String.init) ?? "/"
  }

  private func pathEditor(_ draft: String) -> some View {
    let destination = try? RemotePaths.navigationPath(draft, relativeTo: model.path)
    let submit = {
      guard let destination else { return }
      pathDraft = nil
      model.browse(destination)
    }
    return VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        TextField(
          preferences.text("sftp.pathField"),
          text: Binding(get: { pathDraft ?? "" }, set: { pathDraft = $0 })
        )
        .font(.callout.monospaced()).textFieldStyle(.roundedBorder)
        .autocorrectionDisabled().submitLabel(.go)
        #if os(iOS)
          .textInputAutocapitalization(.never)
        #endif
        .focused($field, equals: .path)
        .accessibilityIdentifier("sftp.pathField")
        .onSubmit(submit)
        .onKeyPress(.escape) {
          pathDraft = nil
          return .handled
        }
        IconButton(key: "sftp.goToPath", symbol: "arrow.right", action: submit)
          .disabled(destination == nil).accessibilityIdentifier("sftp.pathSubmit")
        IconButton(key: "action.cancel", symbol: "xmark") { pathDraft = nil }
      }
      if !draft.isEmpty, destination == nil {
        Copy("remote.error.invalidPath").font(.caption).foregroundStyle(.red)
      }
    }
    .task {
      await Task.yield()
      if !Task.isCancelled { field = .path }
    }
  }

  private var filterEditor: some View {
    HStack(spacing: 6) {
      TextField(preferences.text("sftp.filter"), text: $fileFilter)
        .textFieldStyle(.roundedBorder).autocorrectionDisabled()
        #if os(iOS)
          .textInputAutocapitalization(.never)
        #endif
        .focused($field, equals: .filter)
        .accessibilityIdentifier("sftp.filterField")
      IconButton(key: "sftp.clearFilter", symbol: "xmark.circle") { fileFilter = "" }
        .disabled(fileFilter.isEmpty)
    }
    .padding(.horizontal, 12).padding(.vertical, 4)
    .task {
      await Task.yield()
      if !Task.isCancelled { field = .filter }
    }
  }

  private func acceptUploads(_ urls: [URL], to destination: UploadDestination) -> Bool {
    guard model.isCurrentUploadDestination(destination) else {
      model.errorKey = "sftp.error.staleSelection"
      return false
    }
    guard urls.count <= 50, model.transfers.count + urls.count <= 50 else {
      model.errorKey = "sftp.error.queueFull"
      return false
    }
    do {
      // Validate the whole selection before queueing any writes.
      pendingUploads = try urls.map { try FileUploadSource(url: $0) }
    } catch {
      model.errorKey = "sftp.error.uploadFilesOnly"
      return false
    }
    uploadDestination = destination
    continueUploads()
    return true
  }

  private func continueUploads(overwrite: Bool = false) {
    guard let destination = uploadDestination else {
      pendingUploads = []
      return
    }
    uploadCollision = nil
    if !overwrite,
      let collision = pendingUploads.first(where: { source in
        model.entries.contains { $0.name == source.url.lastPathComponent }
      })
    {
      uploadCollision = collision.url
      return
    }
    while let source = pendingUploads.first {
      guard model.isCurrentUploadDestination(destination) else {
        model.errorKey = "sftp.error.staleSelection"
        pendingUploads = []
        return
      }
      let replace = overwrite && model.entries.contains { $0.name == source.url.lastPathComponent }
      guard model.upload(source, to: destination, overwrite: replace) else {
        pendingUploads = []
        return
      }
      pendingUploads.removeFirst()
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

  private func fileIcon(_ entry: RemoteFileEntry) -> (symbol: String, color: Color) {
    switch entry.kind {
    case .directory: return ("folder.fill", WorkspacePalette(scheme: scheme).folder)
    case .symlink: return ("link", .cyan)
    case .other: return ("doc.questionmark", .secondary)
    case .regular:
      let ext = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
      switch ext {
      case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar":
        return ("doc.zipper", .orange)
      case "sh", "zsh", "bash", "py", "rb", "js", "ts", "rs", "swift", "go", "c", "h":
        return ("chevron.left.forwardslash.chevron.right", .green)
      case "json", "yaml", "yml", "toml", "xml", "ini", "conf", "env":
        return ("doc.badge.gearshape", .purple)
      case "png", "jpg", "jpeg", "gif", "webp", "svg":
        return ("photo", .pink)
      case "log", "txt", "md":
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

  private func fileSize(_ entry: RemoteFileEntry) -> String? {
    guard let size = entry.size, entry.kind != .directory else { return nil }
    return Int64(clamping: size).formatted(
      .byteCount(style: .file).locale(preferences.language.locale))
  }

  #if os(macOS)
    private struct FileColumnLayout {
      let showPermissions: Bool
      let showType: Bool
      let showOwner: Bool

      init(width: CGFloat) {
        showPermissions = width >= 540
        showType = width >= 660
        showOwner = width >= 760
      }
    }

    @ViewBuilder
    private func fileListContent(
      visibleEntries: [RemoteFileEntry], layout: FileColumnLayout, palette: WorkspacePalette
    ) -> some View {
      if !model.isConnected {
        EmptyPanel(
          symbol: "network.slash", title: "ssh.state.disconnected", detail: "sftp.emptyDetail",
          compact: true)
      } else if bastionMode && !model.isLoading && model.path == nil && model.errorKey == nil {
        VStack(spacing: 10) {
          EmptyPanel(
            symbol: "shield.lefthalf.filled", title: "sftp.bastionDeferred",
            detail: "sftp.bastionDeferredDetail", compact: true)
          Button(preferences.text("sftp.connectNow")) { model.browse() }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("sftp.bastionConnect")
        }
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
          ForEach(visibleEntries, id: \.name) { entry in
            fileRow(entry, layout: layout)
              .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
              .listRowSeparator(.hidden)
              .listRowBackground(
                model.selectedName == entry.name ? palette.selection : Color.clear)
          }
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .disabled(model.isLoading || pathDraft != nil)
        .accessibilityIdentifier("sftp.directoryList")
      }
    }

    private func sortHeaderButton(_ key: FileSortKey, titleKey: String, alignment: Alignment)
      -> some View
    {
      Button {
        toggleSort(key)
      } label: {
        HStack(spacing: 3) {
          if alignment == .trailing { Spacer(minLength: 0) }
          Copy(titleKey).lineLimit(1)
          if sortKey == key {
            Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
              .font(.system(size: 8, weight: .semibold))
          }
          if alignment == .leading { Spacer(minLength: 0) }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
    }

    private func fileHeaderRow(layout: FileColumnLayout) -> some View {
      HStack(spacing: 6) {
        sortHeaderButton(.name, titleKey: "sftp.columnName", alignment: .leading)
          .frame(maxWidth: .infinity, alignment: .leading)
        sortHeaderButton(.size, titleKey: "sftp.columnSize", alignment: .trailing)
          .frame(width: 68, alignment: .trailing)
        if layout.showType {
          Copy("sftp.columnType").lineLimit(1)
            .frame(width: 62, alignment: .center)
        }
        sortHeaderButton(.modified, titleKey: "sftp.columnModified", alignment: .center)
          .frame(width: 136, alignment: .center)
        if layout.showPermissions {
          Copy("sftp.columnPermissions").lineLimit(1)
            .frame(width: 82, alignment: .center)
        }
        if layout.showOwner {
          Copy("sftp.columnOwner").lineLimit(1)
            .frame(width: 82, alignment: .center)
        }
      }
      .font(.system(size: 11, weight: .medium))
      .foregroundStyle(.secondary)
    }

    private func symbolicPermissions(_ mode: UInt32) -> String {
      let bits: [(UInt32, Character)] = [
        (0o400, "r"), (0o200, "w"), (0o100, "x"),
        (0o040, "r"), (0o020, "w"), (0o010, "x"),
        (0o004, "r"), (0o002, "w"), (0o001, "x"),
      ]
      return String(bits.map { (mode & $0.0) != 0 ? $0.1 : "-" })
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
          EmptyPanel(
            symbol: "shield.lefthalf.filled", title: "sftp.bastionDeferred",
            detail: "sftp.bastionDeferredDetail", compact: true)
          Button(preferences.text("sftp.connectNow")) { model.browse() }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("sftp.bastionConnect")
        }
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
          ForEach(visibleEntries, id: \.name) { entry in
            fileRow(entry)
              .listRowBackground(
                model.selectedName == entry.name ? palette.selection : Color.clear)
          }
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .disabled(model.isLoading || pathDraft != nil)
        .accessibilityIdentifier("sftp.directoryList")
      }
    }
  #endif

  #if os(macOS)
    private func fileRow(_ entry: RemoteFileEntry, layout: FileColumnLayout) -> some View {
      fileRowContainer(entry) {
        let missing = preferences.text("common.unavailable")
        let modified =
          entry.modifiedSeconds.map {
            Date(timeIntervalSince1970: Double($0)).formatted(
              .dateTime.year().month(.abbreviated).day().hour().minute().locale(
                preferences.language.locale))
          } ?? missing
        let permSymbolic = entry.permissions.map { symbolicPermissions($0) } ?? missing
        let permOctal = entry.permissions.map { String(format: "%04o", $0 & 0o7777) } ?? missing
        let user = entry.ownerName ?? entry.uid.map(String.init)
        let group = entry.groupName ?? entry.gid.map(String.init)
        let owner =
          user == nil && group == nil
          ? missing
          : "\(user ?? missing)/\(group ?? missing)"
        HStack(spacing: 6) {
          fileName(entry).frame(maxWidth: .infinity, alignment: .leading)
          Text(verbatim: fileSize(entry) ?? missing)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(width: 68, alignment: .trailing)
          if layout.showType {
            Text(verbatim: preferences.text(fileTypeKey(entry.kind)))
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .frame(width: 62, alignment: .center)
          }
          Text(verbatim: modified)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(width: 136, alignment: .center)
          if layout.showPermissions {
            Text(verbatim: permSymbolic)
              .font(.system(size: 10.5, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .help(permOctal)
              .frame(width: 82, alignment: .center)
          }
          if layout.showOwner {
            Text(verbatim: owner)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .help(owner)
              .frame(width: 82, alignment: .center)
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
    _ entry: RemoteFileEntry, @ViewBuilder content: () -> Content
  ) -> some View {
    let directory = model.path
    return content()
      .font(.callout).padding(.vertical, 3.5).contentShape(Rectangle())
      .onTapGesture(count: 2) { model.open(entry) }
      .onTapGesture {
        model.selectedName = entry.name
        #if os(iOS)
          if entry.kind == .directory { model.open(entry) }
        #endif
      }
      .contextMenu {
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
            if workspace.selectedSession?.canSendInput == true {
              if entry.kind == .directory || entry.kind == .symlink {
                Button(preferences.text("sftp.openInTerminal")) {
                  sendTerminalCommand("cd \(RemotePaths.shellSingleQuoted(fullPath) ?? "")")
                }
              }
              if entry.kind == .regular || entry.kind == .symlink {
                Button(preferences.text("sftp.tailInTerminal")) {
                  sendTerminalCommand("tail -f \(RemotePaths.shellSingleQuoted(fullPath) ?? "")")
                }
              }
            }
            Button(preferences.text("sftp.copyFullPath")) {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(fullPath, forType: .string)
            }
            Divider()
          }
        #endif
        if entry.kind == .regular || entry.kind == .symlink {
          #if os(macOS)
            Button(preferences.text("sftp.editFile")) { beginEdit(entry, in: directory) }
            Button(preferences.text("sftp.downloadTo")) {
              Task { await downloadToPanel(entry, from: directory) }
            }
          #endif
          Button(preferences.text("action.download")) { model.download(entry, from: directory) }
        }
        if let directory {
          Button(preferences.text("sftp.chmod")) {
            chmodRequest = ChmodRequest(entry: entry, directory: directory)
          }
          .disabled(model.uploadDestination == nil)
        }
        Button(preferences.text("sftp.rename")) {
          editingEntry = entry
          editingDirectory = directory
          showNameEditor = true
        }
        .disabled(model.uploadDestination == nil)
        Button(preferences.text("action.delete"), role: .destructive) {
          deletingEntry = entry
          deletingDirectory = directory
        }
        .disabled(model.uploadDestination == nil)
      }
      .accessibilityIdentifier("sftp.entry.\(entry.name)")
  }

  private func beginEdit(_ entry: RemoteFileEntry, in directory: String?) {
    guard let directory, let path = try? RemotePaths.child(directory, name: entry.name) else {
      model.errorKey = "remote.error.invalidPath"
      return
    }
    editRequest = RemoteEditRequest(name: entry.name, remotePath: path)
  }

  #if os(macOS)
    private func sendTerminalCommand(_ command: String) {
      guard let session = workspace.selectedSession, session.canSendInput,
        let bytes = TerminalInput.command(command)
      else { return }
      session.surface.view.scrollTo(row: .max)
      session.send(bytes)
      workspace.activateTerminal(workspace.selection)
    }

    @MainActor
    private func downloadToPanel(_ entry: RemoteFileEntry, from directory: String?) async {
      let panel = NSSavePanel()
      panel.nameFieldStringValue = entry.name
      panel.canCreateDirectories = true
      guard await panel.begin() == .OK, let destination = panel.url else { return }
      model.download(entry, from: directory, to: destination)
    }
  #endif
}

struct RemoteDirectoryTreeNode: Identifiable, Equatable, Sendable {
  let path: String
  let name: String
  let depth: Int
  var id: String { path }

  static func flattened(
    subdirectoriesByPath: [String: [String]], expandedPaths: Set<String>
  ) -> [RemoteDirectoryTreeNode] {
    var result: [RemoteDirectoryTreeNode] = []
    func visit(path: String, name: String, depth: Int) {
      result.append(RemoteDirectoryTreeNode(path: path, name: name, depth: depth))
      guard depth < 32, expandedPaths.contains(path),
        let children = subdirectoriesByPath[path]
      else { return }
      for child in children {
        let childPath = path == "/" ? "/\(child)" : "\(path)/\(child)"
        visit(path: childPath, name: child, depth: depth + 1)
      }
    }
    visit(path: "/", name: "/", depth: 0)
    return result
  }
}

#if os(macOS)
  private struct RemoteDirectoryTree: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.colorScheme) private var scheme
    let model: RemoteFilesModel
    @Binding var expandedPaths: Set<String>

    var body: some View {
      let palette = WorkspacePalette(scheme: scheme)
      let currentPath = model.path.map(RemoteFilesModel.normalizeTreePath)
      let nodes = RemoteDirectoryTreeNode.flattened(
        subdirectoriesByPath: model.subdirectoriesByPath, expandedPaths: expandedPaths)

      ScrollViewReader { scroll in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 1) {
            ForEach(nodes) { node in
              let isExpanded = expandedPaths.contains(node.path)
              let isCurrent = currentPath == node.path
              let isLoading = model.loadingTreePaths.contains(node.path)
              let knownEmpty =
                model.loadedTreePaths.contains(node.path)
                && (model.subdirectoriesByPath[node.path]?.isEmpty == true)

              HStack(spacing: 3) {
                Button {
                  toggleExpand(node.path)
                } label: {
                  Group {
                    if isLoading {
                      ProgressView().controlSize(.mini).scaleEffect(0.65)
                    } else if knownEmpty {
                      Color.clear
                    } else {
                      Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    }
                  }
                  .frame(width: 16, height: 22)
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(knownEmpty || isLoading)

                Button {
                  selectFolder(node.path)
                } label: {
                  HStack(spacing: 5) {
                    Image(systemName: isExpanded ? "folder.fill" : "folder")
                      .font(.system(size: 11.5))
                      .foregroundStyle(isCurrent ? .primary : palette.folder)
                      .frame(width: 14)
                      .accessibilityHidden(true)
                    Text(verbatim: node.name)
                      .font(.system(size: 11.5, weight: isCurrent ? .medium : .regular))
                      .foregroundStyle(isCurrent ? .primary : .secondary)
                      .lineLimit(1)
                      .truncationMode(.middle)
                    Spacer(minLength: 2)
                  }
                  .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
              }
              .padding(.leading, CGFloat(node.depth) * 13 + 4)
              .padding(.trailing, 6)
              .background(
                isCurrent ? palette.selection : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
              )
              .id(node.path)
              .accessibilityIdentifier("sftp.tree.\(node.path)")
            }
          }
          .padding(.vertical, 4)
          .padding(.horizontal, 4)
        }
        .background(palette.panel)
        .onChange(of: currentPath) { _, path in
          if let path {
            withAnimation(.easeOut(duration: 0.15)) {
              scroll.scrollTo(path, anchor: .center)
            }
          }
        }
      }
      .accessibilityIdentifier("sftp.directoryTree")
    }

    private func toggleExpand(_ path: String) {
      if expandedPaths.contains(path) {
        if !model.loadedTreePaths.contains(path) {
          model.loadSubdirectories(of: path)
        } else {
          expandedPaths.remove(path)
        }
      } else {
        expandedPaths.insert(path)
        model.loadSubdirectories(of: path)
      }
    }

    private func selectFolder(_ path: String) {
      expandedPaths.insert(path)
      if model.path.map(RemoteFilesModel.normalizeTreePath) != path {
        model.browse(path)
      } else if !model.loadedTreePaths.contains(path) {
        model.loadSubdirectories(of: path)
      }
    }
  }
#endif

private struct FilePermissionsSheet: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.colorScheme) private var scheme
  @Environment(\.dismiss) private var dismiss
  let request: ChmodRequest
  let submit: (UInt32) -> Void

  @State private var mode: UInt32 = 0o644
  @State private var octalText = "0644"

  private var parsedOctal: UInt32? {
    let trimmed = octalText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 4,
      let value = UInt32(trimmed, radix: 8), value <= 0o7777
    else { return nil }
    return value
  }

  private var symbolicPreview: String {
    let bits: [(UInt32, Character)] = [
      (0o400, "r"), (0o200, "w"), (0o100, "x"),
      (0o040, "r"), (0o020, "w"), (0o010, "x"),
      (0o004, "r"), (0o002, "w"), (0o001, "x"),
    ]
    return String(bits.map { (mode & $0.0) != 0 ? $0.1 : "-" })
  }

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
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
              .onChange(of: octalText) { _, value in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, trimmed.count <= 4,
                  let parsed = UInt32(trimmed, radix: 8), parsed <= 0o7777
                {
                  mode = parsed
                }
              }
              .accessibilityIdentifier("sftp.chmod.octalField")
            Text(verbatim: symbolicPreview)
              .font(.callout.monospaced())
              .foregroundStyle(.secondary)
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(palette.raised, in: RoundedRectangle(cornerRadius: 5))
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
          Copy("tunnels.quickPresets")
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
            .padding(14)
          }
          .background(.bar)
        }
      #endif
    }
    #if os(macOS)
      .frame(width: 420, height: 390)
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
  @State private var name = ""
  private var valid: Bool { (try? RemotePaths.child("/", name: name)) != nil }
  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      Copy(titleKey).font(.headline)
      TextField(preferences.text("sftp.name"), text: $name).textFieldStyle(.roundedBorder)
        .accessibilityIdentifier("sftp.nameField")
      HStack {
        Button(preferences.text("action.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button(preferences.text("action.save")) { submit(name) }.disabled(!valid).keyboardShortcut(
          .defaultAction)
      }
    }
    .padding(24).frame(idealWidth: 400).onAppear { name = initialName }
    .preferredColorScheme(preferences.appearance.colorScheme)
    .presentationDetents([.medium])
  }
}

private struct TransferList: View {
  @Environment(AppPreferences.self) private var preferences
  @Bindable var model: RemoteFilesModel
  var body: some View {
    VStack(spacing: 0) {
      if model.transfers.isEmpty {
        EmptyPanel(
          symbol: "arrow.up.arrow.down.circle", title: "sftp.noTransfers",
          detail: "sftp.transferDetail", compact: true)
      } else {
        HStack {
          Copy("sftp.transferLimit").font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button(preferences.text("sftp.clearFinished")) { model.clearFinishedTransfers() }.font(
            .caption)
        }.padding(.horizontal, 16).padding(.vertical, 8)
        List(model.transfers) { transfer in
          TransferRow(model: model, transfer: transfer).padding(.vertical, 5)
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
      }
    }
  }
}

private struct TransferRow: View {
  @Environment(AppPreferences.self) private var preferences
  let model: RemoteFilesModel
  let transfer: FileTransfer
  @State private var confirmOverwrite = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Image(systemName: transfer.direction == .upload ? "arrow.up.doc" : "arrow.down.doc")
          .accessibilityLabel(
            preferences.text(transfer.direction == .upload ? "action.upload" : "action.download"))
        Text(verbatim: transfer.name).lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 0)
        Copy(transfer.status.key).foregroundStyle(.secondary)
          .accessibilityIdentifier("sftp.transfer.\(transfer.status.rawValue)")
        if transfer.status.isActive || transfer.status == .queued {
          IconButton(key: "action.cancel", symbol: "xmark.circle") { model.cancel(transfer) }
            .disabled(transfer.status == .cancelling || transfer.status == .finishing)
        } else if transfer.status == .failed || transfer.status == .cancelled {
          Button(preferences.text(transfer.canOverwrite ? "sftp.overwriteRetry" : "action.retry")) {
            if transfer.canOverwrite { confirmOverwrite = true } else { model.retry(transfer) }
          }.disabled(!model.isConnected)
        } else if let url = transfer.downloadedURL {
          SaveDownloadedFile(url: url)
        }
      }
      .font(.caption).buttonStyle(.borderless)
      if let progress = transfer.fractionCompleted {
        ProgressView(value: progress).progressViewStyle(.linear)
          .accessibilityLabel(transfer.name)
          .accessibilityIdentifier("sftp.transferProgress")
      } else if transfer.status.isActive || transfer.status == .queued {
        ProgressView().progressViewStyle(.linear)
          .accessibilityLabel(preferences.text(transfer.status.key))
      }
      HStack(spacing: 6) {
        Text(verbatim: byteCount(transfer.bytesTransferred))
        if let total = transfer.totalBytes {
          Text(verbatim: "/")
          Text(verbatim: byteCount(total))
        }
        if let rate = transfer.bytesPerSecond, rate.isFinite, rate > 0 {
          Text(verbatim: "·")
          Text(verbatim: "\(byteCount(UInt64(min(rate, Double(UInt64.max)))))/s")
        }
        if let remaining = transfer.estimatedRemainingSeconds, remaining.isFinite, remaining >= 1 {
          Text(verbatim: "·")
          Text(verbatim: etaString(remaining))
        }
        Spacer()
        if let fraction = transfer.fractionCompleted {
          Text(fraction, format: .percent.precision(.fractionLength(0)))
        }
      }
      .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
      if let error = transfer.errorKey {
        Copy(error).font(.caption).foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .confirmationDialog(
      preferences.text("sftp.overwriteTitle"), isPresented: $confirmOverwrite,
      titleVisibility: .visible
    ) {
      Button(preferences.text("sftp.overwrite"), role: .destructive) {
        model.retry(transfer, overwrite: true)
      }
    } message: {
      Text(verbatim: transfer.remotePath)
      Copy("sftp.overwriteDetail")
    }
  }

  private func byteCount(_ bytes: UInt64) -> String {
    Int64(clamping: bytes).formatted(.byteCount(style: .file).locale(preferences.language.locale))
  }

  private func etaString(_ seconds: TimeInterval) -> String {
    let formatter = DateComponentsFormatter()
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = preferences.language.locale
    formatter.calendar = calendar
    formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
    formatter.maximumUnitCount = 2
    formatter.unitsStyle = .abbreviated
    return formatter.string(from: seconds) ?? ""
  }
}
