import SSHCoreBridge
import SwiftUI

#if os(macOS)
  import AppKit
#endif

struct RemoteEditRequest: Identifiable {
  let id = UUID()
  let name: String
  let remotePath: String
  let previewOnly: Bool

  init(entry: RemoteFileEntry, remotePath: String, previewOnly: Bool) {
    name = entry.name
    self.remotePath = remotePath
    self.previewOnly = previewOnly || entry.kind != .regular
  }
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
  let target: ConnectionTarget

  @State private var originalText = ""
  @State private var text = ""
  @State private var isLoading = true
  @State private var isSaving = false
  @State private var saveTask: Task<Void, Never>?
  @State private var savedRecently = false
  @State private var hasLoaded = false
  @State private var loadID = UUID()
  @State private var wrapsLines = true
  @State private var errorKey: String?
  @State private var confirmDiscard = false

  private var isDirty: Bool { hasLoaded && !text.utf8.elementsEqual(originalText.utf8) }
  private var lineCount: Int {
    guard !text.isEmpty else { return 0 }
    // Count CRLF as a single line break without allocating an array of substrings.
    var count = 1
    var previous: UInt8 = 0
    for byte in text.utf8 {
      if byte == 13 || (byte == 10 && previous != 13) { count += 1 }
      previous = byte
    }
    return count
  }
  private var byteCount: Int { text.utf8.count }
  private var tooLarge: Bool { byteCount > RemoteFilesModel.maxEditableFileBytes }
  private var endpoint: String { "\(target.username)@\(target.host):\(target.port)" }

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
            Text(verbatim: endpoint)
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1).truncationMode(.middle)
              .help(Text(verbatim: endpoint))
            if isDirty {
              Circle()
                .fill(palette.warning)
                .frame(width: 7, height: 7)
                .help(preferences.text("sftp.editor.unsaved"))
                .accessibilityLabel(preferences.text("sftp.editor.unsaved"))
            }
          }
          Text(verbatim: request.remotePath)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        Spacer(minLength: 8)
        if hasLoaded {
          #if os(macOS)
            IconButton(key: "sftp.editor.wrap", symbol: "arrow.turn.down.left", macSize: 28) {
              wrapsLines.toggle()
            }
            .buttonStyle(SidebarButtonStyle(selected: wrapsLines))
            .foregroundStyle(wrapsLines ? palette.accentForeground : Color.secondary)
            .accessibilityAddTraits(wrapsLines ? .isSelected : [])
          #endif
          HStack(spacing: 6) {
            Text(verbatim: "UTF-8")
            Text(verbatim: "·").foregroundStyle(.tertiary)
            Text(
              verbatim:
                "\(lineCount) \(preferences.text("sftp.editor.lines")) · \(Int64(byteCount).formatted(.byteCount(style: .file).locale(preferences.language.locale)))"
            )
            .monospacedDigit()
          }
          .font(.system(size: 11))
          .foregroundStyle(tooLarge ? Color.red : Color.secondary)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(palette.raised, in: RoundedRectangle(cornerRadius: 5))
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .background(palette.panel)

      Rectangle().fill(palette.border).frame(height: 1)

      if let errorKey, !hasLoaded {
        VStack(spacing: 12) {
          Image(systemName: "exclamationmark.triangle")
            .font(.system(size: 28, weight: .light))
            .foregroundStyle(palette.warning)
          Copy(errorKey)
            .font(.callout)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 380)
          if !request.previewOnly || errorKey != "sftp.preview.unsupported" {
            Button(preferences.text("action.retry")) { loadID = UUID() }
              .buttonStyle(.bordered)
              .disabled(!model.isConnected)
          }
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
            wrapsLines: wrapsLines,
            editable: !request.previewOnly && model.isConnected && !isSaving,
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

      if hasLoaded, let warning = editorWarning {
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(palette.warning)
          Copy(warning).font(.callout).fixedSize(horizontal: false, vertical: true)
          Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(palette.warning.opacity(0.09))
      }

      Rectangle().fill(palette.border).frame(height: 1)

      HStack(spacing: 10) {
        Button(preferences.text("action.close")) {
          if isDirty { confirmDiscard = true } else { dismiss() }
        }
        .buttonStyle(.bordered)
        .keyboardShortcut(.cancelAction)
        .disabled(isSaving)

        Spacer()

        if isSaving {
          ProgressView().controlSize(.small)
        } else if isDirty {
          Copy("sftp.editor.unsaved").font(.callout).foregroundStyle(.secondary)
        } else if savedRecently {
          HStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Copy("sftp.editor.saved").font(.caption).foregroundStyle(.secondary)
          }
        }

        if request.previewOnly {
          SymbolLabel(key: "sftp.preview.readOnly", symbol: "eye")
            .font(.callout).foregroundStyle(.secondary)
        } else {
          Button {
            guard saveTask == nil else { return }
            saveTask = Task {
              defer { saveTask = nil }
              await save()
            }
          } label: {
            HStack(spacing: 6) {
              Copy("action.save")
              #if os(macOS)
                ShortcutHint(keys: "⌘S", ink: palette.onAccent)
              #endif
            }
          }
          .buttonStyle(.borderedProminent)
          .keyboardShortcut("s", modifiers: .command)
          .disabled(isLoading || isSaving || !isDirty || !model.isConnected || tooLarge)
          .accessibilityIdentifier("sftp.editor.save")
        }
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
    .task(id: loadID) { await load() }
    .task(id: savedRecently) {
      guard savedRecently else { return }
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      savedRecently = false
    }
    .onChange(of: isDirty) { _, dirty in
      if dirty { savedRecently = false }
    }
    .onDisappear {
      saveTask?.cancel()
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

  private var editorWarning: String? {
    if !model.isConnected { return "sftp.editor.disconnected" }
    if tooLarge { return "sftp.editor.overLimit" }
    return errorKey
  }

  private func load() async {
    guard !hasLoaded else { return }
    let revision = loadID
    isLoading = true
    errorKey = nil
    do {
      let loaded = try await model.readTextFile(at: request.remotePath)
      guard !Task.isCancelled, revision == loadID else { return }
      hasLoaded = true
      originalText = loaded
      text = loaded
    } catch {
      guard !Task.isCancelled, revision == loadID else { return }
      if let editError = error as? RemoteFileEditError {
        errorKey = request.previewOnly ? "sftp.preview.unsupported" : editError.localizationKey
      } else {
        errorKey = remoteErrorKey(error)
      }
    }
    isLoading = false
  }

  private func save() async {
    guard !Task.isCancelled, !request.previewOnly, isDirty, !isSaving, !tooLarge, model.isConnected
    else { return }
    isSaving = true
    defer { isSaving = false }
    errorKey = nil
    savedRecently = false
    let snapshot = text
    do {
      try await model.writeTextFile(snapshot, to: request.remotePath)
      guard !Task.isCancelled else { return }
      originalText = snapshot
      savedRecently = true
    } catch {
      guard !Task.isCancelled else { return }
      errorKey = (error as? RemoteFileEditError)?.localizationKey ?? remoteErrorKey(error)
    }
  }
}

#if os(macOS)
  struct NativeCodeTextView: NSViewRepresentable {
    @Binding var text: String
    let wrapsLines: Bool
    let editable: Bool
    let font: NSFont
    let palette: MacTerminalPalette

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
      let scrollView = NSScrollView()
      scrollView.hasVerticalScroller = true
      scrollView.autohidesScrollers = true
      scrollView.borderType = .noBorder

      let textView = NSTextView(frame: .zero)
      textView.delegate = context.coordinator
      textView.isEditable = editable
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
      textView.isVerticallyResizable = true
      textView.maxSize = NSSize(
        width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

      scrollView.documentView = textView
      if context.coordinator.wrapping != wrapsLines {
        configureWrapping(textView, in: scrollView)
        context.coordinator.wrapping = wrapsLines
      }
      applyStyle(to: textView, scrollView: scrollView)
      textView.string = text
      return scrollView
    }

    static func clampedSelection(_ range: NSRange, length: Int) -> NSRange {
      let start = min(max(0, range.location), length)
      return NSRange(location: start, length: min(max(0, range.length), length - start))
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
      guard let textView = scrollView.documentView as? NSTextView else { return }
      context.coordinator.text = $text
      if context.coordinator.wrapping != wrapsLines {
        configureWrapping(textView, in: scrollView)
        context.coordinator.wrapping = wrapsLines
      }
      applyStyle(to: textView, scrollView: scrollView)
      if !textView.string.utf8.elementsEqual(text.utf8) {
        let selection = textView.selectedRanges
        textView.string = text
        let length = (text as NSString).length
        textView.selectedRanges = selection.map {
          NSValue(range: Self.clampedSelection($0.rangeValue, length: length))
        }
      }
    }

    private func configureWrapping(_ textView: NSTextView, in scrollView: NSScrollView) {
      scrollView.hasHorizontalScroller = !wrapsLines
      textView.isHorizontallyResizable = !wrapsLines
      textView.autoresizingMask = wrapsLines ? [.width] : []
      textView.textContainer?.widthTracksTextView = wrapsLines
      if wrapsLines {
        textView.setFrameSize(
          NSSize(width: scrollView.contentSize.width, height: textView.frame.height))
      } else {
        textView.textContainer?.containerSize = textView.maxSize
        textView.sizeToFit()
      }
    }

    private func applyStyle(to textView: NSTextView, scrollView: NSScrollView) {
      if textView.isEditable != editable { textView.isEditable = editable }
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
      var wrapping: Bool?
      var text: Binding<String>
      init(text: Binding<String>) { self.text = text }
      func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView else { return }
        if !text.wrappedValue.utf8.elementsEqual(textView.string.utf8) {
          text.wrappedValue = textView.string
        }
      }
    }
  }
#endif
