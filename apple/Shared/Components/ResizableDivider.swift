#if os(macOS)
  import AppKit
  import SwiftUI

  struct ResizableDivider: View {
    static let handleThickness: CGFloat = 6

    @Environment(AppPreferences.self) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Binding var dimension: Double
    @Binding var preview: Double?
    let axis: Axis
    let range: ClosedRange<Double>
    var direction: Double = 1
    let labelKey: String
    var showsLine = true
    var resetDimension: Double?
    @State private var hovered = false

    var body: some View {
      let palette = WorkspacePalette(scheme: scheme)
      let highlighted = hovered || preview != nil
      NativeResizeHandle(
        dimension: $dimension, preview: $preview, axis: axis, range: range, direction: direction,
        title: preferences.text(labelKey), identifier: labelKey,
        color: highlighted
          ? NSColor(palette.accentForeground) : (showsLine ? NSColor(palette.border) : .clear),
        resetDimension: resetDimension
      )
      .frame(
        width: axis == .horizontal ? Self.handleThickness : nil,
        height: axis == .vertical ? Self.handleThickness : nil
      )
      .background(highlighted ? palette.accentForeground.opacity(0.12) : .clear)
      .onHover { hovered = $0 }
      .onDisappear {
        preview = nil
        hovered = false
      }
    }
  }

  private struct NativeResizeHandle: NSViewRepresentable {
    @Binding var dimension: Double
    @Binding var preview: Double?
    let axis: Axis
    let range: ClosedRange<Double>
    let direction: Double
    let title: String
    let identifier: String
    let color: NSColor
    let resetDimension: Double?

    func makeNSView(context: Context) -> ResizeHandleView { ResizeHandleView() }

    func updateNSView(_ view: ResizeHandleView, context: Context) {
      view.dimension = min(range.upperBound, max(range.lowerBound, preview ?? dimension))
      let axisChanged = view.axis != axis
      let redraw = axisChanged || view.lineColor != color
      view.axis = axis
      view.range = range
      view.direction = direction
      view.lineColor = color
      view.resetDimension = resetDimension
      view.onPreview = { preview = $0 }
      view.onResize = { value in
        preview = nil
        if value != dimension { dimension = value }
      }
      view.setAccessibilityElement(true)
      view.setAccessibilityRole(.splitter)
      view.setAccessibilityLabel(title)
      view.setAccessibilityIdentifier(identifier)
      view.setAccessibilityValue(view.dimension.formatted(.number.precision(.fractionLength(0))))
      if redraw { view.needsDisplay = true }
      if axisChanged { view.window?.invalidateCursorRects(for: view) }
    }
  }

  /// Accept the first mouse-down even in an inactive window, and keep coordinates
  /// in the window while the divider itself moves.
  private final class ResizeHandleView: NSView {
    var dimension: Double = 0
    var axis: Axis = .horizontal
    var range: ClosedRange<Double> = 0...0
    var direction: Double = 1
    var lineColor: NSColor = .separatorColor
    var resetDimension: Double?
    var onPreview: ((Double?) -> Void)?
    var onResize: ((Double) -> Void)?
    private var startPoint = NSPoint.zero
    private var startDimension: Double = 0

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
      addCursorRect(bounds, cursor: axis == .horizontal ? .resizeLeftRight : .resizeUpDown)
    }

    override func draw(_ dirtyRect: NSRect) {
      lineColor.setFill()
      let line =
        axis == .horizontal
        ? NSRect(x: bounds.midX, y: 0, width: 1, height: bounds.height)
        : NSRect(x: 0, y: bounds.midY, width: bounds.width, height: 1)
      NSBezierPath(rect: line).fill()
    }

    override func mouseDown(with event: NSEvent) {
      if event.clickCount == 2, let resetDimension {
        resize(to: resetDimension)
        dimension = resetDimension
      }
      startPoint = event.locationInWindow
      startDimension = dimension
    }

    override func mouseDragged(with event: NSEvent) {
      let point = event.locationInWindow
      let delta = axis == .horizontal ? point.x - startPoint.x : startPoint.y - point.y
      let next = min(
        range.upperBound, max(range.lowerBound, (startDimension + delta * direction).rounded()))
      guard next != dimension else { return }
      dimension = next
      onPreview?(dimension)
    }

    override func mouseUp(with event: NSEvent) {
      if dimension != startDimension { onResize?(dimension) } else { onPreview?(nil) }
    }

    override func keyDown(with event: NSEvent) {
      switch (axis, event.keyCode) {
      case (.horizontal, 123), (.vertical, 126): resize(to: dimension - 20 * direction)
      case (.horizontal, 124), (.vertical, 125): resize(to: dimension + 20 * direction)
      default: super.keyDown(with: event)
      }
    }

    override func accessibilityPerformIncrement() -> Bool {
      resize(to: dimension + 20)
      return true
    }

    override func accessibilityPerformDecrement() -> Bool {
      resize(to: dimension - 20)
      return true
    }

    private func resize(to proposed: Double) {
      onResize?(min(range.upperBound, max(range.lowerBound, proposed)))
    }
  }
#endif
