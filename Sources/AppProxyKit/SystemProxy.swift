import CPlatform
import CryptoKit
import Darwin
import Foundation
import Security
import SystemConfiguration

public struct NetworkServiceProxy: Sendable, Equatable {
  public let id: String
  public var values: [String: JSONValue]
  public let eligibleForInstallation: Bool
  public init(id: String, values: [String: JSONValue], eligibleForInstallation: Bool = true) {
    self.id = id
    self.values = values
    self.eligibleForInstallation = eligibleForInstallation
  }
}

/// Implementations must read, transform and commit while holding the preferences lock.
public protocol ProxyPreferences: AnyObject {
  func update(_ transform: ([NetworkServiceProxy]) throws -> [NetworkServiceProxy]) throws
}

public struct ProxyRecoveryRecord: Codable, Sendable {
  public let runID: String
  public let ownerPID: Int32
  public let ownerStart: UInt64
  public let port: Int
  public let services: [NetworkServiceProxyBackup]
}
public struct NetworkServiceProxyBackup: Codable, Sendable {
  public let id: String
  public let original: [String: JSONValue]
  public let pacFingerprint: String?
}
public struct ProxyRestoreResult: Sendable {
  public var restored = 0
  public var externallyChanged = 0
}
public struct ProxySessionStatus: Codable, Sendable {
  public let state: String
  public let message: String?
  public init(_ state: String, message: String? = nil) {
    self.state = state
    self.message = message
  }
}

/// Only the HTTP/HTTPS/SOCKS endpoint tuples and PAC enable flags belong to AppProxy.
/// Exceptions, PAC URLs, credentials, DNS and routes are never written.
public enum SystemProxyPolicy {
  public static func pacFingerprint(_ values: [String: JSONValue]) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let context = values.filter {
      ["ProxyAutoConfigURLString", "ProxyAutoConfigJavaScript"].contains($0.key)
    }
    return SHA256.hash(data: (try? encoder.encode(context)) ?? Data()).map {
      String(format: "%02x", $0)
    }.joined()
  }
  public static let families = [
    ["HTTPEnable", "HTTPProxy", "HTTPPort"],
    ["HTTPSEnable", "HTTPSProxy", "HTTPSPort"],
    ["SOCKSEnable", "SOCKSProxy", "SOCKSPort"],
    ["ProxyAutoConfigEnable"], ["ProxyAutoDiscoveryEnable"],
  ]
  public static var keys: Set<String> { Set(families.flatMap { $0 }) }
  public static func installed(port: Int) -> [String: JSONValue] {
    [
      "HTTPEnable": .number(1), "HTTPProxy": .string("127.0.0.1"),
      "HTTPPort": .number(Double(port)),
      "HTTPSEnable": .number(1), "HTTPSProxy": .string("127.0.0.1"),
      "HTTPSPort": .number(Double(port)),
      "SOCKSEnable": .number(1), "SOCKSProxy": .string("127.0.0.1"),
      "SOCKSPort": .number(Double(port)),
      "ProxyAutoConfigEnable": .number(0), "ProxyAutoDiscoveryEnable": .number(0),
    ]
  }
  public static func applying(to current: [String: JSONValue], port: Int) -> [String: JSONValue] {
    current.merging(installed(port: port)) { _, new in new }
  }
  public static func restoring(
    current: [String: JSONValue], original: [String: JSONValue], port: Int,
    originalPACFingerprint: String? = nil
  )
    -> (values: [String: JSONValue], result: ProxyRestoreResult)
  {
    let ours = installed(port: port)
    var values = current
    var result = ProxyRestoreResult()
    for family in families {
      let contextMatches =
        family != ["ProxyAutoConfigEnable"] || originalPACFingerprint == nil
        || originalPACFingerprint == pacFingerprint(current)
      let owned = contextMatches && family.allSatisfy { equivalent(current[$0], ours[$0]) }
      if owned {
        for key in family { values[key] = original[key] }
        result.restored += 1
      } else if family.contains(where: { !equivalent(current[$0], original[$0]) }) {
        result.externallyChanged += 1
      }
    }
    return (values, result)
  }
  static func equivalent(_ lhs: JSONValue?, _ rhs: JSONValue?) -> Bool {
    if lhs == rhs { return true }
    switch (lhs, rhs) {
    case (.bool(let a), .number(let b)), (.number(let b), .bool(let a)): return b == (a ? 1 : 0)
    default: return false
    }
  }
}

