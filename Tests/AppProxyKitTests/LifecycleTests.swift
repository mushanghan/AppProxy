import XCTest

@testable import AppProxyKit

final class LifecycleTests: XCTestCase {
  func testSystemProxyRequiresExplicitRoutingScopeBeforeAnyCoreOrAuthorization() async {
    let manager = CoreManager()
    do {
      try await manager.startSystemProxy(
        coreURL: URL(fileURLWithPath: "/nonexistent/mihomo"), settings: Settings(),
        subscription: SubscriptionSnapshot(proxies: []))
      XCTFail("Legacy nil routing scope must not silently start in application mode")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("请先选择"))
    }
    let state = await manager.state
    XCTAssertEqual(state, .stopped)
  }
  func testUnverifiedTunCannotBeEnabled() async {
    let manager = CoreManager()
    do {
      try await manager.enableApplicationProxy()
      XCTFail("Unverified TUN must never appear enabled")
    } catch { XCTAssertTrue(error.localizedDescription.contains("TUN")) }
    let state = await manager.state
    XCTAssertEqual(state, .stopped)
  }
  func testRejectsTamperedCoreBeforeExecuting() async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: temp)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: temp.path)
    do {
      _ = try await CoreVerifier.verify(temp)
      XCTFail()
    } catch { XCTAssertTrue(error.localizedDescription.contains("摘要")) }
  }
  func testSettingsPersistencePreservesApplicationPolicies() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SettingsStore(root: root)
    var settings = Settings()
    settings.unknownProcessPolicy = .reject
    settings.updateIntervalHours = 24
    try await store.save(settings)
    let loaded = try await store.load()
    XCTAssertEqual(loaded, settings)
    let attrs = try FileManager.default.attributesOfItem(
      atPath: root.appendingPathComponent("settings.json").path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
  }
  func testInvalidSettingsNeverSilentlyReset() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try PrivateFiles.directory(root)
    try PrivateFiles.write(Data("broken".utf8), to: root.appendingPathComponent("settings.json"))
    do {
      _ = try await SettingsStore(root: root).load()
      XCTFail()
    } catch {}
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("settings.json"), encoding: .utf8),
      "broken")
  }
  func testStopIsIdempotent() async {
    let manager = CoreManager()
    await manager.stop()
    await manager.stop()
    let state = await manager.state
    XCTAssertEqual(state, .stopped)
  }
}
