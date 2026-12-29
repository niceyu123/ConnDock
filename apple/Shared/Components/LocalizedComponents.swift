import SwiftUI

struct Copy: View {
  @Environment(AppPreferences.self) private var preferences
  let key: String
  init(_ key: String) { self.key = key }
  var body: some View { Text(verbatim: preferences.text(key)) }
}

struct SymbolLabel: View {
  let key: String
  let symbol: String
  var body: some View {
    Label {
      Copy(key)
    } icon: {
      Image(systemName: symbol)
    }
  }
}

struct HostEnvironmentLabel: View {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(AppPreferences.self) private var preferences
  let badge: HostEnvironmentBadge
  var compact = false

  var body: some View {
    let tint = badge.tintColor(in: scheme)
    let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
    Copy(compact ? badge.shortKey : badge.titleKey)
      .font(.system(size: 11, weight: .semibold))
      .foregroundStyle(tint)
      .lineLimit(1)
      .padding(.horizontal, compact ? 5 : 7)
      .padding(.vertical, 2)
      .background(tint.opacity(contrast == .increased ? 0.05 : 0.10), in: shape)
      .overlay {
        shape.strokeBorder(tint.opacity(contrast == .increased ? 0.8 : 0.22), lineWidth: 1)
      }
      .accessibilityLabel(preferences.text(badge.titleKey))
      .help(preferences.text(badge.titleKey))
  }
}

#if os(macOS)
  struct EmptyStateSymbol: View {
    @Environment(\.colorScheme) private var scheme
    let symbol: String
    let size: CGFloat

    var body: some View {
      let palette = WorkspacePalette(scheme: scheme)
      Image(systemName: symbol)
        .font(.system(size: size, weight: .medium))
        .foregroundStyle(palette.accentForeground)
        .frame(width: size * 1.95, height: size * 1.95)
        .background(
          palette.accentForeground.opacity(0.08), in: RoundedRectangle(cornerRadius: size * 0.52)
        )
        .accessibilityHidden(true)
    }
  }
#endif

struct EmptyPanel: View {
  let symbol: String
  let title: String
  let detail: String
  var compact = false

  var body: some View {
    ViewThatFits(in: .vertical) {
      VStack(spacing: compact ? 8 : 12) {
        #if os(macOS)
          EmptyStateSymbol(symbol: symbol, size: compact ? 19 : 27)
        #else
          Image(systemName: symbol)
            .font(.system(size: compact ? 24 : 36, weight: .regular))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        #endif
        message
      }
      .padding(.vertical, compact ? 12 : 24)
      .fixedSize(horizontal: false, vertical: true)
      message.fixedSize(horizontal: false, vertical: true)
      ScrollView { message.frame(maxWidth: .infinity) }
    }
    .multilineTextAlignment(.center)
    .padding(.horizontal, compact ? 12 : 20)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var message: some View {
    VStack(spacing: 5) {
      Copy(title).font(compact ? .headline : .title2.weight(.semibold))
      Copy(detail).font(.callout).foregroundStyle(.secondary)
    }
    .frame(maxWidth: 360)
    .accessibilityElement(children: .combine)
  }
}

struct ShortcutHint: View {
  @Environment(\.colorSchemeContrast) private var contrast
  let keys: String
  var ink: Color = .primary

  var body: some View {
    Text(verbatim: keys)
      .font(.system(size: 11, weight: .medium, design: .rounded))
      .lineLimit(1)
      .padding(.horizontal, 5)
      .padding(.vertical, 2)
      .background(ink.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
      .overlay {
        RoundedRectangle(cornerRadius: 4)
          .strokeBorder(ink.opacity(contrast == .increased ? 0.65 : 0.16), lineWidth: 0.75)
          .allowsHitTesting(false)
      }
      .fixedSize()
  }
}

struct WorkspaceSearchField: ViewModifier {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast
  var focused: Bool

