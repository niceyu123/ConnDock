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
    (view as? FocusedTerminalView)?.onFocus = { [weak session] in session?.onFocus?() }
    #if os(macOS)
      // SwiftTerm's AppKit view is not an AX element by default. Expose the
      // input surface without publishing remote terminal contents as AX values.
      view.setAccessibilityElement(true)
      view.setAccessibilityRole(.textArea)
      view.setAccessibilityIdentifier("sshTerminal")
    #endif
  }

  func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
    session?.resize(columns: newCols, rows: newRows)
  }
  func send(source: TerminalView, data: ArraySlice<UInt8>) {
    session?.send(Array(data))
  }
  func setTerminalTitle(source: TerminalView, title: String) {}
  func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
  func scrolled(source: TerminalView, position: Double) {}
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
}

#if os(macOS)
  struct MacTerminalPalette {
    let background: NSColor
    let foreground: NSColor
    let cursor: NSColor
    let selection: NSColor
    let ansi: [SwiftTerm.Color]

    init(scheme: ColorScheme) {
      if scheme == .dark {
        background = Self.native(0x111820)
        foreground = Self.native(0xDDE6EF)
        cursor = Self.native(0x8FB9FF)
        selection = Self.native(0x2C4765)
        ansi = Self.ansiColors([
          0x111820, 0xFF9298, 0x89D7AD, 0xECD084, 0x94B9F7, 0xC7A9F0, 0x82D7E0, 0xD2DEEA,
          0x8493A5, 0xFFADB0, 0xA7E9C1, 0xF9E1A6, 0xB4CCFF, 0xDDC1FF, 0xA2E9F0, 0xF6FAFF,
        ])
      } else {
        background = Self.native(0xF6F8FB)
        foreground = Self.native(0x172637)
        cursor = Self.native(0x265CB2)
        selection = Self.native(0xCDDEFA)
        ansi = Self.ansiColors([
          0x172637, 0x9E2E3F, 0x216044, 0x745200, 0x244F97, 0x6F3885, 0x1B5D6D, 0xD8E1ED,
          0x57667A, 0xB13648, 0x28734E, 0x855900, 0x2B60B0, 0x804498, 0x216F80, 0xFFFFFF,
        ])
      }
    }

    private static func native(_ rgb: UInt32) -> NSColor {
      NSColor(
        srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
        green: CGFloat((rgb >> 8) & 0xFF) / 255,
        blue: CGFloat(rgb & 0xFF) / 255,
        alpha: 1)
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
      let isConnected = session?.isConnected == true
      let schemeChanged = view.appliedTerminalScheme != scheme
      if schemeChanged || view.terminalCaretVisible != isConnected {
        let palette = MacTerminalPalette(scheme: scheme)
        if schemeChanged {
          view.nativeBackgroundColor = palette.background
          view.nativeForegroundColor = palette.foreground
          view.selectedTextBackgroundColor = palette.selection
          view.selectedTextForegroundColor = palette.foreground
          view.caretTextColor = palette.background
          view.installColors(palette.ansi)
          view.appliedTerminalScheme = scheme
        }
        view.caretColor = isConnected ? palette.cursor : palette.background
        view.terminalCaretVisible = isConnected
      }
      view.setAccessibilityLabel(accessibilityText)
      view.setAccessibilityEnabled(isConnected)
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
