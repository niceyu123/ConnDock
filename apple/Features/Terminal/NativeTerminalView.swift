import CoreText
import SwiftTerm
import SwiftUI

#if os(macOS)
  import AppKit
  typealias TerminalNativeFont = NSFont
#else
  import UIKit
  typealias TerminalNativeFont = UIFont
#endif

extension TerminalFont {
  private var fontName: String? {
    switch self {
    case .system: nil
    case .jetBrainsMono: "JetBrainsMono-Regular"
    case .menlo: "Menlo-Regular"
    case .courier: "Courier"
    }
  }

  static var available: [TerminalFont] {
    _ = registerBundledFont
    return allCases.filter { font in
      guard let name = font.fontName else { return true }
      return TerminalNativeFont(name: name, size: 13) != nil
    }
  }

  private static let registerBundledFont: Void = {
    guard let url = Bundle.module.url(forResource: "JetBrainsMono-Regular", withExtension: "ttf")
    else { return }
    CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
  }()

  func nativeFont(size: CGFloat) -> TerminalNativeFont {
    _ = Self.registerBundledFont
    return fontName.flatMap { TerminalNativeFont(name: $0, size: size) }
      ?? .monospacedSystemFont(ofSize: size, weight: .regular)
  }
}

/// One native terminal per live session preserves its screen when tabs change.
@MainActor
final class TerminalSurface: NSObject, @preconcurrency TerminalViewDelegate {
  let view: FocusedTerminalView
  private weak var session: TerminalSession?

  init(session: TerminalSession) {
    self.session = session
    view = FocusedTerminalView(
      frame: .zero, font: .monospacedSystemFont(ofSize: 13, weight: .regular))
    super.init()
    view.changeScrollback(5000)
    #if os(iOS)
      // The localized SwiftUI key bar owns modifiers; do not install two bars
      // whose separate Ctrl states can override one another.
      view.inputAccessoryView = nil
    #endif
    view.terminalDelegate = self
    view.onFocus = { [weak session] in session?.onFocus?() }
    #if os(macOS)
      // SwiftTerm's AppKit view is not an AX element by default. Expose the
      // input surface without publishing remote terminal contents as AX values.
      view.setAccessibilityElement(true)
      // Keep scrollback reachable after the PTY stops accepting input.
      view.setAccessibilityEnabled(true)
      view.setAccessibilityRole(.textArea)
      view.setAccessibilityIdentifier("sshTerminal")
    #endif
  }

  func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
    session?.resize(columns: newCols, rows: newRows)
  }
  func send(source: TerminalView, data: ArraySlice<UInt8>) {
    session?.send(data)
  }
  func setTerminalTitle(source: TerminalView, title: String) {
    session?.updateRemoteTitle(title)
  }
  func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
    session?.updateRemoteDirectory(directory)
  }
  func scrolled(source: TerminalView, position: Double) {
    #if os(macOS)
      let show = position < 1 && source.canScroll
      if session?.showsScrollToBottom != show { session?.showsScrollToBottom = show }
    #endif
  }
  // Remote escape sequences cannot silently open links or access the clipboard.
  func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
  func clipboardCopy(source: TerminalView, content: Data) {}
  func clipboardRead(source: TerminalView) -> Data? { nil }
  func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
  func bell(source: TerminalView) {}
  func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

enum TerminalInput {
  #if os(macOS)
    static func command(_ text: String) -> [UInt8]? {
      guard text.utf8.count < 16 * 1024,
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !text.unicodeScalars.contains(where: {
          $0.value < 32 || (127...159).contains($0.value) || CharacterSet.newlines.contains($0)
        })
      else { return nil }
      return Array(text.utf8) + [13]
    }
  #endif

  static func arrow(_ symbol: String, applicationCursor: Bool) -> [UInt8] {
    let suffix: UInt8
    switch symbol {
    case "arrow.up": suffix = 65
    case "arrow.down": suffix = 66
    case "arrow.right": suffix = 67
    case "arrow.left": suffix = 68
    default: return []
    }
    return [27, applicationCursor ? 79 : 91, suffix]
  }
}

struct NativeTerminalView {
  let scheme: ColorScheme
  let accessibilityText: String
  var session: TerminalSession?
  var fontSize: CGFloat = 13
  var font: TerminalFont = .system
  var preset: TerminalColorPreset = .conndock
  var copyOnSelect = false
  var onRequestFind: (() -> Void)? = nil
  var onPaste: ((String) -> Void)? = nil
  var onSplit: ((TerminalSplitAxis) -> Void)? = nil
  var onReconnect: (() -> Void)? = nil
  var localizedText: ((String) -> String)? = nil
}

