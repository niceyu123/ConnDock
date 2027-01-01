import Foundation
import Observation
import SSHCoreBridge

struct MonitorPoint: Identifiable {
  let id = UUID()
  let date: Date
  let metrics: ServerMetrics
}

// Retain only chart values for the longer ranges, not mount/interface lists.
struct TrendSample {
  let date: Date
  let cpu: Double?
  let memory: Double?
  let network: Double?
  let segment: Int

  init(_ point: MonitorPoint, segment: Int) {
    date = point.date
    self.segment = segment
    cpu = MetricKind.cpu.percent(point.metrics)
    memory = MetricKind.memory.percent(point.metrics)
    if let rx = point.metrics.receiveBytesPerSecond, let tx = point.metrics.transmitBytesPerSecond,
      rx >= 0, tx >= 0, (rx + tx).isFinite
    {
      network = rx + tx
    } else {
      network = nil
    }
  }
}

@MainActor @Observable
final class ServerMonitorModel {
  enum Surface { case inspector, overview }
  private(set) var latest: ServerMetrics?
  private(set) var isStale = false
  @ObservationIgnored private(set) var trendHistory: [TrendSample] = []
  @ObservationIgnored private var expiration: Task<Void, Never>?
  private(set) var history: [MonitorPoint] = []
  var intervalSeconds = 5 {
    didSet {
      if oldValue != intervalSeconds {
        delay?.cancel()
        if hasCurrentSample { scheduleExpiry() }
      }
    }
  }
  @ObservationIgnored private var delay: Task<Void, Never>?
  private(set) var isPaused = true
  private(set) var isCollecting = false
  private(set) var hasCurrentSample = false
  private(set) var sampledAt: Date?
  private(set) var lastSampleDurationMs: Int?
  private(set) var errorKey: String?
  @ObservationIgnored private let connection: SshConnection
  @ObservationIgnored private var connected = false
  @ObservationIgnored private var visibleSurfaces = Set<Surface>()
  @ObservationIgnored private var foreground = true
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var collector: RemoteMonitor?
  @ObservationIgnored private var task: Task<Void, Never>?

  private let directAsset: Bool

  init(connection: SshConnection, pausedByDefault: Bool = true, directAsset: Bool = false) {
    self.directAsset = directAsset
    self.connection = connection
    self.isPaused = pausedByDefault
  }

  deinit {
    delay?.cancel()
    expiration?.cancel()
    collector?.stop()
    task?.cancel()
  }

  func setConnected(_ connected: Bool) {
    self.connected = connected
    if connected {
      startIfNeeded()
    } else {
      stopTask()
      latest = nil
      errorKey = nil
      sampledAt = nil
      lastSampleDurationMs = nil
      history = []
      trendHistory = []
    }
  }
  func setVisible(_ visible: Bool, on surface: Surface = .inspector) {
    // SwiftUI can attach the destination before detaching the source.
    if visible {
      visibleSurfaces.insert(surface)
      startIfNeeded()
    } else {
      visibleSurfaces.remove(surface)
      if visibleSurfaces.isEmpty { stopTask() }
    }
  }
  func setForeground(_ foreground: Bool) {
    self.foreground = foreground
    if foreground { startIfNeeded() } else { stopTask() }
  }
  func start() {
    guard isPaused else { return }
    isPaused = false
    errorKey = nil
    startIfNeeded()
  }
  func togglePaused() {
    isPaused.toggle()
    if isPaused {
      stopTask()
    } else {
      errorKey = nil
      startIfNeeded()
    }
  }
  func retry() {
    stopTask()
    isPaused = false
    errorKey = nil
    startIfNeeded()
  }
  private func stopTask() {
    generation += 1
    expiration?.cancel()
    expiration = nil
    isStale = false
    delay?.cancel()
    delay = nil
    collector?.stop()
    collector = nil
    task?.cancel()
    task = nil
    isCollecting = false
    hasCurrentSample = false
  }
  private func startIfNeeded() {
    guard connected, !visibleSurfaces.isEmpty, foreground, !isPaused, task == nil, errorKey == nil
    else { return }
    let revision = generation
    do {
      let monitor =
        try directAsset ? connection.startAssetMonitor() : connection.startLinuxMonitor()
      collector = monitor
      isCollecting = true
      task = Task { [weak self] in
        defer { monitor.stop() }
        do {
          while !Task.isCancelled {
            guard self != nil else { return }
            let started = ContinuousClock.now
            let metrics = try await monitor.sample()
            let elapsed = started.duration(to: ContinuousClock.now)
            let ms = Int(
              max(
                1,
                elapsed.components.seconds * 1000
                  + elapsed.components.attoseconds / 1_000_000_000_000_000))
            guard !Task.isCancelled, self?.generation == revision else { return }
            self?.accept(metrics, durationMs: ms)
            // Changing the interval wakes only the delay. Keep the collector's
            // previous counters and never overlap two samples.
            let seconds = self?.intervalSeconds ?? 5
            let delay = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
            self?.delay = delay
            await delay.value
            guard self?.generation == revision else { return }
            self?.delay = nil
          }
        } catch {
          if !Task.isCancelled, self?.generation == revision {
            self?.errorKey =
              remoteCode(error) == .unsupported ? "monitor.unsupported" : remoteErrorKey(error)
            self?.isCollecting = false
            self?.task = nil
            self?.collector = nil
          }
        }
      }
    } catch {
      errorKey = remoteErrorKey(error)
      isCollecting = false
    }
  }
  private func scheduleExpiry() {
    expiration?.cancel()
    guard intervalSeconds > 0 else { return }
    let timeout = max(12, intervalSeconds * 2 + 2)
    expiration = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
      guard let self, isCollecting, hasCurrentSample else { return }
      isStale = true
    }
  }
  private func accept(_ metrics: ServerMetrics, durationMs: Int) {
    let date = Date()
    latest = metrics
    hasCurrentSample = true
    sampledAt = date
    lastSampleDurationMs = durationMs
    isStale = false
    scheduleExpiry()
    let point = MonitorPoint(date: date, metrics: metrics)
    history.append(point)
    trendHistory.append(TrendSample(point, segment: generation))
    // At the fastest supported interval (2 s), 451 points span fifteen minutes.
    if trendHistory.count > 451 { trendHistory.removeFirst(trendHistory.count - 451) }
    if history.count > 120 { history.removeFirst(history.count - 120) }
  }
}
