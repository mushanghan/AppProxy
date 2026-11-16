import XCTest

@testable import AppProxyKit

final class ApplicationCatalogTests: XCTestCase {
  func testDiscoversSignedResourceHelperWithoutTrustingScriptsOrEscapingSymlinks() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let application = directory.appendingPathComponent("Fixture.app")
    let resources = application.appendingPathComponent("Contents/Resources")
    let helper = resources.appendingPathComponent("Worker.app")
    func createBundle(_ url: URL, name: String) throws -> URL {
      let contents = url.appendingPathComponent("Contents")
      let binaries = contents.appendingPathComponent("MacOS")
      try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
      let plist: [String: String] = ["CFBundleIdentifier": "local.AppProxy.test.\(name)",
        "CFBundleName": name, "CFBundleExecutable": name, "CFBundlePackageType": "APPL"]
      try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: contents.appendingPathComponent("Info.plist"))
      let executable = binaries.appendingPathComponent(name)
      try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
      return executable
    }
    _ = try createBundle(application, name: "Fixture")
    let helperExecutable = try createBundle(helper, name: "Worker")
    let script = resources.appendingPathComponent("UntrustedWorker")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let outside = directory.appendingPathComponent("Outside.app")
    let outsideExecutable = try createBundle(outside, name: "Outside")
    try FileManager.default.createSymbolicLink(
      at: resources.appendingPathComponent("Escaping.app"), withDestinationURL: outside)
    for bundle in [outside, helper, application] {
      let signed = try await ProcessRunner.run(
        URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["--force", "--sign", "-", bundle.path])
      XCTAssertEqual(signed.code, 0)
    }
    let inspected = try ApplicationCatalog.inspect(application)
    XCTAssertTrue(inspected.executablePaths.contains(helperExecutable.resolvingSymlinksInPath().path))
    XCTAssertFalse(inspected.executablePaths.contains(script.path))
    XCTAssertFalse(inspected.executablePaths.contains(outsideExecutable.path))
  }
}
