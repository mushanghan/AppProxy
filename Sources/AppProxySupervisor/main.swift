import AppProxyKit
import Foundation

/// An unprivileged, per-run child supervisor. This is NOT a TUN/root helper.
/// Owns only its child Process. A parent crash/kill causes getppid() to change.
final class StopRequest: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  func request() {
    lock.lock()
    value = true
    lock.unlock()
  }
  var requested: Bool {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
}
@main struct Supervisor {
  static func main() async {
    guard geteuid() != 0 else { exit(77) }
    if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--recover-system-proxy" {
      do {
        let record = try SystemProxyJournal().load()
        guard let record else { exit(0) }
        if SystemProxyJournal.ownerIsAlive(record) { exit(75) }
        let preferences = try MacProxyPreferences()
        _ = try SystemProxySession(preferences: preferences).restore()
        do {
          let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "AppProxy-" + record.runID)
          try await OwnedCoreProcess.stop(directory: directory)
          if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
          }
        }
        exit(0)
      } catch { exit(70) }
    }
    if CommandLine.arguments.count == 4,
      ["--system-proxy", "--system-proxy-test"].contains(CommandLine.arguments[3])
    {
      await SystemProxySupervisor.run(
        corePath: CommandLine.arguments[1], runPath: CommandLine.arguments[2],
        testOnly: CommandLine.arguments[3] == "--system-proxy-test")
      return
    }
    let parent = getppid()
    let applicationListener = CommandLine.arguments.count == 4 && CommandLine.arguments[3] == "--application-listener"
    guard parent > 1, CommandLine.arguments.count == 3 || applicationListener else { exit(64) }
    let coreURL = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    let directory = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
    let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    let canonical = directory.resolvingSymlinksInPath()
    guard canonical.deletingLastPathComponent() == temporary,
      canonical.lastPathComponent.hasPrefix("AppProxy-"),
      UUID(uuidString: String(canonical.lastPathComponent.dropFirst("AppProxy-".count))) != nil,
      directory.path == canonical.path
        || directory.path
          == FileManager.default.temporaryDirectory.appendingPathComponent(
            canonical.lastPathComponent
          ).path
    else { exit(64) }
    let request = StopRequest()
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let signals = [SIGTERM, SIGINT].map { signum in
      let source = DispatchSource.makeSignalSource(signal: signum, queue: .global(qos: .utility))
      source.setEventHandler { request.request() }
      source.resume()
      return source
    }
    defer { for signal in signals { signal.cancel() } }
    do {
      _ = try await CoreVerifier.verify(coreURL)
      if applicationListener {
        try await ApplicationListenerSupervisor.run(coreURL: coreURL, directory: directory, parent: parent, request: request)
        return
      }
      let configURL = directory.appendingPathComponent("config.json")
      let config = try JSONDecoder().decode(
        [String: JSONValue].self, from: Data(contentsOf: configURL))
      guard config["tun"]?.object?["enable"] == .bool(false),
        config["dns"]?.object?["enable"] == .bool(false),
        ["port", "mixed-port", "socks-port", "redir-port", "tproxy-port"].allSatisfy({
          config[$0] == .number(0)
        }),
        config["external-controller"]?.string?.hasPrefix("127.0.0.1:") == true,
        config["listeners"] == nil, config["external-ui"] == nil, config["proxy-providers"] == nil,
        config["rule-providers"] == nil
      else { exit(65) }
      guard getppid() == parent, !request.requested else {
        try? FileManager.default.removeItem(at: directory)
        return
      }
      let child = Process()
      child.executableURL = coreURL
      child.arguments = ["-d", directory.path, "-f", configURL.path]
      child.currentDirectoryURL = directory
      child.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
      child.standardInput = FileHandle.nullDevice
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.nullDevice
      try child.run()
      while child.isRunning && getppid() == parent && !request.requested {
        try? await Task.sleep(for: .milliseconds(250))
      }
      let intentional = request.requested || getppid() != parent
      if child.isRunning {
        child.terminate()
        for _ in 0..<40 where child.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        if child.isRunning { kill(child.processIdentifier, SIGKILL) }
      }
      try FileManager.default.removeItem(at: directory)
      if !intentional { exit(child.terminationStatus == 0 ? 1 : child.terminationStatus) }
    } catch {
      try? FileManager.default.removeItem(at: directory)
      exit(70)
    }
  }
}
