import SwiftUI

/// Keep animations local to the control that changed. DesktopWorkspace also
/// disables inherited animation transactions when Reduce Motion is enabled.
enum WorkspaceMotion {
  static let hover = Animation.easeOut(duration: 0.10)
  static let press = Animation.easeOut(duration: 0.08)
  static let release = Animation.spring(response: 0.15, dampingFraction: 0.9)
  static let selection = Animation.easeInOut(duration: 0.18)
  static let disclosure = Animation.easeInOut(duration: 0.20)
  static let number = Animation.easeOut(duration: 0.22)
  static let progress = Animation.linear(duration: 0.10)
  static let reorder = Animation.spring(response: 0.24, dampingFraction: 1)
  static let panel = Animation.spring(response: 0.28, dampingFraction: 1)
}

#if os(macOS)
  import AppKit

  /// Keep only the receipt, never the clipboard contents, in view state.
  @MainActor
  func copyToPasteboard(_ value: String) -> UUID? {
    let board = NSPasteboard.general
    board.clearContents()
    return board.setString(value, forType: .string) ? UUID() : nil
  }

  extension View {
    func successFeedback(
      _ receipt: Binding<UUID?>, key: String = "action.copied", showNotice: Bool = true
    ) -> some View {
      overlay(alignment: .topTrailing) {
        ZStack {
          if showNotice, receipt.wrappedValue != nil {
            SuccessNotice(key: key).transition(.opacity)
          }
        }
        .animation(WorkspaceMotion.selection, value: receipt.wrappedValue != nil)
        .allowsHitTesting(false)
      }
      .task(id: receipt.wrappedValue) {
        guard let id = receipt.wrappedValue else { return }
        do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
        if receipt.wrappedValue == id { receipt.wrappedValue = nil }
      }
    }
  }

  private struct SuccessNotice: View {
    @Environment(\.colorScheme) private var scheme
    let key: String

    var body: some View {
      let palette = WorkspacePalette(scheme: scheme)
      HStack(spacing: 5) {
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(palette.success).accessibilityHidden(true)
        Copy(key)
      }
      .font(.caption.weight(.medium))
      .padding(.horizontal, 10).padding(.vertical, 6)
      .background(palette.canvas, in: Capsule())
      .overlay { Capsule().strokeBorder(palette.border) }
      .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
      .padding(8)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier(key)
    }
  }
#endif
