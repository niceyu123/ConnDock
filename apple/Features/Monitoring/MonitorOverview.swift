#if os(macOS)
  import Charts
  import SSHCoreBridge
  import SwiftUI

  struct MonitorUsage {
    static let kinds: [MetricKind] = [.cpu, .memory, .disk]
    let metrics: ServerMetrics?
    let highest: (kind: MetricKind, percent: Double)?

    init(metrics: ServerMetrics?) {
      self.metrics = metrics
      highest = Self.kinds.compactMap { kind in kind.percent(metrics).map { (kind, $0) } }
        .max { $0.1 < $1.1 }
    }

    struct Reading: Identifiable {
      let date: Date
      let value: Double
      let segment: Int
      var id: Date { date }
    }
    static func readings(
      _ history: [TrendSample], kind: MetricKind, minutes: Int, endingAt end: Date
    ) -> [Reading] {
      let start = end.addingTimeInterval(-Double(minutes) * 60)
      return history.compactMap { sample in
        guard (start...end).contains(sample.date) else { return nil }
        let value =
          switch kind {
          case .cpu: sample.cpu
          case .memory: sample.memory
          case .network: sample.network
          case .disk: nil as Double?
          }
        guard let value else { return nil }
        return Reading(date: sample.date, value: value, segment: sample.segment)
      }
    }
  }

  private struct OverviewSession: Identifiable {
    let tab: WorkspaceTab
    let session: TerminalSession
    let model: ServerMonitorModel
    let usage: MonitorUsage
    let id: UUID
    let title: String

    @MainActor init?(tab: WorkspaceTab, title: String?, workspace: WorkspaceState) {
      guard let session = workspace.session(for: tab.id), let model = session.monitor else {
        return nil
      }
      self.tab = tab
      self.session = session
      self.model = model
      id = session.id
      self.title = title ?? tab.title ?? session.target.title
      usage = MonitorUsage(
        metrics: model.isCollecting && model.hasCurrentSample && !model.isStale ? model.latest : nil
      )
    }
  }

  struct InspectorOverview: View {
    @Environment(WorkspaceState.self) private var workspace
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.workspacePalette) private var palette

    var body: some View {
      VStack(spacing: 0) {
        HStack(spacing: 6) {
          IconButton(key: "monitor.inspector", symbol: "chevron.left", macSize: 24) {
            preferences.inspectorVisible = true
          }.accessibilityIdentifier("monitor.currentSession")
          Copy("monitor.overview").font(.system(size: 12, weight: .semibold))
          Spacer(minLength: 0)
          IconButton(
            key: "monitor.expandOverview", symbol: "arrow.up.left.and.arrow.down.right", macSize: 24
          ) {
            preferences.inspectorOverview = false
            workspace.showMonitorOverview()
          }.accessibilityIdentifier("monitor.expandOverview")
          IconButton(key: "layout.hideInspector", symbol: "chevron.right", macSize: 24) {
            preferences.inspectorVisible = false
          }.accessibilityIdentifier("monitor.hideInspector")
        }.buttonStyle(SidebarButtonStyle()).padding(.horizontal, 8).frame(height: 34)
        Rectangle().fill(palette.border).frame(height: 1)
        MonitorOverview(compact: true)
      }.background(palette.panel)
    }
  }

  struct MonitorOverview: View {
    var compact = false
    @Environment(WorkspaceState.self) private var workspace
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.workspacePalette) private var palette
    @State private var frozenOrder: [UUID: Int] = [:]
    private var highestFirst: Bool { preferences.highUsageFirst }

    private var sessions: [OverviewSession] {
      let titles = workspace.distinctSessionTitles
      let rows = workspace.connectedTabs.compactMap {
        OverviewSession(tab: $0, title: titles[$0.id], workspace: workspace)
      }
      if !frozenOrder.isEmpty {
        return rows.sorted { (frozenOrder[$0.id] ?? Int.max) < (frozenOrder[$1.id] ?? Int.max) }
      }
      guard highestFirst else { return rows }
      return rows.sorted { ($0.usage.highest?.percent ?? -1) > ($1.usage.highest?.percent ?? -1) }
    }

    var body: some View {
      let all = sessions
      let menuTabs = workspace.connectedTabs.filter {
        workspace.session(for: $0.id)?.jumpAsset?.viaMenu == true
      }
      let ids = Set(all.map(\.id))
      let scope = compact ? [] : workspace.overviewScope?.intersection(ids) ?? []
      let rows = scope.isEmpty ? all : all.filter { scope.contains($0.id) }
      GeometryReader { geometry in
        ScrollView {
          VStack(alignment: .leading, spacing: compact ? 10 : 22) {
            HStack {
              if compact {
                Copy("monitor.connectedSessions").font(.caption)
              } else {
                Copy("monitor.overview").font(.title.bold())
              }
              Spacer()
              if !rows.isEmpty {
                Button {
                  frozenOrder = [:]
                  preferences.highUsageFirst.toggle()
                } label: {
                  HStack(spacing: 6) {
                    Image(systemName: "arrow.down")
                    Copy("monitor.highestFirst")
                  }
                  .font(.callout.weight(.medium))
                  .foregroundStyle(highestFirst ? palette.accentForeground : Color.secondary)
                  .padding(.horizontal, 9).frame(height: 29)
                }
                .buttonStyle(SidebarButtonStyle(selected: highestFirst))
                .accessibilityAddTraits(highestFirst ? .isSelected : [])
              }
            }
            if !menuTabs.isEmpty {
              ForEach(menuTabs) { tab in
                Button {
                  workspace.activateTerminal(tab.id)
                  preferences.inspectorVisible = true
                } label: {
                  HStack {
                    Text(verbatim: tab.displayTitle(preferences)).font(.callout.weight(.medium))
                    Spacer()
                    Image(systemName: "chevron.right")
                  }.padding(8).contentShape(Rectangle())
                }.buttonStyle(SidebarButtonStyle())
              }
              Copy("jms.menuServices").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            if rows.isEmpty && menuTabs.isEmpty {
              VStack(spacing: 16) {
                EmptyPanel(
                  symbol: "waveform.path.ecg", title: "monitor.noSessions",
                  detail: "monitor.connectToCollect")
                Button {
                  preferences.inspectorOverview = false
                  workspace.showStart()
                } label: {
                  SymbolLabel(key: "quickConnect.directConnect", symbol: "bolt")
                }
                .buttonStyle(WorkspaceActionButtonStyle())
                .accessibilityIdentifier("monitor.goToStart")
              }
              .frame(maxWidth: .infinity, minHeight: max(180, geometry.size.height - 180))
            } else if !rows.isEmpty {
              if compact {
                compactRows(rows).onHover { hover in hold(hover, all) }
              } else {
                controls(rows, ids: ids)
                HStack {
                  Copy("monitor.connectedSessions")
                  Spacer()
                  if let last = rows.compactMap({ $0.model.sampledAt }).max() {
                    Copy("monitor.lastSample")
                    Text(last, format: .dateTime.hour().minute().second()).monospacedDigit()
                  }
                }
                .font(.callout).foregroundStyle(.secondary)
                table(rows).onHover { hover in hold(hover, all) }
                if rows.contains(where: { $0.model.isPaused && $0.model.latest == nil }) {
                  Copy("monitor.overviewHint").font(.callout).foregroundStyle(.secondary)
                }
                trendControls
                let columns = min(rows.count, geometry.size.width < 780 ? 2 : 3)
                LazyVGrid(
                  columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns),
                  spacing: 12
                ) {
                  ForEach(rows) { row in
                    Button {
                      activate(row)
                    } label: {
                      TrendCard(row: row)
                    }
                    .buttonStyle(SidebarButtonStyle())
                  }
                }.onHover { hover in hold(hover, all) }
              }
            }
          }
          .padding(compact ? 10 : (geometry.size.width < 820 ? 20 : 34))
          .frame(maxWidth: 1440)
          .frame(maxWidth: .infinity)
        }
      }
      .background(palette.canvas)
      .accessibilityIdentifier("monitor.overviewPage")
      .onChange(of: ids, initial: true) { _, valid in
        workspace.selectedMonitors.formIntersection(valid)
        if let scope = workspace.overviewScope {
          let remaining = scope.intersection(valid)
          workspace.overviewScope = remaining.isEmpty ? nil : remaining
        }
      }
    }

    private func compactRows(_ rows: [OverviewSession]) -> some View {
      VStack(spacing: 10) {
        ForEach(rows) { row in
          VStack(alignment: .leading, spacing: 6) {
            Button {
              activate(row)
              preferences.inspectorVisible = true
            } label: {
              HStack {
                Text(verbatim: row.title).font(.callout.weight(.semibold)).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
              }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("monitor.openSession.\(row.tab.ordinal)")
            HStack {
              ForEach(MonitorUsage.kinds, id: \.rawValue) { kind in
                VStack(alignment: .leading, spacing: 3) {
                  Copy(kind.key).font(.caption).foregroundStyle(.secondary)
                  reading(kind, usage: row.usage)
                }
              }
            }
            status(row)
          }.padding(10).background(palette.panel, in: RoundedRectangle(cornerRadius: 8))
            .modifier(MonitorVisibility(model: row.model, surface: .overview))
        }
      }
    }

    private func hold(_ hovered: Bool, _ rows: [OverviewSession]) {
      frozenOrder =
        hovered
        ? Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
        : [:]
    }

    private func controls(_ rows: [OverviewSession], ids: Set<UUID>) -> some View {
      let selected = rows.filter { workspace.selectedMonitors.contains($0.id) }
      let allSelected = selected.count == rows.count
      return HStack(spacing: 10) {
        Button(preferences.text(allSelected ? "monitor.selectNone" : "monitor.selectAll")) {
          workspace.selectedMonitors = allSelected ? [] : Set(rows.map(\.id))
        }.accessibilityIdentifier("monitor.selectAll")
        if workspace.overviewScope != nil {
          Button(preferences.text("monitor.showAll")) { workspace.overviewScope = nil }
        }
        Button(preferences.text("monitor.onlySelected")) {
          workspace.overviewScope = Set(selected.map(\.id))
        }.disabled(selected.isEmpty || selected.count == ids.count)
        Spacer(minLength: 4)
        if !selected.isEmpty {
          Text(selected.count, format: .number).monospacedDigit().foregroundStyle(.secondary)
        }
        Button(preferences.text("monitor.startSelected")) { update(selected, start: true) }
          .disabled(!selected.contains { $0.model.isPaused && $0.model.errorKey == nil })
          .accessibilityIdentifier("monitor.startSelected")
        Button(preferences.text("monitor.pauseSelected")) { update(selected, start: false) }
          .disabled(!selected.contains { !$0.model.isPaused && $0.model.errorKey == nil })
          .accessibilityIdentifier("monitor.pauseSelected")
      }.controlSize(.small)
    }

    private func update(_ rows: [OverviewSession], start: Bool) {
      guard workspace.selectedTab?.isMonitor == true else { return }
      for row in rows
      where workspace.selectedMonitors.contains(row.id)
        && workspace.session(for: row.tab.id)?.id == row.id && row.session.isConnected
        && row.model.errorKey == nil && row.model.isPaused == start
      {
        if start { row.model.start() } else { row.model.togglePaused() }
      }
    }

    private var trendControls: some View {
      @Bindable var preferences = preferences
      return HStack {
        Copy("monitor.trend").font(.headline)
        Picker(preferences.text("monitor.trend"), selection: $preferences.trendKind) {
          ForEach([MetricKind.cpu, .memory, .network], id: \.self) { kind in
            Copy(kind == .network ? "monitor.combinedRate" : kind.key).tag(kind)
          }
        }.pickerStyle(.segmented).frame(maxWidth: 305)
          .accessibilityIdentifier("monitor.trendKind")
        Spacer()
        Picker(preferences.text("monitor.trendRange"), selection: $preferences.trendMinutes) {
          ForEach([1, 5, 15], id: \.self) { minutes in
            Text(verbatim: String(format: preferences.text("monitor.minutes"), Int32(minutes))).tag(
              minutes)
          }
        }.fixedSize().accessibilityIdentifier("monitor.trendMinutes")
      }.controlSize(.small).labelsHidden()
    }

    private func activate(_ row: OverviewSession) {
      guard workspace.session(for: row.tab.id)?.id == row.id, row.session.isConnected else {
        return
      }
      workspace.activateTerminal(row.tab.id)
    }

    private func table(_ rows: [OverviewSession]) -> some View {
      VStack(spacing: 0) {
        HStack(spacing: 18) {
          Color.clear.frame(width: 16, height: 1)
          Copy("monitor.host").frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
          ForEach(MonitorUsage.kinds, id: \.rawValue) { kind in
            Copy(kind.key).frame(maxWidth: .infinity, alignment: .leading)
          }
          Copy("monitor.status").frame(width: 142, alignment: .leading)
        }
        .font(.callout.weight(.medium)).foregroundStyle(.secondary)
        .padding(.horizontal, 10).frame(height: 34)
        .background(palette.panel)
        ForEach(rows) { row in
          Rectangle().fill(palette.border).frame(height: 1)
          HStack(spacing: 18) {
            Toggle(
              isOn: Binding(
                get: { workspace.selectedMonitors.contains(row.id) },
                set: { checked in
                  if checked {
                    workspace.selectedMonitors.insert(row.id)
                  } else {
                    workspace.selectedMonitors.remove(row.id)
                  }
                })
            ) { Text(verbatim: row.title) }
            .toggleStyle(.checkbox).labelsHidden().frame(width: 16)
            .accessibilityIdentifier("monitor.select.\(row.tab.ordinal)")
            Button {
              activate(row)
            } label: {
              HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                  HStack(spacing: 6) {
                    Text(verbatim: row.title).font(.system(size: 13, weight: .semibold))
                    if let badge = row.session.connectionOptions.environmentBadge {
                      HostEnvironmentLabel(badge: badge, compact: true).fixedSize()
                    }
                    if row.session.connectionOptions.bastionMode {
                      Image(systemName: "shield.lefthalf.filled")
                        .help(preferences.text("monitor.bastionPaused"))
                    }
                  }
                  Text(verbatim: row.session.target.compactEndpoint)
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                }
                .lineLimit(1).truncationMode(.middle)
                .frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
                ForEach(MonitorUsage.kinds, id: \.rawValue) { kind in
                  reading(kind, usage: row.usage)
                }
              }
              .frame(minHeight: 56).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: row.session.target.compactEndpoint))
            .accessibilityIdentifier("monitor.openSession.\(row.tab.ordinal)")
            status(row).frame(width: 142)
          }
          .padding(.horizontal, 10).frame(minHeight: 64)
          .modifier(MonitorVisibility(model: row.model, surface: .overview))
        }
      }
      .monospacedDigit()
    }

    private func reading(_ kind: MetricKind, usage: MonitorUsage) -> some View {
      let value = kind.percent(usage.metrics)
      let alert = kind.alertColor(for: value, palette: palette)
      return VStack(alignment: .leading, spacing: 6) {
        if let value {
          Text(value / 100, format: .percent.precision(.fractionLength(0)))
            .font(.callout.weight(.semibold)).foregroundStyle(alert ?? Color.primary)
            .accessibilityLabel(preferences.text(kind.key))
            .accessibilityValue(Text(value / 100, format: .percent.precision(.fractionLength(0))))
          MetricFormatting(preferences: preferences).progressBar(
            percent: value, color: alert ?? kind.baseColor(palette), palette: palette)
        } else {
          Copy("common.noData").font(.caption).foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
    }

    private func status(_ row: OverviewSession) -> some View {
      let model = row.model
      let failed = model.errorKey != nil
      let action =
        failed
        ? "action.retry"
        : model.isPaused
          ? (model.latest == nil ? "monitor.start" : "monitor.resume") : "monitor.pause"
      return HStack(spacing: 4) {
        Group {
          if let error = model.errorKey {
            Copy("monitor.collectionFailed").foregroundStyle(palette.critical)
              .help(preferences.text(error))
          } else if model.isPaused {
            Copy(model.latest == nil ? "monitor.notStarted" : "monitor.snapshot")
              .foregroundStyle(.secondary)
          } else if !model.isCollecting {
            Copy("monitor.snapshot").foregroundStyle(.secondary)
          } else if model.isStale {
            Copy("monitor.stale").foregroundStyle(palette.warning)
          } else if !model.hasCurrentSample {
            Copy("monitor.sampling").foregroundStyle(.secondary)
          } else if let highest = row.usage.highest {
            if let color = highest.kind.alertColor(for: highest.percent, palette: palette) {
              Text(
                verbatim: String(
                  format: preferences.text(
                    highest.percent >= 90 ? "monitor.criticalMetric" : "monitor.highMetric"
                  ), preferences.text(highest.kind.key))
              ).foregroundStyle(color)
            } else {
              Copy("monitor.normal").foregroundStyle(.secondary)
            }
          } else {
            Copy("common.noData").foregroundStyle(.secondary)
          }
        }.font(.callout.weight(.medium)).lineLimit(2)
        Spacer(minLength: 0)
        IconButton(
          key: action,
          symbol: failed ? "arrow.clockwise" : model.isPaused ? "play.circle" : "pause.circle"
        ) {
          guard workspace.session(for: row.tab.id)?.id == row.id, row.session.isConnected else {
            return
          }
          if failed {
            model.retry()
          } else if model.isPaused {
            model.start()
          } else {
            model.togglePaused()
          }
        }
        .buttonStyle(SidebarButtonStyle()).foregroundStyle(palette.accentForeground)
        .font(.system(size: 15))
        .accessibilityIdentifier("monitor.overviewToggle.\(row.tab.ordinal)")
      }
    }
  }

  private struct TrendCard: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.workspacePalette) private var palette
    let row: OverviewSession
    @State private var hoveredDate: Date?

    private func formatted(_ value: Double) -> String {
      if preferences.trendKind == .network {
        return MetricFormatting(preferences: preferences).rate(value)
      }
      return (value / 100).formatted(
        .percent.precision(.fractionLength(0)).locale(preferences.language.locale))
    }

    var body: some View {
      let end = row.usage.metrics == nil ? nil : row.model.sampledAt
      let kind = preferences.trendKind
      let minutes = preferences.trendMinutes
      let points =
        end.map {
          MonitorUsage.readings(row.model.trendHistory, kind: kind, minutes: minutes, endingAt: $0)
        } ?? []
      let values = points.map(\.value)
      let color = kind.baseColor(palette)
      let shape = RoundedRectangle(cornerRadius: 9)
      return VStack(alignment: .leading, spacing: 10) {
        HStack {
          HostGlyph(title: row.title, options: row.session.connectionOptions)
          Text(verbatim: row.title).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(
            .middle)
          Spacer(minLength: 4)
          if let value = points.last?.value {
            Text(verbatim: formatted(value)).font(.headline).foregroundStyle(
              kind.alertColor(for: value, palette: palette) ?? color)
          }
        }
        if let end, let peak = values.max() {
          let hovered = hoveredDate.flatMap { date in points.first { $0.date == date } }
          plot(points, end: end, peak: peak, color: color, hovered: hovered)
          if let hovered {
            HStack {
              Text(hovered.date, format: .dateTime.hour().minute().second())
              Text(verbatim: formatted(hovered.value)).foregroundStyle(color)
            }.font(.caption)
          } else {
            Text(
              verbatim: String(
                format: preferences.text("monitor.trendSummary"),
                formatted(peak), formatted(values.reduce(0, +) / Double(values.count)))
            )
            .font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.85)
          }
        } else {
          Copy("common.noData").font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 88)
        }
      }
      .monospacedDigit().padding(14)
      .background(palette.panel, in: shape).overlay { shape.strokeBorder(palette.border) }
    }

    private func plot(
      _ points: [MonitorUsage.Reading], end: Date, peak: Double, color: Color,
      hovered: MonitorUsage.Reading?
    ) -> some View {
      let start = end.addingTimeInterval(-Double(preferences.trendMinutes) * 60)
      let ceiling = preferences.trendKind == .network ? max(1, peak * 1.08) : 100
      return Chart(points) { point in
        AreaMark(
          x: .value("", point.date), y: .value("", point.value), series: .value("", point.segment)
        )
        .foregroundStyle(
          LinearGradient(
            colors: [color.opacity(0.27), color.opacity(0.02)], startPoint: .top, endPoint: .bottom)
        )
        LineMark(
          x: .value("", point.date), y: .value("", point.value), series: .value("", point.segment)
        )
        .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 1.5))
        if point.date == (hovered?.date ?? points.last?.date) {
          PointMark(x: .value("", point.date), y: .value("", point.value)).foregroundStyle(color)
            .symbolSize(20)
        }
      }
      .chartXScale(domain: start...end).chartYScale(domain: 0...ceiling)
      .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
      .chartBackground { _ in MonitorGrid() }
      .frame(height: 64)
      .overlay {
        GeometryReader { geo in
          Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
            guard case .active(let location) = phase, geo.size.width > 0 else {
              hoveredDate = nil
              return
            }
            let date = start.addingTimeInterval(
              Double(location.x / geo.size.width) * end.timeIntervalSince(start))
            let nearest = points.min {
              abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
            }
            hoveredDate = nearest?.date
          }
        }
      }
    }
  }
#endif
