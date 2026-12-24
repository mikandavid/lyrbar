import AppKit
import CoreImage

struct RGBColor: Equatable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// `hue`, `saturation` and `lightness` are all in 0...1.
    init(hue: Double, saturation: Double, lightness: Double) {
        let chroma = (1 - abs(2 * lightness - 1)) * saturation
        let sector = (hue - hue.rounded(.down)) * 6
        let second = chroma * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
        let base = lightness - chroma / 2
        let (r, g, b): (Double, Double, Double)
        switch sector {
        case ..<1: (r, g, b) = (chroma, second, 0)
        case ..<2: (r, g, b) = (second, chroma, 0)
        case ..<3: (r, g, b) = (0, chroma, second)
        case ..<4: (r, g, b) = (0, second, chroma)
        case ..<5: (r, g, b) = (second, 0, chroma)
        default: (r, g, b) = (chroma, 0, second)
        }
        self.init(red: r + base, green: g + base, blue: b + base)
    }

    var hsl: (hue: Double, saturation: Double, lightness: Double) {
        let high = max(red, green, blue), low = min(red, green, blue)
        let lightness = (high + low) / 2, delta = high - low
        guard delta > 0.0001 else { return (0, 0, lightness) }
        let saturation = delta / (1 - abs(2 * lightness - 1))
        var hue: Double
        if high == red { hue = (green - blue) / delta }
        else if high == green { hue = (blue - red) / delta + 2 }
        else { hue = (red - green) / delta + 4 }
        hue /= 6
        if hue < 0 { hue += 1 }
        return (hue, min(1, saturation), lightness)
    }

    var luminance: Double {
        func linear(_ v: Double) -> Double {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func contrast(with other: RGBColor) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
}

/// The two colors the player borrows from an album cover: a quiet surface and
/// an accent for progress and active controls. Only hue and saturation come
/// from the cover; lightness is ours, which keeps text legible on any artwork.
struct ArtworkPalette: Equatable, Sendable {
    var hue: Double
    var saturation: Double

    static let neutral = ArtworkPalette(hue: 0, saturation: 0)

    func surface(dark: Bool) -> RGBColor {
        dark ? RGBColor(hue: hue, saturation: min(0.36, saturation * 0.5), lightness: 0.135)
             : RGBColor(hue: hue, saturation: min(0.55, saturation * 0.75), lightness: 0.925)
    }

    func accent(dark: Bool) -> RGBColor {
        let background = surface(dark: dark)
        let strength = min(0.98, max(0.85, saturation))
        // Without a hue, only brightness can tell "on" from "off".
        if saturation == 0 { return RGBColor(hue: 0, saturation: 0, lightness: dark ? 0.96 : 0.1) }
        var lightness = dark ? 0.66 : 0.44
        var color = RGBColor(hue: hue, saturation: strength, lightness: lightness)
        // Yellow and blue sit at opposite ends of perceived brightness, so
        // walk the lightness until the accent clearly separates.
        while color.contrast(with: background) < 3.2, lightness > 0.1, lightness < 0.95 {
            lightness += dark ? 0.02 : -0.02
            color = RGBColor(hue: hue, saturation: strength, lightness: lightness)
        }
        return color
    }

    static func extract(from image: CGImage) -> ArtworkPalette {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return .neutral }

        let binCount = 24
        var weight = [Double](repeating: 0, count: binCount)
        var x = weight, y = weight, saturation = weight
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let color = RGBColor(red: Double(pixels[index]) / 255,
                                 green: Double(pixels[index + 1]) / 255,
                                 blue: Double(pixels[index + 2]) / 255).hsl
            // Vivid areas carry the character of a cover, even small ones next
            // to a lot of murky color, so chroma counts disproportionately.
            let chroma = color.saturation * (1 - abs(2 * color.lightness - 1))
            guard chroma > 0.08 else { continue }
            let w = chroma * chroma
            let bin = min(binCount - 1, Int(color.hue * Double(binCount)))
            weight[bin] += w
            x[bin] += w * cos(color.hue * 2 * .pi)
            y[bin] += w * sin(color.hue * 2 * .pi)
            saturation[bin] += w * color.saturation
        }
        guard weight.reduce(0, +) / Double(side * side) > 0.004 else { return .neutral }
        func neighborhood(_ values: [Double], _ bin: Int) -> Double {
            values[(bin + binCount - 1) % binCount] + values[bin] + values[(bin + 1) % binCount]
        }
        let best = (0..<binCount).max { neighborhood(weight, $0) < neighborhood(weight, $1) }!
        var hue = atan2(neighborhood(y, best), neighborhood(x, best)) / (2 * .pi)
        if hue < 0 { hue += 1 }
        return ArtworkPalette(hue: hue,
                              saturation: neighborhood(saturation, best) / neighborhood(weight, best))
    }
}

/// A decoded cover with everything the player derives from it.
final class Artwork: @unchecked Sendable {
    let image: NSImage
    let palette: ArtworkPalette
    /// Blurred covers for the ambient glow, limited in brightness so text
    /// stays readable over a white or black cover.
    let darkGlow: CGImage?
    let lightGlow: CGImage?

    private static let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cover = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        image = NSImage(cgImage: cover, size: NSSize(width: cover.width, height: cover.height))
        palette = .extract(from: cover)
        darkGlow = Self.glow(cover, scale: 0.62, bias: 0)
        lightGlow = Self.glow(cover, scale: 0.36, bias: 0.64)
    }

    /// `scale` and `bias` squeeze the brightness range without shifting hues.
    private static func glow(_ cover: CGImage, scale: CGFloat, bias: CGFloat) -> CGImage? {
        let side: CGFloat = 96
        let input = CIImage(cgImage: cover)
        let scaled = input.transformed(by: CGAffineTransform(
            scaleX: side / input.extent.width, y: side / input.extent.height))
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        let output = scaled.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 13])
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.35])
            .applyingFilter("CIColorClamp")
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: scale, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: scale, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: scale, w: 0),
                "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0),
            ])
            .cropped(to: bounds)
        return context.createCGImage(output, from: bounds)
    }
}

/// Downloads and derives artwork off the main thread, with a small memory cache.
@MainActor
final class ArtworkLoader {
    static let shared = ArtworkLoader()
    private let cache = NSCache<NSString, Artwork>()

    private init() { cache.countLimit = 60 }

    func cached(_ url: String) -> Artwork? { cache.object(forKey: url as NSString) }

    func load(_ urlString: String) async -> Artwork? {
        if let hit = cached(urlString) { return hit }
        guard let url = URL(string: urlString),
              let (data, _) = try? await AppNetwork.session.data(from: url) else { return nil }
        let artwork = await Task.detached(priority: .userInitiated) { Artwork(data: data) }.value
        if let artwork { cache.setObject(artwork, forKey: urlString as NSString) }
        return artwork
    }
}
