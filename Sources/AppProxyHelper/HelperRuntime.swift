import AppProxyKit
import CPlatform
import Darwin
import Foundation
import SystemConfiguration
import os

actor HelperRuntime {
  private let bundle: URL
  private var owner: UUID?
  private var child: Process?
  private var api: ControllerClient?
  private var directory: URL?
  private var monitor: Task<Void, Never>?
  private var lastContact = ContinuousClock.now
  private var allowedNames: Set<String> = []
  private var groups: [String: Set<String>] = [:]
  private var prepared = false
  private var stopping = false
  private var tunDevice: String?
  init(bundle: URL) { self.bundle = bundle }
  func execute(_ data: Data, owner session: UUID, uid: uid_t) async throws -> Data {
    let request = try HelperRequest.decode(data)
    if request.action == .start {
      guard owner == nil, !stopping else { throw AppProxyError("另一会话已拥有 TUN 或服务正在停止。") }
      guard let settings = request.settings, let subscription = request.subscription else {
        throw AppProxyError("缺少应用策略或节点。")
      }
      try await start(settings: settings, subscription: subscription, owner: session, uid: uid)
      return Data("{}".utf8)
    }
    guard owner == session, !stopping, let api else { throw AppProxyError("此会话没有正在运行的 TUN。") }
    lastContact = .now
    let encoder = JSONEncoder()
    switch request.action {
    case .stop:
      try await stop(owner: session)
      return Data("{}".utf8)
    case .version: return try encoder.encode(await api.version())
    case .proxies: return try encoder.encode(await api.proxies())
    case .connections: return try encoder.encode(await api.connections())
    case .logs: return try encoder.encode(await api.recentLogs())
    case .select:
      guard let name = request.name, let group = request.group,
        groups[group]?.contains(name) == true
      else { throw AppProxyError("服务拒绝未经允许的节点选择。") }
      try await api.select(name, group: group)
      return Data("{}".utf8)
    case .delay:
      guard let name = request.name, allowedNames.contains(name) else {
        throw AppProxyError("节点不属于本次会话。")
      }
      return try encoder.encode(await api.delay(name))
    case .closeConnection:
      guard let id = request.name, UUID(uuidString: id) != nil else {
        throw AppProxyError("连接标识无效。")
      }
      try await api.closeConnection(id)
      return Data("{}".utf8)
    case .start: throw AppProxyError("重复启动。")
    }
  }
  private func start(
    settings: Settings, subscription: SubscriptionSnapshot, owner session: UUID, uid: uid_t
  ) async throws {
    owner = session
    do {
      var consoleUID: uid_t = 0
      _ = SCDynamicStoreCopyConsoleUser(nil, &consoleUID, nil)
      guard consoleUID == uid else { throw AppProxyError("仅允许当前前台登录用户启动 TUN。") }
      // Re-parse structured nodes through the same strict schema at the privilege boundary.
      let nodeEncoder = JSONEncoder()
      nodeEncoder.outputFormatting = [.withoutEscapingSlashes]
      let nodeData = try nodeEncoder.encode([
        "proxies": JSONValue.array(subscription.proxies.map(JSONValue.object)),
        "proxy-groups": .array(subscription.groups.map(JSONValue.object)),
      ])
      let safeSubscription = try SubscriptionImporter.parse(nodeData)
      guard settings.applications.count <= 64,
        settings.applications.contains(where: { $0.enabled && $0.route == .proxy })
      else { throw AppProxyError("需要至少一个选中的代理应用，最多允许 64 个应用。") }
      var policy = settings
      var refreshed: [ManagedApplication] = []
      var home = ""
      if let entry = getpwuid(uid), let pointer = entry.pointee.pw_dir {
        home = String(cString: pointer)
      }
      for app in settings.applications {
        let canonical = URL(fileURLWithPath: app.bundlePath).resolvingSymlinksInPath()
        guard
          canonical.path.hasPrefix("/Applications/")
            || canonical.path.hasPrefix("/System/Applications/")
            || (!home.isEmpty && canonical.path.hasPrefix(home + "/Applications/"))
        else { throw AppProxyError("特权模式只允许标准应用安装目录。") }
        var checked = try ApplicationCatalog.refresh(app)
        guard checked.executablePaths.count <= 256 else { throw AppProxyError("应用辅助进程路径过多。") }
        // All executable paths are freshly discovered; caller-provided executablePaths are ignored.
        checked.enabled = app.enabled
        checked.route = app.route
        refreshed.append(checked)
      }
      policy.applications = refreshed
      let diagnostics = await NetworkDiagnostics.inspect()
      guard diagnostics.inspectionComplete, !diagnostics.systemProxyEnabled, !diagnostics.activeVPN,
        !diagnostics.activeNetworkExtension
      else { throw AppProxyError("检测到系统代理、VPN、已激活网络扩展或检查失败，请由用户先处理冲突。服务不会替你停止其他软件。") }
      guard owner == session else { throw AppProxyError("启动已取消。") }
      if !prepared {
        try RootStorage.initialize()
        try await RootStorage.recoverStaleRuns()
        guard owner == session else { throw AppProxyError("启动已取消。") }
        try RootStorage.prepare(
          coreSource: bundle.appendingPathComponent("Contents/Resources/Core/mihomo"))
        prepared = true
      }
      guard owner == session else { throw AppProxyError("启动已取消。") }
      let candidates: [String] = (128...255).map { "utun\($0)" }
      guard let device = candidates.first(where: { $0.withCString { if_nametoindex($0) == 0 } })
      else { throw AppProxyError("无法分配独立 utun 接口。") }
      tunDevice = device
      let dir = try RootStorage.run(UUID().uuidString)
      try RootStorage.secureDirectory(dir)
      directory = dir
      let port = Int(ap_available_port())
      guard port > 1024 else { throw AppProxyError("无法分配 Controller 端口。") }
      let secret = try Keychain.randomBytes(count: 32).base64EncodedString()
      let config = try ConfigurationBuilder.build(
        settings: policy, subscription: safeSubscription, secret: secret, port: port,
        corePath: RootStorage.core.path, tun: true, tunDevice: device)
      let file = dir.appendingPathComponent("config.json")
      try PrivateFiles.write(config, to: file)
      let result = try await ProcessRunner.run(
        RootStorage.core, arguments: ["-t", "-d", dir.path, "-f", file.path], directory: dir)
      guard result.code == 0 else { throw AppProxyError("服务端内核配置验证失败。") }
      guard owner == session else { throw AppProxyError("启动已取消。") }
      let supervisor = Process()
      supervisor.executableURL = bundle.appendingPathComponent("Contents/MacOS/AppProxyHelper")
      supervisor.arguments = ["--supervise", dir.lastPathComponent]
      supervisor.standardInput = FileHandle.nullDevice
      supervisor.standardOutput = FileHandle.nullDevice
      supervisor.standardError = FileHandle.nullDevice
      supervisor.environment = ["PATH": "/usr/bin:/bin", "HOME": RootStorage.base.path]
      child = supervisor
      try supervisor.run()
      let client = ControllerClient(
        port: port, secret: secret, redactions: safeSubscription.sensitiveValues)
      api = client
      var ready = false
      let deadline = ContinuousClock.now.advanced(by: .seconds(12))
      while ContinuousClock.now < deadline {
        guard owner == session, supervisor.isRunning else { throw AppProxyError("TUN 核心启动失败或已取消。") }
        if device.withCString({ if_nametoindex($0) > 0 }),
          let version = try? await client.version(), version.version == CoreVerifier.version,
          let status = try? await client.tunStatus(), status.isReady(device: device)
        {
          ready = true
          break
        }
        try await Task.sleep(for: .milliseconds(150))
      }
      guard ready, owner == session else { throw AppProxyError("TUN 接口/API 就绪检查失败，已尝试停止自己的核心。") }
      allowedNames = Set(safeSubscription.nodeNames + safeSubscription.groupNames)
      groups = [ConfigurationBuilder.proxyGroup: allowedNames]
      for group in safeSubscription.groups {
        if let name = group["name"]?.string, let nodes = group["proxies"]?.array {
          groups[name] = Set(nodes.compactMap(\.string))
        }
      }
      lastContact = .now
      monitor = Task { [weak self] in
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(3)) } catch { return }
          guard let self else { return }
          await self.checkLease(session)
        }
      }
    } catch let startError {
      do { try await stop(owner: session) } catch {
        throw AppProxyError("TUN 启动失败，且清理未得到确认；恢复记录已保留，请停止测试并检查网络。")
      }
      throw startError
    }
  }
  private func checkLease(_ session: UUID) async {
    guard owner == session, !stopping else { return }
    var healthy = child?.isRunning == true && lastContact.duration(to: .now) <= .seconds(20)
    if let device = tunDevice, let api, healthy {
      let status = try? await api.tunStatus()
      healthy =
        status?.isReady(device: device) == true
        && device.withCString { if_nametoindex($0) > 0 }
    } else {
      healthy = false
    }
    guard owner == session, !stopping else { return }
    if !healthy {
      do { try await stop(owner: session) } catch {
        Logger(subsystem: "local.AppProxy.Helper", category: "Recovery").error(
          "Owned-session cleanup failed; recovery record retained.")
      }
    }
  }
  func disconnect(_ session: UUID) async {
    do { try await stop(owner: session) } catch {
      Logger(subsystem: "local.AppProxy.Helper", category: "Recovery").error(
        "Disconnected-session cleanup failed; recovery record retained.")
    }
  }
  private func stop(owner session: UUID) async throws {
    guard owner == session, !stopping else { return }
    stopping = true
    monitor?.cancel()
    monitor = nil
    defer {
      owner = nil
      stopping = false
      allowedNames = []
      groups = [:]
      tunDevice = nil
      if directory != nil { prepared = false }
    }
    if let child, child.isRunning {
      child.terminate()
      for _ in 0..<65 where child.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
    }
    child = nil
    await api?.invalidate()
    api = nil
    if let dir = directory, FileManager.default.fileExists(atPath: dir.path) {
      try await RootStorage.clean(dir)
    }
    directory = nil
  }
}
