import Foundation
import XCTest

@testable import ConnDockKit

#if os(macOS)
  import AppKit
  import SwiftUI
#endif

@MainActor
final class TerminalSplitTests: XCTestCase {
  private func workspace() throws -> WorkspaceState {
    let defaults = try XCTUnwrap(UserDefaults(suiteName: "ConnDock.Split.\(UUID().uuidString)"))
    let library = try HostLibrary(memoryOnly: true, cleanupDefaults: defaults)
    return WorkspaceState(library: library, trustDefaults: defaults)
  }

  func testSplitCreatesIndependentEmptyTabAndSelectingEitherKeepsBothVisible() throws {
    let workspace = try workspace()
    let first = workspace.selection
    workspace.splitSelected(axis: .horizontal)
    let second = workspace.selection
    XCTAssertNotEqual(first, second)
    XCTAssertEqual(workspace.visibleTerminalTabs.map(\.id), [first, second])
    XCTAssertEqual(workspace.selectedSplit?.axis, .horizontal)
    workspace.selection = first
    XCTAssertEqual(workspace.visibleTerminalTabs.map(\.id), [first, second])
    XCTAssertNil(workspace.session(for: first))
    XCTAssertNil(workspace.session(for: second))
    workspace.splitSelected(axis: .vertical)
    XCTAssertEqual(workspace.tabs.count, 2, "Changing direction must not create another session")
    XCTAssertEqual(workspace.selectedSplit?.axis, .vertical)
  }

  func testJoiningPreservesTabsAndClosingOnePaneSelectsCompanion() throws {
    let workspace = try workspace()
    let first = workspace.selection
    workspace.splitSelected(axis: .horizontal)
    let second = workspace.selection
    workspace.joinSelectedSplit()
    XCTAssertEqual(workspace.tabs.count, 2)
    XCTAssertEqual(workspace.visibleTerminalTabs.map(\.id), [second])
    workspace.splitSelected(with: first, axis: .vertical)
    workspace.addTerminal()
    let unrelated = workspace.selection
    workspace.selection = second
    workspace.closeTab(second)
    XCTAssertEqual(workspace.selection, first)
    XCTAssertNil(workspace.selectedSplit)
    XCTAssertTrue(workspace.tabs.contains { $0.id == unrelated })
    workspace.closeTab(first)
    workspace.closeTab(unrelated)
    XCTAssertEqual(workspace.tabs.count, 1)
    XCTAssertTrue(workspace.tabs[0].isWelcome)
  }

  func testRegroupingNeverDisplaysSameTabTwiceOrClosesOtherTabs() throws {
    let workspace = try workspace()
    let first = workspace.selection
    workspace.splitSelected(axis: .horizontal)
    let second = workspace.selection
    workspace.addTerminal()
    let third = workspace.selection
    workspace.splitSelected(with: second, axis: .vertical)
    XCTAssertEqual(workspace.visibleTerminalTabs.map(\.id), [third, second])
    XCTAssertEqual(workspace.tabs.count, 3)
    workspace.selection = first
    XCTAssertNil(workspace.selectedSplit)
    workspace.splitSelected(with: first, axis: .horizontal)
    workspace.splitSelected(with: UUID(), axis: .horizontal)
    XCTAssertEqual(workspace.visibleTerminalTabs.map(\.id), [first])
    workspace.selection = second
    workspace.closeTab(third)
    XCTAssertEqual(workspace.selection, second)
    XCTAssertNil(workspace.selectedSplit)
  }

  func testSplitReusesLiveSessionAndFocusSelectsExactTarget() throws {
    let workspace = try workspace()
    let first = workspace.selection
    workspace.connect(
      target: ConnectionTarget(
        displayName: "Test", host: "example.invalid", port: 22, username: "test",
        usesPrivateKey: false), authentication: .password(password: ""))
    let session = try XCTUnwrap(workspace.selectedSession)
    session.close()
    workspace.splitSelected(axis: .horizontal)
    let second = workspace.selection
    XCTAssertTrue(workspace.session(for: first) === session)
    session.onFocus?()
    XCTAssertEqual(workspace.selection, first)
    workspace.joinSelectedSplit()
    XCTAssertTrue(workspace.selectedSession === session)
    XCTAssertTrue(workspace.tabs.contains { $0.id == second })
    workspace.closeTab(first)
    session.onFocus?()
    XCTAssertNotEqual(workspace.selection, first, "Late focus must not revive a closed tab")
  }

