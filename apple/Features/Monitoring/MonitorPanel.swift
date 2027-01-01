import Charts
import SSHCoreBridge
import SwiftUI

#if os(macOS)
  import AppKit
#endif

struct MonitorPanel: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.workspacePalette) private var palette
  @State private var detailsExpanded = false

  var body: some View {
    let session = workspace.selectedSession
    let target =
      session?.target ?? workspace.selectedHostID.flatMap { workspace.library?.host($0)?.target }

    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Image(systemName: "server.rack")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text(preferences.text("monitor.inspector"))
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        #if os(macOS)
          IconButton(key: "layout.hideInspector", symbol: "chevron.right", macSize: 24) {
            preferences.inspectorVisible = false
          }
          .buttonStyle(SidebarButtonStyle())
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("monitor.hideInspector")
        #endif
      }
      .padding(.horizontal, 10)
      .frame(height: 34)

      Rectangle().fill(palette.border).frame(height: 1)

      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          if let target {
            #if os(macOS)
              DisclosureGroup(isExpanded: $detailsExpanded) {
                if detailsExpanded {
                  ServerInfoCard(session: session, target: target, palette: palette)
                    .id(session?.id ?? workspace.selectedHostID)
                }
              } label: {
                if detailsExpanded {
                  Copy("monitor.details")
                } else {
                  VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                      HostGlyph(title: target.title, options: session?.connectionOptions)
                      Text(verbatim: target.title).fontWeight(.semibold)
                      Spacer(minLength: 0)
                      if session?.isConnected == true {
                        Circle().fill(palette.success).frame(width: 6, height: 6)
                          .accessibilityLabel(preferences.text("ssh.state.connected"))
                      }
                    }
                    Text(verbatim: session?.displayEndpoint ?? target.compactEndpoint)
                      .font(.caption.monospaced()).foregroundStyle(.secondary)
                    if let system = session?.monitor?.latest?.system, !system.isEmpty {
                      Text(verbatim: system).font(.caption).foregroundStyle(.secondary)
                    }
                  }
                  .lineLimit(1).truncationMode(.middle)
                  .padding(10)
                  .background(palette.canvas, in: RoundedRectangle(cornerRadius: 8))
                  .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
                }
              }
              .font(.callout)
              .help(preferences.text("monitor.details"))
            #else
              ServerInfoCard(session: session, target: target, palette: palette)
            #endif
          }
          if let session, session.isConnected, let model = session.monitor {
            LiveMonitorContent(
              model: model, bastionMode: session.connectionOptions.bastionMode
            ).monospacedDigit().id(session.id)
          } else if let session, session.jumpAsset?.viaMenu == true, session.isConnected {
            Copy("jms.menuServices").font(.callout).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
            if let id = session.sourceHostID, let asset = session.jumpAsset {
              Button(preferences.text("jms.edit")) {
                workspace.assetBrowser = .init(id: id, selection: asset.id)
              }
            }
          } else {
            EmptyPanel(
              symbol: "waveform.path.ecg", title: "monitor.inspector",
              detail: "monitor.connectToCollect", compact: true
            )
            .padding(.vertical, 16)
          }
        }
        .padding(10)
      }
      #if os(macOS)
        Rectangle().fill(palette.border).frame(height: 1)
        Button(action: preferences.showInspectorOverview) {
          HStack(spacing: 6) {
            Image(systemName: "waveform.path.ecg")
            Copy("monitor.overview")
            Spacer()
            Image(systemName: "chevron.right")
          }
          .font(.callout.weight(.medium)).foregroundStyle(palette.accentForeground)
          .padding(.horizontal, 10).frame(height: 30)
        }
        .buttonStyle(SidebarButtonStyle())
        .padding(5)
        .accessibilityIdentifier("monitor.inspectorOverview")
      #endif
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .background(palette.panel)
  }
}

