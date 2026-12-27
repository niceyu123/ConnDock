import SwiftTerm

#if os(macOS)
  import AppKit
  import SwiftUI

  /// SwiftTerm's macOS becomeFirstResponder override is not open. Observe the
  /// window's native responder updates instead of replacing that implementation.
  @MainActor
  private final class TerminalFocusObserver {
    weak var view: NSView?
    var onFocus: (() -> Void)?
    private var wasFocused = false

    init(view: NSView) {
      self.view = view
    }

    func observe(_ window: NSWindow?) {
      NotificationCenter.default.removeObserver(self)
      wasFocused = false
      guard let window else { return }
      NotificationCenter.default.addObserver(
        self, selector: #selector(updated(_:)), name: NSWindow.didUpdateNotification, object: window
      )
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func updated(_ notification: Notification) {
      guard let view, let window = view.window,
        notification.object as? NSWindow === window
      else { return }
      let focused = window.firstResponder === view
      if focused && !wasFocused { onFocus?() }
      wasFocused = focused
    }
  }

  final class FocusedTerminalView: TerminalView {
    var appliedTerminalScheme: ColorScheme?
    var appliedTerminalPreset: TerminalColorPreset?
    var terminalCaretVisible = false
    var acceptsTerminalInput = false
    var copyOnSelectEnabled = false
    var onFocus: (() -> Void)?
    var onWindowAttachment: (() -> Void)?
    var onRequestFind: (() -> Void)?
    var onRequestClear: (() -> Void)?
    var onPaste: ((String) -> Void)?
    var onSplit: ((TerminalSplitAxis) -> Void)?
    var onReconnect: (() -> Void)?

    override func paste(_ sender: Any) {
      guard acceptsTerminalInput, let value = NSPasteboard.general.string(forType: .string),
        !value.isEmpty
      else { return }
      onFocus?()
      onPaste?(value)
    }
    var localizedText: ((String) -> String)?
    private lazy var focusObserver: TerminalFocusObserver = {
      let observer = TerminalFocusObserver(view: self)
      observer.onFocus = { [weak self] in self?.onFocus?() }
      return observer
    }()

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      focusObserver.observe(window)
      if window != nil {
        let attach = onWindowAttachment
        onWindowAttachment = nil
        attach?()
      }
    }

    override func mouseDown(with event: NSEvent) {
      onFocus?()
      super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
      super.mouseUp(with: event)
      if copyOnSelectEnabled && selectionActive {
        copy(self)
      }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
      onFocus?()
      let menu = NSMenu()
      menu.autoenablesItems = false
      let text = localizedText ?? { $0 }

      let copyItem = NSMenuItem(
        title: text("terminal.commandInput.copy"), action: #selector(contextCopy),
        keyEquivalent: "")
      copyItem.target = self
      copyItem.isEnabled = selectionActive
      menu.addItem(copyItem)

      let pasteItem = NSMenuItem(
        title: text("terminal.commandInput.paste"), action: #selector(contextPaste),
        keyEquivalent: "")
      pasteItem.target = self
      pasteItem.isEnabled = acceptsTerminalInput
      menu.addItem(pasteItem)

      let selectAllItem = NSMenuItem(
        title: text("terminal.context.selectAll"), action: #selector(contextSelectAll),
        keyEquivalent: "")
      selectAllItem.target = self
      menu.addItem(selectAllItem)

      menu.addItem(.separator())

      let findItem = NSMenuItem(
        title: text("terminal.find.title"), action: #selector(contextFind), keyEquivalent: "")
      findItem.target = self
      findItem.isEnabled = onRequestFind != nil
      menu.addItem(findItem)

      let clearItem = NSMenuItem(
        title: text("terminal.context.clear"), action: #selector(contextClear), keyEquivalent: "")
      clearItem.target = self
      clearItem.isEnabled = acceptsTerminalInput
      menu.addItem(clearItem)

      menu.addItem(.separator())
      if onSplit != nil {
        for axis in TerminalSplitAxis.allCases {
          let item = NSMenuItem(
            title: text(axis.key), action: #selector(contextSplit(_:)), keyEquivalent: "")
          item.representedObject = axis.rawValue
          item.target = self
          menu.addItem(item)
        }
      }
      if onReconnect != nil {
        let item = NSMenuItem(
          title: text("ssh.action.reconnect"), action: #selector(contextReconnect),
          keyEquivalent: "")
        item.target = self
        menu.addItem(item)
      }
      return menu
    }

    @objc private func contextSplit(_ sender: NSMenuItem) {
      guard let raw = sender.representedObject as? String,
        let axis = TerminalSplitAxis(rawValue: raw)
      else { return }
      onSplit?(axis)
    }

    @objc private func contextReconnect() { onReconnect?() }

    @objc private func contextCopy() {
      if selectionActive { copy(self) }
    }

    @objc private func contextPaste() {
      if acceptsTerminalInput { paste(self) }
    }

    @objc private func contextSelectAll() {
      selectAll(self)
    }

    @objc private func contextFind() {
      onRequestFind?()
    }

    @objc private func contextClear() {
      if acceptsTerminalInput { onRequestClear?() }
    }
  }

#else
  final class FocusedTerminalView: TerminalView {
    var onFocus: (() -> Void)?
    override func becomeFirstResponder() -> Bool {
      let accepted = super.becomeFirstResponder()
      if accepted { onFocus?() }
      return accepted
    }
  }
#endif
