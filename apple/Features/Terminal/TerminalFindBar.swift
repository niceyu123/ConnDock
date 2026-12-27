import SwiftTerm
import SwiftUI

struct TerminalFindCache {
  struct Key: Equatable {
    let query: String
    let receivedBytes: Int
    let columns: UInt32
    let rows: UInt32
  }
  private var key: Key?
  private var summary = (index: 0, total: 0)

  mutating func navigate(_ next: Key, forward: Bool, scan: () -> (index: Int, total: Int))
    -> (index: Int, total: Int)
  {
    if key != next || summary.index == 0 || summary.total == 0 {
      key = next
      summary = scan()
    } else if summary.total <= 1000 {
      summary.index = (summary.index - 1 + (forward ? 1 : -1) + summary.total) % summary.total + 1
    } else {
      // Only rescan at a boundary where the capped count hides the wrap point.
      let candidate = summary.index + (forward ? 1 : -1)
      if (1...summary.total).contains(candidate) {
        summary.index = candidate
      } else {
        summary = scan()
      }
    }
    return summary
  }
}

struct TerminalFindBar: View {
  @Environment(\.colorScheme) private var scheme
  @State private var cache = TerminalFindCache()
  @State private var lastStart: Position?
  @State private var lastEnd: Position?
  @Environment(AppPreferences.self) private var preferences
  let terminal: TerminalView
  let session: TerminalSession
  let request: UUID
  let close: () -> Void
  @State private var query = ""
  @State private var searchedQuery: String?
  @State private var hasMatch = false
  @State private var matchPosition = ""
  @FocusState private var isFocused: Bool

  var body: some View {
    HStack(spacing: 4) {
      TextField(preferences.text("terminal.find.title"), text: $query)
        .textFieldStyle(.roundedBorder).autocorrectionDisabled().submitLabel(.search)
        #if os(iOS)
          .textInputAutocapitalization(.never)
        #endif
        .focused($isFocused)
        .accessibilityIdentifier("terminalFindText")
        .onSubmit { find(forward: true) }
        .onKeyPress(.escape) {
          close()
          return .handled
        }
        .onKeyPress(keys: [.return], phases: .down) { press in
          guard press.modifiers.contains(.shift) else { return .ignored }
          find(forward: false)
          return .handled
        }
      #if os(macOS)
        if !query.isEmpty {
          IconButton(key: "hosts.clearSearch", symbol: "xmark.circle.fill", macSize: 20) {
            query = ""
            isFocused = true
          }.foregroundStyle(.secondary)
        }
      #endif
      if !query.isEmpty, searchedQuery == query {
        Text(verbatim: hasMatch ? matchPosition : preferences.text("terminal.find.noMatch"))
          .monospacedDigit().lineLimit(1).fixedSize()
          .font(.caption).foregroundStyle(
            hasMatch ? Color.secondary : WorkspacePalette(scheme: scheme).warning
          )
          .accessibilityIdentifier("terminalFindStatus")
      }
      IconButton(key: "terminal.find.previous", symbol: "chevron.up") { find(forward: false) }
        .disabled(query.isEmpty).accessibilityIdentifier("terminalFindPrevious")
      IconButton(key: "terminal.find.next", symbol: "chevron.down") { find(forward: true) }
        .disabled(query.isEmpty).accessibilityIdentifier("terminalFindNext")
      IconButton(key: "terminal.find.close", symbol: "xmark", action: close)
        .accessibilityIdentifier("terminalFindClose")
    }
    .font(.callout)
    #if os(macOS)
      .buttonStyle(SidebarButtonStyle())
    #else
      .buttonStyle(.plain)
    #endif
    .padding(.horizontal, 8).padding(.vertical, 4)
    .task(id: request) {
      await Task.yield()
      if !Task.isCancelled { isFocused = true }
    }
    .task(id: query) {
      // Searching runs against the native view's bounded scrollback on the main actor.
      if query.isEmpty {
        clearSearch()
      } else {
        try? await Task.sleep(for: .milliseconds(160))
        guard !Task.isCancelled, searchedQuery != query else { return }
        find(forward: true)
      }
    }
    .onDisappear { clearSearch() }
  }

  private func find(forward: Bool) {
    guard !query.isEmpty else { return }
    if !terminal.selectionActive || terminal.selection?.start != lastStart
      || terminal.selection?.end != lastEnd
    {
      cache = TerminalFindCache()
    }
    hasMatch = forward ? terminal.findNext(query) : terminal.findPrevious(query)
    if hasMatch {
      lastStart = terminal.selection?.start
      lastEnd = terminal.selection?.end
      #if os(macOS)
        // Probe one extra result so exactly 1,000 matches still have an exact count.
        let key = TerminalFindCache.Key(
          query: query, receivedBytes: session.receivedBytes,
          columns: session.columns, rows: session.rows)
        let summary = cache.navigate(key, forward: forward) {
          terminal.searchMatchSummary(query, limit: 1001)
        }
        let count = summary.total > 1000 ? "1000+" : String(summary.total)
        if summary.index > 0 && summary.index <= 1000 {
          matchPosition = "\(summary.index) / \(count)"
        } else {
          matchPosition = summary.total > 1000 ? count : preferences.text("terminal.find.match")
        }
      #else
        matchPosition = preferences.text("terminal.find.match")
      #endif
    }
    if !hasMatch { cache = TerminalFindCache() }
    searchedQuery = query
  }

  private func clearSearch() {
    if searchedQuery != nil { terminal.clearSearch() }
    cache = TerminalFindCache()
    searchedQuery = nil
  }
}
