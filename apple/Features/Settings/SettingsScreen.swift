import SSHCoreBridge
import SwiftUI

#if os(macOS)
  import AppKit
#endif

private enum SettingsCategory: String, CaseIterable, Identifiable, Hashable {
  case general, appearance, terminal, shortcuts, security, mcp, about
  var id: String { rawValue }
  var titleKey: String { "settings.\(rawValue)" }
  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .appearance: "circle.lefthalf.filled"
    case .terminal: "terminal"
    case .shortcuts: "keyboard"
    case .security: "lock.shield"
    case .mcp: "point.3.connected.trianglepath.dotted"
    case .about: "info.circle"
    }
  }
  var searchKeys: [String] {
    switch self {
    case .general:
      [
        "settings.language", "settings.downloadLocation", "backup.title", "backup.export",
        "backup.import", "sftp.followTerminal", "settings.sessionTools", "settings.monitorInterval",
        "jms.assets", "jms.saveAssets", "jms.saveLogins", "jms.refreshInterval", "jms.clearCache",
      ]
    case .appearance:
      [
        "settings.mode", "appearance.accent", "layout.title", "layout.sidebar", "layout.inspector",
        "layout.files",
        "layout.pinCommandBar",
        "layout.reset", "hosts.compactRows", "sftp.showTree", "settings.panelSizes",
        "settings.treeWidth",
      ] + AppAppearance.allCases.map(\.titleKey) + WorkspaceAccent.allCases.map(\.titleKey)
    case .terminal:
      [
        "settings.terminalFont", "settings.terminalFontSize", "settings.terminalColors",
        "settings.terminalPalette", "settings.copyOnSelect",
      ] + TerminalColorPreset.allCases.map(\.titleKey)
    case .shortcuts: SettingsScreen.shortcuts.flatMap { [$0.title] + $0.items.map { $0.key } }
    case .security:
      [
        "settings.credentials", "settings.recording", "privacy.title", "privacy.telemetry",
        "settings.keychainLocal",
      ]
    case .mcp: ["mcp.connectTimeout", "mcp.audit", "mcp.commandPolicy", "privacy.mcpDetail"]
    case .about: ["settings.release", "settings.buildType", "settings.rustBridge"]
    }
  }

  static var available: [Self] {
    #if os(macOS)
      allCases
    #else
      allCases.filter { $0 != .mcp && $0 != .shortcuts }
    #endif
  }
}

