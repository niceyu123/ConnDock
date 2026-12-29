#if os(macOS)
  import SSHCoreBridge
  import SwiftUI

  struct BatchDeletionSheet: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    let model: RemoteFilesModel
    let batch: RemoteFilesModel.Batch
    let target: ConnectionTarget
    @State private var removed = 0
    @State private var running = false
    @State private var stopRequested = false
    @State private var failure: String?

    private var current: Bool {
      workspace.selectedSession?.files === model && model.isCurrent(batch)
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          SymbolLabel(key: "sftp.batch.delete", symbol: "trash").font(.headline)
          Spacer()
          if current, let badge = workspace.selectedSession?.connectionOptions.environmentBadge {
            HostEnvironmentLabel(badge: badge)
          }
        }
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: "\(target.username)@\(target.host):\(target.port)")
          Text(verbatim: batch.directory).foregroundStyle(.secondary)
        }
        .textSelection(.enabled).font(.callout.monospaced())
        .fixedSize(horizontal: false, vertical: true)
        List(batch.entries.indices, id: \.self) { index in
          let entry = batch.entries[index]
          HStack {
            Image(systemName: index < removed ? "checkmark.circle.fill" : symbol(entry.kind))
              .foregroundStyle(index < removed ? Color.green : Color.secondary)
            Text(verbatim: entry.name).font(.callout.monospaced())
              .fixedSize(horizontal: false, vertical: true)
          }
        }.frame(minHeight: 120, idealHeight: 216)
        if let failure {
          Copy(failure).foregroundStyle(.red)
          if removed < batch.entries.count {
            HStack {
              Copy("sftp.batch.unconfirmed")
              Text(verbatim: batch.entries[removed].name).textSelection(.enabled)
            }.font(.callout)
          }
        } else if running {
          ProgressView(value: Double(removed), total: Double(batch.entries.count))
        } else {
          Copy(current ? "sftp.deleteDetail" : "sftp.error.staleSelection")
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          Copy(running || failure != nil ? "sftp.batch.removed" : "sftp.batch.selected")
          if running || failure != nil {
            Text(removed, format: .number)
            Text(verbatim: "/")
          }
          Text(batch.entries.count, format: .number)
          Spacer()
          if running {
            Button(preferences.text("sftp.batch.stop")) { stopRequested = true }
              .disabled(stopRequested)
          } else {
            Button(preferences.text(failure == nil ? "action.cancel" : "action.done")) { dismiss() }
              .keyboardShortcut(.cancelAction)
            if failure == nil {
              Button(preferences.text("action.delete"), role: .destructive) { start() }
                .disabled(!current || model.isLoading)
            }
          }
        }.monospacedDigit()
      }
      .padding(20)
      .frame(minWidth: 460, idealWidth: 540)
      .workspaceSheetStyle()
      .interactiveDismissDisabled(running)
      .onDisappear { stopRequested = true }
    }

    private func symbol(_ kind: RemoteEntryKind) -> String {
      switch kind {
      case .directory: "folder"
      case .symlink: "link"
      default: "doc"
      }
    }

    private func start() {
      guard !running, current else { return }
      running = true
      let revision = workspace.selectionRevision
      Task {
        failure = await model.removeBatch(batch) {
          !stopRequested && workspace.selectionRevision == revision && current
        } progress: { count in
          removed = count
        }
        running = false
        if failure == nil && removed == batch.entries.count { dismiss() }
      }
    }
  }
#endif
