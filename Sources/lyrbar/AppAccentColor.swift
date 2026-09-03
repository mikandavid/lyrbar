import AppKit

enum AppAccentColor {
    /// Follow the user's macOS accent instead of reading their desktop image.
    /// This also updates automatically when the system appearance changes.
    static var current: NSColor { .controlAccentColor }
}
