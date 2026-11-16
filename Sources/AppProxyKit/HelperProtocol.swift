import Foundation
import Security
import ServiceManagement

@objc public protocol TunHelperProtocol {
  func execute(_ request: Data, withReply reply: @escaping (Data?, String?) -> Void)
}

public enum HelperAction: String, Codable, Sendable {
  case start, stop, version, proxies, select, delay, connections, closeConnection, logs
}
public struct HelperRequest: Codable, Sendable {
  public var action: HelperAction
  public var settings: Settings?
  public var subscription: SubscriptionSnapshot?
  public var name: String?
  public var group: String?
  public init(
    _ action: HelperAction, settings: Settings? = nil, subscription: SubscriptionSnapshot? = nil,
    name: String? = nil, group: String? = nil
  ) {
    self.action = action
    self.settings = settings
    self.subscription = subscription
    self.name = name
    self.group = group
  }
  public static func decode(_ data: Data) throws -> HelperRequest {
    guard data.count <= SubscriptionImporter.maximumBytes else { throw AppProxyError("服务请求过大。") }
    try YAMLPreflight.validate(data)
    return try JSONDecoder().decode(Self.self, from: data)
  }
  public func encoded() throws -> Data {
    let encoder = JSONEncoder()
    // CYaml preflight uses YAML 1.1, which rejects JSON's optional escaped slash.
    encoder.outputFormatting = [.withoutEscapingSlashes]
    let data = try encoder.encode(self)
    guard data.count <= SubscriptionImporter.maximumBytes else {
      throw AppProxyError("TUN 请求超过大小限制。")
    }
    return data
  }
}
public enum HelperRegistration {
  public static let serviceName = "local.AppProxy.Helper"
  public static let plistName = "local.AppProxy.Helper.plist"
  public static var service: SMAppService { .daemon(plistName: plistName) }
  public static func signingTeam() throws -> String {
    var code: SecCode?
    var staticCode: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
      SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
      SecCodeCopySigningInformation(
        staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
      let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
      team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil
    else {
      throw AppProxyError("此本地开发构建没有 Developer ID 签名。不能安装或连接 TUN 特权服务。")
    }
    return team
  }
  public static func requirement(identifier: String, team: String) -> String {
    "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
  }
  public static func requireExperimentalBuild() throws {
    guard Bundle.main.object(forInfoDictionaryKey: "AppProxyExperimentalTUN") as? Bool == true
    else {
      throw AppProxyError("此开发预览未开放 TUN。特权服务源码已提供，但尚未完成签名安装与实机验收。")
    }
    _ = try signingTeam()
  }
  @MainActor public static func register() throws {
    try requireExperimentalBuild()
    _ = try signingTeam()
    guard Bundle.main.bundleURL.path == "/Applications/AppProxy.app" else {
      throw AppProxyError("签名版本需先安装到 /Applications/AppProxy.app。")
    }
    for relative in [
      "", "Contents", "Contents/MacOS", "Contents/MacOS/AppProxyHelper", "Contents/MacOS/AppProxy",
      "Contents/Info.plist", "Contents/Library", "Contents/Library/LaunchDaemons",
      "Contents/Library/LaunchDaemons/" + plistName,
    ] {
      let url = Bundle.main.bundleURL.appendingPathComponent(relative)
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
      guard (attributes[.ownerAccountID] as? NSNumber)?.intValue == 0, permissions & 0o022 == 0,
        try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
      else {
        throw AppProxyError("特权服务需要由管理员安装为 root 拥有且不可由普通用户改写的应用包；请先完成签名安装流程。")
      }
    }
    try service.register()
  }
}

public protocol CoreControl: Sendable {
  func version() async throws -> CoreVersion
  func proxies() async throws -> [String: ProxyInfo]
  func select(_ name: String, group: String) async throws
  func delay(_ name: String) async throws -> Int
  func connections() async throws -> [ConnectionEvidence]
  func recentLogs() async throws -> [CoreLogEntry]
  func closeConnection(_ id: String) async throws
  func invalidate() async throws
}
extension CoreControl {
  public func select(_ name: String) async throws {
    try await select(name, group: ConfigurationBuilder.proxyGroup)
  }
}
extension ControllerClient: CoreControl {}

private final class HelperReply: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Data, any Error>?
  init(_ continuation: CheckedContinuation<Data, any Error>) { self.continuation = continuation }
  func complete(_ result: Result<Data, any Error>) {
    lock.lock()
    let current = continuation
    continuation = nil
    lock.unlock()
    current?.resume(with: result)
  }
}
public actor HelperClient: CoreControl {
  private let connection: NSXPCConnection
  public init() throws {
    let team = try HelperRegistration.signingTeam()
    guard HelperRegistration.service.status == .enabled else {
      throw AppProxyError("TUN 服务未获系统授权，请在内核设置中安装并由管理员批准。")
    }
    connection = NSXPCConnection(
      machServiceName: HelperRegistration.serviceName, options: .privileged)
    connection.remoteObjectInterface = NSXPCInterface(with: TunHelperProtocol.self)
    connection.setCodeSigningRequirement(
      HelperRegistration.requirement(identifier: HelperRegistration.serviceName, team: team))
    connection.resume()
  }
  private func send(_ request: HelperRequest) async throws -> Data {
    let data = try request.encoded()
    return try await withCheckedThrowingContinuation { continuation in
      let reply = HelperReply(continuation)
      let object = connection.remoteObjectProxyWithErrorHandler { _ in
        reply.complete(.failure(AppProxyError("TUN 服务连接或签名验证失败。")))
      }
      guard let proxy = object as? TunHelperProtocol else {
        reply.complete(.failure(AppProxyError("TUN 服务接口不可用。")))
        return
      }
      proxy.execute(data) { response, error in
        if let error {
          reply.complete(.failure(AppProxyError(error)))
        } else if let response, response.count <= 4 * 1024 * 1024 {
          reply.complete(.success(response))
        } else {
          reply.complete(.failure(AppProxyError("TUN 服务返回无效响应。")))
        }
      }
      DispatchQueue.global(qos: .utility).asyncAfter(
        deadline: .now() + (request.action == .start ? 30 : 12)
      ) {
        reply.complete(.failure(AppProxyError("TUN 服务请求超时。")))
      }
    }
  }
  public func start(settings: Settings, subscription: SubscriptionSnapshot) async throws {
    _ = try await send(.init(.start, settings: settings, subscription: subscription))
  }
  public func version() async throws -> CoreVersion {
    try JSONDecoder().decode(CoreVersion.self, from: await send(.init(.version)))
  }
  public func proxies() async throws -> [String: ProxyInfo] {
    try JSONDecoder().decode([String: ProxyInfo].self, from: await send(.init(.proxies)))
  }
  public func select(_ name: String, group: String) async throws {
    _ = try await send(.init(.select, name: name, group: group))
  }
  public func delay(_ name: String) async throws -> Int {
    try JSONDecoder().decode(Int.self, from: await send(.init(.delay, name: name)))
  }
  public func connections() async throws -> [ConnectionEvidence] {
    try JSONDecoder().decode([ConnectionEvidence].self, from: await send(.init(.connections)))
  }
  public func recentLogs() async throws -> [CoreLogEntry] {
    try JSONDecoder().decode([CoreLogEntry].self, from: await send(.init(.logs)))
  }
  public func closeConnection(_ id: String) async throws {
    _ = try await send(.init(.closeConnection, name: id))
  }
  public func invalidate() async throws {
    defer { connection.invalidate() }
    _ = try await send(.init(.stop))
  }
}
