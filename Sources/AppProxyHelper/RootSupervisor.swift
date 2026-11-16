import AppProxyKit
import Darwin
import Foundation

final class StopFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var flag = false
  func set() {
    lock.lock()
    flag = true
    lock.unlock()
  }
  var value: Bool {
    lock.lock()
    defer { lock.unlock() }
    return flag
  }
}
enum RootSupervisor {
  static func run(id: String) async throws {
    let parent = getppid()
    guard parent > 1 else { throw AppProxyError("监护进程缺少服务父进程。") }
    let directory = try RootStorage.run(id)
    try RootStorage.secureDirectory(directory)
    let configURL = directory.appendingPathComponent("config.json")
    let config = try JSONDecoder().decode(
      [String: JSONValue].self, from: Data(contentsOf: configURL))
    guard config["tun"]?.object?["enable"] == .bool(true),
      config["dns"]?.object?["enable"] == .bool(false),
      config["external-controller"]?.string?.hasPrefix("127.0.0.1:") == true,
      ["mixed-port", "port", "socks-port", "redir-port", "tproxy-port"].allSatisfy({
        config[$0] == .number(0)
      })
    else {
      throw AppProxyError("监护进程拒绝不符合固定运行模式的配置。")
    }
    _ = try await CoreVerifier.verify(RootStorage.core)
    let stop = StopFlag()
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let signals = [SIGTERM, SIGINT].map { number in
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .utility))
      source.setEventHandler { stop.set() }
      source.resume()
      return source
    }
    defer { for source in signals { source.cancel() } }
    guard getppid() == parent, !stop.value else {
      try await RootStorage.clean(directory)
      return
    }
    let child = Process()
    child.executableURL = RootStorage.core
    child.arguments = ["-d", directory.path, "-f", configURL.path]
    child.currentDirectoryURL = directory
    child.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    try child.run()
    do { try RootStorage.record(child.processIdentifier, in: directory) } catch {
      if child.isRunning { child.terminate() }
      for _ in 0..<40 where child.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
      throw error
    }
    while child.isRunning, getppid() == parent, !stop.value {
      try? await Task.sleep(for: .milliseconds(250))
    }
    if child.isRunning { child.terminate() }
    for _ in 0..<40 where child.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
    if child.isRunning { kill(child.processIdentifier, SIGKILL) }
    try await RootStorage.clean(directory)
  }
}
