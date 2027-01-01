import Foundation
import SwiftUI

struct QuickConnectSpec: Equatable, Sendable {
  let username: String
  let host: String
  let port: UInt16

  static func assetParts(_ username: String) -> (login: String, account: String, address: String)? {
    let parts = username.split(separator: "@", omittingEmptySubsequences: false)
    guard (3...4).contains(parts.count), parts.allSatisfy({ !$0.isEmpty }),
      parts.count == 3 || parts[1].contains(".")
    else { return nil }
    let account = String(parts[parts.count - 2])
    let address = String(parts[parts.count - 1])
    guard JumpAsset(name: "", address: address, account: account).valid else { return nil }
    return (parts.dropLast(2).joined(separator: "@"), account, address)
  }
  var isJumpServerFormat: Bool { Self.assetParts(username) != nil }

  var target: ConnectionTarget {
    ConnectionTarget(
      displayName: "", host: host, port: port, username: username, usesPrivateKey: false)
  }

  var suggestedOptions: HostConnectionOptions {
    if isJumpServerFormat {
      return HostConnectionOptions(allowInteractive: true, bastionMode: true)
    }
    return HostConnectionOptions()
  }

  /// Parses `user@host`, `user@host:port`, `ssh -p 2222 user@host`, and
  /// JumpServer direct specs like `user@root@10.0.1.5@jump.example.com:2222`.
  static func parse(_ raw: String) -> QuickConnectSpec? {
    let trimmed =
      raw
      .replacingOccurrences(of: "。", with: ".")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 512 else { return nil }

    var tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
    if tokens.first?.lowercased() == "ssh" {
      tokens.removeFirst()
    }
    guard !tokens.isEmpty else { return nil }

    var explicitPort: UInt16?
    var endpoint: String?
    var index = 0
    while index < tokens.count {
      let token = tokens[index]
      if token == "-p" {
        guard index + 1 < tokens.count, let parsed = UInt16(tokens[index + 1]), parsed > 0 else {
          return nil
        }
        explicitPort = parsed
        index += 2
      } else if token.hasPrefix("-p"), token.count > 2,
        let parsed = UInt16(token.dropFirst(2)), parsed > 0
      {
        explicitPort = parsed
        index += 1
      } else if token.hasPrefix("-") {
        return nil
      } else if endpoint == nil {
        endpoint = token
        index += 1
      } else {
        return nil
      }
    }

    guard let endpoint, let atIndex = endpoint.lastIndex(of: "@") else { return nil }
    let username = String(endpoint[..<atIndex])
    let hostPort = String(endpoint[endpoint.index(after: atIndex)...])
    guard !username.isEmpty, username.utf8.count <= 256,
      !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      !hostPort.isEmpty
    else { return nil }

    let host: String
    var port: UInt16 = explicitPort ?? (assetParts(username) == nil ? 22 : 2222)
    if hostPort.hasPrefix("[") {
      guard let closeBracket = hostPort.firstIndex(of: "]") else { return nil }
      host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<closeBracket])
      let rest = hostPort[hostPort.index(after: closeBracket)...]
      if !rest.isEmpty {
        guard rest.hasPrefix(":"), let parsed = UInt16(rest.dropFirst()), parsed > 0 else {
          return nil
        }
        port = explicitPort ?? parsed
      }
    } else if let colon = hostPort.lastIndex(of: ":"),
      hostPort.firstIndex(of: ":") == colon
    {
      host = String(hostPort[..<colon])
      let portPart = String(hostPort[hostPort.index(after: colon)...])
      guard let parsed = UInt16(portPart), parsed > 0 else { return nil }
      port = explicitPort ?? parsed
    } else {
      host = hostPort
    }

    guard !host.isEmpty, host.utf8.count <= 253,
      !host.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" }),
      !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { return nil }

    return QuickConnectSpec(username: username, host: host, port: port)
  }
}

