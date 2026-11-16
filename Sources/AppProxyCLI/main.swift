import AppProxyKit
import Foundation

@main struct CLI {
  static func main() async {
    do {
      let args = Array(CommandLine.arguments.dropFirst())
      switch args.first {
      case "system-proxy-preview":
        let services = try MacProxyPreferences.inspect().filter(\.eligibleForInstallation)
        let ports = services.compactMap { service -> Int? in
          if case .number(let port) = service.values["HTTPPort"] { return Int(port) }
          return nil
        }
        print(
          "Physical services in current network location: \(services.count); configured HTTP ports: \(ports)"
        )
        print("Read-only inspection; no authorization request or preferences write.")
      case "check-subscription":
        guard args.count == 1, let address = readLine(), address.utf8.count <= 8192 else {
          throw AppProxyError("请通过标准输入提供 HTTPS 订阅地址，不要把令牌放入命令行参数。")
        }
        let data = try await SubscriptionDownloader.download(address)
        let snapshot = try SubscriptionImporter.parse(data)
        let coreURL = CoreVerifier.locate()
        _ = try await CoreVerifier.verify(coreURL)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
          "AppProxy-validation-\(UUID().uuidString)")
        try PrivateFiles.directory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        try PrivateFiles.write(
          ConfigurationBuilder.build(
            settings: Settings(), subscription: snapshot,
            secret: Keychain.randomBytes(count: 32).base64EncodedString(), port: 43999,
            corePath: coreURL.path), to: config)
        let validation = try await ProcessRunner.run(
          coreURL,
          arguments: ["-t", "-d", directory.path, "-f", config.path], directory: directory)
        guard validation.code == 0 else { throw AppProxyError("官方内核拒绝了配置；敏感输出未显示。") }
        let counts = Dictionary(grouping: snapshot.proxies, by: { $0["type"]?.string ?? "unknown" })
          .mapValues(\.count)
        struct Report: Encodable {
          let nodes: Int
          let groups: Int
          let nodeTypes: [String: Int]
          let officialCoreValidation: Bool
          let tunEnabled: Bool
        }
        let report = Report(
          nodes: snapshot.proxies.count, groups: snapshot.groups.count,
          nodeTypes: counts, officialCoreValidation: true, tunEnabled: false)
        print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
      case "inspect-app":
        guard args.count == 2 else {
          throw AppProxyError("用法: appproxyctl inspect-app /Applications/Example.app")
        }
        let app = try ApplicationCatalog.inspect(URL(fileURLWithPath: args[1]))
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try e.encode(app), as: UTF8.self))
      case "preview-app-rules":
        guard (2...3).contains(args.count) else {
          throw AppProxyError("用法: appproxyctl preview-app-rules /Applications/Example.app [core-path]；只读规则预览。")
        }
        let app = try ApplicationCatalog.inspect(URL(fileURLWithPath: args[1]))
        var settings = Settings()
        settings.applications = [app]
        settings.systemProxyRouteAll = false
        // Syntax context only: never connects to this loopback fixture or reports it as a node.
        let fixture = SubscriptionSnapshot(proxies: [["name": .string("RULE-PREVIEW-ONLY"),
          "type": .string("http"), "server": .string("127.0.0.1"), "port": .number(9)]])
        let data = try ConfigurationBuilder.build(
          settings: settings, subscription: fixture, secret: String(repeating: "x", count: 32),
          port: 49555, corePath: args.count == 3 ? args[2] : CoreVerifier.locate().path)
        let config = try JSONDecoder().decode([String: JSONValue].self, from: data)
        struct Preview: Encodable {
          let scope: String
          let application: ManagedApplication
          let rules: [JSONValue]
        }
        let preview = Preview(scope: "Rule syntax only; no nodes, traffic or system changes",
          application: app, rules: config["rules"]?.array ?? [])
        print(String(decoding: try JSONEncoder().encode(preview), as: UTF8.self))
      case "verify-core":
        let url = args.count > 1 ? URL(fileURLWithPath: args[1]) : CoreVerifier.locate()
        print(try await CoreVerifier.verify(url))
      case "diagnose":
        print(await NetworkDiagnostics.inspect().summary)
      case "smoke", "hold":
        let core = CoreManager()
        var settings = Settings()
        settings.didDiscoverDefault = true
        let url = args.count > 1 ? URL(fileURLWithPath: args[1]) : CoreVerifier.locate()
        try await core.startDiagnostic(coreURL: url, settings: settings, subscription: nil)
        let api = try await core.client()
        print("Controller: \(try await api.version().version)")
        print(
          "Proxies: \(try await api.proxies().count); connections: \(try await api.connections().count)"
        )
        if args.first == "hold" {
          print("READY")
          fflush(stdout)
          try await Task.sleep(for: .seconds(60))
        }
        await core.stop()
        print("Stopped: no TUN or system network changes")
      default:
        print(
          "AppProxy diagnostics\n  inspect-app <app>\n  preview-app-rules <app> [core-path]\n  verify-core [binary]\n  diagnose\n  smoke [binary]\n  check-subscription (HTTPS URL via stdin; validation only)\nNo command enables TUN or modifies the system network."
        )
      }
    } catch {
      fputs("AppProxy: \((error as? AppProxyError)?.message ?? "操作失败；为保护敏感信息，不输出原始错误。")\n", stderr)
      exit(1)
    }
  }
}
