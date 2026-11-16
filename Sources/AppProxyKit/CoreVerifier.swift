import CryptoKit
import Foundation

public enum CoreVerifier {
  public static let version = "v1.19.33"
  public static let archiveSHA256 =
    "060b64b0f2c9a310831db0fe4adb2878de67bfa606c311813c1f13966aa504b6"
  public static let executableSHA256 =
    "f3e8ae41397c08cbf900ce1f7c8a168285d29954e9bca5d84d69a2b2561adfe9"
  public static func verify(_ url: URL) async throws -> String {
    #if !arch(arm64)
      throw AppProxyError("当前打包的官方内核仅支持 Apple Silicon。Intel 需单独审核官方 x86_64 内核。")
    #else
      try await Task.detached(priority: .utility) {
        let attrs = try url.resourceValues(forKeys: [
          .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
          (attrs.fileSize ?? 0) < 150_000_000,
          FileManager.default.isExecutableFile(atPath: url.path)
        else { throw AppProxyError("未找到可执行的已验证 Mihomo 内核。") }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard
          SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == executableSHA256
        else {
          throw AppProxyError("Mihomo 摘要不匹配。只接受已固定的官方 v1.19.33 arm64 构建。")
        }
        guard data.count > 8, Array(data.prefix(8)) == [0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1]
        else { throw AppProxyError("内核不是 arm64 Mach-O。") }
      }.value
      let result = try await ProcessRunner.run(url, arguments: ["-v"])
      guard result.code == 0, result.output.contains("Mihomo Meta \(version) darwin arm64") else {
        throw AppProxyError("Mihomo 版本或架构验证失败。")
      }
      return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    #endif
  }
  public static func locate(bundle: Bundle = .main) -> URL {
    if let resources = bundle.resourceURL {
      let url = resources.appendingPathComponent("Core/mihomo")
      if FileManager.default.fileExists(atPath: url.path) { return url }
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
      "Research/bin/mihomo")
  }
}
