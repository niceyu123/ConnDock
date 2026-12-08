import Charts
import SSHCoreBridge
import SwiftUI

#if os(macOS)
  import AppKit
#endif

struct MonitorPanel: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  @State private var copiedHost = false

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    let session = workspace.selectedSession
    let target =
      session?.target ?? workspace.selectedHostID.flatMap { workspace.library?.host($0)?.target }

    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Image(systemName: "server.rack")
          .font(.system(size: 11.5))
          .foregroundStyle(palette.accent)
          .accessibilityHidden(true)
        Text(preferences.text("monitor.inspector"))
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        #if os(macOS)
          IconButton(key: "layout.hideInspector", symbol: "chevron.right") {
            withAnimation(.easeInOut(duration: 0.2)) {
              preferences.inspectorVisible = false
            }
          }
          .buttonStyle(SidebarButtonStyle())
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("monitor.hideInspector")
        #endif
      }
      .padding(.horizontal, 10)
      .frame(height: 32)

      Rectangle().fill(palette.border).frame(height: 1)

      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          serverInfoCard(session: session, target: target, palette: palette)

          if let session, let model = session.monitor {
            LiveMonitorContent(
              model: model, bastionMode: session.connectionOptions.bastionMode
            ).id(session.id)
          } else {
            HStack {
              Text(preferences.text("monitor.resources"))
                .font(.system(size: 12, weight: .semibold))
              Spacer()
            }
            .padding(.top, 2)
            VStack(spacing: 8) {
              compactPlaceholder("monitor.cpu", symbol: "cpu", color: .blue, palette: palette)
              compactPlaceholder(
                "monitor.memory", symbol: "memorychip", color: .purple, palette: palette)
              compactPlaceholder(
                "monitor.disk", symbol: "internaldrive", color: .green, palette: palette)
              compactNetworkPlaceholder(palette: palette)
            }
            Copy("monitor.connectToCollect")
              .font(.caption2)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(10)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .background(palette.panel)
  }

  private func serverInfoCard(
    session: TerminalSession?, target: ConnectionTarget?, palette: WorkspacePalette
  ) -> some View {
    let isConnected = session?.isConnected == true
    let isConnecting = session?.isActive == true && !isConnected
    let dotColor: Color = isConnected ? .green : isConnecting ? .orange : .secondary.opacity(0.45)

    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        ZStack {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(palette.panel)
            .frame(width: 32, height: 32)
          Image(systemName: "desktopcomputer")
            .font(.system(size: 14))
            .foregroundStyle(isConnected ? palette.accent : .secondary)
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
              .font(.system(size: 10.5))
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
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(target.host, forType: .string)
                copiedHost = true
                Task {
                  try? await Task.sleep(for: .seconds(1.4))
                  copiedHost = false
                }
              } label: {
                Image(systemName: copiedHost ? "checkmark" : "doc.on.doc")
                  .font(.system(size: 9.5))
                  .foregroundStyle(copiedHost ? .green : .secondary)
                  .frame(width: 18, height: 18)
              }
              .buttonStyle(.plain)
              .accessibilityLabel(preferences.text("monitor.copyHost"))
              .help(preferences.text("monitor.copyHost"))
            #endif
          } else {
            Text(verbatim: "--").foregroundStyle(.secondary)
          }
        }
        .font(.system(size: 11))

        compactInfoRow("monitor.os", value: session?.monitor?.latest?.system)
        compactInfoRow(
          "monitor.uptime", value: session?.monitor?.latest.map { uptime($0.uptimeSeconds) })
        HStack {
          Copy("monitor.latency").foregroundStyle(.secondary)
          Spacer(minLength: 6)
          if let ms = session?.monitor?.lastSampleDurationMs {
            let color: Color = ms < 80 ? .green : ms < 200 ? .orange : .red
            HStack(spacing: 4) {
              Circle().fill(color).frame(width: 5.5, height: 5.5)
              Text(verbatim: "\(ms) ms").monospacedDigit()
            }
            .foregroundStyle(color)
          } else {
            Text(verbatim: "--").foregroundStyle(.secondary)
          }
        }
        .font(.system(size: 11))
      }
    }
    .padding(10)
    .background(palette.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.75)
    }
  }

  private func uptime(_ seconds: Double) -> String {
    let formatter = DateComponentsFormatter()
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = preferences.language.locale
    formatter.calendar = calendar
    formatter.allowedUnits = [.day, .hour, .minute]
    formatter.maximumUnitCount = 2
    formatter.unitsStyle = .abbreviated
    return formatter.string(from: seconds) ?? preferences.text("common.unavailable")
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

  private func compactPlaceholder(
    _ key: String, symbol: String, color: Color, palette: WorkspacePalette
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        HStack(spacing: 5) {
          Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
          Copy(key).font(.system(size: 11.5, weight: .medium))
        }
        Spacer()
        Copy("common.noData").font(.caption2).foregroundStyle(.secondary)
      }
      Capsule().fill(palette.panel).frame(height: 5)
    }
    .padding(9)
    .background(palette.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(palette.border.opacity(0.55), lineWidth: 0.75)
    }
  }

  private func compactNetworkPlaceholder(palette: WorkspacePalette) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        HStack(spacing: 5) {
          Image(systemName: "network").foregroundStyle(.cyan).accessibilityHidden(true)
          Copy("monitor.network").font(.system(size: 11.5, weight: .medium))
        }
        Spacer()
        Copy("common.noData").font(.caption2).foregroundStyle(.secondary)
      }
      HStack(spacing: 5) {
        networkRateBadge(symbol: "arrow.up", color: .orange, text: "--", palette: palette)
        networkRateBadge(symbol: "arrow.down", color: .cyan, text: "--", palette: palette)
      }
    }
    .padding(9)
    .background(palette.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(palette.border.opacity(0.55), lineWidth: 0.75)
    }
  }
}

