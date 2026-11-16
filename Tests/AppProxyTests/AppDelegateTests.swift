import AppKit
import XCTest
@testable import AppProxy

@MainActor final class AppDelegateTests: XCTestCase {
  func testQuitWaitsForCleanupAndCoalescesRepeatedRequests() async throws {
    let delegate = AppDelegate()
    var preparations = 0
    var replies: [Bool] = []
    delegate.prepareForTermination = {
      preparations += 1
      try? await Task.sleep(for: .milliseconds(30))
      return true
    }
    delegate.replyToTermination = { _, allowed in replies.append(allowed) }
    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
    for _ in 0..<100 where replies.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(preparations, 1)
    XCTAssertEqual(replies, [true])
  }

  func testFailedCleanupReopensWindowAndCancelsQuit() async throws {
    let delegate = AppDelegate()
    var reopened = false
    var replies: [Bool] = []
    delegate.prepareForTermination = { false }
    delegate.reopenMainWindow = { reopened = true }
    delegate.replyToTermination = { _, allowed in replies.append(allowed) }
    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
    for _ in 0..<100 where replies.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(replies, [false])
    XCTAssertTrue(reopened)
  }

  func testDockReopenAndWindowCloseUseDesktopApplicationBehavior() {
    let delegate = AppDelegate()
    var reopenCount = 0
    delegate.reopenMainWindow = { reopenCount += 1 }
    XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false))
    XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true))
    XCTAssertEqual(reopenCount, 2)
    XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
  }
}
