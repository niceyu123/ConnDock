import SwiftUI

struct CommandExecution: Identifiable {
  let id = UUID()
  let command: SavedCommand
  let sessionID: UUID
  let selectionRevision: UInt64
  let target: ConnectionTarget
}

struct CommandsPanel: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.colorScheme) private var scheme
  @State private var editing: SavedCommand?
  @State private var deleting: SavedCommand?
  @State private var highlightedID: UUID?
  @State private var execution: CommandExecution?
  @State private var query = ""
  @FocusState private var searchFocused: Bool
  private var library: CommandLibrary { workspace.commandLibrary }

  @State private var category: String?
  @State private var favoritesOnly = false
  @State private var sortByName = false

  private var visibleCommands: [SavedCommand] {
    library.matching(
      query, category: category, favoritesOnly: favoritesOnly, sortByName: sortByName)
  }

  private func resetFilters() {
    query = ""
    category = nil
    favoritesOnly = false
  }

  #if os(macOS)
    private var filterMenu: some View {
      Menu {
        Toggle(preferences.text("commands.favoritesOnly"), isOn: $favoritesOnly)
        Picker(preferences.text("commands.category"), selection: $category) {
          Copy("commands.allCategories").tag(String?.none)
          ForEach(library.categories, id: \.self) { name in
            Text(verbatim: name).tag(Optional(name))
          }
        }
        Divider()
        Picker(preferences.text("commands.sort"), selection: $sortByName) {
          Copy("commands.favoritesFirst").tag(false)
          Copy("commands.byName").tag(true)
        }.pickerStyle(.inline)
        Divider()
        Button(preferences.text("hosts.resetFilter")) { resetFilters() }
      } label: {
        HStack(spacing: 4) {
          Image(systemName: favoritesOnly ? "star.fill" : "line.3.horizontal.decrease.circle")
          if let category {
            Text(verbatim: category).lineLimit(1).frame(maxWidth: 90)
          }
        }.font(.callout)
      }
      .menuStyle(.borderlessButton).fixedSize()
      .accessibilityLabel(preferences.text("commands.filter"))
      .help(preferences.text("commands.filter"))
    }
  #endif

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    let results = visibleCommands
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        if !library.commands.isEmpty {
          HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
            TextField(preferences.text("commands.search"), text: $query)
              .textFieldStyle(.plain)
              .font(.system(size: 12))
              .autocorrectionDisabled()
              .focused($searchFocused)
              #if os(macOS)
                .onExitCommand { query = "" }
              #endif
            if !query.isEmpty {
              Button {
                query = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.system(size: 10.5))
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
              .accessibilityLabel(preferences.text("hosts.clearSearch"))
            }
          }
          .modifier(WorkspaceSearchField(focused: searchFocused))
          .frame(maxWidth: 220)
        } else {
          Copy("commands.savedLocally").font(.caption).foregroundStyle(.secondary)
        }
        if !library.commands.isEmpty {
          #if os(macOS)
            filterMenu
          #endif
          Text(results.count, format: .number).font(.caption.monospacedDigit()).foregroundStyle(
            .secondary)
        }
        Spacer()
        #if os(macOS)
          if let session = workspace.selectedSession, session.canSendInput {
            if let badge = session.connectionOptions.environmentBadge {
              HostEnvironmentLabel(badge: badge, compact: true)
            }
            Text(
              verbatim: "\(session.target.username)@\(session.target.host):\(session.target.port)"
            )
            .lineLimit(1).truncationMode(.middle).font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .help(
              Text(
                verbatim: "\(session.target.username)@\(session.target.host):\(session.target.port)"
              ))
          }
        #endif
        Button {
          editing = SavedCommand(name: "", command: "", category: category, favorite: favoritesOnly)
        } label: {
          SymbolLabel(key: "commands.add", symbol: "plus")
        }
        .controlSize(.small)
        .disabled(!library.isLoaded || library.isBusy)
        .accessibilityIdentifier("commands.add")
      }
      .padding(.horizontal, 12).padding(.vertical, 6)
      if let error = library.errorKey {
        Group {
          if library.isLoaded {
            PanelNotice(key: error, close: { library.dismissError() })
          } else if !library.isBusy {
            PanelNotice(key: error, retry: { Task { await library.load() } })
          }
        }.padding(.horizontal, 10).padding(.bottom, 4)
      }
      if library.isBusy && !library.isLoaded {
        PanelLoading(key: "commands.loading")
      } else if library.isLoaded && library.commands.isEmpty {
        EmptyPanel(
          symbol: "text.badge.plus", title: "commands.empty", detail: "commands.emptyDetail",
          compact: true)
      } else if results.isEmpty && library.isLoaded {
        FilterEmptyState(message: "commands.noResults", reset: resetFilters)
      } else {
        ScrollViewReader { scroll in
          List(results) { command in
            commandRow(command, palette: palette)
              .id(command.id)
              .listRowBackground(highlightedID == command.id ? palette.selection : Color.clear)
          }
          .listStyle(.plain).scrollContentBackground(.hidden)
          .onChange(of: highlightedID, initial: true) { _, id in
            if let id { scroll.scrollTo(id, anchor: .center) }
          }
        }
      }
    }
    #if os(macOS)
      .onChange(of: library.categories) { _, categories in
        if let category, !categories.contains(category) { self.category = nil }
      }
      .onChange(of: workspace.commandToReveal, initial: true) { _, id in
        guard let id else { return }
        resetFilters()
        highlightedID = id
        workspace.commandToReveal = nil
      }
    #endif
    .task(id: highlightedID) {
      guard highlightedID != nil else { return }
      do { try await Task.sleep(for: .seconds(3)) } catch { return }
      highlightedID = nil
    }
    .confirmationDialog(
      preferences.text("commands.deleteTitle"),
      isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      titleVisibility: .visible, presenting: deleting
    ) { command in
      Button(preferences.text("action.delete"), role: .destructive) {
        Task { await library.remove(command) }
      }
      Button(preferences.text("action.cancel"), role: .cancel) {}
    } message: { command in
      Text(verbatim: command.name)
    }
    .task { await library.load() }
    .sheet(item: $editing) { CommandEditor(initial: $0, library: library) }
    .sheet(item: $execution) { CommandExecutionSheet(request: $0) }
  }

  private func commandRow(_ command: SavedCommand, palette: WorkspacePalette) -> some View {
    let session = workspace.selectedSession
    let available = session?.canSendInput == true
    return HStack(spacing: 6) {
      #if os(macOS)
        IconButton(
          key: command.isFavorite ? "commands.unfavorite" : "commands.favorite",
          symbol: command.isFavorite ? "star.fill" : "star", macSize: 22
        ) {
          Task { await library.toggleFavorite(command.id) }
        }.foregroundStyle(command.isFavorite ? palette.warning : Color.secondary)
      #endif
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 5) {
          Text(verbatim: command.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
          if let category = command.category {
            Text(verbatim: category).font(.caption).lineLimit(1)
              .padding(.horizontal, 5).padding(.vertical, 2)
              .background(palette.raised, in: RoundedRectangle(cornerRadius: 4))
          }
          if command.isTemplate {
            Copy("commands.parameters").font(.caption).lineLimit(1).foregroundStyle(.secondary)
          }
        }
        Text(verbatim: command.command).font(.system(size: 11, design: .monospaced))
          .lineLimit(2).foregroundStyle(.secondary)
      }
      Spacer(minLength: 6)
      #if os(macOS)
        if !command.isTemplate {
          IconButton(
            key: command.canInsert ? "commands.insert" : "commands.requiresReview",
            symbol: "arrow.turn.down.left", macSize: 26
          ) {
            guard let session else { return }
            workspace.chooseSnippet(command, for: session.id)
          }
          .disabled(!available || !command.canInsert)
        }
      #endif
      IconButton(key: "commands.edit", symbol: "pencil", macSize: 26) { editing = command }
      IconButton(
        key: command.isTemplate ? "commands.fillParameters" : "commands.run",
        symbol: command.isTemplate ? "curlybraces" : "play.fill", macSize: 26
      ) {
        guard let session, session.id == workspace.selectedSession?.id, session.canSendInput else {
          return
        }
        execution = CommandExecution(
          command: command, sessionID: session.id, selectionRevision: workspace.selectionRevision,
          target: session.target)
      }
      .foregroundStyle(available ? palette.accentForeground : Color.secondary)
      .disabled(!available)
      Divider().frame(height: 14)
      IconButton(key: "action.delete", symbol: "trash", macSize: 26) { deleting = command }
        .foregroundStyle(.secondary)
    }
    #if os(macOS)
      .buttonStyle(SidebarButtonStyle())
    #else
      .buttonStyle(.borderless)
    #endif
    .padding(.vertical, 3)
    .disabled(library.isBusy)
  }
}

