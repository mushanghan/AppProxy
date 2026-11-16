import AppKit
import CPlatform
import Foundation

/// Settings apply to one new application instance; no global environment or preferences writes.
public struct ApplicationProxyLaunch: Sendable {
  public let arguments: [String]
  public let environment: [String: String]
  public init(port: Int) throws {
    guard (1025...65535).contains(port) else { throw AppProxyError("专用代理端口无效。") }
    let endpoint = "http://127.0.0.1:\(port)"
    arguments = ["--proxy-server=\(endpoint)"]
    environment = [
      "HTTP_PROXY": endpoint, "HTTPS_PROXY": endpoint, "ALL_PROXY": endpoint,
      "http_proxy": endpoint, "https_proxy": endpoint, "all_proxy": endpoint,
      "NO_PROXY": "localhost,127.0.0.1,::1", "no_proxy": "localhost,127.0.0.1,::1",
    ]
  }
}

@MainActor public enum ApplicationLauncher {
  public static func requireStopped(_ app: ManagedApplication) throws {
    let launched = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier)
    guard launched.isEmpty, !ApplicationLaunchSession.hasProcesses(app.executablePaths) else {
      throw AppProxyError("请先完全退出 \(app.name)，再从 AppProxy 专用启动。已有进程无法补加启动代理；不会自动关闭你的应用。")
    }
  }
  public static func launch(_ app: ManagedApplication, port: Int) async throws {
    try requireStopped(app)
    let plan = try ApplicationProxyLaunch(port: port)
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = false
    config.allowsRunningApplicationSubstitution = false
    config.arguments = plan.arguments
    config.environment = plan.environment
    do {
      let running = try await NSWorkspace.shared.openApplication(
        at: URL(fileURLWithPath: app.bundlePath), configuration: config)
      guard running.bundleURL?.resolvingSymlinksInPath().path == app.bundlePath else {
        throw AppProxyError("启动返回了不同的应用安装路径，请检查安装状态。")
      }
    } catch let error as AppProxyError { throw error }
    catch { throw AppProxyError("macOS 未能专用启动应用，请检查安装路径与应用权限。") }
  }
}

/// Private runtime metadata contains no node credentials. Exact paths keep unrelated names out.
public struct ApplicationLaunchSession: Codable, Sendable {
  public let executablePaths: [String]
  public var supervisorPID: Int32 = 0
  public var supervisorStart: UInt64 = 0
  public var supervisorPath: String = ""
  public init(application: ManagedApplication?) {
    executablePaths = application?.executablePaths ?? []
  }
  public static let filename = "application-launch.json"
  public func write(in directory: URL) throws {
    try PrivateFiles.write(JSONEncoder().encode(self), to: directory.appendingPathComponent(Self.filename))
  }
  public static func read(in directory: URL) throws -> Self {
    let file = directory.appendingPathComponent(filename)
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    let resources = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard resources.isRegularFile == true, resources.isSymbolicLink != true,
      (resources.fileSize ?? Int.max) < 1_100_000,
      (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
      (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600
    else { throw AppProxyError("专用启动记录权限无效。") }
    let record = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    guard record.executablePaths.count <= 256 else { throw AppProxyError("专用启动记录过大。") }
    for path in record.executablePaths { try ConfigurationBuilder.validatePath(path) }
    return record
  }
  public var supervisorIsAlive: Bool {
    guard supervisorPID > 1, supervisorStart > 0,
      ap_process_start_token(supervisorPID) == supervisorStart else { return false }
    return ApplicationCatalog.runningProcesses().contains {
      $0.id == supervisorPID && $0.path == supervisorPath
    }
  }
  public static func hasProcesses(_ paths: [String]) -> Bool {
    guard !paths.isEmpty else { return false }
    let paths = Set(paths)
    return ApplicationCatalog.runningProcesses().contains { paths.contains($0.path) }
  }
  /// A loopback proxy is a launch mechanism, not an OS security boundary between local apps.
  public static func validateListener(_ config: [String: JSONValue]) throws {
    guard config["tun"]?.object?["enable"] == .bool(false),
      config["dns"]?.object?["enable"] == .bool(false),
      config["allow-lan"] == .bool(false), config["bind-address"] == .string("127.0.0.1"),
      case .number(let mixed) = config["mixed-port"], mixed.rounded() == mixed,
      (1025...65535).contains(mixed),
      ["port", "socks-port", "redir-port", "tproxy-port"].allSatisfy({ config[$0] == .number(0) }),
      let controller = config["external-controller"]?.string,
      controller.hasPrefix("127.0.0.1:"), controller != "127.0.0.1:\(Int(mixed))",
      (config["secret"]?.string?.count ?? 0) >= 32,
      config["find-process-mode"] == .string("off"),
      config["rules"]?.array == [.string("MATCH,APP-PROXY"), .string("MATCH,REJECT")],
      config["listeners"] == nil, config["external-ui"] == nil,
      config["proxy-providers"] == nil, config["rule-providers"] == nil
    else { throw AppProxyError("专用入口配置超出允许范围。") }
  }
}
