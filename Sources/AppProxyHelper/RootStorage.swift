import AppProxyKit
import CPlatform
import CryptoKit
import Darwin
import Foundation

/// Every writable path used by the service is under this root-owned private tree.
enum RootStorage {
  static let base = URL(fileURLWithPath: "/Library/Application Support/AppProxy")
  static let core = base.appendingPathComponent("Core/mihomo")
  static let runs = base.appendingPathComponent("Runs")
  static func secureDirectory(_ url: URL) throws {
    let fm = FileManager.default
    if !fm.fileExists(atPath: url.path) {
      try fm.createDirectory(
        at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
    let attrs = try fm.attributesOfItem(atPath: url.path)
    guard values.isSymbolicLink != true, values.isDirectory == true,
      (attrs[.ownerAccountID] as? NSNumber)?.intValue == 0,
      ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o077 == 0,
      url.standardizedFileURL.path == url.resolvingSymlinksInPath().path
    else {
      throw AppProxyError("服务私有目录的所有者、权限或路径不安全。")
    }
  }
  static func initialize() throws {
    try secureDirectory(base)
    try secureDirectory(base.appendingPathComponent("Core"))
    try secureDirectory(runs)
  }
  static func prepare(coreSource: URL) throws {
    try initialize()
    let data = try Data(contentsOf: coreSource, options: .mappedIfSafe)
    guard
      SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined()
        == CoreVerifier.executableSHA256
    else {
      throw AppProxyError("服务拒绝来源或摘要不符的内核。")
    }
    // Hash the exact bytes being written; never execute a caller-controlled source path.
    try PrivateFiles.write(data, to: core)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: core.path)
  }
  static func run(_ id: String) throws -> URL {
    guard UUID(uuidString: id) != nil else { throw AppProxyError("运行标识无效。") }
    return runs.appendingPathComponent(id)
  }
  struct Child: Codable {
    let pid: Int32
    let start: UInt64
  }
  static func record(_ pid: Int32, in directory: URL) throws {
    let token = ap_process_start_token(pid)
    guard token != 0 else { throw AppProxyError("无法记录内核进程身份。") }
    try PrivateFiles.write(
      JSONEncoder().encode(Child(pid: pid, start: token)),
      to: directory.appendingPathComponent("child.json"))
  }
  static func matches(_ child: Child) -> Bool {
    guard child.start != 0, ap_process_start_token(child.pid) == child.start else { return false }
    var bytes = [CChar](repeating: 0, count: 4096)
    guard ap_process_path(child.pid, &bytes, 4096) > 0 else { return false }
    let path = String(
      decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    return path == core.path
  }
  static func clean(_ directory: URL) async throws {
    try secureDirectory(directory)
    let configURL = directory.appendingPathComponent("config.json")
    var device: String?
    if FileManager.default.fileExists(atPath: configURL.path) {
      let config = try JSONDecoder().decode(
        [String: JSONValue].self, from: Data(contentsOf: configURL))
      if config["tun"]?.object?["enable"] == .bool(true) {
        guard let name = config["tun"]?.object?["device"]?.string,
          name.hasPrefix("utun"), let number = Int(name.dropFirst(4)), (128...255).contains(number),
          name == "utun\(number)"
        else { throw AppProxyError("恢复记录中的接口无效；未修改任何路由。") }
        device = name
      }
    }
    let file = directory.appendingPathComponent("child.json")
    if FileManager.default.fileExists(atPath: file.path) {
      let child = try JSONDecoder().decode(Child.self, from: Data(contentsOf: file))
      if matches(child) {
        kill(child.pid, SIGTERM)
        for _ in 0..<40 where matches(child) { try? await Task.sleep(for: .milliseconds(100)) }
        if matches(child) { kill(child.pid, SIGKILL) }
        for _ in 0..<20 where matches(child) { try? await Task.sleep(for: .milliseconds(100)) }
        guard !matches(child) else { throw AppProxyError("自己的内核未退出，恢复记录已保留。") }
      }
    }
    if let device {
      for _ in 0..<20 where device.withCString({ if_nametoindex($0) > 0 }) {
        try? await Task.sleep(for: .milliseconds(100))
      }
      guard device.withCString({ if_nametoindex($0) == 0 }) else {
        throw AppProxyError("记录的 TUN 接口仍然存在；恢复记录已保留，未删除未知路由或其他软件接口。")
      }
    }
    try FileManager.default.removeItem(at: directory)
  }
  static func recoverStaleRuns() async throws {
    try secureDirectory(base)
    try secureDirectory(runs)
    for url in try FileManager.default.contentsOfDirectory(
      at: runs, includingPropertiesForKeys: nil)
    {
      guard UUID(uuidString: url.lastPathComponent) != nil else { continue }
      try await clean(url)
    }
  }
}
