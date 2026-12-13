import SwiftUI

#if os(macOS)
  import AppKit
#endif

struct TransferList: View {
  @Environment(AppPreferences.self) private var preferences
  @Bindable var model: RemoteFilesModel
  @State private var filter: Filter = .all

  private enum Filter: String, CaseIterable {
    case all = "hosts.filterAll"
    case active = "sftp.queue.active"
    case attention = "sftp.queue.attention"
    case completed = "sftp.transfer.completed"

    @MainActor func includes(_ item: FileTransfer) -> Bool {
      switch self {
      case .all: true
      case .active: item.inProgress
      case .attention: item.status == .failed || item.status == .cancelled || item.needsExport
      case .completed: item.status == .completed && !item.needsExport
      }
    }
  }

  private var queuePicker: some View {
    Picker(preferences.text("sftp.transfers"), selection: $filter) {
      ForEach(Filter.allCases, id: \.self) { choice in
        let count = model.transfers.filter { choice.includes($0) }.count
        Text(verbatim: "\(preferences.text(choice.rawValue))  \(count)").tag(choice)
      }
    }
    .labelsHidden()
  }

  var body: some View {
    let transfers = model.transfers
    let visible = transfers.filter { filter.includes($0) }
    VStack(spacing: 0) {
      if transfers.isEmpty {
        EmptyPanel(
          symbol: "arrow.up.arrow.down.circle", title: "sftp.noTransfers",
          detail: "sftp.transferDetail", compact: true)
      } else {
        HStack(spacing: 10) {
          ViewThatFits(in: .horizontal) {
            queuePicker.pickerStyle(.segmented).fixedSize()
            queuePicker.pickerStyle(.menu)
          }
          .controlSize(.small)
          .accessibilityLabel(preferences.text("sftp.transfers"))
          .help(preferences.text("sftp.transferLimit"))
          Spacer(minLength: 0)
          Button(preferences.text("sftp.queue.clearCompleted")) {
            model.clearFinishedTransfers()
            if filter == .completed { filter = .all }
          }
          .controlSize(.small)
          .disabled(!transfers.contains(where: { Filter.completed.includes($0) }))
          .help(preferences.text("sftp.queue.clearHint"))
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        Divider()
        if visible.isEmpty {
          FilterEmptyState(message: "sftp.queue.empty", actionKey: "sftp.queue.showAll") {
            filter = .all
          }
        } else {
          List(visible) { transfer in
            TransferRow(model: model, transfer: transfer)
              .padding(.vertical, 4)
              .contextMenu {
                #if os(macOS)
                  if let position = model.queuePosition(transfer), position > 1 {
                    Button(preferences.text("sftp.queue.next")) { model.moveToFront(transfer) }
                  }
                  Button(preferences.text("sftp.copyFullPath")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(transfer.remotePath, forType: .string)
                  }
                #endif
                if transfer.canClear {
                  Button(preferences.text("sftp.queue.removeRecord")) {
                    model.dismissTransfer(transfer)
                  }
                }
              }
          }
          .listStyle(.plain).scrollContentBackground(.hidden)
        }
      }
    }
    .onChange(of: transfers.isEmpty) { _, empty in if empty { filter = .all } }
  }
}

private struct CapsuleProgressBar: View {
  @Environment(\.colorScheme) private var scheme
  let progress: Double?
  let tint: Color
  var height: CGFloat = 3.5

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    GeometryReader { geo in
      ZStack(alignment: .leading) {
        Capsule()
          .fill(palette.border.opacity(0.65))
        if let progress {
          let clamped = min(max(progress, 0), 1)
          Capsule()
            .fill(tint)
            .frame(width: max(clamped > 0 ? height : 0, geo.size.width * clamped))
            .animation(.easeOut(duration: 0.15), value: clamped)
        } else {
          Capsule()
            .fill(tint.opacity(0.6))
            .frame(width: geo.size.width * 0.35)
        }
      }
    }
    .frame(height: height)
  }
}

