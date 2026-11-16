import AppProxyKit
import CPlatform
import Foundation

/// Never accesses SystemConfiguration/Authorization. Retains only this loopback listener
/// while the launched app runs, including when its GUI owner crashes or quits.
enum ApplicationListenerSupervisor {
  static func run(coreURL: URL, directory: URL, parent: Int32, request: StopRequest) async throws {
    let configURL = directory.appendingPathComponent("config.json")
    let config = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: configURL))
    try ApplicationLaunchSession.validateListener(config)
    var session = try ApplicationLaunchSession.read(in: directory)
    session.supervisorPID = getpid()
    session.supervisorStart = ap_process_start_token(getpid())
    session.supervisorPath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    try session.write(in: directory)
    var everRunning = false
    let deadline = ContinuousClock.now.advanced(by: .seconds(60))
    var restarts = 0
    defer { try? FileManager.default.removeItem(at: directory) }
    while true {
      let child = Process()
      child.executableURL = coreURL
      child.arguments = ["-d", directory.path, "-f", configURL.path]
      child.currentDirectoryURL = directory
      child.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
      child.standardInput = FileHandle.nullDevice
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.nullDevice
      try child.run()
      defer { if child.isRunning { child.terminate() } }
      try OwnedCoreProcess.record(pid: child.processIdentifier, executable: coreURL, directory: directory)
      var finishing = false
      while child.isRunning {
        let targetAlive = ApplicationLaunchSession.hasProcesses(session.executablePaths)
        everRunning = everRunning || targetAlive
        // Give a fresh launch time to appear. Once observed, wait for its signed workers too.
        if !targetAlive && (everRunning || request.requested
          || (getppid() != parent && ContinuousClock.now >= deadline)) {
          finishing = true
          break
        }
        try? await Task.sleep(for: .milliseconds(500))
      }
      if child.isRunning {
        child.terminate()
        for _ in 0..<40 where child.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        for _ in 0..<20 where child.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
      }
      if finishing { return }
      // A core crash cannot strand system settings (none were changed). Retry the same
      // private port, then report failure instead of silently redirecting traffic elsewhere.
      restarts += 1
      guard restarts <= 3 else { throw AppProxyError("专用代理核心反复退出。请退出目标应用后重试。") }
      try? await Task.sleep(for: .seconds(1))
    }
  }
}
