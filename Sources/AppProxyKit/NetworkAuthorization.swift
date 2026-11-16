import Foundation
import Security

/// One GUI-lifetime authorization object, also retained by the active supervisor.
/// External forms travel only through an anonymous pipe, never argv, environment or disk.
public final class NetworkAuthorization {
  public static let externalFormByteCount = MemoryLayout<AuthorizationExternalForm>.size
  private let reference: AuthorizationRef
  public init() throws {
    var reference: AuthorizationRef?
    guard AuthorizationCreate(nil, nil, [], &reference) == errAuthorizationSuccess, let reference
    else {
      throw AppProxyError("无法创建网络设置授权会话。")
    }
    self.reference = reference
  }
  deinit { AuthorizationFree(reference, []) }
  public func externalForm() throws -> Data {
    var form = AuthorizationExternalForm()
    guard AuthorizationMakeExternalForm(reference, &form) == errAuthorizationSuccess else {
      throw AppProxyError("无法向自己的监护进程传递网络授权。")
    }
    return withUnsafeBytes(of: &form) { Data($0) }
  }
  static func importForm(_ data: Data) throws -> AuthorizationRef {
    guard data.count == externalFormByteCount else { throw AppProxyError("网络授权管道数据无效。") }
    var form = AuthorizationExternalForm()
    _ = withUnsafeMutableBytes(of: &form) { data.copyBytes(to: $0) }
    var reference: AuthorizationRef?
    guard AuthorizationCreateFromExternalForm(&form, &reference) == errAuthorizationSuccess,
      let reference
    else {
      throw AppProxyError("无法接收应用的网络授权会话。")
    }
    return reference
  }
}

public enum ProxyStartCancellation {
  public static func request(in directory: URL) throws {
    try PrivateFiles.write(Data(), to: directory.appendingPathComponent("cancel-start"))
  }
  public static func requested(in directory: URL) -> Bool {
    FileManager.default.fileExists(atPath: directory.appendingPathComponent("cancel-start").path)
  }
}
