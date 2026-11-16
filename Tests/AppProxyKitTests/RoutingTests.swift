import XCTest

@testable import AppProxyKit

final class RoutingTests: XCTestCase {
  func app(
    _ name: String = "ChatGPT",
    path: String = "/Applications/ChatGPT.app/Contents/MacOS/InstalledExecutable",
    enabled: Bool = true, route: AppRoute = .proxy
  ) -> ManagedApplication {
    ManagedApplication(
      name: name, bundleIdentifier: "observed.identifier", bundlePath: "/Applications/\(name).app",
      signingRequirement: "identifier \"observed.identifier\"", executablePaths: [path],
      enabled: enabled, route: route)
  }
  func build(_ apps: [ManagedApplication], unknown: UnknownProcessPolicy = .direct) throws
    -> [String: JSONValue]
  {
    var settings = Settings()
    settings.applications = apps
    settings.unknownProcessPolicy = unknown
    let sub = SubscriptionSnapshot(proxies: [
      [
        "name": .string("test-fixture"), "type": .string("socks5"), "server": .string("192.0.2.1"),
        "port": .number(443),
      ]
    ])
    return try JSONDecoder().decode(
      [String: JSONValue].self,
      from: ConfigurationBuilder.build(
        settings: settings, subscription: sub, secret: String(repeating: "x", count: 32),
        port: 49555, corePath: "/verified/mihomo"))
  }
  func testUnselectedApplicationsCannotReachProxyRule() throws {
    let config = try build([app(), app("Safari", path: "/System/Safari", enabled: false)])
    let rules = try XCTUnwrap(config["rules"]?.array?.compactMap(\.string))
    XCTAssertEqual(rules.last, "MATCH,DIRECT")
    XCTAssertFalse(rules.contains { $0.contains("Safari") })
    XCTAssertFalse(rules.contains { $0.hasPrefix("DOMAIN") })
    XCTAssertEqual(
      rules.first, ConfigurationBuilder.pathRule("/verified/mihomo", destination: "DIRECT"))
  }
  func testProxyPathHasRejectFallbackForUnsupportedUDP() throws {
    let rules = try XCTUnwrap(build([app()])["rules"]?.array?.compactMap(\.string))
    let index = try XCTUnwrap(rules.firstIndex { $0.hasSuffix(",APP-PROXY") })
    XCTAssertEqual(
      rules[index + 1],
      ConfigurationBuilder.pathRule(app().executablePaths[0], destination: "REJECT"))
  }
  func testDifferentApplicationsHaveIndependentPolicies() throws {
    let config = try build([app(), app("Safari", path: "/System/Safari", route: .direct)])
    XCTAssertTrue(
      config["rules"]!.array!.contains(
        .string(ConfigurationBuilder.pathRule("/System/Safari", destination: "DIRECT"))))
  }
  func testUnknownRejectDoesNotRejectAllNonTargetApps() throws {
    let rules = try XCTUnwrap(
      build([app()], unknown: .reject)["rules"]?.array?.compactMap(\.string))
    XCTAssertEqual(Array(rules.suffix(2)), ["PROCESS-PATH-REGEX,^$,REJECT", "MATCH,DIRECT"])
  }
  func testNoListenersOrSystemDNSInDiagnosticConfig() throws {
    let config = try build([])
    XCTAssertEqual(config["mixed-port"], .number(0))
    XCTAssertEqual(config["tun"]?.object?["enable"], .bool(false))
    XCTAssertEqual(config["dns"]?.object?["enable"], .bool(false))
    XCTAssertEqual(config["external-controller"], .string("127.0.0.1:49555"))
    XCTAssertNil(config["external-controller-unix"])
  }
  func testDuplicateProcessOwnershipRejected() {
    XCTAssertThrowsError(try build([app(), app("Other")]))
  }
  func testPathInjectionRejected() {
    XCTAssertThrowsError(try build([app(path: "/evil,APP-PROXY\nMATCH,APP-PROXY")]))
  }
  func testProxyRequiresRealImportedNode() {
    var settings = Settings()
    settings.applications = [app()]
    XCTAssertThrowsError(
      try ConfigurationBuilder.build(
        settings: settings, subscription: nil, secret: String(repeating: "x", count: 32),
        port: 49555, corePath: "/verified/mihomo"))
  }
  func testSubscriptionUpdateDoesNotOwnAppSettings() throws {
    var settings = Settings()
    settings.applications = [app(), app("Safari", path: "/System/Safari", route: .reject)]
    let before = try JSONEncoder().encode(settings)
    _ = try ConfigurationBuilder.build(
      settings: settings,
      subscription: SubscriptionSnapshot(proxies: [["name": .string("new-node")]]),
      secret: String(repeating: "x", count: 32), port: 49555, corePath: "/verified/mihomo")
    let after = try JSONEncoder().encode(settings)
    XCTAssertEqual(
      try JSONDecoder().decode(Settings.self, from: before),
      try JSONDecoder().decode(Settings.self, from: after))
  }
  func testCorePathMayNotBeProxied() {
    XCTAssertThrowsError(try build([app(path: "/verified/mihomo")]))
  }
}