private func networkRateBadge(
  symbol: String, color: Color, text: String, palette: WorkspacePalette
) -> some View {
  HStack(spacing: 3) {
    Image(systemName: symbol).font(.system(size: 8.5, weight: .bold)).foregroundStyle(color)
    Text(verbatim: text).lineLimit(1)
  }
  .font(.system(size: 10.5).monospacedDigit())
  .frame(maxWidth: .infinity, alignment: .leading)
  .padding(.horizontal, 6).padding(.vertical, 3)
  .background(palette.panel, in: RoundedRectangle(cornerRadius: 5))
}

private enum MetricKind: String, CaseIterable {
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
  var baseColor: Color {
    switch self {
    case .cpu: .blue
    case .memory: .purple
    case .disk: .green
    case .network: .cyan
    }
  }
  func color(for percent: Double?) -> Color {
    guard let percent else { return baseColor }
    if percent >= 90 { return .red }
    if percent >= 75 { return .orange }
    return baseColor
  }
  func value(_ metrics: ServerMetrics) -> Double? {
    switch self {
    case .cpu: metrics.cpuPercent
    case .memory:
      metrics.memoryTotal == 0
        ? nil : Double(metrics.memoryUsed) / Double(metrics.memoryTotal) * 100
    case .disk: metrics.diskPercent
    case .network: metrics.receiveBytesPerSecond
    }
  }
}

private struct SparklineSample: Identifiable {
  let id: Int
  let value: Double
}

private struct NetworkSample: Identifiable {
  let id: String
  let index: Int
  let series: String
  let bytesPerSecond: Double
}

