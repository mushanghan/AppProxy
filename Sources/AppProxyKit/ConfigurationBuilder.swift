import Foundation

public enum ConfigurationBuilder {
  public static let proxyGroup = "APP-PROXY"
  /// TUN configuration can be reviewed/test-validated, but never started by the unprivileged backend.
  public static func build(
    settings: Settings, subscription: SubscriptionSnapshot?, secret: String, port: Int,
    corePath: String, tun: Bool = false, tunDevice: String = "", mixedPort: Int = 0,
    routeAll: Bool = false, applicationListener: Bool = false
  ) throws -> Data {
    let routeAll = routeAll || applicationListener
    guard secret.count >= 32, (1024...65535).contains(port),
      mixedPort == 0 || ((1025...65535).contains(mixedPort) && mixedPort != port),
      !(tun && mixedPort != 0), !routeAll || subscription?.proxies.isEmpty == false
    else {
      throw AppProxyError("Controller 参数无效。")
    }
    var rules: [String] = []
    try validatePath(corePath)
    if !applicationListener { rules.append(pathRule(corePath, destination: "DIRECT")) }
    var owners: [String: UUID] = [:]
    for app in settings.applications where app.enabled && !routeAll {
      let destination: String
      switch app.route {
      case .direct: destination = "DIRECT"
      case .reject: destination = "REJECT"
      case .proxy:
        guard subscription?.proxies.isEmpty == false else { throw AppProxyError("请先导入真实代理节点。") }
        destination = proxyGroup
      }
      guard !app.executablePaths.isEmpty else { throw AppProxyError("应用尚未发现可执行路径，请重新扫描。") }
      for path in app.executablePaths.sorted() {
        try validatePath(path)
        guard path != corePath, owners[path] == nil else {
          throw AppProxyError("不同应用存在重复进程路径，请检查应用身份。")
        }
        owners[path] = app.id
        rules.append(pathRule(path, destination: destination))
        // Mihomo skips a matched rule if the selected outbound does not support UDP.
        if app.route == .proxy { rules.append(pathRule(path, destination: "REJECT")) }
      }
    }
    if !routeAll, settings.unknownProcessPolicy == .reject {
      rules.append("PROCESS-PATH-REGEX,^$,REJECT")
    }
    rules.append(routeAll ? "MATCH,\(proxyGroup)" : "MATCH,DIRECT")
    if routeAll { rules.append("MATCH,REJECT") }
    var groups = subscription?.groups ?? []
    for index in groups.indices {
      if !settings.automaticLatencyTests, groups[index]["type"] != .string("select") {
        groups[index]["type"] = .string("select")
        for key in ["url", "interval", "timeout", "lazy", "expected-status", "tolerance"] {
          groups[index][key] = nil
        }
      }
      if let name = groups[index]["name"]?.string,
        let selected = settings.groupSelections[name],
        var choices = groups[index]["proxies"]?.array,
        let position = choices.firstIndex(of: .string(selected))
      {
        choices.remove(at: position)
        choices.insert(.string(selected), at: 0)
        groups[index]["proxies"] = .array(choices)
      }
    }
    if let sub = subscription, !sub.proxies.isEmpty {
      let names = sub.nodeNames + sub.groupNames
      // Selected entry is explicitly placed first. No cached selection can override local settings.
      var choices = names
      if let selected = settings.selectedNode, let i = choices.firstIndex(of: selected) {
        choices.remove(at: i)
        choices.insert(selected, at: 0)
      }
      groups.append([
        "name": .string(proxyGroup), "type": .string("select"),
        "proxies": .array(choices.map(JSONValue.string)),
      ])
    }
    let exceptions = tun ? [] : settings.tlsVerificationExceptions ?? []
    let proxies = (subscription?.proxies ?? []).map { proxy -> JSONValue in
      var outbound = proxy
      outbound["skip-cert-verify"] = nil
      if !exceptions.isEmpty,
        let id = SubscriptionSnapshot.tlsVerificationExceptionID(for: proxy), exceptions.contains(id)
      {
        outbound["skip-cert-verify"] = .bool(true)
      }
      return .object(outbound)
    }
    let root: [String: JSONValue] = [
      "mode": .string("rule"), "log-level": .string("warning"), "allow-lan": .bool(false),
      "bind-address": .string("127.0.0.1"),
      "mixed-port": .number(Double(mixedPort)), "port": .number(0), "socks-port": .number(0),
      "redir-port": .number(0), "tproxy-port": .number(0),
      "external-controller": .string("127.0.0.1:\(port)"), "secret": .string(secret),
      "external-controller-cors": .object([
        "allow-origins": .array([]), "allow-private-network": .bool(false),
      ]),
      "find-process-mode": .string(routeAll ? "off" : "always"), "ipv6": .bool(true), "geodata-mode": .bool(false),
      "geo-auto-update": .bool(false),
      "profile": .object(["store-selected": .bool(false), "store-fake-ip": .bool(false)]),
      "dns": .object(["enable": .bool(false)]),
      "tun": .object([
        "enable": .bool(tun), "device": .string(tunDevice), "stack": .string("system"),
        "auto-route": .bool(tun),
        "auto-detect-interface": .bool(tun),
        "dns-mode": .string("disabled"), "dns-hijack": .array([]),
        "inet4-address": .array([.string("198.18.0.1/30")]),
        "inet6-address": .array([.string("fdfe:dcba:9876::1/126")]), "mtu": .number(1500),
      ]),
      "proxies": .array(proxies),
      "proxy-groups": .array(groups.map(JSONValue.object)),
      "rules": .array(rules.map(JSONValue.string)),
    ]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(root)
  }
  // Mihomo PROCESS-PATH uses EqualFold. Anchored regex opts out of its default
  // IgnoreCase so a distinct executable on a case-sensitive volume cannot match.
  static func pathRule(_ path: String, destination: String) -> String {
    "PROCESS-PATH-REGEX,(?-i)\\A\(NSRegularExpression.escapedPattern(for:path))\\z,\(destination)"
  }
  static func validatePath(_ path: String) throws {
    guard path.hasPrefix("/"), path.count < 4096,
      path.rangeOfCharacter(from: CharacterSet(charactersIn: ",\n\r").union(.controlCharacters))
        == nil
    else {
      throw AppProxyError("可执行路径含不安全的规则分隔符。")
    }
  }
}
