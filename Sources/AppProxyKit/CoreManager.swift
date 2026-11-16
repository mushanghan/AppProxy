import CPlatform
import Foundation

public enum CoreState: Sendable, Equatable {
  case stopped, validating, starting, diagnostic, applicationProxy, systemProxy, proxy, stopping
  case failed(String)
  public var label: String {
    switch self {
    case .stopped: return "未运行"
    case .validating: return "验证内核与配置"
    case .starting: return "正在启动"
    case .diagnostic: return "诊断核心运行中 · 未接管流量"
    case .applicationProxy: return "专用启动入口运行中"
    case .systemProxy: return "系统代理已开启"
    case .proxy: return "TUN 运行中 · 分流需连接证据验证"
    case .stopping: return "正在停止"
    case .failed(let message): return message
    }
  }
}
public actor CoreManager {
  public private(set) var state = CoreState.stopped
  public private(set) var versionText = "尚未验证"
  public private(set) var systemProxyPort: Int?
  public private(set) var progressText: String?
  private var process: Process?
  private var api: (any CoreControl)?
  private var runDirectory: URL?
  private var monitor: Task<Void, Never>?
  private var generation = UUID()
  private var usesSystemProxy = false
  private var applicationSession: ApplicationLaunchSession?
  private var networkAuthorization: NetworkAuthorization?
  public init() {}
  public func enableApplicationProxy() throws {
    throw AppProxyError("应用级代理尚未启用：此构建缺少经过签名和实机验证的 TUN 特权服务。请先完成技术报告中的权限与分流验收。诊断核心不代理应用流量。")
  }
  public func startDiagnostic(coreURL: URL, settings: Settings, subscription: SubscriptionSnapshot?)
    async throws
  {
    try await startUnprivileged(
      coreURL: coreURL, settings: settings, subscription: subscription, systemProxy: false)
  }
  public func startApplicationListener(
    coreURL: URL, settings: Settings, subscription: SubscriptionSnapshot,
    application: ManagedApplication? = nil
  ) async throws {
    try await startUnprivileged(coreURL: coreURL, settings: settings, subscription: subscription,
      systemProxy: false, applicationListener: true, application: application)
  }
  public func startSystemProxy(coreURL: URL, settings: Settings, subscription: SubscriptionSnapshot)
    async throws
  {
    try await startSystemProxy(
      coreURL: coreURL, settings: settings, subscription: subscription, testOnly: false)
  }
  public func startSystemProxy(
    coreURL: URL, settings: Settings, subscription: SubscriptionSnapshot, testOnly: Bool
  )
    async throws
  {
    guard settings.systemProxyRouteAll != nil else {
      throw AppProxyError("请先选择系统全局代理或按应用规则；节点测速成功不代表应用连接已代理。")
    }
    guard try SystemProxyJournal().load() == nil else { throw AppProxyError("请先恢复上一会话的系统代理设置。") }
    try await startUnprivileged(
      coreURL: coreURL, settings: settings, subscription: subscription, systemProxy: true,
      testOnly: testOnly)
  }
  private func startUnprivileged(
    coreURL: URL, settings: Settings, subscription: SubscriptionSnapshot?, systemProxy: Bool,
    testOnly: Bool = false, applicationListener: Bool = false, application: ManagedApplication? = nil
  )
    async throws
  {
    guard process?.isRunning != true else { throw AppProxyError("上一次核心或授权请求尚未退出，请先使用恢复功能。") }
    guard
      state == .stopped
        || {
          if case .failed = state { return true }
          return false
        }()
    else { throw AppProxyError("内核正在运行或切换，请先停止。") }
    guard geteuid() != 0 else { throw AppProxyError("诊断核心和图形界面不能以 root 运行。") }
    let token = UUID()
    generation = token
    usesSystemProxy = systemProxy
    applicationSession = nil
    state = .validating
    progressText = nil
    do {
      versionText = try await CoreVerifier.verify(coreURL)
      try ensureCurrent(token)
      // TUN/DNS stay off. Only the system-proxy supervisor may change proxy preferences.
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "AppProxy-\(UUID().uuidString)", isDirectory: true)
      try PrivateFiles.directory(dir)
      runDirectory = dir
      let port = Int(ap_available_port())
      guard port > 1024 else { throw AppProxyError("无法分配本机 Controller 端口。") }
      var mixed = 0
      if systemProxy || applicationListener {
        for _ in 0..<5 {
          mixed = Int(ap_available_port())
          if mixed > 1024, mixed != port { break }
        }
        guard mixed > 1024, mixed != port else { throw AppProxyError("无法分配本机代理监听端口。") }
      }
      systemProxyPort = (systemProxy || applicationListener) ? mixed : nil
      let secret = try Keychain.randomBytes(count: 32).base64EncodedString()
      let config = try ConfigurationBuilder.build(
        settings: settings, subscription: subscription, secret: secret, port: port,
        corePath: coreURL.path, mixedPort: mixed,
        routeAll: systemProxy && settings.systemProxyRouteAll == true,
        applicationListener: applicationListener)
      let configURL = dir.appendingPathComponent("config.json")
      try PrivateFiles.write(config, to: configURL)
      if applicationListener {
        let session = ApplicationLaunchSession(application: application)
        try session.write(in: dir)
        applicationSession = session
      }
      let validated = try await ProcessRunner.run(
        coreURL, arguments: ["-t", "-d", dir.path, "-f", configURL.path], directory: dir)
      try ensureCurrent(token)
      guard validated.code == 0 else { throw AppProxyError("Mihomo 拒绝配置；原订阅和应用设置未改动。") }
      let supervisor = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        .deletingLastPathComponent().appendingPathComponent("AppProxySupervisor")
      guard FileManager.default.isExecutableFile(atPath: supervisor.path) else {
        throw AppProxyError("缺少 AppProxySupervisor，无法保证图形界面退出后的核心清理。")
      }
      let child = Process()
      child.executableURL = supervisor
      child.arguments =
        [coreURL.path, dir.path]
        + (systemProxy ? [testOnly ? "--system-proxy-test" : "--system-proxy"]
          : applicationListener ? ["--application-listener"] : [])
      child.currentDirectoryURL = dir
      child.environment = ["HOME": dir.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
      let authorizationPipe: Pipe?
      let externalAuthorization: Data?
      if systemProxy {
        if networkAuthorization == nil { networkAuthorization = try NetworkAuthorization() }
        externalAuthorization = try networkAuthorization?.externalForm()
        authorizationPipe = Pipe()
        child.standardInput = authorizationPipe!.fileHandleForReading
      } else {
        authorizationPipe = nil
        externalAuthorization = nil
        child.standardInput = FileHandle.nullDevice
      }
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.nullDevice
      state = .starting
      process = child
      try child.run()
      if let authorizationPipe, let externalAuthorization {
        defer { try? authorizationPipe.fileHandleForWriting.close() }
        try authorizationPipe.fileHandleForReading.close()
        try authorizationPipe.fileHandleForWriting.write(contentsOf: externalAuthorization)
        try authorizationPipe.fileHandleForWriting.close()
      }
      let client = ControllerClient(
        port: port, secret: secret, redactions: subscription?.sensitiveValues ?? [])
      api = client
      var ready = false
      var logsStarted = false
      let deadline = ContinuousClock.now.advanced(by: systemProxy ? .seconds(300) : .seconds(8))
      while ContinuousClock.now < deadline {
        try ensureCurrent(token)
        let status = Self.proxyStatus(in: dir)
        progressText = status?.message
        if status?.state == "failed" || status?.state == "recovering" {
          throw AppProxyError(status?.message ?? "系统代理启动失败，正在恢复。")
        }
        guard child.isRunning else {
          throw AppProxyError(status?.message ?? "Mihomo 启动后退出；可能存在端口冲突或配置错误。")
        }
        if let version = try? await client.version(), version.version == CoreVerifier.version {
          if !logsStarted {
            _ = try? await client.recentLogs()
            logsStarted = true
          }
          if !systemProxy || status?.state == "ready" {
            ready = true
            break
          }
        }
        try await Task.sleep(for: .milliseconds(200))
      }
      try ensureCurrent(token)
      guard ready else {
        if systemProxy, Self.proxyStatus(in: dir)?.state == "authorizing" {
          throw AppProxyError("等待 macOS 网络设置授权超时，已取消本次开启。请在系统弹窗完成授权后重试。")
        }
        throw AppProxyError("Mihomo 健康检查超时。")
      }
      progressText = nil
      if applicationListener { applicationSession = try ApplicationLaunchSession.read(in: dir) }
      state = systemProxy ? .systemProxy : applicationListener ? .applicationProxy : .diagnostic
      monitor = Task { [weak self] in
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
          guard let self else { return }
          await self.healthCheck(token)
        }
      }
    } catch {
      if generation == token {
        await stop()
        let message = (error as? AppProxyError)?.message ?? "内核启动失败。"
        if case .failed(let cleanup) = state {
          state = .failed(message + " " + cleanup)
        } else {
          state = .failed(message)
        }
      }
      throw error
    }
  }

  public func startProxy(settings: Settings, subscription: SubscriptionSnapshot) async throws {
    try HelperRegistration.requireExperimentalBuild()
    guard
      state == .stopped
        || {
          if case .failed = state { return true }
          return false
        }()
    else { throw AppProxyError("请先停止当前核心。") }
    let token = UUID()
    generation = token
    state = .starting
    do {
      let client = try HelperClient()
      api = client
      try await client.start(settings: settings, subscription: subscription)
      try ensureCurrent(token)
      versionText = try await client.version().version
      try ensureCurrent(token)
      state = .proxy
      monitor = Task { [weak self] in
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
          guard let self else { return }
          await self.healthCheck(token)
        }
      }
    } catch {
      if generation == token {
        await stop()
        let failure = (error as? AppProxyError)?.message ?? "TUN 启动失败。"
        if case .failed(let cleanup) = state {
          state = .failed(failure + " " + cleanup)
        } else {
          state = .failed(failure)
        }
      }
      throw error
    }
  }
  private func ensureCurrent(_ token: UUID) throws {
    guard token == generation, !Task.isCancelled else { throw AppProxyError("启动已取消。") }
  }
  private func healthCheck(_ token: UUID) async {
    guard token == generation,
      state == .diagnostic || state == .proxy || state == .systemProxy || state == .applicationProxy
        || (usesSystemProxy && process != nil)
    else { return }
    if usesSystemProxy, process?.isRunning == true, let dir = runDirectory,
      let status = Self.proxyStatus(in: dir), status.state == "recovering"
    {
      state = .failed(status.message ?? "系统代理恢复尚未完成，正在重试。")
      return
    }
    guard state == .proxy || process?.isRunning == true || applicationSession?.supervisorIsAlive == true else {
      let status = runDirectory.flatMap { Self.proxyStatus(in: $0) }
      let completed = status?.state == "restored"
        || (applicationSession != nil && !ApplicationLaunchSession.hasProcesses(applicationSession!.executablePaths))
      await stop()
      if state == .stopped, !completed { state = .failed(status?.message ?? "内核意外退出；已完成自身会话清理。") }
      return
    }
    do { _ = try await api?.version() } catch {
      guard token == generation else { return }
      await stop()
      if state == .stopped { state = .failed("内核失去响应，已请求停止。请检查网络恢复状态。") }
    }
  }
  public func prepareForApplicationTermination() async throws {
    if let session = applicationSession,
      process?.isRunning == true || session.supervisorIsAlive,
      ApplicationLaunchSession.hasProcesses(session.executablePaths)
    {
      // The independent supervisor owns the listener until the launched app exits.
      // Cancel UI monitoring and controller connections before acknowledging Quit.
      try await api?.invalidate()
      api = nil
      generation = UUID()
      monitor?.cancel()
      monitor = nil
      return
    }
    await stop()
    guard state == .stopped else {
      throw AppProxyError("退出前的网络清理尚未完成。请检查内核与诊断。")
    }
  }
  public func stop() async {
    if state == .stopping { return }
    if let session = applicationSession,
      process?.isRunning == true || session.supervisorIsAlive,
      ApplicationLaunchSession.hasProcesses(session.executablePaths) {
      progressText = "请先退出专用启动的应用及其辅助进程，再停止入口或修改配置。"
      return
    }
    generation = UUID()
    state = .stopping
    progressText = nil
    monitor?.cancel()
    monitor = nil
    if let process, process.isRunning {
      if usesSystemProxy, let dir = runDirectory { try? ProxyStartCancellation.request(in: dir) }
      process.terminate()
      for _ in 0..<(usesSystemProxy ? 120 : 70) where process.isRunning {
        try? await Task.sleep(for: .milliseconds(100))
      }
      if process.isRunning {
        if usesSystemProxy {
          if let dir = runDirectory, Self.proxyStatus(in: dir)?.state == "authorizing",
            ProxyStartCancellation.requested(in: dir)
          {
            // Freeze our child before inspecting the journal. No journal means no preferences
            // commit has started; canceling this waiting request cannot strand system settings.
            if ap_suspend_child(process.processIdentifier) == 1 {
              do {
                if try SystemProxyJournal().load() == nil {
                  kill(process.processIdentifier, SIGKILL)
                  try await OwnedCoreProcess.stop(directory: dir)
                  for _ in 0..<20 where process.isRunning {
                    try? await Task.sleep(for: .milliseconds(50))
                  }
                } else {
                  kill(process.processIdentifier, SIGCONT)
                }
              } catch {
                if process.isRunning { kill(process.processIdentifier, SIGCONT) }
              }
            }
          }
          if process.isRunning {
            state = .failed("原系统代理尚未确认恢复，监护进程与可用核心已保留并继续重试。请检查网络设置。")
            return
          }
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      }
    }
    if process == nil, let session = applicationSession, session.supervisorIsAlive {
      kill(session.supervisorPID, SIGTERM)
      for _ in 0..<70 where session.supervisorIsAlive {
        try? await Task.sleep(for: .milliseconds(100))
      }
      if session.supervisorIsAlive {
        state = .failed("专用入口尚未退出，请退出目标应用后重试。")
        return
      }
    }
    process = nil
    var cleanupError: String?
    var retainRun = false
    if usesSystemProxy, let dir = runDirectory {
      do {
        if let record = try SystemProxyJournal().load(),
          "AppProxy-" + record.runID == dir.lastPathComponent
        {
          cleanupError = "仍有待恢复的系统代理记录；请使用恢复功能，原配置未丢弃。"
          retainRun = true
        } else if let status = Self.proxyStatus(in: dir), status.state == "restored",
          let message = status.message
        {
          cleanupError = message
        }
      } catch {
        cleanupError = "无法确认系统代理恢复记录，已保留运行文件。请检查恢复功能。"
        retainRun = true
      }
    }
    do { try await api?.invalidate() } catch {
      cleanupError = "停止 TUN 的确认失败；连接已关闭，服务将依据租约清理。请检查诊断。"
    }
    api = nil
    if applicationSession != nil, let dir = runDirectory {
      do { try await OwnedCoreProcess.stop(directory: dir) } catch {
        cleanupError = "专用核心停止尚未确认，运行记录已保留。"
        retainRun = true
      }
    }
    if usesSystemProxy, !retainRun, let dir = runDirectory {
      do { try await OwnedCoreProcess.stop(directory: dir) } catch {
        cleanupError = "原系统代理已不属于本会话，但自己的核心退出尚未确认；运行记录已保留。"
        retainRun = true
      }
    }
    if !retainRun, let dir = runDirectory {
      try? FileManager.default.removeItem(at: dir)
      runDirectory = nil
    }
    usesSystemProxy = usesSystemProxy && retainRun
    if !retainRun { applicationSession = nil }
    if !retainRun { systemProxyPort = nil }
    state = cleanupError.map(CoreState.failed) ?? .stopped
  }
  public func client() throws -> any CoreControl {
    guard state == .diagnostic || state == .proxy || state == .systemProxy || state == .applicationProxy, let api else {
      throw AppProxyError("请先启动核心。")
    }
    return api
  }
  /// Reattach to a private listener retained after a GUI crash, without restarting the app.
  public func adoptApplicationSession(subscription: SubscriptionSnapshot?) async throws -> Bool {
    guard state == .stopped else { return false }
    let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    let directories = try FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)
    return try await adoptApplicationSession(subscription: subscription, in: directories)
  }
  func adoptApplicationSession(subscription: SubscriptionSnapshot?, in directories: [URL]) async throws -> Bool {
    guard state == .stopped else { return false }
    let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    for directory in directories where directory.lastPathComponent.hasPrefix("AppProxy-") {
      guard directory.resolvingSymlinksInPath().deletingLastPathComponent() == temporary,
        UUID(uuidString: String(directory.lastPathComponent.dropFirst(9))) != nil,
        let session = try? ApplicationLaunchSession.read(in: directory), session.supervisorIsAlive else { continue }
      let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
      let resources = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard resources.isDirectory == true, resources.isSymbolicLink != true,
        (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
        (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
        throw AppProxyError("保留的专用入口目录权限无效。")
      }
      let config = try JSONDecoder().decode([String: JSONValue].self,
        from: Data(contentsOf: directory.appendingPathComponent("config.json")))
      try ApplicationLaunchSession.validateListener(config)
      guard let controller = config["external-controller"]?.string,
        let port = Int(controller.dropFirst("127.0.0.1:".count)),
        let secret = config["secret"]?.string,
        case .number(let mixed) = config["mixed-port"] else { throw AppProxyError("专用入口记录无效。") }
      let client = ControllerClient(port: port, secret: secret, redactions: subscription?.sensitiveValues ?? [])
      let version = try await client.version()
      guard version.version == CoreVerifier.version else { throw AppProxyError("保留入口的内核版本不符。") }
      applicationSession = session
      runDirectory = directory
      api = client
      systemProxyPort = Int(mixed)
      versionText = version.version
      state = .applicationProxy
      _ = try? await client.recentLogs()
      let token = UUID()
      generation = token
      monitor = Task { [weak self] in
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
          await self?.healthCheck(token)
        }
      }
      return true
    }
    return false
  }
  private static func proxyStatus(in dir: URL) -> ProxySessionStatus? {
    guard let data = try? Data(contentsOf: dir.appendingPathComponent("system-proxy-status.json"))
    else { return nil }
    return try? JSONDecoder().decode(ProxySessionStatus.self, from: data)
  }
  public func recoverSystemProxy() async throws {
    await stop()
    guard try SystemProxyJournal().load() != nil else { return }
    let supervisor = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
      .deletingLastPathComponent().appendingPathComponent("AppProxySupervisor")
    let result = try await ProcessRunner.run(
      supervisor, arguments: ["--recover-system-proxy"], timeout: .seconds(120))
    guard result.code == 0, try SystemProxyJournal().load() == nil else {
      throw AppProxyError("原系统代理仍未恢复。请检查 macOS 网络授权或正在运行的原会话；恢复记录已保留。")
    }
    state = .stopped
  }
}
