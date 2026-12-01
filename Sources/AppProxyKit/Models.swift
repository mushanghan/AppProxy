import CryptoKit
import Foundation

public struct AppProxyError: Error, LocalizedError, Sendable, Equatable {
  public let message: String
  public init(_ message: String) { self.message = message }
  public var errorDescription: String? { message }
}

public enum JSONValue: Codable, Sendable, Equatable {
  case string(String)
  case number(Double)
  case bool(Bool)
  case array([JSONValue])
  case object([String: JSONValue])
  case null
  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() {
      self = .null
    } else if let v = try? c.decode(Bool.self) {
      self = .bool(v)
    } else if let v = try? c.decode(Double.self) {
      self = .number(v)
    } else if let v = try? c.decode(String.self) {
      self = .string(v)
    } else if let v = try? c.decode([JSONValue].self) {
      self = .array(v)
    } else {
      self = .object(try c.decode([String: JSONValue].self))
    }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .string(let v): try c.encode(v)
    case .number(let v): try c.encode(v)
    case .bool(let v): try c.encode(v)
    case .array(let v): try c.encode(v)
    case .object(let v): try c.encode(v)
    case .null: try c.encodeNil()
    }
  }
  public var string: String? {
    if case .string(let x) = self { return x }
    return nil
  }
  public var array: [JSONValue]? {
    if case .array(let x) = self { return x }
    return nil
  }
  public var object: [String: JSONValue]? {
    if case .object(let x) = self { return x }
    return nil
  }
  public var bool: Bool? {
    if case .bool(let x) = self { return x }
    return nil
  }
}

public enum AppRoute: String, Codable, Sendable, CaseIterable { case proxy, direct, reject }
public enum UnknownProcessPolicy: String, Codable, Sendable, CaseIterable { case direct, reject }
public struct ManagedApplication: Codable, Sendable, Identifiable, Equatable {
  public var id: UUID
  public var name: String
  public var bundleIdentifier: String
  public var bundlePath: String
  public var signingRequirement: String
  public var teamIdentifier: String?
  public var executablePaths: [String]
  public var enabled: Bool
  public var route: AppRoute
  public var discoveredAt: Date
  public init(
    id: UUID = UUID(), name: String, bundleIdentifier: String, bundlePath: String,
    signingRequirement: String, teamIdentifier: String? = nil, executablePaths: [String],
    enabled: Bool = true, route: AppRoute = .proxy
  ) {
    self.id = id
    self.name = name
    self.bundleIdentifier = bundleIdentifier
    self.bundlePath = bundlePath
    self.signingRequirement = signingRequirement
    self.teamIdentifier = teamIdentifier
    self.executablePaths = executablePaths
    self.enabled = enabled
    self.route = route
    self.discoveredAt = Date()
  }
}
public struct Settings: Codable, Sendable, Equatable {
  public var schemaVersion = 1
  public var applications: [ManagedApplication] = []
  public var didDiscoverDefault = false
  public var unknownProcessPolicy = UnknownProcessPolicy.direct
  public var selectedNode: String?
  public var groupSelections: [String: String] = [:]
  public var updateIntervalHours = 0
  public var automaticLatencyTests = false
  /// Local approvals tied to the full configuration of each TLS node.
  public var tlsVerificationExceptions: Set<String>?
  /// Missing in older settings: the UI must request an explicit choice before system-proxy start.
  public var systemProxyRouteAll: Bool?
  public init() {}
}
public struct SubscriptionSnapshot: Codable, Sendable, Equatable {
  public var proxies: [[String: JSONValue]]
  public var groups: [[String: JSONValue]]
  public var ignoredSections: [String]
  public var importedAt: Date
  public init(
    proxies: [[String: JSONValue]], groups: [[String: JSONValue]] = [],
    ignoredSections: [String] = []
  ) {
    self.proxies = proxies
    self.groups = groups
    self.ignoredSections = ignoredSections
    importedAt = Date()
  }
  public var nodeNames: [String] { proxies.compactMap { $0["name"]?.string } }
  public var groupNames: [String] { groups.compactMap { $0["name"]?.string } }
  public var tlsVerificationExceptionIDs: Set<String> {
    Set(proxies.compactMap { Self.tlsVerificationExceptionID(for: $0) })
  }

  public func tlsVerificationExceptionID(for node: String) -> String? {
    guard let proxy = proxies.first(where: { $0["name"]?.string == node }) else { return nil }
    return Self.tlsVerificationExceptionID(for: proxy)
  }

  static func tlsVerificationExceptionID(for proxy: [String: JSONValue]) -> String? {
    switch proxy["type"]?.string {
    case "trojan", "hysteria2", "tuic", "anytls":
      break
    case "vmess", "vless", "socks5", "http":
      guard proxy["tls"] == .bool(true) else { return nil }
    default:
      return nil
    }
    var identity = proxy
    identity["skip-cert-verify"] = nil
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(identity) else { return nil }
    return Data(SHA256.hash(data: data)).base64EncodedString()
  }
}
public struct SubscriptionRecord: Codable, Sendable {
  public var snapshot: SubscriptionSnapshot
  public var url: String?
  public init(snapshot: SubscriptionSnapshot, url: String?) {
    self.snapshot = snapshot
    self.url = url
  }
}
public struct ConnectionEvidence: Codable, Sendable, Identifiable {
  public struct Metadata: Codable, Sendable {
    public var network: String?
    public var type: String?
    public var host: String?
    public var destinationIP: String?
    public var destinationPort: String?
    public var process: String?
    public var processPath: String?
  }
  public let id: String
  public let metadata: Metadata
  public let chains: [String]
  public let rule: String
  public let rulePayload: String
  public func matches(_ app: ManagedApplication) -> Bool {
    guard let path = metadata.processPath, !path.isEmpty else { return false }
    return app.executablePaths.contains(path)
  }
  public var direct: Bool { chains.first == "DIRECT" }
}
public struct CoreVersion: Codable, Sendable {
  public let version: String
  public let meta: Bool?
}
public struct CoreTunStatus: Decodable, Sendable {
  public let enable: Bool
  public let device: String
  public let autoRoute: Bool
  enum CodingKeys: String, CodingKey {
    case enable, device
    case autoRoute = "auto-route"
  }
  public func isReady(device expected: String) -> Bool {
    enable && autoRoute && device == expected
  }
}
public struct ProxyInfo: Codable, Sendable {
  public let type: String
  public let now: String?
  public let all: [String]?
  public let udp: Bool?
}
