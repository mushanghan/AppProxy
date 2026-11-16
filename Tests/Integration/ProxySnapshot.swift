import Foundation
import CryptoKit
import SystemConfiguration

func digest(_ object: Any) throws -> String {
  let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}
do {
  guard let preferences = SCPreferencesCreate(nil, "AppProxy Read-Only Verification" as CFString, nil),
    let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService]
  else { exit(1) }
  var hashes: [String: String] = [:]
  for service in services {
    guard let interface = SCNetworkServiceGetInterface(service),
      let name = SCNetworkInterfaceGetBSDName(interface) as String?, name.hasPrefix("en"),
      let id = SCNetworkServiceGetServiceID(service) as String?,
      let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
    else { continue }
    hashes[id] = try digest((SCNetworkProtocolGetConfiguration(proto) as? [String: Any]) ?? [:])
  }
  let global = (SCDynamicStoreCopyProxies(nil) as? [String: Any]) ?? [:]
  let output: [String: Any] = ["serviceDigests": hashes, "globalDigest": try digest(global),
    "httpPort": (global["HTTPPort"] as? NSNumber)?.intValue ?? 0,
    "httpsPort": (global["HTTPSPort"] as? NSNumber)?.intValue ?? 0,
    "socksPort": (global["SOCKSPort"] as? NSNumber)?.intValue ?? 0]
  print(String(decoding: try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]), as: UTF8.self))
} catch {
  fputs("Read-only proxy snapshot failed; values withheld.\n", stderr)
  exit(1)
}
