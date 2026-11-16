import XCTest
@testable import AppProxyKit

final class ConnectionEvidenceHistoryTests: XCTestCase {
  private func connection(_ id: String, chain: String = "DIRECT") throws -> ConnectionEvidence {
    try JSONDecoder().decode(ConnectionEvidence.self, from: JSONEncoder().encode([
      "id": JSONValue.string(id), "metadata": .object(["host": .string("test.invalid")]),
      "chains": .array([.string(chain)]), "rule": .string("Match"), "rulePayload": .string("")]))
  }
  func testCompletedAndStoppedConnectionsRemainAsHistory() throws {
    var history = ConnectionEvidenceHistory()
    history.observe([try connection("a")], at: Date(timeIntervalSince1970: 1))
    history.observe([])
    XCTAssertEqual(history.entries.map(\.id), ["a"])
    XCTAssertTrue(history.activeIDs.isEmpty)
    history.finish()
    XCTAssertEqual(history.entries.count, 1)
  }
  func testDuplicatesUpdateEvidenceWithoutLosingFirstObservation() throws {
    var history = ConnectionEvidenceHistory()
    let first = Date(timeIntervalSince1970: 1), last = Date(timeIntervalSince1970: 2)
    history.observe([try connection("a")], at: first)
    history.observe([try connection("a", chain: "APP-PROXY"), try connection("a")], at: last)
    XCTAssertEqual(history.entries.count, 1)
    XCTAssertEqual(history.entries[0].firstSeen, first)
    XCTAssertEqual(history.entries[0].lastSeen, last)
    XCTAssertEqual(history.entries[0].connection.chains, ["APP-PROXY"])
    XCTAssertEqual(history.activeIDs, ["a"])
  }
  func testCapacityAndNewSessionReset() throws {
    var history = ConnectionEvidenceHistory(capacity: 2)
    history.observe([try connection("a"), try connection("b")])
    history.observe([try connection("c")])
    XCTAssertEqual(history.entries.map(\.id), ["c", "a"])
    history.reset()
    XCTAssertTrue(history.entries.isEmpty)
    XCTAssertTrue(history.activeIDs.isEmpty)
  }
}
