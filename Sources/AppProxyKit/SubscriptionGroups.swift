import Foundation

/// A bounded DAG of remote nodes/groups only; no DIRECT/PASS or provider/file capabilities.
enum SubscriptionGroups {
  static let testURL = "https://www.gstatic.com/generate_204"
  static func parse(_ input: JSONValue?, nodeNames: Set<String>) throws -> [[String: JSONValue]] {
    guard let input else { return [] }
    guard let items = input.array, items.count <= 100 else {
      throw AppProxyError("代理组格式无效或超过 100 个。")
    }
    let permitted: Set<String> = [
      "name", "type", "proxies", "url", "interval", "tolerance", "lazy",
      "timeout", "expected-status", "disable-udp", "hidden", "icon", "empty-fallback",
    ]
    var groups: [[String: JSONValue]] = []
    var byName: [String: [String]] = [:]
    for item in items {
      guard let group = item.object, let name = group["name"]?.string,
        let type = group["type"]?.string, ["select", "url-test", "fallback"].contains(type),
        Set(group.keys).isSubset(of: permitted), let members = group["proxies"]?.array,
        !members.isEmpty, members.count <= 1000, members.allSatisfy({ $0.string != nil })
      else { throw AppProxyError("代理组支持 select、url-test、fallback 和明确的节点/组引用；不接受 provider 或权限字段。") }
      try SubscriptionImporter.validateName(name)
      guard !nodeNames.contains(name), byName[name] == nil else { throw AppProxyError("代理组名称重复。") }
      byName[name] = members.compactMap(\.string)
      var safe: [String: JSONValue] = [
        "name": .string(name), "type": .string(type),
        "proxies": .array(members), "empty-fallback": .string("REJECT"),
      ]
      if let disabled = group["disable-udp"] {
        guard disabled.bool != nil else { throw AppProxyError("代理组 UDP 设置必须为布尔值。") }
        safe["disable-udp"] = disabled
      }
      if let fallback = group["empty-fallback"], fallback != .string("REJECT") {
        throw AppProxyError("代理组为空时必须拒绝连接，不能回落 DIRECT。")
      }
      if type != "select" {
        // Test destinations and probe frequency are app-owned. Ignore subscription URLs/tokens.
        safe["url"] = .string(testURL)
        safe["interval"] = .number(600)
        safe["timeout"] = .number(5000)
        safe["lazy"] = .bool(true)
        safe["expected-status"] = .string("204")
        if let tolerance = group["tolerance"] {
          guard case .number(let value) = tolerance, value.rounded() == value,
            (0...1000).contains(value)
          else { throw AppProxyError("自动测速容差无效。") }
          if type == "url-test" { safe["tolerance"] = tolerance }
        }
      }
      groups.append(safe)
    }
    var visiting = Set<String>()
    var heights: [String: Int] = [:]
    func visit(_ name: String) throws -> Int {
      guard !visiting.contains(name) else { throw AppProxyError("代理组循环引用或嵌套超过 16 层。") }
      if nodeNames.contains(name) { return 0 }
      if let height = heights[name] { return height }
      guard let members = byName[name] else { throw AppProxyError("代理组引用了未知节点、系统出站或未导入的组。") }
      visiting.insert(name)
      var height = 0
      for member in members { height = max(height, try visit(member) + 1) }
      guard height <= 16 else { throw AppProxyError("代理组循环引用或嵌套超过 16 层。") }
      visiting.remove(name)
      heights[name] = height
      return height
    }
    for name in byName.keys { _ = try visit(name) }
    return groups
  }
}
