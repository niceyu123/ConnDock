import Foundation

public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
  case simplifiedChinese = "zh-Hans"
  case english = "en"

  public var id: String { rawValue }
  public var locale: Locale { Locale(identifier: rawValue) }
  var titleKey: String {
    switch self {
    case .simplifiedChinese: "language.chinese"
    case .english: "language.english"
    }
  }
}

public enum L10n {
  private static let bundles = Dictionary(
    uniqueKeysWithValues: AppLanguage.allCases.map { language in
      let bundle = Bundle.module.path(forResource: language.rawValue, ofType: "lproj")
        .flatMap { Bundle(path: $0) }
      return (language, bundle ?? Bundle.module)
    })

  /// Explicit bundle selection also covers native menu titles and AppKit/UIKit
  /// labels, which don't consume SwiftUI's Locale environment.
  public static func text(_ key: String, language: AppLanguage) -> String {
    let bundle = bundles[language] ?? Bundle.module
    return bundle.localizedString(forKey: key, value: nil, table: nil)
  }
}

@MainActor
enum DurationDisplay {
  case uptime, hours, minutes

  private static var formatters: [DurationDisplay: [AppLanguage: DateComponentsFormatter]] = [:]

  private func formatter(for language: AppLanguage) -> DateComponentsFormatter {
    if let cached = Self.formatters[self]?[language] { return cached }
    let formatter = DateComponentsFormatter()
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = language.locale
    formatter.calendar = calendar
    switch self {
    case .uptime: formatter.allowedUnits = [.day, .hour, .minute]
    case .hours: formatter.allowedUnits = [.hour, .minute]
    case .minutes: formatter.allowedUnits = [.minute, .second]
    }
    formatter.maximumUnitCount = 2
    formatter.unitsStyle = .abbreviated
    Self.formatters[self, default: [:]][language] = formatter
    return formatter
  }

  func string(_ seconds: TimeInterval, language: AppLanguage) -> String? {
    formatter(for: language).string(from: seconds)
  }
}
