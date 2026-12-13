import SwiftUI

enum HostFilter: String, CaseIterable, Identifiable {
  case all, favorites, recent
  #if os(macOS)
    case connected
  #endif
  var id: String { rawValue }
  var key: String {
    switch self {
    case .all: "hosts.filterAll"
    case .favorites: "hosts.filterFavorites"
    case .recent: "hosts.filterRecent"
    #if os(macOS)
      case .connected: "ssh.state.connected"
    #endif
    }
  }
  var symbol: String {
    switch self {
    case .all: "server.rack"
    case .favorites: "star"
    case .recent: "clock"
    #if os(macOS)
      case .connected: "bolt.horizontal.circle"
    #endif
    }
  }
}

struct HostSidebar: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  #if os(iOS)
    @State private var filter: HostFilter = .all
    @State private var groupsExpanded = true
  #endif
  @State private var deletingGroupID: UUID?
  @FocusState private var searchFocused: Bool

  var body: some View {
    @Bindable var workspace = workspace
    let palette = WorkspacePalette(scheme: scheme)
    Group {
      #if os(macOS)
        desktopSidebar(search: $workspace.search, palette: palette)
      #else
        mobileSidebar(search: $workspace.search, palette: palette)
      #endif
    }
    .background(palette.sidebar)
    .confirmationDialog(
      preferences.text("group.deleteTitle"),
      isPresented: Binding(
        get: { deletingGroupID != nil }, set: { if !$0 { deletingGroupID = nil } }),
      titleVisibility: .visible
    ) {
      Button(preferences.text("action.delete"), role: .destructive) {
        guard let id = deletingGroupID else { return }
        do {
          try workspace.library?.deleteGroup(id)
          if workspace.selectedGroupID == id { workspace.selectedGroupID = nil }
        } catch {
          workspace.operationErrorKey =
            (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
        }
        deletingGroupID = nil
      }
    } message: {
      Copy("group.deleteDetail")
    }
    #if os(macOS)
      .onDisappear { workspace.searchFocused = false }
    #else
      .onChange(of: workspace.searchFocused) { _, value in searchFocused = value }
    #endif
    .onChange(of: searchFocused) { _, value in workspace.searchFocused = value }
  }

  #if os(macOS)
    private func desktopSidebar(search: Binding<String>, palette: WorkspacePalette) -> some View {
      VStack(spacing: 0) {
        VStack(spacing: 6) {
          HStack(spacing: 5) {
            Button {
              workspace.showNewHost = true
            } label: {
              HStack(spacing: 7) {
                Image(systemName: "plus")
                  .font(.system(size: 12, weight: .semibold))
                Copy("action.newHost")
                  .font(.system(size: 12.5, weight: .medium))
                Spacer(minLength: 0)
              }
              .foregroundStyle(.primary)
              .padding(.horizontal, 10)
              .frame(maxWidth: .infinity, minHeight: 31, maxHeight: 31)
              .background(palette.raised, in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(SidebarButtonStyle())
            .accessibilityIdentifier("sidebarQuickNewHost")

            Menu {
              SidebarCreationActions(showShortcut: true)
            } label: {
              Image(systemName: "folder.badge.plus")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 31, height: 31)
                .modifier(SidebarHighlight())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(preferences.text("hosts.sidebarAdd"))
            .help(preferences.text("hosts.sidebarAdd"))
            .accessibilityIdentifier("sidebarCreateMenu")
          }

          HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
            TextField(preferences.text("hosts.sidebarSearch"), text: search)
              .textFieldStyle(.plain)
              .font(.system(size: 12))
              .focused($searchFocused)
              .help(preferences.text("hosts.searchHelp"))
              .accessibilityIdentifier("hostSearch")
              .onExitCommand {
                if !workspace.search.isEmpty {
                  workspace.search = ""
                } else {
                  searchFocused = false
                  workspace.activateTerminal(workspace.selection)
                }
              }
              .task(id: workspace.searchFocused) {
                guard workspace.searchFocused else { return }
                // The search shortcut can insert this field by reopening the sidebar.
                await Task.yield()
                guard !Task.isCancelled else { return }
                searchFocused = true
              }
            if !search.wrappedValue.isEmpty {
              Button {
                search.wrappedValue = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.system(size: 11))
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
              .accessibilityLabel(preferences.text("hosts.clearSearch"))
            } else {
              ShortcutHint(keys: "⌘K")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
          }
          .modifier(WorkspaceSearchField(focused: searchFocused))
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 8)

        HStack(spacing: 4) {
          ForEach(HostFilter.allCases) { filter in
            let active = workspace.hostFilter == filter
            Button {
              workspace.hostFilter = filter
            } label: {
              Image(systemName: filter.symbol)
                .font(.system(size: 12, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? palette.accentForeground : Color.secondary)
                .frame(maxWidth: .infinity, minHeight: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(SidebarButtonStyle(selected: active))
            .accessibilityLabel(preferences.text(filter.key))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("hosts.filter.\(filter.rawValue)")
            .help(preferences.text(filter.key))
          }
          Menu {
            Picker(
              preferences.text("host.environment"),
              selection: Binding(
                get: { workspace.hostEnvironmentFilter },
                set: { workspace.hostEnvironmentFilter = $0 }
              )
            ) {
              Copy("hosts.allEnvironments").tag(HostEnvironmentBadge?.none)
              ForEach(HostEnvironmentBadge.allCases) { badge in
                Copy(badge.titleKey).tag(Optional(badge))
              }
            }.pickerStyle(.inline)
            Divider()
            Toggle(
              preferences.text("hosts.compactRows"),
              isOn: Binding(
                get: { preferences.compactHostRows }, set: { preferences.compactHostRows = $0 }
              ))
          } label: {
            Image(
              systemName: workspace.hostEnvironmentFilter == nil
                ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
            )
            .foregroundStyle(
              workspace.hostEnvironmentFilter?.tintColor(in: scheme) ?? Color.secondary
            )
            .frame(width: 26, height: 26)
            .modifier(SidebarHighlight())
          }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .help(preferences.text("hosts.listOptions"))
          .accessibilityLabel(preferences.text("hosts.listOptions"))
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)

        SavedHostList(requestGroupDeletion: { deletingGroupID = $0 })
          .frame(maxHeight: .infinity)

        HStack(spacing: 6) {
          SettingsLink {
            HStack(spacing: 7) {
              Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .medium))
              Copy("settings.title")
                .font(.system(size: 12.5, weight: .medium))
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
          }
          .accessibilityLabel(preferences.text("settings.title"))
          .help(preferences.text("settings.title"))
          .accessibilityIdentifier("openSettings")

          Spacer(minLength: 0)
          Button {
            workspace.showQuickConnect = true
          } label: {
            HStack(spacing: 4) {
              Image(systemName: "bolt.horizontal")
              Text(verbatim: "⌘P").font(.caption.monospaced())
            }
            .padding(.horizontal, 6)
            .frame(height: 28)
          }
          .accessibilityLabel(preferences.text("quickConnect.title"))
          .help(preferences.text("quickConnect.title"))
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.secondary)
        .buttonStyle(SidebarButtonStyle())
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(SSHConfigImportButton(hiddenHost: true))
      }
    }
  #else
    private func mobileSidebar(search: Binding<String>, palette: WorkspacePalette) -> some View {
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 8) {
          BrandIcon()
          Copy("hosts.localWorkspace").font(.subheadline.weight(.semibold))
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)

        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
          TextField(preferences.text("hosts.search"), text: search)
            .textFieldStyle(.plain)
            .focused($searchFocused)
            .accessibilityIdentifier("hostSearch")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 10)
        .padding(.bottom, 8)

        HStack(spacing: 2) {
          ForEach(HostFilter.allCases) { item in
            Button {
              withAnimation(.easeInOut(duration: 0.15)) {
                filter = item
                workspace.selectedGroupID = nil
              }
            } label: {
              HStack(spacing: 3) {
                if item == .favorites {
                  Image(systemName: "star.fill").font(.system(size: 8)).accessibilityHidden(true)
                } else if item == .recent {
                  Image(systemName: "clock").font(.system(size: 8)).accessibilityHidden(true)
                }
                Copy(item.key)
                  .font(.system(size: 11, weight: filter == item ? .medium : .regular))
                  .lineLimit(1)
              }
              .frame(maxWidth: .infinity)
              .padding(.vertical, 4)
              .background(
                filter == item ? palette.panel : Color.clear,
                in: RoundedRectangle(cornerRadius: 5)
              )
              .foregroundStyle(filter == item ? palette.accent : .secondary)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(filter == item ? .isSelected : [])
            .accessibilityIdentifier("filter.\(item.rawValue)")
          }
        }
        .padding(2)
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 10)
        .padding(.bottom, 8)

        Divider().padding(.horizontal, 10).padding(.bottom, 8)
        VStack(spacing: 6) {
          HStack {
            Button {
              groupsExpanded.toggle()
            } label: {
              HStack(spacing: 6) {
                Image(systemName: groupsExpanded ? "chevron.down" : "chevron.right")
                  .font(.caption2).accessibilityHidden(true)
                SymbolLabel(key: "hosts.groups", symbol: "folder")
              }
              .font(.subheadline.weight(.medium))
              .frame(minHeight: 20)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("hostGroupsDisclosure")
            .accessibilityValue(
              preferences.text(groupsExpanded ? "groups.expanded" : "groups.collapsed"))
            Spacer()
            IconButton(key: "group.new", symbol: "plus") { workspace.requestGroupEditor() }
              .buttonStyle(.plain)
              .accessibilityIdentifier("newHostGroup")
          }
          if groupsExpanded {
            ScrollView {
              VStack(alignment: .leading, spacing: 3) {
                if workspace.library?.groups.isEmpty != false {
                  Copy("hosts.noGroups").font(.caption).foregroundStyle(.secondary).padding(
                    .vertical, 6)
                }
                ForEach(workspace.library?.groups ?? []) { group in
                  Button {
                    filter = .all
                    workspace.selectedGroupID = group.id
                  } label: {
                    HStack {
                      Image(systemName: "folder").accessibilityHidden(true)
                      Text(verbatim: group.name).lineLimit(1)
                      Spacer()
                      Text(
                        workspace.library?.hosts.filter { $0.groupID == group.id }.count ?? 0,
                        format: .number
                      )
                      .font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 5)
                  }
                  .buttonStyle(.plain)
                  .foregroundStyle(
                    workspace.selectedGroupID == group.id ? palette.accent : .primary
                  )
                  .contextMenu {
                    Button(preferences.text("group.rename")) {
                      workspace.requestGroupEditor(group.id)
                    }
                    Button(preferences.text("action.delete"), role: .destructive) {
                      deletingGroupID = group.id
                    }
                  }
                }
              }
            }.frame(height: min(140, max(40, CGFloat(workspace.library?.groups.count ?? 0) * 28)))
          }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        Divider()
        SavedHostList(filter: filter, groupID: workspace.selectedGroupID)
          .frame(maxHeight: .infinity)

        HStack(spacing: 6) {
          newConnectionButton
          SSHConfigImportButton(iconOnly: true)
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
      }
    }

    private var newConnectionButton: some View {
      Button {
        workspace.showNewHost = true
      } label: {
        HStack(spacing: 4) {
          Image(systemName: "plus")
            .font(.caption.weight(.semibold))
            .accessibilityHidden(true)
          Copy("action.newHost")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
      }
      .buttonStyle(.bordered)
      .accessibilityIdentifier("sidebarNewHost")
    }

  #endif
}

#if os(macOS)
  struct SidebarCreationActions: View {
    @Environment(WorkspaceState.self) private var workspace
    var showShortcut = false

    var body: some View {
      Button {
        workspace.showNewHost = true
      } label: {
        Copy("action.newHost")
      }
      .keyboardShortcut(showShortcut ? KeyboardShortcut("n") : nil)
      .accessibilityIdentifier("sidebarNewHost")

      Button {
        workspace.requestGroupEditor()
      } label: {
        Copy("group.new")
      }
      .accessibilityIdentifier("newHostGroup")

      Divider()

      Button {
        workspace.showSSHConfigImport = true
      } label: {
        Copy("sshConfig.import")
      }
      .disabled(workspace.library == nil)
      .accessibilityIdentifier("importSSHConfig")
    }
  }
#endif
