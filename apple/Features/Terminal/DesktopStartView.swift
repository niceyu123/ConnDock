#if os(macOS)
  import SwiftUI

  struct DesktopStartView: View {
    @Environment(WorkspaceState.self) private var workspace
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.workspacePalette) private var palette
    @State private var input = ""
    @State private var highlighted: String?

    private struct Destination: Identifiable {
      let host: StoredHost
      let asset: JumpAsset?
      var accessed: Date? = nil
      var id: String { host.id.uuidString + (asset?.rowID ?? "") }
    }
    private var destinations: [Destination] {
      guard !query.isEmpty, let library = workspace.library else { return [] }
      let hosts = HostSearch.ranked(library.matching(search: query), query: query)
      let assets = library.hosts.flatMap { host in
        workspace.assetRows(for: host, search: query).map { Destination(host: host, asset: $0) }
      }
      return assets + hosts.map { Destination(host: $0, asset: nil) }
    }
    private func isConnected(_ destination: Destination) -> Bool {
      if let asset = destination.asset {
        return workspace.assetConnected(asset, host: destination.host)
      }
      return workspace.isConnected(destination.host)
    }
    @State private var copyReceipt: UUID?
    @FocusState private var focused: Bool
    let tabID: UUID

    private var query: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var busy: Bool { workspace.openingHostID != nil || workspace.library?.isBusy == true }

    var body: some View {
      let matches = destinations
      let direct =
        matches.contains(where: { $0.asset != nil }) ? nil : QuickConnectSpec.parse(query)
      GeometryReader { size in
        let compact = size.size.width < 660
        ScrollViewReader { reader in
          ScrollView {
            VStack(alignment: .leading, spacing: 24) {
              VStack(spacing: 16) {
                header
                searchBar(matches: matches, direct: direct, compact: compact)
              }
              if !query.isEmpty {
                if !matches.isEmpty {
                  hostList(matches, title: "quickConnect.hosts", compact: compact)
                } else if direct == nil {
                  Copy("hosts.noResults").foregroundStyle(.secondary)
                } else {
                  Copy("quickConnect.hint").foregroundStyle(.secondary)
                }
              } else if let library = workspace.library, !library.hosts.isEmpty {
                let recent = library.matching(recentOnly: true)
                let frequent = Self.frequentHosts(
                  hosts: library.hosts, recent: recent, pins: preferences.pinnedHosts,
                  favorites: preferences.favoriteOrder)
                VStack(alignment: .leading, spacing: 12) {
                  sectionTitle("start.frequent")
                  let columns = compact ? 2 : 3
                  LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns),
                    spacing: 12
                  ) {
                    ForEach(frequent) { host in hostCard(host) }
                  }
                }
                let destinations = workspace.recentDestinations()
                if !destinations.isEmpty {
                  hostList(
                    destinations.prefix(5).map {
                      Destination(host: $0.host, asset: $0.asset, accessed: $0.date)
                    }, title: "terminal.recentConnections", compact: compact)
                }
              } else {
                EmptyPanel(
                  symbol: "server.rack", title: "hosts.emptyList", detail: "hosts.emptyDetail"
                )
                .frame(maxWidth: .infinity)
                .padding(.top, 18)
              }
              HStack(spacing: 18) {
                Button {
                  workspace.showNewHost = true
                } label: {
                  HStack(spacing: 6) {
                    SymbolLabel(key: "action.newHost", symbol: "plus")
                    if !compact { ShortcutHint(keys: "⌘N") }
                  }
                  .padding(.horizontal, 8).frame(height: 30)
                }
                .buttonStyle(SidebarButtonStyle()).foregroundStyle(palette.accentForeground)
                .accessibilityIdentifier("terminalNewHost")
                if workspace.library?.hosts.isEmpty != false {
                  SSHConfigImportButton().buttonStyle(.link)
                }
              }
              .font(.callout)
              .frame(
                maxWidth: .infinity,
                alignment: workspace.library?.hosts.isEmpty == false ? .leading : .center)
            }
            .padding(compact ? 18 : 34)
            .frame(maxWidth: 1140)
            .frame(maxWidth: .infinity)
          }
          .onChange(of: highlighted) { _, id in if let id { reader.scrollTo(id) } }
          .onChange(of: query) { _, _ in highlighted = nil }
        }
      }
      .background(palette.canvas)
      .successFeedback($copyReceipt)
    }

    static func frequentHosts(
      hosts: [StoredHost], recent: [StoredHost], pins: [UUID] = [], favorites: [UUID] = []
    ) -> [StoredHost] {
      var seen = Set<UUID>()
      var result: [StoredHost] = []
      let fixed = pins.compactMap { id in hosts.first { $0.id == id } }
      let stars = AppPreferences.ordered(hosts.filter(\.favorite), by: favorites, id: \.id)
      for candidates in [fixed, stars, recent, hosts] {
        for host in candidates where seen.insert(host.id).inserted {
          result.append(host)
          if result.count == 3 { return result }
        }
      }
      return result
    }

    private var header: some View {
      let count = workspace.connectedTabs.count
      return HStack {
        Copy("quickConnect.directConnect").font(.title.bold())
        Spacer()
        Button {
          preferences.showInspectorOverview()
        } label: {
          HStack(spacing: 7) {
            Circle().fill(count > 0 ? palette.success : Color.secondary).frame(width: 6, height: 6)
            Text(verbatim: String(format: preferences.text("start.connected"), Int32(count)))
            Image(systemName: "chevron.right").font(.caption)
          }
          .font(.callout).foregroundStyle(.secondary).padding(6)
        }
        .buttonStyle(SidebarButtonStyle())
        .accessibilityIdentifier("start.connectedSessions")
        .help(preferences.text("monitor.overview"))
      }
    }

    private func searchBar(matches: [Destination], direct: QuickConnectSpec?, compact: Bool)
      -> some View
    {
      let highlightedHost = matches.first { $0.id == highlighted }
      func open(newTab: Bool = false) {
        guard !busy, workspace.selection == tabID, workspace.session(for: tabID) == nil else {
          return
        }
        if let highlightedHost {
          connect(highlightedHost.host.id, newTab: newTab, asset: highlightedHost.asset)
        } else if let direct {
          workspace.editorOpensNewTab = newTab
          workspace.requestQuickConnect(target: direct.target, options: direct.suggestedOptions)
        } else if query.isEmpty {
          workspace.showQuickConnect = true
        } else if matches.count == 1 {
          connect(matches[0].host.id, newTab: newTab, asset: matches[0].asset)
        }
      }
      let shape = RoundedRectangle(cornerRadius: 8)
      return HStack(spacing: 10) {
        HStack(spacing: 9) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField(preferences.text("start.placeholder"), text: $input)
            .textFieldStyle(.plain).focused($focused)
            .onSubmit { open() }
            .onKeyPress(keys: [.return], phases: .down) { press in
              guard press.modifiers == .command, !query.isEmpty else { return .ignored }
              open(newTab: true)
              return .handled
            }
            .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
              guard press.modifiers.isEmpty, !matches.isEmpty else { return .ignored }
              let down = press.key == .downArrow
              let at = matches.firstIndex { $0.id == highlighted } ?? (down ? -1 : 0)
              highlighted = matches[(at + (down ? 1 : -1) + matches.count) % matches.count].id
              return .handled
            }
            .onExitCommand {
              input = ""
              focused = false
            }
            .accessibilityIdentifier("start.search")
          if !input.isEmpty {
            IconButton(key: "action.clear", symbol: "xmark.circle.fill", macSize: 20) { input = "" }
              .buttonStyle(.plain).foregroundStyle(.secondary)
          } else if !compact {
            ShortcutHint(keys: "⌘P").foregroundStyle(.secondary)
          }
        }
        .padding(.horizontal, 12).frame(height: 40)
        .background(palette.panel, in: shape)
        .overlay {
          shape.strokeBorder(
            focused ? palette.accentForeground : palette.border, lineWidth: focused ? 1.5 : 1)
        }
        Button(action: { open() }) {
          HStack(spacing: 6) {
            Image(systemName: "bolt")
            Copy(
              (highlightedHost ?? (matches.count == 1 && direct == nil ? matches.first : nil)).map(
                isConnected) == true ? "hosts.switchSession" : "action.connect")
          }
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(palette.onPrimaryButton)
          .padding(.horizontal, 16).frame(height: 40)
          .background(palette.primaryButton, in: shape)
        }
        .buttonStyle(SidebarButtonStyle())
        .disabled(
          busy || (!query.isEmpty && direct == nil && matches.count != 1 && highlightedHost == nil)
        )
        .accessibilityIdentifier("terminalQuickConnect")
      }
    }

    private func sectionTitle(_ key: String) -> some View {
      Copy(key).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
    }

    private func endpoint(_ host: StoredHost) -> some View {
      Text.highlighted(host.target.compactEndpoint, query: query, palette: palette)
        .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
    }

    private func hostCard(_ host: StoredHost) -> some View {
      let options = workspace.library?.connectionOptions(for: host.id)
      let shape = RoundedRectangle(cornerRadius: 9)
      return Button {
        connect(host.id)
      } label: {
        HStack(spacing: 10) {
          HostGlyph(title: host.title, options: options, tile: true)
          VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
              Text(verbatim: host.title).font(.system(size: 13, weight: .semibold))
              if let badge = options?.environmentBadge {
                HostEnvironmentLabel(badge: badge, compact: true).fixedSize()
              }
            }
            endpoint(host)
          }.lineLimit(1).truncationMode(.middle)
          Spacer(minLength: 0)
          if preferences.pinnedHosts.contains(host.id) {
            Image(systemName: "pin.fill").font(.caption).foregroundStyle(palette.accentForeground)
          }
          if workspace.isConnected(host) {
            Circle().fill(palette.success).frame(width: 7, height: 7)
              .accessibilityLabel(preferences.text("ssh.state.connected"))
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(palette.panel, in: shape)
        .overlay { shape.strokeBorder(palette.border) }
      }
      .buttonStyle(SidebarButtonStyle()).disabled(busy)
      .contextMenu { hostActions(host) }
      .help(Text(verbatim: "\(host.title) · \(host.username)@\(host.hostname):\(host.port)"))
    }

    private func hostList(_ hosts: [Destination], title: String, compact: Bool) -> some View {
      VStack(alignment: .leading, spacing: 10) {
        sectionTitle(title)
        LazyVStack(spacing: 0) {
          ForEach(hosts) { destination in
            let host = destination.host
            let options = workspace.library?.connectionOptions(for: host.id)
            let asset = destination.asset
            let layout =
              compact
              ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
              : AnyLayout(HStackLayout(spacing: 16))
            Rectangle().fill(palette.border).frame(height: 1)
            Button {
              connect(host.id, asset: asset)
            } label: {
              HStack(spacing: 9) {
                HostGlyph(title: host.title, options: options)
                layout {
                  Text.highlighted(asset?.title ?? host.title, query: query, palette: palette)
                    .font(.system(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                  if let asset {
                    Text(
                      verbatim: (asset.account.isEmpty ? "" : asset.account + "@") + asset.address
                        + " · " + host.title
                    ).font(
                      .caption.monospaced()
                    ).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                  } else {
                    endpoint(host).frame(maxWidth: .infinity, alignment: .leading)
                  }
                }
                if let badge = options?.environmentBadge {
                  HostEnvironmentLabel(badge: badge, compact: true).fixedSize()
                }
                Spacer(minLength: 6)
                if let date = destination.accessed ?? host.lastConnectedAt {
                  TimelineView(.periodic(from: date, by: 60)) { context in
                    if context.date.timeIntervalSince(date) < 60 {
                      Copy("start.justNow")
                    } else {
                      Text(date, format: Date.RelativeFormatStyle(presentation: .numeric))
                    }
                  }
                  .font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                Image(systemName: isConnected(destination) ? "arrow.up.right" : "chevron.right")
                  .foregroundStyle(.secondary).frame(width: 14)
              }
              .padding(.horizontal, 6).frame(minHeight: compact ? 54 : 48)
              .lineLimit(1).truncationMode(.middle)
              .contentShape(Rectangle())
            }
            .buttonStyle(SidebarButtonStyle(selected: highlighted == destination.id)).disabled(busy)
            .accessibilityAddTraits(highlighted == destination.id ? .isSelected : [])
            .contextMenu {
              if let asset, !asset.valid {
                Button(preferences.text("jms.queryAccounts")) { connect(host.id, asset: asset) }
              } else if let asset {
                Button(preferences.text("action.connect")) { connect(host.id, asset: asset) }
                Button(preferences.text("hosts.openNewTab")) {
                  connect(host.id, newTab: true, asset: asset)
                }
                if !asset.viaMenu || preferences.jumpAutoLogin {
                  Button(preferences.text("jms.connectFiles")) {
                    Task { await workspace.openAsset(asset, host: host, withFiles: true) }
                  }
                }
                Button(preferences.text("jms.gatewayLogin")) { connect(host.id) }
              } else {
                hostActions(host)
              }
            }
            .id(destination.id)
          }
        }
      }
    }

    @ViewBuilder private func hostActions(_ host: StoredHost) -> some View {
      let pins = preferences.pinnedHosts.filter { workspace.library?.host($0) != nil }
      Button(
        preferences.text(workspace.isConnected(host) ? "hosts.switchSession" : "action.connect")
      ) { connect(host.id) }
      Button(preferences.text("hosts.openNewTab")) { connect(host.id, newTab: true) }
      Button(preferences.text("host.edit")) { workspace.requestEditHost(host.id) }
      Button(preferences.text("hosts.copyEndpoint")) {
        copyReceipt = copyToPasteboard(host.target.compactEndpoint)
      }
      Divider()
      if let index = pins.firstIndex(of: host.id) {
        Button(preferences.text("start.unpin")) {
          preferences.pinnedHosts = pins.filter { $0 != host.id }
        }
        if index > 0 {
          Button(preferences.text("start.moveLeft")) {
            preferences.pinnedHosts = AppPreferences.moving(host.id, to: pins[index - 1], in: pins)
          }
        }
        if index + 1 < pins.count {
          Button(preferences.text("start.moveRight")) {
            preferences.pinnedHosts = AppPreferences.moving(host.id, to: pins[index + 1], in: pins)
          }
        }
      } else if pins.count < 3 {
        Button(preferences.text("start.pin")) { preferences.pinnedHosts = pins + [host.id] }
      } else {
        Menu(preferences.text("start.replacePin")) {
          ForEach(pins, id: \.self) { id in
            Button {
              preferences.pinnedHosts = pins.map { $0 == id ? host.id : $0 }
            } label: {
              Text(verbatim: workspace.library?.host(id)?.title ?? "")
            }
          }
        }
      }
    }

    private func connect(_ id: UUID, newTab: Bool = false, asset: JumpAsset? = nil) {
      Task {
        guard workspace.selection == tabID, workspace.session(for: tabID) == nil,
          !workspace.hasActiveModal
        else { return }
        if let asset, let host = workspace.library?.host(id) {
          await workspace.openAsset(asset, host: host, newTab: newTab)
        } else if asset == nil {
          await workspace.connectSavedHost(id, newTab: newTab)
        }
      }
    }
  }
#endif
