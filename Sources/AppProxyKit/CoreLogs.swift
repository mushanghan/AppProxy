import Foundation

public struct CoreLogEntry: Codable, Sendable, Identifiable {
  public let id: UUID
  public let level: String
  public let message: String
  public let timestamp: Date
  public init(level: String, message: String) {
    id = UUID()
    self.level = level
    self.message = message
    timestamp = Date()
  }
}
public enum LogRedactor {
  public static func sanitize(_ text: String, secrets: [String]) -> String {
    // Redact before truncating: cutting a credential in half would defeat exact matching.
    // Controller transport already bounds each incoming message to 16 KiB.
    var result = text
    for secret in secrets.filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
      result = result.replacingOccurrences(of: secret, with: "[REDACTED]")
    }
    result = result.replacingOccurrences(
      of: #"(?i)(?:https?|wss?)://[^\s\"']+"#, with: "[URL]", options: .regularExpression)
    result = result.replacingOccurrences(
      of: #"(?i)Bearer\s+[^\s\"']+"#, with: "Bearer [REDACTED]", options: .regularExpression)
    return String(result.prefix(2048))
  }
}
extension SubscriptionSnapshot {
  public var sensitiveValues: [String] {
    let keys: Set<String> = ["password", "username", "uuid", "obfs-password"]
    func strings(_ value: JSONValue) -> [String] {
      switch value {
      case .string(let value): return [value]
      case .array(let values): return values.flatMap(strings)
      case .object(let values): return values.values.flatMap(strings)
      default: return []
      }
    }
    return proxies.flatMap { node in
      keys.compactMap { node[$0]?.string }
        + SubscriptionImporter.nestedKeys.keys.flatMap { key in node[key].map(strings) ?? [] }
    }
  }
}
