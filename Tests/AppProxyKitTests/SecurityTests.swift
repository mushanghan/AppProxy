import XCTest

@testable import AppProxyKit

final class SecurityTests: XCTestCase {
  func testLogRedactsBeforeTruncatingAndIncludesTransportSecrets() {
    let token = String(repeating: "s", count: 9000)
    XCTAssertEqual(LogRedactor.sanitize(token, secrets: [token]), "[REDACTED]")
    let sub = SubscriptionSnapshot(proxies: [
      [
        "ws-opts": .object([
          "path": .string("/private-token"),
          "headers": .object(["Authorization": .string("Bearer fixture-token")]),
        ])
      ]
    ])
    let text = LogRedactor.sanitize(
      "/private-token Bearer fixture-token", secrets: sub.sensitiveValues)
    XCTAssertFalse(text.contains("private-token"))
    XCTAssertFalse(text.contains("fixture-token"))
  }
  let minimal = """
    proxies:
      - name: real-user-node
        type: ss
        server: 192.0.2.1
        port: 443
        cipher: aes-128-gcm
        password: fixture-only
        udp: true
    """
  func parse(_ text: String) throws -> SubscriptionSnapshot {
    try SubscriptionImporter.parse(Data(text.utf8))
  }
  func testAcceptsNodesButDropsSystemConfiguration() throws {
    let sub = try parse(
      minimal
        + "\nrules: ['MATCH,real-user-node']\ntun: {enable: true}\nexternal-controller: '0.0.0.0:9090'\nsecret: untrusted\n"
    )
    XCTAssertEqual(sub.nodeNames, ["real-user-node"])
    XCTAssertEqual(
      Set(sub.ignoredSections), Set(["rules", "tun", "external-controller", "secret"]))
  }
  func testRejectsAliasBombBeforeComposition() {
    XCTAssertThrowsError(try parse("a: &x [one, two]\nb: [*x, *x]\n" + minimal))
  }
  func testRejectsDeepFlowBeforeComposition() {
    XCTAssertThrowsError(
      try parse(
        "x: " + String(repeating: "[", count: 10000) + "1" + String(repeating: "]", count: 10000)))
  }
  func testQuotedStarsAreNotAliases() throws {
    _ = try parse(minimal.replacingOccurrences(of: "fixture-only", with: "'**literal-value'"))
  }
  func testRejectsDuplicateKeys() { XCTAssertThrowsError(try parse(minimal + "\nproxies: []")) }
  func testRejectsMultipleDocuments() {
    XCTAssertThrowsError(try parse(minimal + "\n---\n" + minimal))
  }
  func testRejectsCustomTags() { XCTAssertThrowsError(try parse("!!map\n" + minimal)) }
  func testRejectsPathOrPluginFields() {
    for key in ["plugin", "private-key-path", "certificate", "dialer-proxy", "interface-name"] {
      XCTAssertThrowsError(try parse(minimal + "\n    \(key): /tmp/secret"))
    }
  }
  func testRejectsUnsupportedProtocolsAndTLSBypass() {
    XCTAssertThrowsError(try parse(minimal.replacingOccurrences(of: "type: ss", with: "type: ssh")))
    for value in ["true", "'true'", "1", "'false'", "null"] {
      XCTAssertThrowsError(try parse(minimal + "\n    skip-cert-verify: \(value)"))
    }
    XCTAssertNoThrow(try parse(minimal + "\n    skip-cert-verify: false"))
  }
  func testRejectsRuleInjectionAndReservedNames() {
    for name in ["DIRECT", "APP-PROXY", "node,MATCH,DIRECT", "node\nfoo"] {
      XCTAssertThrowsError(try SubscriptionImporter.validateName(name))
    }
  }
  func testRejectsDuplicateNodes() {
    XCTAssertThrowsError(
      try parse(
        minimal
          + "\n  - name: real-user-node\n    type: socks5\n    server: 127.0.0.1\n    port: 1234"))
  }
  func testSelectGroupsCannotReferenceDirectOrMissingNodes() {
    XCTAssertThrowsError(
      try parse(
        minimal + "\nproxy-groups:\n  - name: group\n    type: select\n    proxies: [DIRECT]"))
    XCTAssertThrowsError(
      try parse(
        minimal + "\nproxy-groups:\n  - name: group\n    type: select\n    proxies: [missing]"))
  }
  func testSelectGroupAccepted() throws {
    let sub = try parse(
      minimal + "\nproxy-groups:\n  - name: group\n    type: select\n    proxies: [real-user-node]")
    XCTAssertEqual(sub.groupNames, ["group"])
  }
  func testNoSensitiveYAMLInError() {
    do {
      _ = try parse("password: [TOKEN-DO-NOT-LOG")
      XCTFail()
    } catch { XCTAssertFalse(error.localizedDescription.contains("TOKEN-DO-NOT-LOG")) }
  }
  func testSizeLimit() {
    XCTAssertThrowsError(
      try SubscriptionImporter.parse(
        Data(repeating: 65, count: SubscriptionImporter.maximumBytes + 1)))
  }
}

extension SecurityTests {
  func testLogRedactsSubscriptionCredentialsURLsAndBearer() {
    let text = "password SECRET https://example.test/sub?token=TOKEN Bearer APIKEY"
    let safe = LogRedactor.sanitize(text, secrets: ["SECRET"])
    XCTAssertFalse(safe.contains("SECRET"))
    XCTAssertFalse(safe.contains("TOKEN"))
    XCTAssertFalse(safe.contains("APIKEY"))
  }
  func testLogBoundedInMemory() {
    XCTAssertLessThanOrEqual(
      LogRedactor.sanitize(String(repeating: "x", count: 100000), secrets: []).count, 2048)
  }
}
