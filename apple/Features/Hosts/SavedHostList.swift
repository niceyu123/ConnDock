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

      return GeometryReader { viewport in
        ScrollView {
          VStack(spacing: 0) {
            if !visibleGroups.isEmpty || !rows.isEmpty {
              LazyVStack(alignment: .leading, spacing: 2) {
                if !favorites.isEmpty {
                  disclosureRow(
                    title: preferences.text("hosts.favorites"), symbol: "star",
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
      disclosureRow(title: group.name, symbol: "folder", expanded: expanded) {
        if expanded {
          collapsedGroupIDs.insert(group.id)
        } else {
          collapsedGroupIDs.remove(group.id)
        }
      }
      .accessibilityIdentifier("sidebarGroup.\(group.id.uuidString)")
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
      title: String, symbol: String, expanded: Bool, action: @escaping () -> Void
    ) -> some View {
      Button(action: action) {
        HStack(spacing: 6) {
          Image(systemName: expanded ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .frame(width: 10)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
          Image(systemName: symbol)
            .font(.system(size: 14))
            .frame(width: 16)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
          Text(verbatim: title)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .frame(height: 27)
      }
      .buttonStyle(SidebarButtonStyle())
      .accessibilityValue(preferences.text(expanded ? "groups.expanded" : "groups.collapsed"))
    }

    private func treeHost(_ host: StoredHost, indented: Bool, inFavorites: Bool = false)
      -> some View
    {
      row(host, identifier: inFavorites ? "favoriteHost" : "savedHost")
        .buttonStyle(SidebarButtonStyle(selected: workspace.selectedHostID == host.id))
        .accessibilityAddTraits(workspace.selectedHostID == host.id ? .isSelected : [])
        .contextMenu { actions(host) }
        .padding(.leading, indented ? 18 : 0)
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
      HStack(spacing: 10) {
        Image(systemName: "server.rack")
          #if os(macOS)
            .font(.system(size: 14))
            .foregroundStyle(.secondary)
          #endif
          .frame(width: 20)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: host.title).font(.body.weight(.medium)).lineLimit(1)
          Text(verbatim: "\(host.username)@\(host.hostname):\(host.port)")
            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        Spacer(minLength: 4)
        if workspace.openingHostID == host.id {
          ProgressView().controlSize(.small)
        } else if workspace.isConnected(host) {
          Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.green)
            .accessibilityLabel(preferences.text("ssh.state.connected"))
        }
        if host.favorite {
          Image(systemName: "star.fill")
            #if os(macOS)
              .font(.system(size: 14))
            #else
              .font(.caption)
            #endif
            .foregroundStyle(.orange)
            .accessibilityLabel(preferences.text("hosts.favorite"))
        }
      }
      .foregroundStyle(.primary)
      #if os(macOS)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
      #else
        .padding(.vertical, 6)
      #endif
      .frame(minHeight: 34)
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
