import AppKit

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
  var prepareForTermination: (@MainActor () async -> Bool)?
  var reopenMainWindow: (@MainActor () -> Void)?
  var replyToTermination: @MainActor (NSApplication, Bool) -> Void = { application, allowed in
    application.reply(toApplicationShouldTerminate: allowed)
  }
  private var waitingForTermination = false

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !waitingForTermination else { return .terminateLater }
    guard let prepareForTermination else { return .terminateNow }
    waitingForTermination = true
    Task { @MainActor in
      let allowed = await prepareForTermination()
      waitingForTermination = false
      if !allowed { reopenMainWindow?() }
      replyToTermination(sender, allowed)
    }
    return .terminateLater
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    guard let reopenMainWindow else { return true }
    reopenMainWindow()
    return false
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }
}
