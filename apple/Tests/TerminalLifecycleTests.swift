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

  func testFindCacheWrapsAndInvalidatesOnQueryOutputAndResize() {
    var cache = TerminalFindCache()
    var scans = 0
    func navigate(
      _ query: String, bytes: Int = 0, columns: UInt32 = 80, rows: UInt32 = 24,
      forward: Bool = true
    ) -> Int {
      cache.navigate(
        .init(query: query, receivedBytes: bytes, columns: columns, rows: rows),
        forward: forward
      ) {
        scans += 1
        return (1, 3)
      }.index
    }
    XCTAssertEqual(navigate("a"), 1)
    XCTAssertEqual(navigate("a", forward: false), 3)
    XCTAssertEqual(navigate("a"), 1)
    XCTAssertEqual(navigate("a"), 2)
    XCTAssertEqual(scans, 1)
    XCTAssertEqual(navigate("b"), 1)
    XCTAssertEqual(navigate("b", bytes: 2), 1)
    XCTAssertEqual(navigate("b", bytes: 2, columns: 90), 1)
    XCTAssertEqual(navigate("b", bytes: 2, columns: 90, rows: 30), 1)
    XCTAssertEqual(scans, 5)
    let many = TerminalFindCache.Key(query: "x", receivedBytes: 10, columns: 80, rows: 24)
    XCTAssertEqual(cache.navigate(many, forward: true) { (999, 1001) }.index, 999)
    XCTAssertEqual(
      cache.navigate(many, forward: true) {
        XCTFail("A capped count still has known positions")
        return (0, 0)
      }.index, 1000)
  }

  func testOSC7OnlyFollowsTheCurrentServerAndRejectsUnsafePaths() {
    let terminal = session()
    terminal.updateRemoteDirectory("file://EXAMPLE.invalid/var/a%20b///")
    XCTAssertEqual(terminal.remoteDirectory, "/var/a b")
    terminal.updateRemoteDirectory("file://other.invalid/var/private")
    XCTAssertNil(terminal.remoteDirectory)
    for unsafe in [
      "relative", "file://user@example.invalid/root", "file:///tmp/%00x",
      "file:///tmp/%0Ax", "https://example.invalid/",
    ] {
      terminal.updateRemoteDirectory(unsafe)
      XCTAssertNil(terminal.remoteDirectory)
    }
    terminal.updateRemoteDirectory("file:///")
    XCTAssertEqual(terminal.remoteDirectory, "/")
    terminal.updateRemoteDirectory("/tmp/work///")
    XCTAssertEqual(terminal.remoteDirectory, "/tmp/work")
  }

  func testWaitingForJumpDoesNotRetainEitherSession() async {
    var parent: TerminalSession? = session()
    var child: TerminalSession? = session()
    weak var observedParent: TerminalSession?
    weak var observedChild: TerminalSession?
    observedParent = parent
    observedChild = child
    child?.connect(authentication: .keyboardInteractive, trustedFingerprint: nil, jump: parent)
    await Task.yield()
    parent = nil
    child = nil
    await Task.yield()
    XCTAssertNil(observedChild)
    XCTAssertNil(observedParent)
  }

  func testJumpWakeWithoutTransportCannotLeaveChildConnecting() async throws {
    let parent = session()
    let child = session()
    child.connect(authentication: .keyboardInteractive, trustedFingerprint: nil, jump: parent)
    parent.consume([.stateChanged(state: .connected)])
    for _ in 0..<100 where child.isActive { try await Task.sleep(for: .milliseconds(2)) }
    XCTAssertFalse(child.isActive)
    XCTAssertEqual(child.localErrorKey, "ssh.error.jumpFailed")
    XCTAssertNil(child.jumpSession)
    XCTAssertFalse(parent.isActive)
  }

  func testInvalidStartReleasesCallbacksAndIgnoresLateEnd() {
    var invalid = session().target
    invalid.port = 0
    let terminal = TerminalSession(id: UUID(), target: invalid)
    var ended = 0
    terminal.onEnded = { _ in ended += 1 }
    terminal.onConnected = { XCTFail("invalid request connected") }
    terminal.connect(authentication: .keyboardInteractive, trustedFingerprint: nil)
    terminal.consume([.ended(reason: .user, error: nil, exitStatus: nil)])
    XCTAssertEqual(terminal.state, .failed)
    XCTAssertEqual(terminal.failure, .invalidConfiguration)
    XCTAssertNil(terminal.onConnected)
    XCTAssertNil(terminal.onEnded)
    XCTAssertEqual(ended, 1)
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

  func testFocusAvoidsUnusedTerminalsAndPreservesScrollback() {
    let files = TerminalSession(
      id: UUID(), target: session().target,
      connectionOptions: HostConnectionOptions(filesOnly: true))
    XCTAssertNil(files.focusSurface)
    let empty = session()
    weak var unused = empty.focusSurface
    XCTAssertNotNil(unused)
    empty.consume([.output(data: Data())])
    empty.close()
    XCTAssertNil(unused)
    XCTAssertNil(empty.focusSurface)
    let active = session()
    let original = active.surface
    active.consume([.output(data: Data([65])), .output(data: Data([66, 67]))])
    active.close()
    XCTAssertTrue(active.hasOutput)
    XCTAssertEqual(active.receivedBytes, 3)
    XCTAssertTrue(active.focusSurface === original)
    XCTAssertTrue(original.view.isAccessibilityEnabled())
    XCTAssertFalse(original.view.acceptsTerminalInput)
  }

  func testRepeatedSessionCloseReleasesSessionAndSurface() {
    for _ in 0..<100 {
      weak var releasedSession: TerminalSession?
      weak var releasedSurface: TerminalSurface?
      autoreleasepool {
        let terminal = session()
        releasedSession = terminal
        terminal.consume([.output(data: Data([65]))])
        releasedSurface = terminal.surface
        terminal.close()
      }
      XCTAssertNil(releasedSession)
      XCTAssertNil(releasedSurface)
    }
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

    func testHistoryRestoresDraftAndStopsBrowsingAfterEditing() {
      let terminal = session()
      terminal.consume([.stateChanged(state: .connected)])
      terminal.recordSubmittedCommand("pwd")
      terminal.recordSubmittedCommand(" ls ")
      terminal.commandDraft = "unfinished"
      XCTAssertTrue(terminal.stepCommandHistory(older: true))
      XCTAssertEqual(terminal.commandDraft, " ls ")
      XCTAssertTrue(terminal.stepCommandHistory(older: true))
      XCTAssertEqual(terminal.commandDraft, "pwd")
      XCTAssertTrue(terminal.stepCommandHistory(older: false))
      XCTAssertEqual(terminal.commandDraft, " ls ")
      XCTAssertTrue(terminal.stepCommandHistory(older: false))
      XCTAssertEqual(terminal.commandDraft, "unfinished")
      XCTAssertTrue(terminal.stepCommandHistory(older: true))
      terminal.commandDraft = "edited"
      XCTAssertFalse(terminal.stepCommandHistory(older: false))
      XCTAssertEqual(terminal.commandDraft, "edited")
      terminal.clearCommandHistory()
      XCTAssertFalse(terminal.stepCommandHistory(older: true))
      XCTAssertEqual(terminal.commandDraft, "edited")
    }

    func testCommandHistoryIsBoundedAndIsolatedByConnection() {
      let terminal = session()
      let other = session()
      terminal.consume([.stateChanged(state: .connected)])
      other.consume([.stateChanged(state: .connected)])
      for index in 0...100 { terminal.recordSubmittedCommand("echo \(index)") }
      terminal.recordSubmittedCommand("echo 1")
      terminal.recordSubmittedCommand("pwd\nls")
      XCTAssertEqual(terminal.commandHistory.count, 100)
      XCTAssertEqual(terminal.commandHistory.first, "echo 1")
      XCTAssertEqual(terminal.commandHistory.last, "echo 2")
      XCTAssertTrue(other.commandHistory.isEmpty)
      terminal.disconnect()
      terminal.recordSubmittedCommand("late")
      XCTAssertTrue(terminal.commandHistory.isEmpty)
    }

    func testSessionEndDiscardsCommandDraftAndStagedPaste() {
      let terminal = session()
      terminal.consume([.stateChanged(state: .connected)])
      terminal.commandDraft = "pwd"
      XCTAssertFalse(terminal.showsCommandBar(pinned: false))
      XCTAssertTrue(terminal.showsCommandBar(pinned: true))
      terminal.commandBarOverride = false
      XCTAssertFalse(terminal.showsCommandBar(pinned: true))
      terminal.recordSubmittedCommand("ls")
      XCTAssertEqual(terminal.commandHistory, ["ls"])
      terminal.stagedPaste = "pwd"
      XCTAssertTrue(terminal.showsCommandBar(pinned: false))
      terminal.consume([.ended(reason: .remote, error: nil, exitStatus: 0)])
      XCTAssertTrue(terminal.commandDraft.isEmpty)
      XCTAssertTrue(terminal.commandHistory.isEmpty)
      XCTAssertNil(terminal.stagedPaste)
    }

    func testRemoteSelectionDistinguishesCanonicalSpellings() {
      let names = ["\u{e9}", "e\u{301}"]
      let entries = names.map {
        RemoteFileEntry(
          name: $0, kind: .regular, size: nil, modifiedSeconds: nil,
          permissions: nil, uid: nil, gid: nil, ownerName: nil, groupName: nil)
      }
      let listing = RemoteFileListing(
        entries, filter: RemoteFileFilter(query: "", hideDotFiles: false))
      XCTAssertEqual(listing.position(of: names[1]), 1)
      XCTAssertEqual(
        listing.selection([entries[1].remoteNameID]).map(\.remoteNameID), [entries[1].remoteNameID])
      XCTAssertNotEqual(entries[0].remoteNameID, entries[1].remoteNameID)
      XCTAssertTrue(PreparedListing.unchanged(entries, entries))
      XCTAssertFalse(PreparedListing.unchanged([entries[0]], [entries[1]]))
      var modified = entries[0]
      modified.size = 42
      XCTAssertFalse(PreparedListing.unchanged([entries[0]], [modified]))
    }
  #endif
}
