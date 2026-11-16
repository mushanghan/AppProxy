import AppProxyKit
import Darwin
import Foundation
import Security

/// Holds an XPC reply while actor work executes; all completion paths return once.
final class ReplyBox: @unchecked Sendable {
  let reply: (Data?, String?) -> Void
  init(_ reply: @escaping (Data?, String?) -> Void) { self.reply = reply }
}
final class HelperSession: NSObject, TunHelperProtocol, @unchecked Sendable {
  let id: UUID
  let uid: uid_t
  let runtime: HelperRuntime
  init(id: UUID, uid: uid_t, runtime: HelperRuntime) {
    self.id = id
    self.uid = uid
    self.runtime = runtime
  }
  func execute(_ request: Data, withReply reply: @escaping (Data?, String?) -> Void) {
    let response = ReplyBox(reply)
    Task {
      do { response.reply(try await runtime.execute(request, owner: id, uid: uid), nil) } catch {
        response.reply(nil, (error as? AppProxyError)?.message ?? "特权服务操作失败，敏感细节未输出。")
      }
    }
  }
}
final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
  let team: String
  let runtime: HelperRuntime
  init(team: String, bundle: URL) {
    self.team = team
    self.runtime = HelperRuntime(bundle: bundle)
  }
  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection)
    -> Bool
  {
    guard connection.effectiveUserIdentifier > 0 else { return false }
    let session = UUID()
    connection.setCodeSigningRequirement(
      HelperRegistration.requirement(identifier: "local.AppProxy", team: team))
    connection.exportedInterface = NSXPCInterface(with: TunHelperProtocol.self)
    connection.exportedObject = HelperSession(
      id: session, uid: connection.effectiveUserIdentifier, runtime: runtime)
    let runtime = runtime
    connection.invalidationHandler = { Task { await runtime.disconnect(session) } }
    connection.interruptionHandler = { Task { await runtime.disconnect(session) } }
    connection.resume()
    return true
  }
}
@main struct HelperMain {
  static func main() {
    guard geteuid() == 0 else { exit(77) }
    do {
      let team = try HelperRegistration.signingTeam()
      let bundle = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      guard bundle.path == "/Applications/AppProxy.app",
        let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
        info["AppProxyExperimentalTUN"] as? Bool == true
      else { exit(77) }
      var code: SecStaticCode?
      var requirement: SecRequirement?
      let expected = HelperRegistration.requirement(identifier: "local.AppProxy", team: team)
      guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
        SecRequirementCreateWithString(expected as CFString, [], &requirement) == errSecSuccess,
        let requirement,
        SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
      else { exit(77) }
      if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--supervise" {
        let id = CommandLine.arguments[2]
        Task {
          do {
            try await RootSupervisor.run(id: id)
            exit(0)
          } catch { exit(70) }
        }
        dispatchMain()
      }
      guard CommandLine.arguments.count == 1 else { exit(64) }
      let delegate = ListenerDelegate(team: team, bundle: bundle)
      let listener = NSXPCListener(machServiceName: HelperRegistration.serviceName)
      listener.delegate = delegate
      listener.resume()
      withExtendedLifetime((listener, delegate)) { dispatchMain() }
    } catch { exit(77) }
  }
}