private struct LiveMonitorContent: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.colorScheme) private var scheme
  @Environment(\.scenePhase) private var scenePhase
  @Bindable var model: ServerMonitorModel
  var bastionMode = false

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(preferences.text("monitor.resources"))
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        IconButton(
          key: model.isPaused ? "monitor.resume" : "monitor.pause",
          symbol: model.isPaused ? "play.circle" : "pause.circle"
        ) { model.togglePaused() }
        #if os(macOS)
          .buttonStyle(SidebarButtonStyle())
        #else
          .buttonStyle(.plain)
        #endif
        .font(.system(size: 12))
        .foregroundStyle(model.isPaused ? .orange : .secondary)
        .accessibilityIdentifier("monitor.togglePause")
      }
      if let error = model.errorKey {
        HStack(alignment: .top, spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
          Copy(error).font(.caption2).fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
          Button(preferences.text("action.retry")) { model.retry() }.font(.caption2)
        }
        .padding(8)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityIdentifier("monitor.error")
      }
      if bastionMode && model.isPaused && model.latest == nil && model.errorKey == nil {
        VStack(alignment: .leading, spacing: 6) {
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "shield.lefthalf.filled").foregroundStyle(.secondary)
            Copy("monitor.bastionPaused")
              .font(.caption2)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          Button(preferences.text("monitor.resume")) { model.togglePaused() }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          WorkspacePalette(scheme: scheme).raised, in: RoundedRectangle(cornerRadius: 7)
        )
        .accessibilityIdentifier("monitor.bastionNotice")
      }
      if model.isCollecting && model.latest == nil {
        HStack(spacing: 6) {
          ProgressView().controlSize(.mini)
          Copy("monitor.sampling").font(.caption2).foregroundStyle(.secondary)
        }
      }
      ForEach(MetricKind.allCases, id: \.rawValue) { kind in card(kind) }
      if let sampledAt = model.sampledAt {
        HStack(spacing: 4) {
          Copy("monitor.lastSample")
          Text(
            sampledAt,
            format: .dateTime.hour().minute().second().locale(preferences.language.locale)
          )
          .monospacedDigit()
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.top, 2)
      }
    }
    .onAppear {
      model.setForeground(scenePhase == .active)
      model.setVisible(true)
    }
    .onDisappear { model.setVisible(false) }
    .onChange(of: scenePhase) { _, value in model.setForeground(value == .active) }
  }

  private func card(_ kind: MetricKind) -> some View {
    let palette = WorkspacePalette(scheme: scheme)
    let latestValue = model.latest.flatMap { kind.value($0) }
    let tint = kind == .network ? kind.baseColor : kind.color(for: latestValue)

    return VStack(alignment: .leading, spacing: 7) {
      HStack(alignment: .firstTextBaseline) {
        HStack(spacing: 5) {
          Image(systemName: kind.symbol)
            .font(.system(size: 11.5))
            .foregroundStyle(tint)
            .accessibilityHidden(true)
          Copy(kind.key)
            .font(.system(size: 11.5, weight: .semibold))
        }
        Spacer(minLength: 4)
        if kind != .network {
          if let latestValue {
            Text(
              latestValue / 100,
              format: .percent.precision(.fractionLength(0...1)).locale(preferences.language.locale)
            )
            .font(.system(size: 14, weight: .bold).monospacedDigit())
            .foregroundStyle(tint)
            .accessibilityIdentifier("monitor.value.\(kind.rawValue)")
          } else {
            Text(verbatim: "--")
              .font(.system(size: 12).monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
      }

      if kind == .memory, let metrics = model.latest, metrics.memoryTotal > 0 {
        capacitySubtitle(used: metrics.memoryUsed, total: metrics.memoryTotal)
      } else if kind == .disk, let metrics = model.latest, metrics.diskTotal > 0 {
        capacitySubtitle(used: metrics.diskUsed, total: metrics.diskTotal)
      }

      if kind == .network {
        HStack(spacing: 5) {
          networkRateBadge(
            symbol: "arrow.up", color: .orange,
            text: rate(model.latest?.transmitBytesPerSecond), palette: palette)
          networkRateBadge(
            symbol: "arrow.down", color: .cyan,
            text: rate(model.latest?.receiveBytesPerSecond), palette: palette)
        }
        networkSparkline(palette: palette)
      } else if kind == .cpu || kind == .memory {
        let samples = recentPercentSamples(for: kind)
        if samples.count >= 2 {
          percentSparkline(samples: samples, color: tint)
        } else {
          progressBar(percent: latestValue, color: tint, palette: palette)
        }
      } else {
        progressBar(percent: latestValue, color: tint, palette: palette)
      }
    }
    .padding(9)
    .background(palette.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(palette.border.opacity(0.6), lineWidth: 0.75)
    }
  }

  private func recentPercentSamples(for kind: MetricKind) -> [SparklineSample] {
    let slice = Array(model.history.suffix(36))
    return slice.enumerated().compactMap { index, point in
      guard let value = kind.value(point.metrics), value.isFinite else { return nil }
      return SparklineSample(id: index, value: max(0, min(100, value)))
    }
  }

  private func percentSparkline(samples: [SparklineSample], color: Color) -> some View {
    Chart(samples) { sample in
      AreaMark(
        x: .value("index", sample.id),
        y: .value("value", sample.value)
      )
      .interpolationMethod(.catmullRom)
      .foregroundStyle(
        LinearGradient(
          colors: [color.opacity(0.28), color.opacity(0.02)],
          startPoint: .top, endPoint: .bottom)
      )

      LineMark(
        x: .value("index", sample.id),
        y: .value("value", sample.value)
      )
      .interpolationMethod(.catmullRom)
      .lineStyle(StrokeStyle(lineWidth: 1.5))
      .foregroundStyle(color)
    }
    .chartXAxis(.hidden)
    .chartYAxis(.hidden)
    .chartLegend(.hidden)
    .chartYScale(domain: 0...100)
    .frame(height: 32)
  }

  @ViewBuilder
  private func networkSparkline(palette: WorkspacePalette) -> some View {
    let slice = Array(model.history.suffix(36))
    let samples: [NetworkSample] = slice.enumerated().flatMap { index, point -> [NetworkSample] in
      var items: [NetworkSample] = []
      if let rx = point.metrics.receiveBytesPerSecond, rx.isFinite {
        items.append(
          NetworkSample(
            id: "rx-\(index)", index: index, series: "rx", bytesPerSecond: max(0, rx)))
      }
      if let tx = point.metrics.transmitBytesPerSecond, tx.isFinite {
        items.append(
          NetworkSample(
            id: "tx-\(index)", index: index, series: "tx", bytesPerSecond: max(0, tx)))
      }
      return items
    }
    if samples.count >= 4 {
      Chart(samples) { sample in
        LineMark(
          x: .value("index", sample.index),
          y: .value("rate", sample.bytesPerSecond)
        )
        .foregroundStyle(by: .value("series", sample.series))
        .interpolationMethod(.catmullRom)
        .lineStyle(StrokeStyle(lineWidth: 1.4))
      }
      .chartForegroundStyleScale(["rx": Color.cyan, "tx": Color.orange])
      .chartXAxis(.hidden)
      .chartYAxis(.hidden)
      .chartLegend(.hidden)
      .frame(height: 30)
      .padding(.top, 2)
    }
  }

  private func progressBar(percent: Double?, color: Color, palette: WorkspacePalette) -> some View {
    let fraction = max(0, min(1, (percent ?? 0) / 100.0))
    return GeometryReader { geo in
      ZStack(alignment: .leading) {
        Capsule().fill(palette.panel)
        Capsule().fill(color)
          .frame(width: max(0, min(geo.size.width, geo.size.width * CGFloat(fraction))))
      }
    }
    .frame(height: 5.5)
  }

  private func capacitySubtitle(used: UInt64, total: UInt64) -> some View {
    let usedFormatted = Int64(clamping: used).formatted(
      .byteCount(style: .binary).locale(preferences.language.locale))
    let totalFormatted = Int64(clamping: total).formatted(
      .byteCount(style: .binary).locale(preferences.language.locale))
    return Text(verbatim: "\(usedFormatted) / \(totalFormatted)")
      .font(.system(size: 10.5).monospacedDigit())
      .foregroundStyle(.secondary)
  }

  private func rate(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "--" }
    let bytes = value >= Double(Int64.max) ? Int64.max : Int64(max(0, value))
    return bytes.formatted(.byteCount(style: .file).locale(preferences.language.locale)) + "/s"
  }
}
