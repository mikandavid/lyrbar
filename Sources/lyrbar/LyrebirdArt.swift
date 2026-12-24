import CoreGraphics

/// The lyrebird: three bars. The first one has an eye and a beak, the others are
/// its tail, and together they are a sound meter. The app icon, the menu bar glyph
/// and the animated bird are all drawn from these numbers (y pointing down).
enum LyrebirdArt {
    static let barWidth: CGFloat = 150
    /// Left edges of the bars, and their heights from the floor up.
    static let bars: [(x: CGFloat, height: CGFloat)] = [(90, 430), (274, 240), (458, 430)]
    static let floor: CGFloat = 430
    static let bounds = CGRect(x: 0, y: 0, width: 608, height: 430)
    /// Eye and beak, for a first bar of full height.
    static let eye = CGRect(x: 137, y: 47, width: 58, height: 58)
    static let beak: [CGPoint] = [CGPoint(x: 134, y: 30), CGPoint(x: 8, y: 82), CGPoint(x: 134, y: 134)]
    static let beakRounding: CGFloat = 14

    static func bar(_ index: Int, height: CGFloat? = nil) -> CGRect {
        let height = height ?? bars[index].height
        return CGRect(x: bars[index].x, y: floor - height, width: barWidth, height: height)
    }

    static var beakPath: CGPath {
        let path = CGMutablePath()
        path.addLines(between: beak)
        path.closeSubpath()
        return path
    }

    /// Fills the bird with `color` into a context whose y axis points down. The eye
    /// is a hole.
    static func draw(in context: CGContext, color: CGColor, asleep: Bool = false) {
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setFillColor(color)
        context.setStrokeColor(color)
        for index in bars.indices {
            context.addPath(CGPath(roundedRect: bar(index), cornerWidth: barWidth / 2,
                                   cornerHeight: barWidth / 2, transform: nil))
        }
        context.fillPath()
        context.setLineJoin(.round)
        context.setLineWidth(beakRounding)
        context.addPath(beakPath)
        context.drawPath(using: .fillStroke)
        context.setBlendMode(.clear)
        if asleep {
            context.fill(CGRect(x: eye.minX - 6, y: eye.midY - 10, width: eye.width + 12, height: 20))
        } else {
            context.fillEllipse(in: eye)
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// One-color bird for the menu bar, as large as fits `size` (y pointing up).
    static func drawGlyph(in context: CGContext, size: CGSize, asleep: Bool) {
        let scale = min(size.width / bounds.width, size.height / bounds.height)
        context.saveGState()
        context.translateBy(x: (size.width - bounds.width * scale) / 2,
                            y: (size.height + bounds.height * scale) / 2)
        context.scaleBy(x: scale, y: -scale)
        draw(in: context, color: CGColor(gray: 0, alpha: 1), asleep: asleep)
        context.restoreGState()
    }
}
