// Draws the app icon from the same numbers as the bird in the app, so put both
// files together to run it:
//   cat Sources/lyrbar/LyrebirdArt.swift scripts/make-icon.swift > /tmp/icon.swift
//   swift /tmp/icon.swift Support/Lyrbar.icns docs/images/icon.png
import AppKit

let graphite = CGColor(srgbRed: 0x1E / 255, green: 0x1E / 255, blue: 0x21 / 255, alpha: 1)
let white = CGColor(srgbRed: 0xF7 / 255, green: 0xF7 / 255, blue: 0xF8 / 255, alpha: 1)

func png(_ pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: CGFloat(pixels) / 1024, y: -CGFloat(pixels) / 1024)
    // Apple's icon grid: an 824 pt tile in a 1024 pt canvas.
    context.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                           cornerWidth: 186, cornerHeight: 186, transform: nil))
    context.setFillColor(graphite)
    context.fillPath()
    // The beak weighs little, so the bars decide where the middle is.
    let bird = LyrebirdArt.bounds, scale: CGFloat = 0.94
    context.translateBy(x: 512 - (bird.midX + 22) * scale, y: 512 - bird.midY * scale)
    context.scaleBy(x: scale, y: scale)
    LyrebirdArt.draw(in: context, color: white)
    return bitmap.representation(using: .png, properties: [:])!
}

let icns = URL(fileURLWithPath: CommandLine.arguments[1])
let set = FileManager.default.temporaryDirectory.appendingPathComponent("Lyrbar-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try png(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try png(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", "-o", icns.path, set.path]
try tool.run()
tool.waitUntilExit()
try FileManager.default.removeItem(at: set)
if CommandLine.arguments.count > 2 { try png(512).write(to: URL(fileURLWithPath: CommandLine.arguments[2])) }
