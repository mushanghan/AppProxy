// This UI fixture uses the production delegate and its own receipt file.
import AppKit
import SwiftUI

@main struct DockFixture: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @StateObject private var supervisor = FixtureSupervisor()
  var body: some Scene {
    Window("AppProxy Dock Check", id: "settings") {
      FixtureWindow(delegate: delegate, supervisor: supervisor)
    }.defaultSize(width: 480, height: 260)
  }
}

@MainActor private final class FixtureSupervisor: ObservableObject {
  private var process: Process?
  func start() {
    guard process == nil else { return }
    let file = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("run-spec.json")
    guard let data = try? Data(contentsOf: file),
      let spec = try? JSONDecoder().decode([String: String].self, from: data),
      let executable = spec["supervisor"], let core = spec["core"], let directory = spec["directory"]
    else { return }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: executable)
    child.arguments = [core, directory, "--application-listener"]
    child.environment = ["HOME": directory, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    do { try child.run(); process = child } catch { process = nil }
  }
}

private struct FixtureWindow: View {
  let delegate: AppDelegate
  let supervisor: FixtureSupervisor
  @Environment(\.openWindow) private var openWindow
  private func record(_ event: String) {
    let receipt = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("receipt.txt")
    var text = (try? String(contentsOf: receipt, encoding: .utf8)) ?? ""
    text += event + "\n"
    try? text.write(to: receipt, atomically: true, encoding: .utf8)
  }
  var body: some View {
    VStack(spacing: 16) {
      Image(systemName: "point.topleft.down.curvedto.point.bottomright.up").font(.largeTitle)
      Text("AppProxy Dock Check").font(.title2)
      Text("Dock · Reopen · Quit").foregroundStyle(.secondary)
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
      .onAppear {
        supervisor.start()
        record("window-opened")
        record("activation-policy=\(NSApplication.shared.activationPolicy().rawValue)")
        delegate.prepareForTermination = {
          record("quit-cleanup-started")
          try? await Task.sleep(for: .milliseconds(100))
          record("quit-cleanup-finished")
          return true
        }
        delegate.reopenMainWindow = {
          record("dock-reopen")
          openWindow(id: "settings")
          NSApplication.shared.activate(ignoringOtherApps: true)
        }
      }
  }
}
