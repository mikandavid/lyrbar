// Draws the app icon: three lines of lyrics, the current one half sung.
//   swift scripts/make-icon.swift Support/Lyrbar.icns docs/images/icon.png
import AppKit

func render(_ pixels: Int) -> NSBitmapImageRep {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.current = graphics
    let context = graphics.cgContext
    context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    func color(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }

    // Apple's icon grid: an 824 pt tile with room for its shadow.
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 186, yRadius: 186)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24,
                      color: NSColor.black.withAlphaComponent(0.32).cgColor)
    color(0x2B1538).setFill()
    shape.fill()
    context.restoreGState()

    context.saveGState()
    shape.addClip()
    NSGradient(colors: [color(0xF0744A), color(0xA93A5B), color(0x4A2163), color(0x1D1233)],
               atLocations: [0, 0.34, 0.72, 1], colorSpace: .sRGB)!.draw(in: tile, angle: -68)
    NSGradient(starting: color(0xFFD29A, 0.55), ending: color(0xFFD29A, 0))!
        .draw(fromCenter: NSPoint(x: 260, y: 860), radius: 0,
              toCenter: NSPoint(x: 260, y: 860), radius: 520, options: [])
    context.restoreGState()

    // Left edge of all lines; the widths look like words that differ in length.
    func bar(y: CGFloat, width: CGFloat, height: CGFloat, _ fill: NSColor) {
        fill.setFill()
        NSBezierPath(roundedRect: NSRect(x: 236, y: y, width: width, height: height),
                     xRadius: height / 2, yRadius: height / 2).fill()
    }
    bar(y: 668, width: 372, height: 76, color(0xFFFFFF, 0.42))
    bar(y: 280, width: 440, height: 76, color(0xFFFFFF, 0.42))
    bar(y: 454, width: 552, height: 116, color(0xFFFFFF, 0.42))
    bar(y: 454, width: 356, height: 116, .white)
    return bitmap
}

func png(_ pixels: Int) -> Data { render(pixels).representation(using: .png, properties: [:])! }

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
