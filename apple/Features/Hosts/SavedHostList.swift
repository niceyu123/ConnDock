import SwiftUI

#if os(macOS)
  import SwiftData
#endif

struct SavedHostList: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  #if os(macOS)
    let requestGroupDeletion: (UUID) -> Void
    @State private var collapsedGroupIDs: Set<UUID> = []
    @State private var favoritesExpanded = true
    @State private var recentExpanded = true
    @State private var dropTargetedGroupID: UUID?
  #else
    let filter: HostFilter
    var groupID: UUID?
  #endif
  @State private var deletingID: UUID?

  private var hosts: [StoredHost] {
    #if os(macOS)
      workspace.library?.matching(search: workspace.search) ?? []
    #else
      let rows =
        workspace.library?.matching(
          search: workspace.search,
          favoritesOnly: filter == .favorites, recentOnly: filter == .recent) ?? []
      return groupID.map { id in rows.filter { $0.groupID == id } } ?? rows
    #endif
  }

  var body: some View {
    Group {
      if workspace.library == nil {
        VStack(spacing: 16) {
          EmptyPanel(
            symbol: "externaldrive.badge.exclamationmark", title: "storage.error.unavailable",
            detail: "storage.loadHint")
          Button(preferences.text("action.retry")) { workspace.loadLibrary() }
        }.padding()
      } else {
        #if os(macOS)
          sidebarTree
        #else
          mobileList
        #endif
      }
    }
    .overlay(alignment: .top) {
      if let refreshError = workspace.library?.refreshErrorKey {
        Button {
          do { try workspace.library?.refresh() } catch {
            workspace.operationErrorKey = refreshError
          }
        } label: {
          Copy(refreshError).font(.caption).padding(10)
        }.buttonStyle(.bordered).padding()
      }
    }
    .overlay(alignment: .bottom) {
      if workspace.library?.cleanupPending == true {
        Button {
          Task { await workspace.library?.retryCredentialCleanup() }
        } label: {
          Copy("host.cleanupPending").font(.caption).padding(10)
        }
        .buttonStyle(.bordered).padding()
      }
    }
    .confirmationDialog(
      preferences.text("hosts.deleteTitle"),
      isPresented: Binding(
        get: { deletingID != nil }, set: { if !$0 { deletingID = nil } }), titleVisibility: .visible
    ) {
      Button(preferences.text("action.delete"), role: .destructive) {
        guard let id = deletingID else { return }
        deletingID = nil
        Task {
          do {
            try await workspace.library?.deleteHost(id)
            if workspace.selectedHostID == id { workspace.selectedHostID = nil }
          } catch {
            workspace.operationErrorKey =
              (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
          }
        }
      }
    } message: {
      Copy("hosts.deleteDetail")
    }
  }

  #if os(macOS)
    private var sidebarTree: some View {
      let groups = workspace.library?.groups ?? []
      let rows = hosts
      let rowsByGroup = Dictionary(grouping: rows, by: \.groupID)
      let searching = !workspace.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      let visibleGroups = searching ? groups.filter { rowsByGroup[$0.id] != nil } : groups
      let validGroupIDs = Set(groups.map(\.id))
      let ungrouped = rows.filter { host in
        host.groupID.map { !validGroupIDs.contains($0) } ?? true
      }
      let favorites = rows.filter(\.favorite)
      let recentHosts =
        searching
        ? []
        : Array(
          rows.filter { $0.lastConnectedAt != nil }
            .sorted { ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast) }
            .prefix(5))

      return GeometryReader { viewport in
        ScrollView {
          VStack(spacing: 0) {
            if !visibleGroups.isEmpty || !rows.isEmpty {
              LazyVStack(alignment: .leading, spacing: 2) {
                if !favorites.isEmpty {
                  disclosureRow(
                    title: preferences.text("hosts.favorites"), symbol: "star.fill",
                    symbolColor: .orange, count: favorites.count,
                    expanded: favoritesExpanded
                  ) { favoritesExpanded.toggle() }
                  .accessibilityIdentifier("sidebarFavorites")
                  if favoritesExpanded {
                    // Favorites and regular rows share this lazy stack. Keep their IDs distinct.
                    ForEach(favorites, id: \.persistentModelID) { host in
                      treeHost(host, indented: true, inFavorites: true)
                    }
                  }
                }

                if !recentHosts.isEmpty {
                  disclosureRow(
                    title: preferences.text("hosts.recent"), symbol: "clock",
                    symbolColor: .secondary, count: recentHosts.count,
                    expanded: recentExpanded
                  ) { recentExpanded.toggle() }
                  .accessibilityIdentifier("sidebarRecent")
                  if recentExpanded {
                    ForEach(recentHosts, id: \.id) { host in
                      treeHost(host, indented: true, identifierPrefix: "recentHost")
                        .id("recent.\(host.id.uuidString)")
                    }
                  }
                }

                ForEach(visibleGroups, id: \.persistentModelID) { group in
                  groupNode(group, hosts: rowsByGroup[group.id] ?? [])
                }

                ForEach(ungrouped) { host in
                  treeHost(host, indented: false)
                }
              }
            }

            if rows.isEmpty {
              VStack(spacing: 6) {
                Image(systemName: searching ? "magnifyingglass" : "server.rack")
                  .font(.system(size: 16))
                  .accessibilityHidden(true)
                Copy(searching ? "hosts.noResults" : "hosts.emptyList")
                  .font(.caption)
                  .accessibilityIdentifier("sidebarEmptyState")
              }
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity)
              .frame(
                minHeight: max(58, viewport.size.height - CGFloat(visibleGroups.count) * 29 - 8)
              )
              .allowsHitTesting(false)
            }
          }
          .padding(.horizontal, 8)
          .padding(.bottom, 8)
          .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .top)
          .background {
            Rectangle()
              .fill(.clear)
              .contentShape(Rectangle())
              .contextMenu { SidebarCreationActions() }
          }
        }
        .accessibilityIdentifier("savedHostList")
      }
      .onChange(of: workspace.search) { _, _ in
        if searching {
          collapsedGroupIDs.removeAll()
          favoritesExpanded = true
        }
      }
    }

    @ViewBuilder private func groupNode(_ group: StoredHostGroup, hosts: [StoredHost]) -> some View
    {
      let expanded = !collapsedGroupIDs.contains(group.id)
      disclosureRow(
        title: group.name, symbol: "folder.fill",
        symbolColor: WorkspacePalette(scheme: scheme).accent.opacity(0.85),
        count: hosts.count, expanded: expanded
      ) {
        if expanded {
          collapsedGroupIDs.insert(group.id)
        } else {
          collapsedGroupIDs.remove(group.id)
        }
      }
      .accessibilityIdentifier("sidebarGroup.\(group.id.uuidString)")
      .overlay {
        if dropTargetedGroupID == group.id {
          RoundedRectangle(cornerRadius: 6)
            .strokeBorder(WorkspacePalette(scheme: scheme).accent, lineWidth: 1.5)
        }
      }
      .dropDestination(for: String.self) { items, _ in
        moveDroppedHosts(items, toGroup: group.id)
      } isTargeted: { targeted in
        if targeted {
          dropTargetedGroupID = group.id
        } else if dropTargetedGroupID == group.id {
          dropTargetedGroupID = nil
        }
      }
      .contextMenu {
        Button(preferences.text("group.rename")) { workspace.requestGroupEditor(group.id) }
        Button(preferences.text("action.delete"), role: .destructive) {
          requestGroupDeletion(group.id)
        }
      }

      if expanded {
        ForEach(hosts) { host in
          treeHost(host, indented: true)
        }
      }
    }

    private func disclosureRow(
      title: String, symbol: String, symbolColor: Color = .secondary, count: Int, expanded: Bool,
      action: @escaping () -> Void
    ) -> some View {
      let palette = WorkspacePalette(scheme: scheme)
      return Button(action: action) {
        HStack(spacing: 6) {
          Image(systemName: expanded ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .frame(width: 10)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
          Image(systemName: symbol)
            .font(.system(size: 12.5))
            .frame(width: 15)
            .foregroundStyle(symbolColor)
            .accessibilityHidden(true)
          Text(verbatim: title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
          Spacer(minLength: 4)
          Text(count, format: .number)
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(palette.raised.opacity(0.85), in: Capsule())
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 6)
        .frame(height: 26)
      }
      .buttonStyle(SidebarButtonStyle())
      .accessibilityLabel(title)
      .accessibilityValue(preferences.text(expanded ? "groups.expanded" : "groups.collapsed"))
    }

    private func treeHost(
      _ host: StoredHost, indented: Bool, inFavorites: Bool = false,
      identifierPrefix: String? = nil
    ) -> some View {
      let prefix = identifierPrefix ?? (inFavorites ? "favoriteHost" : "savedHost")
      return DesktopHostRowContainer(
        host: host,
        selected: workspace.selectedHostID == host.id,
        connected: workspace.isConnected(host),
        connecting: workspace.openingHostID == host.id,
        disabled: workspace.openingHostID != nil || workspace.library?.isBusy == true
      ) {
        row(host, identifier: prefix)
          .buttonStyle(SidebarButtonStyle(selected: workspace.selectedHostID == host.id))
          .accessibilityAddTraits(workspace.selectedHostID == host.id ? .isSelected : [])
          .contextMenu { actions(host) }
      } onQuickConnect: {
        let openNewTab = workspace.isConnected(host)
        Task { await workspace.connectSavedHost(host.id, newTab: openNewTab) }
      }
      .padding(.leading, indented ? 14 : 0)
      .draggable(host.id.uuidString)
    }

    private func moveDroppedHosts(_ items: [String], toGroup groupID: UUID?) -> Bool {
      var moved = false
      for raw in items {
        guard let hostID = UUID(uuidString: raw) else { continue }
        do {
          try workspace.library?.moveHost(hostID, toGroup: groupID)
          moved = true
        } catch {
          workspace.operationErrorKey =
            (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
        }
      }
      return moved
    }
  #endif

  #if os(iOS)
    @ViewBuilder private var mobileList: some View {
      let palette = WorkspacePalette(scheme: scheme)
      if hosts.isEmpty {
        EmptyPanel(
          symbol: workspace.search.isEmpty ? "server.rack" : "magnifyingglass",
          title: workspace.search.isEmpty ? "hosts.emptyList" : "hosts.noResults",
          detail: "hosts.emptyDetail"
        )
        .padding()
      } else {
        List {
          ForEach(hosts) { host in
            row(host)
              .listRowBackground(workspace.selectedHostID == host.id ? palette.selection : .clear)
              .contextMenu { actions(host) }
              #if os(iOS)
                .swipeActions {
                  Button(role: .destructive) {
                    deletingID = host.id
                  } label: {
                    SymbolLabel(key: "action.delete", symbol: "trash")
                  }
                  Button {
                    toggleFavorite(host)
                  } label: {
                    SymbolLabel(
                      key: host.favorite ? "hosts.unfavorite" : "hosts.favorite", symbol: "star")
                  }.tint(.orange)
                }
              #endif
          }
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .accessibilityIdentifier("savedHostList")
      }
    }
  #endif

  private func row(_ host: StoredHost, identifier: String = "savedHost") -> some View {
    Button {
      workspace.selectedHostID = host.id
      #if os(iOS)
        Task { await workspace.connectSavedHost(host.id) }
      #endif
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "server.rack")
          #if os(macOS)
            .font(.system(size: 13))
            .foregroundStyle(
              workspace.isConnected(host)
                ? Color.green
                : (workspace.selectedHostID == host.id
                  ? WorkspacePalette(scheme: scheme).accent : .secondary))
          #endif
          .frame(width: 18)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1.5) {
          HStack(spacing: 5) {
            Text(verbatim: host.title)
              #if os(macOS)
                .font(.system(size: 12.5, weight: .medium))
              #else
                .font(.body.weight(.medium))
              #endif
              .lineLimit(1)
            #if os(macOS)
              if let options = workspace.library?.connectionOptions(for: host.id) {
                if let env = options.environmentBadge {
                  Copy(env.shortKey)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(env.tintColor)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(env.tintColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                }
                if options.bastionMode {
                  Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .help(preferences.text("host.bastionMode"))
                }
              }
            #endif
          }
          Text(verbatim: "\(host.username)@\(host.hostname):\(host.port)")
            #if os(macOS)
              .font(.system(size: 10.5, design: .monospaced))
            #else
              .font(.caption)
            #endif
            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
          #if os(macOS)
            let tags = workspace.library?.tags(for: host.id) ?? []
            if !tags.isEmpty {
              HStack(spacing: 4) {
                ForEach(Array(tags.prefix(3)), id: \.self) { tag in
                  Text(verbatim: tag)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(
                      WorkspacePalette(scheme: scheme).raised,
                      in: RoundedRectangle(cornerRadius: 4))
                }
              }
              .padding(.top, 1)
            }
          #endif
        }
        Spacer(minLength: 4)
        if workspace.openingHostID == host.id {
          ProgressView().controlSize(.small)
        } else if workspace.isConnected(host) {
          Circle().fill(Color.green).frame(width: 6, height: 6)
            .accessibilityLabel(preferences.text("ssh.state.connected"))
        }
        if host.favorite {
          Image(systemName: "star.fill")
            #if os(macOS)
              .font(.system(size: 11))
            #else
              .font(.caption)
            #endif
            .foregroundStyle(.orange)
            .accessibilityLabel(preferences.text("hosts.favorite"))
        }
      }
      .foregroundStyle(.primary)
      #if os(macOS)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .frame(minHeight: 32)
      #else
        .padding(.vertical, 6)
        .frame(minHeight: 34)
      #endif
      .contentShape(Rectangle())
    }
    #if os(iOS)
      .buttonStyle(.plain)
    #endif
    .disabled(workspace.openingHostID != nil || workspace.library?.isBusy == true)
    .accessibilityIdentifier("\(identifier).\(host.id.uuidString)")
    #if os(macOS)
      .simultaneousGesture(
        TapGesture(count: 2).onEnded { Task { await workspace.connectSavedHost(host.id) } })
    #endif
  }

  @ViewBuilder private func actions(_ host: StoredHost) -> some View {
    Button(preferences.text("action.connect")) {
      Task { await workspace.connectSavedHost(host.id) }
    }
    Button(preferences.text("hosts.openNewTab")) {
      Task { await workspace.connectSavedHost(host.id, newTab: true) }
    }
    Button(preferences.text("hosts.testConnection")) {
      Task { await workspace.connectSavedHost(host.id, testOnly: true) }
    }
    Divider()
    Button(preferences.text("host.edit")) { workspace.requestEditHost(host.id) }
    Button(preferences.text(host.favorite ? "hosts.unfavorite" : "hosts.favorite")) {
      toggleFavorite(host)
    }
    if host.groupID != nil {
      Button(preferences.text("hosts.moveToUngrouped")) {
        do { try workspace.library?.moveHost(host.id, toGroup: nil) } catch {
          workspace.operationErrorKey =
            (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
        }
      }
    }
    Divider()
    Button(preferences.text("action.delete"), role: .destructive) { deletingID = host.id }
  }

  private func toggleFavorite(_ host: StoredHost) {
    do { try workspace.library?.toggleFavorite(host.id) } catch {
      workspace.operationErrorKey =
        (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
    }
  }
}

#if os(macOS)
  private struct DesktopHostRowContainer<Row: View>: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.colorScheme) private var scheme
    let host: StoredHost
    let selected: Bool
    let connected: Bool
    let connecting: Bool
    let disabled: Bool
    @ViewBuilder let row: () -> Row
    let onQuickConnect: () -> Void
    @State private var hovered = false

    var body: some View {
      let palette = WorkspacePalette(scheme: scheme)
      row()
        .overlay(alignment: .leading) {
          if selected {
            Capsule()
              .fill(palette.accent)
              .frame(width: 2.5, height: 18)
              .padding(.leading, 1)
          }
        }
        .overlay(alignment: .trailing) {
          if hovered && !connecting {
            Button(action: onQuickConnect) {
              Image(systemName: connected ? "plus.rectangle.on.rectangle" : "play.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(palette.onAccent)
                .frame(width: 20, height: 20)
                .background(palette.accent, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .help(preferences.text(connected ? "hosts.openNewTab" : "action.connect"))
            .padding(.trailing, 6)
            .transition(.opacity)
          }
        }
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
  }
#endif
