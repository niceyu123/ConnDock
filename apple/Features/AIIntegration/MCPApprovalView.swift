#if os(macOS)
  import AppKit
  import SwiftUI

  @MainActor
  final class MCPApprovalPresenter: NSObject, NSWindowDelegate {
    private weak var service: MCPService?
    private let preferences: AppPreferences
    private var panel: NSPanel?
    private var displayedID: UUID?
    init(service: MCPService, preferences: AppPreferences) {
      self.service = service
      self.preferences = preferences
    }
    func update() {
      guard let service else {
        panel?.orderOut(nil)
        panel?.contentView = nil
        return
      }
      guard let approval = service.approvals.first else {
        displayedID = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        return
      }
      if displayedID == approval.id { return }
      displayedID = approval.id
      let panel: NSPanel
      if let existing = self.panel {
        panel = existing
      } else {
        panel = NSPanel(
          contentRect: NSRect(x: 0, y: 0, width: 690, height: 620),
          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.level = .floating
        panel.minSize = NSSize(width: 620, height: 560)
        self.panel = panel
      }
      panel.title = preferences.text("mcp.approval.title")
      panel.contentView = NSHostingView(
        rootView: MCPApprovalView(approval: approval, service: service).environment(preferences))
      panel.center()
      panel.makeKeyAndOrderFront(nil)
      NSApplication.shared.activate()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
      if let displayedID { service?.resolveApproval(displayedID, allow: false) }
      return false
    }
  }

  extension MCPApproval {
    var lineCount: Int { 1 + command.utf8.filter { $0 == 10 }.count }

    var unusualWhitespace: Bool {
      command.contains("  ") || command.contains("\n\n") || command.contains(" \n")
        || command.contains("\n ") || command.first?.isWhitespace == true
        || command.last?.isWhitespace == true
        || command.unicodeScalars.contains { $0.properties.isWhitespace && $0 != " " && $0 != "\n" }
    }

    var visibleCommand: String {
      command.unicodeScalars.map { scalar in
        switch scalar {
        case " ": "·"
        case "\t": "⇥"
        case "\n": "↵\n"
        default:
          scalar.properties.isWhitespace ? String(format: "⟨U+%04X⟩", scalar.value) : String(scalar)
        }
      }.joined()
    }

    var route: String {
      func address(_ target: ConnectionTarget) -> String {
        let host =
          target.host.contains(":") && !target.host.hasPrefix("[")
          ? "[\(target.host)]" : target.host
        return "\(target.username)@\(host):\(target.port)"
      }
      return (jump.map { address($0) + " → " } ?? "") + address(target)
    }
  }

  struct MCPCommandText: View {
    let command: String
    var body: some View {
      Text(verbatim: command)
        .font(.system(.body, design: .monospaced)).textSelection(.enabled)
        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("mcpExactCommand")
    }
  }

  private struct MCPApprovalView: View {
    @Environment(AppPreferences.self) private var preferences
    let approval: MCPApproval
    let service: MCPService
    @State private var reviewed = false
    @State private var visualize = false
    @State private var contentHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    var body: some View {
      VStack(alignment: .leading, spacing: 16) {
        Label(preferences.text("mcp.approval.title"), systemImage: "exclamationmark.shield")
          .font(.title2.weight(.semibold))
        Copy("mcp.approval.detail").foregroundStyle(.secondary)
        HStack {
          Text(
            verbatim: String(
              format: preferences.text("mcp.approval.size"),
              locale: preferences.language.locale, approval.command.utf8.count, approval.lineCount)
          )
          .monospacedDigit()
          Spacer()
          Toggle(preferences.text("mcp.approval.whitespace"), isOn: $visualize)
        }
        ScrollView(.vertical) {
          VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
              row("mcp.approval.host", approval.target.title)
              row(approval.jump == nil ? "host.direct" : "mcp.approval.route", approval.route)
              row("mcp.approval.source", "conndock-mcp (PID \(approval.source.pid))")
              GridRow {
                Copy("mcp.approval.timeout").foregroundStyle(.secondary)
                Text(approval.timeout, format: .number).monospacedDigit()
              }
              row("mcp.approval.output", preferences.text("mcp.approval.outputLimit"))
            }
            Copy("mcp.approval.command").font(.headline)
            MCPCommandText(command: visualize ? approval.visibleCommand : approval.command)
          }
          .padding(.trailing, 10)
          .onGeometryChange(for: CGFloat.self) {
            $0.size.height
          } action: {
            contentHeight = $0
          }
        }
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          viewportHeight = $0
        }
        .scrollIndicators(.visible)
        if contentHeight > viewportHeight {
          SymbolLabel(key: "mcp.approval.overflow", symbol: "arrow.up.arrow.down").foregroundStyle(
            .orange)
        }
        if approval.unusualWhitespace {
          SymbolLabel(key: "mcp.approval.unusual", symbol: "exclamationmark.triangle")
            .foregroundStyle(.orange)
        }
        Copy("mcp.approval.warning").font(.callout).foregroundStyle(.secondary)
        Toggle(preferences.text("mcp.approval.reviewed"), isOn: $reviewed)
          .accessibilityIdentifier("mcpReviewed")
        HStack {
          Copy("mcp.approval.expires").font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button(preferences.text("mcp.approval.deny")) {
            service.resolveApproval(approval.id, allow: false)
          }
          .keyboardShortcut(.cancelAction).accessibilityIdentifier("mcpDeny")
          Button(preferences.text("mcp.approval.allow")) {
            service.resolveApproval(approval.id, allow: true)
          }
          .disabled(!reviewed).accessibilityIdentifier("mcpAllow")
        }
      }
      .padding(24)
      .environment(\.locale, preferences.language.locale)
      .preferredColorScheme(preferences.appearance.colorScheme)
    }
    private func row(_ key: String, _ value: String) -> some View {
      GridRow {
        Copy(key).foregroundStyle(.secondary)
        Text(verbatim: value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      }
    }
  }
#endif
