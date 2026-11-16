import AppKit
import AppProxyKit
import SwiftUI

@main struct AppProxyApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
  @State private var model = AppModel()
  var body: some Scene {
    Window("AppProxy", id: "settings") {
      AppWindow(model: model, appDelegate: appDelegate)
    }.defaultSize(width: 820, height: 600)
    MenuBarExtra("AppProxy", systemImage: "app.connected.to.app.below.fill") {
      MenuPanel(model: model)
    }.menuBarExtraStyle(.window)
  }
}

private struct AppWindow: View {
  @Bindable var model: AppModel
  let appDelegate: AppDelegate
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    SettingsView(model: model)
      .frame(minWidth: 740, minHeight: 520)
      .alert(
        "操作未完成",
        isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })
      ) {
        Button("好") { model.error = nil }
      } message: {
        Text(model.error ?? "")
      }
      .onAppear {
        appDelegate.prepareForTermination = { await model.prepareToQuit() }
        appDelegate.reopenMainWindow = {
          openWindow(id: "settings")
          NSApplication.shared.activate(ignoringOtherApps: true)
        }
      }
  }
}

struct MenuPanel: View {
  @Bindable var model: AppModel
  @Environment(\.openWindow) private var openWindow
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack {
        Text("AppProxy").font(.headline)
        Spacer()
        ProxyStatus(text: model.compactStatus, active: model.isApplicationProxy || model.isProxy)
      }
      ProxyPowerButton(active: model.isCoreRunning, busy: model.busy, compact: true) {
        if model.isCoreRunning { model.stop() } else { model.launchChatGPT() }
      }.frame(maxWidth: .infinity).padding(.vertical, 8).disabled(!model.ready)
      if let error = model.error {
        Text(error).font(.caption).foregroundStyle(.red).fixedSize(
          horizontal: false, vertical: true)
      }
      ProxyNodePicker(
        selected: model.selectedNode, nodes: model.nodeNames,
        delay: model.delays[model.selectedNode], select: { model.select($0) }
      )
      .disabled(model.busy || !model.ready)
      HStack {
        Text("应用").font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button {
          model.addApplication()
        } label: {
          Image(systemName: "plus")
        }
        .buttonStyle(.borderless).help("添加应用").disabled(model.busy || !model.ready)
      }
      if model.settings.applications.isEmpty {
        Text("尚未检测到 ChatGPT，请添加应用。").font(.callout).foregroundStyle(.secondary)
      }
      ForEach(model.settings.applications.prefix(3)) { app in
        HStack(spacing: 9) {
          AppIcon(path: app.bundlePath, size: 24)
          Text(app.name).lineLimit(1)
          Spacer()
          Text(app.enabled ? routeLabel(app.route) : "DIRECT").font(.caption).foregroundStyle(
            .secondary)
        }
      }
      Divider()
      HStack {
        Button {
          openWindow(id: "settings")
          NSApplication.shared.activate(ignoringOtherApps: true)
        } label: {
          Label("设置", systemImage: "gearshape")
        }
        Spacer()
        if model.busy { ProgressView().controlSize(.small) }
        Button("退出") { model.quit() }
      }
    }.padding(20).frame(width: 310)
      .onChange(of: model.needsSystemProxyConfirmation) { _, show in
        if show {
          openWindow(id: "settings")
          NSApplication.shared.activate(ignoringOtherApps: true)
        }
      }
  }
}

func routeLabel(_ route: AppRoute) -> String {
  switch route {
  case .proxy: "代理节点"
  case .direct: "DIRECT"
  case .reject: "拒绝连接"
  }
}
struct AppIcon: View {
  let path: String
  var size: CGFloat = 32
  var body: some View {
    Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().interpolation(.high).frame(
      width: size, height: size)
  }
}
