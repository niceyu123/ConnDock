import SwiftUI

#if os(macOS)
  import AppKit
#endif

struct RemoteEditRequest: Identifiable {
  let id = UUID()
  let name: String
  let remotePath: String
}

enum RemoteFileEditError: Error {
  case tooLarge
  case binaryNotSupported

  var localizationKey: String {
    switch self {
    case .tooLarge: "sftp.editor.tooLarge"
    case .binaryNotSupported: "sftp.editor.binaryNotSupported"
    }
  }
}

struct RemoteFileEditorSheet: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.colorScheme) private var scheme
  @Environment(\.dismiss) private var dismiss
  let model: RemoteFilesModel
  let request: RemoteEditRequest

  @State private var originalText = ""
  @State private var text = ""
  @State private var isLoading = true
  @State private var isSaving = false
  @State private var savedRecently = false
  @State private var errorKey: String?
  @State private var confirmDiscard = false

  private var isDirty: Bool { !isLoading && text != originalText }
  private var lineCount: Int { text.isEmpty ? 0 : text.components(separatedBy: "\n").count }
  private var byteCount: Int { text.utf8.count }

  var body: some View {
    let palette = WorkspacePalette(scheme: scheme)
    let resolvedScheme = preferences.terminalTheme.resolvedScheme(appScheme: scheme)

    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: "doc.text")
          .font(.system(size: 14))
          .foregroundStyle(palette.accent)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(verbatim: request.name)
              .font(.system(size: 13.5, weight: .semibold))
              .lineLimit(1)
            if isDirty {
              Circle()
                .fill(palette.accent)
                .frame(width: 6.5, height: 6.5)
                .help(preferences.text("sftp.editor.unsaved"))
            }
          }
          Text(verbatim: request.remotePath)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        Spacer(minLength: 8)
        if !isLoading && errorKey == nil {
          HStack(spacing: 6) {
            Text(verbatim: "UTF-8")
            Text(verbatim: "·").foregroundStyle(.tertiary)
            Text(
              verbatim:
                "\(lineCount) \(preferences.text("sftp.editor.lines")) · \(Int64(byteCount).formatted(.byteCount(style: .file).locale(preferences.language.locale)))"
            )
            .monospacedDigit()
          }
          .font(.system(size: 10.5))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(palette.raised, in: RoundedRectangle(cornerRadius: 5))
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .background(palette.panel)

      Rectangle().fill(palette.border).frame(height: 1)

      if let errorKey, isLoading || originalText.isEmpty && text.isEmpty {
        VStack(spacing: 12) {
          Image(systemName: "exclamationmark.triangle")
            .font(.system(size: 28, weight: .light))
            .foregroundStyle(.orange)
          Copy(errorKey)
            .font(.callout)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 380)
          Button(preferences.text("action.retry")) { Task { await load() } }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
      } else if isLoading {
        ProgressView(preferences.text("sftp.editor.loading"))
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(palette.canvas)
      } else {
        #if os(macOS)
          NativeCodeTextView(
            text: $text,
            font: preferences.terminalFont.nativeFont(size: CGFloat(preferences.terminalFontSize)),
            palette: MacTerminalPalette(
              scheme: resolvedScheme, preset: preferences.terminalColorPreset)
          )
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
          TextEditor(text: $text)
            .font(.system(size: CGFloat(preferences.terminalFontSize), design: .monospaced))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
      }

      if let errorKey, !isLoading, !(originalText.isEmpty && text.isEmpty) {
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
          Copy(errorKey).font(.caption).foregroundStyle(.orange)
          Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
      }

      Rectangle().fill(palette.border).frame(height: 1)

      HStack(spacing: 10) {
        Button(preferences.text("action.cancel")) {
          if isDirty { confirmDiscard = true } else { dismiss() }
        }
        .buttonStyle(.bordered)
        .keyboardShortcut(.cancelAction)
        .disabled(isSaving)

        Spacer()

        if isSaving {
          ProgressView().controlSize(.small)
        } else if savedRecently {
          HStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Copy("sftp.editor.saved").font(.caption).foregroundStyle(.secondary)
          }
        }

        Button(preferences.text("action.save")) {
          Task { await save() }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut("s", modifiers: .command)
        .disabled(isLoading || isSaving || !isDirty || !model.isConnected)
        .accessibilityIdentifier("sftp.editor.save")
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .background(palette.panel)
    }
    #if os(macOS)
      .frame(minWidth: 680, idealWidth: 780, minHeight: 480, idealHeight: 580)
    #endif
    .tint(palette.accent)
    .preferredColorScheme(preferences.appearance.colorScheme)
    .interactiveDismissDisabled(isSaving || isDirty)
    .task { await load() }
    .onDisappear {
      text = ""
      originalText = ""
    }
    .confirmationDialog(
      preferences.text("sftp.editor.discardTitle"),
      isPresented: $confirmDiscard,
      titleVisibility: .visible
    ) {
      Button(preferences.text("sftp.editor.discard"), role: .destructive) { dismiss() }
      Button(preferences.text("action.cancel"), role: .cancel) {}
    } message: {
      Copy("sftp.editor.discardDetail")
    }
  }

  private func load() async {
    isLoading = true
    errorKey = nil
    do {
      let loaded = try await model.readTextFile(at: request.remotePath)
      originalText = loaded
      text = loaded
    } catch let error as RemoteFileEditError {
      errorKey = error.localizationKey
    } catch {
      errorKey = remoteErrorKey(error)
    }
    isLoading = false
  }

  private func save() async {
    guard isDirty, !isSaving else { return }
    isSaving = true
    errorKey = nil
    savedRecently = false
    let snapshot = text
    do {
      try await model.writeTextFile(snapshot, to: request.remotePath)
      originalText = snapshot
      savedRecently = true
      Task {
        try? await Task.sleep(for: .seconds(2))
        savedRecently = false
      }
    } catch let error as RemoteFileEditError {
      errorKey = error.localizationKey
    } catch {
      errorKey = remoteErrorKey(error)
    }
    isSaving = false
  }
}

