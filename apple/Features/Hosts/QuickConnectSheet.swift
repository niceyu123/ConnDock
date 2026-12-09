import Foundation
import SwiftUI

struct QuickConnectSpec: Equatable, Sendable {
  let username: String
  let host: String
  let port: UInt16

  var isJumpServerFormat: Bool { username.contains("@") }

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
    var port = explicitPort ?? 22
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
  struct QuickConnectSheet: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    private enum PaletteItem: Identifiable {
      case direct(QuickConnectSpec)
      case tab(WorkspaceTab)
      case host(StoredHost)
      case command(SavedCommand)

      var id: String {
        switch self {
        case .direct(let spec): "direct.\(spec.username)@\(spec.host):\(spec.port)"
        case .tab(let tab): "tab.\(tab.id.uuidString)"
        case .host(let host): "host.\(host.id.uuidString)"
        case .command(let cmd): "cmd.\(cmd.id.uuidString)"
        }
      }
    }

    private var trimmedQuery: String {
      query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var directSpec: QuickConnectSpec? {
      QuickConnectSpec.parse(trimmedQuery)
    }

    private var matchingTabs: [WorkspaceTab] {
      let candidates = workspace.tabs.filter {
        !$0.isWelcome || workspace.session(for: $0.id) != nil
      }
      guard !trimmedQuery.isEmpty else { return Array(candidates.prefix(5)) }
      return candidates.filter { tab in
        if let title = tab.title, title.localizedCaseInsensitiveContains(trimmedQuery) {
          return true
        }
        if let session = workspace.session(for: tab.id) {
          return session.target.host.localizedCaseInsensitiveContains(trimmedQuery)
            || session.target.username.localizedCaseInsensitiveContains(trimmedQuery)
        }
        return false
      }
    }

    private var matchingHosts: [StoredHost] {
      let all = workspace.library?.matching(search: trimmedQuery) ?? []
      return Array(all.prefix(12))
    }

    private var matchingCommands: [SavedCommand] {
      guard workspace.selectedSession?.canSendInput == true else { return [] }
      let all = workspace.commandLibrary.commands
      guard !trimmedQuery.isEmpty else { return Array(all.prefix(4)) }
      return Array(
        all.filter {
          $0.name.localizedCaseInsensitiveContains(trimmedQuery)
            || $0.command.localizedCaseInsensitiveContains(trimmedQuery)
        }.prefix(8))
    }

    private var items: [PaletteItem] {
      var list: [PaletteItem] = []
      if let directSpec { list.append(.direct(directSpec)) }
      list.append(contentsOf: matchingTabs.map(PaletteItem.tab))
      list.append(contentsOf: matchingHosts.map(PaletteItem.host))
      list.append(contentsOf: matchingCommands.map(PaletteItem.command))
      return list
    }

    var body: some View {
      let palette = WorkspacePalette(scheme: scheme)
      let currentItems = items

      VStack(spacing: 0) {
        HStack(spacing: 8) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.secondary)
          TextField(preferences.text("quickConnect.placeholder"), text: $query)
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .autocorrectionDisabled()
            .focused($searchFocused)
            .onSubmit { activateSelection(in: currentItems) }
            .accessibilityIdentifier("quickConnectField")
          if !query.isEmpty {
            Button {
              query = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
          }
          Text(verbatim: "ESC")
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 4))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(palette.panel)

        Rectangle().fill(palette.border).frame(height: 1)

        if currentItems.isEmpty {
          EmptyPanel(
            symbol: "bolt.horizontal.circle", title: "quickConnect.empty",
            detail: "quickConnect.hint", compact: true)
        } else {
          ScrollViewReader { scroll in
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(Array(currentItems.enumerated()), id: \.element.id) { index, item in
                  rowView(
                    item: item, selected: index == clampedSelection(count: currentItems.count),
                    palette: palette
                  )
                  .id(item.id)
                  .onTapGesture { execute(item) }
                }
              }
              .padding(8)
            }
            .onChange(of: selectedIndex) { _, newValue in
              let idx = clampedSelection(count: currentItems.count)
              if currentItems.indices.contains(idx) {
                scroll.scrollTo(currentItems[idx].id, anchor: .center)
              }
              if newValue != idx { selectedIndex = idx }
            }
          }
        }

        Rectangle().fill(palette.border).frame(height: 1)
        HStack(spacing: 12) {
          Copy("quickConnect.footerHint")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          Button(preferences.text("action.cancel")) { dismiss() }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(palette.panel)
      }
      .frame(width: 560, height: 420)
      .background(palette.canvas)
      .tint(palette.accent)
      .preferredColorScheme(preferences.appearance.colorScheme)
      .onKeyPress(.upArrow) {
        guard !currentItems.isEmpty else { return .ignored }
        selectedIndex =
          (clampedSelection(count: currentItems.count) - 1 + currentItems.count)
          % currentItems.count
        return .handled
      }
      .onKeyPress(.downArrow) {
        guard !currentItems.isEmpty else { return .ignored }
        selectedIndex = (clampedSelection(count: currentItems.count) + 1) % currentItems.count
        return .handled
      }
      .onChange(of: query) { _, _ in selectedIndex = 0 }
      .task {
        await Task.yield()
        searchFocused = true
        if !workspace.commandLibrary.isLoaded {
          await workspace.commandLibrary.load()
        }
      }
    }

    private func clampedSelection(count: Int) -> Int {
      guard count > 0 else { return 0 }
      return max(0, min(selectedIndex, count - 1))
    }

    @ViewBuilder
    private func rowView(item: PaletteItem, selected: Bool, palette: WorkspacePalette) -> some View
    {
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
                  .font(.system(size: 9.5, weight: .semibold))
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
            .font(.caption2)
            .foregroundStyle(.secondary)

        case .tab(let tab):
          let session = workspace.session(for: tab.id)
          Image(systemName: "macwindow")
            .foregroundStyle(session?.isConnected == true ? .green : .secondary)
            .frame(width: 18)
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: tab.title ?? "\(preferences.text("terminal.tab")) \(tab.ordinal)")
              .font(.system(size: 12.5, weight: .medium))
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
          Copy("quickConnect.kind.tab")
            .font(.caption2)
            .foregroundStyle(.secondary)

        case .host(let host):
          let options = workspace.library?.connectionOptions(for: host.id)
          Image(systemName: "server.rack")
            .foregroundStyle(workspace.isConnected(host) ? .green : .secondary)
            .frame(width: 18)
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
              Text(verbatim: host.title)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
              if let env = options?.environmentBadge {
                Copy(env.shortKey)
                  .font(.system(size: 9, weight: .semibold))
                  .foregroundStyle(env.tintColor)
                  .padding(.horizontal, 4.5)
                  .padding(.vertical, 1)
                  .background(env.tintColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
              }
              if options?.bastionMode == true {
                Image(systemName: "shield.lefthalf.filled")
                  .font(.system(size: 9.5))
                  .foregroundStyle(.secondary)
              }
            }
            Text(verbatim: "\(host.username)@\(host.hostname):\(host.port)")
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer()
          Button {
            dismiss()
            Task { await workspace.connectSavedHost(host.id, newTab: true) }
          } label: {
            Image(systemName: "plus.rectangle.on.rectangle")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .help(preferences.text("hosts.openNewTab"))
          Copy("quickConnect.kind.host")
            .font(.caption2)
            .foregroundStyle(.secondary)

        case .command(let cmd):
          Image(systemName: "terminal")
            .foregroundStyle(.secondary)
            .frame(width: 18)
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: cmd.name)
              .font(.system(size: 12.5, weight: .medium))
              .lineLimit(1)
            Text(verbatim: cmd.command)
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer()
          Copy("quickConnect.kind.command")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(
        selected ? palette.selection : Color.clear, in: RoundedRectangle(cornerRadius: 7)
      )
      .contentShape(Rectangle())
    }

    private func activateSelection(in currentItems: [PaletteItem]) {
      let idx = clampedSelection(count: currentItems.count)
      guard currentItems.indices.contains(idx) else { return }
      execute(currentItems[idx])
    }

    private func execute(_ item: PaletteItem) {
      dismiss()
      switch item {
      case .direct(let spec):
        workspace.requestQuickConnect(target: spec.target, options: spec.suggestedOptions)
      case .tab(let tab):
        workspace.activateTerminal(tab.id)
      case .host(let host):
        Task { await workspace.connectSavedHost(host.id) }
      case .command(let cmd):
        if let session = workspace.selectedSession, session.canSendInput {
          session.commandDraft = cmd.command
        }
      }
    }
  }
#endif
