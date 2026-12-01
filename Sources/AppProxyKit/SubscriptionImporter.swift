import Foundation
import Yams

/// Does not pass any untrusted configuration through to Mihomo.
public enum SubscriptionImporter {
  public static let maximumBytes = 2 * 1024 * 1024
  static let protocols: Set<String> = [
    "ss", "vmess", "vless", "trojan", "hysteria2", "tuic", "socks5", "http", "anytls",
  ]
  static let scalarKeys: Set<String> = [
    "name", "type", "server", "port", "password", "username", "uuid", "cipher", "alterId", "udp",
    "tls", "servername", "sni", "client-fingerprint", "fingerprint", "network", "flow",
    "packet-encoding", "obfs", "obfs-password", "up", "down", "congestion-controller",
    "disable-sni", "reduce-rtt", "udp-relay-mode", "heartbeat-interval", "request-timeout",
    "max-open-streams", "max-udp-relay-packet-size", "ip-version", "tfo", "mptcp",
    "skip-cert-verify",
    "idle-session-check-interval", "idle-session-timeout", "min-idle-session", "disable-reuse",
  ]
  static let nestedKeys: [String: Set<String>] = [
    "ws-opts": ["path", "headers", "max-early-data", "early-data-header-name"],
    "grpc-opts": ["grpc-service-name"], "h2-opts": ["host", "path"],
    "reality-opts": ["public-key", "short-id"], "http-opts": ["method", "path", "headers"],
  ]
  public static func parse(_ data: Data) throws -> SubscriptionSnapshot {
    guard data.count <= maximumBytes, let text = String(data: data, encoding: .utf8) else {
      throw AppProxyError("订阅必须为不超过 2 MiB 的 UTF-8 YAML。")
    }
    let compact = text.filter { !$0.isWhitespace }
    if let decoded = Data(base64Encoded: compact),
      String(decoding: decoded.prefix(512), as: UTF8.self).contains("://")
    {
      throw AppProxyError("服务器返回了 Base64 通用节点链接，请使用 Clash / Mihomo 格式的订阅。")
    }
    try YAMLPreflight.validate(data)
    let root: Node
    do {
      guard let node = try Yams.compose(yaml: text) else { throw AppProxyError("订阅为空。") }
      root = node
    } catch { throw AppProxyError("YAML 解析失败；为保护凭据，不显示原文。") }
    var count = 0
    try validateTree(root, depth: 0, count: &count)
    guard let obj = root.any as? [String: Any] else { throw AppProxyError("订阅顶层必须为映射。") }
    let encoded: Data
    do { encoded = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) } catch {
      throw AppProxyError("订阅包含不支持的 YAML 数据类型。")
    }
    let values = try JSONDecoder().decode([String: JSONValue].self, from: encoded)
    guard let input = values["proxies"]?.array, !input.isEmpty, input.count <= 1000 else {
      throw AppProxyError("需要 1–1000 个内联 proxies 节点；暂不支持 provider-only 订阅。")
    }
    var proxies: [[String: JSONValue]] = []
    var names = Set<String>()
    for item in input {
      guard var node = item.object, let name = node["name"]?.string,
        let type = node["type"]?.string,
        protocols.contains(type), let server = node["server"]?.string, !server.isEmpty,
        server.count <= 253
      else {
        throw AppProxyError(
          "节点结构或协议不受支持。支持 ss/vmess/vless/trojan/hysteria2/tuic/socks5/http/anytls。")
      }
      try validateName(name)
      guard names.insert(name).inserted else { throw AppProxyError("订阅节点名称重复。") }
      guard case .number(let port) = node["port"], port.rounded() == port,
        (1...65535).contains(port)
      else { throw AppProxyError("节点端口无效。") }
      for (key, value) in node {
        if scalarKeys.contains(key) {
          guard value.object == nil, value.array == nil else { throw AppProxyError("节点字段类型无效。") }
        } else if key == "alpn" {
          guard let a = value.array, a.count <= 16, a.allSatisfy({ $0.string != nil }) else {
            throw AppProxyError("ALPN 格式无效。")
          }
        } else if let allowed = nestedKeys[key], let nested = value.object {
          guard Set(nested.keys).isSubset(of: allowed) else { throw AppProxyError("传输参数含未允许的字段。") }
          for (k, v) in nested {
            if k == "headers" {
              guard let h = v.object, h.count <= 32,
                h.values.allSatisfy({
                  $0.string != nil || ($0.array?.allSatisfy { $0.string != nil } == true)
                })
              else { throw AppProxyError("传输请求头格式无效。") }
            } else if let a = v.array {
              guard a.count <= 32, a.allSatisfy({ $0.string != nil }) else {
                throw AppProxyError("传输参数数组无效。")
              }
            } else if v.object != nil {
              throw AppProxyError("传输参数不允许深层对象。")
            }
          }
        } else {
          throw AppProxyError("节点含未允许的字段。文件、插件、拨号链及权限配置不被接受。")
        }
      }
      // A subscription may suggest a bypass, but only local settings may enable it.
      if let preference = node.removeValue(forKey: "skip-cert-verify"), preference.bool == nil {
        throw AppProxyError("节点的 TLS 证书校验选项必须为布尔值。")
      }
      proxies.append(node)
    }
    let groups = try SubscriptionGroups.parse(values["proxy-groups"], nodeNames: names)
    return SubscriptionSnapshot(
      proxies: proxies, groups: groups,
      ignoredSections: values.keys.filter { !["proxies", "proxy-groups"].contains($0) }.sorted())
  }
  public static func validateName(_ name: String) throws {
    let reserved: Set<String> = [
      "DIRECT", "REJECT", "REJECT-DROP", "GLOBAL", "COMPATIBLE", "PASS", "APP-PROXY",
    ]
    guard !name.isEmpty, name.count <= 128, !reserved.contains(name.uppercased()),
      name.rangeOfCharacter(from: CharacterSet(charactersIn: ",\n\r()").union(.controlCharacters))
        == nil
    else { throw AppProxyError("节点或组名称含保留字或规则分隔符。") }
  }
  static func validateTree(_ node: Node, depth: Int, count: inout Int) throws {
    count += 1
    guard depth <= 16, count <= 50000 else { throw AppProxyError("YAML 层级或节点数量超限。") }
    if let map = node.mapping {
      var keys = Set<String>()
      for (k, v) in map {
        guard let key = k.string, keys.insert(key).inserted else {
          throw AppProxyError("YAML 映射键必须为不重复的字符串。")
        }
        try validateTree(v, depth: depth + 1, count: &count)
      }
    } else if let seq = node.sequence {
      for v in seq { try validateTree(v, depth: depth + 1, count: &count) }
    } else if let s = node.string, s.utf8.count > 16384 {
      throw AppProxyError("YAML 字段过长。")
    }
  }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) { completionHandler(nil) }
}
public enum SubscriptionDownloader {
  static func request(for text: String) throws -> URLRequest {
    guard let url = URL(string: text), url.scheme == "https", url.host != nil, url.user == nil,
      url.password == nil, url.fragment == nil
    else { throw AppProxyError("订阅地址必须为 HTTPS，且不能包含用户密码或 fragment。") }
    var request = URLRequest(url: url)
    // Many subscription services negotiate YAML using the Mihomo client identifier.
    request.setValue(
      "clash.meta/\(CoreVerifier.version) AppProxy/0.1", forHTTPHeaderField: "User-Agent")
    return request
  }
  public static func download(_ text: String) async throws -> Data {
    let request = try request(for: text)
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 30
    config.httpCookieStorage = nil
    config.urlCache = nil
    let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    do {
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
        throw AppProxyError("订阅服务器未返回成功响应；不接受重定向。")
      }
      guard response.expectedContentLength <= Int64(SubscriptionImporter.maximumBytes) else {
        throw AppProxyError("订阅超过 2 MiB。")
      }
      var data = Data()
      for try await byte in bytes {
        guard data.count < SubscriptionImporter.maximumBytes else {
          throw AppProxyError("订阅超过 2 MiB。")
        }
        data.append(byte)
      }
      return data
    } catch let e as AppProxyError { throw e } catch {
      throw AppProxyError("订阅下载失败，请检查 HTTPS 地址和网络。错误内容已隐藏以保护令牌。")
    }
  }
}
