import Foundation
import SSHCoreBridge
import SwiftTerm
import XCTest

@testable import ConnDockKit

extension SSHIntegrationTests {
  func testSessionLifecycleRecoveryAndRepeatedTabs() async throws {
    let configuration = try takeConfiguration()
    guard configuration.isolatedFixture == true, configuration.host == "127.0.0.1" else {
      throw StabilityError.invalidFixture
    }
    let key = try XCTUnwrap(configuration.privateKey)
    let domain = "ConnDock.Stability.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    try HostTrustStore(defaults: defaults).remember(
      host: configuration.host, port: configuration.port, algorithm: "ssh-ed25519",
      fingerprint: configuration.fingerprint)
    let library = try HostLibrary(
      memoryOnly: true, vault: KeychainCredentialStorage(service: domain), cleanupDefaults: defaults
    )
    let workspace = WorkspaceState(library: library, trustDefaults: defaults)
    defer { for tab in workspace.tabs { workspace.closeTab(tab.id) } }
    let target = ConnectionTarget(
      displayName: "Isolated stability fixture", host: configuration.host, port: configuration.port,
      username: configuration.username, usesPrivateKey: true)
    let auth = AuthenticationRequest.ed25519(privateKey: key, passphrase: configuration.passphrase)
    var sessions: [TerminalSession] = []
    for _ in 0..<3 {
      workspace.connect(target: target, authentication: auth)
      let session = try XCTUnwrap(workspace.selectedSession)
      try await stabilityWait { session.isConnected || !session.isActive }
      XCTAssertTrue(session.isConnected)
      sessions.append(session)
    }
    #if os(macOS)
      // Counters cover the entire host process. Never emit PTY contents.
      try await Task.sleep(for: .seconds(1))
      var sample = ProcessSample()
      try await Task.sleep(for: .seconds(5))
      sample.report("three-idle")
      sample = ProcessSample()
    #endif
    // One channel ends while polling is paused. Recovery must fail just that
    // session, while verifying the two surviving transports before input resumes.
    let ended = try XCTUnwrap(sessions.last)
    ended.send(Array("sleep 0.3; exit\n".utf8))
    try await stabilityWait { self.stabilityText(ended).contains("sleep 0.3; exit") }
    workspace.setApplicationBackgrounded(true)
    for session in sessions {
      XCTAssertTrue(session.isSuspended)
      XCTAssertFalse(session.isConnected)
      session.send(Array("printf '__MUST_NOT_BE_REPLAYED__'\n".utf8))
    }
    try await Task.sleep(for: .milliseconds(500))
    #if os(macOS)
      sample.report("suspend-and-exit")
      sample = ProcessSample()
    #endif
    workspace.setApplicationBackgrounded(false)
    try await stabilityWait { sessions.allSatisfy { !$0.isSuspended && !$0.isCheckingConnection } }
    XCTAssertFalse(ended.isActive)
    XCTAssertFalse(ended.isConnected)
    for (index, session) in sessions.dropLast().enumerated() {
      XCTAssertTrue(session.isConnected)
      let marker = "__RESUMED_\(index)__"
      session.send(Array("stty -echo; printf '\\n\(marker)\\n'\n".utf8))
      try await stabilityWait { self.stabilityText(session).contains("\n\(marker)\n") }
      XCTAssertFalse(stabilityText(session).contains("__MUST_NOT_BE_REPLAYED__"))
    }
    // Retain the native view after removing each tab; neither the polling task
    // nor the native surface may keep its closed TerminalSession alive.
    for cycle in 0..<12 {
      workspace.addTerminal()
      let tab = workspace.selection
      weak var released: TerminalSession?
      var retainedSurface: TerminalSurface?
      do {
        workspace.connect(target: target, authentication: auth)
        let session = try XCTUnwrap(workspace.selectedSession)
        released = session
        retainedSurface = session.surface
        try await stabilityWait { session.isConnected || !session.isActive }
        XCTAssertTrue(session.isConnected)
        if cycle.isMultiple(of: 3) {
          session.enterBackground()
          session.restoreForeground()
        }
        workspace.closeTab(tab)
      }
      try await stabilityWait { released == nil }
      XCTAssertNil(released)
      XCTAssertNotNil(retainedSurface)
    }
    XCTAssertTrue(sessions.dropLast().allSatisfy(\.isConnected))
    XCTAssertEqual(workspace.tabs.count, 3)
    #if os(macOS)
      sample.report("recover-and-release-12")
      // Keep high-volume scrollback separate from the marker-based recovery assertions.
      workspace.activateTerminal(workspace.tabs[1].id)
      XCTAssertTrue(workspace.selectedSession === sessions[1])
      for (index, session) in [sessions[0], sessions[1]].enumerated() {
        let before = session.receivedBytes
        sample = ProcessSample()
        session.send(
          Array("stty -onlcr; yes 123456789012345678901234567890 | head -c 1048576\n".utf8))
        try await stabilityWait { session.receivedBytes - before >= 1_048_576 }
        sample.report(index == 0 ? "unselected-output" : "selected-output")
      }
      sample = ProcessSample()
      for step in 0..<120 {
        sessions[1].resize(columns: 80 + step % 60, rows: 24 + step % 10)
        try await Task.sleep(for: .milliseconds(16))
      }
      sample.report("120-pty-resizes")
      sample = ProcessSample()
      try await Task.sleep(for: .seconds(60))
      sample.report("two-idle-after-burst")
    #endif
  }

  #if os(macOS)
    private struct ProcessSample {
      let start = ProcessInfo.processInfo.systemUptime
      let cpu = clock()
      func report(_ phase: String) {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let percentage = Double(clock() - cpu) * 100 / (Double(CLOCKS_PER_SEC) * elapsed)
        print(
          "WorkspaceSSH \(phase) seconds=\(elapsed) cpu_percent=\(percentage) peak_bytes=\(usage.ru_maxrss)"
        )
      }
    }
  #endif

  private func stabilityText(_ session: TerminalSession) -> String {
    let terminal = session.surface.view.getTerminal()
    let rows = terminal.getBufferAsData().reduce(0) { $1 == 10 ? $0 + 1 : $0 }
    return (0..<rows).compactMap { row in
      terminal.getScrollInvariantLine(row: row)?.translateToString(
        trimRight: true, skipNullCellsFollowingWide: true,
        characterProvider: { terminal.getCharacter(for: $0) })
    }.joined(separator: "\n") + "\n"
  }

  private func stabilityWait(_ condition: () -> Bool) async throws {
    for _ in 0..<750 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Isolated lifecycle condition timed out after 15 seconds")
    throw StabilityError.deadline
  }

  private enum StabilityError: Error { case invalidFixture, deadline }
}
