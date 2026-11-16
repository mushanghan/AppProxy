import CryptoKit
import Foundation
import Security

public enum PrivateFiles {
  public static func directory(_ url: URL) throws {
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
    guard values.isSymbolicLink != true, values.isDirectory == true else {
      throw AppProxyError("存储目录不是普通目录。")
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
  }
  public static func write(_ data: Data, to url: URL) throws {
    let temp = url.deletingLastPathComponent().appendingPathComponent(".write-\(UUID().uuidString)")
    guard
      FileManager.default.createFile(
        atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600])
    else { throw AppProxyError("无法建立安全临时文件。") }
    defer { try? FileManager.default.removeItem(at: temp) }
    let handle = try FileHandle(forWritingTo: temp)
    do {
      try handle.write(contentsOf: data)
      try handle.synchronize()
      try handle.close()
    } catch {
      try? handle.close()
      throw error
    }
    guard rename(temp.path, url.path) == 0 else { throw AppProxyError("无法原子保存文件。") }
  }
}
public actor SettingsStore {
  private let root: URL
  public init(root: URL) { self.root = root }
  public func load() throws -> Settings {
    try PrivateFiles.directory(root)
    let file = root.appendingPathComponent("settings.json")
    guard FileManager.default.fileExists(atPath: file.path) else { return Settings() }
    do {
      let value = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: file))
      guard value.schemaVersion == 1 else { throw AppProxyError("配置版本不兼容。") }
      return value
    } catch { throw AppProxyError("本地设置损坏或版本不兼容，原文件已保留。") }
  }
  public func save(_ settings: Settings) throws {
    try PrivateFiles.directory(root)
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    try PrivateFiles.write(e.encode(settings), to: root.appendingPathComponent("settings.json"))
  }
}
public enum Keychain {
  public static func loadOrCreateKey(service: String) throws -> SymmetricKey {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: "vault-key",
    ]
    var query = base
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecSuccess, let data = item as? Data, data.count == 32 {
      return SymmetricKey(data: data)
    }
    guard status == errSecItemNotFound else { throw AppProxyError("无法读取钥匙串密钥（\(status)）。") }
    let data = try randomBytes(count: 32)
    var add = base
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let created = SecItemAdd(add as CFDictionary, nil)
    guard created == errSecSuccess else { throw AppProxyError("无法保存钥匙串密钥（\(created)）。") }
    return SymmetricKey(data: data)
  }
  public static func randomBytes(count: Int) throws -> Data {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes {
      SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!)
    }
    guard status == errSecSuccess else { throw AppProxyError("系统安全随机数生成失败。") }
    return data
  }
}
public actor SubscriptionVault {
  private let root: URL
  public init(root: URL) { self.root = root }
  public func load() throws -> SubscriptionRecord? {
    let file = root.appendingPathComponent("subscription.sealed")
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    do {
      let key = try Keychain.loadOrCreateKey(service: "local.AppProxy.vault")
      let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
      let plain = try AES.GCM.open(sealed, using: key)
      return try JSONDecoder().decode(SubscriptionRecord.self, from: plain)
    } catch let e as AppProxyError { throw e } catch {
      throw AppProxyError("订阅解密失败，原文件已保留。请检查钥匙串访问。")
    }
  }
  public func save(_ record: SubscriptionRecord) throws {
    try PrivateFiles.directory(root)
    let key = try Keychain.loadOrCreateKey(service: "local.AppProxy.vault")
    let plain = try JSONEncoder().encode(record)
    guard let sealed = try AES.GCM.seal(plain, using: key).combined else {
      throw AppProxyError("订阅加密失败。")
    }
    try PrivateFiles.write(sealed, to: root.appendingPathComponent("subscription.sealed"))
  }
  public func remove() throws {
    let file = root.appendingPathComponent("subscription.sealed")
    if FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
  }
}