  func testTerminalProtocolReplyCannotChangeSelectedPane() throws {
    let workspace = try workspace()
    workspace.connect(
      target: ConnectionTarget(
        displayName: "Test", host: "example.invalid", port: 22, username: "test",
        usesPrivateKey: false), authentication: .password(password: ""))
    let session = try XCTUnwrap(workspace.selectedSession)
    session.close()
    workspace.splitSelected(axis: .horizontal)
    let focused = workspace.selection
    let surface = session.surface
    // SwiftTerm uses the send delegate for automatic replies to DSR/DA queries too.
    surface.send(source: surface.view, data: [27, 91, 49, 59, 49, 82][...])
    XCTAssertEqual(workspace.selection, focused)
  }

  #if os(macOS)
    func testMonitorOverviewIsUniqueAndPreservesSplitAndFocusedPane() throws {
      let workspace = try workspace()
      let first = workspace.selection
      workspace.splitSelected(axis: .horizontal)
      let second = workspace.selection
      workspace.selection = first
      let split = try XCTUnwrap(workspace.selectedSplit)
      workspace.showMonitorOverview()
      let overview = workspace.selection
      workspace.showMonitorOverview()
      XCTAssertEqual(workspace.selection, overview)
      XCTAssertTrue(workspace.selectedTab?.isMonitor == true)
      XCTAssertTrue(workspace.connectedTabs.isEmpty)
      XCTAssertTrue(workspace.visibleTerminalTabs.isEmpty)
      workspace.focusTerminal(second)
      XCTAssertEqual(workspace.selection, overview)
      workspace.splitSelected(axis: .vertical)
      workspace.splitSelected(with: first, axis: .horizontal)
      XCTAssertEqual(workspace.tabs.count, 3)
      XCTAssertEqual(workspace.terminalSplits, [split])
      workspace.closeTab(overview)
      XCTAssertEqual(workspace.selection, first)
      XCTAssertEqual(workspace.visibleTerminalTabs.map(\.id), [first, second])
      XCTAssertEqual(workspace.selectedSplit, split)
    }

    func testConnectionFromOverviewAndStartPageHaveIndependentTabs() throws {
      let workspace = try workspace()
      let initial = workspace.selection
      workspace.showMonitorOverview()
      let overview = workspace.selection
      workspace.closeTab(initial)
      workspace.connect(
        target: ConnectionTarget(
          displayName: "Test", host: "example.invalid", port: 22, username: "test",
          usesPrivateKey: false), authentication: .password(password: ""))
      let terminal = workspace.selection
      let session = try XCTUnwrap(workspace.selectedSession)
      defer { session.close() }
      XCTAssertNotEqual(overview, terminal)
      XCTAssertNil(workspace.session(for: overview))
      workspace.splitSelected(with: overview, axis: .vertical)
      XCTAssertNil(workspace.selectedSplit)
      workspace.showStart()
      let start = workspace.selection
      workspace.showStart()
      XCTAssertEqual(workspace.selection, start)
      XCTAssertTrue(workspace.selectedTab?.isWelcome == true)
      XCTAssertEqual(workspace.tabs.count, 3)
      XCTAssertTrue(workspace.session(for: terminal) === session)
    }

    func testDuplicateUnsavedSessionPrefillsNewTabAndRejectsStaleIdentity() async throws {
      let workspace = try workspace()
      let target = ConnectionTarget(
        displayName: "Fixture", host: "example.invalid", port: 2222, username: "test",
        usesPrivateKey: false)
      workspace.connect(target: target, authentication: .password(password: ""))
      let session = try XCTUnwrap(workspace.selectedSession)
      defer { session.close() }
      await workspace.duplicateSession(workspace.selection, sessionID: UUID())
      XCTAssertFalse(workspace.showNewHost)
      await workspace.duplicateSession(workspace.selection, sessionID: session.id)
      XCTAssertTrue(workspace.showNewHost)
      XCTAssertEqual(workspace.reconnectTarget, target)
      XCTAssertTrue(workspace.editorOpensNewTab)
      XCTAssertEqual(workspace.tabs.count, 1)
      workspace.finishHostEditing()
      XCTAssertFalse(workspace.editorOpensNewTab)
    }

    func testZoomKeepsSplitAndSwitchingPanesRestoresBoth() throws {
      let workspace = try workspace()
      let first = workspace.selection
      workspace.splitSelected(axis: .vertical)
      let split = try XCTUnwrap(workspace.selectedSplit)
      workspace.togglePaneZoom(first)
      XCTAssertTrue(workspace.isPaneZoomed)
      XCTAssertEqual(workspace.visibleTerminalTabs.map(\.id), [first])
      workspace.togglePaneZoom(first)
      XCTAssertEqual(workspace.visibleTerminalTabs.count, 2)
      workspace.togglePaneZoom(split.second)
      workspace.focusOtherPane()
      XCTAssertFalse(workspace.isPaneZoomed)
      XCTAssertEqual(workspace.selectedSplit, split)
      XCTAssertEqual(workspace.selection, first)
    }