  func body(content: Content) -> some View {
    let palette = WorkspacePalette(scheme: scheme)
    let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
    return
      content
      .padding(.horizontal, 9)
      .frame(minHeight: 28)
      .background(focused ? palette.activeTab : palette.raised, in: shape)
      .overlay {
        shape.strokeBorder(
          focused
            ? palette.accentForeground
            : (contrast == .increased ? palette.terminalSecondary : palette.activeTabBorder),
          lineWidth: focused ? 1.5 : 1
        ).allowsHitTesting(false)
      }
  }
}

enum WorkspaceMetrics {
  static let iconButton: CGFloat = 26
  static let controlRadius: CGFloat = 7
  static let formRow: CGFloat = 32
  static let sheetInset: CGFloat = 16
  static let sectionGap: CGFloat = 12
}

struct IconButton: View {
  @Environment(AppPreferences.self) private var preferences
  let key: String
  let symbol: String
  var macSize: CGFloat = WorkspaceMetrics.iconButton
  let action: () -> Void
  private var targetSize: CGFloat {
    #if os(macOS)
      macSize
    #else
      44
    #endif
  }
  var body: some View {
    Button(action: action) {
      Image(systemName: symbol)
        .frame(width: targetSize, height: targetSize)
        .contentShape(Rectangle())
    }
    .accessibilityLabel(preferences.text(key))
    .help(preferences.text(key))
  }
}

#if os(macOS)
  extension Text {
    static func highlighted(_ value: String, query: String, palette: WorkspacePalette) -> Text {
      let terms = query.split(whereSeparator: \.isWhitespace)
      guard !terms.isEmpty else { return Text(verbatim: value) }
      var text = AttributedString(value)
      for term in terms {
        var start = value.startIndex
        while start < value.endIndex,
          let match = value.range(
            of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            range: start..<value.endIndex, locale: .current), !match.isEmpty
        {
          if let range = Range(match, in: text) {
            text[range].foregroundColor = palette.accentForeground
            text[range].backgroundColor = palette.accentForeground.opacity(0.13)
            text[range].inlinePresentationIntent = .stronglyEmphasized
          }
          start = match.upperBound
        }
      }
      return Text(text)
    }
  }

  struct SidebarHighlight: ViewModifier {
    var selected = false
    var pressed = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
      let palette = WorkspacePalette(scheme: scheme)
      let shape = RoundedRectangle(cornerRadius: WorkspaceMetrics.controlRadius, style: .continuous)
      let outlined = selected || (hovered && isEnabled && contrast == .increased)
      content
        .background(selected ? palette.selection : Color.clear, in: shape)
        .overlay {
          if isEnabled && (pressed || hovered) {
            shape.fill(pressed ? palette.accentForeground.opacity(0.16) : palette.hover)
              .allowsHitTesting(false)
          }
          if outlined {
            shape.strokeBorder(
              palette.accentForeground.opacity(contrast == .increased ? 0.95 : 0.36),
              lineWidth: 1
            ).allowsHitTesting(false)
          }
        }
        .scaleEffect(isEnabled && pressed && !reduceMotion ? 0.96 : 1)
        .opacity(isEnabled ? 1 : (contrast == .increased ? 0.65 : 0.48))
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : WorkspaceMotion.hover, value: hovered)
        .animation(reduceMotion ? nil : WorkspaceMotion.selection, value: selected)
        .animation(
          reduceMotion ? nil : (pressed ? WorkspaceMotion.press : WorkspaceMotion.release),
          value: pressed
        )
        .onHover { hovered = $0 }
    }
  }

  struct SidebarButtonStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
      configuration.label
        .modifier(SidebarHighlight(selected: selected, pressed: configuration.isPressed))
    }
  }
#endif

struct WorkspaceActionButtonStyle: ButtonStyle {
  var prominent = true

  func makeBody(configuration: Configuration) -> some View {
    Content(configuration: configuration, prominent: prominent)
  }

