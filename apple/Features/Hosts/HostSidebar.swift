import SwiftUI

enum HostFilter: String, CaseIterable, Identifiable {
  case all, favorites, recent
  var id: String { rawValue }
  var key: String {
    switch self {
    case .all: "hosts.filterAll"
    case .favorites: "hosts.filterFavorites"
    case .recent: "hosts.filterRecent"
    }
  }
  var symbol: String {
    switch self {
    case .all: "server.rack"
    case .favorites: "star"
    case .recent: "clock"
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
              .background(palette.selection.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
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
              .accessibilityIdentifier("hostSearch")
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
              .accessibilityLabel(preferences.text("sftp.clearFilter"))
            } else {
              Text(verbatim: "⌘K")
                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            }
          }
          .padding(.horizontal, 9)
          .frame(height: 27)
          .background(
            searchFocused ? palette.activeTab : palette.raised.opacity(0.65),
            in: RoundedRectangle(cornerRadius: 7)
          )
          .overlay {
            RoundedRectangle(cornerRadius: 7)
              .strokeBorder(
                searchFocused ? palette.activeTabBorder : palette.border.opacity(0.5),
                lineWidth: 0.75)
          }
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 8)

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

  struct SidebarHighlight: ViewModifier {
    var selected = false
    var pressed = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    func body(content: Content) -> some View {
      let palette = WorkspacePalette(scheme: scheme)
      content
        .background(
          selected
            ? palette.selection : (isEnabled && (hovered || pressed) ? palette.hover : .clear),
          in: RoundedRectangle(cornerRadius: 6)
        )
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
  }

  struct SidebarButtonStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
      configuration.label
        .modifier(SidebarHighlight(selected: selected, pressed: configuration.isPressed))
    }
  }
#endif
