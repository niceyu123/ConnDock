import SwiftUI

#if os(macOS)
  import AppKit
#endif

struct TunnelsPanel: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  @State private var editingRule: TunnelRule?
  @State private var copiedRuleID: UUID?

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    if let session = workspace.selectedSession, let model = session.tunnels {
      let target = session.target
      let rules = preferences.tunnelRules.items(for: target)
      VStack(spacing: 0) {
        HStack(spacing: 8) {
          HStack(spacing: 5) {
            Image(systemName: "lock.shield")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
            Copy("tunnels.loopbackNotice")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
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
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Copy(error).font(.caption).foregroundStyle(.orange)
            Spacer()
            Button {
              model.errorKey = nil
            } label: {
              Image(systemName: "xmark").font(.caption2)
            }
            .buttonStyle(.plain)
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 5)
          .background(Color.orange.opacity(0.08))
        }

        Rectangle().fill(palette.border).frame(height: 1)

        if rules.isEmpty {
          EmptyPanel(
            symbol: "arrow.left.arrow.right.circle", title: "tunnels.empty",
            detail: "tunnels.emptyDetail", compact: true)
        } else {
          List(rules) { rule in
            tunnelRow(rule: rule, model: model, palette: palette)
              .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
          }
          .listStyle(.plain)
          .scrollContentBackground(.hidden)
        }
      }
      .sheet(item: $editingRule) { rule in
        TunnelRuleEditor(initial: rule, store: preferences.tunnelRules)
      }
      .task(id: "\(session.id.uuidString).\(model.activeCount)") {
        guard model.activeCount > 0 else { return }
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
    let localPortDisplay =
      active.map { String($0.boundPort) }
      ?? (rule.localPort == 0 ? preferences.text("tunnels.autoPort") : String(rule.localPort))

    return HStack(spacing: 10) {
      Circle()
        .fill(active != nil ? Color.green : Color.secondary.opacity(0.4))
        .frame(width: 7, height: 7)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(verbatim: rule.title)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
          Text(verbatim: "127.0.0.1:\(localPortDisplay) → \(rule.remoteHost):\(rule.remotePort)")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 4))
            .lineLimit(1)
        }

        if let active {
          HStack(spacing: 8) {
            Text(verbatim: "↑ \(formatBytes(active.bytesSent))")
            Text(verbatim: "↓ \(formatBytes(active.bytesReceived))")
            Text(verbatim: "·")
            Text(
              verbatim:
                "\(active.activeConnections) \(preferences.text("tunnels.connections"))"
            )
          }
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundStyle(.secondary)
        }
      }

      Spacer(minLength: 4)

      #if os(macOS)
        if let active {
          IconButton(
            key: "tunnels.copyLocal",
            symbol: copiedRuleID == rule.id ? "checkmark" : "doc.on.doc"
          ) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("127.0.0.1:\(active.boundPort)", forType: .string)
            copiedRuleID = rule.id
            Task {
              try? await Task.sleep(for: .seconds(1.4))
              if copiedRuleID == rule.id { copiedRuleID = nil }
            }
          }
          .foregroundStyle(copiedRuleID == rule.id ? .green : .secondary)
        }
      #endif

      if starting {
        ProgressView().controlSize(.small).frame(width: 24, height: 24)
      } else if active != nil {
        IconButton(key: "tunnels.stop", symbol: "stop.fill") {
          model.stop(rule.id)
        }
        .foregroundStyle(.red.opacity(0.85))
      } else {
        IconButton(key: "tunnels.start", symbol: "play.fill") {
          Task { await model.start(rule) }
        }
        .foregroundStyle(model.isConnected ? palette.accent : .secondary)
        .disabled(!model.isConnected)
      }

      IconButton(key: "commands.edit", symbol: "pencil") {
        editingRule = rule
      }
      .disabled(active != nil || starting)

      IconButton(key: "action.delete", symbol: "trash") {
        model.stop(rule.id)
        do { try preferences.tunnelRules.remove(rule.id) } catch {
          model.errorKey = "storage.error.unavailable"
        }
      }
    }
    .buttonStyle(.borderless)
    .padding(.vertical, 2)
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

  @State private var name = ""
  @State private var localPort = ""
  @State private var remoteHost = "127.0.0.1"
  @State private var remotePort = ""
  @State private var errorKey: String?

  private var draft: TunnelRule? {
    let parsedLocal: UInt16
    let trimmedLocal = localPort.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedLocal.isEmpty {
      parsedLocal = 0
    } else if let value = UInt16(trimmedLocal) {
      parsedLocal = value
    } else {
      return nil
    }
    guard let parsedRemote = UInt16(remotePort.trimmingCharacters(in: .whitespacesAndNewlines)),
      parsedRemote > 0
    else { return nil }
    let rule = TunnelRule(
      id: initial.id, server: initial.server, name: name, localPort: parsedLocal,
      remoteHost: remoteHost.replacingOccurrences(of: "。", with: "."), remotePort: parsedRemote)
    return rule.isValid ? rule : nil
  }

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    NavigationStack {
      Form {
        Section {
          TextField(preferences.text("tunnels.name"), text: $name)
          TextField(preferences.text("tunnels.localPort"), text: $localPort)
            .autocorrectionDisabled()
          TextField(preferences.text("tunnels.remoteHost"), text: $remoteHost)
            .autocorrectionDisabled()
          TextField(preferences.text("tunnels.remotePort"), text: $remotePort)
            .autocorrectionDisabled()
        } header: {
          Copy("tunnels.localForward")
        } footer: {
          Copy("tunnels.localPortHint")
        }

        Section {
          HStack(spacing: 8) {
            quickPreset("MySQL", port: "3306")
            quickPreset("Redis", port: "6379")
            quickPreset("PostgreSQL", port: "5432")
            quickPreset("HTTP", port: "8080")
          }
        } header: {
          Copy("tunnels.quickPresets")
        }

        if let errorKey {
          Copy(errorKey).foregroundStyle(.red)
        }
      }
      .formStyle(.grouped)
      .navigationTitle(preferences.text("tunnels.add"))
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
            .padding(14)
          }
          .background(.bar)
        }
      #endif
    }
    #if os(macOS)
      .frame(width: 440, height: 390)
    #endif
    .tint(palette.accent)
    .preferredColorScheme(preferences.appearance.colorScheme)
    .onAppear {
      name = initial.name
      localPort = initial.localPort == 0 ? "" : String(initial.localPort)
      remoteHost = initial.remoteHost
      remotePort = String(initial.remotePort)
    }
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
    do {
      try store.save(draft)
      dismiss()
    } catch {
      errorKey = "storage.error.unavailable"
    }
  }
}
