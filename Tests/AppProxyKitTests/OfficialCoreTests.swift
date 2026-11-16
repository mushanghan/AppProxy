import CPlatform
import XCTest

@testable import AppProxyKit

final class OfficialCoreTests: XCTestCase {
  func testGeneratedSystemProxyListenerRoutesKnownSourcesAndSafelyHandlesUnknownSources()
    async throws
  {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let core = root.appendingPathComponent("Research/bin/mihomo")
    guard FileManager.default.fileExists(atPath: core.path) else {
      throw XCTSkip("Official core not downloaded")
    }
    _ = try await CoreVerifier.verify(core)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "appproxy-listener-\(UUID().uuidString)")
    try PrivateFiles.directory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fixture = Process()
    fixture.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    let portsFile = dir.appendingPathComponent("ports.json")
    fixture.arguments = [
      root.appendingPathComponent("Tests/Integration/http_proxy_fixture.py").path, portsFile.path,
    ]
    fixture.standardOutput = FileHandle.nullDevice
    fixture.standardError = FileHandle.nullDevice
    try fixture.run()
    defer { if fixture.isRunning { fixture.terminate() } }
    for _ in 0..<60 where !FileManager.default.fileExists(atPath: portsFile.path) {
      try await Task.sleep(for: .milliseconds(50))
    }
    let ports = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: portsFile))
    let upstream = try XCTUnwrap(ports["proxy"])
    let destination = try XCTUnwrap(ports["destination"])
    let otherClient = dir.appendingPathComponent("fixture-client")
    let compile = try await ProcessRunner.run(
      URL(fileURLWithPath: "/usr/bin/xcrun"),
      arguments: [
        "clang", root.appendingPathComponent("Tests/Integration/loopback_client.c").path, "-lcurl",
        "-o", otherClient.path,
      ])
    XCTAssertEqual(compile.code, 0)
    let sub = try SubscriptionImporter.parse(
      Data(
        """
        proxies: [{name: LOOPBACK-ONLY-UPSTREAM, type: http, server: 127.0.0.1, port: \(upstream)}]
        """.utf8))
    var trials: [[String: JSONValue]] = []
    for routeAll in [false, true] {
      var settings = Settings()
      settings.applications = [
        ManagedApplication(
          name: "Curl Fixture", bundleIdentifier: "test.fixture",
          bundlePath: "/test-fixture", signingRequirement: "fixture",
          executablePaths: ["/usr/bin/curl"])
      ]
      let apiPort = Int(ap_available_port())
      var mixed = Int(ap_available_port())
      while mixed == apiPort { mixed = Int(ap_available_port()) }
      let secret = try Keychain.randomBytes(count: 32).base64EncodedString()
      let file = dir.appendingPathComponent("config.json")
      try PrivateFiles.write(
        ConfigurationBuilder.build(
          settings: settings, subscription: sub,
          secret: secret, port: apiPort, corePath: core.path, mixedPort: mixed, routeAll: routeAll),
        to: file)
      let process = Process()
      process.executableURL = core
      process.arguments = ["-d", dir.path, "-f", file.path]
      process.environment = ["HOME": dir.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      defer { if process.isRunning { process.terminate() } }
      let api = ControllerClient(port: apiPort, secret: secret)
      var ready = false
      for _ in 0..<40 {
        if (try? await api.version()) != nil {
          ready = true
          break
        }
        try await Task.sleep(for: .milliseconds(50))
      }
      guard ready else {
        if process.isRunning { process.terminate() }
        XCTFail("Core did not start")
        return
      }
      for binary in [URL(fileURLWithPath: "/usr/bin/curl"), otherClient] {
        for scheme in ["http", "socks5h"] {
          let before =
            try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: portsFile))[
              "connects"] ?? 0
          let proxyURL = "\(scheme)://127.0.0.1:\(mixed)"
          let task = Task {
            try await ProcessRunner.run(
              binary,
              arguments: [
                "--silent", "--show-error", "--fail",
                "--noproxy", "", "--max-time", "3", "--proxy", proxyURL,
                "http://127.0.0.1:\(destination)/fixture",
              ])
          }
          var evidence: ConnectionEvidence?
          var observed: [String] = []
          for _ in 0..<20 {
            let active = try await api.connections()
            observed += active.map {
              "\($0.metadata.processPath ?? "unknown") \($0.rule) \($0.chains)"
            }
            evidence = active.first
            if evidence != nil { break }
            try await Task.sleep(for: .milliseconds(20))
          }
          let result = try await task.value
          XCTAssertEqual(result.code, 0)
          XCTAssertEqual(result.output, "local-proxy-fixture")
          let connection = try XCTUnwrap(
            evidence, "Expected a real connection, including unknown-source cases: \(observed)")
          // macOS may withhold process attribution for some launch contexts. Our contract is
          // to DIRECT unknown sources in app mode, never silently proxy them.
          let routed = routeAll || connection.metadata.processPath == "/usr/bin/curl"
          let after =
            try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: portsFile))[
              "connects"] ?? 0
          XCTAssertEqual(
            after - before, routed ? 1 : 0,
            "Local upstream: \(binary.path) \(scheme) global=\(routeAll) \(observed)")
          XCTAssertEqual(connection.chains.contains("LOOPBACK-ONLY-UPSTREAM"), routed)
          XCTAssertEqual(connection.chains.contains("DIRECT"), !routed)
          trials.append([
            "routeAll": .bool(routeAll), "scheme": .string(scheme),
            "sourceKnown": .bool(connection.metadata.processPath?.isEmpty == false),
            "rule": .string(connection.rule),
            "chains": .array(connection.chains.map(JSONValue.string)),
            "upstreamConnections": .number(Double(after - before)),
          ])
        }
      }
      await api.invalidate()
      process.terminate()
      for _ in 0..<40 where process.isRunning { try await Task.sleep(for: .milliseconds(50)) }
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
    let proof: [String: JSONValue] = [
      "scope": .string(
        "Generated listener, loopback HTTP/SOCKS only; no system preferences writes or remote nodes"
      ),
      "trials": .array(trials.map(JSONValue.object)),
    ]
    try JSONEncoder().encode(proof).write(
      to: root.appendingPathComponent("Research/system-proxy-listener.json"))
  }
  func testAnyTLSAndAutomaticGroupsWithOfficialCore() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let core = root.appendingPathComponent("Research/bin/mihomo")
    guard FileManager.default.fileExists(atPath: core.path) else {
      throw XCTSkip("Official core not downloaded")
    }
    _ = try await CoreVerifier.verify(core)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "appproxy-compatibility-\(UUID().uuidString)")
    try PrivateFiles.directory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    let snapshot = try SubscriptionImporter.parse(Data(SubscriptionCompatibilityTests.fixture.utf8))
    for automatic in [false, true] {
      var settings = Settings()
      settings.automaticLatencyTests = automatic
      let file = dir.appendingPathComponent("config.json")
      try PrivateFiles.write(
        ConfigurationBuilder.build(
          settings: settings, subscription: snapshot,
          secret: String(repeating: "x", count: 32), port: 49339, corePath: core.path), to: file)
      let result = try await ProcessRunner.run(
        core, arguments: ["-t", "-d", dir.path, "-f", file.path], directory: dir)
      XCTAssertEqual(result.code, 0, "Official core rejected AnyTLS / nested groups configuration")
    }
  }
  func testOfficialCoreValidatesGeneratedRulesWithHelperPaths() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let core = root.appendingPathComponent("Research/bin/mihomo")
    guard FileManager.default.fileExists(atPath: core.path) else {
      throw XCTSkip("Run scripts/fetch-core.py to enable official core validation.")
    }
    _ = try await CoreVerifier.verify(core)
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
      "appproxy-rule-test-\(UUID().uuidString)")
    try PrivateFiles.directory(tmp)
    defer { try? FileManager.default.removeItem(at: tmp) }
    var settings = Settings()
    settings.unknownProcessPolicy = .reject
    settings.applications = [
      ManagedApplication(
        name: "Fixture", bundleIdentifier: "test.fixture", bundlePath: "/Applications/Fixture.app",
        signingRequirement: "test",
        executablePaths: [
          "/Applications/Fixture.app/Contents/Frameworks/Engine.framework/Versions/123.4/Helpers/Helper (Service).app/Contents/MacOS/Helper (Service)"
        ])
    ]
    let sub = try SubscriptionImporter.parse(
      Data(
        """
        proxies:
          - name: TEST-ONLY-NOT-A-REAL-NODE
            type: socks5
            server: 192.0.2.1
            port: 9
            udp: false
        """.utf8))
    let config = try ConfigurationBuilder.build(
      settings: settings, subscription: sub, secret: String(repeating: "x", count: 32), port: 49339,
      corePath: core.path)
    let file = tmp.appendingPathComponent("config.json")
    try PrivateFiles.write(config, to: file)
    let result = try await ProcessRunner.run(
      core, arguments: ["-t", "-d", tmp.path, "-f", file.path], directory: tmp)
    XCTAssertEqual(result.code, 0, "Generated policy was rejected by pinned official core")
  }

  func testAuthenticatedControllerLogStream() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let core = root.appendingPathComponent("Research/bin/mihomo")
    guard FileManager.default.fileExists(atPath: core.path) else {
      throw XCTSkip("Official core not downloaded")
    }
    _ = try await CoreVerifier.verify(core)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "appproxy-log-test-\(UUID().uuidString)")
    try PrivateFiles.directory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    let port = Int(ap_available_port())
    let mixed = Int(ap_available_port())
    let destination = Int(ap_available_port())
    let secret = try Keychain.randomBytes(count: 32).base64EncodedString()
    var config = try JSONDecoder().decode(
      [String: JSONValue].self,
      from: ConfigurationBuilder.build(
        settings: Settings(), subscription: nil, secret: secret, port: port, corePath: core.path))
    config["mixed-port"] = .number(Double(mixed))
    let file = dir.appendingPathComponent("config.json")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    try PrivateFiles.write(encoder.encode(config), to: file)
    let process = Process()
    process.executableURL = core
    process.arguments = ["-d", dir.path, "-f", file.path]
    let outputURL = dir.appendingPathComponent("test-output.log")
    try PrivateFiles.write(Data(), to: outputURL)
    let output = try FileHandle(forWritingTo: outputURL)
    defer { try? output.close() }
    process.standardOutput = output
    process.standardError = output
    try process.run()
    defer { if process.isRunning { process.terminate() } }
    let client = ControllerClient(port: port, secret: secret)
    var ready = false
    for _ in 0..<20 {
      if (try? await client.version()) != nil {
        ready = true
        break
      }
      if !process.isRunning { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    guard ready else {
      await client.invalidate()
      XCTFail(
        LogRedactor.sanitize(try String(contentsOf: outputURL, encoding: .utf8), secrets: [secret]))
      return
    }
    let tun = try await client.tunStatus()
    XCTAssertFalse(tun.enable, "Local integration tests must never enable TUN")
    _ = try await client.recentLogs()
    var captured = false
    var lastLogs: [CoreLogEntry] = []
    var curlResults: [Int32] = []
    for _ in 0..<5 {
      let result = try await ProcessRunner.run(
        URL(fileURLWithPath: "/usr/bin/curl"),
        arguments: [
          "--silent", "--max-time", "1", "--noproxy", "", "--proxy", "http://127.0.0.1:\(mixed)",
          "http://127.0.0.1:\(destination)/",
        ], timeout: .seconds(3))
      curlResults.append(result.code)
      try await Task.sleep(for: .milliseconds(150))
      let logs = try await client.recentLogs()
      lastLogs = logs
      if logs.contains(where: { $0.message.contains("dial") && $0.level == "warning" }) {
        captured = true
        break
      }
    }
    let coreOutput = LogRedactor.sanitize(
      try String(contentsOf: outputURL, encoding: .utf8), secrets: [secret])
    XCTAssertTrue(
      captured,
      "Expected a real authenticated core dial-failure warning; curl=\(curlResults), logs=\(lastLogs.map { "\($0.level): \($0.message)" }), core=\(coreOutput)"
    )
    await client.invalidate()
    process.terminate()
    for _ in 0..<40 where process.isRunning { try await Task.sleep(for: .milliseconds(50)) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
  }
}