private struct ServerInfoCard: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @State private var copiedHost: UUID?
  let session: TerminalSession?
  let target: ConnectionTarget?
  let palette: WorkspacePalette

  var body: some View {
    let isConnected = session?.isConnected == true
    let isConnecting = session?.isActive == true && !isConnected
    let dotColor: Color =
      isConnected ? .green : isConnecting ? palette.warning : .secondary.opacity(0.45)

    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        ZStack {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(palette.raised)
            .overlay {
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.75)
                .allowsHitTesting(false)
            }
            .frame(width: 32, height: 32)
          Image(systemName: "desktopcomputer")
            .font(.system(size: 14))
            .foregroundStyle(isConnected ? palette.accentText : .secondary)
        }
        .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: target?.title ?? preferences.text("monitor.noServer"))
            .font(.system(size: 12.5, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
          HStack(spacing: 4) {
            Circle().fill(dotColor).frame(width: 6, height: 6)
            Copy(session?.statusKey ?? "terminal.disconnected")
              .font(.system(size: 11))
              .foregroundStyle(isConnected ? .green : .secondary)
          }
        }
        Spacer(minLength: 0)
      }

      Rectangle().fill(palette.border.opacity(0.75)).frame(height: 1)

      VStack(spacing: 5) {
        HStack(spacing: 4) {
          Copy("monitor.host").foregroundStyle(.secondary)
          Spacer(minLength: 4)
          if let target {
            let endpoint = "\(target.host):\(target.port)"
            Text(verbatim: endpoint)
              .font(.system(size: 11, design: .monospaced))
              .lineLimit(1)
              .truncationMode(.middle)
              .textSelection(.enabled)
            #if os(macOS)
              Button {
                copiedHost = copyToPasteboard(target.host)
              } label: {
                Image(systemName: copiedHost != nil ? "checkmark" : "doc.on.doc")
                  .font(.system(size: 11))
                  .foregroundStyle(copiedHost != nil ? palette.success : .secondary)
                  .frame(width: 24, height: 24)
                  .contentTransition(.symbolEffect(.replace))
                  .animation(WorkspaceMotion.selection, value: copiedHost != nil)
              }
              .buttonStyle(SidebarButtonStyle())
              .successFeedback($copiedHost, showNotice: false)
              .accessibilityLabel(preferences.text("monitor.copyHost"))
              .accessibilityValue(copiedHost != nil ? preferences.text("action.copied") : "")
              .help(preferences.text("monitor.copyHost"))
            #endif
          } else {
            Text(verbatim: "--").foregroundStyle(.secondary)
          }
        }
        .font(.system(size: 11))

        #if os(macOS)
          if let session, !session.isConnectionTest {
            connectionDetails(session)
          }
        #endif
        if let monitor = session?.monitor, let latest = monitor.latest {
          compactInfoRow("monitor.os", value: latest.system)
          compactInfoRow("monitor.uptime", value: uptime(latest.uptimeSeconds))
          if let ms = monitor.lastSampleDurationMs {
            compactInfoRow("monitor.sampleDuration", value: "\(ms) ms")
          }
        }
      }
    }
    .padding(.vertical, 6)
  }

  #if os(macOS)
    @ViewBuilder private func connectionDetails(_ session: TerminalSession) -> some View {
      @Bindable var session = session
      if let remoteTitle = session.remoteTitle, remoteTitle != session.target.title {
        Text(verbatim: remoteTitle).lineLimit(1).truncationMode(.middle)
          .help(Text(verbatim: remoteTitle))
      }
      if session.connectionOptions.bastionMode || !session.connectionOptions.route.isEmpty {
        Button(preferences.text("route.details")) {
          workspace.detailTab = .init(id: workspace.selection)
        }
        .buttonStyle(.link)
      }
      if session.isConnected, let since = session.connectedAt {
        HStack {
          Copy("terminal.connectedDuration").foregroundStyle(.secondary)
          Spacer()
          Text(since, style: .timer).monospacedDigit()
        }
      }
      if let elapsed = session.connectMilliseconds {
        compactInfoRow("ssh.recovery.elapsed", value: "\(elapsed) ms")
      }
      if session.isConnected {
        Divider()
        HStack(spacing: 4) {
          Group {
            switch session.health {
            case .idle: Copy("ssh.recovery.check")
            case .checking:
              ProgressView().controlSize(.mini)
              Copy("ssh.state.checkingConnection")
            case .verified(let milliseconds):
              Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
              Copy("ssh.recovery.roundTrip")
              Text(verbatim: "\(milliseconds) ms")
            case .uncertain:
              SymbolLabel(key: "ssh.recovery.uncertain", symbol: "exclamationmark.triangle")
                .foregroundStyle(palette.warning)
            }
          }
          Spacer(minLength: 2)
          IconButton(key: "ssh.recovery.check", symbol: "arrow.clockwise", macSize: 24) {
            session.checkTransport()
          }
          .buttonStyle(SidebarButtonStyle())
          .disabled(session.health == .checking)
        }
        if let date = session.checkedAt {
          HStack {
            Copy("ssh.recovery.checkedAt")
            Spacer()
            Text(
              date, format: .dateTime.hour().minute().second().locale(preferences.language.locale))
          }.foregroundStyle(.secondary)
        }
        if session.autoReconnect || workspace.allowsReconnect(session) {
          Toggle(preferences.text("ssh.recovery.auto"), isOn: $session.autoReconnect)
            .toggleStyle(.switch).controlSize(.small)
          Copy("ssh.recovery.autoDetail").foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  #endif

  private func uptime(_ seconds: Double) -> String {
    DurationDisplay.uptime.string(seconds, language: preferences.language)
      ?? preferences.text("common.unavailable")
  }

  private func compactInfoRow(_ key: String, value: String? = nil) -> some View {
    HStack {
      Copy(key).foregroundStyle(.secondary)
      Spacer(minLength: 6)
      if let value {
        Text(verbatim: value)
          .lineLimit(1)
          .truncationMode(.middle)
          .textSelection(.enabled)
      } else {
        Text(verbatim: "--").foregroundStyle(.secondary)
      }
    }
    .font(.system(size: 11))
  }
}

private func networkRateBadge(
  symbol: String, color: Color, text: String, palette: WorkspacePalette
) -> some View {
  HStack(spacing: 5) {
    Image(systemName: symbol)
      .font(.system(size: 8.5, weight: .bold))
      .foregroundStyle(color)
      .frame(width: 16, height: 16)
      .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
    Text(verbatim: text).lineLimit(1)
  }
  .font(.system(size: 11).monospacedDigit())
  .frame(maxWidth: .infinity, alignment: .leading)
  .padding(.horizontal, 5).padding(.vertical, 3.5)
  .background(palette.panel, in: RoundedRectangle(cornerRadius: 6))
}

struct MonitorGrid: View {
  var body: some View {
    Canvas { context, size in
      for i in 1...3 {
        let y = size.height * CGFloat(i) / 4
        var line = Path()
        line.move(to: CGPoint(x: 0, y: y))
        line.addLine(to: CGPoint(x: size.width, y: y))
        context.stroke(
          line, with: .color(.secondary.opacity(0.23)),
          style: StrokeStyle(lineWidth: 0.65, dash: [2, 4]))
      }
    }.allowsHitTesting(false).accessibilityHidden(true)
  }
}

enum MetricKind: String, CaseIterable {
  case cpu, memory, disk, network
  var key: String { "monitor.\(rawValue)" }
  var symbol: String {
    switch self {
    case .cpu: "cpu"
    case .memory: "memorychip"
    case .disk: "internaldrive"
    case .network: "network"
    }
  }
  func baseColor(_ palette: WorkspacePalette) -> Color {
    switch self {
    case .cpu: return palette.accentForeground
    case .memory: return palette.success
    case .disk: return palette.violet
    case .network:
      return palette.scheme == .light
        ? Color(red: 0.06, green: 0.41, blue: 0.47)
        : Color(red: 0.30, green: 0.78, blue: 0.80)
    }
  }
  func percent(_ metrics: ServerMetrics?) -> Double? {
    guard self != .network, let metrics, let raw = value(metrics), raw.isFinite else { return nil }
    return min(100, max(0, raw))
  }
  func alertColor(for percent: Double?, palette: WorkspacePalette) -> Color? {
    guard self != .network, let percent else { return nil }
    if percent >= 90 { return palette.critical }
    if percent >= 75 { return palette.warning }
    return nil
  }
  func value(_ metrics: ServerMetrics) -> Double? {
    switch self {
    case .cpu: metrics.cpuPercent
    case .memory:
      metrics.memoryTotal == 0
        ? nil : Double(metrics.memoryUsed) / Double(metrics.memoryTotal) * 100
    case .disk: metrics.diskTotal == 0 ? nil : metrics.diskPercent
    case .network: metrics.receiveBytesPerSecond
    }
  }
}

struct SparklineSample: Identifiable {
  let id: Int
  let value: Double
}

struct NetworkSample: Identifiable {
  let id: String
  let index: Int
  let series: String
  let bytesPerSecond: Double
}

// History is append-only until disconnect. Each new point has a unique ID,
// including when the oldest point falls out of the fixed-size window.
@MainActor final class MonitorChartCache {
  private var lastID: UUID?
  private var limit = 0
  private(set) var cpu: [SparklineSample] = []
  private(set) var memory: [SparklineSample] = []
  private(set) var disk: [SparklineSample] = []
  private(set) var network: [NetworkSample] = []

  static func index(of id: UUID, in history: [MonitorPoint], limit: Int) -> Int? {
    let slice = history.suffix(limit)
    return slice.firstIndex { $0.id == id }.map { $0 - slice.startIndex }
  }

  func update(history: [MonitorPoint], limit: Int) {
    guard lastID != history.last?.id || self.limit != limit else { return }
    lastID = history.last?.id
    self.limit = limit
    cpu.removeAll(keepingCapacity: true)
    memory.removeAll(keepingCapacity: true)
    disk.removeAll(keepingCapacity: true)
    network.removeAll(keepingCapacity: true)
    for (index, point) in history.suffix(limit).enumerated() {
      let metrics = point.metrics
      if let value = MetricKind.cpu.percent(metrics) {
        cpu.append(SparklineSample(id: index, value: value))
      }
      if let value = MetricKind.memory.percent(metrics) {
        memory.append(SparklineSample(id: index, value: value))
      }
      if let value = MetricKind.disk.percent(metrics) {
        disk.append(SparklineSample(id: index, value: value))
      }
      if let rx = metrics.receiveBytesPerSecond, rx.isFinite {
        network.append(
          NetworkSample(id: "rx-\(index)", index: index, series: "rx", bytesPerSecond: max(0, rx)))
      }
      if let tx = metrics.transmitBytesPerSecond, tx.isFinite {
        network.append(
          NetworkSample(id: "tx-\(index)", index: index, series: "tx", bytesPerSecond: max(0, tx)))
      }
    }
  }
}

struct MonitorVisibility: ViewModifier {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.scenePhase) private var scenePhase
  let model: ServerMonitorModel
  let surface: ServerMonitorModel.Surface

  func body(content: Content) -> some View {
    content
      .onAppear {
        model.intervalSeconds = preferences.monitorInterval
        model.setForeground(scenePhase == .active)
        model.setVisible(true, on: surface)
      }
      .onChange(of: preferences.monitorInterval) { _, seconds in model.intervalSeconds = seconds }
      .onDisappear { model.setVisible(false, on: surface) }
      .onChange(of: scenePhase) { _, value in model.setForeground(value == .active) }
  }
}

struct LiveMonitorContent: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.workspacePalette) private var palette
  @Bindable var model: ServerMonitorModel
  var bastionMode = false
  @State private var charts = MonitorChartCache()
  @State private var sampleLimit = 36
  @State private var hoveredID: UUID?

  private func intervalLabel(_ seconds: Int) -> String {
    String(format: preferences.text("monitor.seconds"), Int32(seconds))
  }

  var body: some View {
    let index = hoveredID.flatMap {
      MonitorChartCache.index(of: $0, in: model.history, limit: sampleLimit)
    }
    let selected = index.map { model.history[max(0, model.history.count - sampleLimit) + $0] }
    charts.update(history: model.history, limit: sampleLimit)
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(preferences.text("monitor.resources"))
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        Menu {
          Section(preferences.text("monitor.interval")) {
            Picker(
              preferences.text("monitor.interval"),
              selection: Binding(
                get: { preferences.monitorInterval }, set: { preferences.monitorInterval = $0 }
              )
            ) {
              ForEach(AppPreferences.monitorIntervals, id: \.self) { seconds in
                Text(verbatim: intervalLabel(seconds)).tag(seconds)
              }
            }.pickerStyle(.inline)
          }
          Section(preferences.text("monitor.sampleRange")) {
            Picker(preferences.text("monitor.sampleRange"), selection: $sampleLimit) {
              ForEach([12, 36, 120], id: \.self) { limit in
                Text(limit, format: .number).tag(limit)
              }
            }.pickerStyle(.inline)
          }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "timer")
            Text(verbatim: intervalLabel(preferences.monitorInterval)).font(
              .caption.monospacedDigit())
          }
        }
        .fixedSize()
        .help(preferences.text("monitor.options"))
        .accessibilityLabel(preferences.text("monitor.options"))
        if model.errorKey == nil && (!model.isPaused || model.latest != nil) {
          IconButton(
            key: model.isPaused ? "monitor.resume" : "monitor.pause",
            symbol: model.isPaused ? "play.circle" : "pause.circle"
          ) { model.togglePaused() }
          #if os(macOS)
            .buttonStyle(SidebarButtonStyle())
          #else
            .buttonStyle(.plain)
          #endif
          .font(.system(size: 14))
          .foregroundStyle(model.isPaused ? .orange : .secondary)
          .accessibilityIdentifier("monitor.togglePause")
        }
      }
      if let error = model.errorKey {
        PanelNotice(key: resolvedErrorKey(error), retry: { model.retry() })
          .accessibilityIdentifier("monitor.error")
      }
      if model.isPaused && model.latest == nil && model.errorKey == nil {
        VStack(alignment: .leading, spacing: 8) {
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: bastionMode ? "shield.lefthalf.filled" : "waveform.path.ecg")
              .foregroundStyle(bastionMode ? .secondary : palette.accentText)
              .font(.system(size: 11.5))
              .accessibilityHidden(true)
            Copy(bastionMode ? "monitor.bastionPaused" : "monitor.standbyDetail")
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier(
                bastionMode ? "monitor.bastionNotice" : "monitor.standbyNotice")
          }
          Button {
            model.start()
          } label: {
            HStack(spacing: 5) {
              Image(systemName: "play.fill").font(.system(size: 11))
              Copy("monitor.start").font(.system(size: 11.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 26)
            .foregroundStyle(palette.onPrimaryButton)
            .background(palette.primaryButton, in: RoundedRectangle(cornerRadius: 7))
          }
          #if os(macOS)
            .buttonStyle(SidebarButtonStyle())
          #else
            .buttonStyle(.plain)
          #endif
          .accessibilityIdentifier("monitor.start")
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.75)
        }
      }
      if model.isCollecting && !model.hasCurrentSample {
        HStack(spacing: 6) {
          ProgressView().controlSize(.mini)
          Copy("monitor.sampling").font(.caption).foregroundStyle(.secondary)
        }
      }
      if let sampledAt = model.sampledAt {
        let stopped = model.errorKey != nil || model.isPaused || !model.isCollecting
        let stale = model.isStale && !stopped
        HStack(spacing: 5) {
          Image(
            systemName: selected != nil
              ? "clock.arrow.circlepath" : (stopped ? "pause.circle" : "clock"))
          Copy(
            selected != nil
              ? "monitor.historySample"
              : (stopped ? "monitor.snapshot" : stale ? "monitor.stale" : "monitor.lastSample"))
          Spacer(minLength: 0)
          Text(
            selected?.date ?? sampledAt,
            format: .dateTime.hour().minute().second().locale(preferences.language.locale)
          )
          .monospacedDigit()
        }
        .font(.system(size: 11))
        .foregroundStyle(
          selected != nil
            ? palette.accentForeground : (stopped || stale ? palette.warning : Color.secondary)
        )
        .help(
          Text(
            selected?.date ?? sampledAt,
            format: .dateTime.year().month().day().hour().minute().second().locale(
              preferences.language.locale)))
        ForEach(MetricKind.allCases, id: \.rawValue) { kind in
          MetricCard(
            kind: kind, model: model, charts: charts, sampleLimit: sampleLimit,
            hoveredID: $hoveredID, hoveredIndex: index, selected: selected)
        }
        if let metrics = selected?.metrics ?? model.latest {
          DisclosureGroup(preferences.text("monitor.moreMetrics")) {
            let format = MetricFormatting(preferences: preferences)
            format.details(.cpu, metrics: metrics, palette: palette)
            format.details(.memory, metrics: metrics, palette: palette)
          }.font(.caption)
        }
      }
    }
    .modifier(MonitorVisibility(model: model, surface: .inspector))
    .onChange(of: sampleLimit) { _, _ in hoveredID = nil }
    .onDisappear { hoveredID = nil }
  }

  private func resolvedErrorKey(_ error: String) -> String {
    if bastionMode,
      error == "remote.error.malformedData"
        || error == "monitor.unsupported"
        || error == "remote.error.remoteFailure"
    {
      return "monitor.bastionUnavailable"
    }
    return error
  }
}