  private struct Content: View {
    let configuration: Configuration
    let prominent: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
      let palette = WorkspacePalette(scheme: scheme)
      let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
      configuration.label
        .padding(.horizontal, 14)
        .frame(height: 32)
        .foregroundStyle(prominent ? palette.onPrimaryButton : .primary)
        .background(prominent ? palette.primaryButton : palette.raised, in: shape)
        .overlay {
          if isEnabled && (configuration.isPressed || hovered) {
            shape.fill(
              prominent
                ? (scheme == .dark
                  ? Color.black.opacity(configuration.isPressed ? 0.16 : 0.08)
                  : Color.white.opacity(configuration.isPressed ? 0.18 : 0.10))
                : (configuration.isPressed
                  ? palette.accentForeground.opacity(0.12) : palette.hover)
            )
            .allowsHitTesting(false)
          }
          if !prominent {
            shape.strokeBorder(
              hovered && isEnabled
                ? palette.accentForeground.opacity(contrast == .increased ? 0.85 : 0.4)
                : (contrast == .increased ? palette.terminalSecondary : palette.border),
              lineWidth: 0.85
            )
            .allowsHitTesting(false)
          }
        }
        .scaleEffect(isEnabled && configuration.isPressed && !reduceMotion ? 0.97 : 1)
        .opacity(isEnabled ? 1 : 0.48)
        .contentShape(shape)
        .animation(reduceMotion ? nil : WorkspaceMotion.hover, value: hovered)
        .animation(
          reduceMotion
            ? nil
            : (configuration.isPressed ? WorkspaceMotion.press : WorkspaceMotion.release),
          value: configuration.isPressed
        )
        .onHover { hovered = $0 }
    }
  }
}

private struct WorkspaceSheetStyle: ViewModifier {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.colorScheme) private var scheme

  func body(content: Content) -> some View {
    content
      .tint(WorkspacePalette(scheme: scheme).accent)
      .preferredColorScheme(preferences.appearance.colorScheme)
  }
}

extension View {
  func workspaceSheetStyle() -> some View {
    modifier(WorkspaceSheetStyle())
  }

  #if os(macOS)
    func workspaceForm(_ palette: WorkspacePalette) -> some View {
      self
        .toggleStyle(.switch)
        .environment(\.defaultMinListRowHeight, WorkspaceMetrics.formRow)
        .scrollContentBackground(.hidden)
        .background(palette.canvas)
    }
  #endif
}

struct PanelNotice: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast
  let key: String
  var retry: (() -> Void)? = nil
  var close: (() -> Void)? = nil

  var body: some View {
    let warning = WorkspacePalette(scheme: scheme).warning
    let shape = RoundedRectangle(cornerRadius: WorkspaceMetrics.controlRadius, style: .continuous)
    HStack(alignment: .center, spacing: 7) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(warning).accessibilityHidden(true)
      Copy(key).font(.callout).foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      if let retry {
        Button(preferences.text("action.retry"), action: retry)
          .controlSize(.small).fixedSize()
      }
      if let close {
        IconButton(key: "action.close", symbol: "xmark", macSize: 22, action: close)
          .font(.caption.weight(.medium))
          #if os(macOS)
            .buttonStyle(SidebarButtonStyle())
          #else
            .buttonStyle(.plain)
          #endif
      }
    }
    .padding(.horizontal, 9).padding(.vertical, 6)
    .background(warning.opacity(0.08), in: shape)
    .overlay {
      shape.strokeBorder(warning.opacity(contrast == .increased ? 0.8 : 0.22), lineWidth: 1)
        .allowsHitTesting(false)
    }
  }
}

struct FilterEmptyState: View {
  @Environment(AppPreferences.self) private var preferences
  let message: String
  var actionKey = "hosts.resetFilter"
  let reset: () -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 9) {
        label
        resetButton
      }.fixedSize()
      VStack(spacing: 5) {
        label
        resetButton
      }.multilineTextAlignment(.center)
    }
    .padding(.horizontal, 10)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var label: some View {
    SymbolLabel(key: message, symbol: "magnifyingglass")
      .font(.callout).foregroundStyle(.secondary)
  }
  private var resetButton: some View {
    Button(preferences.text(actionKey), action: reset).buttonStyle(.link).controlSize(.small)
  }
}

struct PanelLoading: View {
  let key: String
  var body: some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small).accessibilityHidden(true)
      Copy(key).font(.callout).foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .accessibilityElement(children: .combine)
  }
}
