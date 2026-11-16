import CPlatform
import XCTest
@testable import AppProxyKit

final class ApplicationTerminationTests: XCTestCase {
  func testIdleCoreCanPrepareForApplicationTermination() async throws {
    let manager = CoreManager()
    try await manager.prepareForApplicationTermination()
    let state = await manager.state
    XCTAssertEqual(state, .stopped)
  }

  func testActiveListenerCanOutliveGUIAndBeAdoptedUntilTargetExits() async throws {
    let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let core = root.appendingPathComponent("Research/bin/mihomo")
    let supervisorURL = root.appendingPathComponent(".build/debug/AppProxySupervisor")
    let fixture = temporary.appendingPathComponent("target-\(UUID().uuidString)")
    let directory = temporary.appendingPathComponent("AppProxy-\(UUID().uuidString)")
    try PrivateFiles.directory(fixture)
    try PrivateFiles.directory(directory)
    defer {
      try? FileManager.default.removeItem(at: fixture)
      try? FileManager.default.removeItem(at: directory)
    }
    let source = fixture.appendingPathComponent("target.c")
    let executable = fixture.appendingPathComponent("target")
    try "#include <unistd.h>\nint main(void) { sleep(120); return 0; }\n"
      .write(to: source, atomically: true, encoding: .utf8)
    let compile = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/xcrun"),
      arguments: ["clang", source.path, "-o", executable.path])
    XCTAssertEqual(compile.code, 0)
    let target = Process()
    target.executableURL = executable
    try target.run()
    defer { if target.isRunning { target.terminate() } }
    let processPath = try XCTUnwrap(ApplicationCatalog.runningProcesses()
      .first(where: { $0.id == target.processIdentifier })?.path)
    let application = ManagedApplication(name: "Isolated test target", bundleIdentifier: "test.isolated.target",
      bundlePath: fixture.path, signingRequirement: "fixture", executablePaths: [processPath])
    try ApplicationLaunchSession(application: application).write(in: directory)
    let port = Int(ap_available_port())
    var mixed = Int(ap_available_port())
    while mixed == port { mixed = Int(ap_available_port()) }
    let secret = String(repeating: "t", count: 32)
    let subscription = try SubscriptionImporter.parse(Data(
      "proxies: [{name: LOCAL-TEST-ONLY, type: http, server: 127.0.0.1, port: 9}]".utf8))
    try PrivateFiles.write(ConfigurationBuilder.build(settings: Settings(), subscription: subscription,
      secret: secret, port: port, corePath: core.path, mixedPort: mixed, applicationListener: true),
      to: directory.appendingPathComponent("config.json"))
    let supervisor = Process()
    supervisor.executableURL = supervisorURL
    supervisor.arguments = [core.path, directory.path, "--application-listener"]
    supervisor.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "TMPDIR": temporary.path]
    supervisor.standardOutput = FileHandle.nullDevice
    supervisor.standardError = FileHandle.nullDevice
    try supervisor.run()
    defer { if supervisor.isRunning { supervisor.terminate() } }
    let observer = ControllerClient(port: port, secret: secret)
    var ready = false
    for _ in 0..<60 {
      if (try? await observer.version()) != nil { ready = true; break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertTrue(ready)
    guard ready else { return }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(ApplicationLaunchSession.hasProcesses(application.executablePaths))
    let manager = CoreManager()
    let adopted = try await manager.adoptApplicationSession(subscription: subscription, in: [directory])
    XCTAssertTrue(adopted)
    try await manager.prepareForApplicationTermination()
    XCTAssertTrue(supervisor.isRunning)
    XCTAssertTrue(target.isRunning)
    let version = try await observer.version()
    XCTAssertEqual(version.version, CoreVerifier.version)

    let reopened = CoreManager()
    let readopted = try await reopened.adoptApplicationSession(subscription: subscription, in: [directory])
    XCTAssertTrue(readopted)
    target.terminate()
    for _ in 0..<80 where supervisor.isRunning { try await Task.sleep(for: .milliseconds(100)) }
    XCTAssertFalse(supervisor.isRunning)
    await reopened.stop()
    let stopped = await reopened.state
    XCTAssertEqual(stopped, .stopped)
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    await observer.invalidate()
  }
}
