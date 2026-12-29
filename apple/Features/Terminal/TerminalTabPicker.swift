#if os(macOS)
  import SwiftUI

  struct TerminalTabPicker: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @State private var query = ""
    let activate: (UUID) -> Void

    private struct Row: Identifiable {
      let id: UUID
      let number: Int
      let title: String
      let endpoint: String?
      let status: String?
      let pinned: Bool
      let unread: Bool
    }

    private var matches: [Row] {
      let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
      var statuses: [String: String] = [:]
      return workspace.tabs.enumerated().compactMap { index, tab in
        let session = workspace.session(for: tab.id)
        let title =
          tab.title
          ?? (tab.isWelcome
            ? preferences.text("terminal.start")
            : "\(preferences.text("terminal.tab")) \(tab.ordinal)")
        let endpoint = session.map { "\($0.target.username)@\($0.target.host):\($0.target.port)" }
        let status = session.map { session in
          let key = session.statusKey
          if let cached = statuses[key] { return cached }
          let value = preferences.text(key)
          statuses[key] = value
          return value
        }
        if !terms.isEmpty {
          let fields = [title, endpoint, session?.target.title, status, String(index + 1)]
            .compactMap { $0 }
          let matchesAll = terms.allSatisfy { term in
            fields.contains { $0.localizedCaseInsensitiveContains(term) }
          }
          guard matchesAll else { return nil }
        }
        return Row(
          id: tab.id, number: index + 1, title: title, endpoint: endpoint, status: status,
          pinned: tab.isPinned, unread: session?.hasUnreadOutput == true)
      }
    }

    var body: some View {
      PickerContent(rows: matches, query: $query, activate: activate)
    }

    // Arrow-key movement and focus changes only redraw the picker, not the search results.
    private struct PickerContent: View {
      @Environment(AppPreferences.self) private var preferences
      @Environment(WorkspaceState.self) private var workspace
      @Environment(\.colorScheme) private var scheme
      @Environment(\.dismiss) private var dismiss
      @State private var highlighted: UUID?
      @FocusState private var focused: Bool
      let rows: [Row]
      @Binding var query: String
      let activate: (UUID) -> Void

      var body: some View {
        let ids = rows.map(\.id)
        VStack(spacing: 8) {
          HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(preferences.text("terminal.tab.search"), text: $query)
              .textFieldStyle(.plain).focused($focused)
              .accessibilityIdentifier("terminalTabSearch")
              .onSubmit {
                if let highlighted, ids.contains(highlighted) { activate(highlighted) }
              }
              .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                guard !ids.isEmpty else { return .ignored }
                let index = highlighted.flatMap { ids.firstIndex(of: $0) } ?? 0
                highlighted =
                  ids[(index + (press.key == .downArrow ? 1 : -1) + ids.count) % ids.count]
                return .handled
              }
              .onKeyPress(.escape) {
                if query.isEmpty { dismiss() } else { query = "" }
                return .handled
              }
            Text(rows.count, format: .number).font(.caption.monospacedDigit()).foregroundStyle(
              .secondary)
          }
          .modifier(WorkspaceSearchField(focused: focused))
          if rows.isEmpty {
            FilterEmptyState(message: "terminal.tab.noResults") {
              query = ""
              focused = true
            }.frame(height: 64)
          } else {
            ScrollViewReader { reader in
              ScrollView {
                LazyVStack(spacing: 2) {
                  ForEach(rows) { row in
                    rowButton(row).id(row.id)
                  }
                }
              }
              .frame(height: CGFloat(min(rows.count, 7)) * 46)
              .onChange(of: highlighted, initial: true) { _, id in
                if let id { reader.scrollTo(id) }
              }
            }
          }
        }
        .padding(10).frame(width: 352)
        .onAppear { focused = true }
        .onChange(of: ids, initial: true) { _, ids in
          highlighted = ids.contains(workspace.selection) ? workspace.selection : ids.first
        }
      }

      private func rowButton(_ row: Row) -> some View {
        let palette = WorkspacePalette(scheme: scheme)
        let current = row.id == workspace.selection
        return Button {
          activate(row.id)
        } label: {
          HStack(spacing: 8) {
            Text(row.number, format: .number).font(.caption.monospacedDigit())
              .foregroundStyle(.secondary).frame(minWidth: 18)
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 4) {
                if row.pinned {
                  Image(systemName: "pin.fill").font(.caption2)
                    .accessibilityLabel(preferences.text("terminal.tab.pinned"))
                }
                Text(verbatim: row.title).font(.callout.weight(.medium))
                if row.unread {
                  Image(systemName: "waveform").foregroundStyle(palette.accentForeground)
                    .accessibilityLabel(preferences.text("terminal.tab.unread"))
                }
              }
              if let endpoint = row.endpoint {
                Text(verbatim: endpoint).font(.caption.monospaced()).foregroundStyle(.secondary)
                  .truncationMode(.middle).help(Text(verbatim: endpoint))
              }
            }
            Spacer(minLength: 0)
            if let status = row.status {
              Text(verbatim: status).font(.caption).foregroundStyle(.secondary)
            }
            if current { Image(systemName: "checkmark").foregroundStyle(palette.accentForeground) }
          }
          .lineLimit(1).padding(.horizontal, 7).frame(height: 44)
          .background(
            highlighted == row.id ? palette.selection : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
          )
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
        .modifier(SidebarHighlight())
      }
    }
  }
#endif