#if os(macOS)
  struct MacTerminalPalette {
    let background: NSColor
    let foreground: NSColor
    let cursor: NSColor
    let selection: NSColor
    let ansi: [SwiftTerm.Color]
    let previewGreen: SwiftUI.Color
    let previewBlue: SwiftUI.Color
    let previewAmber: SwiftUI.Color
    var previewSwatches: [SwiftUI.Color] {
      ansi.map { color in
        SwiftUI.Color(
          red: Double(color.red) / 65535, green: Double(color.green) / 65535,
          blue: Double(color.blue) / 65535)
      }
    }

    init(scheme: ColorScheme, preset: TerminalColorPreset = .conndock) {
      let spec = Self.spec(scheme: scheme, preset: preset)
      background = Self.native(spec.background)
      foreground = Self.native(spec.foreground)
      cursor = Self.native(spec.cursor)
      selection = Self.native(spec.selection)
      ansi = Self.ansiColors(spec.ansi)
      previewGreen = Self.swiftColor(spec.ansi[2])
      previewBlue = Self.swiftColor(spec.ansi[4])
      previewAmber = Self.swiftColor(spec.ansi[3])
    }

    private struct Spec {
      let background: UInt32
      let foreground: UInt32
      let cursor: UInt32
      let selection: UInt32
      let ansi: [UInt32]
    }

    private static func spec(scheme: ColorScheme, preset: TerminalColorPreset) -> Spec {
      switch (preset, scheme) {
      case (.conndock, .dark):
        return Spec(
          background: WorkspacePalette.darkEditorBackground,
          foreground: WorkspacePalette.darkEditorForeground,
          cursor: 0xD7D8DB, selection: 0x35445A,
          ansi: [
            0x141517, 0xE78181, 0x7EBB83, 0xE5AE68, 0x88B5F0, 0xBD9BE3, 0x66C2C5, 0xBCBEC4,
            0x909399, 0xFF9996, 0x99D096, 0xF2C77D, 0xA5C9FA, 0xD4B3F2, 0x8ED9D8, 0xF2F2F2,
          ])
      case (.conndock, .light):
        return Spec(
          background: WorkspacePalette.lightEditorBackground,
          foreground: WorkspacePalette.lightEditorForeground,
          cursor: 0x27282B, selection: 0xCCDDF5,
          ansi: [
            0x242629, 0xB52D35, 0x23733B, 0x90510B, 0x2056A8, 0x754998, 0x006E77, 0xDADCE0,
            0x656971, 0xCA3742, 0x287D47, 0xA15B10, 0x3067C1, 0x8557B0, 0x097985, 0xFFFFFF,
          ])
      case (.tokyoNight, .dark):
        return Spec(
          background: 0x1A1B26, foreground: 0xC0CAF5, cursor: 0x7AA2F7, selection: 0x33467C,
          ansi: [
            0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
            0x414868, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5,
          ])
      case (.tokyoNight, .light):
        return Spec(
          background: 0xE1E2E7, foreground: 0x3760BF, cursor: 0x2E7DE9, selection: 0xB7C1E3,
          ansi: [
            0x1A1B26, 0xF52A65, 0x587539, 0x8C6C3E, 0x2E7DE9, 0x9854F1, 0x007197, 0x6172B0,
            0x848CB5, 0xF52A65, 0x587539, 0x8C6C3E, 0x2E7DE9, 0x9854F1, 0x007197, 0x3760BF,
          ])
      case (.dracula, .dark):
        return Spec(
          background: 0x282A36, foreground: 0xF8F8F2, cursor: 0xBD93F9, selection: 0x44475A,
          ansi: [
            0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
            0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF,
          ])
      case (.dracula, .light):
        return Spec(
          background: 0xF8F8F2, foreground: 0x282A36, cursor: 0x7C4DFF, selection: 0xDCD6F7,
          ansi: [
            0x282A36, 0xCB3A2A, 0x14710A, 0x846E15, 0x644AC9, 0xA3144D, 0x036A96, 0x6272A4,
            0x44475A, 0xD74C3D, 0x1E8A13, 0x9B811B, 0x7B5FE0, 0xBA2663, 0x0B7FB0, 0x282A36,
          ])
      case (.nord, .dark):
        return Spec(
          background: 0x2E3440, foreground: 0xECEFF4, cursor: 0x88C0D0, selection: 0x434C5E,
          ansi: [
            0x3B4252, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x88C0D0, 0xE5E9F0,
            0x4C566A, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x8FBCBB, 0xECEFF4,
          ])
      case (.nord, .light):
        return Spec(
          background: 0xECEFF4, foreground: 0x2E3440, cursor: 0x5E81AC, selection: 0xD8DEE9,
          ansi: [
            0x2E3440, 0xBF616A, 0x5A8247, 0xA87922, 0x5E81AC, 0x8F6388, 0x3D8094, 0x4C566A,
            0x434C5E, 0xC96C75, 0x689154, 0xB5862F, 0x4C6D96, 0x9C6E95, 0x4A8EA3, 0x2E3440,
          ])
      case (.solarized, .dark):
        return Spec(
          background: 0x002B36, foreground: 0x93A1A1, cursor: 0x268BD2, selection: 0x073642,
          ansi: [
            0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
            0x586E75, 0xCB4B16, 0x859900, 0xB58900, 0x268BD2, 0x6C71C4, 0x2AA198, 0xFDF6E3,
          ])
      case (.solarized, .light):
        return Spec(
          background: 0xFDF6E3, foreground: 0x586E75, cursor: 0x268BD2, selection: 0xEEE8D5,
          ansi: [
            0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0x657B83,
            0x002B36, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0x002B36,
          ])
      @unknown default:
        return Self.spec(scheme: .dark, preset: .conndock)
      }
    }

    private static func native(_ rgb: UInt32) -> NSColor {
      NSColor(
        srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
        green: CGFloat((rgb >> 8) & 0xFF) / 255,
        blue: CGFloat(rgb & 0xFF) / 255,
        alpha: 1)
    }

    private static func swiftColor(_ rgb: UInt32) -> SwiftUI.Color {
      SwiftUI.Color(
        red: Double((rgb >> 16) & 0xFF) / 255,
        green: Double((rgb >> 8) & 0xFF) / 255,
        blue: Double(rgb & 0xFF) / 255)
    }

    private static func ansiColors(_ colors: [UInt32]) -> [SwiftTerm.Color] {
      // SwiftTerm uses 16-bit channels, with standard colors followed by bright colors.
      colors.map { rgb in
        SwiftTerm.Color(
          red: UInt16((rgb >> 16) & 0xFF) * 257,
          green: UInt16((rgb >> 8) & 0xFF) * 257,
          blue: UInt16(rgb & 0xFF) * 257)
      }
    }
  }

  extension NativeTerminalView: NSViewRepresentable {
    func makeNSView(context: Context) -> FocusedTerminalView {
      session?.surface.view
        ?? FocusedTerminalView(
          frame: .zero, font: .monospacedSystemFont(ofSize: 13, weight: .regular))
    }

    func updateNSView(_ view: FocusedTerminalView, context: Context) {
      let desiredFont = font.nativeFont(size: fontSize)
      if view.font != desiredFont {
        view.font = desiredFont
      }
      view.copyOnSelectEnabled = copyOnSelect
      view.onRequestFind = onRequestFind
      view.onPaste = onPaste
      view.onSplit = onSplit
      view.onReconnect = session?.isActive == false ? onReconnect : nil
      view.onRequestClear = { [weak session] in session?.send([12]) }
      view.localizedText = localizedText
      let isConnected = session?.isConnected == true
      let paletteChanged =
        view.appliedTerminalScheme != scheme || view.appliedTerminalPreset != preset
      if paletteChanged || view.terminalCaretVisible != isConnected {
        let palette = MacTerminalPalette(scheme: scheme, preset: preset)
        if paletteChanged {
          view.nativeBackgroundColor = palette.background
          view.nativeForegroundColor = palette.foreground
          view.selectedTextBackgroundColor = palette.selection
          view.selectedTextForegroundColor = palette.foreground
          view.caretTextColor = palette.background
          view.installColors(palette.ansi)
          view.appliedTerminalScheme = scheme
          view.appliedTerminalPreset = preset
        }
        view.caretColor = isConnected ? palette.cursor : palette.background
        view.terminalCaretVisible = isConnected
      }
      view.setAccessibilityLabel(accessibilityText)
      view.acceptsTerminalInput = session?.canSendInput == true
    }
  }
#else
  import UIKit

  extension NativeTerminalView: UIViewRepresentable {
    func makeUIView(context: Context) -> TerminalView {
      session?.surface.view
        ?? TerminalView(
          frame: .zero, font: .monospacedSystemFont(ofSize: 13, weight: .regular))
    }

    func updateUIView(_ view: TerminalView, context: Context) {
      let desiredFont = font.nativeFont(size: fontSize)
      if view.font != desiredFont {
        view.font = desiredFont
      }
      let palette = WorkspacePalette(scheme: scheme)
      view.nativeBackgroundColor = UIColor(palette.terminal)
      view.nativeForegroundColor = UIColor(palette.terminalText)
      view.caretColor = UIColor(
        session?.isConnected == true ? palette.terminalText : palette.terminal)
      view.isUserInteractionEnabled = session != nil
      view.accessibilityLabel = accessibilityText
      view.keyboardAppearance = scheme == .dark ? .dark : .light
      view.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
      view.setNeedsDisplay()
    }
  }
#endif