public final class SystemProxyJournal {
  public static var defaultURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("AppProxy/system-proxy-recovery.json")
  }
  public let url: URL
  public init(url: URL = SystemProxyJournal.defaultURL) { self.url = url }
  public func load() throws -> ProxyRecoveryRecord? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    let resource = try url.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard resource.isRegularFile == true, resource.isSymbolicLink != true,
      (resource.fileSize ?? Int.max) <= 262144,
      (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
      ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o077 == 0
    else { throw AppProxyError("系统代理恢复记录的权限或类型不安全，原记录已保留。") }
    let record = try JSONDecoder().decode(ProxyRecoveryRecord.self, from: Data(contentsOf: url))
    guard UUID(uuidString: record.runID) != nil, record.ownerPID > 1, record.ownerStart > 0,
      (1025...65535).contains(record.port), !record.services.isEmpty, record.services.count <= 64,
      record.services.allSatisfy({ service in
        !service.id.isEmpty && service.id.count < 128
          && Set(service.original.keys).isSubset(of: SystemProxyPolicy.keys)
          && service.original.values.allSatisfy { value in
            switch value {
            case .string(let text): return text.count <= 4096
            case .number, .bool: return true
            default: return false
            }
          }
      })
    else { throw AppProxyError("系统代理恢复记录无效，未改动网络。") }
    return record
  }
  public func write(_ record: ProxyRecoveryRecord) throws {
    try PrivateFiles.directory(url.deletingLastPathComponent())
    try PrivateFiles.write(JSONEncoder().encode(record), to: url)
  }
  public func remove() throws { try FileManager.default.removeItem(at: url) }
  public func withLock<T>(_ action: () throws -> T) throws -> T {
    try PrivateFiles.directory(url.deletingLastPathComponent())
    let lockURL = url.deletingLastPathComponent().appendingPathComponent("system-proxy.lock")
    let descriptor = Darwin.open(
      lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    guard descriptor >= 0 else { throw AppProxyError("无法打开系统代理恢复锁。") }
    defer { Darwin.close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
      info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
      flock(descriptor, LOCK_EX | LOCK_NB) == 0
    else { throw AppProxyError("另一个代理恢复事务正在运行，或锁文件权限不安全。") }
    defer { flock(descriptor, LOCK_UN) }
    return try action()
  }
  public static func ownerIsAlive(_ record: ProxyRecoveryRecord) -> Bool {
    record.ownerStart != 0 && ap_process_start_token(record.ownerPID) == record.ownerStart
  }
}

public final class SystemProxySession {
  private let preferences: any ProxyPreferences
  private let journal: SystemProxyJournal
  public init(preferences: any ProxyPreferences, journal: SystemProxyJournal = SystemProxyJournal())
  {
    self.preferences = preferences
    self.journal = journal
  }
  public func install(port: Int, runID: String, shouldContinue: () -> Bool = { true }) throws {
    guard (1025...65535).contains(port), UUID(uuidString: runID) != nil else {
      throw AppProxyError("系统代理参数无效。")
    }
    try journal.withLock {
      try preferences.update { services in
        guard shouldContinue() else { throw AppProxyError("系统代理开启已取消。") }
        guard try journal.load() == nil else { throw AppProxyError("存在系统代理恢复记录，请先恢复原配置。") }
        let targets = services.filter(\.eligibleForInstallation)
        guard !targets.isEmpty, targets.count <= 64 else {
          throw AppProxyError("未找到可配置的 Wi-Fi / 以太网代理服务。")
        }
        guard
          targets.allSatisfy({ service in
            service.values.filter { SystemProxyPolicy.keys.contains($0.key) }.values.allSatisfy {
              value in
              switch value {
              case .string(let text): return text.count <= 4096
              case .number, .bool: return true
              default: return false
              }
            }
          })
        else { throw AppProxyError("原系统代理字段格式异常，未替换任何设置。") }
        let start = ap_process_start_token(getpid())
        guard start != 0 else { throw AppProxyError("无法记录代理监护进程身份。") }
        let record = ProxyRecoveryRecord(
          runID: runID, ownerPID: getpid(),
          ownerStart: start, port: port,
          services: targets.map {
            NetworkServiceProxyBackup(
              id: $0.id, original: $0.values.filter { SystemProxyPolicy.keys.contains($0.key) },
              pacFingerprint: SystemProxyPolicy.pacFingerprint($0.values))
          })
        // Durable backup BEFORE the preferences commit; authorization material never goes to disk.
        try journal.write(record)
        return services.map {
          $0.eligibleForInstallation
            ? NetworkServiceProxy(
              id: $0.id, values: SystemProxyPolicy.applying(to: $0.values, port: port)) : $0
        }
      }
    }
  }
  public func restore(allowLiveOwner: Bool = false) throws -> ProxyRestoreResult {
    try journal.withLock {
      guard let record = try journal.load() else { return ProxyRestoreResult() }
      guard
        (allowLiveOwner && record.ownerPID == getpid()) || !SystemProxyJournal.ownerIsAlive(record)
      else {
        throw AppProxyError("系统代理监护进程仍在运行，请先从原 AppProxy 会话关闭代理。")
      }
      var total = ProxyRestoreResult()
      try preferences.update { services in
        services.map { service in
          guard let backup = record.services.first(where: { $0.id == service.id }) else {
            return service
          }
          let restored = SystemProxyPolicy.restoring(
            current: service.values, original: backup.original, port: record.port,
            originalPACFingerprint: backup.pacFingerprint)
          total.restored += restored.result.restored
          total.externallyChanged += restored.result.externallyChanged
          return NetworkServiceProxy(id: service.id, values: restored.values)
        }
      }
      try journal.remove()
      return total
    }
  }
}

/// Public SystemConfiguration + Authorization Services. Runs in the ordinary-user supervisor.
public final class MacProxyPreferences: ProxyPreferences {
  private let preferences: SCPreferences
  private var authorization: AuthorizationRef?
  public init(externalAuthorization: Data? = nil) throws {
    guard geteuid() != 0 else { throw AppProxyError("系统代理界面和监护进程不应以 root 运行。") }
    var auth: AuthorizationRef?
    if let externalAuthorization {
      auth = try NetworkAuthorization.importForm(externalAuthorization)
    } else {
      guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess else {
        throw AppProxyError("无法创建网络设置授权会话。")
      }
    }
    guard let auth else { throw AppProxyError("网络授权会话无效。") }
    guard let prefs = SCPreferencesCreateWithAuthorization(nil, "AppProxy" as CFString, nil, auth)
    else {
      AuthorizationFree(auth, [])
      throw AppProxyError("无法打开系统网络偏好设置。")
    }
    authorization = auth
    preferences = prefs
  }
  deinit { if let authorization { AuthorizationFree(authorization, []) } }
  private func preferencesError(_ fallback: String) -> AppProxyError {
    if SCError() == kSCStatusAccessError {
      return AppProxyError("macOS 未批准网络设置访问。请完成系统授权，或检查管理员和设备管理限制。")
    }
    return AppProxyError(fallback)
  }
  public func update(_ transform: ([NetworkServiceProxy]) throws -> [NetworkServiceProxy]) throws {
    SCPreferencesSynchronize(preferences)
    guard SCPreferencesLock(preferences, false) else {
      throw preferencesError("网络设置正被其他程序修改，请稍后重试。")
    }
    defer {
      SCPreferencesUnlock(preferences)
      SCPreferencesSynchronize(preferences)
    }
    let (current, protocols) = try Self.snapshot(preferences)
    let next = try transform(current)
    guard next.count == current.count, Set(next.map(\.id)) == Set(current.map(\.id)) else {
      throw AppProxyError("代理事务不能创建或删除网络服务。")
    }
    var changed = false
    for service in next
    where current.first(where: { $0.id == service.id })?.values != service.values {
      guard let proto = protocols[service.id] else { throw AppProxyError("网络服务已发生变化。") }
      let data = try JSONEncoder().encode(service.values)
      let config = try JSONSerialization.jsonObject(with: data) as! [String: Any]
      guard SCNetworkProtocolSetConfiguration(proto, config as CFDictionary) else {
        throw preferencesError("无法写入网络代理设置。")
      }
      changed = true
    }
    if changed {
      guard SCPreferencesCommitChanges(preferences), SCPreferencesApplyChanges(preferences) else {
        throw preferencesError("系统代理设置未能提交或生效；恢复记录已保留。")
      }
    }
  }
  public static func inspect() throws -> [NetworkServiceProxy] {
    guard let preferences = SCPreferencesCreate(nil, "AppProxy Read Only" as CFString, nil) else {
      throw AppProxyError("无法读取网络代理服务。")
    }
    return try snapshot(preferences).0
  }
  private static func snapshot(_ preferences: SCPreferences) throws -> (
    [NetworkServiceProxy], [String: SCNetworkProtocol]
  ) {
    guard let set = SCNetworkSetCopyCurrent(preferences),
      let activeServices = SCNetworkSetCopyServices(set) as? [SCNetworkService],
      let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService]
    else { throw AppProxyError("无法读取当前网络位置。") }
    let activeIDs = Set(activeServices.compactMap { SCNetworkServiceGetServiceID($0) as String? })
    var protocols: [String: SCNetworkProtocol] = [:]
    var current: [NetworkServiceProxy] = []
    for service in services {
      guard let interface = SCNetworkServiceGetInterface(service),
        let device = SCNetworkInterfaceGetBSDName(interface) as String?, device.hasPrefix("en"),
        let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
        let id = SCNetworkServiceGetServiceID(service) as String?
      else { continue }
      let config = (SCNetworkProtocolGetConfiguration(proto) as? [String: Any]) ?? [:]
      let data = try JSONSerialization.data(withJSONObject: config)
      current.append(
        NetworkServiceProxy(
          id: id, values: try JSONDecoder().decode([String: JSONValue].self, from: data),
          eligibleForInstallation: activeIDs.contains(id)))
      protocols[id] = proto
    }
    return (current, protocols)
  }
}
