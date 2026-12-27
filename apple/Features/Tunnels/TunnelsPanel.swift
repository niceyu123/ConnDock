import SwiftUI

#if os(macOS)
  import AppKit
#endif

struct TunnelsPanel: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  @State private var editingRule: TunnelRule?
  private struct Deletion {
    let rule: TunnelRule
    let sessionID: UUID
    let target: ConnectionTarget
  }
  @State private var deletion: Deletion?
  @State private var copiedRuleID: UUID?
  @State private var query = ""
  @State private var runningOnly = false
  @FocusState private var searchFocused: Bool

  private func matching(_ rules: [TunnelRule], model: TunnelSessionModel) -> [TunnelRule] {
    let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
    return rules.filter { rule in
      let active = model.activeStates[rule.id]
      guard !runningOnly || active != nil else { return false }
      guard !terms.isEmpty else { return true }
      let local = rule.localAddress(port: active?.boundPort ?? rule.localPort)
      var fields = [rule.title, local, preferences.text(rule.mode.titleKey)]
      if rule.mode == .local { fields += [rule.remoteHost, String(rule.remotePort)] }
      return terms.allSatisfy { term in
        fields.contains { $0.localizedStandardContains(term) }
      }
    }
  }

  private func resetFilters() {
    query = ""
    runningOnly = false
  }

  #if os(macOS)
    private func filters(_ model: TunnelSessionModel, count: Int) -> some View {
      HStack(spacing: 6) {
        HStack(spacing: 5) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField(preferences.text("tunnels.search"), text: $query)
            .textFieldStyle(.plain).focused($searchFocused).autocorrectionDisabled()
            .onExitCommand { query = "" }
          if !query.isEmpty {
            IconButton(key: "hosts.clearSearch", symbol: "xmark.circle.fill", macSize: 18) {
              query = ""
            }.buttonStyle(.plain).foregroundStyle(.secondary)
          }
        }
        .font(.callout).modifier(WorkspaceSearchField(focused: searchFocused)).frame(maxWidth: 215)
        Text(count, format: .number).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        Button {
          runningOnly.toggle()
        } label: {
          HStack(spacing: 4) {
            Circle().fill(model.activeCount > 0 ? Color.green : Color.secondary).frame(
              width: 6, height: 6)
            Copy("tunnels.running")
            Text(model.activeCount, format: .number).monospacedDigit()
          }.font(.caption).padding(.horizontal, 6).frame(height: 26)
        }
        .buttonStyle(SidebarButtonStyle(selected: runningOnly))
        .accessibilityAddTraits(runningOnly ? .isSelected : [])
        .help(preferences.text("tunnels.onlyRunning"))
      }
    }
  #endif

  #if os(macOS)
    private func sessionLabel(_ session: TerminalSession) -> some View {
      let target = session.target
      let endpoint = "\(target.username)@\(target.host):\(target.port)"
      return HStack(spacing: 6) {
        Image(systemName: "lock.shield")
          .accessibilityLabel(preferences.text("tunnels.loopbackNotice"))
          .help(preferences.text("tunnels.loopbackNotice"))
        if let badge = session.connectionOptions.environmentBadge {
          HostEnvironmentLabel(badge: badge, compact: true)
        }
        Text(verbatim: endpoint)
          .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
          .help(Text(verbatim: endpoint))
      }.foregroundStyle(.secondary)
    }
  #endif

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    if let session = workspace.selectedSession, let model = session.tunnels {
      let target = session.target
      let rules = preferences.tunnelRules.items(for: target)
      let visible = matching(rules, model: model)
      VStack(spacing: 0) {
        HStack(spacing: 8) {
          #if os(macOS)
            if rules.isEmpty {
              sessionLabel(session)
            } else {
              ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                  filters(model, count: visible.count).frame(width: 300)
                  sessionLabel(session).frame(minWidth: 175)
                }
                VStack(alignment: .leading, spacing: 5) {
                  sessionLabel(session)
                  filters(model, count: visible.count)
                }
              }
            }
          #else
            SymbolLabel(key: "tunnels.loopbackNotice", symbol: "lock.shield").font(.caption)
          #endif
          Spacer()
          Button {
            editingRule = TunnelRule(
              id: UUID(), server: RemoteServerIdentity(target), name: "", localPort: 0,
              remoteHost: "127.0.0.1", remotePort: 3306)
          } label: {
            SymbolLabel(key: "tunnels.add", symbol: "plus")
          }
          .controlSize(.small)
          .accessibilityIdentifier("tunnels.add")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)

        if let error = model.errorKey {
          PanelNotice(key: error, close: { model.errorKey = nil })
            .padding(.horizontal, 10).padding(.bottom, 4)
        }

        Rectangle().fill(palette.border).frame(height: 1)

        if rules.isEmpty {
          EmptyPanel(
            symbol: "arrow.left.arrow.right.circle", title: "tunnels.empty",
            detail: "tunnels.emptyDetail", compact: true)
        } else if visible.isEmpty {
          FilterEmptyState(message: "tunnels.noResults", reset: resetFilters)
        } else {
          List(visible) { rule in
            tunnelRow(rule: rule, model: model, palette: palette)
              .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
          }
          .listStyle(.plain)
          .scrollContentBackground(.hidden)
        }
      }
      .confirmationDialog(
        preferences.text("tunnels.deleteTitle"),
        isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
        titleVisibility: .visible, presenting: deletion
      ) { request in
        Button(preferences.text("action.delete"), role: .destructive) {
          let rule = request.rule
          guard workspace.selectedSession?.id == request.sessionID, session.id == request.sessionID,
            preferences.tunnelRules.items(for: request.target).contains(rule)
          else { return }
          #if os(macOS)
            guard !workspace.tunnelInOtherSession(rule.id, excluding: model),
              !model.startingIDs.contains(rule.id)
            else {
              model.errorKey = "tunnels.otherSession"
              return
            }
          #endif
          do {
            try preferences.tunnelRules.remove(rule.id)
            model.stop(rule.id)
          } catch {
            model.errorKey = "storage.error.unavailable"
          }
        }
        Button(preferences.text("action.cancel"), role: .cancel) {}
      } message: { request in
        let target = request.target
        Text(
          verbatim:
            "\(request.rule.title)\n\(target.username)@\(target.host):\(target.port)\n\n\(preferences.text("tunnels.deleteDetail"))"
        )
      }
      .onChange(of: rules.isEmpty) { _, empty in if empty { resetFilters() } }
      .onChange(of: model.ruleErrors) { previous, current in
        if runningOnly && current.contains(where: { previous[$0.key] != $0.value }) {
          runningOnly = false
        }
      }
      .task(id: copiedRuleID) {
        guard copiedRuleID != nil else { return }
        do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
        copiedRuleID = nil
      }
      .sheet(item: $editingRule) { rule in
        TunnelRuleEditor(initial: rule, store: preferences.tunnelRules, model: model) {
          resetFilters()
        }
      }
      .task(id: "\(session.id.uuidString).\(model.activeCount)") {
        guard model.activeCount > 0 else { return }
        model.refreshStats()
        while !Task.isCancelled && model.activeCount > 0 {
          try? await Task.sleep(for: .seconds(1))
          guard !Task.isCancelled else { return }
          model.refreshStats()
        }
      }
    } else {
      EmptyPanel(
        symbol: "arrow.left.arrow.right.circle", title: "tunnels.disconnected",
        detail: "tunnels.emptyDetail", compact: true)
    }
  }

  private func tunnelRow(
    rule: TunnelRule, model: TunnelSessionModel, palette: WorkspacePalette
  ) -> some View {
    let active = model.activeStates[rule.id]
    let starting = model.startingIDs.contains(rule.id)
    let error = model.ruleErrors[rule.id]
    #if os(macOS)
      let shared = workspace.tunnelInOtherSession(rule.id, excluding: model)
    #else
      let shared = false
    #endif
    let status =
      active != nil
      ? "tunnels.running"
      : (starting ? "tunnels.starting" : (error == nil ? "tunnels.idle" : "tunnels.failed"))
    let tint: Color = active != nil ? .green : (starting || error != nil ? .orange : .secondary)
    let localPortDisplay =
      active.map { String($0.boundPort) }
      ?? (rule.localPort == 0 ? preferences.text("tunnels.autoPort") : String(rule.localPort))

    let route =
      rule.mode == .socks5
      ? "socks5://127.0.0.1:\(localPortDisplay)"
      : "127.0.0.1:\(localPortDisplay) → \(rule.remoteHost):\(rule.remotePort)"
    return HStack(spacing: 8) {
      Circle()
        .fill(tint)
        .frame(width: 7, height: 7)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(verbatim: rule.title)
            .font(.system(size: 13, weight: .medium))
            .lineLimit(1).truncationMode(.middle)
          Copy(status).font(.caption).foregroundStyle(error == nil ? Color.secondary : Color.orange)
            .fixedSize()
          if shared {
            Image(systemName: "rectangle.on.rectangle").foregroundStyle(.secondary)
              .help(preferences.text("tunnels.otherSession"))
              .accessibilityLabel(preferences.text("tunnels.otherSession"))
          }
          if rule.mode == .socks5 && !rule.name.isEmpty {
            Text(verbatim: "SOCKS5").font(.system(size: 11, weight: .semibold))
              .foregroundStyle(palette.accentForeground)
          }
        }
        Text(verbatim: route)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(1).truncationMode(.middle)
          .help(Text(verbatim: route))
        if let active {
          traffic(active)
        } else if let error {
          Copy(error).font(.caption).foregroundStyle(palette.warning).fixedSize(
            horizontal: false, vertical: true)
        }
      }

      Spacer(minLength: 4)

      #if os(macOS)
        if active != nil {
          IconButton(
            key: "tunnels.copyLocal",
            symbol: copiedRuleID == rule.id ? "checkmark" : "doc.on.doc"
          ) {
            copyAddress(rule, model: model, portOnly: false)
          }
          .foregroundStyle(copiedRuleID == rule.id ? .green : .secondary)
        }
      #endif

      if starting {
        ProgressView().controlSize(.small).frame(width: 24, height: 24)
      }
      if starting || active != nil {
        IconButton(key: "tunnels.stop", symbol: "stop.fill") {
          model.stop(rule.id)
        }
        .foregroundStyle(.red.opacity(0.85))
      } else {
        IconButton(
          key: error == nil ? "tunnels.start" : "action.retry",
          symbol: error == nil ? "play.fill" : "arrow.clockwise"
        ) {
          Task {
            guard let session = workspace.selectedSession, session.tunnels === model,
              preferences.tunnelRules.items(for: session.target).contains(rule)
            else { return }
            await model.start(rule, workspace: workspace)
          }
        }
        .foregroundStyle(model.isConnected ? palette.accentText : .secondary)
        .disabled(!model.isConnected)
      }

      IconButton(key: "tunnels.edit", symbol: "pencil") {
        editingRule = rule
      }
      .disabled(active != nil || starting || shared)

      IconButton(key: "action.delete", symbol: "trash") {
        guard let session = workspace.selectedSession, session.tunnels === model else { return }
        deletion = Deletion(rule: rule, sessionID: session.id, target: session.target)
      }
      .disabled(starting || shared)
    }
    #if os(macOS)
      .buttonStyle(SidebarButtonStyle())
      .contextMenu {
        if active != nil {
          Button(preferences.text("tunnels.copyLocal")) {
            copyAddress(rule, model: model, portOnly: false)
          }
          Button(preferences.text("tunnels.copyPort")) {
            copyAddress(rule, model: model, portOnly: true)
          }
        }
      }
    #else
      .buttonStyle(.borderless)
    #endif
    .padding(.vertical, 2)
  }

  #if os(macOS)
    private func copyAddress(_ rule: TunnelRule, model: TunnelSessionModel, portOnly: Bool) {
      guard workspace.selectedSession?.tunnels === model,
        let active = model.activeStates[rule.id]
      else { return }
      let address = portOnly ? String(active.boundPort) : rule.localAddress(port: active.boundPort)
      NSPasteboard.general.clearContents()
      if NSPasteboard.general.setString(address, forType: .string) { copiedRuleID = rule.id }
    }
  #endif

  private func traffic(_ active: ActiveTunnelState) -> some View {
    let totals = "↑ \(formatBytes(active.bytesSent))  ↓ \(formatBytes(active.bytesReceived))"
    let connections = "\(active.activeConnections) \(preferences.text("tunnels.connections"))"
    return ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) {
        if let sent = active.sendRate, let received = active.receiveRate {
          Text(verbatim: "↑ \(formatBytes(sent))/s  ↓ \(formatBytes(received))/s").foregroundStyle(
            .primary)
        }
        Text(verbatim: connections)
        Text(verbatim: totals)
      }.fixedSize()
      VStack(alignment: .leading, spacing: 2) {
        if let sent = active.sendRate, let received = active.receiveRate {
          Text(verbatim: "↑ \(formatBytes(sent))/s  ↓ \(formatBytes(received))/s")
        }
        Text(verbatim: "\(connections) · \(totals)")
      }
    }
    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
    .help(
      Text(
        verbatim:
          "\(preferences.text("tunnels.totalConnections")) \(active.totalConnections)\n\(totals)"))
  }

  private func formatBytes(_ value: UInt64) -> String {
    Int64(clamping: value).formatted(.byteCount(style: .file).locale(preferences.language.locale))
  }
}

