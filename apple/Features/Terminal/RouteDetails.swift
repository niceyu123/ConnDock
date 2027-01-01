#if os(macOS)
  import SwiftUI

  struct RouteDetails: View {
    private struct Timing {
      let key: String
      let value: Int
    }

    private var timings: [Timing] {
      guard session.connectionOptions.bastionMode else { return [] }
      let values: [(String, Int?)] = [
        ("jms.discoveryTime", session.discoveryMilliseconds),
        ("jms.sshReady", session.connectMilliseconds),
        ("jms.authTime", session.authenticationMilliseconds),
        ("jms.firstOutputTime", session.firstOutputMilliseconds),
        ("jms.assetWait", session.assetWaitMilliseconds),
        ("jms.directTime", session.assetReadyMilliseconds),
      ]
      return values.compactMap { key, ms in ms.map { Timing(key: key, value: $0) } }
    }

    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var receipt: UUID?
    let session: TerminalSession

    private var error: String? { session.localErrorKey ?? session.failure?.localizationKey }
    private var tunnelStatus: String {
      guard let model = session.tunnels else { return "route.unknown" }
      if model.activeStates.values.contains(where: { $0.bytesReceived > 0 || $0.bytesSent > 0 }) {
        return "route.verified"
      }
      if !model.activeStates.isEmpty { return "route.listening" }
      return model.ruleErrors.isEmpty ? "route.unknown" : "route.failed"
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          Copy("route.details").font(.title2.bold())
          Spacer()
          Button(preferences.text("route.close")) { dismiss() }.keyboardShortcut(.cancelAction)
        }
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(session.routeTargets.enumerated()), id: \.offset) { index, hop in
              LabeledContent {
                Text(verbatim: hop.compactEndpoint)
              } label: {
                Text(verbatim: String(format: preferences.text("route.hopNumber"), index + 1))
              }
            }
            LabeledContent {
              Text(verbatim: session.target.compactEndpoint)
            } label: {
              Copy("route.target")
            }
            if let asset = session.assetAddress {
              LabeledContent {
                Text(verbatim: asset)
              } label: {
                Copy("host.jumpserver.assetHost")
              }
              if let login = session.assetLogin {
                LabeledContent {
                  Text(
                    verbatim: session.jumpAsset?.accountLabel(preferences.text("jms.accountPair"))
                      ?? login)
                } label: {
                  Copy("jms.login")
                }
              }
            }
            LabeledContent {
              Copy(session.activeStage.statusKey)
            } label: {
              Copy("route.state")
            }
            if let phase = session.failureStage { Copy(phase).foregroundStyle(.secondary) }
            if let failed = session.failedHop {
              Text(verbatim: failed.compactEndpoint).foregroundStyle(.orange)
            }
            if let error { Copy(error).foregroundStyle(.orange) }
            if session.connectionOptions.bastionMode {
              LabeledContent {
                Text(
                  verbatim: session.connectionOptions.keepaliveSeconds == 0
                    ? preferences.text("jms.disabled")
                    : String(
                      format: preferences.text("monitor.seconds"),
                      Int32(session.connectionOptions.keepaliveSeconds)))
              } label: {
                Copy("jms.keepalive")
              }
              ForEach(timings, id: \.key) { timing in
                LabeledContent {
                  Text(verbatim: "\(timing.value) ms").monospacedDigit()
                } label: {
                  Copy(timing.key)
                }
              }
              if let date = session.endedAt {
                LabeledContent {
                  Text(date, style: .time)
                } label: {
                  Copy("jms.endTime")
                }
              }
            }
            if let since = session.connectedAt, session.isConnected {
              LabeledContent {
                Text(since, style: .timer).fixedSize()
              } label: {
                Copy("terminal.connectedDuration")
              }
            }
            TimelineView(.periodic(from: .now, by: 2)) { _ in
              if session.connectionOptions.bastionMode, let date = session.lastTerminalOutputAt {
                LabeledContent {
                  Text(date, style: .time)
                } label: {
                  Copy("jms.lastOutput")
                }
              }
              LabeledContent {
                Text(verbatim: "↑ \(bytes(session.sentBytes))   ↓ \(bytes(session.receivedBytes))")
              } label: {
                Copy("route.traffic")
              }
            }
            Divider()
            Copy("route.capabilities").font(.headline)
            if session.isConnected {
              capability(
                "route.shell",
                session.connectionOptions.filesOnly
                  ? "route.notRequested"
                  : (session.assetStage != nil ? session.statusKey : "route.verified"))
              capability(
                "sftp.files",
                session.files?.channelIssue
                  ?? (session.files?.openedBrowser == true ? "route.verified" : "route.unknown"))
              if let open = session.files?.firstOpenMilliseconds,
                let list = session.files?.firstListMilliseconds
              {
                Text(verbatim: String(format: preferences.text("jms.fileTiming"), open, list)).font(
                  .caption.monospacedDigit()
                ).foregroundStyle(.secondary)
              }
              capability(
                "monitor.overview",
                session.monitor?.errorKey
                  ?? (session.monitor?.latest == nil ? "route.unknown" : "route.verified"))
              capability("tunnels.title", tunnelStatus)
              Copy("route.observed").font(.caption).foregroundStyle(.secondary)
            } else {
              Copy(session.statusKey).foregroundStyle(.secondary)
            }
          }.padding(.horizontal, 3).textSelection(.enabled)
        }
        HStack {
          Button(preferences.text("route.copyReport")) {
            // Exclude addresses, identity, challenge text and all terminal output.
            var lines = [
              String(format: preferences.text("route.hopCount"), session.routeTargets.count),
              preferences.text(session.statusKey), session.failureStage.map(preferences.text),
              error.map(preferences.text), session.files?.channelIssue.map(preferences.text),
              session.monitor?.errorKey.map(preferences.text),
            ].compactMap { $0 }
            lines += timings.map { "\(preferences.text($0.key))  \($0.value) ms" }
            if let open = session.files?.firstOpenMilliseconds,
              let list = session.files?.firstListMilliseconds
            {
              lines.append(String(format: preferences.text("jms.fileTiming"), open, list))
            }
            receipt = copyToPasteboard(lines.joined(separator: "\n"))
          }
          Spacer()
          if session.isConnected {
            Button(preferences.text("ssh.recovery.check")) { session.checkTransport() }
              .disabled(!workspace.networkAvailable || session.health == .checking)
            switch session.health {
            case .uncertain: Copy("ssh.recovery.uncertain")
            case .checking: ProgressView().controlSize(.small)
            case .verified(let ms): Text(verbatim: "\(ms) ms")
            case .idle: EmptyView()
            }
          }
        }
      }.padding(20).frame(width: 540, height: 475).successFeedback($receipt)
    }

    private func bytes(_ count: Int) -> String {
      ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
    private func capability(_ key: String, _ state: String) -> some View {
      LabeledContent {
        Copy(state).foregroundStyle(state == "route.verified" ? Color.green : Color.secondary)
      } label: {
        Copy(key)
      }
    }
  }
#endif
