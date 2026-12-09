import Foundation
import SSHCoreBridge
import XCTest

@testable import ConnDockKit

@MainActor
final class TerminalLifecycleTests: XCTestCase {
  private func session() -> TerminalSession {
    TerminalSession(
      id: UUID(),
      target: ConnectionTarget(
        displayName: "Test", host: "example.invalid", port: 22, username: "test",
        usesPrivateKey: false))
  }

  func testClosingSessionRejectsLateConnectedAndOutputEvents() {
    let terminal = session()
    terminal.close()
    terminal.consume([.stateChanged(state: .connected), .output(data: Data([65, 66, 67]))])
    XCTAssertEqual(terminal.state, .disconnected)
    XCTAssertFalse(terminal.isConnected)
    XCTAssertEqual(terminal.receivedBytes, 0)
  }

  func testEndedEventCannotBeUndoneWithinTheSameEventBatch() {
    let terminal = session()
    terminal.consume([
      .ended(reason: .remote, error: nil, exitStatus: 0), .stateChanged(state: .connected),
      .output(data: Data([65])),
    ])
    XCTAssertEqual(terminal.state, .disconnected)
    XCTAssertEqual(terminal.receivedBytes, 0)
  }

  func testBackgroundBlocksInputAndRequiresValidationOnReturn() {
    let terminal = session()
    terminal.consume([.stateChanged(state: .connected)])
    XCTAssertTrue(terminal.isConnected)
    terminal.enterBackground()
    XCTAssertTrue(terminal.isSuspended)
    XCTAssertFalse(terminal.isConnected)
    terminal.restoreForeground()
    XCTAssertFalse(
      terminal.isConnected, "A missing real transport must never be treated as verified")
    XCTAssertFalse(terminal.isActive)
    XCTAssertEqual(terminal.localErrorKey, "ssh.error.resumeFailed")
  }

  func testBackgroundCancelsPendingAuthenticationAndClosedSessionCannotResume() {
    let terminal = session()
    terminal.consume([.stateChanged(state: .authenticating)])
    terminal.enterBackground()
    terminal.restoreForeground()
    terminal.consume([.stateChanged(state: .connected)])
    XCTAssertFalse(terminal.isActive)
    XCTAssertEqual(terminal.state, .disconnected)
  }

  func testDisconnectingSessionDoesNotReportALateSuccessfulConnection() {
    let terminal = session()
    var connections = 0
    terminal.onConnected = { connections += 1 }
    terminal.disconnect()
    terminal.consume([.stateChanged(state: .connected)])
    XCTAssertEqual(connections, 0)
    XCTAssertFalse(terminal.isConnected)
  }

  func testNativeSurfaceDoesNotRetainItsClosedSession() {
    weak var released: TerminalSession?
    var retainedSurface: TerminalSurface?
    do {
      let terminal = session()
      released = terminal
      retainedSurface = terminal.surface
      terminal.close()
    }
    XCTAssertNil(released)
    XCTAssertNotNil(retainedSurface)
  }

  #if os(macOS)
    func testCommandBarSubmitsExactlyOneLineToThePTY() {
      XCTAssertEqual(TerminalInput.command(" printf '中文' "), Array(" printf '中文' \r".utf8))
      XCTAssertNil(TerminalInput.command("   "))
      XCTAssertNil(TerminalInput.command("pwd\nwhoami"))
      XCTAssertNil(TerminalInput.command("pwd\rwhoami"))
      XCTAssertNil(TerminalInput.command("pwd\u{1B}"))
      XCTAssertNil(TerminalInput.command(String(repeating: "中", count: 6000)))
    }

    func testSessionCommandHistoryIsDeduplicatedBoundedAndClearedOnClose() {
      let terminal = session()
      terminal.recordCommand("   ")
      XCTAssertTrue(terminal.commandHistory.isEmpty)

      terminal.recordCommand("ls -la")
      terminal.recordCommand("df -h")
      terminal.recordCommand("ls -la")
      XCTAssertEqual(terminal.commandHistory, ["ls -la", "df -h"])

      for index in 0..<(TerminalSession.maxCommandHistory + 15) {
        terminal.recordCommand("echo \(index)")
      }
      XCTAssertEqual(terminal.commandHistory.count, TerminalSession.maxCommandHistory)
      XCTAssertEqual(
        terminal.commandHistory.first, "echo \(TerminalSession.maxCommandHistory + 14)")

      terminal.close()
      XCTAssertTrue(terminal.commandHistory.isEmpty)
    }

    func testDirectTerminalCaptureVerifiesEchoAndSkipsSecretsAndAlternateScreen() {
      var capture = TerminalCommandCapture()

      // Normal direct typing with backspace editing
      XCTAssertNil(
        capture.consume(Array("dockez".utf8), isAlternateScreen: false) { "root@web:~# dockez" })
      XCTAssertNil(
        capture.consume([0x7F], isAlternateScreen: false) { "root@web:~# docke" })
      XCTAssertNil(
        capture.consume(Array("r ps -a".utf8), isAlternateScreen: false) {
          "root@web:~# docker ps -a"
        })
      XCTAssertEqual(
        capture.consume([0x0D], isAlternateScreen: false) { "root@web:~# docker ps -a" },
        "docker ps -a")

      // Non-echoed password (sudo/passwd/ssh): must NEVER be recorded even with unknown prompt text
      XCTAssertNil(
        capture.consume(Array("SuperSecret123!".utf8), isAlternateScreen: false) {
          "Enter key: "
        })
      XCTAssertNil(
        capture.consume([0x0D], isAlternateScreen: false) { "Enter key: " })

      // Known password prompt even if echoed
      XCTAssertNil(
        capture.consume(Array("my-pass".utf8), isAlternateScreen: false) {
          "[sudo] password for ops: my-pass"
        })
      XCTAssertNil(
        capture.consume([0x0D], isAlternateScreen: false) { "[sudo] password for ops: my-pass" })

      // Tab completion & output redirection preserves full command
      XCTAssertNil(
        capture.consume(Array("echo hi".utf8), isAlternateScreen: false) { "uvm@box:~$ echo hi" })
      XCTAssertNil(
        capture.consume([0x09], isAlternateScreen: false) { "uvm@box:~$ echo hi > /tmp/out" })
      XCTAssertEqual(
        capture.consume([0x0D], isAlternateScreen: false) { "uvm@box:~$ echo hi > /tmp/out" },
        "echo hi > /tmp/out")

      // Alternate screen (vim / htop / less) must be ignored
      XCTAssertNil(
        capture.consume(Array(":wq\r".utf8), isAlternateScreen: true) { ":wq" })

      // Leading space (HISTCONTROL=ignorespace) must be ignored
      XCTAssertNil(
        capture.consume(Array(" export SECRET=1\r".utf8), isAlternateScreen: false) {
          "uvm@box:~$  export SECRET=1"
        })

      // JumpServer numeric menu selection must be ignored
      XCTAssertNil(
        capture.consume(Array("12\r".utf8), isAlternateScreen: false) { "Opt> 12" })
    }
  #endif
}