private struct TunnelRuleEditor: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.colorScheme) private var scheme
  @Environment(\.dismiss) private var dismiss
  let initial: TunnelRule
  let store: TunnelRuleStore
  let model: TunnelSessionModel
  let onSaved: () -> Void
  @Environment(WorkspaceState.self) private var workspace

  @State private var name = ""
  @State private var mode: TunnelMode = .local
  @State private var localPort = ""
  @State private var remoteHost = "127.0.0.1"
  @State private var remotePort = ""
  @State private var errorKey: String?

  private var localPortNumber: UInt16? {
    let value = localPort.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? 0 : UInt16(value)
  }

  #if os(macOS)
    private var portNotice: String? {
      guard let port = localPortNumber else { return "tunnels.invalidLocalPort" }
      guard port != 0 else { return nil }
      if workspace.usesTunnelPort(port) { return "tunnels.busyPort" }
      if store.rules.contains(where: {
        $0.server == initial.server && $0.id != initial.id && $0.localPort == port
      }) {
        return "tunnels.duplicatePort"
      }
      return nil
    }
  #endif

  private var draft: TunnelRule? {
    guard let parsedLocal = localPortNumber else { return nil }
    if mode == .socks5 {
      return TunnelRule(
        id: initial.id, server: initial.server, name: name, mode: .socks5,
        localPort: parsedLocal, remoteHost: "", remotePort: 0)
    }
    guard let parsedRemote = UInt16(remotePort.trimmingCharacters(in: .whitespacesAndNewlines)),
      parsedRemote > 0
    else { return nil }
    let rule = TunnelRule(
      id: initial.id, server: initial.server, name: name, mode: .local, localPort: parsedLocal,
      remoteHost: remoteHost.replacingOccurrences(of: "。", with: "."), remotePort: parsedRemote)
    return rule.isValid ? rule : nil
  }

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    NavigationStack {
      Form {
        Section {
          Picker(preferences.text("tunnels.mode"), selection: $mode) {
            ForEach(TunnelMode.allCases) { item in
              Copy(item.titleKey).tag(item)
            }
          }
          .pickerStyle(.segmented)
          .accessibilityIdentifier("tunnels.modePicker")
          TextField(preferences.text("tunnels.name"), text: $name)
          TextField(preferences.text("tunnels.localPort"), text: $localPort)
            .autocorrectionDisabled()
          #if os(macOS)
            if let portNotice {
              HStack {
                SymbolLabel(key: portNotice, symbol: "exclamationmark.triangle")
                  .font(.caption).foregroundStyle(.orange).fixedSize(
                    horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(preferences.text("tunnels.useAutoPort")) { localPort = "" }
                  .controlSize(.small)
              }
            }
          #endif
          if mode == .local {
            TextField(preferences.text("tunnels.remoteHost"), text: $remoteHost)
              .autocorrectionDisabled()
            TextField(preferences.text("tunnels.remotePort"), text: $remotePort)
              .autocorrectionDisabled()
            if localPortNumber != nil && draft == nil {
              Copy("tunnels.invalidRemote").font(.caption).foregroundStyle(.orange)
            }
          }
        } header: {
          Copy(mode == .socks5 ? "tunnels.mode.socks5" : "tunnels.localForward")
        } footer: {
          Copy(mode == .socks5 ? "tunnels.socks5Hint" : "tunnels.localPortHint")
        }

        Section {
          if mode == .socks5 {
            HStack(spacing: 8) {
              socksPreset("SOCKS5 :1080", port: "1080")
              socksPreset("SOCKS5 :10808", port: "10808")
            }
          } else {
            HStack(spacing: 8) {
              quickPreset("MySQL", port: "3306")
              quickPreset("Redis", port: "6379")
              quickPreset("PostgreSQL", port: "5432")
              quickPreset("HTTP", port: "8080")
            }
          }
        } header: {
          Copy("tunnels.quickPresets")
        }

        if let errorKey {
          Copy(errorKey).foregroundStyle(.red)
        }
      }
      .formStyle(.grouped)
      .navigationTitle(
        preferences.text(
          store.rules.contains(where: { $0.id == initial.id }) ? "tunnels.edit" : "tunnels.add")
      )
      #if os(macOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
          VStack(spacing: 0) {
            Divider()
            HStack {
              Button(preferences.text("action.cancel")) { dismiss() }
              .buttonStyle(.bordered)
              .keyboardShortcut(.cancelAction)
              Spacer()
              Button(preferences.text("action.save")) { save() }
              .buttonStyle(.borderedProminent)
              .keyboardShortcut(.defaultAction)
              .disabled(draft == nil)
            }
            .padding(16)
          }
          .background(.bar)
        }
      #endif
    }
    #if os(macOS)
      .frame(minWidth: 460, idealWidth: 490, minHeight: 350, idealHeight: 450)
    #endif
    .tint(palette.accent)
    .preferredColorScheme(preferences.appearance.colorScheme)
    .onAppear {
      name = initial.name
      mode = initial.mode
      localPort = initial.localPort == 0 ? "" : String(initial.localPort)
      remoteHost = initial.remoteHost.isEmpty ? "127.0.0.1" : initial.remoteHost
      remotePort = initial.remotePort == 0 ? "3306" : String(initial.remotePort)
    }
  }

  private func socksPreset(_ title: String, port: String) -> some View {
    Button(title) {
      if name.isEmpty { name = title }
      localPort = port
    }
    .buttonStyle(.bordered)
    .controlSize(.small)
  }

  private func quickPreset(_ title: String, port: String) -> some View {
    Button(title) {
      if name.isEmpty { name = title }
      remoteHost = "127.0.0.1"
      remotePort = port
      if localPort.isEmpty { localPort = port }
    }
    .buttonStyle(.bordered)
    .controlSize(.small)
  }

  private func save() {
    guard let draft else { return }
    #if os(macOS)
      guard let session = workspace.selectedSession, session.tunnels === model,
        initial.server == RemoteServerIdentity(session.target),
        !model.isInUse(initial.id), !workspace.tunnelInOtherSession(initial.id, excluding: model)
      else {
        errorKey = "tunnels.changed"
        return
      }
    #endif
    do {
      try store.save(draft)
      model.clearError(initial.id)
      onSaved()
      dismiss()
    } catch {
      errorKey = "storage.error.unavailable"
    }
  }
}
