import Foundation
import Observation
import SwiftUI

public enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
  case system, light, dark
  public var id: String { rawValue }
  public var colorScheme: ColorScheme? {
    switch self {
    case .system: nil
    case .light: .light
    case .dark: .dark
    }
  }
  var titleKey: String { "appearance.\(rawValue)" }
}

public enum TerminalTheme: String, CaseIterable, Identifiable, Sendable {
  case followApp, light, dark
  public var id: String { rawValue }
  var titleKey: String { "terminalTheme.\(rawValue)" }
  public func resolvedScheme(appScheme: ColorScheme) -> ColorScheme {
    switch self {
    case .followApp: appScheme
    case .light: .light
    case .dark: .dark
    }
  }
}

public enum TerminalFont: String, CaseIterable, Identifiable, Sendable {
  case system, jetBrainsMono, menlo, courier
  public var id: String { rawValue }
  var titleKey: String { "terminalFont.\(rawValue)" }
}

public enum TerminalColorPreset: String, CaseIterable, Identifiable, Sendable {
  case conndock, tokyoNight, dracula, nord, solarized
  public var id: String { rawValue }
  var titleKey: String { "terminalPreset.\(rawValue)" }
}

@MainActor @Observable
public final class AppPreferences {
  @ObservationIgnored private let defaults: UserDefaults
  var pinnedHosts: [UUID] {
    didSet { defaults.set(pinnedHosts.map(\.uuidString), forKey: "start.pins") }
  }
  var favoriteOrder: [UUID] {
    didSet { defaults.set(favoriteOrder.map(\.uuidString), forKey: "hosts.favoriteOrder") }
  }
  var groupOrder: [UUID] {
    didSet { defaults.set(groupOrder.map(\.uuidString), forKey: "hosts.groupOrder") }
  }
  var highUsageFirst: Bool {
    didSet { defaults.set(highUsageFirst, forKey: "monitor.highUsageFirst") }
  }
  var trendMinutes: Int { didSet { defaults.set(trendMinutes, forKey: "monitor.minutes") } }
  var trendKind: MetricKind { didSet { defaults.set(trendKind.rawValue, forKey: "monitor.trend") } }

  // Order preferences contain only local IDs. New rows keep the library order.
  static func ordered<T>(_ values: [T], by order: [UUID], id: KeyPath<T, UUID>) -> [T] {
    guard !order.isEmpty else { return values }
    var lookup = Dictionary(values.map { ($0[keyPath: id], $0) }, uniquingKeysWith: { a, _ in a })
    let known = order.compactMap { lookup.removeValue(forKey: $0) }
    return known + values.filter { lookup[$0[keyPath: id]] != nil }
  }
  static func moving(_ id: UUID, to target: UUID, in ids: [UUID]) -> [UUID] {
    guard let from = ids.firstIndex(of: id), let to = ids.firstIndex(of: target) else { return ids }
    var result = ids
    result.insert(result.remove(at: from), at: to)
    return result
  }

  let remoteBookmarks: RemoteBookmarkStore
  let tunnelRules: TunnelRuleStore
  public var language: AppLanguage {
    didSet { defaults.set(language.rawValue, forKey: "app.language") }
  }
  public var appearance: AppAppearance {
    didSet { defaults.set(appearance.rawValue, forKey: "app.appearance") }
  }
  var workspaceAccent: WorkspaceAccent {
    didSet { defaults.set(workspaceAccent.rawValue, forKey: "app.workspaceAccent") }
  }
  public var terminalTheme: TerminalTheme {
    didSet { defaults.set(terminalTheme.rawValue, forKey: "terminal.theme") }
  }
  public var terminalFont: TerminalFont {
    didSet { defaults.set(terminalFont.rawValue, forKey: "terminal.font") }
  }
  public var terminalColorPreset: TerminalColorPreset {
    didSet { defaults.set(terminalColorPreset.rawValue, forKey: "terminal.colorPreset") }
  }
  static let monitorIntervals = [2, 5, 10, 30]
  var monitorInterval: Int {
    didSet { defaults.set(monitorInterval, forKey: "monitor.interval") }
  }
  public var terminalCopyOnSelect: Bool {
    didSet { defaults.set(terminalCopyOnSelect, forKey: "terminal.copyOnSelect") }
  }
  private var storedTerminalFontSize: Double
  public var terminalFontSize: Double {
    get { storedTerminalFontSize }
    set {
      storedTerminalFontSize = Self.dimension(newValue, fallback: 13, range: 10...24)
      defaults.set(storedTerminalFontSize, forKey: "terminal.fontSize")
    }
  }
  // Automatic layout changes never overwrite the user's panel choices.
  var focusMode = false
  var commandBarPinned: Bool {
    didSet { defaults.set(commandBarPinned, forKey: "layout.commandBarPinned") }
  }
  var filesOnlySession = false
  var compactWorkspace = false
  var compactHostRows: Bool {
    didSet { defaults.set(compactHostRows, forKey: "hosts.compactRows") }
  }
  private var preferredSidebar: Bool
  private var preferredInspector: Bool
  private var preferredFiles: Bool?