#if os(macOS)
  private struct NativeCodeTextView: NSViewRepresentable {
    @Binding var text: String
    let font: NSFont
    let palette: MacTerminalPalette

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
      let scrollView = NSScrollView()
      scrollView.hasVerticalScroller = true
      scrollView.hasHorizontalScroller = true
      scrollView.autohidesScrollers = true
      scrollView.borderType = .noBorder

      let textView = NSTextView(frame: .zero)
      textView.delegate = context.coordinator
      textView.isEditable = true
      textView.isSelectable = true
      textView.allowsUndo = true
      textView.isRichText = false
      textView.importsGraphics = false
      textView.isAutomaticQuoteSubstitutionEnabled = false
      textView.isAutomaticDashSubstitutionEnabled = false
      textView.isAutomaticTextReplacementEnabled = false
      textView.isAutomaticSpellingCorrectionEnabled = false
      textView.isContinuousSpellCheckingEnabled = false
      textView.isGrammarCheckingEnabled = false
      textView.usesFindBar = true
      textView.isIncrementalSearchingEnabled = true
      textView.textContainerInset = NSSize(width: 12, height: 10)
      textView.autoresizingMask = [.width]
      textView.isHorizontallyResizable = false
      textView.isVerticallyResizable = true
      textView.textContainer?.widthTracksTextView = true

      scrollView.documentView = textView
      applyStyle(to: textView, scrollView: scrollView)
      textView.string = text
      return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
      guard let textView = scrollView.documentView as? NSTextView else { return }
      context.coordinator.text = $text
      applyStyle(to: textView, scrollView: scrollView)
      if textView.string != text {
        let selection = textView.selectedRanges
        textView.string = text
        textView.selectedRanges = selection
      }
    }

    private func applyStyle(to textView: NSTextView, scrollView: NSScrollView) {
      textView.font = font
      textView.backgroundColor = palette.background
      textView.textColor = palette.foreground
      textView.insertionPointColor = palette.cursor
      textView.selectedTextAttributes = [
        .backgroundColor: palette.selection,
        .foregroundColor: palette.foreground,
      ]
      scrollView.backgroundColor = palette.background
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
      var text: Binding<String>
      init(text: Binding<String>) { self.text = text }
      func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView else { return }
        if text.wrappedValue != textView.string {
          text.wrappedValue = textView.string
        }
      }
    }
  }
#endif
