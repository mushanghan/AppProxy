import AppProxyKit
import XCTest
@testable import AppProxy

private actor DownloadAttempts {
  private(set) var count = 0
  func fail() throws -> Data {
    count += 1
    throw AppProxyError("测试下载失败")
  }
}

@MainActor final class AppModelMaintenanceTests: XCTestCase {
  private func makeModel(attempts: DownloadAttempts) -> AppModel {
    // Monitoring disabled: no vault reads, user-session adoption, network observers or cores.
    AppModel(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
      startMonitoring: false, downloadSubscription: { _ in try await attempts.fail() })
  }
  private func overdueRecord(now: Date) -> SubscriptionRecord {
    var snapshot = SubscriptionSnapshot(proxies: [])
    snapshot.importedAt = now.addingTimeInterval(-7 * 3600)
    return SubscriptionRecord(snapshot: snapshot, url: "https://example.invalid/subscription")
  }
  private func waitForAction(_ model: AppModel) async throws {
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertFalse(model.busy)
  }
  func testOverdueUpdateWaitsForSessionEndAndThenRetriesWithBackoff() async throws {
    let attempts = DownloadAttempts()
    let model = makeModel(attempts: attempts)
    let now = Date()
    model.settings.updateIntervalHours = 6
    model.subscription = overdueRecord(now: now)
    let original = model.subscription?.snapshot
    for tick in 0..<220 {
      model.runScheduledMaintenance(state: .applicationProxy, now: now.addingTimeInterval(Double(tick * 3)))
    }
    let deferredAttempts = await attempts.count
    XCTAssertEqual(deferredAttempts, 0)
    XCTAssertFalse(model.busy)
    XCTAssertNil(model.error)
    XCTAssertEqual(model.subscription?.snapshot, original)
    XCTAssertEqual(model.events.filter { $0.contains("自动更新已延后") }.count, 1)

    model.runScheduledMaintenance(state: .stopped, now: now)
    try await waitForAction(model)
    let firstAttempt = await attempts.count
    XCTAssertEqual(firstAttempt, 1)
    XCTAssertNil(model.error)
    XCTAssertTrue(model.events.contains { $0.contains("测试下载失败") })
    model.runScheduledMaintenance(state: .stopped, now: now.addingTimeInterval(299))
    XCTAssertFalse(model.busy)
    let backoffAttempts = await attempts.count
    XCTAssertEqual(backoffAttempts, 1)
    model.runScheduledMaintenance(state: .stopped, now: now.addingTimeInterval(301))
    try await waitForAction(model)
    let retriedAttempts = await attempts.count
    XCTAssertEqual(retriedAttempts, 2)
    XCTAssertEqual(model.subscription?.snapshot, original)
  }
  func testAutomaticFailuresAreLoggedAndManualFailuresStillPresentAnAlert() async throws {
    let model = makeModel(attempts: DownloadAttempts())
    let refusal = AppProxyError("请先退出专用启动的应用，再停止入口或修改配置。")
    model.perform(background: true) { throw refusal }
    try await waitForAction(model)
    XCTAssertNil(model.error)
    XCTAssertTrue(model.events.contains { $0.contains(refusal.message) })
    model.perform { throw refusal }
    try await waitForAction(model)
    XCTAssertEqual(model.error, refusal.message)
    model.testLatency(background: true)
    try await waitForAction(model)
    XCTAssertEqual(model.error, refusal.message, "A background failure must preserve an existing user alert")
  }
  func testScheduledLatencyFailureDoesNotPresentAnAlert() async throws {
    let model = makeModel(attempts: DownloadAttempts())
    model.settings.automaticLatencyTests = true
    model.subscription = SubscriptionRecord(snapshot: SubscriptionSnapshot(proxies: [["name": .string("LOCAL-TEST-ONLY")]]), url: nil)
    model.runScheduledMaintenance(state: .applicationProxy)
    try await waitForAction(model)
    XCTAssertNil(model.error)
    XCTAssertTrue(model.events.contains { $0.contains("请先启动核心") })
    let coreState = await model.core.state
    XCTAssertEqual(coreState, .stopped)
  }
}
