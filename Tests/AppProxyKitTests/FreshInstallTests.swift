import XCTest
@testable import AppProxyKit

final class FreshInstallTests: XCTestCase {
  func testNewProfileHasNoSubscriptionNodeOrCopiedApplicationPaths() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("AppProxy-fresh-profile-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SettingsStore(root: root)
    let settings = try await store.load()
    let subscription = try await SubscriptionVault(root: root).load()
    XCTAssertNil(subscription)
    XCTAssertNil(settings.selectedNode)
    XCTAssertTrue(settings.groupSelections.isEmpty)
    XCTAssertTrue(settings.applications.isEmpty, "Installed applications must be discovered on the recipient's Mac")
    XCTAssertFalse(settings.didDiscoverDefault)
    XCTAssertEqual(settings.unknownProcessPolicy, .direct)
    XCTAssertEqual(settings.updateIntervalHours, 0)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty,
      "Loading a fresh profile must not create a vault or import a developer profile")
  }
}
