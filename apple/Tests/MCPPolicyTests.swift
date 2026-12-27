#if os(macOS)
  import Foundation
  import SwiftUI
  import XCTest

  @testable import ConnDockKit

  @MainActor
  final class MCPPolicyTests: XCTestCase {
    func testDefaultsDenyAndGrantIsBoundToExactHostIdentity() throws {
      let host = StoredHost(
        displayName: "Test", hostname: "example.invalid", port: 22, username: "tester",
        authMethod: .password)
      var policy = MCPPolicy()
      XCTAssertFalse(policy.enabled)
      XCTAssertFalse(policy.allows(.getHostInfo, host: host))
      policy.enabled = true
      policy.grants[host.id.uuidString] = MCPHostGrant(host: host, tools: [.getHostInfo])
      XCTAssertTrue(policy.allows(.getHostInfo, host: host))
      XCTAssertFalse(policy.allows(.sshExec, host: host))
      host.username = "root"
      XCTAssertFalse(policy.allows(.getHostInfo, host: host))
    }

    func testCommandTextWrapsLongUnbrokenInputAtViewportWidth() {
      func size(_ count: Int) -> CGSize {
        NSHostingView(
          rootView: MCPCommandText(command: String(repeating: "x", count: count))
            .frame(width: 240)
        ).fittingSize
      }
      let short = size(5)
      let long = size(512)
      XCTAssertEqual(long.width, short.width, accuracy: 1)
      XCTAssertGreaterThan(long.height, short.height * 2)
    }

    func testStrictInputsRejectAlternativeTargetsAndUnsafeCommands() throws {
      let id = UUID().uuidString
      XCTAssertThrowsError(
        try MCPRequest.parse(
          tool: "get_host_info",
          arguments: [
            "host_id": .string(id), "hostname": .string("other.invalid"),
          ]))
      for command in [
        "", "a\u{2028}b", "a\u{2029}b", "pwd\u{0}", "echo \u{202E}danger",
        String(repeating: "a", count: 8193),
      ] {
        XCTAssertThrowsError(
          try MCPRequest.parse(
            tool: "ssh_exec",
            arguments: [
              "host_id": .string(id), "command": .string(command),
            ]))
      }
      for timeout in [0.0, 60.5, 61.0] {
        XCTAssertThrowsError(
          try MCPRequest.parse(
            tool: "ssh_exec",
            arguments: [
              "host_id": .string(id), "command": .string("pwd"), "timeout": .number(timeout),
            ]))
      }
      let request = try MCPRequest.parse(
        tool: "ssh_exec",
        arguments: [
          "host_id": .string(id), "command": .string("printf '中文\\n'; pwd\n"),
        ])
      XCTAssertEqual(request.timeout, 20)
      XCTAssertEqual(request.command, "printf '中文\\n'; pwd\n")
    }

    func testDirectoryPolicyRejectsTraversalPrefixesAndSensitivePaths() throws {
      XCTAssertTrue(MCPPathPolicy.allows("/srv/www/logs", roots: ["/srv/www"]))
      for path in ["/srv/www2", "/srv/www/../secret", "/srv/www/.ssh", "/proc/1", "relative"] {
        XCTAssertFalse(MCPPathPolicy.allows(path, roots: ["/srv/www"]))
      }
      XCTAssertFalse(MCPPathPolicy.allows("/srv/www", roots: []))
      for path in [
        "/private/etc/ssh", "/private/etc/ssl/private", "/etc/ssl/private/a",
        "/srv/.env.production", "/srv/.config/GCloud", "/srv/.DOCKER", "/srv/credentials.json",
        "/srv/authorized_keys", "/srv/ID_RSA", "/srv/.npmrc", "/srv/a\u{2028}b",
        "/srv/" + String(repeating: "x", count: 1025),
      ] {
        XCTAssertFalse(MCPPathPolicy.valid(path))
      }
      XCTAssertTrue(MCPPathPolicy.valid("/srv/.envoy"))
    }

    func testServiceNamesCannotBecomeShellFragments() throws {
      for name in ["sshd;id", "--help", "../sshd", "ssh\nwhoami", ""] {
        XCTAssertFalse(MCPRequest.validService(name))
      }
      for suffix in ["", ".service"] {
        XCTAssertTrue(MCPRequest.validService(String(repeating: "x", count: 120) + suffix))
        XCTAssertFalse(MCPRequest.validService(String(repeating: "x", count: 121) + suffix))
      }
      XCTAssertTrue(MCPRequest.validService("sshd.service"))
      XCTAssertTrue(MCPRequest.validService("app@worker.service"))
    }
  }
#endif