struct CommandEditor: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.dismiss) private var dismiss
  let initial: SavedCommand
  let library: CommandLibrary
  @Environment(\.colorScheme) private var scheme
  @State private var category: String
  @State private var usesParameters: Bool
  @State private var wrapsLines = true
  @State private var name: String
  @State private var command: String
  @State private var confirmDiscard = false
  @FocusState private var nameFocused: Bool

  init(initial: SavedCommand, library: CommandLibrary) {
    self.initial = initial
    self.library = library
    _category = State(initialValue: initial.category ?? "")
    _usesParameters = State(initialValue: initial.isTemplate)
    _name = State(initialValue: initial.name)
    _command = State(initialValue: initial.command)
  }

  private var changed: Bool {
    !name.utf8.elementsEqual(initial.name.utf8) || !command.utf8.elementsEqual(initial.command.utf8)
      || category != (initial.category ?? "") || usesParameters != initial.isTemplate
  }
  private var draft: SavedCommand {
    var value = initial
    value.name = name
    value.command = command
    value.category = category
    value.usesParameters = usesParameters
    return value
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Copy(initial.name.isEmpty ? "commands.add" : "commands.edit").font(.headline)
      TextField(preferences.text("commands.name"), text: $name).textFieldStyle(.roundedBorder)
        .focused($nameFocused)
        .autocorrectionDisabled()
      #if os(macOS)
        HStack {
          TextField(preferences.text("commands.category"), text: $category)
            .textFieldStyle(.roundedBorder).autocorrectionDisabled()
          if !library.categories.isEmpty {
            Menu {
              ForEach(library.categories, id: \.self) { value in
                Button {
                  category = value
                } label: {
                  Text(verbatim: value)
                }
              }
            } label: {
              Image(systemName: "folder")
            }
            .fixedSize().help(preferences.text("commands.category"))
          }
          Toggle(preferences.text("commands.parameters"), isOn: $usesParameters)
        }
        if usesParameters {
          Copy("commands.parameterHelp").font(.caption).foregroundStyle(.secondary)
        }
      #endif
      HStack {
        Copy("commands.content").font(.subheadline)
        Spacer()
        #if os(macOS)
          IconButton(key: "sftp.editor.wrap", symbol: "arrow.turn.down.left", macSize: 24) {
            wrapsLines.toggle()
          }
          .buttonStyle(SidebarButtonStyle(selected: wrapsLines))
          Text(
            verbatim:
              "\(command.utf8.lazy.filter { $0 == 10 }.count + 1) \(preferences.text("sftp.editor.lines"))"
          )
          .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        #endif
        Text(verbatim: "\(command.utf8.count) / 8192 B")
          .font(.caption.monospacedDigit())
          .foregroundStyle(command.utf8.count > 8192 ? Color.red : Color.secondary)
      }
      #if os(macOS)
        NativeCodeTextView(
          text: $command, wrapsLines: wrapsLines, editable: !library.isBusy,
          font: preferences.terminalFont.nativeFont(size: CGFloat(preferences.terminalFontSize)),
          palette: MacTerminalPalette(
            scheme: preferences.terminalTheme.resolvedScheme(appScheme: scheme),
            preset: preferences.terminalColorPreset)
        )
        .frame(minHeight: 130, idealHeight: 180, maxHeight: 300)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel(preferences.text("commands.content"))
      #else
        TextEditor(text: $command).font(.body.monospaced()).frame(minHeight: 130)
          .autocorrectionDisabled()
          .overlay { RoundedRectangle(cornerRadius: 5).stroke(.secondary.opacity(0.25)) }
          .accessibilityLabel(preferences.text("commands.content"))
      #endif
      Copy("commands.storageDetail").font(.caption).foregroundStyle(.secondary)
      if category.utf8.count > 128
        || category.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      {
        Copy("commands.categoryInvalid").font(.callout).foregroundStyle(.red)
      } else if usesParameters && !command.isEmpty && CommandTemplate(command) == nil {
        Copy("commands.parameterInvalid").font(.callout).foregroundStyle(.red)
      } else if !draft.isValid
        && (!command.isEmpty && !name.isEmpty || name.utf8.count > 256 || command.utf8.count > 8192)
      {
        Copy("commands.error.invalid").font(.callout).foregroundStyle(.red)
      }
      #if os(macOS)
        if draft.isValid && !usesParameters && !draft.canInsert {
          Copy("commands.requiresReview").font(.callout).foregroundStyle(.secondary)
        }
      #endif
      if let error = library.errorKey {
        Copy(error).font(.caption).foregroundStyle(WorkspacePalette(scheme: scheme).warning)
      }
      HStack {
        Button(preferences.text("action.cancel")) {
          if changed { confirmDiscard = true } else { dismiss() }
        }.keyboardShortcut(.cancelAction)
        Spacer()
        Button(preferences.text("action.save")) {
          let value = draft
          Task { if await library.save(value) { dismiss() } }
        }
        .keyboardShortcut(.defaultAction).disabled(!draft.isValid || library.isBusy)
      }
    }
    .padding(24).frame(idealWidth: 480)
    .task {
      await Task.yield()
      if !Task.isCancelled && initial.name.isEmpty { nameFocused = true }
    }
    .disabled(library.isBusy)
    .interactiveDismissDisabled(library.isBusy || changed)
    .confirmationDialog(
      preferences.text("commands.discardTitle"),
      isPresented: $confirmDiscard, titleVisibility: .visible
    ) {
      Button(preferences.text("sftp.editor.discard"), role: .destructive) { dismiss() }
      Button(preferences.text("action.cancel"), role: .cancel) {}
    }
  }
}

