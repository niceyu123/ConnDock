import SwiftUI

#if os(macOS)
  import SwiftData
  import UniformTypeIdentifiers

  private struct SavedHostDrag: Codable, Transferable {
    let id: UUID
    var group: Bool = false

    static var transferRepresentation: some TransferRepresentation {
      CodableRepresentation(
        contentType: UTType(exportedAs: "com.ruohai.conndock.saved-host", conformingTo: .data)
      )
      .visibility(.ownProcess)
    }
  }

  private struct HostDropHighlight: ViewModifier {
    @Environment(\.workspacePalette) private var palette
    let targeted: Bool

    func body(content: Content) -> some View {
      let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
      content
        .background(targeted ? palette.selection : .clear, in: shape)
        .overlay {
          shape.strokeBorder(targeted ? palette.accentForeground : .clear, lineWidth: 1.5)
            .allowsHitTesting(false)
        }
        .animation(WorkspaceMotion.hover, value: targeted)
        .contentShape(Rectangle())
    }
  }
#endif

struct SavedHostList: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.workspacePalette) private var palette
  #if os(macOS)
    let requestGroupDeletion: (UUID) -> Void
    @State private var dropTargetedGroupID: UUID?
    @State private var dropTargetedUngrouped = false
    @State private var searchCollapsed = Set<UUID>()
  #else
    let filter: HostFilter
    var groupID: UUID?
  #endif
  @State private var deletingID: UUID?

  private var hosts: [StoredHost] {
    #if os(macOS)
      let filter = workspace.hostFilter
      guard let library = workspace.library else { return [] }
      var matches = library.matching(
        search: workspace.search, favoritesOnly: filter == .favorites, recentOnly: filter == .recent
      )
      if !workspace.search.isEmpty || filter == .favorites {
        let found = Set(matches.map(\.id))
        for gateway in library.hosts
        where !found.contains(gateway.id)
          && (filter != .recent || gateway.lastConnectedAt != nil)
        {
          guard
            workspace.assetRows(for: gateway, search: workspace.search).contains(where: {
              filter != .favorites || $0.favorite == true
            })
          else {
            continue
          }
          matches.append(gateway)
        }
      }
      guard let environment = workspace.hostEnvironmentFilter else { return matches }
      return matches.filter {
        workspace.library?.connectionOptions(for: $0.id).environmentBadge == environment
      }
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
          sidebarTree.onChange(of: workspace.search) { _, _ in searchCollapsed.removeAll() }
            .onChange(of: workspace.hostFilter) { _, _ in searchCollapsed.removeAll() }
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
      let matches = hosts
      let connectedIDs = workspace.connectedHostIDs(in: matches)
      let rows =
        workspace.hostFilter == .connected
        ? matches.filter { connectedIDs.contains($0.id) } : matches
      let searching = !workspace.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      let filtered =
        searching || workspace.hostFilter != .all || workspace.hostEnvironmentFilter != nil
      let visibleGroups =
        filtered ? [] : AppPreferences.ordered(groups, by: preferences.groupOrder, id: \.id)
      let groupNames = Dictionary(
        groups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
      let validGroupIDs = Set(groupNames.keys)
      let rowsByGroup: [UUID?: [StoredHost]] =
        filtered
        ? [:]
        : Dictionary(grouping: rows) { host in
          guard let id = host.groupID, validGroupIDs.contains(id) else { return nil }
          return id
        }
      let ungrouped = rowsByGroup[nil] ?? []
      let favorites =
        filtered
        ? []
        : AppPreferences.ordered(rows.filter(\.favorite), by: preferences.favoriteOrder, id: \.id)
      let favoriteIDs = favorites.map(\.id)

      return GeometryReader { viewport in
        ScrollView {
          VStack(spacing: 0) {
            if !filtered || !rows.isEmpty {
              LazyVStack(alignment: .leading, spacing: 2) {
                if !filtered {
                  HStack(spacing: 4) {
                    Copy("hosts.groups")
                      .font(.system(size: 11, weight: .semibold))
                      .foregroundStyle(.secondary)
                    Spacer()
                    let allCollapsed =
                      validGroupIDs.isSubset(of: workspace.collapsedGroupIDs)
                      && (favorites.isEmpty || !workspace.favoritesExpanded)
                    IconButton(
                      key: allCollapsed ? "groups.expandAll" : "groups.collapseAll",
                      symbol: allCollapsed ? "chevron.down" : "chevron.up", macSize: 24
                    ) {
                      workspace.collapsedGroupIDs = allCollapsed ? [] : validGroupIDs
                      workspace.favoritesExpanded = allCollapsed
                    }
                    .disabled(groups.isEmpty && favorites.isEmpty)
                  }
                  .font(.system(size: 11, weight: .medium))
                  .buttonStyle(SidebarButtonStyle())
                  .padding(.leading, 6)
                }
                if !filtered && !favorites.isEmpty {
                  disclosureRow(
                    title: preferences.text("hosts.favorites"), symbol: "star.fill",
                    symbolColor: palette.warning, count: favorites.count,
                    expanded: workspace.favoritesExpanded,
                    online: !connectedIDs.isDisjoint(with: favoriteIDs)
                  ) { workspace.favoritesExpanded.toggle() }
                  .accessibilityIdentifier("sidebarFavorites")
                  if workspace.favoritesExpanded {
                    // Favorites and regular rows share this lazy stack. Keep their IDs distinct.
                    ForEach(favorites, id: \.persistentModelID) { host in
                      treeHost(
                        host, connected: connectedIDs.contains(host.id), indented: true,
                        inFavorites: true
                      )
                      .dropDestination(for: SavedHostDrag.self) { items, _ in
                        guard let item = items.first, !item.group, favoriteIDs.contains(item.id),
                          item.id != host.id
                        else { return false }
                        preferences.favoriteOrder = AppPreferences.moving(
                          item.id, to: host.id, in: favoriteIDs)
                        return true
                      }
                    }
                  }
                }

                ForEach(visibleGroups, id: \.persistentModelID) { group in
                  groupNode(group, hosts: rowsByGroup[group.id] ?? [], connectedIDs: connectedIDs)
                }

                if !filtered && !groups.isEmpty {
                  HStack {
                    SymbolLabel(key: "hosts.ungrouped", symbol: "tray")
                    Spacer()
                    Text(ungrouped.count, format: .number).monospacedDigit()
                  }
                  .font(.system(size: 11.5, weight: .medium))
                  .foregroundStyle(.secondary)
                  .opacity(ungrouped.isEmpty && !dropTargetedUngrouped ? 0.58 : 1)
                  .padding(.horizontal, 6).frame(height: 26)
                  .modifier(HostDropHighlight(targeted: dropTargetedUngrouped))
                  .accessibilityIdentifier("sidebarUngrouped")
                  .dropDestination(for: SavedHostDrag.self) { items, _ in
                    moveHosts(items.filter { !$0.group }.map(\.id), toGroup: nil)
                  } isTargeted: { targeted in
                    dropTargetedUngrouped = targeted
                  }
                }
                ForEach(filtered ? rows : ungrouped) { host in
                  treeHost(
                    host, connected: connectedIDs.contains(host.id), indented: false,
                    groupName: filtered ? host.groupID.flatMap { groupNames[$0] } : nil
                  )
                  .transition(.opacity)
                }
              }
              .animation(WorkspaceMotion.disclosure, value: workspace.collapsedGroupIDs)
              .animation(WorkspaceMotion.disclosure, value: workspace.favoritesExpanded)
            }

            if rows.isEmpty
              && (filtered || workspace.selectedSession != nil
                || workspace.selectedTab?.isMonitor == true || workspace.selectedSplit != nil)
            {
              VStack(spacing: 6) {
                EmptyStateSymbol(symbol: filtered ? "magnifyingglass" : "server.rack", size: 18)
                Copy(filtered ? "hosts.noResults" : "hosts.emptyList")
                  .font(.caption)
                  .accessibilityIdentifier("sidebarEmptyState")
              }
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity)
              .frame(
                minHeight: max(
                  58, viewport.size.height - CGFloat(visibleGroups.count) * 29 - (filtered ? 8 : 34)
                )
              )
              .allowsHitTesting(false)
              .transition(.opacity)
            }
          }
          .padding(.horizontal, 8)
          .padding(.bottom, 8)
          .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .top)
          .animation(WorkspaceMotion.hover, value: rows.isEmpty)
          .background {
            Rectangle()
              .fill(.clear)
              .contentShape(Rectangle())
              .contextMenu { SidebarCreationActions() }
          }
        }
        .accessibilityIdentifier("savedHostList")
      }
      .safeAreaInset(edge: .top, spacing: 0) {
        if filtered {
          HStack(spacing: 6) {
            if let badge = workspace.hostEnvironmentFilter {
              HostEnvironmentLabel(badge: badge, compact: true)
            }
            HStack(spacing: 4) {
              Copy(workspace.hostFilter.key).lineLimit(1)
              Text(rows.count, format: .number).monospacedDigit()
                .contentTransition(.numericText(value: Double(rows.count)))
                .animation(WorkspaceMotion.number, value: rows.count)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
              RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 0.75)
                .allowsHitTesting(false)
            }
            Spacer(minLength: 4)
            Button(preferences.text("hosts.resetFilter")) {
              workspace.search = ""
              workspace.hostFilter = .all
              workspace.hostEnvironmentFilter = nil
            }
            .buttonStyle(.link)
            .fixedSize()
            .accessibilityIdentifier("sidebarResetFilter")
          }
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 10)
          .padding(.bottom, 6)
        }
      }
    }

    @ViewBuilder private func groupNode(
      _ group: StoredHostGroup, hosts: [StoredHost], connectedIDs: Set<UUID>
    ) -> some View {
      let expanded = !workspace.collapsedGroupIDs.contains(group.id)
      disclosureRow(
        title: group.name, symbol: expanded && !hosts.isEmpty ? "folder.fill" : "folder",
        count: hosts.count, expanded: expanded,
        online: hosts.contains { connectedIDs.contains($0.id) }
      ) {
        if expanded {
          workspace.collapsedGroupIDs.insert(group.id)
        } else {
          workspace.collapsedGroupIDs.remove(group.id)
        }
      }
      .accessibilityIdentifier("sidebarGroup.\(group.id.uuidString)")
      .modifier(HostDropHighlight(targeted: dropTargetedGroupID == group.id))
      .draggable(SavedHostDrag(id: group.id, group: true))
      .dropDestination(for: SavedHostDrag.self) { items, _ in
        if let item = items.first, item.group {
          let ids = AppPreferences.ordered(
            workspace.library?.groups ?? [], by: preferences.groupOrder, id: \.id
          ).map(\.id)
          guard item.id != group.id, ids.contains(item.id) else { return false }
          preferences.groupOrder = AppPreferences.moving(item.id, to: group.id, in: ids)
          return true
        }
        return moveHosts(items.filter { !$0.group }.map(\.id), toGroup: group.id)
      } isTargeted: { targeted in
        if targeted {
          dropTargetedGroupID = group.id
        } else if dropTargetedGroupID == group.id {
          dropTargetedGroupID = nil
        }
      }
      .contextMenu {
        Button(preferences.text("group.newConnection")) {
          workspace.newHostGroupID = group.id
          workspace.collapsedGroupIDs.remove(group.id)
          workspace.showNewHost = true
        }
        Button(preferences.text("group.rename")) { workspace.requestGroupEditor(group.id) }
        Button(preferences.text("action.delete"), role: .destructive) {
          requestGroupDeletion(group.id)
        }
      }

      if expanded {
        ForEach(hosts) { host in
          treeHost(host, connected: connectedIDs.contains(host.id), indented: true)
            .transition(.opacity)
        }
      }
    }

    private func disclosureRow(
      title: String, symbol: String, symbolColor: Color = .secondary, count: Int, expanded: Bool,
      online: Bool = false,
      action: @escaping () -> Void
    ) -> some View {
      return Button(action: action) {
        HStack(spacing: 6) {
          Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .frame(width: 10)
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
          Image(systemName: symbol)
            .font(.system(size: 12))
            .frame(width: 15)
            .foregroundStyle(symbolColor)
            .accessibilityHidden(true)
          Text(verbatim: title)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
          Spacer(minLength: 4)
          if !expanded && online {
            Circle().fill(palette.success).frame(width: 6, height: 6)
          }
          Text(count, format: .number)
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 5))
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
        .contentShape(Rectangle())
      }
      .buttonStyle(SidebarButtonStyle())
      .help(Text(verbatim: title))
      .accessibilityLabel(title)
      .accessibilityHint(!expanded && online ? preferences.text("ssh.state.connected") : "")
      .accessibilityValue(
        "\(preferences.text(expanded ? "groups.expanded" : "groups.collapsed")) · \(count)")
    }

    private func treeHost(
      _ host: StoredHost, connected: Bool, indented: Bool, inFavorites: Bool = false,
      groupName: String? = nil
    ) -> some View {
      let prefix = inFavorites ? "favoriteHost" : "savedHost"
      let inCollapsedGroup = host.groupID.map { workspace.collapsedGroupIDs.contains($0) } ?? false
      let preferStar =
        (workspace.selectedAsset == nil || inCollapsedGroup) && host.favorite
        && workspace.favoritesExpanded
        && (workspace.favoriteSelection == host.id || inCollapsedGroup)
        && workspace.hostFilter == .all && workspace.hostEnvironmentFilter == nil
        && workspace.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      let showAssets =
        !inFavorites && workspace.library?.connectionOptions(for: host.id).bastionMode == true
        && QuickConnectSpec.assetParts(host.username) == nil
      let searching = !workspace.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      let autoExpand =
        searching || workspace.hostFilter == .favorites || workspace.hostFilter == .connected
        || workspace.hostFilter == .recent
      let expanded =
        showAssets
        && (autoExpand
          ? !searchCollapsed.contains(host.id) : workspace.expandedGateways.contains(host.id))
      let children = expanded ? workspace.sidebarAssets(for: host) : []
      let activeChild =
        expanded
        && workspace.selectedAsset.map { active in children.contains(where: { $0.matches(active) })
        } == true
      let isSelected =
        workspace.selectedHostID == host.id && preferStar == inFavorites && !activeChild
      return VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 0) {
          if showAssets {
            Button {
              if autoExpand {
                if expanded {
                  searchCollapsed.insert(host.id)
                } else {
                  searchCollapsed.remove(host.id)
                }
              } else if expanded {
                workspace.cancelMenu(host.id)
                workspace.expandedGateways.remove(host.id)
              } else {
                workspace.expandedGateways.insert(host.id)
                workspace.refreshMenuIfNeeded(for: host, onExpansion: true)
              }
            } label: {
              Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                .rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 18, height: 28)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.secondary)
              .accessibilityLabel(preferences.text("jms.assets"))
              .accessibilityValue(preferences.text(expanded ? "jms.expanded" : "jms.collapsed"))
              .accessibilityIdentifier("jms.expand")

          }
          DesktopHostRowContainer(
            connected: connected,
            connecting: workspace.openingHostID == host.id,
            selected: isSelected,
            disabled: workspace.openingHostID != nil || workspace.library?.isBusy == true
          ) {
            row(
              host, identifier: prefix, connected: connected, groupName: groupName,
              selected: isSelected
            )
            .buttonStyle(SidebarButtonStyle(selected: isSelected))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .contextMenu { actions(host) }
          } onQuickConnect: {
            let openNewTab = workspace.isConnected(host)
            Task { await workspace.connectSavedHost(host.id, newTab: openNewTab) }
          }
          .draggable(SavedHostDrag(id: host.id))
        }
        if expanded {
          JumpAssetTree(host: host, items: children)
            .padding(.leading, 18)
        }
      }
      .padding(.leading, indented ? 14 : 0)
    }

    private func moveHosts(_ ids: [UUID], toGroup groupID: UUID?) -> Bool {
      var moved = false
      for hostID in ids {
        do {
          guard let library = workspace.library else { throw HostLibraryError.unavailable }
          try withAnimation(WorkspaceMotion.reorder) {
            try library.moveHost(hostID, toGroup: groupID)
          }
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

  private func hostText(_ value: String) -> Text {
    #if os(macOS)
      Text.highlighted(value, query: workspace.search, palette: palette)
    #else
      Text(verbatim: value)
    #endif
  }

  private func row(
    _ host: StoredHost, identifier: String = "savedHost", connected: Bool? = nil,
    groupName: String? = nil, selected: Bool = false
  ) -> some View {
    let isConnected = connected ?? workspace.isConnected(host)
    let endpoint = "\(host.username)@\(host.hostname):\(host.port)"
    #if os(macOS)
      let showEndpoint =
        !preferences.compactHostRows || !workspace.search.isEmpty
        || workspace.library?.duplicateTitles.contains(host.title.lowercased()) == true
    #else
      let showEndpoint = true
    #endif
    return Button {
      workspace.selectedHostID = host.id
      workspace.selectedAsset = nil
      #if os(macOS)
        workspace.favoriteSelection = identifier == "favoriteHost" ? host.id : nil
      #endif
      #if os(iOS)
        Task { await workspace.connectSavedHost(host.id) }
      #endif
    } label: {
      HStack(spacing: 8) {
        #if os(macOS)
          HostGlyph(title: host.title, options: workspace.library?.connectionOptions(for: host.id))
        #else
          Image(systemName: "server.rack").frame(width: 18).accessibilityHidden(true)
        #endif
        VStack(alignment: .leading, spacing: 1.5) {
          HStack(spacing: 5) {
            hostText(host.title)
              #if os(macOS)
                .font(.system(size: 13, weight: .medium))
                .truncationMode(.middle)
              #else
                .font(.body.weight(.medium))
              #endif
              .lineLimit(1)
            #if os(macOS)
              if let options = workspace.library?.connectionOptions(for: host.id) {
                if let env = options.environmentBadge {
                  HostEnvironmentLabel(badge: env, compact: true).layoutPriority(1)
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
          if showEndpoint {
            hostText(endpoint)
              #if os(macOS)
                .font(.system(size: 11, design: .monospaced))
              #else
                .font(.caption)
              #endif
              .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
          }
          #if os(macOS)
            if workspace.hostFilter == .recent, let date = host.lastConnectedAt {
              Label {
                Text(date, style: .relative)
              } icon: {
                Image(systemName: "clock")
              }
              .font(.caption).foregroundStyle(.secondary).lineLimit(1)
              .help(
                Text(
                  date,
                  format: .dateTime.year().month().day().hour().minute().locale(
                    preferences.language.locale)))
            }
            if let groupName {
              Label {
                hostText(groupName)
              } icon: {
                Image(systemName: "folder")
              }
              .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            let tags = workspace.library?.tags(for: host.id) ?? []
            if (!preferences.compactHostRows || !workspace.search.isEmpty) && !tags.isEmpty {
              HStack(spacing: 4) {
                ForEach(Array(tags.prefix(3)), id: \.self) { tag in
                  hostText(tag)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(
                      palette.raised,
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
        } else if isConnected {
          Circle().fill(palette.success).frame(width: 6, height: 6)
            .accessibilityLabel(preferences.text("ssh.state.connected"))
        }
        if host.favorite {
          Image(systemName: "star.fill")
            #if os(macOS)
              .font(.system(size: 11))
              .transition(.scale(scale: 0.75).combined(with: .opacity))
            #else
              .font(.caption)
            #endif
            .foregroundStyle(palette.warning)
            .accessibilityLabel(preferences.text("hosts.favorite"))
        }
      }
      .foregroundStyle(.primary)
      #if os(macOS)
        .animation(WorkspaceMotion.selection, value: host.favorite)
        .animation(WorkspaceMotion.selection, value: isConnected)
        .padding(.horizontal, 7)
        .padding(.vertical, preferences.compactHostRows ? 1 : 4)
        .frame(minHeight: 32)
        .overlay(alignment: .leading) {
          if selected {
            Capsule().fill(palette.accentForeground)
            .frame(width: 2.5).padding(.vertical, 6).allowsHitTesting(false)
          }
        }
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
      .help(Text(verbatim: "\(host.title)\n\(endpoint)"))
      .accessibilityHint(Text(verbatim: endpoint))
      .simultaneousGesture(
        TapGesture(count: 2).onEnded { Task { await workspace.connectSavedHost(host.id) } })
    #endif
  }

  @ViewBuilder private func actions(_ host: StoredHost) -> some View {
    Button(preferences.text(workspace.isConnected(host) ? "hosts.switchSession" : "action.connect"))
    {
      Task { await workspace.connectSavedHost(host.id) }
    }
    Button(preferences.text("hosts.openNewTab")) {
      Task { await workspace.connectSavedHost(host.id, newTab: true) }
    }
    Button(preferences.text("hosts.testConnection")) {
      Task { await workspace.connectSavedHost(host.id, testOnly: true) }
    }
    Divider()
    #if os(macOS)
      if workspace.library?.connectionOptions(for: host.id).bastionMode == true,
        QuickConnectSpec.assetParts(host.username) == nil
      {
        Button(preferences.text("jms.assets")) { workspace.assetBrowser = .init(id: host.id) }
      }
    #endif
    Button(preferences.text("host.edit")) { workspace.requestEditHost(host.id) }
    Button(preferences.text(host.favorite ? "hosts.unfavorite" : "hosts.favorite")) {
      toggleFavorite(host)
    }
    #if os(macOS)
      if let groups = workspace.library?.groups, !groups.isEmpty {
        Menu(preferences.text("hosts.moveToGroup")) {
          Button(preferences.text("hosts.ungrouped")) {
            _ = moveHosts([host.id], toGroup: nil)
          }.disabled(host.groupID == nil)
          Divider()
          ForEach(groups) { group in
            Button {
              if moveHosts([host.id], toGroup: group.id) {
                workspace.collapsedGroupIDs.remove(group.id)
              }
            } label: {
              Label {
                Text(verbatim: group.name)
              } icon: {
                Image(systemName: host.groupID == group.id ? "checkmark" : "folder")
              }
            }
            .disabled(host.groupID == group.id)
          }
        }
      }
    #else
      if host.groupID != nil {
        Button(preferences.text("hosts.moveToUngrouped")) {
          do { try workspace.library?.moveHost(host.id, toGroup: nil) } catch {
            workspace.operationErrorKey =
              (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
          }
        }
      }
    #endif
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
    @Environment(\.workspacePalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let connected: Bool
    let connecting: Bool
    let selected: Bool
    let disabled: Bool
    @ViewBuilder let row: () -> Row
    let onQuickConnect: () -> Void
    @State private var hovered = false

    var body: some View {
      let backdrop = selected ? palette.selection : palette.sidebar
      row()
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .trailing) {
          if hovered && !connecting && !disabled {
            HStack(spacing: 0) {
              LinearGradient(
                colors: [backdrop.opacity(0), backdrop],
                startPoint: .leading,
                endPoint: .trailing
              )
              .frame(width: 18)
              .allowsHitTesting(false)
              Button(action: onQuickConnect) {
                Image(systemName: connected ? "plus.rectangle.on.rectangle" : "play.fill")
                  .font(.system(size: 9.5, weight: .semibold))
                  .foregroundStyle(palette.onPrimaryButton)
                  .frame(width: 23, height: 23)
                  .background(
                    palette.primaryButton, in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                  )
              }
              .buttonStyle(SidebarButtonStyle())
              .disabled(disabled)
              .accessibilityLabel(
                preferences.text(connected ? "hosts.openNewTab" : "action.connect")
              )
              .help(preferences.text(connected ? "hosts.openNewTab" : "action.connect"))
              .padding(.trailing, 5)
              .padding(.vertical, 3)
              .background(backdrop)
            }
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 4)))
          }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : WorkspaceMotion.hover, value: hovered)
    }
  }
#endif
