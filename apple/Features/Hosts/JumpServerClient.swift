#if os(macOS)
  import Foundation

  struct JumpAccount: Equatable, Identifiable, Sendable {
    let username: String
    let name: String?
    var ambiguous = false
    var id: String { username }
    func label(_ format: String) -> String {
      guard let name, !name.isEmpty, name != username else { return username }
      return String(format: format, name, username)
    }
  }

  struct PermittedAsset: Decodable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let address: String
    var groups: [String]
    let enabled: Bool

    private enum CodingKeys: String, CodingKey { case id, name, address, nodes, isActive }
    private struct Node: Decodable {
      let id: UUID?
      let name: String?
      let fullValue: String?
      let value: String?
      var display: String? { fullValue ?? name ?? value }
    }
    init(from decoder: Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      id = try values.decode(UUID.self, forKey: .id)
      name = try values.decode(String.self, forKey: .name)
      address = try values.decode(String.self, forKey: .address)
      enabled = try values.decodeIfPresent(Bool.self, forKey: .isActive) ?? true
      groups =
        (try? values.decode([Node].self, forKey: .nodes).compactMap {
          $0.display ?? $0.id?.uuidString
        })
        ?? (try? values.decode([String].self, forKey: .nodes)) ?? []
      groups = groups.filter { HostDraft.validLabel($0, limit: 256) }
    }
    var selectable: Bool {
      enabled && HostDraft.validLabel(name, limit: 256) && HostDraft.validLabel(address, limit: 253)
        && HostDraft.validHostname(address)
    }
  }

  private final class NoJumpRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }

  struct JumpServerClient: Sendable {
    enum Scheme: String {
      case bearer = "Bearer"
      case token = "Token"
    }
    struct Issue: Error { let key: String }
    private let base: URL
    private let authorization: String
    typealias Fetch = @Sendable (URLRequest) async throws -> Data
    private let fetch: Fetch

    init(origin: String, token: String, scheme: Scheme, fetch: @escaping Fetch = Self.load) throws {
      guard let url = URLComponents(string: origin), url.scheme?.lowercased() == "https",
        url.host?.isEmpty == false, url.user == nil, url.password == nil,
        url.query == nil, url.fragment == nil, ["", "/"].contains(url.path),
        let root = url.url, !token.isEmpty, token.utf8.count <= 8192,
        token.utf8.allSatisfy({ (33...126).contains($0) })
      else { throw Issue(key: "jms.invalid") }
      self.fetch = fetch
      base = root.appendingPathComponent("api/v1/perms/users/self")
      authorization = scheme.rawValue + " " + token
    }

    private static func load(_ request: URLRequest) async throws -> Data {
      let config = URLSessionConfiguration.ephemeral
      config.httpShouldSetCookies = false
      config.urlCache = nil
      config.urlCredentialStorage = nil
      config.timeoutIntervalForResource = 30
      let session = URLSession(
        configuration: config, delegate: NoJumpRedirects(), delegateQueue: nil)
      defer { session.invalidateAndCancel() }
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse else { throw Issue(key: "jms.failed") }
      switch http.statusCode {
      case 200: break
      case 401, 403: throw Issue(key: "jms.denied")
      case 300...399: throw Issue(key: "jms.redirect")
      default: throw Issue(key: "jms.failed")
      }
      var data = Data()
      for try await byte in bytes {
        guard data.count < 8 * 1024 * 1024 else { throw Issue(key: "jms.limit") }
        data.append(byte)
      }
      return data
    }

    private func get(_ path: String, offset: Int? = nil) async throws -> Data {
      try Task.checkCancellation()
      var url = base.appendingPathComponent(path, isDirectory: true)
      if let offset {
        url.append(queryItems: [
          URLQueryItem(name: "limit", value: "100"),
          URLQueryItem(name: "offset", value: String(offset)),
        ])
      }
      var request = URLRequest(
        url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
      request.setValue(authorization, forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      let data = try await fetch(request)
      try Task.checkCancellation()
      return data
    }

    private struct Page<Item: Decodable>: Decodable {
      let count: Int?
      let results: [Item]
      let next: String?
    }
    private func pages<T: Decodable & Identifiable>(_ path: String, type: T.Type) async throws
      -> [T] where T.ID == UUID
    {
      let decoder = JSONDecoder()
      decoder.keyDecodingStrategy = .convertFromSnakeCase
      var collected: [T] = []
      var seen = Set<UUID>()
      var offset = 0
      for _ in 0..<200 {
        let data = try await get(path, offset: offset)
        let rows: [T]
        let more: Bool
        if let bare = try? decoder.decode([T].self, from: data) {
          rows = bare
          more = false
        } else {
          let page = try decoder.decode(Page<T>.self, from: data)
          rows = page.results
          // Never follow server-supplied URLs with the user's token.
          more = page.next != nil || (page.count ?? 0) > offset + rows.count
        }
        let previous = collected.count
        collected.append(contentsOf: rows.filter { seen.insert($0.id).inserted })
        guard collected.count <= 20000 else { throw Issue(key: "jms.limit") }
        if !more { return collected }
        guard collected.count > previous else { throw Issue(key: "jms.failed") }
        offset += rows.count
      }
      throw Issue(key: "jms.limit")
    }

    private struct Group: Decodable, Identifiable {
      let id: UUID
      let name: String?
      let fullValue: String?
      let value: String?
    }
    func assets() async throws -> [PermittedAsset] {
      var list = try await pages("assets", type: PermittedAsset.self).filter(\.selectable)
      if list.contains(where: { $0.groups.contains { UUID(uuidString: $0) != nil } }) {
        let nodes = try await pages("nodes", type: Group.self)
        let labels = Dictionary(
          uniqueKeysWithValues: nodes.map { ($0.id, $0.fullValue ?? $0.name ?? $0.value ?? "") })
        for index in list.indices {
          list[index].groups = list[index].groups.compactMap { raw in
            let text = UUID(uuidString: raw).flatMap { labels[$0] } ?? raw
            return !text.isEmpty && HostDraft.validLabel(text, limit: 256) ? text : nil
          }
        }
      }
      return list
    }

    private struct Details: Decodable {
      struct Account: Decodable {
        let id: UUID?
        let username: String?
        let name: String?
      }
      struct ProtocolInfo: Decodable { let name: String }
      let id: UUID
      let address: String
      let permedAccounts: [Account]
      let permedProtocols: [ProtocolInfo]?
    }
    func accounts(for asset: PermittedAsset) async throws -> [JumpAccount] {
      let data = try await get("assets/" + asset.id.uuidString.lowercased())
      let decoder = JSONDecoder()
      decoder.keyDecodingStrategy = .convertFromSnakeCase
      let info = try decoder.decode(Details.self, from: data)
      guard info.id == asset.id, info.address == asset.address else {
        throw Issue(key: "jms.changed")
      }
      if let protocols = info.permedProtocols,
        !protocols.contains(where: { $0.name.lowercased() == "ssh" })
      {
        throw Issue(key: "jms.noSSH")
      }
      var unique = [String: JumpAccount]()
      var ids = [String: UUID]()
      for entry in info.permedAccounts {
        guard let username = entry.username,
          JumpAsset(name: asset.name, address: asset.address, account: username).valid
        else { continue }
        let label = entry.name.flatMap { HostDraft.validLabel($0, limit: 256) ? $0 : nil }
        let value = JumpAccount(username: username, name: label)
        if let previous = unique[username], previous != value || ids[username] != entry.id {
          // The compound SSH username cannot select between these managed accounts.
          unique[username] = JumpAccount(username: username, name: nil, ambiguous: true)
        } else {
          ids[username] = entry.id
          unique[username] = value
        }
      }
      return unique.values.sorted { $0.username < $1.username }
    }
  }
#endif
