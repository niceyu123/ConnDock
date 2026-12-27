#if os(macOS)
  import SwiftUI

  struct TerminalPasteReview: Identifiable {
    let id = UUID()
    let text: String
    let fromDraft: Bool
  }

  struct TerminalPasteSheet: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.colorScheme) private var scheme
    let request: TerminalPasteReview
    let session: TerminalSession
    @State private var text: String
    @State private var busy = false
    @State private var confirmReplacement = false

    init(request: TerminalPasteReview, session: TerminalSession) {
      self.request = request
      self.session = session
      _text = State(initialValue: request.text)
    }

    private var current: Bool {
      workspace.selectedSession === session && session.canSendInput
        && session.pasteReview?.id == request.id && !workspace.isBackgrounded
    }

    private var lineCount: Int {
      text.reduce(1) { $1.isNewline ? $0 + 1 : $0 }
    }

    var body: some View {
      let target = session.target
      let error = session.terminalPasteError(text)
      let palette = WorkspacePalette(scheme: scheme)
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Copy("terminal.paste.title").font(.headline)
          Spacer()
          if let badge = session.connectionOptions.environmentBadge {
            HostEnvironmentLabel(badge: badge)
          }
        }
        Text(verbatim: "\(target.username)@\(target.host):\(target.port)")
          .font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
        NativeCodeTextView(
          text: $text, wrapsLines: true, editable: true,
          font: preferences.terminalFont.nativeFont(size: CGFloat(preferences.terminalFontSize)),
          palette: MacTerminalPalette(
            scheme: preferences.terminalTheme.resolvedScheme(appScheme: scheme),
            preset: preferences.terminalColorPreset)
        )
        .frame(minHeight: 160, idealHeight: 248)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.activeTabBorder) }
        .accessibilityLabel(preferences.text("terminal.paste.title"))
        HStack {
          Text(lineCount, format: .number)
          Copy("sftp.editor.lines")
          Spacer()
          if text.last?.isNewline == true {
            Copy("terminal.paste.trailing").fontWeight(.semibold)
          }
        }.font(.callout.monospacedDigit())
        if !current {
          Copy("commands.targetChanged").foregroundStyle(.red)
        } else if let error {
          Copy(error).foregroundStyle(.red)
        } else if busy {
          Copy("terminal.paste.busy").foregroundStyle(palette.warning)
        } else {
          SymbolLabel(key: "terminal.paste.warning", symbol: "exclamationmark.triangle")
            .font(.callout)
        }
        Divider()
        HStack {
          Button(preferences.text("action.cancel")) { close() }
            .keyboardShortcut(.cancelAction)
          if request.fromDraft {
            Button(preferences.text("terminal.paste.remove"), role: .destructive) {
              guard current else { return }
              session.stagedPaste = nil
              close()
            }
          }
          Spacer()
          Button(preferences.text("terminal.paste.stage")) {
            if !request.fromDraft && session.stagedPaste != nil {
              confirmReplacement = true
            } else {
              stage()
            }
          }.disabled(!current || text.isEmpty || error != nil)
          Button(preferences.text("terminal.paste.confirm")) {
            guard current else { return }
            guard session.pasteText(text) else {
              busy = true
              return
            }
            if request.fromDraft { session.stagedPaste = nil }
            close()
          }
          .buttonStyle(.borderedProminent)
          .disabled(!current || text.isEmpty || error != nil)
        }
      }
      .padding(20)
      .frame(minWidth: 490, idealWidth: 600)
      .onChange(of: text) { _, _ in busy = false }
      .confirmationDialog(
        preferences.text("terminal.paste.replace"),
        isPresented: $confirmReplacement, titleVisibility: .visible
      ) {
        Button(preferences.text("commands.replace"), role: .destructive) { stage() }
      }
    }

    private func stage() {
      guard current else { return }
      session.stagedPaste = text
      close()
    }

    private func close() {
      if session.pasteReview?.id == request.id { session.pasteReview = nil }
    }
  }
#endif