struct FloatingTransferToast: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.colorScheme) private var scheme
  let model: RemoteFilesModel
  let transfer: FileTransfer
  let activeCount: Int
  let onShowAll: () -> Void
  @State private var confirmOverwrite = false

  @State private var dismissed = false
  private var isRunning: Bool { transfer.inProgress }

  private var statusSymbol: String {
    switch transfer.status {
    case .completed:
      "checkmark.circle.fill"
    case .failed, .cancelled:
      "exclamationmark.triangle.fill"
    default:
      transfer.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
    }
  }

  private var statusColor: Color {
    switch transfer.status {
    case .completed: .green
    case .failed, .cancelled: .orange
    default: WorkspacePalette(scheme: scheme).accentText
    }
  }

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    VStack(alignment: .leading, spacing: 7) {
      HStack(spacing: 8) {
        Image(systemName: statusSymbol)
          .font(.system(size: 13.5))
          .foregroundStyle(statusColor)
          .accessibilityLabel(
            preferences.text(transfer.direction == .upload ? "action.upload" : "action.download"))

        VStack(alignment: .leading, spacing: 1.5) {
          Text(verbatim: transfer.name)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.middle)

          HStack(spacing: 4) {
            Copy(transfer.needsExport ? "sftp.queue.pendingSave" : transfer.status.key)
              .accessibilityIdentifier("sftp.transfer.\(transfer.status.rawValue)")
            if isRunning, let rate = transfer.bytesPerSecond, rate.isFinite, rate > 0 {
              Text(verbatim: "·")
              Text(
                verbatim:
                  "\(formatTransferBytes(UInt64(min(rate, Double(Int64.max))), locale: preferences.language.locale))/s"
              )
            } else if transfer.bytesTransferred > 0 {
              Text(verbatim: "·")
              Text(
                verbatim: formatTransferBytes(
                  transfer.bytesTransferred, locale: preferences.language.locale))
            }
            if isRunning, let fraction = transfer.fractionCompleted {
              Text(verbatim: "·")
              Text(fraction, format: .percent.precision(.fractionLength(0)))
            }
          }
          .font(.system(size: 11).monospacedDigit())
          .foregroundStyle(.secondary)
          .lineLimit(1)
        }

        Spacer(minLength: 4)

        HStack(spacing: 4) {
          if isRunning {
            IconButton(key: "action.cancel", symbol: "xmark.circle") { model.cancel(transfer) }
              .disabled(transfer.status == .cancelling || transfer.status == .finishing)
          } else if transfer.status == .failed || transfer.status == .cancelled {
            Button(preferences.text(transfer.canOverwrite ? "sftp.overwriteRetry" : "action.retry"))
            {
              if transfer.canOverwrite { confirmOverwrite = true } else { model.retry(transfer) }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(!model.isConnected || !transfer.canRetry)
          } else if let savedURL = transfer.savedLocalURL {
            #if os(macOS)
              Button {
                NSWorkspace.shared.activateFileViewerSelecting([savedURL])
              } label: {
                Image(systemName: "folder")
                  .font(.system(size: 11, weight: .medium))
                  .frame(width: 22, height: 22)
              }
              .buttonStyle(.plain)
              .foregroundStyle(.secondary)
              .help(preferences.text("sftp.revealInFinder"))
              .accessibilityLabel(preferences.text("sftp.revealInFinder"))
              .accessibilityIdentifier("sftp.revealInFinder")
            #endif
          } else if let url = transfer.downloadedURL {
            SaveDownloadedFile(url: url) { transfer.didExport(to: $0) }
          }

          Button {
            onShowAll()
          } label: {
            Image(systemName: "list.bullet")
              .font(.system(size: 11, weight: .medium))
              .frame(width: 22, height: 22)
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .help(preferences.text("sftp.showTransfers"))
          .accessibilityLabel(preferences.text("sftp.showTransfers"))
          .accessibilityIdentifier("sftp.showTransfers")

          if activeCount == 0 {
            Button {
              dismissed = true
            } label: {
              Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(preferences.text("action.close"))
            .accessibilityLabel(preferences.text("action.close"))
          }
        }
      }

      if isRunning {
        if let progress = transfer.fractionCompleted {
          CapsuleProgressBar(progress: progress, tint: statusColor, height: 3)
            .accessibilityLabel(transfer.name)
            .accessibilityIdentifier("sftp.transferProgress")
        } else {
          CapsuleProgressBar(progress: nil, tint: statusColor, height: 3)
            .accessibilityLabel(preferences.text(transfer.status.key))
        }
      }

      if let error = transfer.errorKey {
        Copy(error)
          .font(.system(size: 10.5))
          .foregroundStyle(.orange)
          .lineLimit(2)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .frame(width: 316)
    .background(palette.raised, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 11, style: .continuous)
        .strokeBorder(palette.border, lineWidth: 0.85)
    }
    .shadow(
      color: Color.black.opacity(scheme == .dark ? 0.42 : 0.12),
      radius: 10, x: 0, y: 4
    )
    .opacity(dismissed ? 0 : 1)
    .allowsHitTesting(!dismissed)
    .accessibilityHidden(dismissed)
    .task(id: transfer.status == .completed && !transfer.needsExport) {
      dismissed = false
      guard transfer.status == .completed && !transfer.needsExport else { return }
      do { try await Task.sleep(for: .seconds(3)) } catch { return }
      guard !Task.isCancelled, transfer.status == .completed, !transfer.needsExport else { return }
      withAnimation(.easeOut(duration: 0.18)) { dismissed = true }
    }
    .confirmationDialog(
      preferences.text("sftp.overwriteTitle"), isPresented: $confirmOverwrite,
      titleVisibility: .visible
    ) {
      Button(preferences.text("sftp.overwrite"), role: .destructive) {
        model.retry(transfer, overwrite: true)
      }
    } message: {
      Text(verbatim: transfer.remotePath)
      Copy("sftp.overwriteDetail")
    }
  }
}

private func formatTransferBytes(_ bytes: UInt64, locale: Locale) -> String {
  Int64(clamping: bytes).formatted(.byteCount(style: .file).locale(locale))
}

private struct TransferRow: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.colorScheme) private var scheme
  let model: RemoteFilesModel
  let transfer: FileTransfer
  @State private var confirmOverwrite = false

  private var isRunning: Bool { transfer.status.isActive }

  private var barTint: Color {
    switch transfer.status {
    case .completed: .green
    case .failed, .cancelled: .orange
    default: WorkspacePalette(scheme: scheme).accentText
    }
  }

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 10) {
        ZStack {
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(palette.raised)
            .frame(width: 28, height: 28)
          Image(systemName: transfer.direction == .upload ? "arrow.up" : "arrow.down")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(barTint)
        }
        .accessibilityLabel(
          preferences.text(transfer.direction == .upload ? "action.upload" : "action.download"))

        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: transfer.name)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .truncationMode(.middle)
            .help(Text(verbatim: transfer.remotePath))

          HStack(spacing: 5) {
            Text(verbatim: byteCount(transfer.bytesTransferred))
            if let total = transfer.totalBytes {
              Text(verbatim: "/")
              Text(verbatim: byteCount(total))
            }
            if isRunning, let rate = transfer.bytesPerSecond, rate.isFinite, rate > 0 {
              Text(verbatim: "·")
              Text(verbatim: "\(byteCount(UInt64(min(rate, Double(Int64.max)))))/s")
            }
            if isRunning, let remaining = transfer.estimatedRemainingSeconds, remaining.isFinite,
              remaining >= 1
            {
              Text(verbatim: "·")
              Text(verbatim: etaString(remaining))
            }
          }
          .font(.system(size: 11).monospacedDigit())
          .foregroundStyle(.secondary)
          .lineLimit(1)
        }

        Spacer(minLength: 8)

        if let progress = transfer.fractionCompleted {
          HStack(spacing: 6) {
            CapsuleProgressBar(progress: progress, tint: barTint, height: 4)
              .frame(minWidth: 40, idealWidth: 90, maxWidth: 116)
              .accessibilityLabel(transfer.name)
              .accessibilityIdentifier("sftp.transferProgress")
            Text(progress, format: .percent.precision(.fractionLength(0)))
              .font(.system(size: 11).monospacedDigit())
              .foregroundStyle(.secondary)
              .frame(width: 34, alignment: .trailing)
          }
        } else if isRunning {
          CapsuleProgressBar(progress: nil, tint: barTint, height: 4)
            .frame(minWidth: 40, idealWidth: 90, maxWidth: 116)
            .accessibilityLabel(preferences.text(transfer.status.key))
        }

        Copy(transfer.needsExport ? "sftp.queue.pendingSave" : transfer.status.key)
          .font(.system(size: 11))
          .foregroundStyle(
            transfer.needsExport || transfer.status == .failed
              ? Color.orange : (transfer.status == .completed ? Color.green : Color.secondary)
          )
          .frame(minWidth: 46, alignment: .trailing)
          .accessibilityIdentifier("sftp.transfer.\(transfer.status.rawValue)")

        #if os(macOS)
          if let position = model.queuePosition(transfer) {
            Text(verbatim: "#\(position)").font(.caption.monospacedDigit()).foregroundStyle(
              .secondary)
            if position > 1 {
              IconButton(key: "sftp.queue.next", symbol: "arrow.up.to.line") {
                model.moveToFront(transfer)
              }.buttonStyle(.plain)
            }
          }
        #endif
        if transfer.inProgress {
          IconButton(key: "action.cancel", symbol: "xmark.circle") { model.cancel(transfer) }
            .disabled(transfer.status == .cancelling || transfer.status == .finishing)
        } else if transfer.status == .failed || transfer.status == .cancelled {
          Button(preferences.text(transfer.canOverwrite ? "sftp.overwriteRetry" : "action.retry")) {
            if transfer.canOverwrite { confirmOverwrite = true } else { model.retry(transfer) }
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .disabled(!model.isConnected || !transfer.canRetry)
        } else if let savedURL = transfer.savedLocalURL {
          #if os(macOS)
            Button(preferences.text("sftp.revealInFinder")) {
              NSWorkspace.shared.activateFileViewerSelecting([savedURL])
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .accessibilityIdentifier("sftp.revealInFinder")
          #endif
        } else if let url = transfer.downloadedURL {
          SaveDownloadedFile(url: url) { transfer.didExport(to: $0) }
        }
      }
      .buttonStyle(.borderless)

      if let error = transfer.errorKey {
        Copy(error)
          .font(.caption)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 38)
      }
    }
    .confirmationDialog(
      preferences.text("sftp.overwriteTitle"), isPresented: $confirmOverwrite,
      titleVisibility: .visible
    ) {
      Button(preferences.text("sftp.overwrite"), role: .destructive) {
        model.retry(transfer, overwrite: true)
      }
    } message: {
      Text(verbatim: transfer.remotePath)
      Copy("sftp.overwriteDetail")
    }
  }

  private func byteCount(_ bytes: UInt64) -> String {
    Int64(clamping: bytes).formatted(.byteCount(style: .file).locale(preferences.language.locale))
  }

  private func etaString(_ seconds: TimeInterval) -> String {
    let formatter = DateComponentsFormatter()
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = preferences.language.locale
    formatter.calendar = calendar
    formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
    formatter.maximumUnitCount = 2
    formatter.unitsStyle = .abbreviated
    return formatter.string(from: seconds) ?? ""
  }
}
