import CPlatform
import Foundation

public enum OwnedCoreProcess {
  private struct Record: Codable {
    let pid: Int32
    let start: UInt64
    let path: String
  }
  public static func record(pid: Int32, executable: URL, directory: URL) throws {
    let start = ap_process_start_token(pid)
    guard start != 0 else { throw AppProxyError("无法记录自己的核心进程身份。") }
    try PrivateFiles.write(
      JSONEncoder().encode(
        Record(
          pid: pid, start: start,
          path: executable.resolvingSymlinksInPath().path)),
      to: directory.appendingPathComponent("owned-core.json"))
  }
  public static func stop(directory: URL) async throws {
    let file = directory.appendingPathComponent("owned-core.json")
    guard FileManager.default.fileExists(atPath: file.path) else { return }
    let attrs = try file.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    let permissions = try FileManager.default.attributesOfItem(atPath: file.path)
    guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
      (attrs.fileSize ?? Int.max) < 16384,
      (permissions[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
    else { throw AppProxyError("自己的核心恢复记录不安全，未终止任何进程。") }
    let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
    guard record.pid > 1, record.start > 0, record.path.hasSuffix("/mihomo") else {
      throw AppProxyError("自己的核心恢复记录无效。")
    }
    func matches() -> Bool {
      guard ap_process_start_token(record.pid) == record.start else { return false }
      var bytes = [CChar](repeating: 0, count: 4096)
      guard ap_process_path(record.pid, &bytes, 4096) > 0 else { return false }
      return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        == record.path
    }
    if matches() { kill(record.pid, SIGTERM) }
    for _ in 0..<40 where matches() { try? await Task.sleep(for: .milliseconds(100)) }
    if matches() { kill(record.pid, SIGKILL) }
    for _ in 0..<20 where matches() { try? await Task.sleep(for: .milliseconds(100)) }
    guard !matches() else { throw AppProxyError("自己的核心未退出，运行记录已保留。") }
  }
}
