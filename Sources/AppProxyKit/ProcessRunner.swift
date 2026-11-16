import Foundation

public enum ProcessRunner {
  public struct Result: Sendable {
    public let code: Int32
    public let output: String
  }
  public static func run(
    _ executable: URL, arguments: [String], timeout: Duration = .seconds(10), directory: URL? = nil
  ) async throws -> Result {
    try await Task.detached(priority: .utility) {
      let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
        "appproxy-command-\(UUID().uuidString)")
      guard
        FileManager.default.createFile(
          atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600])
      else { throw AppProxyError("无法建立命令输出文件。") }
      defer { try? FileManager.default.removeItem(at: temp) }
      let handle = try FileHandle(forWritingTo: temp)
      defer { try? handle.close() }
      let process = Process()
      process.executableURL = executable
      process.arguments = arguments
      process.standardOutput = handle
      process.standardError = handle
      process.standardInput = FileHandle.nullDevice
      process.currentDirectoryURL = directory
      process.environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": directory?.path ?? FileManager.default.homeDirectoryForCurrentUser.path,
        "LANG": "en_US.UTF-8",
      ]
      try process.run()
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: timeout)
      while process.isRunning && clock.now < deadline && !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(50))
      }
      if process.isRunning {
        process.terminate()
        for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        throw AppProxyError("命令超时或已取消。")
      }
      let reader = try FileHandle(forReadingFrom: temp)
      defer { try? reader.close() }
      let data = try reader.read(upToCount: 32768) ?? Data()
      return Result(code: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }.value
  }
}