#if os(macOS)
  enum HostSearch {
    /// Preserve the library's order for ties and leave the sidebar's order alone.
    static func ranked(_ hosts: [StoredHost], query: String) -> [StoredHost] {
      let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
      let ranked = hosts.map { host in
        let fields = [host.title, host.hostname, "\(host.username)@\(host.hostname):\(host.port)"]
        let exact =
          !query.isEmpty
          && fields.contains { $0.localizedCaseInsensitiveCompare(query) == .orderedSame }
        let prefixes = terms.filter { term in
          fields.contains { $0.localizedStandardRange(of: term)?.lowerBound == $0.startIndex }
        }.count
        return (
          host: host, exact: exact, prefixes: prefixes, date: host.lastConnectedAt ?? .distantPast
        )
      }
      return ranked.sorted { lhs, rhs in
        if lhs.exact != rhs.exact { return lhs.exact }
        if lhs.prefixes != rhs.prefixes { return lhs.prefixes > rhs.prefixes }
        if lhs.date != rhs.date { return lhs.date > rhs.date }
        return lhs.host.favorite && !rhs.host.favorite
      }.map(\.host)
    }
  }

  struct QuickConnectSheet: View {
    @Binding var afterDismiss: (() -> Void)?
    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.workspacePalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedID: String?
    @State private var scope: Scope = .all

    private enum Scope: String, CaseIterable {
      case all = "hosts.filterAll"
      case tabs = "quickConnect.tabs"
      case hosts = "quickConnect.hosts"
      case favorites = "hosts.filterFavorites"
      case recent = "hosts.filterRecent"
      case snippets = "commands.title"
    }
    @FocusState private var searchFocused: Bool

    private enum PaletteItem: Identifiable {
      case direct(QuickConnectSpec)
      case tab(WorkspaceTab, String)
      case host(StoredHost)
      case asset(StoredHost, JumpAsset)
      case command(SavedCommand, UUID)
      var canOpenTab: Bool {
        switch self {
        case .host: true
        case .asset(_, let item): item.valid
        default: false
        }
      }

      var id: String {
        switch self {
        case .direct(let spec): "direct.\(spec.username)@\(spec.host):\(spec.port)"
        case .tab(let tab, _): "tab.\(tab.id.uuidString)"
        case .asset(let host, let asset): "asset.\(host.id).\(asset.rowID)"
        case .host(let host): "host.\(host.id.uuidString)"
        case .command(let cmd, let sessionID): "cmd.\(sessionID).\(cmd.id)"
        }
      }
    }

    private var trimmedQuery: String {
      query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var placeholder: String {
      switch scope {
      case .all: "quickConnect.placeholder"
      case .tabs: "quickConnect.searchTabs"
      case .hosts, .favorites, .recent: "quickConnect.searchHosts"
      case .snippets: "quickConnect.searchSnippets"
      }
    }

    private var directSpec: QuickConnectSpec? {
      QuickConnectSpec.parse(trimmedQuery)
    }

    private var matchingTabs: [PaletteItem] {
      let terms = trimmedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
      let titles = workspace.distinctSessionTitles
      return workspace.tabs.compactMap { tab in
        guard !tab.isWelcome else { return nil }
        let title = titles[tab.id] ?? tab.displayTitle(preferences)
        if terms.isEmpty { return .tab(tab, title) }
        let target = workspace.session(for: tab.id)?.target
        let endpoint = target.map { "\($0.username)@\($0.host):\($0.port)" } ?? ""
        let fields = [title, target?.title ?? "", endpoint]
        let matches = terms.allSatisfy { term in
          fields.contains { $0.localizedStandardContains(term) }
        }
        return matches ? .tab(tab, title) : nil
      }
    }

    private var matchingHosts: [StoredHost] {
      let matches =
        workspace.library?.matching(
          search: trimmedQuery, favoritesOnly: scope == .favorites,
          recentOnly: scope == .recent) ?? []
      return scope == .recent ? matches : HostSearch.ranked(matches, query: trimmedQuery)
    }

    private var matchingCommands: [SavedCommand] {
      guard workspace.selectedSession?.canSendInput == true else { return [] }
      return workspace.commandLibrary.matching(trimmedQuery)
    }

    private var items: [PaletteItem] {
      var list: [PaletteItem] = []
      var assetMatches: [PaletteItem] = []
      if scope == .recent {
        return workspace.recentDestinations(search: trimmedQuery).map { recent in
          if let item = recent.asset { return .asset(recent.host, item) }
          return .host(recent.host)
        }
      }
      if (!trimmedQuery.isEmpty && (scope == .all || scope == .hosts)) || scope == .favorites,
        let library = workspace.library
      {
        for host in library.hosts {
          let matches = workspace.assetRows(for: host, search: trimmedQuery)
          for item in matches where scope != .favorites || item.favorite == true {
            assetMatches.append(.asset(host, item))
          }
        }
      }
      if scope == .all, assetMatches.isEmpty, let directSpec { list.append(.direct(directSpec)) }
      if scope == .all || scope == .tabs {
        list.append(contentsOf: matchingTabs)
      }
      if scope == .all || scope == .hosts || scope == .favorites || scope == .recent {
        list.append(contentsOf: assetMatches)
        list.append(contentsOf: matchingHosts.map { .host($0) })
      }
      if scope == .all || scope == .snippets, let session = workspace.selectedSession {
        list.append(contentsOf: matchingCommands.map { .command($0, session.id) })
      }
      return list
    }

    var body: some View {
      let currentItems = items
      let selection =
        selectedID.flatMap { id in currentItems.first { $0.id == id } } ?? currentItems.first

      VStack(spacing: 0) {
        HStack(spacing: 8) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.secondary)
          TextField(preferences.text(placeholder), text: $query)
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .autocorrectionDisabled()
            .focused($searchFocused)
            .onKeyPress(keys: [.return], phases: .down) { press in
              guard press.modifiers == .option else { return .ignored }
              if let selection, selection.canOpenTab { execute(selection, newTab: true) }
              return .handled
            }
            .onSubmit { if let selection { execute(selection) } }
            .accessibilityIdentifier("quickConnectField")
          if !query.isEmpty {
            Button {
              query = ""
              searchFocused = true
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(preferences.text("hosts.clearSearch"))
          }
          ShortcutHint(keys: "Esc").foregroundStyle(.secondary)
        }
        .padding(.horizontal, WorkspaceMetrics.sheetInset)
        .padding(.vertical, 12)
        .background(palette.panel)

        HStack(spacing: 12) {
          ViewThatFits(in: .horizontal) {
            scopePicker.pickerStyle(.segmented).fixedSize()
            scopePicker.pickerStyle(.menu)
          }
          Text(currentItems.count, format: .number)
            .monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 26)
        }
        .padding(.horizontal, WorkspaceMetrics.sheetInset).padding(.vertical, 8)

        if currentItems.isEmpty {
          EmptyPanel(
            symbol: "bolt.horizontal.circle", title: "quickConnect.empty",
            detail: scope == .snippets && workspace.selectedSession?.canSendInput != true
              ? "quickConnect.needsTerminal"
              : (scope == .all ? "quickConnect.hint" : "quickConnect.refine"),
            compact: true)
        } else {
          ScrollViewReader { scroll in
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(currentItems) { item in
                  HStack(spacing: 4) {
                    Button {
                      execute(item)
                    } label: {
                      rowView(item: item, palette: palette)
                    }
                    .buttonStyle(SidebarButtonStyle(selected: item.id == selection?.id))
                    .accessibilityAddTraits(item.id == selection?.id ? .isSelected : [])
                    if item.canOpenTab {
                      IconButton(
                        key: "hosts.openNewTab", symbol: "plus.rectangle.on.rectangle",
                        macSize: WorkspaceMetrics.iconButton
                      ) {
                        execute(item, newTab: true)
                      }
                      .buttonStyle(SidebarButtonStyle())
                      .foregroundStyle(.secondary)
                    }
                  }
                  .id(item.id)
                }
              }
              .padding(8)
            }
            .onChange(of: selection?.id, initial: true) { _, id in
              if let id { scroll.scrollTo(id) }
            }
          }
        }

        Rectangle().fill(palette.border).frame(height: 1)
        HStack(spacing: 12) {
          Group {
            if selection?.canOpenTab == true {
              Copy("quickConnect.hostHint")
            } else {
              Copy(scope == .all ? "quickConnect.footerHint" : "quickConnect.navigation")
            }
          }
          .font(.caption)
          .foregroundStyle(.secondary)
          Spacer()
          Button(preferences.text("action.cancel")) { dismiss() }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, WorkspaceMetrics.sheetInset)
        .padding(.vertical, 8)
        .background(palette.panel)
      }
      .frame(minWidth: 480, idealWidth: 590, minHeight: 320, idealHeight: 456)
      .background(palette.canvas)
      .tint(palette.accent)
      .preferredColorScheme(preferences.appearance.colorScheme)
      .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
        if press.modifiers == .command {
          selectedID = press.key == .upArrow ? currentItems.first?.id : currentItems.last?.id
          return .handled
        }
        guard press.modifiers.isEmpty else { return .ignored }
        return moveSelection(press.key == .upArrow ? -1 : 1, in: currentItems)
      }
      .onKeyPress(keys: [.pageUp, .pageDown], phases: [.down, .repeat]) { press in
        guard !currentItems.isEmpty else { return .ignored }
        let current = currentItems.firstIndex { $0.id == selection?.id } ?? 0
        let next = current + (press.key == .pageUp ? -5 : 5)
        selectedID = currentItems[min(max(0, next), currentItems.count - 1)].id
        return .handled
      }
      .onChange(of: query) { _, _ in selectedID = nil }
      .onChange(of: scope) { _, _ in
        selectedID = nil
        searchFocused = true
      }
      .task {
        await Task.yield()
        searchFocused = true
        if !workspace.commandLibrary.isLoaded {
          await workspace.commandLibrary.load()
        }
      }
    }

    private var scopePicker: some View {
      Picker(preferences.text("quickConnect.scope"), selection: $scope) {
        ForEach(Scope.allCases, id: \.self) { option in
          Copy(option.rawValue).tag(option)
        }
      }
      .labelsHidden()
      .accessibilityLabel(preferences.text("quickConnect.scope"))
    }

    private func moveSelection(_ offset: Int, in items: [PaletteItem]) -> KeyPress.Result {
      guard !items.isEmpty else { return .ignored }
      let current = selectedID.flatMap { id in items.firstIndex { $0.id == id } } ?? 0
      selectedID = items[(current + offset + items.count) % items.count].id
      return .handled
    }

    @ViewBuilder
    private func rowView(item: PaletteItem, palette: WorkspacePalette) -> some View {
      HStack(spacing: 10) {
        switch item {
        case .direct(let spec):
          Image(systemName: "bolt.fill")
            .foregroundStyle(palette.accentText)
            .frame(width: 18)
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
              Copy("quickConnect.directConnect")
                .font(.system(size: 12.5, weight: .semibold))
              if spec.isJumpServerFormat {
                Copy("host.bastionMode.badge")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(palette.accentText)
                  .padding(.horizontal, 5)
                  .padding(.vertical, 1)
                  .background(palette.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
              }
            }
            Text(verbatim: "\(spec.username)@\(spec.host):\(spec.port)")
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer()
          Copy("quickConnect.kind.direct")
            .font(.caption)
            .foregroundStyle(.secondary)

        case .tab(let tab, let title):
          let session = workspace.session(for: tab.id)
          if let badge = session?.connectionOptions.environmentBadge {
            HostEnvironmentLabel(badge: badge, compact: true)
          }
          Image(systemName: tab.isMonitor ? "waveform.path.ecg" : "terminal")
            .foregroundStyle(session?.isConnected == true ? .green : .secondary)
            .frame(width: 18)
          VStack(alignment: .leading, spacing: 2) {
            Text.highlighted(title, query: query, palette: palette)
              .font(.system(size: 13, weight: .medium))
              .lineLimit(1)
            if let session {
              Text(
                verbatim: "\(session.target.username)@\(session.target.host):\(session.target.port)"
              )
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1)
            }
          }
          Spacer()
          if let session {
            Copy(session.statusKey).font(.caption).foregroundStyle(.secondary)
          }
          Copy("quickConnect.kind.tab")
            .font(.caption)
            .foregroundStyle(.secondary)

        case .asset(let host, let asset):
          Image(systemName: "server.rack").foregroundStyle(palette.accentForeground).frame(
            width: 18)
          VStack(alignment: .leading, spacing: 2) {
            Text.highlighted(asset.title, query: query, palette: palette).font(
              .system(size: 13, weight: .medium))
            Text.highlighted(
              [asset.accountLabel(preferences.text("jms.accountPair")), asset.address, host.title]
                .filter { !$0.isEmpty }.joined(separator: " · "), query: query, palette: palette
            ).font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          Copy("jms.asset").font(.caption).foregroundStyle(.secondary)
        case .host(let host):
          let options = workspace.library?.connectionOptions(for: host.id)
          Image(systemName: "server.rack")
            .foregroundStyle(workspace.isConnected(host) ? .green : .secondary)
            .frame(width: 18)
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
              Text.highlighted(host.title, query: query, palette: palette)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
              if host.favorite {
                Image(systemName: "star.fill").font(.caption2).foregroundStyle(.orange)
                  .accessibilityLabel(preferences.text("hosts.favorite"))
              }
              if let env = options?.environmentBadge {
                HostEnvironmentLabel(badge: env, compact: true)
              }
              if options?.bastionMode == true {
                Image(systemName: "shield.lefthalf.filled")
                  .font(.system(size: 9.5))
                  .foregroundStyle(.secondary)
              }
            }
            Text.highlighted(
              "\(host.username)@\(host.hostname):\(host.port)", query: query, palette: palette
            )
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
          }
          Spacer()
          if scope == .recent || trimmedQuery.isEmpty, let date = host.lastConnectedAt {
            Text(date, style: .relative).font(.caption).foregroundStyle(.secondary)
              .help(
                Text(
                  date,
                  format: .dateTime.year().month().day().hour().minute().locale(
                    preferences.language.locale)))
          } else if let groupID = host.groupID,
            let group = workspace.library?.groups.first(where: { $0.id == groupID })
          {
            Text(verbatim: group.name)
              .font(.caption).foregroundStyle(.secondary).frame(maxWidth: 100, alignment: .trailing)
          }
          Copy("quickConnect.kind.host")
            .font(.caption)
            .foregroundStyle(.secondary)

        case .command(let cmd, _):
          Image(systemName: cmd.isFavorite ? "star.fill" : "terminal")
            .foregroundStyle(.secondary)
            .frame(width: 18)
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: [cmd.category, cmd.name].compactMap { $0 }.joined(separator: " · "))
              .font(.system(size: 13, weight: .medium))
              .lineLimit(1)
            Text(verbatim: cmd.command)
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer()
          Copy(cmd.canInsert ? "quickConnect.insert" : "commands.showInPanel")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .lineLimit(1)
      .truncationMode(.middle)
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .contentShape(Rectangle())
    }

    private func execute(_ item: PaletteItem, newTab: Bool = false) {
      afterDismiss = { [workspace] in
        switch item {
        case .direct(let spec):
          workspace.requestQuickConnect(target: spec.target, options: spec.suggestedOptions)
        case .tab(let tab, _):
          workspace.activateTerminal(tab.id)
        case .asset(let host, let asset):
          Task { await workspace.openAsset(asset, host: host, newTab: newTab) }
        case .host(let host):
          Task { await workspace.connectSavedHost(host.id, newTab: newTab) }
        case .command(let cmd, let sessionID):
          workspace.chooseSnippet(cmd, for: sessionID)
        }
      }
      dismiss()
    }
  }
#endif
