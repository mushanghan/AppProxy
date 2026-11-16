// Read-only bundle inspection via public AppKit. Does not launch the bundle.
import AppKit
import Foundation

let bundlePath = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL.path
let outputPath = CommandLine.arguments[2]
let icon = NSWorkspace.shared.icon(forFile: bundlePath)
guard icon.isValid else { fatalError("The package has no valid icon") }
let size = NSSize(width: 256, height: 256)
let rendered = NSImage(size: size, flipped: false) { rect in
  icon.draw(in: rect)
  return true
}
guard let tiff = rendered.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
  let png = bitmap.representation(using: .png, properties: [:]) else {
  fatalError("Unable to render the bundle icon")
}
try png.write(to: URL(fileURLWithPath: outputPath))
print("Rendered the application icon from the packaged bundle using NSWorkspace.")
