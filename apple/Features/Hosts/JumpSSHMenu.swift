#if os(macOS)
  import Foundation
  import SwiftTerm

  // KoKo redraws individual cells, including the current selection. Never interpret
  // individual SSH chunks as rows, and never echo text from the server as input.
  final class JumpSSHMenu: TerminalDelegate {
    static let width = 360
    static let height = 80

    struct Entry: Equatable, Codable, Sendable {
      let name: String
      let address: String
      let group: String
    }
    enum Action: Equatable {
      case wait, reject
      case list([Entry])
      case move(Data)
      case connect
    }
    private lazy var screen: Terminal = {
      var options = TerminalOptions.default
      options.cols = Self.width
      options.rows = Self.height
      options.scrollback = 0
      return Terminal(delegate: self, options: options)
    }()
    private var received = 0
    private var accumulated: [Entry] = []
    private var expectedCount: Int?
    private var expectedSelection: Int?
    private var finished = false
    private let target: Entry?

    init(target: Entry? = nil) { self.target = target }
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
    func isProcessTrusted(source: Terminal) -> Bool { false }

    func feed(_ data: Data) {
      guard !finished else { return }
      received += data.count
      guard received <= 8 * 1024 * 1024 else {
        finished = true
        return
      }
      screen.feed(byteArray: Array(data))
    }

    private func field(_ row: Int, _ start: Int = 0, _ end: Int = width) -> String {
      guard screen.cols == Self.width, screen.rows == Self.height, start >= 0, end <= Self.width,
        start < end, let line = screen.getLine(row: row)
      else { return "" }
      return line.translateToString(startCol: start, endCol: end, skipNullCellsFollowingWide: true)
        .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\0")))
    }

    // Only operate on a complete, numbered bilingual asset table, with a
    // recognized direct-connect shortcut. Unsupported/partial screens time out.
    func next() -> Action {
      guard !finished else { return .reject }
      let title = field(0)
      let footer = field(Self.height - 1).lowercased()
      guard title.localizedCaseInsensitiveContains("jumpserver"),
        footer.contains("enter:"), footer.contains("c:"), footer.contains("g:"),
        footer.contains("q:")
      else { return .wait }
      let header = 2
      var starts: [Int] = []
      var gap = 2
      for col in 0..<Self.width {
        guard let char = screen.getCharacter(col: col, row: header) else { continue }
        if char == " " {
          gap += 1
        } else if char != "\0" {
          if gap >= 2 { starts.append(col) }
          gap = 0
        }
      }
      guard starts.count >= 3 else { return .wait }
      starts.append(Self.width)
      func cell(_ row: Int, _ i: Int) -> String { field(row, starts[i], starts[i + 1]) }
      let labels = (0..<starts.count - 1).map { cell(header, $0).lowercased() }
      guard ["序号", "编号", "number", "no.", "id"].contains(labels[0]),
        labels[1] == "名称" || labels[1] == "name",
        labels[2] == "地址" || labels[2] == "address"
      else { return .wait }
      let groupIndex =
        labels.firstIndex { ["分组", "节点", "group", "node"].contains($0) }
        ?? labels.firstIndex { ["组织", "organization"].contains($0) }
      let status = field(Self.height - 2)
      let digits = status.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
      guard let total = digits.last, total <= 5000,
        status.contains("总数") || status.localizedCaseInsensitiveContains("total")
          || status.contains("/")
      else { return .wait }
      if total == 0 {
        guard status.contains("0-0/0"), accumulated.isEmpty, target == nil,
          Int(cell(3, 0)) == nil
        else { return .wait }
        finished = true
        return .list([])
      }
      if let expectedCount, total != expectedCount { return .reject }
      expectedCount = total
      var rows = [Entry]()
      var selected: [Int] = []
      for row in 3..<Self.height - 2 {
        guard let number = Int(cell(row, 0)) else { break }
        guard number == accumulated.count + rows.count + 1 else { return .wait }
        let name = cell(row, 1)
        let address = cell(row, 2)
        let group = groupIndex.map { cell(row, $0) } ?? ""
        guard !name.isEmpty, !address.isEmpty, !address.contains("…"),
          !name.contains("…"), !address.contains("..."),
          address.utf8.count <= 253,
          address.unicodeScalars.allSatisfy({
            CharacterSet.alphanumerics.contains($0) || ".:-_".unicodeScalars.contains($0)
          })
        else { return .reject }
        if screen.getCharData(col: starts[1], row: row)?.attribute.style.contains(.inverse) == true
        {
          selected.append(rows.count)
        }
        rows.append(.init(name: name, address: address, group: group))
      }
      guard !rows.isEmpty, selected.count == 1, let cursor = selected.first,
        accumulated.count + rows.count <= total
      else { return .wait }
      // Never navigate a partially painted page, even if its target is
      // already visible. The last row must match the pager or the total.
      let last = accumulated.count + rows.count
      if last < total {
        guard digits.count >= 3, digits[digits.count - 2] == last else { return .wait }
      }
      if let expectedSelection, cursor != expectedSelection { return .wait }
      if let target, let index = rows.firstIndex(of: target) {
        guard rows.count(where: { $0.address.lowercased() == target.address.lowercased() }) == 1
        else { return .reject }
        if index != cursor {
          guard expectedSelection == nil else { return .reject }
          expectedSelection = index
          let arrow = index > cursor ? "\u{1B}[B" : "\u{1B}[A"
          return .move(Data(String(repeating: arrow, count: abs(index - cursor)).utf8))
        }
        finished = true
        return .connect
      }
      guard expectedSelection == nil else { return .reject }
      accumulated.append(contentsOf: rows)
      if accumulated.count < total {
        return .move(Data("\u{1B}[C".utf8))
      }
      finished = true
      return target == nil ? .list(accumulated) : .reject
    }

    // KoKo's account chooser is a centered, framed overlay. Only accept a
    // complete, unfiltered list with SSH available. Never pick the highlighted
    // default or interpret the managed account label as a username.
    func accountChoices(for entry: Entry) -> [String]? {
      let left = (Self.width - 72) / 2
      for height in 13...18 {
        let top = (Self.height - height) / 2
        func line(_ offset: Int) -> String { field(top + offset, left + 1, left + 71) }
        guard field(top, left, left + 72) == "┌" + String(repeating: "─", count: 70) + "┐",
          field(top + height - 1, left, left + 72) == "└" + String(repeating: "─", count: 70) + "┘",
          ["连接 - " + entry.name, "Connect - " + entry.name].contains(line(1)),
          ["账号", "Account"].contains(line(6)), line(height - 2).contains("enter:"),
          line(height - 2).contains("esc:"),
          line(4).lowercased().split(whereSeparator: \.isWhitespace).contains("ssh")
        else { continue }
        var names: [String] = []
        for row in 7..<(height - 3) {
          let label = line(row)
          if label.isEmpty { continue }
          guard !label.contains("…"), !label.contains("..."), names.count == row - 7 else {
            return []
          }
          let login: String
          if label.hasSuffix(")"), let start = label.range(of: " (", options: .backwards) {
            login = String(label[start.upperBound...].dropLast())
          } else {
            login = label
          }
          guard JumpLoginProbe.valid(login), !names.contains(login) else { return [] }
          names.append(login)
        }
        guard height == max(13, 10 + names.count) else { return [] }
        return names
      }
      return nil
    }
  }

  // Used only on the isolated menu transport. The user's terminal is never
  // attached to it. Neither remote text nor asset metadata becomes shell input.
  final class JumpLoginProbe {
    enum Action: Equatable {
      case wait, reject
      case send(Data)
      case accounts([String])
    }
    private let entry: JumpSSHMenu.Entry
    private let chooser = JumpSSHMenu()
    private var buffer = Data()
    // Before sending anything to a shell allow the prompt and any challenge
    // to settle. Once sent, the nonce-framed response is self-delimiting.
    var settleDelay: Duration { sent ? .zero : .milliseconds(80) }
    private var sent = false
    private var done = false
    let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    init(_ entry: JumpSSHMenu.Entry) { self.entry = entry }

    static func valid(_ login: String) -> Bool {
      login.range(of: #"^[A-Za-z_][A-Za-z0-9_.-]{0,63}\z"#, options: .regularExpression) != nil
    }

    func feed(_ data: Data) {
      guard !done, data.count <= 262144 - buffer.count else {
        done = true
        return
      }
      buffer.append(data)
      if !sent { chooser.feed(data) }
    }

    func next() -> Action {
      guard !done else { return .reject }
      let text = String(decoding: buffer, as: UTF8.self)
      if !sent {
        if let names = chooser.accountChoices(for: entry) {
          done = true
          return names.isEmpty ? .reject : .accounts(names)
        }
        // Require the alternate screen exit AND a shell prompt. This only
        // gates the fixed read-only request, it does not identify the user.
        guard let exit = text.range(of: "\u{1B}[?1049l", options: .backwards) else { return .wait }
        let greeting = String(text[exit.upperBound...])
        let lower = greeting.lowercased()
        guard !greeting.contains("\u{1B}[?1049h"),
          ![
            "password:", "password：", "密码：", "密码:", "verification code", "permission denied",
            "authentication failed", "认证失败", "无权限", "验证码", "one-time password",
          ].contains(where: lower.contains)
        else { return .reject }
        guard TerminalSession.looksLikePrompt(greeting) else { return .wait }
        sent = true
        buffer.removeAll()
        // Split the random delimiter so an echoed command cannot match it.
        let command =
          " printf '\\n%s%s|%s|%s|%s|END\\n' \(nonce.prefix(16)) \(nonce.suffix(16)) \"$(id -un)\" \"$(hostname -f)\" \"$(hostname -I)\"\r"
        return .send(Data(command.utf8))
      }
      let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
      let matches = lines.dropLast().filter { $0.hasPrefix(nonce + "|") }
      guard let line = matches.first else { return .wait }
      done = true
      let parts = line.components(separatedBy: "|")
      guard matches.count == 1, parts.count == 5, parts[4] == "END", Self.valid(parts[1]),
        parts[2].lowercased() == entry.address.lowercased()
          || parts[3].split(separator: " ").contains(where: {
            $0.lowercased() == entry.address.lowercased()
          })
      else { return .reject }
      return .accounts([parts[1]])
    }
  }
#endif
