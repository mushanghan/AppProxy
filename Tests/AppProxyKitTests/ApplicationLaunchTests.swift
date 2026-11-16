import AppKit
import CPlatform
import XCTest
@testable import AppProxyKit

final class ApplicationLaunchTests: XCTestCase {
  private func configuration() throws -> [String: JSONValue] {
    let sub = try SubscriptionImporter.parse(Data("proxies: [{name: LOCAL-TEST, type: http, server: 127.0.0.1, port: 12345}]".utf8))
    var settings = Settings()
    settings.systemProxyRouteAll = false
    settings.unknownProcessPolicy = .reject
    return try JSONDecoder().decode([String: JSONValue].self, from: ConfigurationBuilder.build(
      settings: settings, subscription: sub, secret: String(repeating: "s", count: 32), port: 43001,
      corePath: "/fixture/mihomo", mixedPort: 43002, applicationListener: true))
  }
  func testDedicatedListenerHasNoProcessLookupAndRejectsExpandedNetworkScope() throws {
    let config = try configuration()
    try ApplicationLaunchSession.validateListener(config)
    let mutations: [(String, JSONValue)] = [
      ("find-process-mode", .string("always")), ("allow-lan", .bool(true)),
      ("bind-address", .string("*")), ("mixed-port", .number(0)),
      ("port", .number(43003)), ("tun", .object(["enable": .bool(true)])),
      ("dns", .object(["enable": .bool(true)])), ("listeners", .array([])),
      ("rules", .array([.string("MATCH,DIRECT")])),
    ]
    for (key, value) in mutations {
      var unsafe = config
      unsafe[key] = value
      XCTAssertThrowsError(try ApplicationLaunchSession.validateListener(unsafe), key)
    }
  }
  func testLaunchPlanDoesNotMutateAmbientProxyAndKeepsLoopbackBypass() throws {
    let before = ProcessInfo.processInfo.environment
    let plan = try ApplicationProxyLaunch(port: 43002)
    XCTAssertEqual(plan.arguments, ["--proxy-server=http://127.0.0.1:43002"])
    XCTAssertEqual(plan.environment["HTTPS_PROXY"], "http://127.0.0.1:43002")
    XCTAssertEqual(plan.environment["https_proxy"], plan.environment["HTTPS_PROXY"])
    XCTAssertEqual(plan.environment["NO_PROXY"], "localhost,127.0.0.1,::1")
    XCTAssertEqual(ProcessInfo.processInfo.environment, before)
    XCTAssertThrowsError(try ApplicationProxyLaunch(port: 0))
    XCTAssertThrowsError(try ApplicationProxyLaunch(port: 65536))
  }
  func testSessionRejectsPIDReuseAndUnsafeRecordPermissions() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try PrivateFiles.directory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    var record = ApplicationLaunchSession(application: nil)
    record.supervisorPID = getpid()
    record.supervisorStart = ap_process_start_token(getpid()) + 1
    record.supervisorPath = CommandLine.arguments[0]
    XCTAssertFalse(record.supervisorIsAlive)
    try record.write(in: dir)
    XCTAssertEqual(try ApplicationLaunchSession.read(in: dir).supervisorPID, getpid())
    try FileManager.default.setAttributes([.posixPermissions: 0o644],
      ofItemAtPath: dir.appendingPathComponent(ApplicationLaunchSession.filename).path)
    XCTAssertThrowsError(try ApplicationLaunchSession.read(in: dir))
  }
  func testManagerReattachesToAnExistingPrivateSupervisorAndStopsIt() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let core = root.appendingPathComponent("Research/bin/mihomo")
    let supervisor = root.appendingPathComponent(".build/debug/AppProxySupervisor")
    guard FileManager.default.isExecutableFile(atPath: supervisor.path),
      FileManager.default.isExecutableFile(atPath: core.path) else { throw XCTSkip("Build the supervisor and fetch the official core first") }
    let temporary = FileManager.default.temporaryDirectory
    for directory in try FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)
      where directory.lastPathComponent.hasPrefix("AppProxy-") {
      if let record = try? ApplicationLaunchSession.read(in: directory), record.supervisorIsAlive {
        throw XCTSkip("A user-owned application listener is active; never adopt it in tests")
      }
    }
    let dir = temporary.appendingPathComponent("AppProxy-\(UUID().uuidString)")
    try PrivateFiles.directory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    var config = try configuration()
    let apiPort = Int(ap_available_port())
    var mixed = Int(ap_available_port())
    while mixed == apiPort { mixed = Int(ap_available_port()) }
    config["external-controller"] = .string("127.0.0.1:\(apiPort)")
    config["mixed-port"] = .number(Double(mixed))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    try PrivateFiles.write(encoder.encode(config), to: dir.appendingPathComponent("config.json"))
    try ApplicationLaunchSession(application: nil).write(in: dir)
    _ = try await CoreVerifier.verify(core)
    _ = try ApplicationLaunchSession.read(in: dir)
    try ApplicationLaunchSession.validateListener(try JSONDecoder().decode([String: JSONValue].self,
      from: Data(contentsOf: dir.appendingPathComponent("config.json"))))
    let validation = try await ProcessRunner.run(core, arguments: ["-t", "-d", dir.path, "-f", dir.appendingPathComponent("config.json").path])
    XCTAssertEqual(validation.code, 0, validation.output)
    let process = Process()
    process.executableURL = supervisor
    process.arguments = [core.path, dir.path, "--application-listener"]
    process.environment = ["HOME": dir.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    defer { if process.isRunning { process.terminate() } }
    let api = ControllerClient(port: apiPort, secret: String(repeating: "s", count: 32))
    var ready = false
    for _ in 0..<60 {
      if (try? await api.version()) != nil { ready = true; break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertTrue(ready, "Fixture supervisor alive=\(process.isRunning), exit=\(process.isRunning ? -1 : process.terminationStatus), directory=\(dir.path)")
    guard ready else { return }
    let manager = CoreManager()
    let adopted = try await manager.adoptApplicationSession(subscription: nil)
    XCTAssertTrue(adopted)
    let state = await manager.state
    let port = await manager.systemProxyPort
    XCTAssertEqual(state, .applicationProxy)
    XCTAssertEqual(port, mixed)
    await manager.stop()
    let stopped = await manager.state
    XCTAssertEqual(stopped, .stopped)
    for _ in 0..<30 where process.isRunning { try await Task.sleep(for: .milliseconds(100)) }
    XCTAssertFalse(process.isRunning)
    XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    await api.invalidate()
  }
  @MainActor func testWorkspacePassesLaunchSettingsAndRefusesAnExistingInstance() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("appproxy-launch-fixture-\(UUID().uuidString)")
    try PrivateFiles.directory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    let bundle = dir.appendingPathComponent("LaunchFixture.app")
    let macOS = bundle.appendingPathComponent("Contents/MacOS")
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    let identifier = "local.AppProxy.LaunchFixture." + UUID().uuidString
    let plist: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "fixture",
      "CFBundleName": "AppProxy Launch Fixture", "CFBundlePackageType": "APPL", "LSUIElement": true]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
      .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    let source = dir.appendingPathComponent("fixture.swift")
    try """
      import AppKit
      let environment = ProcessInfo.processInfo.environment.filter {
        ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy", "NO_PROXY", "no_proxy"].contains($0.key)
      }
      let result: [String: Any] = ["arguments": CommandLine.arguments, "environment": environment]
      let output = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("receipt.json")
      try JSONSerialization.data(withJSONObject: result).write(to: output)
      _ = NSApplication.shared
      DispatchQueue.main.asyncAfter(deadline: .now() + 20) { NSApplication.shared.terminate(nil) }
      NSApplication.shared.run()
      """.write(to: source, atomically: true, encoding: .utf8)
    let compile = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/xcrun"),
      arguments: ["swiftc", source.path, "-o", macOS.appendingPathComponent("fixture").path])
    XCTAssertEqual(compile.code, 0)
    let sign = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/codesign"),
      arguments: ["--force", "--sign", "-", bundle.path])
    XCTAssertEqual(sign.code, 0)
    let app = try ApplicationCatalog.inspect(bundle)
    defer { for running in NSRunningApplication.runningApplications(withBundleIdentifier: identifier) { running.terminate() } }
    try await ApplicationLauncher.launch(app, port: 43002)
    let receipt = dir.appendingPathComponent("receipt.json")
    for _ in 0..<50 where !FileManager.default.fileExists(atPath: receipt.path) {
      try await Task.sleep(for: .milliseconds(100))
    }
    let result = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: receipt))
    XCTAssertTrue(result["arguments"]?.array?.contains(.string("--proxy-server=http://127.0.0.1:43002")) == true)
    let plan = try ApplicationProxyLaunch(port: 43002)
    for (key, value) in plan.environment { XCTAssertEqual(result["environment"]?.object?[key], .string(value)) }
    XCTAssertThrowsError(try ApplicationLauncher.requireStopped(app))
  }
}
