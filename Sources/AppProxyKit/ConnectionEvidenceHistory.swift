import Foundation

/// Bounded observations, not a list of currently open sockets. Memory only.
public struct ConnectionEvidenceHistory: Sendable {
  public struct Observation: Sendable, Identifiable {
    public var id: String { connection.id }
    public let connection: ConnectionEvidence
    public let firstSeen: Date
    public let lastSeen: Date
  }
  public private(set) var entries: [Observation] = []
  public private(set) var activeIDs: Set<String> = []
  private let capacity: Int
  public init(capacity: Int = 200) { self.capacity = max(1, min(capacity, 200)) }
  public mutating func observe(_ connections: [ConnectionEvidence], at date: Date = Date()) {
    activeIDs = Set(connections.map(\.id))
    let previous = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
    var seen: Set<String> = []
    var recent: [Observation] = []
    for connection in connections where seen.insert(connection.id).inserted {
      recent.append(Observation(connection: connection,
        firstSeen: previous[connection.id]?.firstSeen ?? date, lastSeen: date))
    }
    entries = Array((recent + entries.filter { !seen.contains($0.id) }).prefix(capacity))
  }
  public mutating func finish() { activeIDs = [] }
  public mutating func reset() { entries = []; activeIDs = [] }
}