public struct SettingsScreen: View {
  #if os(macOS)
    @Environment(WorkspaceState.self) private var workspace
    @State private var confirmCacheClear = false
  #endif
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.colorScheme) private var scheme
  @State private var selection: SettingsCategory = .general
  @State private var path: [SettingsCategory] = []
  @State private var coreVersion: String?
  @State private var folderError = false
  @State private var categoryQuery = ""
  @State private var shortcutQuery = ""
  @State private var showSizes = false
  @State private var confirmLayoutReset = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private let onClose: (() -> Void)?

  public init(onClose: (() -> Void)? = nil) { self.onClose = onClose }

  public var body: some View {
    Group {
      #if os(macOS)
        splitSettings
          .frame(minWidth: 700, idealWidth: 860, minHeight: 480, idealHeight: 680)
      #else
        GeometryReader { geometry in
          if geometry.size.width >= 700 {
            NavigationStack {
              splitSettings
                .navigationTitle(preferences.text("settings.title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { closeToolbar }
            }
          } else {
            compactSettings
          }
        }
      #endif
    }
    .background(palette.shell)
    .environment(\.locale, preferences.language.locale)
    .environment(\.workspaceAccent, preferences.workspaceAccent)
    .preferredColorScheme(preferences.appearance.colorScheme)
    .tint(palette.accent)
  }

  private var palette: WorkspacePalette {
    WorkspacePalette(scheme: scheme, accentStyle: preferences.workspaceAccent)
  }

  private var matchingCategories: [SettingsCategory] {
    let terms = categoryQuery.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !terms.isEmpty else { return SettingsCategory.available }
    return SettingsCategory.available.filter { category in
      let names = ([category.titleKey] + category.searchKeys).map { preferences.text($0) }
      return terms.allSatisfy { term in names.contains { $0.localizedStandardContains(term) } }
    }
  }

  private var splitSettings: some View {
    return HStack(spacing: 0) {
      VStack(alignment: .leading, spacing: WorkspaceMetrics.sectionGap) {
        Copy("settings.title")
          .font(.system(size: 15, weight: .semibold))
          .padding(.horizontal, 10)
          .padding(.top, 8)
        #if os(macOS)
          SettingsSearchField(key: "settings.findCategory", query: $categoryQuery) {
            if let first = matchingCategories.first {
              selection = first
              categoryQuery = ""
            }
          }
        #endif
        VStack(spacing: 2) {
          if matchingCategories.isEmpty {
            FilterEmptyState(message: "settings.noMatches", actionKey: "hosts.resetFilter") {
              categoryQuery = ""
            }
            .fixedSize(horizontal: false, vertical: true)
          }
          ForEach(matchingCategories) { category in
            let selected = selection == category
            Button {
              selection = category
              categoryQuery = ""
            } label: {
              HStack(spacing: 9) {
                Image(systemName: category.symbol)
                  .font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                  .foregroundStyle(selected ? palette.accentForeground : Color.secondary)
                  .frame(width: 18)
                  .accessibilityHidden(true)
                #if os(macOS)
                  Text.highlighted(
                    preferences.text(category.titleKey), query: categoryQuery, palette: palette
                  )
                  .lineLimit(1).minimumScaleFactor(0.9)
                  .font(.system(size: 13, weight: selected ? .medium : .regular))
                  .foregroundStyle(selected ? .primary : .secondary)
                #else
                  Copy(category.titleKey)
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                #endif
                Spacer(minLength: 0)
              }
              .padding(.horizontal, 10)
              .padding(.vertical, 8)
              .contentShape(Rectangle())
            }
            #if os(macOS)
              .buttonStyle(SidebarButtonStyle(selected: selected))
            #else
              .buttonStyle(.plain)
              .background(
                selected ? palette.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
            #endif
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("settingsCategory.\(category.rawValue)")
          }
        }
        Spacer()
        HStack(spacing: 6) {
          BrandIcon(size: 14)
            .foregroundStyle(.secondary)
          Copy("app.displayName")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
      }
      .padding(WorkspaceMetrics.sectionGap)
      .frame(width: 192)
      .background(palette.shell)

      detail(selection, showHeading: true)
        .id(selection)
        .transition(.opacity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : WorkspaceMotion.selection, value: selection)
        .background(palette.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(palette.border, lineWidth: 0.9)
        }
        .padding(.top, 10)
        .padding(.trailing, 10)
        .padding(.bottom, 10)
    }
    .background(palette.shell)
  }

  #if os(iOS)
    private var compactSettings: some View {
      NavigationStack(path: $path) {
        List(SettingsCategory.available) { category in
          NavigationLink(value: category) {
            SymbolLabel(key: category.titleKey, symbol: category.symbol)
              .padding(.vertical, 7)
          }
          .accessibilityIdentifier("settingsCategory.\(category.rawValue)")
          .listRowBackground(WorkspacePalette(scheme: scheme).raised)
        }
        .scrollContentBackground(.hidden)
        .background(WorkspacePalette(scheme: scheme).canvas)
        .navigationTitle(preferences.text("settings.title"))
        .toolbar { closeToolbar }
        .navigationDestination(for: SettingsCategory.self) { category in
          detail(category, showHeading: false)
            .navigationTitle(preferences.text(category.titleKey))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { closeToolbar }
        }
      }
    }

    @ToolbarContentBuilder
    private var closeToolbar: some ToolbarContent {
      if let onClose {
        ToolbarItem(placement: .confirmationAction) {
          Button(preferences.text("action.done"), action: onClose)
            .accessibilityIdentifier("closeSettings")
        }
      }
    }
  #endif

  private func detail(_ category: SettingsCategory, showHeading: Bool) -> some View {
    return VStack(alignment: .leading, spacing: 0) {
      if showHeading {
        Copy(category.titleKey)
          .font(.system(size: 18, weight: .semibold))
          .padding(.horizontal, 22)
          .padding(.top, 20)
          .padding(.bottom, 8)
      }
      #if os(macOS)
        if category == .shortcuts {
          SettingsSearchField(key: "settings.findShortcut", query: $shortcutQuery)
            .padding(.horizontal, 22).padding(.top, 6)
        }
      #endif
      Form {
        settingsRows(category)
          .listRowBackground(palette.raised.opacity(scheme == .dark ? 0.72 : 0.55))
      }
      .formStyle(.grouped)
      #if os(macOS)
        .workspaceForm(palette)
      #else
        .scrollContentBackground(.hidden)
      #endif
      .id(category)
    }
    .background(palette.canvas)
    .task(id: category) {
      guard category == .about else { return }
      coreVersion = await BridgeProbe.shared.readInfo().version
    }
  }

  @ViewBuilder
  private func settingsRows(_ category: SettingsCategory) -> some View {
    @Bindable var preferences = preferences
    switch category {
    case .general:
      Section {
        Picker(preferences.text("settings.language"), selection: $preferences.language) {
          ForEach(AppLanguage.allCases) { language in Copy(language.titleKey).tag(language) }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("languagePicker")
      } footer: {
        Copy("settings.languageDetail")
      }
      #if os(macOS)
        Section {
          HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
              Copy("settings.downloadLocation")
              Text(verbatim: preferences.effectiveDownloadDirectoryDisplayPath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(Text(verbatim: preferences.effectiveDownloadDirectoryDisplayPath))
            }
            Spacer(minLength: 8)
            if preferences.hasCustomDownloadDirectory {
              Button(preferences.text("settings.resetDefault")) {
                preferences.resetDownloadDirectory()
                folderError = false
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .accessibilityIdentifier("settings.resetDownloadFolder")
            }
            Button(preferences.text("settings.chooseFolder")) {
              Task { await chooseDownloadFolder() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("settings.chooseDownloadFolder")
          }
        } footer: {
          VStack(alignment: .leading, spacing: 4) {
            if folderError {
              SymbolLabel(key: "settings.folderError", symbol: "exclamationmark.triangle")
                .foregroundStyle(.red)
            }
            Copy("settings.downloadLocationDetail")
          }
        }
      #endif
      ConfigurationBackupSection()
      #if os(macOS)
        Section {
          Toggle(
            preferences.text("sftp.followTerminal"), isOn: $preferences.followTerminalDirectory)
          Toggle(preferences.text("jms.saveAssets"), isOn: $preferences.jumpSaveAssets)
            .onChange(of: preferences.jumpSaveAssets) { _, _ in
              workspace.library?.jumpDirectory.applyCachePreferences()
            }
          Toggle(preferences.text("jms.saveLogins"), isOn: $preferences.jumpSaveLogins)
            .onChange(of: preferences.jumpSaveLogins) { _, _ in
              workspace.library?.jumpDirectory.applyCachePreferences()
            }
          Toggle(preferences.text("jms.autoRefresh"), isOn: $preferences.jumpAutoRefresh)
            .onChange(of: preferences.jumpAutoRefresh) { _, enabled in
              if !enabled { workspace.cancelBackgroundMenus() }
            }
          if preferences.jumpAutoRefresh {
            Picker(
              preferences.text("jms.refreshInterval"), selection: $preferences.jumpRefreshMinutes
            ) {
              ForEach(AppPreferences.jumpRefreshIntervals, id: \.self) { minutes in
                Text(verbatim: String(format: preferences.text("jms.minutes"), Int32(minutes))).tag(
                  minutes)
              }
            }
          }
          HStack {
            Copy("jms.cacheDetail").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(preferences.text("jms.clearCache")) { confirmCacheClear = true }
              .controlSize(.small)
              .confirmationDialog(
                preferences.text("jms.confirmClear"), isPresented: $confirmCacheClear,
                titleVisibility: .visible
              ) {
                Button(preferences.text("jms.clearCache"), role: .destructive) {
                  workspace.clearAssetCache()
                }
                Button(preferences.text("action.cancel"), role: .cancel) {}
              }
          }
          if workspace.library?.jumpDirectory.cacheErrors.isEmpty == false {
            Copy("jms.cacheError").font(.caption).foregroundStyle(.orange)
          }
          Toggle(preferences.text("jms.singleClick"), isOn: $preferences.jumpSingleClick)
          Toggle(preferences.text("jms.autoLogin"), isOn: $preferences.jumpAutoLogin)
          Copy("jms.autoLoginDetail").font(.caption).foregroundStyle(.secondary)
          Picker(preferences.text("jms.fileStartup"), selection: $preferences.jumpFileStartup) {
            Copy("jms.manual").tag(AppPreferences.JumpFileStartup.manual)
            Copy("jms.afterLogin").tag(AppPreferences.JumpFileStartup.afterLogin)
            Copy("jms.previous").tag(AppPreferences.JumpFileStartup.previous)
          }
          Toggle(preferences.text("jms.rememberPath"), isOn: $preferences.rememberJumpPath)
          Copy("jms.filePrivacy").font(.caption).foregroundStyle(.secondary)
          Picker(
            preferences.text("settings.monitorInterval"), selection: $preferences.monitorInterval
          ) {
            ForEach(AppPreferences.monitorIntervals, id: \.self) { seconds in
              Text(verbatim: String(format: preferences.text("monitor.seconds"), Int32(seconds)))
                .tag(seconds)
            }
          }
        } header: {
          Copy("settings.sessionTools")
        }
      #endif
    case .appearance:
      Section {
        #if os(macOS)
          HStack(spacing: 14) {
            ForEach(AppAppearance.allCases) { mode in
              appearanceChoice(mode)
            }
          }
          .padding(.vertical, 6)
          .accessibilityElement(children: .contain)
          .accessibilityLabel(preferences.text("settings.mode"))
          .accessibilityIdentifier("appearancePicker")
          Picker(preferences.text("appearance.accent"), selection: $preferences.workspaceAccent) {
            ForEach(WorkspaceAccent.allCases, id: \.self) { accent in
              HStack {
                Circle().fill(
                  WorkspacePalette(scheme: scheme, accentStyle: accent).accentForeground
                )
                .frame(width: 10, height: 10)
                Copy(accent.titleKey)
              }.tag(accent)
            }
          }
          .pickerStyle(.radioGroup)
          .horizontalRadioGroupLayout()
          .accessibilityIdentifier("workspaceAccentPicker")
        #else
          Picker(preferences.text("settings.mode"), selection: $preferences.appearance) {
            ForEach(AppAppearance.allCases) { mode in Copy(mode.titleKey).tag(mode) }
          }
          .pickerStyle(.segmented)
          .accessibilityIdentifier("appearancePicker")
        #endif
      } footer: {
        Copy("settings.appearanceDetail")
      }
      #if os(macOS)
        Section {
          Toggle(preferences.text("layout.sidebar"), isOn: $preferences.sidebarVisible)
          Toggle(preferences.text("layout.inspector"), isOn: $preferences.inspectorVisible)
          Toggle(preferences.text("layout.files"), isOn: $preferences.filesVisible)
          Toggle(preferences.text("layout.pinCommandBar"), isOn: $preferences.commandBarPinned)
          Toggle(preferences.text("sftp.showTree"), isOn: $preferences.sftpTreeVisible)
          Toggle(preferences.text("hosts.compactRows"), isOn: $preferences.compactHostRows)
          DisclosureGroup(preferences.text("settings.panelSizes"), isExpanded: $showSizes) {
            dimension("layout.sidebar", $preferences.sidebarWidth, 200...340)
            dimension("layout.inspector", $preferences.inspectorWidth, 240...360)
            dimension("layout.files", $preferences.filesHeight, 160...420)
            dimension("settings.treeWidth", $preferences.sftpTreeWidth, 140...320)
            Copy("settings.panelSizesDetail").font(.caption).foregroundStyle(.secondary)
          }
          Button(preferences.text("layout.reset")) { confirmLayoutReset = true }
            .confirmationDialog(
              preferences.text("layout.reset"), isPresented: $confirmLayoutReset,
              titleVisibility: .visible
            ) {
              Button(preferences.text("layout.reset")) { preferences.resetLayout() }
              Button(preferences.text("action.cancel"), role: .cancel) {}
            } message: {
              Copy("settings.layoutDetail")
            }
        } header: {
          Copy("layout.title")
        } footer: {
          Copy("settings.layoutDetail")
        }
      #endif
    case .shortcuts:
      shortcutSections
    case .terminal:
      Section {
        Picker(preferences.text("settings.terminalFont"), selection: $preferences.terminalFont) {
          ForEach(TerminalFont.available) { font in Copy(font.titleKey).tag(font) }
        }
        .accessibilityIdentifier("terminalFontPicker")
        Stepper(value: $preferences.terminalFontSize, in: 10...24, step: 1) {
          HStack {
            Copy("settings.terminalFontSize")
            Spacer()
            Text(preferences.terminalFontSize, format: .number.precision(.fractionLength(0)))
              .monospacedDigit()
          }
        }.accessibilityIdentifier("terminalFontSize")
        Picker(preferences.text("settings.terminalColors"), selection: $preferences.terminalTheme) {
          ForEach(TerminalTheme.allCases) { theme in Copy(theme.titleKey).tag(theme) }
        }
        .accessibilityIdentifier("terminalThemePicker")
        #if os(macOS)
          Picker(
            preferences.text("settings.terminalPalette"),
            selection: $preferences.terminalColorPreset
          ) {
            ForEach(TerminalColorPreset.allCases) { preset in Copy(preset.titleKey).tag(preset) }
          }
          .accessibilityIdentifier("terminalPalettePicker")
          Toggle(
            preferences.text("settings.copyOnSelect"), isOn: $preferences.terminalCopyOnSelect
          )
          .accessibilityIdentifier("terminalCopyOnSelect")
        #endif
      } footer: {
        Copy("settings.terminalDetail")
      }
      #if os(macOS)
        Section {
          terminalPreviewCard
            .listRowInsets(EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10))
        } header: {
          HStack {
            Copy("settings.terminalPreview")
            Spacer()
            Copy(preferences.terminalFont.titleKey)
            Text(preferences.terminalFontSize, format: .number.precision(.fractionLength(0)))
              .monospacedDigit()
            Copy(preferences.terminalColorPreset.titleKey)
          }.lineLimit(1)
        }
      #endif
    case .security:
      Section {
        LabeledContent {
          Copy("settings.keychainLocal").foregroundStyle(.secondary)
        } label: {
          Copy("settings.credentials")
        }
        LabeledContent {
          Copy("settings.off").foregroundStyle(.secondary)
        } label: {
          Copy("settings.recording")
        }
        LabeledContent {
          Copy("settings.off").foregroundStyle(.secondary)
        } label: {
          Copy("privacy.telemetry")
        }
      } footer: {
        Copy("privacy.trustDetail")
      }
      Section {
        Copy("privacy.localDetail").fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("privacyLocalData")
        Copy("privacy.filesDetail").fixedSize(horizontal: false, vertical: true)
      } header: {
        Copy("privacy.title")
      }
      Section {
        Copy("privacy.directDetail").fixedSize(horizontal: false, vertical: true)
        #if os(macOS)
          Copy("privacy.mcpDetail").fixedSize(horizontal: false, vertical: true)
        #endif
      } header: {
        Copy("privacy.connections")
      }
    case .mcp:
      #if os(macOS)
        MCPSettings()
      #else
        EmptyView()
      #endif
    case .about:
      Section {
        LabeledContent {
          Copy("app.fullDisplayName").foregroundStyle(.secondary)
        } label: {
          Copy("settings.appName")
        }
        LabeledContent {
          Text(
            verbatim:
              "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"))"
          )
          .monospacedDigit().foregroundStyle(.secondary)
          .accessibilityIdentifier("appBuildVersion")
        } label: {
          Copy("settings.release")
        }
        LabeledContent {
          Copy(buildTypeKey).foregroundStyle(.secondary)
        } label: {
          Copy("settings.buildType")
        }
        LabeledContent {
          if let coreVersion {
            Text(verbatim: coreVersion).monospaced().foregroundStyle(.secondary)
          } else {
            ProgressView().controlSize(.small)
          }
        } label: {
          Copy("settings.rustBridge")
        }
        .accessibilityIdentifier("rustBridgeVersion")
      } footer: {
        Copy("settings.bridgeDetail")
      }
    }
  }
  nonisolated fileprivate static let shortcuts:
    [(title: String, items: [(key: String, keys: String)])] = [
      (
        "settings.general",
        [
          ("action.newHost", "⌘N"),
          ("action.findHost", "⌘K"),
          ("quickConnect.title", "⌘P"),
          ("settings.title", "⌘,"),
        ]
      ),
      (
        "settings.terminal",
        [
          ("action.newTerminal", "⌘T"),
          ("action.closeTab", "⌘W"),
          ("terminal.tab.list", "⇧⌘T"),
          ("terminal.tab.previous", "⇧⌘["),
          ("terminal.tab.next", "⇧⌘]"),
          ("settings.firstTabs", "⌘1 – ⌘8"),
          ("settings.lastTab", "⌘9"),
          ("terminal.split.horizontal", "⌘D"),
          ("terminal.split.vertical", "⇧⌘D"),
          ("terminal.split.other", "⌥⌘]"),
          ("terminal.split.swap", "⌥⌘S"),
          ("terminal.find.title", "⌘F"),
          ("terminal.font.increase", "⌘="),
          ("terminal.font.decrease", "⌘−"),
          ("terminal.font.reset", "⌘0"),
        ]
      ),
      (
        "layout.title",
        [
          ("settings.focusMode", "⇧⌘F"),
          ("layout.sidebar", "⌘B"),
          ("layout.inspector", "⌘I"),
          ("layout.files", "⌘J"),
          ("terminal.commandInput.title", "⇧⌘J"),
        ]
      ),
      (
        "sftp.files",
        [
          ("sftp.editPath", "⌘L"),
          ("settings.saveRemoteFile", "⌘S"),
          ("sftp.selectEntry", "↑ ↓"),
          ("sftp.batch.extend", "⇧↑ ⇧↓"),
          ("sftp.batch.selectAll", "⌘A"),
          ("sftp.batch.copyPaths", "⌥⌘C"),
          ("sftp.preview.selection", "␣"),
          ("sftp.info", "⌥⌘I"),
          ("sftp.rename", "F2"),
          ("sftp.batch.delete", "⌘⌫"),
          ("sftp.batch.clear", "Esc"),
          ("sftp.openEntry", "↩"),
          ("sftp.exitFilter", "Esc"),
        ]
      ),
    ]

  nonisolated static func shortcutAliases(_ keys: String) -> String {
    keys.replacingOccurrences(of: "⌘", with: "cmd ")
      .replacingOccurrences(of: "⇧", with: "shift ")
      .replacingOccurrences(of: "⌥", with: "option ")
      .replacingOccurrences(of: "−", with: "-")
      .replacingOccurrences(of: "␣", with: "space")
      .replacingOccurrences(of: "↩", with: "enter")
      .replacingOccurrences(of: "⌫", with: "delete")
  }

  @ViewBuilder private var shortcutSections: some View {
    let terms = shortcutQuery.replacingOccurrences(of: "+", with: " ").split(
      whereSeparator: \.isWhitespace
    ).map(String.init)
    let groups = Self.shortcuts.map { group in
      (
        title: group.title,
        items: group.items.filter { item in
          guard !terms.isEmpty else { return true }
          let aliases = Self.shortcutAliases(item.keys)
          let text = [
            preferences.text(group.title), preferences.text(item.key), item.keys, aliases,
          ]
          let tokens = aliases.lowercased().split(whereSeparator: \.isWhitespace)
          return terms.allSatisfy { term in
            if term.count == 1 && term.first?.isASCII == true && term.first?.isLetter == true {
              return tokens.contains(Substring(term.lowercased()))
            }
            return text.contains { $0.localizedStandardContains(term) }
          }
        }
      )
    }.filter { !$0.items.isEmpty }
    if groups.isEmpty {
      HStack {
        Copy("settings.noMatches").foregroundStyle(.secondary)
        Spacer()
        Button(preferences.text("hosts.clearSearch")) { shortcutQuery = "" }.buttonStyle(.link)
      }
    }
    ForEach(groups, id: \.title) { group in
      Section {
        ForEach(group.items, id: \.key) { item in
          LabeledContent {
            ShortcutHint(keys: item.keys)
          } label: {
            Copy(item.key)
          }
        }
      } header: {
        HStack {
          Copy(group.title)
          Spacer()
          Text(group.items.count, format: .number).monospacedDigit()
        }
      }
    }
  }

  private var buildTypeKey: String {
    switch Bundle.main.object(forInfoDictionaryKey: "ConnDockBuildConfiguration") as? String {
    case "Local": "settings.localBuild"
    case "Release": "settings.releaseCandidate"
    default: "settings.developmentPreview"
    }
  }

  #if os(macOS)
    private func dimension(_ key: String, _ value: Binding<Double>, _ range: ClosedRange<Double>)
      -> some View
    {
      Stepper(value: value, in: range, step: 2) {
        HStack {
          Copy(key)
          Spacer()
          Text(value.wrappedValue, format: .number.precision(.fractionLength(0))).monospacedDigit()
        }
      }
    }

    private func appearanceChoice(_ mode: AppAppearance) -> some View {
      let selected = preferences.appearance == mode
      return Button {
        preferences.appearance = mode
      } label: {
        VStack(spacing: 8) {
          ZStack {
            if mode == .system {
              appearanceSample(.light)
              appearanceSample(.dark).mask {
                HStack(spacing: 0) {
                  Color.clear
                  Color.black
                }
              }
            } else {
              appearanceSample(mode == .dark ? .dark : .light)
            }
          }
          .frame(maxWidth: .infinity).frame(height: 84)
          .clipShape(RoundedRectangle(cornerRadius: 8))
          .overlay {
            RoundedRectangle(cornerRadius: 8)
              .strokeBorder(
                selected ? palette.accent : palette.activeTabBorder, lineWidth: selected ? 2 : 1)
          }
          .accessibilityHidden(true)
          HStack(spacing: 5) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
              .foregroundStyle(selected ? palette.accentForeground : Color.secondary)
            Copy(mode.titleKey).font(.callout.weight(selected ? .semibold : .regular))
          }
        }.contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .animation(reduceMotion ? nil : WorkspaceMotion.selection, value: selected)
      .accessibilityLabel(preferences.text(mode.titleKey))
      .accessibilityAddTraits(selected ? .isSelected : [])
      .accessibilityIdentifier("appearance.\(mode.rawValue)")
    }

    private func appearanceSample(_ appearance: ColorScheme) -> some View {
      let colors = WorkspacePalette(scheme: appearance, accentStyle: preferences.workspaceAccent)
      return VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 3) {
          ForEach(0..<3, id: \.self) { _ in
            Circle().fill(colors.terminalSecondary.opacity(0.5)).frame(width: 4, height: 4)
          }
        }
        HStack(alignment: .top, spacing: 7) {
          VStack(spacing: 5) {
            ForEach(0..<4, id: \.self) { row in
              Capsule().fill(row == 0 ? colors.accent : colors.terminalSecondary.opacity(0.3))
                .frame(width: 24, height: 4)
            }
          }.padding(.top, 4)
          VStack(alignment: .leading, spacing: 5) {
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
              .foregroundStyle(colors.accent)
            Capsule().fill(colors.terminalSecondary.opacity(0.55)).frame(height: 3)
            Capsule().fill(colors.terminalSecondary.opacity(0.35)).frame(width: 36, height: 3)
            Spacer(minLength: 0)
          }
          .padding(7)
          .background(colors.canvas, in: RoundedRectangle(cornerRadius: 4))
        }
      }.padding(9).background(colors.shell)
    }

    private func chooseDownloadFolder() async {
      let panel = NSOpenPanel()
      panel.canChooseDirectories = true
      panel.canChooseFiles = false
      panel.canCreateDirectories = true
      panel.allowsMultipleSelection = false
      if await panel.begin() == .OK, let url = panel.url {
        do {
          try preferences.setCustomDownloadDirectory(url)
          folderError = false
        } catch {
          folderError = true
        }
      }
    }

    private var terminalPreviewCard: some View {
      let resolvedScheme = preferences.terminalTheme.resolvedScheme(appScheme: scheme)
      let terminalPalette = MacTerminalPalette(
        scheme: resolvedScheme, preset: preferences.terminalColorPreset)
      let previewFont = Font(
        preferences.terminalFont.nativeFont(size: CGFloat(preferences.terminalFontSize)))
      let bg = Color(nsColor: terminalPalette.background)
      let fg = Color(nsColor: terminalPalette.foreground)
      let swatches = terminalPalette.previewSwatches
      let accentGreen = terminalPalette.previewGreen
      let accentBlue = terminalPalette.previewBlue
      let accentAmber = terminalPalette.previewAmber

      return ScrollView(.horizontal, showsIndicators: true) {
        VStack(alignment: .leading, spacing: 5) {
          HStack(spacing: 0) {
            Text(verbatim: "ops@web-01").foregroundStyle(accentGreen)
            Text(verbatim: ":").foregroundStyle(fg)
            Text(verbatim: "~/app").foregroundStyle(accentBlue)
            Text(verbatim: "$ ls -F").foregroundStyle(fg)
          }
          HStack(spacing: 12) {
            Text(verbatim: "config.yaml").foregroundStyle(accentAmber)
            Text(verbatim: "deploy.sh*").foregroundStyle(accentGreen)
            Text(verbatim: "logs/").foregroundStyle(accentBlue)
          }
          HStack(spacing: 0) {
            Text(verbatim: "$ cat ").foregroundStyle(fg)
            Text(verbatim: "config.yaml").foregroundStyle(fg)
              .background(Color(nsColor: terminalPalette.selection))
            Rectangle().fill(Color(nsColor: terminalPalette.cursor))
              .frame(
                width: max(2, preferences.terminalFontSize * 0.14),
                height: preferences.terminalFontSize * 1.15)
          }
          HStack(spacing: 2) {
            ForEach(swatches.indices, id: \.self) { index in
              swatches[index]
                .frame(width: 15, height: 8)
            }
          }.clipShape(RoundedRectangle(cornerRadius: 3)).accessibilityHidden(true)
        }
        .font(previewFont)
        .fixedSize(horizontal: true, vertical: false)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(12)
      .background(bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(palette.border, lineWidth: 0.75)
      }
    }
  #endif

}

#if os(macOS)
  private struct SettingsSearchField: View {
    @Environment(AppPreferences.self) private var preferences
    let key: String
    @Binding var query: String
    var submit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
      HStack(spacing: 5) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
        TextField(preferences.text(key), text: $query).textFieldStyle(.plain)
          .autocorrectionDisabled().focused($focused).onSubmit(submit)
          .onExitCommand {
            if query.isEmpty { focused = false } else { query = "" }
          }
        if !query.isEmpty {
          IconButton(key: "hosts.clearSearch", symbol: "xmark.circle.fill", macSize: 18) {
            query = ""
            focused = true
          }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
      }
      .font(.callout).modifier(WorkspaceSearchField(focused: focused))
    }
  }
#endif