    func testBulkCloseRechecksSnapshotAndSkipsPinnedTabs() throws {
      let workspace = try workspace()
      let start = workspace.selection
      workspace.togglePin(start)
      workspace.addTerminal()
      let anchor = workspace.selection
      workspace.addTerminal()
      let right = workspace.selection
      workspace.addTerminal()
      let last = workspace.selection
      workspace.requestBulkClose(relativeTo: anchor, rightOnly: true)
      let cancelled = try XCTUnwrap(workspace.pendingBulkClose)
      XCTAssertEqual(cancelled.entries.map(\.id), [right, last])
      workspace.pendingBulkClose = nil
      workspace.confirmBulkClose(cancelled)
      XCTAssertEqual(workspace.tabs.count, 4)
      workspace.requestBulkClose(relativeTo: anchor, rightOnly: false)
      let changed = try XCTUnwrap(workspace.pendingBulkClose)
      workspace.togglePin(last)
      workspace.confirmBulkClose(changed)
      XCTAssertEqual(workspace.tabs.count, 4)
      XCTAssertEqual(workspace.operationErrorKey, "terminal.tab.closeChanged")
      workspace.operationErrorKey = nil
      workspace.selection = right
      workspace.requestBulkClose(relativeTo: anchor, rightOnly: false)
      let confirmed = try XCTUnwrap(workspace.pendingBulkClose)
      XCTAssertEqual(confirmed.entries.map(\.id), [right])
      workspace.confirmBulkClose(confirmed)
      XCTAssertEqual(workspace.tabs.map(\.id), [start, last, anchor])
      XCTAssertEqual(workspace.selection, anchor)
    }

    func testTabStripKeepsNaturalShortRowsAndClampsLongRows() {
      XCTAssertNil(TabStripLayout.edge(at: 20, width: 0))
      XCTAssertNil(TabStripLayout.edge(at: -1, width: 300))
      XCTAssertNil(TabStripLayout.edge(at: 150, width: 300))
      XCTAssertEqual(TabStripLayout.edge(at: 20, width: 300), .leading)
      XCTAssertEqual(TabStripLayout.edge(at: 285, width: 300), .trailing)
      XCTAssertNil(TabStripLayout.itemWidth(viewport: 640, count: 3))
      XCTAssertNil(TabStripLayout.itemWidth(viewport: 0, count: 5))
      XCTAssertEqual(TabStripLayout.itemWidth(viewport: 1500, count: 4), 164)
      XCTAssertEqual(TabStripLayout.itemWidth(viewport: 645, count: 5), 117)
      XCTAssertEqual(TabStripLayout.itemWidth(viewport: 500, count: 18), 104)
    }

    func testPreviewAndDropUseSameOrderWithoutChangingSplitOrFocus() throws {
      let workspace = try workspace()
      let first = workspace.selection
      workspace.splitSelected(axis: .horizontal)
      let second = workspace.selection
      workspace.addTerminal()
      let third = workspace.selection
      workspace.selection = second
      let original = workspace.tabs
      let split = workspace.visibleTerminalTabs
      let revision = workspace.selectionRevision
      let preview = try XCTUnwrap(workspace.tabOrder(moving: first, to: third))
      XCTAssertEqual(preview.map(\.id), [second, third, first])
      XCTAssertEqual(workspace.tabs, original)
      XCTAssertTrue(workspace.moveTab(first, to: third))
      XCTAssertEqual(workspace.tabs, preview)
      XCTAssertTrue(workspace.moveTab(first, to: second))
      XCTAssertEqual(workspace.tabs, original)
      XCTAssertEqual(workspace.visibleTerminalTabs, split)
      XCTAssertEqual(workspace.selection, second)
      XCTAssertEqual(workspace.selectionRevision, revision)
    }

    func testTabPreviewHonorsPinBoundaryAndRejectsStaleTargets() throws {
      let workspace = try workspace()
      for _ in 0..<3 { workspace.addTerminal() }
      let ids = workspace.tabs.map(\.id)
      workspace.togglePin(ids[0])
      workspace.togglePin(ids[1])
      XCTAssertTrue(workspace.moveTab(ids[0], to: ids[3]))
      XCTAssertTrue(workspace.moveTab(ids[3], to: ids[1]))
      XCTAssertEqual(workspace.tabs.map(\.id), [ids[1], ids[0], ids[3], ids[2]])
      XCTAssertEqual(workspace.tabs.map(\.isPinned), [true, true, false, false])
      XCTAssertNil(workspace.tabOrder(moving: ids[0], to: ids[2]))
      XCTAssertFalse(workspace.moveTab(ids[3], to: ids[3]))
      workspace.closeTab(ids[2])
      XCTAssertFalse(workspace.moveTab(ids[1], to: ids[2]))
      XCTAssertFalse(workspace.moveTab(ids[2], to: ids[1]))
    }

