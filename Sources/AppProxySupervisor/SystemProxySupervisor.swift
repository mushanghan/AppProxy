import AppProxyKit
import Foundation
import SystemConfiguration

enum SystemProxySupervisor {
  private static func settingsAreOurs(port: Int) -> Bool {
    let current = SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]
    return ["HTTP", "HTTPS", "SOCKS"].allSatisfy { prefix in
      (current[prefix + "Proxy"] as? String) == "127.0.0.1"
        && (current[prefix + "Port"] as? NSNumber)?.intValue == port
        && (current[prefix + "Enable"] as? NSNumber)?.boolValue == true
    } && (current["ProxyAutoConfigEnable"] as? NSNumber)?.boolValue != true
      && (current["ProxyAutoDiscoveryEnable"] as? NSNumber)?.boolValue != true
  }
  static func run(corePath: String, runPath: String, testOnly: Bool = false) async {
    let parent = getppid()
    let core = URL(fileURLWithPath: corePath).standardizedFileURL
    let directory = URL(fileURLWithPath: runPath).standardizedFileURL.resolvingSymlinksInPath()
    let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    guard parent > 1, directory.deletingLastPathComponent() == temporary,
      directory.lastPathComponent.hasPrefix("AppProxy-"),
      UUID(uuidString: String(directory.lastPathComponent.dropFirst("AppProxy-".count))) != nil
    else { exit(64) }
    let statusURL = directory.appendingPathComponent("system-proxy-status.json")
    func status(_ state: String, _ message: String? = nil) {
      if let data = try? JSONEncoder().encode(ProxySessionStatus(state, message: message)) {
        try? PrivateFiles.write(data, to: statusURL)
      }
    }
    let stop = StopRequest()
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let signals = [SIGTERM, SIGINT].map { number in
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .utility))
      source.setEventHandler { stop.request() }
      source.resume()
      return source
    }
    defer { for source in signals { source.cancel() } }
    let child = Process()
    var client: ControllerClient?
    var proxySession: SystemProxySession?
    var startFailure: String?
    var modified = false
    do {
      var externalAuthorization = Data()
      while externalAuthorization.count < NetworkAuthorization.externalFormByteCount {
        guard
          let part = try FileHandle.standardInput.read(
            upToCount: NetworkAuthorization.externalFormByteCount - externalAuthorization.count),
          !part.isEmpty
        else {
          throw AppProxyError("网络授权私有管道已关闭。")
        }
        externalAuthorization.append(part)
      }
      _ = try await CoreVerifier.verify(core)
      let file = directory.appendingPathComponent("config.json")
      let config = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: file))
      guard config["tun"]?.object?["enable"] == .bool(false),
        config["dns"]?.object?["enable"] == .bool(false),
        config["bind-address"] == .string("127.0.0.1"), config["allow-lan"] == .bool(false),
        case .number(let mixed) = config["mixed-port"], mixed.rounded() == mixed,
        (1025...65535).contains(mixed),
        ["port", "socks-port", "redir-port", "tproxy-port"].allSatisfy({ config[$0] == .number(0) }
        ),
        let address = config["external-controller"]?.string, address.hasPrefix("127.0.0.1:"),
        let port = Int(address.dropFirst("127.0.0.1:".count)), (1025...65535).contains(port),
        let secret = config["secret"]?.string, secret.count >= 32,
        config["listeners"] == nil, config["external-ui"] == nil,
        config["proxy-providers"] == nil, config["rule-providers"] == nil
      else { throw AppProxyError("系统代理核心配置未通过固定模式检查。") }
      guard !stop.requested, getppid() == parent else { throw AppProxyError("开启已取消。") }
      child.executableURL = core
      child.arguments = ["-d", directory.path, "-f", file.path]
      child.currentDirectoryURL = directory
      child.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
      child.standardInput = FileHandle.nullDevice
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.nullDevice
      try child.run()
      try OwnedCoreProcess.record(
        pid: child.processIdentifier, executable: core, directory: directory)
      let api = ControllerClient(port: port, secret: secret)
      client = api
      var ready = false
      for _ in 0..<40 {
        guard child.isRunning, !stop.requested, getppid() == parent else {
          throw AppProxyError("核心启动失败或已取消。")
        }
        if (try? await api.version().version) == CoreVerifier.version {
          ready = true
          break
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      guard ready else { throw AppProxyError("核心 API 就绪检查失败。") }
      status("testing", "正在验证所选节点；系统代理尚未切换。")
      do { _ = try await api.delay(ConfigurationBuilder.proxyGroup) } catch {
        throw AppProxyError("所选节点 HTTPS 测试失败；原系统代理未改动。请先选择可用节点。")
      }
      guard child.isRunning, !stop.requested, getppid() == parent else {
        throw AppProxyError("开启已取消。")
      }
      status("authorizing", "正在等待 macOS 网络设置授权。")
      let preferences = try MacProxyPreferences(externalAuthorization: externalAuthorization)
      let session = SystemProxySession(preferences: preferences)
      proxySession = session
      do {
        try session.install(
          port: Int(mixed), runID: String(directory.lastPathComponent.dropFirst("AppProxy-".count))
        ) {
          child.isRunning && !stop.requested && getppid() == parent
            && !ProxyStartCancellation.requested(in: directory)
        }
        modified = true
      } catch {
        // A failed commit may still leave our durable backup. Never restore another live session.
        modified = (try? SystemProxyJournal().load()?.ownerPID) == getpid()
        throw error
      }
      var effective = false
      for _ in 0..<30 {
        if settingsAreOurs(port: Int(mixed)) {
          effective = true
          break
        }
        guard child.isRunning, !stop.requested, getppid() == parent else {
          throw AppProxyError("开启已取消。")
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      guard effective else { throw AppProxyError("系统代理未按预期生效，正在恢复原配置。") }
      status("ready")
      let deadline = testOnly ? ContinuousClock.now.advanced(by: .seconds(30)) : nil
      var ownershipCheck = ContinuousClock.now.advanced(by: .seconds(3))
      while child.isRunning, !stop.requested, getppid() == parent {
        if let deadline, ContinuousClock.now >= deadline { break }
        if ContinuousClock.now >= ownershipCheck {
          guard settingsAreOurs(port: Int(mixed)) else {
            startFailure = "系统代理被其他程序或网络位置更改；已保留对方设置并结束本次会话。"
            break
          }
          ownershipCheck = .now.advanced(by: .seconds(3))
        }
        try await Task.sleep(for: .milliseconds(250))
      }
      if !child.isRunning { startFailure = "核心意外退出；已请求恢复原系统代理。" }
    } catch {
      startFailure = (error as? AppProxyError)?.message ?? "系统代理启动失败；敏感详情未输出。"
    }
    // Restore BEFORE closing the last live listener. If preferences are busy, keep it alive and retry.
    var restoration: ProxyRestoreResult?
    if modified, let proxySession {
      while true {
        do {
          restoration = try proxySession.restore(allowLiveOwner: true)
          break
        } catch {
          status("recovering", "原系统代理暂未恢复，核心会尽可能保留并每 5 秒重试；请检查网络设置。")
          try? await Task.sleep(for: .seconds(5))
        }
      }
    }
    await client?.invalidate()
    if child.isRunning {
      child.terminate()
      for _ in 0..<40 where child.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
    }
    let external = (restoration?.externallyChanged ?? 0) > 0
    status(
      startFailure == nil ? "restored" : "failed",
      startFailure ?? (external ? "其他软件修改过部分代理设置，已保留这些变更，请检查网络。" : nil))
    // The GUI reads final status before removing the private configuration directory.
    // If the GUI died, remove credentials now; durable recovery state has already been removed.
    if getppid() != parent { try? FileManager.default.removeItem(at: directory) }
    if startFailure != nil { exit(70) }
  }
}
