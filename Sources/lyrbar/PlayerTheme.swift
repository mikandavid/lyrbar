import AppKit

/// Shared look and motion of the player. Anything a view needs to match its
/// neighbours lives here rather than in the view.
enum PlayerTheme {
    static let panelSize = NSSize(width: 400, height: 620)
    static let panelRadius: CGFloat = 14
    static let margin: CGFloat = 18

    static let ink = dynamic(light: NSColor(white: 0.08, alpha: 1), dark: .white)
    static let secondaryInk = dynamic(light: NSColor(white: 0.08, alpha: 0.68),
                                      dark: NSColor(white: 1, alpha: 0.68))
    static let tertiaryInk = dynamic(light: NSColor(white: 0.08, alpha: 0.48),
                                     dark: NSColor(white: 1, alpha: 0.46))
    static let fill = dynamic(light: NSColor(white: 0.08, alpha: 0.07),
                              dark: NSColor(white: 1, alpha: 0.10))
    static let track = dynamic(light: NSColor(white: 0.08, alpha: 0.14),
                               dark: NSColor(white: 1, alpha: 0.18))
    static let card = dynamic(light: NSColor(white: 1, alpha: 0.72),
                              dark: NSColor(white: 1, alpha: 0.09))
    static let hairline = dynamic(light: NSColor(white: 0, alpha: 0.16),
                                  dark: NSColor(white: 1, alpha: 0.16))

    /// The typeface of everything that sings: lyrics, song titles, headlines.
    /// Controls and small print stay in the system font. Text in a script the
    /// typeface lacks is set in the system font as a whole, never mixed.
    static func voiceFont(size: CGFloat, weight: CGFloat = 700, for text: String = "") -> NSFont {
        let system = NSFont.systemFont(ofSize: size, weight: .bold)
        guard let voice, text.unicodeScalars.allSatisfy({
            !$0.properties.isAlphabetic || voice.characters.contains($0)
        }) else { return system }
        let weightAxis = 0x77676874     // "wght"
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(
            voice.descriptor, [kCTFontVariationAttribute: [weightAxis: weight]] as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
    }

    private static let voice: (descriptor: CTFontDescriptor, characters: CharacterSet)? = {
        guard let data = Data(base64Encoded: funnelDisplayFont, options: .ignoreUnknownCharacters),
              let descriptor = CTFontManagerCreateFontDescriptorFromData(data as CFData) else { return nil }
        let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        return (descriptor, CTFontCopyCharacterSet(font) as CharacterSet)
    }()

    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.isDark ? dark : light }
    }

    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
    static var increaseContrast: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    /// Fast start, long soft landing.
    static var easeOut: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 0.9, 0.28, 1)
    }

    static func spring(_ keyPath: String, stiffness: CGFloat = 170,
                       damping: CGFloat = 24) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.stiffness = stiffness
        spring.damping = damping
        spring.duration = spring.settlingDuration
        return spring
    }

    /// Fades a view's new content in from `offset`. Used for anything that is
    /// replaced in place, such as titles and rows.
    @MainActor
    static func enter(_ view: NSView, offset: CGSize, duration: TimeInterval = 0.42,
                      delay: TimeInterval = 0) {
        guard let layer = view.layer else { return }
        let start = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = layer.opacity
        fade.duration = reduceMotion ? 0.15 : duration
        var animations = [fade]
        if !reduceMotion {
            for (path, value) in [("transform.translation.x", offset.width),
                                  ("transform.translation.y", offset.height)] where value != 0 {
                let move = CABasicAnimation(keyPath: path)
                move.fromValue = value
                move.toValue = 0
                move.duration = duration
                animations.append(move)
            }
        }
        for animation in animations {
            animation.beginTime = start
            animation.fillMode = .backwards
            animation.timingFunction = easeOut
            layer.add(animation, forKey: "enter." + (animation.keyPath ?? ""))
        }
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

extension NSView {
    /// Resolves a dynamic color for use on a layer of this view.
    func resolved(_ color: NSColor) -> CGColor {
        var result = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { result = color.cgColor }
        return result
    }

    func withoutLayerAnimations(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }
}

/// Top-down coordinates, matching how the player is laid out.
class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
