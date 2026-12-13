import SwiftTerm
import SwiftUI

struct TerminalFindBar: View {
  @Environment(AppPreferences.self) private var preferences
  let terminal: TerminalView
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
          .font(.caption).foregroundStyle(hasMatch ? Color.secondary : Color.orange)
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
    hasMatch = forward ? terminal.findNext(query) : terminal.findPrevious(query)
    if hasMatch {
      #if os(macOS)
        // Probe one extra result so exactly 1,000 matches still have an exact count.
        let summary = terminal.searchMatchSummary(query, limit: 1001)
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
    searchedQuery = query
  }

  private func clearSearch() {
    if searchedQuery != nil { terminal.clearSearch() }
    searchedQuery = nil
  }
}
