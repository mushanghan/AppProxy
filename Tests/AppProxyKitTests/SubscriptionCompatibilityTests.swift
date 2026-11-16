import XCTest

@testable import AppProxyKit

final class SubscriptionCompatibilityTests: XCTestCase {
  static let fixture = """
    proxies:
      - {name: hy, type: hysteria2, server: 192.0.2.1, port: 443, password: fixture, sni: example.test, udp: true}
      - {name: any, type: anytls, server: 192.0.2.2, port: 443, password: fixture, sni: example.test, udp: true}
      - {name: vl, type: vless, server: 192.0.2.3, port: 443, uuid: 00000000-0000-4000-8000-000000000001, tls: true, servername: example.test, network: ws, ws-opts: {path: /fixture}}
    proxy-groups:
      - {name: choose, type: select, proxies: [fast, fail, any]}
      - {name: fast, type: url-test, proxies: [hy, any, vl], url: 'https://untrusted.test/probe?token=DO-NOT-PROBE', interval: 1}
      - {name: fail, type: fallback, proxies: [hy, vl], url: 'https://untrusted.test/probe?token=DO-NOT-PROBE', interval: 1}
    """
  func parse(_ text: String) throws -> SubscriptionSnapshot {
    try SubscriptionImporter.parse(Data(text.utf8))
  }
  func testNegotiatesMihomoAndKeepsURLRestrictions() throws {
    let request = try SubscriptionDownloader.request(for: "https://example.test/sub?token=fixture")
    XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("clash.meta/") == true)
    for text in [
      "http://example.test/sub", "https://user:password@example.test/sub",
      "https://example.test/sub#fragment",
    ] {
      XCTAssertThrowsError(try SubscriptionDownloader.request(for: text))
    }
  }
  func testBase64ErrorExplainsFormatWithoutLeakingNodes() {
    let data = Data("vless://FIXTURE-SECRET@example.test:443#name".utf8).base64EncodedData()
    XCTAssertThrowsError(try SubscriptionImporter.parse(data)) { error in
      XCTAssertTrue(error.localizedDescription.contains("Base64"))
      XCTAssertFalse(error.localizedDescription.contains("FIXTURE-SECRET"))
    }
  }
  func testImportsAnyTLSAndForwardReferencedGroups() throws {
    let sub = try parse(Self.fixture)
    XCTAssertEqual(sub.nodeNames, ["hy", "any", "vl"])
    XCTAssertEqual(sub.groupNames, ["choose", "fast", "fail"])
    XCTAssertEqual(sub.groups[1]["type"], .string("url-test"))
    XCTAssertEqual(sub.groups[2]["type"], .string("fallback"))
  }
  func testGroupsCannotReachSystemOutboundsThroughNesting() {
    for name in ["DIRECT", "REJECT", "COMPATIBLE", "GLOBAL", "PASS", "missing"] {
      XCTAssertThrowsError(
        try parse(Self.fixture.replacingOccurrences(of: "[hy, vl]", with: "[\(name)]")))
    }
  }
  func testGroupsRejectCyclesAndExcessiveDepth() {
    XCTAssertThrowsError(
      try parse(Self.fixture.replacingOccurrences(of: "[hy, vl]", with: "[choose]")))
    var text =
      "proxies: [{name: node, type: socks5, server: 192.0.2.1, port: 443}]\nproxy-groups:\n"
    for index in 0..<17 {
      text +=
        "  - {name: group\(index), type: select, proxies: [\(index == 16 ? "node" : "group\(index+1)")]}\n"
    }
    XCTAssertThrowsError(try parse(text))
  }
  func testGroupsRejectProviderAndPrivilegeFields() {
    for field in [
      "use: [external]", "interface-name: en0", "dialer-proxy: node", "path: /tmp/file",
      "empty-fallback: DIRECT",
    ] {
      XCTAssertThrowsError(
        try parse(
          Self.fixture.replacingOccurrences(of: "name: choose,", with: "\(field), name: choose,")))
    }
  }
  func testManualModeCannotTriggerSubscriptionHealthChecks() throws {
    let sub = try parse(Self.fixture)
    let config = try configuration(sub, automatic: false)
    for value in try XCTUnwrap(config["proxy-groups"]?.array) {
      let group = try XCTUnwrap(value.object)
      XCTAssertEqual(group["type"], .string("select"))
      XCTAssertNil(group["interval"])
      XCTAssertNil(group["url"])
    }
  }
  func testAutomaticGroupsUseAppOwnedProbeAndRejectEmptyFallback() throws {
    let sub = try parse(Self.fixture)
    let config = try configuration(sub, automatic: true)
    let groups = try XCTUnwrap(config["proxy-groups"]?.array?.compactMap(\.object))
    for group in groups where group["type"] != .string("select") {
      XCTAssertEqual(group["url"], .string(SubscriptionGroups.testURL))
      XCTAssertEqual(group["interval"], .number(600))
      XCTAssertEqual(group["empty-fallback"], .string("REJECT"))
    }
    XCTAssertFalse(
      String(decoding: try JSONEncoder().encode(config), as: UTF8.self).contains("DO-NOT-PROBE"))
  }
  func configuration(_ sub: SubscriptionSnapshot, automatic: Bool) throws -> [String: JSONValue] {
    var settings = Settings()
    settings.automaticLatencyTests = automatic
    return try JSONDecoder().decode(
      [String: JSONValue].self,
      from: ConfigurationBuilder.build(
        settings: settings, subscription: sub, secret: String(repeating: "x", count: 32),
        port: 49339, corePath: "/verified/mihomo"))
  }
}
