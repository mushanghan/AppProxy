import AppKit
import AppProxyKit
import Network
import Observation
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class AppModel {
  var settings = Settings()
  var subscription: SubscriptionRecord?
  var coreState = CoreState.stopped
  var coreVersion = "尚未验证"
  var coreProgress: String?
  var busy = false
  var error: String?
  var notice: String?
  var diagnostics = "正在检查网络…"
  var connections: [ConnectionEvidence] = []
  var connectionHistory = ConnectionEvidenceHistory()
  var coreLogs: [CoreLogEntry] = []
  var delays: [String: Int] = [:]
  var groupStates: [String: ProxyInfo] = [:]
  var events: [String] = []
  var running: [RunningProcess] = []
  var loginEnabled = false
  var ready = false
  var needsSystemProxyConfirmation = false
  var systemProxyPort: Int?
  var subscriptionURL = ""
  @ObservationIgnored let core = CoreManager()
  @ObservationIgnored let store: SettingsStore
  @ObservationIgnored let vault: SubscriptionVault
  @ObservationIgnored private var periodic: Task<Void, Never>?
  @ObservationIgnored private var observers: [NSObjectProtocol] = []
  @ObservationIgnored private let network = NWPathMonitor()
  @ObservationIgnored private var lastNetwork: String?
  @ObservationIgnored private var lastAttempt = Date.distantPast
  @ObservationIgnored private var lastDelay = Date.distantPast
  @ObservationIgnored private var subscriptionUpdateDeferred = false
  @ObservationIgnored private let downloadSubscription: @Sendable (String) async throws -> Data
  @ObservationIgnored let coreURL = CoreVerifier.locate()
  var isDiagnostic: Bool { coreState == .diagnostic }
  var isProxy: Bool { coreState == .systemProxy }
  var isApplicationProxy: Bool { coreState == .applicationProxy }
  var isCoreRunning: Bool { isDiagnostic || isProxy || isApplicationProxy }
  var compactStatus: String {
    switch coreState {
    case .stopped: "未开启"
    case .applicationProxy: "代理入口已开启"
    case .systemProxy: "系统代理已开启"
    case .diagnostic: "诊断中"
    case .validating, .starting: "正在开启"
    case .stopping: "正在关闭"
    case .proxy: "TUN 运行中"
    case .failed: "需要处理"
    }
  }
  var nodeNames: [String] {
    (subscription?.snapshot.nodeNames ?? []) + (subscription?.snapshot.groupNames ?? [])
  }
  var selectedNode: String { settings.selectedNode ?? nodeNames.first ?? "尚未导入节点" }
  var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版" }
  var enabledApps: Int { settings.applications.filter { $0.enabled && $0.route == .proxy }.count }
  var routingModeLabel: String {
    guard let all = settings.systemProxyRouteAll else { return "尚未选择分流方式" }
    return all ? "系统全局代理" : "按应用规则 · 实验性"
  }
  var routingExplanation: String {
    guard let all = settings.systemProxyRouteAll else {
      return "请先明确选择分流范围。系统全局代理可让进入本机入口的连接使用节点；按应用模式可能因进程识别失败而直连。"
    }
    return all
      ? "所有遵循 macOS 系统代理的应用都会使用所选节点，应用列表规则不生效。"
      : "只有匹配到应用可执行路径的连接才使用节点；其他连接按规则处理。来源识别不完整时，ChatGPT 仍可能无法联网。"
  }
  init(
    root: URL? = nil, startMonitoring: Bool = true,
    downloadSubscription: @escaping @Sendable (String) async throws -> Data = {
      try await SubscriptionDownloader.download($0)
    }
  ) {
    let root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("AppProxy", isDirectory: true)
    store = SettingsStore(root: root)
    vault = SubscriptionVault(root: root)
    self.downloadSubscription = downloadSubscription
    guard startMonitoring else { return }
    periodic = Task { [weak self] in
      guard let self else { return }
      await self.load()
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        await self.poll()
      }
    }
    for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
    {
      observers.append(
        NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main)
        { [weak self] _ in
          Task { @MainActor in await self?.suspend("系统休眠或用户切换：已请求停止自己的核心。") }
        })
    }
    observers.append(
      NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          guard let self else { return }
          self.diagnostics = await NetworkDiagnostics.inspect().summary
          self.log("系统已唤醒，请重新检查网络后启动。")
        }
      })
    network.pathUpdateHandler = { [weak self] path in
      let description =
        "\(path.status)-\(path.availableInterfaces.filter { $0.type == .wifi || $0.type == .wiredEthernet || $0.type == .cellular }.map(\.name).sorted().joined(separator:","))"
      Task { @MainActor in
        guard let self else { return }
        if let previous = self.lastNetwork, previous != description {
          await self.suspend("网络状态发生变化：已请求停止自己的核心，请重新检查。")
        }
        self.lastNetwork = description
      }
    }
    network.start(queue: DispatchQueue(label: "local.AppProxy.network", qos: .utility))
  }
  private func load() async {
    busy = true
    defer {
      busy = false
      ready = true
    }
    do {
      settings = try await store.load()
      diagnostics = "正在读取加密订阅。如 macOS 显示钥匙串授权，请在系统窗口完成。"
      subscription = try await vault.load()
      if try await core.adoptApplicationSession(subscription: subscription?.snapshot) {
        coreState = await core.state
        coreVersion = await core.versionText
        systemProxyPort = await core.systemProxyPort
        log("已重新连接保留的专用入口，系统代理未修改。")
      }
      if !settings.didDiscoverDefault {
        if let app = try await Task.detached(
          priority: .utility, operation: { try ApplicationCatalog.defaultChatGPT() }
        ).value {
          settings.applications = [app]
        }
        settings.didDiscoverDefault = true
        try await store.save(settings)
      }
      if let record = subscription, !record.snapshot.nodeNames.isEmpty,
        !nodeNames.contains(settings.selectedNode ?? "")
      {
        settings.selectedNode = record.snapshot.nodeNames.first
      }
      loginEnabled = SMAppService.mainApp.status == .enabled
      diagnostics = await NetworkDiagnostics.inspect().summary
      if try SystemProxyJournal().load() != nil {
        notice = "检测到上次会话的系统代理恢复记录，请先在内核页恢复原配置。"
      }
      log("AppProxy 已启动；请通过专用启动打开已退出的 ChatGPT。")
    } catch { show(error) }
  }
  func perform(background: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    Task {
      defer { busy = false }
      do { try await action() } catch { show(error, alert: !background) }
    }
  }
  func show(_ failure: Error, alert: Bool = true) {
    let text = (failure as? AppProxyError)?.message ?? "操作失败，请检查文件权限或系统授权。敏感错误内容未显示。"
    if alert { error = text }
    log(text)
  }
  func log(_ message: String) {
    events.insert("\(Date().formatted(date:.omitted,time:.standard))  \(message)", at: 0)
    if events.count > 200 { events.removeLast(events.count - 200) }
  }
  func requestProxy() {
    perform {
      guard self.settings.systemProxyRouteAll != nil else {
        throw AppProxyError("请先在概览选择分流方式。节点测速成功不代表 ChatGPT 的实际连接已走代理。")
      }
      guard self.subscription != nil else { throw AppProxyError("请先导入真实节点。") }
      let services = try await Task.detached { try MacProxyPreferences.inspect() }.value
      guard services.contains(where: \.eligibleForInstallation) else {
        throw AppProxyError("当前网络位置没有可配置的 Wi-Fi / 以太网代理服务。")
      }
      guard try SystemProxyJournal().load() == nil else {
        throw AppProxyError("请先在内核页恢复上次会话的系统代理设置。")
      }
      self.needsSystemProxyConfirmation = true
    }
  }
  func launchChatGPT() {
    perform {
      guard let subscription = self.subscription else { throw AppProxyError("请先导入真实节点。") }
      guard let stored = self.settings.applications.first(where: {
        URL(fileURLWithPath: $0.bundlePath).lastPathComponent.caseInsensitiveCompare("ChatGPT.app") == .orderedSame
      }), stored.enabled, stored.route == .proxy else {
        throw AppProxyError("请先在应用管理中添加 ChatGPT，并启用代理策略。")
      }
      let app = try await Task.detached { try ApplicationCatalog.refresh(stored) }.value
      try ApplicationLauncher.requireStopped(app)
      try await self.stopForConfiguration()
      self.connectionHistory.reset()
      self.coreLogs = []
      if let index = self.settings.applications.firstIndex(where: { $0.id == app.id }) {
        self.settings.applications[index] = app
      }
      try await self.store.save(self.settings)
      try await self.core.startApplicationListener(coreURL: self.coreURL, settings: self.settings,
        subscription: subscription.snapshot, application: app)
      guard let port = await self.core.systemProxyPort else { throw AppProxyError("专用入口未分配端口。") }
      do { try await ApplicationLauncher.launch(app, port: port) }
      catch { await self.core.stop(); throw error }
      self.coreState = await self.core.state
      self.coreVersion = await self.core.versionText
      self.systemProxyPort = port
      self.log("已专用启动 \(app.name)。HTTP/HTTPS/WebSocket 与遵循环境代理的子进程进入专用入口；请检查实际连接。")
      self.notice = "专用启动期间请保持入口运行。停止前先退出 ChatGPT；从 Dock 普通启动不会添加本次代理参数。系统代理未修改。"
    }
  }
  func startApplicationListenerDiagnostic() {
    perform {
      guard let subscription = self.subscription else { throw AppProxyError("请先导入真实节点。") }
      try await self.stopForConfiguration()
      self.connectionHistory.reset()
      self.coreLogs = []
      try await self.core.startApplicationListener(coreURL: self.coreURL, settings: self.settings,
        subscription: subscription.snapshot)
      self.coreState = await self.core.state
      self.coreVersion = await self.core.versionText
      self.systemProxyPort = await self.core.systemProxyPort
      self.log("专用入口测试已启动；未启动、关闭或重配任何现有应用，未修改系统代理。")
    }
  }
  func confirmProxyStart(testOnly: Bool = false) {
    needsSystemProxyConfirmation = false
    perform {
      guard let subscription = self.subscription else { throw AppProxyError("请先导入真实节点。") }
      try await self.stopForConfiguration()
      self.connectionHistory.reset()
      self.coreLogs = []
      if self.settings.systemProxyRouteAll != true {
        for index in self.settings.applications.indices {
          let app = self.settings.applications[index]
          self.settings.applications[index] = try await Task.detached {
            try ApplicationCatalog.refresh(app)
          }.value
        }
        try await self.store.save(self.settings)
      }
      try await self.core.startSystemProxy(
        coreURL: self.coreURL, settings: self.settings, subscription: subscription.snapshot,
        testOnly: testOnly)
      self.coreState = await self.core.state
      self.coreVersion = await self.core.versionText
      self.systemProxyPort = await self.core.systemProxyPort
      self.diagnostics = await NetworkDiagnostics.inspect().summary
      self.log(
        testOnly ? "\(self.routingModeLabel)试用已开启，30 秒后请求恢复；macOS 可能再次要求授权。"
          : "\(self.routingModeLabel)已开启；所选节点 HTTPS 预检通过，原配置已备份。目标应用是否走节点仍需连接证据。")
    }
  }
  func startDiagnostic() {
    perform {
      self.connectionHistory.reset()
      self.coreLogs = []
      var refreshed: [ManagedApplication] = []
      for app in self.settings.applications {
        refreshed.append(try await Task.detached { try ApplicationCatalog.refresh(app) }.value)
      }
      self.settings.applications = refreshed
      try await self.store.save(self.settings)
      // Empty diagnostics are useful even before a subscription exists.
      var runtime = self.settings
      if self.subscription == nil { runtime.applications = [] }
      try await self.core.startDiagnostic(
        coreURL: self.coreURL, settings: runtime, subscription: self.subscription?.snapshot)
      self.coreState = await self.core.state
      self.coreVersion = await self.core.versionText
      self.log("诊断核心已启动，仅可进行节点/API 检查，未接管应用流量。")
    }
  }
  func stop() {
    perform {
      if let client = try? await self.core.client(), let logs = try? await client.recentLogs() {
        self.coreLogs = logs
      }
      await self.core.stop()
      self.coreState = await self.core.state
      self.connections = []
      self.connectionHistory.finish()
      self.systemProxyPort = await self.core.systemProxyPort
      self.diagnostics = await NetworkDiagnostics.inspect().summary
      if self.coreState == .applicationProxy {
        throw AppProxyError("请先退出专用启动的 ChatGPT 及其辅助进程，再停止入口。")
      }
      self.log(self.coreState == .stopped ? "自己的核心已停止；系统代理保持或恢复至原会话设置。" : self.coreState.label)
    }
  }
  private func suspend(_ message: String) async {
    if await core.state == .applicationProxy {
      log("网络或会话状态变化：保留专用入口，等待网络恢复；系统代理未修改。")
      return
    }
    if let client = try? await core.client(), let logs = try? await client.recentLogs() {
      coreLogs = logs
    }
    await core.stop()
    coreState = await core.state
    connections = []
    connectionHistory.finish()
    log(message)
    if case .failed(let reason) = coreState { show(AppProxyError(reason), alert: false) }
  }
  private func poll() async {
    let state = await core.state
    coreProgress = await core.progressText
    systemProxyPort = await core.systemProxyPort
    if coreState != state {
      let wasProxy = coreState == .systemProxy
      coreState = state
      if case .failed(let reason) = state { log(reason) }
      if wasProxy, state == .stopped {
        log("系统代理已关闭，原会话配置已恢复。")
        diagnostics = await NetworkDiagnostics.inspect().summary
      }
    }
    guard !busy else { return }
    if state == .diagnostic || state == .systemProxy || state == .applicationProxy {
      do {
        let client = try await core.client()
        connections = try await client.connections()
        connectionHistory.observe(connections)
        groupStates = try await client.proxies()
        coreLogs = try await client.recentLogs()
      } catch { connections = [] }
    } else {
      connections = []
      connectionHistory.finish()
      groupStates = [:]
    }
    runScheduledMaintenance(state: state)
  }
  func runScheduledMaintenance(state: CoreState, now: Date = Date()) {
    guard !busy else { return }
    if settings.updateIntervalHours > 0, subscription?.url != nil,
      now.timeIntervalSince(subscription?.snapshot.importedAt ?? .distantPast) > Double(
        settings.updateIntervalHours) * 3600,
      now.timeIntervalSince(lastAttempt) > 300
    {
      if state == .applicationProxy {
        deferSubscriptionUpdate()
      } else {
        refreshSubscription(background: true)
      }
    }
    if settings.automaticLatencyTests, state == .diagnostic || state == .systemProxy || state == .applicationProxy,
      now.timeIntervalSince(lastDelay) > 600, !nodeNames.isEmpty
    {
      lastDelay = now
      testLatency(background: true)
    }
  }
  private func deferSubscriptionUpdate() {
    guard !subscriptionUpdateDeferred else { return }
    subscriptionUpdateDeferred = true
    log("订阅自动更新已延后，当前代理会话结束后继续。")
  }
  private func stopForConfiguration() async throws {
    if let client = try? await core.client(), let logs = try? await client.recentLogs() {
      coreLogs = logs
    }
    await core.stop()
    coreState = await core.state
    guard coreState == .stopped else { throw AppProxyError("请先退出专用启动的应用，再停止入口或修改配置；当前入口已保留。") }
  }
  func addApplication() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.applicationBundle]
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.prompt = "添加应用"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    perform {
      let app = try await Task.detached(priority: .utility) { try ApplicationCatalog.inspect(url) }
        .value
      guard
        !self.settings.applications.contains(where: {
          $0.bundlePath == app.bundlePath || $0.bundleIdentifier == app.bundleIdentifier
        })
      else { throw AppProxyError("此应用已在列表中。") }
      try await self.stopForConfiguration()
      var next = self.settings
      next.applications.append(app)
      try await self.store.save(next)
      self.settings = next
      self.log("已添加 \(app.name)，\(app.executablePaths.count) 个签名可执行路径。")
    }
  }
  func updateApplication(
    _ id: UUID, enabled: Bool? = nil, route: AppRoute? = nil, remove: Bool = false
  ) {
    perform {
      try await self.stopForConfiguration()
      var next = self.settings
      if remove {
        next.applications.removeAll { $0.id == id }
      } else if let index = next.applications.firstIndex(where: { $0.id == id }) {
        if let enabled { next.applications[index].enabled = enabled }
        if let route { next.applications[index].route = route }
      }
      try await self.store.save(next)
      self.settings = next
      self.coreState = await self.core.state
    }
  }
  func scanApplications() {
    perform {
      try await self.stopForConfiguration()
      var next = self.settings
      for index in next.applications.indices {
        let old = next.applications[index]
        next.applications[index] = try await Task.detached { try ApplicationCatalog.refresh(old) }
          .value
      }
      try await self.store.save(next)
      self.settings = next
      self.running = await Task.detached(priority: .utility) {
        ApplicationCatalog.runningProcesses()
      }.value
      self.log("已刷新安装路径与正在运行的进程；共享系统辅助进程不会自动归属给某个应用。")
    }
  }
  func importLocal() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [
      UTType(filenameExtension: "yaml") ?? .text, UTType(filenameExtension: "yml") ?? .text, .json,
    ]
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    perform {
      let data = try await Task.detached(priority: .utility) {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
        guard size <= SubscriptionImporter.maximumBytes else { throw AppProxyError("订阅超过 2 MiB。") }
        return try Data(contentsOf: url)
      }.value
      try await self.installSubscription(data, url: nil)
    }
  }
  func importURL() {
    let url = subscriptionURL.trimmingCharacters(in: .whitespacesAndNewlines)
    subscriptionURL = ""
    perform {
      let data = try await self.downloadSubscription(url)
      try await self.installSubscription(data, url: url)
    }
  }
  func refreshSubscription(background: Bool = false) {
    guard let url = subscription?.url else {
      show(AppProxyError("本地配置需要重新导入；当前没有 HTTPS 订阅地址。"), alert: !background)
      return
    }
    perform(background: background) {
      // Recheck after actor suspension because a user action may have started a session
      // while poll() was awaiting controller requests.
      if background, await self.core.state == .applicationProxy {
        self.deferSubscriptionUpdate()
        return
      }
      self.subscriptionUpdateDeferred = false
      self.lastAttempt = Date()
      let data = try await self.downloadSubscription(url)
      try await self.installSubscription(data, url: url)
    }
  }
  private func installSubscription(_ data: Data, url: String?) async throws {
    let snapshot = try await Task.detached(priority: .utility) {
      try SubscriptionImporter.parse(data)
    }.value
    // Validate before replacing the encrypted subscription or touching the running core.
    _ = try await CoreVerifier.verify(coreURL)
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
      "AppProxy-validation-\(UUID().uuidString)")
    try PrivateFiles.directory(temp)
    defer { try? FileManager.default.removeItem(at: temp) }
    var candidate = settings
    if !(snapshot.nodeNames + snapshot.groupNames).contains(candidate.selectedNode ?? "") {
      candidate.selectedNode = snapshot.nodeNames.first
    }
    if let exceptions = candidate.tlsVerificationExceptions, !exceptions.isEmpty {
      let retained = exceptions.intersection(snapshot.tlsVerificationExceptionIDs)
      candidate.tlsVerificationExceptions = retained.isEmpty ? nil : retained
    }
    let file = temp.appendingPathComponent("config.json")
    try PrivateFiles.write(
      ConfigurationBuilder.build(
        settings: candidate, subscription: snapshot,
        secret: Keychain.randomBytes(count: 32).base64EncodedString(), port: 43999,
        corePath: coreURL.path), to: file)
    let result = try await ProcessRunner.run(
      coreURL, arguments: ["-t", "-d", temp.path, "-f", file.path], directory: temp)
    guard result.code == 0 else { throw AppProxyError("官方内核拒绝此订阅生成的配置；原订阅保持不变。") }
    let record = SubscriptionRecord(snapshot: snapshot, url: url)
    try await stopForConfiguration()
    try await vault.save(record)
    subscription = record
    settings.selectedNode = candidate.selectedNode
    settings.tlsVerificationExceptions = candidate.tlsVerificationExceptions
    try await store.save(settings)
    coreState = await core.state
    delays = [:]
    notice =
      "已导入 \(snapshot.nodeNames.count) 个节点。应用规则完整保留。\(snapshot.ignoredSections.isEmpty ? "" : " 订阅中的其他顶层配置已忽略。")"
    log("订阅已验证并加密保存；未记录订阅 URL。")
  }
  func removeSubscription() {
    perform {
      try await self.stopForConfiguration()
      try await self.vault.remove()
      self.subscription = nil
      self.settings.selectedNode = nil
      self.settings.tlsVerificationExceptions = nil
      try await self.store.save(self.settings)
      self.delays = [:]
    }
  }
  func setTLSVerificationException(for node: String, matching id: String, enabled: Bool) {
    perform {
      guard self.subscription?.snapshot.tlsVerificationExceptionID(for: node) == id else {
        throw AppProxyError("节点已更新，请重新选择并确认。")
      }
      var next = self.settings
      var exceptions = next.tlsVerificationExceptions ?? []
      if enabled { exceptions.insert(id) } else { exceptions.remove(id) }
      next.tlsVerificationExceptions = exceptions.isEmpty ? nil : exceptions
      try await self.store.save(next)
      self.settings = next
      self.log(enabled ? "已允许该节点跳过 TLS 证书校验，下次开启代理时生效。"
        : "已恢复该节点的 TLS 证书校验，下次开启代理时生效。")
    }
  }
  func select(_ name: String) {
    guard nodeNames.contains(name) else { return }
    perform {
      let activeState = await self.core.state
      if activeState == .diagnostic || activeState == .systemProxy || activeState == .applicationProxy {
        let api = try await self.core.client()
        try await api.select(name)
      }
      self.settings.selectedNode = name
      try await self.store.save(self.settings)
      self.log("节点选择已保存，新连接生效。")
    }
  }
  func selectGroup(_ group: String, node: String) {
    perform {
      let api = try await self.core.client()
      try await api.select(node, group: group)
      self.settings.groupSelections[group] = node
      try await self.store.save(self.settings)
      self.groupStates = try await api.proxies()
    }
  }
  func testLatency(background: Bool = false) {
    perform(background: background) {
      let api = try await self.core.client()
      let name = self.selectedNode
      self.delays[name] = nil
      self.delays[name] = try await api.delay(name)
      self.log("已完成所选节点的真实 HTTPS 延迟测试。")
    }
  }
  func saveOptions(
    unknown: UnknownProcessPolicy? = nil, hours: Int? = nil, autoLatency: Bool? = nil,
    routeAll: Bool? = nil
  ) {
    perform {
      if unknown != nil || autoLatency != nil || routeAll != nil {
        try await self.stopForConfiguration()
      }
      var next = self.settings
      if let unknown { next.unknownProcessPolicy = unknown }
      if let hours { next.updateIntervalHours = hours }
      if let autoLatency { next.automaticLatencyTests = autoLatency }
      if let routeAll { next.systemProxyRouteAll = routeAll }
      try await self.store.save(next)
      self.settings = next
    }
  }
  func setLogin(_ enabled: Bool) {
    perform {
      do {
        if enabled {
          try SMAppService.mainApp.register()
        } else {
          try await SMAppService.mainApp.unregister()
        }
      } catch { throw AppProxyError("开机启动设置失败，请检查系统设置中的登录项授权。") }
      self.loginEnabled = SMAppService.mainApp.status == .enabled
    }
  }
  func recover() {
    perform {
      try await self.core.recoverSystemProxy()
      self.coreState = await self.core.state
      self.diagnostics = await NetworkDiagnostics.inspect().summary
      if self.coreState == .stopped {
        self.systemProxyPort = nil
        self.log("已恢复属于 AppProxy 会话的原系统代理；其他软件的后续变更会保留。DNS 和路由未修改。")
      } else {
        self.show(AppProxyError(self.coreState.label))
      }
    }
  }
  func quit() {
    NSApplication.shared.terminate(nil)
  }
  func prepareToQuit() async -> Bool {
    do {
      try await core.prepareForApplicationTermination()
      periodic?.cancel()
      return true
    } catch {
      show(error)
      return false
    }
  }
}