struct CommandExecutionSheet: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  let request: CommandExecution
  var onSent: (() -> Void)? = nil
  @State private var values: [String: String] = [:]
  @State private var reviewed = false

  private var template: CommandTemplate? {
    request.command.isTemplate ? CommandTemplate(request.command.command) : nil
  }

  private var resolved: String? {
    request.command.isTemplate ? template?.render(values) : request.command.command
  }

  private var production: Bool { session?.connectionOptions.environmentBadge == .production }

  private func valueBinding(_ name: String) -> Binding<String> {
    Binding(
      get: { values[name] ?? "" },
      set: { value in
        reviewed = false
        values[name] = value
      })
  }

  private func parameterFields(_ template: CommandTemplate, ready: Bool) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Copy("commands.valueHelp").font(.caption).foregroundStyle(.secondary)
      ScrollView {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
          ForEach(template.names, id: \.self) { name in
            GridRow {
              Text(verbatim: name).font(.callout.monospaced()).lineLimit(1).frame(
                maxWidth: 145, alignment: .leading)
              TextField(name, text: valueBinding(name))
                .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                .accessibilityLabel(Text(verbatim: name))
              if let value = values[name], !value.isEmpty, !CommandTemplate.accepts(value) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(
                  WorkspacePalette(scheme: scheme).warning
                )
                .accessibilityLabel(preferences.text("commands.valueHelp"))
              }
            }
          }
        }.padding(2)
      }.frame(height: CGFloat(min(template.names.count, 4)) * 32)
      if !ready && template.names.allSatisfy({ CommandTemplate.accepts(values[$0] ?? "") }) {
        Copy("commands.expandedTooLarge").font(.caption).foregroundStyle(.red)
      }
    }
  }

  private var session: TerminalSession? {
    guard request.selectionRevision == workspace.selectionRevision,
      let session = workspace.selectedSession,
      session.id == request.sessionID, session.target == request.target, session.canSendInput
    else { return nil }
    return session
  }

  var body: some View {
    let preview = resolved
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Copy("commands.confirmRun").font(.headline)
        Spacer()
        if let badge = session?.connectionOptions.environmentBadge {
          HostEnvironmentLabel(badge: badge)
        }
      }
      Text(verbatim: request.command.name).font(.subheadline.weight(.medium)).lineLimit(2)
      Text(verbatim: "\(request.target.username)@\(request.target.host):\(request.target.port)")
        .font(.callout.monospaced()).textSelection(.enabled).fixedSize(
          horizontal: false, vertical: true)
      if let template { parameterFields(template, ready: preview != nil) }
      ScrollView {
        Text(verbatim: preview ?? request.command.command).font(.body.monospaced())
          .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
      }
      .padding(10)
      .frame(minHeight: 100, idealHeight: 150, maxHeight: 240)
      .background(WorkspacePalette(scheme: scheme).raised, in: RoundedRectangle(cornerRadius: 8))
      if production {
        Toggle(preferences.text("commands.productionReview"), isOn: $reviewed)
          .foregroundStyle(HostEnvironmentBadge.production.tintColor(in: scheme))
          .disabled(preview == nil)
      }
      Copy(session == nil ? "commands.targetChanged" : "commands.runDetail")
        .font(.callout).foregroundStyle(session == nil ? Color.red : Color.secondary)
      HStack {
        Button(preferences.text("action.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button(preferences.text("commands.run")) {
          guard let session, let text = preview, let current = resolved,
            text.utf8.elementsEqual(current.utf8), !production || reviewed
          else { return }
          session.send(Array((text + "\r").utf8))
          onSent?()
          dismiss()
        }.disabled(session == nil || preview == nil || (production && !reviewed))
      }
    }
    .padding(24).frame(idealWidth: 520)
  }
}