    func testTabHitTestingUsesOriginalMidpointsForUnequalWidths() throws {
      let workspace = try workspace()
      workspace.addTerminal()
      workspace.addTerminal()
      let tabs = workspace.tabs
      let layout = TabDragLayout(
        source: tabs[1].id,
        frames: [
          tabs[0].id: CGRect(x: 0, y: 0, width: 60, height: 28),
          tabs[1].id: CGRect(x: 63, y: 0, width: 120, height: 28),
          tabs[2].id: CGRect(x: 186, y: 0, width: 180, height: 28),
        ])
      XCTAssertEqual(layout.nextSlot(at: .leading, visible: 14...290, in: tabs), 0)
      XCTAssertEqual(layout.nextSlot(at: .trailing, visible: 14...290, in: tabs), 2)
      XCTAssertEqual(layout.nextSlot(at: .leading, visible: 136...365, in: tabs), 1)
      XCTAssertNil(layout.nextSlot(at: .trailing, visible: 0...366, in: tabs))
      XCTAssertNil(layout.destination(at: 31, in: tabs))
      XCTAssertEqual(layout.destination(at: 30, in: tabs), tabs[0].id)
      XCTAssertNil(layout.destination(at: 275, in: tabs))
      XCTAssertEqual(layout.destination(at: 276, in: tabs), tabs[2].id)
      XCTAssertNil(layout.destination(at: 300, in: [tabs[2]]))
    }

    func testFocusRequestedBeforeAttachmentIsRestoredOnlyForTheCurrentPane() throws {
      for changeSelection in [false, true] {
        let workspace = try workspace()
        let tab = workspace.selection
        workspace.connect(
          target: ConnectionTarget(
            displayName: "Test", host: "example.invalid", port: 22, username: "test",
            usesPrivateKey: false), authentication: .password(password: ""))
        let session = try XCTUnwrap(workspace.selectedSession)
        session.close()
        let window = NSWindow(
          contentRect: NSRect(x: 80, y: 80, width: 640, height: 400),
          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        window.contentView?.addSubview(field)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(field))
        let view = session.surface.view
        workspace.activateTerminal(tab)
        if changeSelection { workspace.addTerminal() }
        window.contentView?.addSubview(view)
        XCTAssertEqual(window.firstResponder === view, !changeSelection)
      }
    }

    func testNativeFocusSurvivesDirectionChangeAndJoining() async throws {
      let workspace = try workspace()
      let first = workspace.selection
      workspace.connect(
        target: ConnectionTarget(
          displayName: "Test", host: "example.invalid", port: 22, username: "test",
          usesPrivateKey: false), authentication: .password(password: ""))
      let session = try XCTUnwrap(workspace.selectedSession)
      // A disconnected tab only mounts its native terminal when it has scrollback.
      session.consume([.output(data: Data([65]))])
      session.close()
      workspace.splitSelected(axis: .horizontal)
      workspace.selection = first
      let preferences = AppPreferences(
        defaults: try XCTUnwrap(UserDefaults(suiteName: "ConnDock.SplitFocus.\(UUID())")))
      let window = NSWindow(
        contentRect: NSRect(x: 80, y: 80, width: 640, height: 400),
        styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(
        rootView: TerminalWorkspace(showTabs: false).environment(preferences).environment(workspace)
      )
      window.makeKeyAndOrderFront(nil)
      defer { window.close() }
      let view = session.surface.view
      func waitForFocus() async throws -> Bool {
        for _ in 0..<60 {
          if window.firstResponder === view && view.window === window { return true }
          try await Task.sleep(for: .milliseconds(20))
        }
        return false
      }
      let initial = try await waitForFocus()
      XCTAssertTrue(initial)
      workspace.splitSelected(axis: .vertical)
      try await Task.sleep(for: .milliseconds(100))
      let afterDirection = try await waitForFocus()
      XCTAssertTrue(
        afterDirection, "Changing layout must restore the selected native input surface")
      workspace.joinSelectedSplit()
      try await Task.sleep(for: .milliseconds(100))
      let afterJoin = try await waitForFocus()
      XCTAssertTrue(afterJoin, "Joining must restore the selected native input surface")
    }
  #endif
}
