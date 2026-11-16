import Foundation

public actor ControllerClient {
  private let port: Int
  private let secret: String
  private let session: URLSession
  private let redactions: [String]
  private var logTask: Task<Void, Never>?
  private var logSocket: URLSessionWebSocketTask?
  private var logEntries: [CoreLogEntry] = []
  private var closed = false
  public init(port: Int, secret: String, redactions: [String] = []) {
    self.redactions = redactions + [secret]
    self.port = port
    self.secret = secret
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [
      "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0,
      "ProxyAutoDiscoveryEnable": 0,
    ]
    config.timeoutIntervalForRequest = 8
    config.timeoutIntervalForResource = 15
    config.urlCache = nil
    config.httpCookieStorage = nil
    session = URLSession(configuration: config)
  }
  public func invalidate() {
    closed = true
    logTask?.cancel()
    logSocket?.cancel(with: .goingAway, reason: nil)
    logTask = nil
    logSocket = nil
    logEntries = []
    session.invalidateAndCancel()
  }
  public func recentLogs() throws -> [CoreLogEntry] {
    guard !closed else { throw AppProxyError("日志连接已关闭。") }
    if logTask == nil {
      logTask = Task { [weak self] in await self?.captureLogs() }
    }
    return logEntries
  }
  private func captureLogs() async {
    var parts = URLComponents()
    parts.scheme = "ws"
    parts.host = "127.0.0.1"
    parts.port = port
    parts.path = "/logs"
    parts.queryItems = [.init(name: "level", value: "info")]
    guard let url = parts.url else { return }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
    let socket = session.webSocketTask(with: request)
    socket.maximumMessageSize = 16384
    logSocket = socket
    socket.resume()
    defer {
      socket.cancel(with: .goingAway, reason: nil)
      logTask = nil
      logSocket = nil
    }
    struct WireLog: Decodable {
      let type: String
      let payload: String
    }
    do {
      while !Task.isCancelled, !closed {
        let message = try await socket.receive()
        let data: Data
        switch message {
        case .data(let bytes): data = bytes
        case .string(let text): data = Data(text.utf8)
        @unknown default: continue
        }
        guard data.count <= 16384 else { throw AppProxyError("日志条目过大。") }
        let entry = try JSONDecoder().decode(WireLog.self, from: data)
        logEntries.append(
          CoreLogEntry(
            level: entry.type, message: LogRedactor.sanitize(entry.payload, secrets: redactions)))
        if logEntries.count > 200 { logEntries.removeFirst(logEntries.count - 200) }
      }
    } catch {
      if !closed, !Task.isCancelled {
        logEntries.append(CoreLogEntry(level: "warning", message: "日志流中断，下次读取将尝试重连。"))
        if logEntries.count > 200 { logEntries.removeFirst(logEntries.count - 200) }
      }
    }
  }
  private func request(
    _ path: String, method: String = "GET", body: Data? = nil, query: [URLQueryItem] = []
  ) async throws -> Data {
    var parts = URLComponents()
    parts.scheme = "http"
    parts.host = "127.0.0.1"
    parts.port = port
    parts.percentEncodedPath = path
    if !query.isEmpty { parts.queryItems = query }
    guard let url = parts.url else { throw AppProxyError("Controller 地址无效。") }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpBody = body
    request.timeoutInterval = path.hasSuffix("/delay") ? 8 : 2
    request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
    if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    do {
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        throw AppProxyError("Controller 拒绝请求，请检查内核状态和认证。")
      }
      var data = Data()
      for try await byte in bytes {
        guard data.count < 4 * 1024 * 1024 else { throw AppProxyError("Controller 响应过大。") }
        data.append(byte)
      }
      return data
    } catch let e as AppProxyError { throw e } catch {
      throw AppProxyError("无法连接本机 Mihomo Controller。")
    }
  }
  private func component(_ value: String) -> String {
    value.addingPercentEncoding(
      withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~")))!
  }
  public func version() async throws -> CoreVersion {
    try JSONDecoder().decode(CoreVersion.self, from: await request("/version"))
  }
  /// Read-only, helper-internal health check. Never expose arbitrary config mutation over XPC.
  /// Pinned Mihomo sets tun.enable=false if listener creation fails.
  public func tunStatus() async throws -> CoreTunStatus {
    struct Response: Decodable { let tun: CoreTunStatus }
    return try JSONDecoder().decode(Response.self, from: await request("/configs")).tun
  }
  public func proxies() async throws -> [String: ProxyInfo] {
    struct Response: Decodable { let proxies: [String: ProxyInfo] }
    return try JSONDecoder().decode(Response.self, from: await request("/proxies")).proxies
  }
  public func select(_ name: String, group: String = ConfigurationBuilder.proxyGroup) async throws {
    _ = try await request(
      "/proxies/\(component(group))", method: "PUT", body: JSONEncoder().encode(["name": name]))
  }
  public func delay(_ name: String) async throws -> Int {
    struct Response: Decodable { let delay: Int }
    let data = try await request(
      "/proxies/\(component(name))/delay",
      query: [
        .init(name: "timeout", value: "5000"),
        .init(name: "url", value: "https://www.gstatic.com/generate_204"),
      ])
    return try JSONDecoder().decode(Response.self, from: data).delay
  }
  public func connections() async throws -> [ConnectionEvidence] {
    struct Response: Decodable { let connections: [ConnectionEvidence]? }
    return try JSONDecoder().decode(Response.self, from: await request("/connections")).connections
      ?? []
  }
  public func closeConnection(_ id: String) async throws {
    _ = try await request("/connections/\(component(id))", method: "DELETE")
  }
}
