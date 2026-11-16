import CPlatform
import Foundation
import Security

public struct RunningProcess: Sendable, Identifiable {
  public let id: Int32
  public let path: String
}
public enum ApplicationCatalog {
  public static func inspect(_ url: URL) throws -> ManagedApplication {
    let url = url.standardizedFileURL.resolvingSymlinksInPath()
    guard url.pathExtension == "app", let bundle = Bundle(url: url),
      let identifier = bundle.bundleIdentifier,
      let executable = bundle.executableURL
    else { throw AppProxyError("请选择有效的 macOS .app 应用。") }
    let mainPath = executable.resolvingSymlinksInPath().path
    guard mainPath.hasPrefix(url.path + "/"),
      FileManager.default.isExecutableFile(atPath: mainPath)
    else { throw AppProxyError("应用主程序必须是安装包内的可执行文件。") }
    let identity = try signature(url)
    var paths = Set([mainPath])
    let contents = url.appendingPathComponent("Contents")
    for folder in ["Frameworks", "PlugIns", "XPCServices", "Helpers", "Resources"] {
      guard
        let walk = FileManager.default.enumerator(
          at: contents.appendingPathComponent(folder),
          includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])
      else { continue }
      var visited = 0
      for case let child as URL in walk {
        visited += 1
        if visited > 30000 { throw AppProxyError("应用辅助进程目录过大，无法安全完成扫描。") }
        if ["app", "xpc", "appex"].contains(child.pathExtension),
          let nested = Bundle(url: child), let exe = nested.executableURL
        {
          let canonical = exe.resolvingSymlinksInPath().path
          guard canonical.hasPrefix(url.path + "/") else { continue }
          guard let signed = try? signature(child), signed.team == identity.team else { continue }
          paths.insert(canonical)
        } else {
          // Network workers can be standalone Mach-O binaries (including in Resources).
          // Never infer ownership from a file name or a bundle-path prefix alone.
          let canonical = child.resolvingSymlinksInPath().path
          guard !paths.contains(canonical), canonical.hasPrefix(url.path + "/"),
            let team = identity.team,
            (try? child.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
            FileManager.default.isExecutableFile(atPath: canonical), isMachO(child),
            let signed = try? signature(child), signed.team == team
          else { continue }
          paths.insert(canonical)
        }
        guard paths.count <= 256 else { throw AppProxyError("应用签名可执行文件过多，无法安全生成分流规则。") }
      }
    }
    let name =
      (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
      ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
      ?? url.deletingPathExtension().lastPathComponent
    return ManagedApplication(
      name: name, bundleIdentifier: identifier, bundlePath: url.path,
      signingRequirement: identity.requirement, teamIdentifier: identity.team,
      executablePaths: paths.sorted())
  }
  private static func isMachO(_ url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    func word(_ bytes: Data, _ start: Int, _ count: Int = 4, little: Bool = false) -> UInt64 {
      let part = Array(bytes[start..<(start + count)])
      return (little ? Array(part.reversed()) : part).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
    func executableHeader(_ bytes: Data) -> Bool {
      guard bytes.count >= 16 else { return false }
      switch word(bytes, 0) {
      case 0xfeedface, 0xfeedfacf: return word(bytes, 12) == 2 // MH_EXECUTE
      case 0xcefaedfe, 0xcffaedfe: return word(bytes, 12, little: true) == 2
      default: return false
      }
    }
    guard let header = try? handle.read(upToCount: 16), header.count == 16 else { return false }
    if executableHeader(header) { return true }
    let magic = word(header, 0)
    guard [0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca].contains(magic) else { return false }
    let little = magic == 0xbebafeca || magic == 0xbfbafeca
    let wide = magic == 0xcafebabf || magic == 0xbfbafeca
    let count = word(header, 4, little: little)
    guard (1...32).contains(count), let size = try? handle.seekToEnd() else { return false }
    let stride = wide ? 32 : 20
    try? handle.seek(toOffset: 0)
    let tableSize = 8 + Int(count) * stride
    guard let table = try? handle.read(upToCount: tableSize), table.count == tableSize else { return false }
    for index in 0..<Int(count) {
      let offset = word(table, 8 + index * stride + 8, wide ? 8 : 4, little: little)
      guard offset >= UInt64(tableSize), offset <= size, size - offset >= 16 else { continue }
      try? handle.seek(toOffset: offset)
      if let slice = try? handle.read(upToCount: 16), executableHeader(slice) { return true }
    }
    return false
  }
  public static func refresh(_ app: ManagedApplication) throws -> ManagedApplication {
    var value = try inspect(URL(fileURLWithPath: app.bundlePath))
    guard value.bundleIdentifier == app.bundleIdentifier,
      try satisfies(URL(fileURLWithPath: value.bundlePath), requirement: app.signingRequirement)
    else {
      throw AppProxyError("应用签名身份发生变化，请删除后重新确认添加。")
    }
    value.id = app.id
    value.enabled = app.enabled
    value.route = app.route
    return value
  }
  public static func defaultChatGPT() throws -> ManagedApplication? {
    // Name is only a discovery hint. Identity and executable names always come from the installed bundle.
    let roots = [
      URL(fileURLWithPath: "/Applications"),
      FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
    ]
    for root in roots {
      let candidates =
        (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))
        ?? []
      for url in candidates
      where url.lastPathComponent.caseInsensitiveCompare("ChatGPT.app") == .orderedSame {
        return try inspect(url)
      }
    }
    return nil
  }
  public static func runningProcesses() -> [RunningProcess] {
    let count = max(1024, Int(ap_process_ids(nil, 0)) + 256)
    var ids = [Int32](repeating: 0, count: count)
    let actual = ids.withUnsafeMutableBufferPointer {
      ap_process_ids($0.baseAddress, Int32(count * MemoryLayout<Int32>.size))
    }
    guard actual > 0 else { return [] }
    return ids.prefix(min(Int(actual), count)).compactMap { pid in
      var bytes = [CChar](repeating: 0, count: 4096)
      let length = ap_process_path(pid, &bytes, 4096)
      guard length > 0 else { return nil }
      return RunningProcess(
        id: pid,
        path: String(
          decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }
  }
  private static func signature(_ url: URL) throws -> (requirement: String, team: String?) {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
      SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess
    else { throw AppProxyError("应用代码签名验证失败。") }
    var info: CFDictionary?
    guard
      SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        == errSecSuccess
    else { throw AppProxyError("无法读取应用签名。") }
    var req: SecRequirement?
    var text: CFString?
    guard SecCodeCopyDesignatedRequirement(code, [], &req) == errSecSuccess, let req,
      SecRequirementCopyString(req, [], &text) == errSecSuccess, let text
    else { throw AppProxyError("应用缺少可验证的签名要求。") }
    return (
      text as String, (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    )
  }
  private static func satisfies(_ url: URL, requirement: String) throws -> Bool {
    var code: SecStaticCode?
    var req: SecRequirement?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
      SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req
    else { return false }
    return SecStaticCodeCheckValidity(code, [], req) == errSecSuccess
  }
}
