import AppKit
import AppProxyKit
import SwiftUI

private enum Pane: String, CaseIterable, Identifiable {
  case overview = "概览"
  case applications = "应用管理"
  case subscriptions = "订阅与节点"
  case network = "网络分流"
  case core = "内核与诊断"
  case connections = "连接与日志"
  case general = "通用"
  var id: String { rawValue }
  var icon: String {
    switch self {
    case .overview: "square.grid.2x2"
    case .applications: "app.dashed"
    case .subscriptions: "network"
    case .network: "arrow.triangle.branch"
    case .core: "cpu"
    case .connections: "list.bullet.rectangle"
    case .general: "gearshape"
    }
  }
}
struct SettingsView: View {
  @Bindable var model: AppModel
  @State private var pane: Pane? = .overview
  @State private var pendingTLSException: (node: String, id: String)?
  @State private var confirmsTLSException = false
  var body: some View {
    NavigationSplitView {
      List(Pane.allCases, selection: $pane) { item in
        Label(item.rawValue, systemImage: item.icon).tag(item)
      }
      .navigationSplitViewColumnWidth(min: 165, ideal: 180, max: 220)
      .navigationTitle("AppProxy")
      .safeAreaInset(edge: .bottom) {
        VStack(alignment: .leading, spacing: 5) {
          Text("AppProxy \(model.appVersion)").font(.caption).foregroundStyle(.tertiary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding()
      }
    } detail: {
      Group {
        if pane == .overview || pane == nil {
          overview
        } else {
          ScrollView {
            VStack(alignment: .leading, spacing: 22) {
              HStack {
                Text((pane ?? .overview).rawValue).font(.largeTitle.bold())
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
              }
              switch pane ?? .overview {
              case .overview: EmptyView()
              case .applications: applications
              case .subscriptions: subscriptions
              case .network: network
              case .core: core
              case .connections: connections
              case .general: general
              }
            }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }.background(Color(nsColor: .windowBackgroundColor)).disabled(model.busy || !model.ready)
    }.navigationSplitViewStyle(.balanced)
      .confirmationDialog(
        "开启\(model.routingModeLabel)？", isPresented: $model.needsSystemProxyConfirmation,
        titleVisibility: .visible
      ) {
        Button("备份原配置并开启") { model.confirmProxyStart() }
        Button("试用 30 秒后请求恢复") { model.confirmProxyStart(testOnly: true) }
        Button("取消", role: .cancel) {}
      } message: {
        Text(
          "\(model.routingExplanation)\n\n将当前网络位置中 Wi-Fi / 以太网的 HTTP、HTTPS、SOCKS 代理临时指向本机 Mihomo，并关闭 PAC 自动代理开关。原值会先备份，关闭时恢复；其他软件后续修改的设置会保留。开启与恢复都可能要求管理员授权，不能保证 30 秒内完成恢复。不会创建 TUN 或修改路由、DNS。"
        )
      }
      .confirmationDialog(
        "跳过此节点的 TLS 证书校验？", isPresented: $confirmsTLSException,
        titleVisibility: .visible, presenting: pendingTLSException
      ) { approval in
        Button("跳过校验", role: .destructive) {
          model.setTLSVerificationException(for: approval.node, matching: approval.id, enabled: true)
        }
        Button("取消", role: .cancel) {}
      } message: { approval in
        Text("用于「\(approval.node)」。连接仍会加密，但无法验证代理服务器的身份。下次启动代理时生效。")
      }
  }
  private var overview: some View {
    ProxyOverview(
      active: model.isCoreRunning, busy: model.busy, status: model.compactStatus,
      selected: model.selectedNode, nodes: model.nodeNames, delay: model.delays[model.selectedNode],
      toggle: { if model.isCoreRunning { model.stop() } else { model.launchChatGPT() } },
      select: { model.select($0) })
  }
  private var applications: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("专用启动目前适配已验证安装身份的 ChatGPT。此列表同时保留旧版实验性系统代理规则；添加其他应用不会自动注入启动参数。修改规则前须退出专用启动的 ChatGPT。")
        .foregroundStyle(
          .secondary)
      HStack {
        Button("添加应用…", systemImage: "plus") { model.addApplication() }
        Button("刷新路径与进程", systemImage: "arrow.clockwise") { model.scanApplications() }
      }
      ForEach(model.settings.applications) { app in
        GroupBox {
          VStack(alignment: .leading, spacing: 12) {
            HStack {
              AppIcon(path: app.bundlePath)
              VStack(alignment: .leading) {
                Text(app.name).font(.headline)
                Text(app.bundleIdentifier).font(.caption).foregroundStyle(.secondary).textSelection(
                  .enabled)
              }
              Spacer()
              Toggle(
                "启用规则",
                isOn: Binding(
                  get: { app.enabled }, set: { model.updateApplication(app.id, enabled: $0) })
              ).labelsHidden()
              Button(role: .destructive) {
                model.updateApplication(app.id, remove: true)
              } label: {
                Image(systemName: "trash")
              }.buttonStyle(.borderless).help("移除此应用")
            }
            Picker(
              "连接策略",
              selection: Binding(
                get: { app.route }, set: { model.updateApplication(app.id, route: $0) })
            ) { ForEach(AppRoute.allCases, id: \.self) { Text(routeLabel($0)).tag($0) } }
            .pickerStyle(.segmented)
            Text(app.bundlePath).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            DisclosureGroup(
              "\(app.executablePaths.count) 个可执行路径 · \(model.connections.filter { $0.matches(app) }.count) 个当前连接"
            ) {
              VStack(alignment: .leading, spacing: 8) {
                ForEach(app.executablePaths, id: \.self) { path in
                  VStack(alignment: .leading, spacing: 3) {
                    Text(path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    if let live = model.running.first(where: { $0.path == path }) {
                      Text("运行中 · PID \(live.id)").font(.caption2).foregroundStyle(.secondary)
                    }
                  }
                }
              }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
          }.padding(8)
        }
      }
      if model.settings.applications.isEmpty {
        ContentUnavailableView(
          "尚无应用", systemImage: "app.dashed",
          description: Text("从 /Applications 选择应用以读取真实 Bundle 和可执行路径。"))
      }
      Text("共享的系统 WebKit 进程不会自动归给 Safari。若连接元数据没有可证明的应用归属，将使用未知进程策略；不能用域名规则代替。").font(.caption)
        .foregroundStyle(.secondary)
    }
  }
  private var subscriptions: some View {
    VStack(alignment: .leading, spacing: 18) {
      GroupBox("导入订阅") {
        VStack(alignment: .leading, spacing: 12) {
          SecureField("HTTPS 订阅地址", text: $model.subscriptionURL).textFieldStyle(.roundedBorder)
          HStack {
            Button("从 HTTPS 导入") { model.importURL() }.disabled(model.subscriptionURL.isEmpty)
            Button("本地 YAML…") { model.importLocal() }
            Spacer()
            Button("更新订阅") { model.refreshSubscription() }.disabled(model.subscription?.url == nil)
          }
          Text(
            "凭据加密保存，密钥存放在钥匙串中。支持 Mihomo 内联节点及 select、url-test、fallback 分组，忽略订阅中的分流、DNS、TUN 等顶层设置。"
          ).font(.caption)
            .foregroundStyle(.secondary)
        }.padding(8)
      }
      if let notice = model.notice {
        Label(notice, systemImage: "checkmark.circle").font(.callout).foregroundStyle(.secondary)
      }
      if let record = model.subscription {
        if record.snapshot.groups.contains(where: { $0["type"] != .string("select") }) {
          Text(
            model.settings.automaticLatencyTests
              ? "自动分组会在启动核心时探测组内节点，之后每 10 分钟按需测试。"
              : "自动测速未开启：url-test / fallback 分组以手动选择运行，可在通用设置中开启自动测试。"
          )
          .font(.caption).foregroundStyle(.secondary)
        }
        HStack {
          Text("更新于 \(record.snapshot.importedAt.formatted())").font(.caption).foregroundStyle(
            .secondary)
          Spacer()
          Button("删除订阅", role: .destructive) { model.removeSubscription() }
        }
        Picker(
          "自动更新",
          selection: Binding(
            get: { model.settings.updateIntervalHours }, set: { model.saveOptions(hours: $0) })
        ) {
          Text("关闭").tag(0)
          Text("每 6 小时").tag(6)
          Text("每 24 小时").tag(24)
          Text("每 72 小时").tag(72)
        }.disabled(record.url == nil)
        HStack {
          Picker("当前选择", selection: Binding(get: { model.selectedNode }, set: { model.select($0) }))
          { ForEach(model.nodeNames, id: \.self) { Text($0).tag($0) } }
          Button("测试延迟") { model.testLatency() }.disabled(!model.isCoreRunning)
        }
        if let id = record.snapshot.tlsVerificationExceptionID(for: model.selectedNode) {
          tlsVerificationToggle(node: model.selectedNode, id: id)
        }
        Text("延迟测试通过所选节点请求 gstatic 的 HTTPS 测试地址，需要先启动诊断核心。").font(.caption).foregroundStyle(
          .secondary)
        ForEach(record.snapshot.nodeNames, id: \.self) { node in
          HStack {
            Image(systemName: node == model.selectedNode ? "checkmark.circle.fill" : "circle")
              .foregroundStyle(.tint)
            Text(node)
            Spacer()
            if let value = model.delays[node] { Text("\(value) ms").monospacedDigit() }
            Button("选择") { model.select(node) }.buttonStyle(.borderless)
          }.padding(.vertical, 4)
          Divider()
        }
        ForEach(record.snapshot.groupNames, id: \.self) { group in
          GroupBox("订阅代理组 · \(group)") {
            if let state = model.groupStates[group], let all = state.all {
              Picker(
                "组内节点",
                selection: Binding(
                  get: { state.now ?? all.first ?? "" }, set: { model.selectGroup(group, node: $0) }
                )
              ) { ForEach(all, id: \.self) { Text($0).tag($0) } }
            } else {
              Text("启动诊断核心后可查看和切换组内节点。").foregroundStyle(.secondary).font(.caption)
            }
          }
        }
      } else {
        ContentUnavailableView(
          "等待真实节点", systemImage: "network", description: Text("不会生成演示节点或虚构延迟。导入订阅后可做实际节点测试。"))
      }
    }
  }
  private func tlsVerificationToggle(node: String, id: String) -> some View {
    Toggle(
      "跳过 TLS 证书校验",
      isOn: Binding(
        get: { model.settings.tlsVerificationExceptions?.contains(id) == true },
        set: { enabled in
          if enabled {
            pendingTLSException = (node, id)
            confirmsTLSException = true
          } else {
            model.setTLSVerificationException(for: node, matching: id, enabled: false)
          }
        })
    )
    .toggleStyle(.switch)
    .help("仅用于当前选择的节点，下次启动代理时生效。")
  }
  private var network: some View {
    VStack(alignment: .leading, spacing: 18) {
      GroupBox("当前推荐：ChatGPT 专用启动") {
        Text(
          "仅本次启动接收代理参数和环境变量。其他应用不受 AppProxy 配置；若已有 Clash 系统代理，仍遵循其原设置。专用入口不依赖进程归属识别。忽略启动参数或环境变量的组件可能直连，不能保证任意流量均被代理。"
        )
        .padding(8)
      }
      Text("以下为旧版系统代理实验设置；本机已复现来源识别失败，不推荐用于 ChatGPT。专用启动不使用这些设置。")
        .foregroundStyle(.secondary)
      routingPicker
      Text(model.routingExplanation).foregroundStyle(.secondary)
      GroupBox("默认分流") {
        VStack(alignment: .leading, spacing: 10) {
          Label("选中的应用 → 所选代理节点", systemImage: "app.connected.to.app.below.fill")
          Label("其他已识别应用 → DIRECT", systemImage: "arrow.right")
          Label("全局模式 → 所有进入本机代理的连接使用所选节点", systemImage: "network")
        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
      }
      Picker(
        "无法识别来源的连接",
        selection: Binding(
          get: { model.settings.unknownProcessPolicy }, set: { model.saveOptions(unknown: $0) })
      ) {
        Text("DIRECT · 默认，可能导致目标应用直连").tag(UnknownProcessPolicy.direct)
        Text("REJECT · 可能影响系统服务").tag(UnknownProcessPolicy.reject)
      }
      Text("以上未知来源策略仅在按应用模式生效；全局模式会将所有进入本机代理的连接交给所选节点。").font(.caption).foregroundStyle(.secondary)
      GroupBox("系统代理与应用识别") {
        Text(
          "只有遵循 macOS 代理设置的应用会进入本机 Mihomo。按应用模式依赖进程路径识别，系统共享网络进程可能无法归属；不能保证严格的按应用隔离。DIRECT 表示本机 Mihomo 直连出站。全局模式不使用应用列表规则。"
        ).frame(
          maxWidth: .infinity, alignment: .leading
        ).padding(8)
      }
      GroupBox("协议覆盖范围") {
        VStack(alignment: .leading, spacing: 10) {
          Text("此构建保留系统 DNS，不能保证 DNS 不泄漏。系统 DNS 查询通常由共享 resolver 发起，不能可靠按应用归属。")
          Text(
            "HTTP / HTTPS CONNECT 与 SOCKS5 是本机入口。忽略系统代理的应用、普通 UDP / QUIC 不会自动被接管；只有显式使用 SOCKS UDP 的客户端可能转发 UDP。IPv6 目标由客户端与节点能力决定。"
          )
        }.font(.callout).foregroundStyle(.secondary).padding(8)
      }
    }
  }
  private var routingPicker: some View {
    Picker(
      "系统代理分流方式",
      selection: Binding<Bool?>(
        get: { model.settings.systemProxyRouteAll },
        set: { if let value = $0 { model.saveOptions(routeAll: value) } })
    ) {
      if model.settings.systemProxyRouteAll == nil {
        Text("请选择分流范围…").tag(Optional<Bool>.none)
      }
      Text("系统全局代理 · 所有遵循系统代理的应用").tag(Optional(true))
      Text("按应用规则 · 实验性，可能无法识别来源").tag(Optional(false))
    }
  }
  private var core: some View {
    VStack(alignment: .leading, spacing: 18) {
      GroupBox("官方 Mihomo 内核") {
        VStack(alignment: .leading, spacing: 10) {
          LabeledContent("状态", value: model.coreState.label)
          if let progress = model.coreProgress {
            Text(progress).font(.callout).foregroundStyle(.secondary)
          }
          Text(model.coreVersion).font(.system(.caption, design: .monospaced)).textSelection(
            .enabled)
          Text(model.coreURL.path).font(.caption).foregroundStyle(.secondary).textSelection(
            .enabled)
          HStack {
            Button("启动诊断核心") { model.startDiagnostic() }.disabled(model.isCoreRunning)
            Button("测试专用入口") { model.startApplicationListenerDiagnostic() }.disabled(
              model.isCoreRunning)
            Button("停止") { model.stop() }.disabled(!model.isCoreRunning)
          }
          Text("诊断模式没有 TUN 或代理监听端口，只开放带随机认证的本机 Controller；不会接管 ChatGPT 或其他应用。").font(.caption)
            .foregroundStyle(.secondary)
        }.padding(8)
      }
      DisclosureGroup("旧版系统代理 · 实验性，本机来源识别已知失效") {
        VStack(alignment: .leading, spacing: 10) {
          Text("无 TUN、无常驻 root 服务。macOS 可能要求管理员授权修改网络代理设置。开启前备份原值，关闭时恢复属于本会话的设置。").font(.caption)
            .foregroundStyle(.secondary)
          HStack {
            Button(model.isProxy ? "关闭并恢复" : "开启系统代理…") {
              if model.isProxy { model.stop() } else { model.requestProxy() }
            }
            if let port = model.systemProxyPort {
              Text("127.0.0.1:\(String(port))").font(.system(.caption, design: .monospaced))
            }
          }
          if let notice = model.notice { Text(notice).font(.caption) }
        }.padding(8)
      }
      GroupBox("网络冲突检查") {
        Text(model.diagnostics).frame(maxWidth: .infinity, alignment: .leading).padding(8)
      }
      Button("恢复原系统代理并停止自身核心", systemImage: "stethoscope") { model.recover() }
      Text(
        "恢复逐项检查配置归属：其他软件后续修改的代理会保留。主界面异常退出时由独立监护进程恢复；若监护进程也被强杀，下次启动可使用此按钮恢复。不会重置 DNS、路由或停止其他代理软件。"
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      Link("Mihomo 官方源码与发布", destination: URL(string: "https://github.com/MetaCubeX/mihomo")!)
    }
  }
  private var connections: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("最多保留 200 条已观察连接，仅存内存，停止后保留至下一次启动核心。历史记录不表示连接仍活动；未拨通的请求可能只出现在内核记录中。").foregroundStyle(
        .secondary)
      if model.connectionHistory.entries.isEmpty {
        ContentUnavailableView(
          "暂无真实应用连接", systemImage: "point.3.connected.trianglepath.dotted",
          description: Text("不会用应用列表或开关状态推断代理已成功。"))
      }
      ForEach(model.connectionHistory.entries) { observation in
        let connection = observation.connection
        GroupBox {
          VStack(alignment: .leading, spacing: 6) {
            Text(
              "\(observation.lastSeen.formatted(date: .omitted, time: .standard)) · \(model.connectionHistory.activeIDs.contains(connection.id) ? "采样时活动" : "历史记录")"
            )
            .font(.caption).foregroundStyle(.secondary)
            Text(
              connection.metadata.host?.isEmpty == false
                ? connection.metadata.host! : (connection.metadata.destinationIP ?? "未知目标")
            ).font(.headline)
            Text(
              connection.metadata.processPath?.isEmpty == false
                ? connection.metadata.processPath! : "进程来源未知"
            ).font(.caption).textSelection(.enabled)
            Text(
              "\(connection.metadata.network ?? "?") · \(connection.rule) · \(connection.chains.joined(separator:" ← "))"
            ).font(.system(.caption, design: .monospaced))
          }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
      }
      Divider()
      Text("内核分流记录与告警 · 仅内存保留").font(.headline)
      if model.coreLogs.isEmpty { Text("暂无内核记录。").font(.caption).foregroundStyle(.secondary) }
      ForEach(model.coreLogs.reversed()) { entry in
        Text("[\(entry.level)] \(entry.message)").font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
      }
      Divider()
      HStack {
        Text("本次会话事件").font(.headline)
        Spacer()
        Button("清空事件") { model.events = [] }
      }
      Text("最多保留 200 条内存事件；不保存原始订阅或核心请求日志。").font(.caption).foregroundStyle(.secondary)
      ForEach(Array(model.events.enumerated()), id: \.offset) { _, event in
        Text(event).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
      }
    }
  }
  private var general: some View {
    VStack(alignment: .leading, spacing: 20) {
      Toggle(
        "登录时启动 AppProxy", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
      Text("登录后仅打开界面，不自动接管网络。").font(.caption).foregroundStyle(.secondary)
      Toggle(
        "自动测试延迟（含订阅自动分组）",
        isOn: Binding(
          get: { model.settings.automaticLatencyTests }, set: { model.saveOptions(autoLatency: $0) }
        ))
      Text("开启后，启动核心时会探测自动组内节点，并每 10 分钟按需测试。关闭时自动组以手动选择运行。修改此设置会停止当前核心。").font(.caption)
        .foregroundStyle(.secondary)
      Divider()
      Text("AppProxy \(model.appVersion) · 专用启动预览").font(.headline)
      Text("SwiftUI 原生界面，Mihomo 官方内核。专用启动通过公开启动接口向 ChatGPT 传入代理设置，不提供系统级按应用网络隔离。").foregroundStyle(
        .secondary)
      Text("GPL-3.0 · 本软件不提供担保。Yams / LibYAML 及 Mihomo 的第三方许可证随项目提供。")
      Link("GPL-3.0 许可证", destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!)
      Link("Yams 源码", destination: URL(string: "https://github.com/jpsim/Yams")!)
    }
  }
}