  public var sidebarVisible: Bool {
    get { !focusMode && preferredSidebar }
    set {
      focusMode = false
      preferredSidebar = newValue
      defaults.set(newValue, forKey: "layout.sidebarVisible")
    }
  }
  var inspectorOverview = false
  func showInspectorOverview() {
    focusMode = false
    inspectorOverview = true
  }
  public var inspectorVisible: Bool {
    get { !focusMode && (preferredInspector || inspectorOverview) }
    set {
      focusMode = false
      inspectorOverview = false
      preferredInspector = newValue
      defaults.set(newValue, forKey: "layout.inspectorVisible")
    }
  }
  public var filesVisible: Bool {
    get { !focusMode && (preferredFiles ?? filesOnlySession) }
    set {
      focusMode = false
      preferredFiles = newValue
      defaults.set(newValue, forKey: "layout.filesVisible")
    }
  }
  public var sidebarWidth: Double {
    didSet { defaults.set(sidebarWidth, forKey: "layout.sidebarWidth") }
  }
  public var inspectorWidth: Double {
    didSet { defaults.set(inspectorWidth, forKey: "layout.inspectorWidth") }
  }
  public var filesHeight: Double {
    didSet { defaults.set(filesHeight, forKey: "layout.filesHeight") }
  }
  public var sftpTreeVisible: Bool {
    didSet { defaults.set(sftpTreeVisible, forKey: "layout.sftpTreeVisible") }
  }
  public var sftpTreeWidth: Double {
    didSet { defaults.set(sftpTreeWidth, forKey: "layout.sftpTreeWidth") }
  }
  var jumpSingleClick: Bool {
    didSet { defaults.set(jumpSingleClick, forKey: "jump.singleClick") }
  }
  var jumpAutoLogin: Bool {
    didSet { defaults.set(jumpAutoLogin, forKey: "jump.autoLogin") }
  }
  var jumpAutoRefresh: Bool {
    didSet { defaults.set(jumpAutoRefresh, forKey: "jump.autoRefresh") }
  }
  static let jumpRefreshIntervals = [5, 15, 30, 60, 120]
  var jumpRefreshMinutes: Int {
    didSet { defaults.set(jumpRefreshMinutes, forKey: "jump.refreshMinutes") }
  }
  var jumpSaveAssets: Bool {
    didSet { defaults.set(jumpSaveAssets, forKey: "jump.saveAssets") }
  }
  var jumpSaveLogins: Bool {
    didSet { defaults.set(jumpSaveLogins, forKey: "jump.saveLogins") }
  }
  enum JumpFileStartup: String, CaseIterable {
    case manual, afterLogin, previous
    static let defaultValue = Self.afterLogin
  }
  var jumpFileStartup: JumpFileStartup {
    didSet { defaults.set(jumpFileStartup.rawValue, forKey: "jump.fileStartup") }
  }
  var rememberJumpPath: Bool {
    didSet { defaults.set(rememberJumpPath, forKey: "jump.rememberPath") }
  }
  public var followTerminalDirectory: Bool {
    didSet { defaults.set(followTerminalDirectory, forKey: "sftp.followTerminalDirectory") }
  }
  #if os(macOS)
    public private(set) var downloadDirectoryPath: String?
    @ObservationIgnored private var downloadDirectoryBookmark: Data?
  #endif

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    func ids(_ key: String) -> [UUID] {
      var seen = Set<UUID>()
      return (defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:)).filter {
        seen.insert($0).inserted
      }
    }
    pinnedHosts = Array(ids("start.pins").prefix(3))
    groupOrder = ids("hosts.groupOrder")
    favoriteOrder = ids("hosts.favoriteOrder")
    highUsageFirst = defaults.object(forKey: "monitor.highUsageFirst") as? Bool ?? true
    let minutes = defaults.integer(forKey: "monitor.minutes")
    trendMinutes = [1, 5, 15].contains(minutes) ? minutes : 1
    let metric = MetricKind(rawValue: defaults.string(forKey: "monitor.trend") ?? "")
    trendKind = metric == .disk ? .cpu : metric ?? .cpu
    compactHostRows = defaults.object(forKey: "hosts.compactRows") as? Bool ?? true
    commandBarPinned = defaults.bool(forKey: "layout.commandBarPinned")
    let interval = defaults.integer(forKey: "monitor.interval")
    monitorInterval = Self.monitorIntervals.contains(interval) ? interval : 5
    remoteBookmarks = RemoteBookmarkStore(defaults: defaults)
    tunnelRules = TunnelRuleStore(defaults: defaults)
    language =
      AppLanguage(rawValue: defaults.string(forKey: "app.language") ?? "") ?? .simplifiedChinese
    appearance = AppAppearance(rawValue: defaults.string(forKey: "app.appearance") ?? "") ?? .system
    workspaceAccent =
      WorkspaceAccent(rawValue: defaults.string(forKey: "app.workspaceAccent") ?? "") ?? .blue
    terminalTheme =
      TerminalTheme(rawValue: defaults.string(forKey: "terminal.theme") ?? "") ?? .followApp
    terminalFont = TerminalFont(rawValue: defaults.string(forKey: "terminal.font") ?? "") ?? .system
    terminalColorPreset =
      TerminalColorPreset(rawValue: defaults.string(forKey: "terminal.colorPreset") ?? "")
      ?? .conndock
    terminalCopyOnSelect = defaults.object(forKey: "terminal.copyOnSelect") as? Bool ?? false
    storedTerminalFontSize = Self.dimension(
      defaults.double(forKey: "terminal.fontSize"), fallback: 13, range: 10...24)
    preferredSidebar = defaults.object(forKey: "layout.sidebarVisible") as? Bool ?? true
    preferredInspector = defaults.bool(forKey: "layout.inspectorVisible")
    preferredFiles = defaults.object(forKey: "layout.filesVisible") as? Bool
    sidebarWidth = Self.dimension(
      defaults.double(forKey: "layout.sidebarWidth"), fallback: 228, range: 200...340)
    inspectorWidth = Self.dimension(
      defaults.double(forKey: "layout.inspectorWidth"), fallback: 264, range: 240...360)
    filesHeight = Self.dimension(
      defaults.double(forKey: "layout.filesHeight"), fallback: 230, range: 160...420)
    sftpTreeVisible = defaults.object(forKey: "layout.sftpTreeVisible") as? Bool ?? true
    sftpTreeWidth = Self.dimension(
      defaults.double(forKey: "layout.sftpTreeWidth"), fallback: 196, range: 140...320)
    jumpSingleClick = defaults.object(forKey: "jump.singleClick") as? Bool ?? true
    jumpAutoLogin = defaults.object(forKey: "jump.autoLogin") as? Bool ?? true
    jumpAutoRefresh = defaults.object(forKey: "jump.autoRefresh") as? Bool ?? true
    jumpSaveAssets = defaults.object(forKey: "jump.saveAssets") as? Bool ?? true
    jumpSaveLogins = defaults.object(forKey: "jump.saveLogins") as? Bool ?? true
    let refreshMinutes = defaults.integer(forKey: "jump.refreshMinutes")
    jumpRefreshMinutes = Self.jumpRefreshIntervals.contains(refreshMinutes) ? refreshMinutes : 30
    jumpFileStartup =
      JumpFileStartup(rawValue: defaults.string(forKey: "jump.fileStartup") ?? "") ?? .defaultValue
    rememberJumpPath = defaults.bool(forKey: "jump.rememberPath")
    followTerminalDirectory =
      defaults.object(forKey: "sftp.followTerminalDirectory") as? Bool ?? false
    #if os(macOS)
      downloadDirectoryBookmark = defaults.data(forKey: "sftp.downloadDirectoryBookmark")
      downloadDirectoryPath = defaults.string(forKey: "sftp.downloadDirectoryPath")
    #endif
  }

  private static func dimension(_ value: Double, fallback: Double, range: ClosedRange<Double>)
    -> Double
  {
    value.isFinite && range.contains(value) ? value : fallback
  }

  public static func forCurrentProcess() -> AppPreferences {
    // A separate domain keeps UI automation from touching the user's choices.
    if ProcessInfo.processInfo.environment["CONNDOCK_UI_TESTING"] == "1",
      let defaults = UserDefaults(suiteName: "ConnDock.UITesting")
    {
      if ProcessInfo.processInfo.environment["CONNDOCK_RESET_PREFERENCES"] == "1" {
        defaults.removePersistentDomain(forName: "ConnDock.UITesting")
      }
      return AppPreferences(defaults: defaults)
    }
    return AppPreferences()
  }

  public func text(_ key: String) -> String { L10n.text(key, language: language) }

  public func resetLayout() {
    sidebarVisible = true
    inspectorOverview = false
    preferredInspector = false
    commandBarPinned = false
    preferredFiles = nil
    defaults.removeObject(forKey: "layout.inspectorVisible")
    defaults.removeObject(forKey: "layout.filesVisible")
    sidebarWidth = 228
    inspectorWidth = 264
    filesHeight = 230
    sftpTreeVisible = true
    sftpTreeWidth = 196
  }

  #if os(macOS)
    public var hasCustomDownloadDirectory: Bool { downloadDirectoryBookmark != nil }

    public var effectiveDownloadDirectoryDisplayPath: String {
      let raw = downloadDirectoryPath ?? Self.defaultDownloadsDirectory.path
      let home = Self.realUserHomePath
      if raw == home { return "~" }
      if raw.hasPrefix(home + "/") {
        return "~" + String(raw.dropFirst(home.count))
      }
      return raw
    }

    public func setCustomDownloadDirectory(_ url: URL) throws {
      let bookmark = try url.bookmarkData(
        options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
      downloadDirectoryBookmark = bookmark
      downloadDirectoryPath = url.path
      defaults.set(bookmark, forKey: "sftp.downloadDirectoryBookmark")
      defaults.set(url.path, forKey: "sftp.downloadDirectoryPath")
    }

    public func resetDownloadDirectory() {
      downloadDirectoryBookmark = nil
      downloadDirectoryPath = nil
      defaults.removeObject(forKey: "sftp.downloadDirectoryBookmark")
      defaults.removeObject(forKey: "sftp.downloadDirectoryPath")
    }

    func resolveDownloadDirectory() -> DownloadDirectoryLease {
      if let bookmark = downloadDirectoryBookmark {
        var isStale = false
        if let url = try? URL(
          resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil,
          bookmarkDataIsStale: &isStale)
        {
          let accessed = url.startAccessingSecurityScopedResource()
          if isStale, accessed,
            let refreshed = try? url.bookmarkData(
              options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
          {
            downloadDirectoryBookmark = refreshed
            downloadDirectoryPath = url.path
            defaults.set(refreshed, forKey: "sftp.downloadDirectoryBookmark")
            defaults.set(url.path, forKey: "sftp.downloadDirectoryPath")
          }
          return DownloadDirectoryLease(url: url, scoped: accessed)
        }
      }
      return DownloadDirectoryLease(url: Self.defaultDownloadsDirectory, scoped: false)
    }

    private static var defaultDownloadsDirectory: URL {
      if let url = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
        return url.resolvingSymlinksInPath()
      }
      return URL(fileURLWithPath: realUserHomePath).appendingPathComponent(
        "Downloads", isDirectory: true)
    }

    private static var realUserHomePath: String {
      if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
        return String(cString: dir)
      }
      return NSHomeDirectory()
    }
  #endif
}

#if os(macOS)
  final class DownloadDirectoryLease: @unchecked Sendable {
    let url: URL
    private let scoped: Bool

    init(url: URL, scoped: Bool) {
      self.url = url
      self.scoped = scoped
    }

    deinit {
      if scoped { url.stopAccessingSecurityScopedResource() }
    }
  }
#endif
