import CPlatform
import XCTest

@testable import AppProxyKit

private final class MemoryProxyPreferences: ProxyPreferences {
  var services: [NetworkServiceProxy]
  var beforeCommit: (() throws -> Void)?
  var failCommit = false
  init(_ services: [NetworkServiceProxy]) { self.services = services }
  func update(_ transform: ([NetworkServiceProxy]) throws -> [NetworkServiceProxy]) throws {
    let next = try transform(services)
    try beforeCommit?()
    if failCommit { throw AppProxyError("Fixture commit failure") }
    services = next
  }
}

final class SystemProxyTests: XCTestCase {
  func testOnlyOwnChildCanBeSuspendedAndStopIsObservedWithoutReapingIt() async throws {
    XCTAssertEqual(ap_suspend_child(getpid()), 0)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["10"]
    try process.run()
    defer {
      if process.isRunning {
        kill(process.processIdentifier, SIGCONT)
        process.terminate()
      }
    }
    let token = ap_process_start_token(process.processIdentifier)
    XCTAssertEqual(ap_suspend_child(process.processIdentifier), 1)
    XCTAssertEqual(ap_process_start_token(process.processIdentifier), token)
    XCTAssertTrue(process.isRunning)
    kill(process.processIdentifier, SIGCONT)
    process.terminate()
    for _ in 0..<40 where process.isRunning { try await Task.sleep(for: .milliseconds(50)) }
    XCTAssertFalse(process.isRunning)
  }
  func testAuthorizationReferenceCanBeImportedWithoutGrantingNetworkRights() throws {
    let authorization = try NetworkAuthorization()
    let form = try authorization.externalForm()
    XCTAssertEqual(form.count, NetworkAuthorization.externalFormByteCount)
    // Creating preference sessions does not commit changes or request administrator rights.
    _ = try MacProxyPreferences(externalAuthorization: form)
    _ = try MacProxyPreferences(externalAuthorization: try authorization.externalForm())
    XCTAssertThrowsError(try MacProxyPreferences(externalAuthorization: Data()))
  }
  func testStartupCancellationMarkerIsPrivateAndVisibleToSupervisor() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "appproxy-cancel-test-\(UUID().uuidString)")
    try PrivateFiles.directory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    XCTAssertFalse(ProxyStartCancellation.requested(in: dir))
    try ProxyStartCancellation.request(in: dir)
    XCTAssertTrue(ProxyStartCancellation.requested(in: dir))
    let attrs = try FileManager.default.attributesOfItem(
      atPath: dir.appendingPathComponent("cancel-start").path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
  }
  func testConcurrentJournalTransactionsAreRejectedUntilLockReleased() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "appproxy-lock-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let first = SystemProxyJournal(url: dir.appendingPathComponent("recovery.json"))
    let second = SystemProxyJournal(url: first.url)
    try first.withLock {
      XCTAssertThrowsError(
        try second.withLock { XCTFail("Concurrent recovery transaction acquired the lock") })
    }
    XCTAssertEqual(try second.withLock { 42 }, 42)
  }
  let original: [String: JSONValue] = [
    "HTTPEnable": .number(1), "HTTPProxy": .string("127.0.0.1"),
    "HTTPPort": .number(7914), "HTTPSEnable": .number(0), "ProxyAutoConfigEnable": .number(1),
    "ProxyAutoConfigURLString": .string("https://example.test/pac?token=NEVER-BACKUP-THIS"),
    "ExceptionsList": .array([.string("*.local")]), "FTPEnable": .number(0),
  ]
  func testExactRestorationIncludingAbsentKeysAndExceptions() {
    let applied = SystemProxyPolicy.applying(to: original, port: 49000)
    XCTAssertEqual(applied["ExceptionsList"], original["ExceptionsList"])
    XCTAssertEqual(applied["ProxyAutoConfigURLString"], original["ProxyAutoConfigURLString"])
    let restored = SystemProxyPolicy.restoring(current: applied, original: original, port: 49000)
    XCTAssertEqual(restored.values, original)
    XCTAssertNil(restored.values["SOCKSPort"])
    XCTAssertEqual(restored.result.externallyChanged, 0)
  }
  func testExternalProxyChangesArePreservedByEndpointFamily() {
    var applied = SystemProxyPolicy.applying(to: original, port: 49000)
    applied["HTTPProxy"] = .string("other.example")
    applied["HTTPPort"] = .number(8080)
    applied["ExceptionsList"] = .array([.string("new.local")])
    let restored = SystemProxyPolicy.restoring(current: applied, original: original, port: 49000)
    XCTAssertEqual(restored.values["HTTPProxy"], .string("other.example"))
    XCTAssertEqual(restored.values["HTTPPort"], .number(8080))
    XCTAssertEqual(restored.values["HTTPSEnable"], original["HTTPSEnable"])
    XCTAssertEqual(restored.values["ExceptionsList"], applied["ExceptionsList"])
    XCTAssertEqual(restored.result.externallyChanged, 1)
  }
  func testChangingPACURLPreventsReEnablingExternalPAC() {
    var applied = SystemProxyPolicy.applying(to: original, port: 49000)
    applied["ProxyAutoConfigURLString"] = .string("https://new.example/pac")
    let restored = SystemProxyPolicy.restoring(
      current: applied, original: original, port: 49000,
      originalPACFingerprint: SystemProxyPolicy.pacFingerprint(original))
    XCTAssertEqual(restored.values["ProxyAutoConfigEnable"], .number(0))
    XCTAssertEqual(restored.values["ProxyAutoConfigURLString"], applied["ProxyAutoConfigURLString"])
    XCTAssertGreaterThan(restored.result.externallyChanged, 0)
  }
  private func withSession(
    _ work: (SystemProxySession, MemoryProxyPreferences, SystemProxyJournal) throws -> Void
  ) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "appproxy-preferences-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let backend = MemoryProxyPreferences([
      NetworkServiceProxy(id: "fixture-wifi", values: original),
      NetworkServiceProxy(id: "other-location", values: original, eligibleForInstallation: false),
    ])
    let journal = SystemProxyJournal(url: dir.appendingPathComponent("recovery.json"))
    try work(SystemProxySession(preferences: backend, journal: journal), backend, journal)
  }
  func testDurableBackupBeforeCommitAndNoPACCredentialsInJournal() throws {
    try withSession { session, backend, journal in
      backend.beforeCommit = {
        XCTAssertNotNil(try journal.load())
        let text = try String(contentsOf: journal.url, encoding: .utf8)
        XCTAssertFalse(text.contains("NEVER-BACKUP-THIS"))
        let permissions = try FileManager.default.attributesOfItem(atPath: journal.url.path)
        XCTAssertEqual((permissions[.posixPermissions] as? NSNumber)?.intValue, 0o600)
      }
      try session.install(port: 49000, runID: UUID().uuidString)
      XCTAssertEqual(backend.services[0].values["HTTPPort"], .number(49000))
      XCTAssertEqual(backend.services[1].values, original)
      backend.beforeCommit = nil
      _ = try session.restore(allowLiveOwner: true)
      XCTAssertEqual(backend.services[0].values, original)
      XCTAssertNil(try journal.load())
      XCTAssertEqual(try session.restore(allowLiveOwner: true).restored, 0)
    }
  }
  func testFailedCommitKeepsBackupAndRecoveryHandlesUnchangedPreferences() throws {
    try withSession { session, backend, journal in
      backend.failCommit = true
      XCTAssertThrowsError(try session.install(port: 49000, runID: UUID().uuidString))
      XCTAssertNotNil(try journal.load())
      XCTAssertEqual(backend.services[0].values, original)
      backend.failCommit = false
      _ = try session.restore(allowLiveOwner: true)
      XCTAssertEqual(backend.services[0].values, original)
      XCTAssertNil(try journal.load())
    }
  }
  func testFailedRestoreRetainsBackupAndDoesNotPretendSuccess() throws {
    try withSession { session, backend, journal in
      try session.install(port: 49000, runID: UUID().uuidString)
      backend.failCommit = true
      XCTAssertThrowsError(try session.restore(allowLiveOwner: true))
      XCTAssertNotNil(try journal.load())
      XCTAssertEqual(backend.services[0].values["HTTPPort"], .number(49000))
    }
  }
  func testRecoveryRejectsLiveSessionAndRepeatedInstall() throws {
    try withSession { session, _, _ in
      try session.install(port: 49000, runID: UUID().uuidString)
      XCTAssertThrowsError(try session.restore())
      XCTAssertThrowsError(try session.install(port: 49001, runID: UUID().uuidString))
    }
  }
  func testCancellationBeforeCommitDoesNotCreateRecoveryRecord() throws {
    try withSession { session, backend, journal in
      XCTAssertThrowsError(
        try session.install(port: 49000, runID: UUID().uuidString, shouldContinue: { false }))
      XCTAssertNil(try journal.load())
      XCTAssertEqual(backend.services[0].values, original)
    }
  }
  func testRestoreAfterNetworkLocationSwitchStillRestoresOriginalService() throws {
    try withSession { session, backend, _ in
      try session.install(port: 49000, runID: UUID().uuidString)
      backend.services[0] = NetworkServiceProxy(
        id: "fixture-wifi", values: backend.services[0].values, eligibleForInstallation: false)
      _ = try session.restore(allowLiveOwner: true)
      XCTAssertEqual(backend.services[0].values, original)
      XCTAssertEqual(backend.services[1].values, original)
    }
  }
  func testOldSettingsDecodeWithoutSystemProxyModeField() throws {
    var settings = Settings()
    settings.applications = []
    let data = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(Settings.self, from: data)
    XCTAssertNil(decoded.systemProxyRouteAll)
  }
  func testSystemProxyConfigurationHasNoTunOrDNSAndExplicitRuleMode() throws {
    let sub = SubscriptionSnapshot(proxies: [
      [
        "name": .string("fixture"), "type": .string("socks5"),
        "server": .string("192.0.2.1"), "port": .number(9),
      ]
    ])
    for routeAll in [false, true] {
      let data = try ConfigurationBuilder.build(
        settings: Settings(), subscription: sub,
        secret: String(repeating: "x", count: 32), port: 49001, corePath: "/verified/mihomo",
        mixedPort: 49000, routeAll: routeAll)
      let config = try JSONDecoder().decode([String: JSONValue].self, from: data)
      XCTAssertEqual(config["mixed-port"], .number(49000))
      XCTAssertEqual(config["bind-address"], .string("127.0.0.1"))
      XCTAssertEqual(config["tun"]?.object?["enable"], .bool(false))
      XCTAssertEqual(config["dns"]?.object?["enable"], .bool(false))
      let rules = config["rules"]?.array?.compactMap(\.string) ?? []
      XCTAssertEqual(rules.last, routeAll ? "MATCH,REJECT" : "MATCH,DIRECT")
      XCTAssertEqual(rules.contains("MATCH,APP-PROXY"), routeAll)
    }
  }
}
