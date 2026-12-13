import Foundation
import Observation
import Security

struct SavedCommand: Codable, Identifiable, Sendable {
  var id = UUID()
  var name: String
  var command: String
  // Missing keys preserve the original behavior of snippets already in Keychain.
  var category: String?
  var favorite: Bool?
  var usesParameters: Bool?

  var isFavorite: Bool { favorite == true }
  var isTemplate: Bool { usesParameters == true }

  #if os(macOS)
    var canInsert: Bool { !isTemplate && TerminalInput.command(command) != nil }
  #endif

  var isValid: Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf8.count <= 256
      && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && command.utf8.count <= 8192
      && (category?.utf8.count ?? 0) <= 128
      && category?.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) != true
      && (!isTemplate || CommandTemplate(command) != nil)
      && command.unicodeScalars.allSatisfy {
        !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t"
      }
  }
}

/// Explicit opt-in keeps existing shell and formatting syntax literal.
struct CommandTemplate {
  let names: [String]
  private let source: String

  init?(_ source: String) {
    guard source.utf8.count <= 8192 else { return nil }
    var names: [String] = []
    var remaining = source[...]
    while let start = remaining.range(of: "{{") {
      guard !remaining[..<start.lowerBound].contains("}}"),
        let end = remaining[start.upperBound...].range(of: "}}")
      else { return nil }
      let name = String(remaining[start.upperBound..<end.lowerBound])
      guard !name.isEmpty, name.count <= 32,
        name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
      else { return nil }
      if !names.contains(name) { names.append(name) }
      guard names.count <= 8 else { return nil }
      remaining = remaining[end.upperBound...]
    }
    guard !names.isEmpty, !remaining.contains("}}") else { return nil }
    self.names = names
    self.source = source
  }

  // No shell evaluation or recursive expansion. Only simple single-token values.
  static func accepts(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 256
      && value.unicodeScalars.allSatisfy {
        CharacterSet.alphanumerics.contains($0) || "_-./:@".unicodeScalars.contains($0)
      }
  }

  func render(_ values: [String: String]) -> String? {
    var text = source
    for name in names {
      guard let value = values[name], Self.accepts(value) else { return nil }
      text = text.replacingOccurrences(of: "{{\(name)}}", with: value)
    }
    return text.utf8.count <= 8192 ? text : nil
  }
}

/// Only commands explicitly saved by the user are retained. They are protected
/// by the local Keychain, without command history, logging, or cloud replication.
@MainActor @Observable
final class CommandLibrary {
  private(set) var commands: [SavedCommand] = []
  private(set) var isLoaded = false
  private(set) var isBusy = false
  private(set) var errorKey: String?
  @ObservationIgnored private let storage = CommandSnippetStorage()

  var categories: [String] {
    Set(commands.compactMap(\.category)).sorted {
      $0.localizedStandardCompare($1) == .orderedAscending
    }
  }

  func matching(
    _ query: String = "", category: String? = nil, favoritesOnly: Bool = false,
    sortByName: Bool = false
  ) -> [SavedCommand] {
    let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
    let results = commands.filter { item in
      guard !favoritesOnly || item.isFavorite, category == nil || category == item.category else {
        return false
      }
      return terms.allSatisfy { term in
        [item.name, item.category ?? "", item.command].contains {
          $0.localizedStandardContains(term)
        }
      }
    }
    if sortByName {
      return results.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    return results.filter(\.isFavorite) + results.filter { !$0.isFavorite }
  }

  func toggleFavorite(_ id: UUID) async {
    guard var item = commands.first(where: { $0.id == id }) else { return }
    item.favorite = !item.isFavorite
    _ = await save(item)
  }

  func dismissError() {
    if isLoaded && !isBusy { errorKey = nil }
  }

  func load() async {
    guard !isLoaded, !isBusy else { return }
    isBusy = true
    defer { isBusy = false }
    do {
      commands = try await storage.load()
      isLoaded = true
      errorKey = nil
    } catch { errorKey = "commands.error.storage" }
  }

  func save(_ command: SavedCommand) async -> Bool {
    guard isLoaded, !isBusy else { return false }
    guard command.isValid else {
      errorKey = "commands.error.invalid"
      return false
    }
    var updated = commands
    var cleaned = command
    cleaned.name = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let category = command.category?.trimmingCharacters(in: .whitespacesAndNewlines)
    cleaned.category = category?.isEmpty == true ? nil : category
    if let index = updated.firstIndex(where: { $0.id == command.id }) {
      updated[index] = cleaned
    } else {
      guard updated.count < 100 else {
        errorKey = "commands.error.limit"
        return false
      }
      updated.append(cleaned)
    }
    return await persist(updated)
  }

  func remove(_ command: SavedCommand) async {
    guard isLoaded, !isBusy else { return }
    _ = await persist(commands.filter { $0.id != command.id })
  }

  private func persist(_ updated: [SavedCommand]) async -> Bool {
    isBusy = true
    defer { isBusy = false }
    do {
      try await storage.save(updated)
      commands = updated
      errorKey = nil
      return true
    } catch {
      errorKey = "commands.error.storage"
      return false
    }
  }
}

private actor CommandSnippetStorage {
  private let service: String

  init() {
    let identity =
      ProcessInfo.processInfo.environment["CONNDOCK_UI_TESTING"] == "1"
      ? "UITesting" : Bundle.main.bundleIdentifier ?? "ConnDock"
    service = "SSHClient.SavedCommands.v1.\(identity)"
  }

  private var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: "saved-commands",
      kSecAttrSynchronizable as String: false,
    ]
  }

  func load() throws -> [SavedCommand] {
    var attributes = query
    attributes[kSecReturnData as String] = true
    attributes[kSecMatchLimit as String] = kSecMatchLimitOne
    var value: CFTypeRef?
    let status = SecItemCopyMatching(attributes as CFDictionary, &value)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess, let data = value as? Data, data.count <= 1_048_576 else {
      throw CredentialStorageError.unavailable
    }
    let commands = try JSONDecoder().decode([SavedCommand].self, from: data)
    guard commands.count <= 100, commands.allSatisfy(\.isValid),
      Set(commands.map(\.id)).count == commands.count
    else { throw CredentialStorageError.corrupt }
    return commands
  }

  func save(_ commands: [SavedCommand]) throws {
    let data = try JSONEncoder().encode(commands)
    guard data.count <= 1_048_576 else { throw CredentialStorageError.unavailable }
    let updates = [kSecValueData as String: data]
    let status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else { throw CredentialStorageError.status(status) }
    var attributes = query
    attributes[kSecValueData as String] = data
    #if os(iOS)
      attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    #endif
    let added = SecItemAdd(attributes as CFDictionary, nil)
    guard added == errSecSuccess else { throw CredentialStorageError.status(added) }
  }
}
