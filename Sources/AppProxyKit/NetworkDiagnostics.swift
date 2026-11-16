import Foundation
import SystemConfiguration

public struct NetworkDiagnostics: Sendable {
  public var inspectionComplete: Bool
  public var activeVPN: Bool
  public var activeNetworkExtension: Bool
  public var systemProxyEnabled: Bool
  public var summary: String
  public static func inspect() async -> NetworkDiagnostics {
    let rawProxy = SCDynamicStoreCopyProxies(nil)
    let proxy = (rawProxy as? [String: Any]) ?? [:]
    let keys = [
      "HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable",
      "ProxyAutoDiscoveryEnable",
    ]
    let enabled = keys.contains { (proxy[$0] as? NSNumber)?.boolValue == true }
    let vpn = try? await ProcessRunner.run(
      URL(fileURLWithPath: "/usr/sbin/scutil"), arguments: ["--nc", "list"])
    let extensions = try? await ProcessRunner.run(
      URL(fileURLWithPath: "/usr/bin/systemextensionsctl"), arguments: ["list"])
    let complete = rawProxy != nil && vpn?.code == 0 && extensions?.code == 0
    let activeVPN = vpn?.output.contains("(Connected)") == true
    let hasExtension = extensions?.output.contains("network_extension") == true
    var lines = [enabled ? "系统代理已启用。开启 AppProxy 时会先备份原值，关闭后按会话归属恢复。" : "未检测到已启用的系统代理。"]
    if activeVPN { lines.append("检测到已连接的 VPN，可能影响节点出口与可用性。") }
    if hasExtension { lines.append("存在网络系统扩展；安装状态不等于正在接管流量，请检查系统网络设置。") }
    lines.append("系统代理模式不创建 TUN、不修改路由或 DNS，不会停止其他代理软件。")
    return .init(
      inspectionComplete: complete, activeVPN: activeVPN,
      activeNetworkExtension: hasExtension
        && extensions?.output.contains("[activated enabled]") == true, systemProxyEnabled: enabled,
      summary: lines.joined(separator: "\n"))
  }
}