private struct MetricCard: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.workspacePalette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let kind: MetricKind
  let model: ServerMonitorModel
  let charts: MonitorChartCache
  let sampleLimit: Int
  @Binding var hoveredID: UUID?
  let hoveredIndex: Int?
  let selected: MonitorPoint?

  private func point(at index: Int) -> MonitorPoint? {
    let slice = model.history.suffix(sampleLimit)
    guard index >= 0, index < slice.count else { return nil }
    return slice[slice.startIndex + index]
  }

  var body: some View {
    let format = MetricFormatting(preferences: preferences)
    let displayed =
      selected?.metrics
      ?? (model.isCollecting && (!model.hasCurrentSample || model.isStale) ? nil : model.latest)
    let displayedValue = displayed.flatMap { kind.value($0) }.flatMap { $0.isFinite ? $0 : nil }
    let alert = kind.alertColor(for: displayedValue, palette: palette)
    let tint = alert ?? kind.baseColor(palette)
    // Scrubbing a graph is direct manipulation. Only animate live samples.
    let update: Animation? = reduceMotion || selected != nil ? nil : WorkspaceMotion.number

    return VStack(alignment: .leading, spacing: 5) {
      HStack(alignment: .firstTextBaseline) {
        HStack(spacing: 5) {
          Image(systemName: kind.symbol)
            .font(.system(size: 11.5))
            .foregroundStyle(tint)
            .animation(update, value: model.sampledAt)
            .accessibilityHidden(true)
          Copy(kind.key)
            .font(.system(size: 11.5, weight: .semibold))
        }
        Spacer(minLength: 4)
        if let alert, let displayedValue {
          let critical = displayedValue >= 90
          let message = preferences.text(critical ? "monitor.criticalUsage" : "monitor.highUsage")
          Image(
            systemName: critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(alert).font(.caption)
          .help(message).accessibilityLabel(message)
        }
        if kind != .network {
          if let displayedValue {
            Text(
              displayedValue / 100,
              format: .percent.precision(.fractionLength(0...1)).locale(preferences.language.locale)
            )
            .font(.system(size: 15, weight: .bold).monospacedDigit())
            .foregroundStyle(tint)
            .contentTransition(.numericText(value: displayedValue))
            .animation(update, value: model.sampledAt)
            .accessibilityIdentifier("monitor.value.\(kind.rawValue)")
          } else {
            Copy("common.noData")
              .font(.system(size: 11).monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
      }

      if kind == .memory, let metrics = displayed, metrics.memoryTotal > 0 {
        format.capacitySubtitle(used: metrics.memoryUsed, total: metrics.memoryTotal)
          .contentTransition(.numericText(value: Double(metrics.memoryUsed)))
          .animation(update, value: model.sampledAt)
      } else if kind == .disk, let metrics = displayed, metrics.diskTotal > 0 {
        format.capacitySubtitle(used: metrics.diskUsed, total: metrics.diskTotal)
          .contentTransition(.numericText(value: Double(metrics.diskUsed)))
          .animation(update, value: model.sampledAt)
      }

      if kind == .network {
        HStack(spacing: 5) {
          networkRateBadge(
            symbol: "arrow.up", color: palette.warning,
            text: format.rate(displayed?.transmitBytesPerSecond), palette: palette)
          networkRateBadge(
            symbol: "arrow.down", color: palette.success,
            text: format.rate(displayed?.receiveBytesPerSecond), palette: palette)
        }
        networkSparkline()
          .animation(update, value: model.sampledAt)
      } else {
        let samples = kind == .cpu ? charts.cpu : (kind == .memory ? charts.memory : charts.disk)
        if samples.count >= 2 {
          percentSparkline(samples: samples, color: tint)
            .animation(update, value: model.sampledAt)
        } else {
          format.progressBar(percent: displayedValue, color: tint, palette: palette)
        }
      }
      if let displayed, kind != .cpu && kind != .memory {
        format.details(kind, metrics: displayed, palette: palette)
          .font(.caption)
      }
    }
    .padding(.vertical, 4)
    .transaction { if selected != nil || reduceMotion { $0.disablesAnimations = true } }
  }

  private func percentSparkline(samples: [SparklineSample], color: Color)
    -> some View
  {
    Chart(samples) { sample in
      AreaMark(
        x: .value(Text(verbatim: "index"), sample.id),
        y: .value(Text(verbatim: "value"), sample.value)
      )
      .interpolationMethod(.linear)
      .foregroundStyle(
        LinearGradient(
          colors: [color.opacity(0.32), color.opacity(0.10), color.opacity(0.01)],
          startPoint: .top, endPoint: .bottom)
      )

      LineMark(
        x: .value(Text(verbatim: "index"), sample.id),
        y: .value(Text(verbatim: "value"), sample.value)
      )
      .interpolationMethod(.linear)
      .lineStyle(StrokeStyle(lineWidth: 1.5))
      .foregroundStyle(color)
    }
    .chartXAxis(.hidden)
    .chartYAxis(.hidden)
    .chartLegend(.hidden)
    .chartYScale(domain: 0...100)
    .chartXScale(domain: 0...max(1, min(model.history.count, sampleLimit) - 1))
    .chartBackground { _ in MonitorGrid() }
    .chartOverlay { proxy in cursor(proxy: proxy, tint: color) }
    .frame(height: 32)
  }

  private func cursor(proxy: ChartProxy, tint: Color) -> some View {
    GeometryReader { geometry in
      if let plot = proxy.plotFrame {
        let frame = geometry[plot]
        ZStack(alignment: .leading) {
          Color.clear
          if let index = hoveredIndex, let x = proxy.position(forX: index),
            let metrics = point(at: index)?.metrics
          {
            Rectangle().fill(.secondary.opacity(0.55)).frame(width: 1).offset(x: frame.minX + x)
            if kind == .network {
              marker(
                metrics.receiveBytesPerSecond, color: palette.success,
                proxy: proxy, frame: frame, x: x)
              marker(
                metrics.transmitBytesPerSecond, color: palette.warning,
                proxy: proxy, frame: frame, x: x)
            } else {
              marker(kind.value(metrics), color: tint, proxy: proxy, frame: frame, x: x)
            }
          }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
          switch phase {
          case .active(let location):
            guard let x: Double = proxy.value(atX: location.x - frame.minX), x.isFinite else {
              return
            }
            let index = min(max(Int(x.rounded()), 0), min(model.history.count, sampleLimit) - 1)
            let id = point(at: index)?.id
            if hoveredID != id { hoveredID = id }
          case .ended:
            hoveredID = nil
          }
        }
      }
    }
  }

  @ViewBuilder private func marker(
    _ value: Double?, color: Color, proxy: ChartProxy, frame: CGRect, x: CGFloat
  ) -> some View {
    if let value, value.isFinite,
      let y = proxy.position(forY: max(0, kind == .network ? value : min(100, value)))
    {
      Circle().fill(color).frame(width: 7, height: 7)
        .overlay { Circle().stroke(palette.panel, lineWidth: 1.5) }
        .position(x: frame.minX + x, y: frame.minY + y)
        .accessibilityHidden(true)
    }
  }

  @ViewBuilder
  private func networkSparkline() -> some View {
    let samples = charts.network
    if samples.first?.index != samples.last?.index {
      Chart(samples) { sample in
        LineMark(
          x: .value(Text(verbatim: "index"), sample.index),
          y: .value(Text(verbatim: "rate"), sample.bytesPerSecond)
        )
        .foregroundStyle(by: .value(Text(verbatim: "series"), sample.series))
        .interpolationMethod(.linear)
        .lineStyle(StrokeStyle(lineWidth: 1.4))
      }
      .chartForegroundStyleScale(["rx": palette.success, "tx": palette.warning])
      .chartXScale(domain: 0...max(1, min(model.history.count, sampleLimit) - 1))
      .chartXAxis(.hidden)
      .chartYAxis(.hidden)
      .chartLegend(.hidden)
      .chartBackground { _ in MonitorGrid() }
      .chartOverlay { proxy in cursor(proxy: proxy, tint: kind.baseColor(palette)) }
      .frame(height: 30)
      .padding(.top, 2)
    }
  }
}

@MainActor
struct MetricFormatting {
  let preferences: AppPreferences

  @ViewBuilder
  func details(_ kind: MetricKind, metrics: ServerMetrics, palette: WorkspacePalette)
    -> some View
  {
    switch kind {
    case .cpu:
      if metrics.logicalCpus > 0 {
        HStack {
          Copy("monitor.logicalCPUs").foregroundStyle(.secondary)
          Spacer()
          Text(metrics.logicalCpus, format: .number)
        }
      }
      if metrics.loadAverage.count == 3 {
        Copy("monitor.load").foregroundStyle(.secondary)
        HStack {
          ForEach(metrics.loadAverage.indices, id: \.self) { index in
            Text(
              metrics.loadAverage[index],
              format: .number.precision(.fractionLength(2)).locale(preferences.language.locale)
            )
            .frame(maxWidth: .infinity)
          }
        }.padding(.vertical, 3).background(palette.panel, in: RoundedRectangle(cornerRadius: 5))
      }
    case .memory:
      if let total = metrics.swapTotal, let used = metrics.swapUsed {
        HStack {
          Copy("monitor.swap")
          Spacer(minLength: 2)
          if total == 0 {
            Copy("monitor.swapDisabled").foregroundStyle(.secondary)
          } else {
            capacitySubtitle(used: used, total: total)
          }
        }
      }
    case .disk:
      if !metrics.mounts.isEmpty {
        DisclosureGroup(preferences.text("monitor.mounts")) {
          ForEach(metrics.mounts.indices, id: \.self) { index in
            let mount = metrics.mounts[index]
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(verbatim: mount.path).lineLimit(1).truncationMode(.middle).help(mount.path)
                Spacer()
                Text(
                  Double(mount.percent) / 100, format: .percent.locale(preferences.language.locale))
              }
              capacitySubtitle(used: mount.used, total: mount.total)
              progressBar(
                percent: Double(mount.percent),
                color: kind.alertColor(for: Double(mount.percent), palette: palette)
                  ?? kind.baseColor(palette),
                palette: palette)
            }.padding(.top, 6)
          }
        }
      }
    case .network:
      if !metrics.interfaces.isEmpty {
        DisclosureGroup(preferences.text("monitor.interfaces")) {
          LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(metrics.interfaces, id: \.name) { item in
              Text(verbatim: item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                .padding(.top, 4)
              HStack(spacing: 4) {
                networkRateBadge(
                  symbol: "arrow.up", color: palette.warning, text: rate(item.sent),
                  palette: palette)
                networkRateBadge(
                  symbol: "arrow.down", color: palette.success, text: rate(item.received),
                  palette: palette)
              }
            }
          }
        }
      }
    }
  }

  func progressBar(percent: Double?, color: Color, palette: WorkspacePalette)
    -> some View
  {
    let fraction = max(0, min(1, (percent ?? 0) / 100.0))
    return GeometryReader { geo in
      ZStack(alignment: .leading) {
        Capsule().fill(palette.raised)
        Capsule().fill(color)
          .frame(width: max(0, min(geo.size.width, geo.size.width * CGFloat(fraction))))
          .animation(WorkspaceMotion.number, value: fraction)
      }
    }
    .frame(height: 5.5)
  }

  func capacitySubtitle(used: UInt64, total: UInt64) -> some View {
    let usedFormatted = Int64(clamping: used).formatted(
      .byteCount(style: .binary).locale(preferences.language.locale))
    let totalFormatted = Int64(clamping: total).formatted(
      .byteCount(style: .binary).locale(preferences.language.locale))
    return Text(verbatim: "\(usedFormatted) / \(totalFormatted)")
      .font(.system(size: 11).monospacedDigit())
      .foregroundStyle(.secondary)
  }

  func rate(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "--" }
    let bytes = value >= Double(Int64.max) ? Int64.max : Int64(max(0, value))
    return bytes.formatted(.byteCount(style: .file).locale(preferences.language.locale)) + "/s"
  }
}
