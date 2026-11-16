// Visual QA only: renders the production SwiftUI overview without a core, vault,
// model, or network actions. The node label is read from existing local settings.
import AppKit
import SwiftUI

@main struct RenderControls {
  @MainActor static func main() throws {
    _ = NSApplication.shared
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let output = root.appendingPathComponent("Research/UI-0.2.4")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let settings = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/AppProxy/settings.json")
    let values = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]
    let node = values?["selectedNode"] as? String ?? "尚未导入节点"
    for (name, scheme) in [("Light", ColorScheme.light), ("Dark", ColorScheme.dark)] {
      let view = ProxyOverview(active: false, busy: false, status: "未开启", selected: node,
        nodes: [node], delay: nil, toggle: {}, select: { _ in })
        .frame(width: 600, height: 540)
        .background(scheme == .dark ? Color(nsColor: .init(white: 0.12, alpha: 1)) : Color(nsColor: .init(white: 0.97, alpha: 1)))
        .environment(\.colorScheme, scheme)
      // ImageRenderer cannot draw the AppKit-backed Menu control. Render the real
      // NSHostingView instead; this captures only our own view, never the screen.
      let hosting = NSHostingView(rootView: view)
      hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 540)
      let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
      window.contentView = hosting
      hosting.layoutSubtreeIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.2))
      guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)
      else { throw NSError(domain: "AppProxy visual QA", code: 1) }
      hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
      guard let png = bitmap.representation(using: .png, properties: [:])
      else { throw NSError(domain: "AppProxy visual QA", code: 2) }
      try png.write(to: output.appendingPathComponent("Overview-\(name).png"))
      window.orderOut(nil)
    }
    print("Rendered the production overview in light and dark appearances; no network actions.")
  }
}
