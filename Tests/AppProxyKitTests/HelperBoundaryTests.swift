import XCTest

@testable import AppProxyKit

final class HelperBoundaryTests: XCTestCase {
  func testStartWirePreservesApplicationAndTransportPaths() throws {
    var settings = Settings()
    settings.applications = [
      ManagedApplication(
        name: "Fixture", bundleIdentifier: "test.fixture",
        bundlePath: "/Applications/Fixture.app", signingRequirement: "test",
        executablePaths: ["/Applications/Fixture.app/Contents/MacOS/Fixture"])
    ]
    let snapshot = try SubscriptionImporter.parse(
      Data(
        """
        proxies:
          - {name: FIXTURE, type: vmess, server: 192.0.2.1, port: 9, uuid: fixture, network: ws, ws-opts: {path: /test/path}}
        """.utf8))
    let request = HelperRequest(.start, settings: settings, subscription: snapshot)
    let decoded = try HelperRequest.decode(request.encoded())
    XCTAssertEqual(decoded.settings, settings)
    XCTAssertEqual(decoded.subscription, snapshot)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    let revalidated = try SubscriptionImporter.parse(
      encoder.encode([
        "proxies": JSONValue.array(snapshot.proxies.map(JSONValue.object))
      ]))
    XCTAssertEqual(revalidated.proxies, snapshot.proxies)
  }
  func testTunHealthRejectsDisabledOrWrongDevice() throws {
    func status(_ json: String) throws -> CoreTunStatus {
      try JSONDecoder().decode(CoreTunStatus.self, from: Data(json.utf8))
    }
    XCTAssertFalse(
      try status(#"{"enable":false,"device":"utun128","auto-route":true}"#).isReady(
        device: "utun128"))
    XCTAssertFalse(
      try status(#"{"enable":true,"device":"utun129","auto-route":true}"#).isReady(
        device: "utun128"))
    XCTAssertFalse(
      try status(#"{"enable":true,"device":"utun128","auto-route":false}"#).isReady(
        device: "utun128"))
    XCTAssertTrue(
      try status(#"{"enable":true,"device":"utun128","auto-route":true}"#).isReady(
        device: "utun128"))
  }
  func testDefaultBuildCannotEnterTun() {
    XCTAssertThrowsError(try HelperRegistration.requireExperimentalBuild())
  }
  func testWireRejectsUnknownOperations() {
    XCTAssertThrowsError(
      try HelperRequest.decode(Data(#"{"action":"execute-shell","name":"anything"}"#.utf8)))
  }
  func testWireRejectsDeepJSONBeforeCodableRecursion() {
    let data = Data(
      ("{\"action\":\"start\",\"name\":" + String(repeating: "[", count: 1000) + "0"
        + String(repeating: "]", count: 1000) + "}").utf8)
    XCTAssertThrowsError(try HelperRequest.decode(data))
  }
  func testWireRoundTripCarriesOnlyTypedCommands() throws {
    let message = HelperRequest(.select, name: "node", group: "APP-PROXY")
    let parsed = try HelperRequest.decode(JSONEncoder().encode(message))
    XCTAssertEqual(parsed.action, .select)
    XCTAssertEqual(parsed.group, "APP-PROXY")
    XCTAssertNil(parsed.settings)
  }
  func testTunGeneratorKeepsDNSAndProxyListenersDisabled() throws {
    let data = try ConfigurationBuilder.build(
      settings: Settings(), subscription: nil, secret: String(repeating: "x", count: 32),
      port: 49123, corePath: "/Library/Application Support/AppProxy/Core/mihomo", tun: true,
      tunDevice: "utun128")
    let config = try JSONDecoder().decode([String: JSONValue].self, from: data)
    XCTAssertEqual(config["tun"]?.object?["device"], .string("utun128"))
    XCTAssertEqual(config["tun"]?.object?["enable"], .bool(true))
    XCTAssertEqual(config["dns"]?.object?["enable"], .bool(false))
    XCTAssertEqual(config["mixed-port"], .number(0))
  }
}
