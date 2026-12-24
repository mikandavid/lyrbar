import AppKit

/// What the menu bar looks like right now, on the screen with the notch.
struct MenuBarSnapshot: Equatable {
    struct Item: Equatable {
        var minX: CGFloat
        var width: CGFloat
        var maxX: CGFloat { minX + width }

        /// New items scale up into place. Their proportions give away how wide
        /// they are going to be, so there is no need to wait for the end. The
        /// frame is rounded outwards on every side, which makes this the most
        /// the width can turn out to be.
        static func finalWidth(width: CGFloat, height: CGFloat, fullHeight: CGFloat) -> CGFloat {
            guard height > 4, height < fullHeight else { return width }
            return (width * fullHeight / (height - 2)).rounded(.up)
        }
    }

    /// The item's window as AppKit reports it. While macOS hides the item this
    /// is a parking position, not a place on screen.
    var own: Item
    var isVisible: Bool
    /// Every other visible item right of the notch.
    var others: [Item]
    /// The right edge of the notch.
    var leftLimit: CGFloat
}

/// Decides how wide the menu bar item should be.
///
/// macOS hides an item that does not fit beside the notch, and other items come
/// and go: a microphone indicator, a screen recording, a timer. Two rules keep
/// that from turning into flicker:
///
/// - The free space is worked out from the *other* items only, so it is the same
///   number whether this item is visible or hidden, and at any width.
/// - Shrinking happens at once, because a hidden item is useless. Growing waits
///   for calm, and longer each time it turns out to have been premature.
struct StatusItemFit {
    static let minimum: CGFloat = 80
    /// macOS adds this to the item's width to get its window.
    static let padding: CGFloat = 16
    /// Free space to leave beside the notch. Measured on macOS 26: 21 pt is
    /// enough, with 17 pt macOS starts hiding items.
    static let clearance: CGFloat = 22

    private static let settle: TimeInterval = 0.06
    private static let growAfter: TimeInterval = 1
    private static let longestGrowDelay: TimeInterval = 30
    private static let longestRetry: TimeInterval = 600

    struct Decision: Equatable {
        /// The new width, nil to keep the current one.
        var width: CGFloat?
        /// When to look again, nil to wait for the next event.
        var checkAgain: TimeInterval?
    }

    /// The surroundings, compared with enough tolerance for a neighbour that is
    /// still growing into the width predicted for it.
    private struct Key {
        var count: Int
        var taken: CGFloat
        var isVisible: Bool

        func isLike(_ other: Key) -> Bool {
            count == other.count && isVisible == other.isVisible && abs(taken - other.taken) <= 4
        }
    }

    private(set) var width: CGFloat
    var preferred: CGFloat

    private var key: Key?
    private var keySince: TimeInterval = 0
    /// Since when the same number of items has been visible.
    private var countSince: TimeInterval = 0
    /// Since when the visible item has been wider than it should be.
    private var tooWideSince: TimeInterval?
    private var hiddenSince: TimeInterval?
    private var changedAt: TimeInterval = -.infinity
    private var grewAt: TimeInterval = -.infinity
    private var growDelay = StatusItemFit.growAfter
    /// Set when macOS hid the item although it should have fit, so something
    /// takes space that cannot be seen from here.
    private var cap: (width: CGFloat, key: Key, until: TimeInterval)?
    private var retry: TimeInterval = 60

    init(preferred: CGFloat, snapshot: MenuBarSnapshot?) {
        self.preferred = preferred
        width = Self.clamp(preferred, to: snapshot.flatMap(Self.room))
    }

    /// The widest the item can be beside the others, nil while the menu bar
    /// itself is hidden, for example in full screen.
    static func room(in snapshot: MenuBarSnapshot) -> CGFloat? {
        guard var end = snapshot.others.map(\.maxX).max() else { return nil }
        if snapshot.isVisible { end = max(end, snapshot.own.maxX) }
        let taken = snapshot.others.reduce(0) { $0 + $1.width }
        return (end - snapshot.leftLimit - taken - clearance - padding).rounded(.down)
    }

    static func clamp(_ preferred: CGFloat, to room: CGFloat?) -> CGFloat {
        guard let room else { return preferred }
        return min(preferred, max(minimum, room))
    }

    /// The user picked a width, which applies without waiting.
    mutating func choose(_ newValue: CGFloat, snapshot: MenuBarSnapshot?) {
        preferred = newValue
        width = Self.clamp(newValue, to: snapshot.flatMap(Self.room))
        cap = nil
    }

    mutating func update(_ snapshot: MenuBarSnapshot, at now: TimeInterval) -> Decision {
        guard let room = Self.room(in: snapshot) else {
            return Decision(checkAgain: width < preferred ? 1 : nil)
        }
        // Parked left of the notch: a menu bar manager put it there on purpose.
        if !snapshot.isVisible, snapshot.own.maxX <= snapshot.leftLimit {
            return Decision(checkAgain: 1)
        }

        let newKey = Key(count: snapshot.others.count,
                         taken: snapshot.others.reduce(0) { $0 + $1.width },
                         isVisible: snapshot.isVisible)
        if key.map({ !$0.isLike(newKey) }) ?? true {
            if key?.count != newKey.count || key?.isVisible != newKey.isVisible { countSince = now }
            key = newKey
            keySince = now
        }
        hiddenSince = snapshot.isVisible ? nil : hiddenSince ?? now
        let calm = now - keySince

        var target = Self.clamp(preferred, to: room)
        if let cap {
            var before = cap.key
            before.isVisible = newKey.isVisible
            if !before.isLike(newKey) {
                if calm >= Self.settle { self.cap = nil; retry = 60 }
            } else if now < cap.until {
                target = min(target, cap.width)
            }
        }

        if !snapshot.isVisible {
            tooWideSince = nil
            // Several items can arrive together, but do not wait for long.
            // After a resize, macOS needs a moment to bring the item back.
            guard now - countSince >= Self.settle, now - changedAt >= 0.3 else {
                return Decision(checkAgain: 0.03)
            }
            if target < width - 0.5 {
                // It was hidden soon after growing, so growing came too early.
                growDelay = now - grewAt < 10 ? min(growDelay * 4, Self.longestGrowDelay) : Self.growAfter
                return resize(to: target, at: now)
            }
            guard now - changedAt >= 0.5, calm >= 0.5 else { return Decision(checkAgain: 0.05) }
            guard width > Self.minimum else { return Decision(checkAgain: 1) }
            let parkedRoom = snapshot.own.maxX - snapshot.leftLimit - Self.clearance - Self.padding
            let tighter = max(Self.minimum, min(parkedRoom, width - 16).rounded(.down))
            cap = (tighter, newKey, now + retry)
            retry = min(retry * 2, Self.longestRetry)
            return resize(to: tighter, at: now)
        }

        if target < width - 0.5 {
            // Still on screen, so there is time to see whether it lasts.
            let since = tooWideSince ?? now
            tooWideSince = since
            guard now - since >= 0.8 else { return Decision(checkAgain: 0.1) }
            return resize(to: target, at: now)
        }
        tooWideSince = nil
        // A few points are not worth moving everything for.
        if target > width + 0.5, target >= preferred || target - width >= 16 {
            guard calm >= growDelay, now - changedAt >= growDelay else { return Decision(checkAgain: 0.25) }
            grewAt = now
            return resize(to: target, at: now)
        }
        if now - changedAt < 1 { return Decision(checkAgain: 0.1) }
        return Decision(checkAgain: width < preferred ? 1 : nil)
    }

    private mutating func resize(to target: CGFloat, at now: TimeInterval) -> Decision {
        width = target
        changedAt = now
        tooWideSince = nil
        return Decision(width: target, checkAgain: 0.05)
    }
}

/// Reads the menu bar. Window positions need no permission; window names would.
@MainActor
final class MenuBarReader {
    /// The window macOS shows the item in, once recognised. On current systems
    /// it belongs to Control Center, so `NSWindow.windowNumber` is no help.
    private var hostWindow: Int?
    private var searchingSince: TimeInterval?
    /// True until the item has been recognised, while a look is worth repeating.
    var isSearching: Bool { searchingSince != nil }

    /// Finds the item among the visible windows. Size and place have to agree,
    /// except at first, when the item may still be scaling up around its center.
    static func recognise(_ own: MenuBarSnapshot.Item, known: Int?,
                          among windows: [(number: Int, bounds: CGRect)]) -> Int? {
        if let exact = windows.first(where: {
            abs($0.bounds.minX - own.minX) < 1.5 && abs($0.bounds.width - own.width) < 1.5
        }) { return exact.number }
        if let known { return known }
        return windows.first { abs($0.bounds.midX - (own.minX + own.width / 2)) < 1.5 }?.number
    }

    func read(_ window: NSWindow?) -> MenuBarSnapshot? {
        guard let window, let primary = NSScreen.screens.first,
              let screen = NSScreen.screens.first(where: { $0.auxiliaryTopRightArea != nil }),
              let free = screen.auxiliaryTopRightArea,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        // With several displays the item may be on one without a notch.
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        if NSScreen.screens.contains(where: { $0 !== screen && $0.frame.contains(center) }) { return nil }
        let top = primary.frame.maxY - screen.frame.maxY
        let own = MenuBarSnapshot.Item(minX: window.frame.minX, width: window.frame.width)
        var found: [(number: Int, bounds: CGRect)] = []
        for entry in list {
            guard entry[kCGWindowLayer as String] as? Int == NSWindow.Level.statusBar.rawValue,
                  let number = entry[kCGWindowNumber as String] as? Int,
                  let dictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary),
                  // Items slide down into the bar when they appear.
                  bounds.minY >= top - 2, bounds.minY <= top + 14, bounds.height <= 60,
                  bounds.midX > free.minX, bounds.midX < screen.frame.maxX else { continue }
            found.append((number, bounds))
        }
        let fullHeight = found.map(\.bounds.height).max() ?? 0
        let items = found.map { (number: $0.number, item: MenuBarSnapshot.Item(
            minX: $0.bounds.minX,
            width: MenuBarSnapshot.Item.finalWidth(width: $0.bounds.width, height: $0.bounds.height,
                                                   fullHeight: fullHeight))) }
        hostWindow = Self.recognise(own, known: hostWindow, among: found)
        if hostWindow == nil {
            // Taking the item for a neighbour would halve the space. Only after
            // a while is it certain that it is hidden and not just late.
            let now = ProcessInfo.processInfo.systemUptime
            let since = searchingSince ?? now
            searchingSince = since
            if now - since < 0.8 { return nil }
        } else {
            searchingSince = nil
        }
        let isVisible = items.contains { $0.number == hostWindow }
        return MenuBarSnapshot(own: own, isVisible: isVisible,
                               others: items.filter { $0.number != hostWindow }.map(\.item),
                               leftLimit: free.minX)
    }
}

/// Keeps the menu bar item at the chosen width, or at what fits right now.
@MainActor
final class StatusItemFitter {
    private let statusItem: NSStatusItem
    private let reader = MenuBarReader()
    private var fit: StatusItemFit?
    private var timer: Timer?
    /// The item has a new width and needs to be laid out.
    var onChange: (() -> Void)?
    /// Holds automatic changes while the user drags the edge.
    var isPaused = false

    init(statusItem: NSStatusItem) { self.statusItem = statusItem }

    var isActive: Bool { fit != nil }

    /// Applies the preferred width and starts watching the neighbours.
    func show(preferred: CGFloat) {
        if fit == nil {
            fit = StatusItemFit(preferred: preferred, snapshot: snapshot())
        } else if fit?.preferred != preferred {
            fit?.choose(preferred, snapshot: snapshot())
        } else {
            return check()
        }
        apply()
        schedule(0.05)
    }

    /// The item turned into a symbol, which fits practically everywhere.
    func stop() {
        timer?.invalidate()
        timer = nil
        fit = nil
    }

    /// Something may have changed: the item moved, or a neighbour did.
    func check() {
        guard !isPaused, fit != nil else { return }
        guard let snapshot = snapshot() else {
            if reader.isSearching { schedule(0.1) }
            return
        }
        guard let decision = fit?.update(snapshot, at: ProcessInfo.processInfo.systemUptime) else { return }
        if decision.width != nil {
            apply()
            onChange?()
        }
        if let delay = decision.checkAgain { schedule(delay) }
    }

    /// The widest the item can be right now, nil without a notch.
    var room: CGFloat? { snapshot().flatMap(StatusItemFit.room) }

    private func snapshot() -> MenuBarSnapshot? { reader.read(statusItem.button?.window) }

    private func apply() {
        if let width = fit?.width, abs(statusItem.length - width) > 0.5 { statusItem.length = width }
    }

    private func schedule(_ delay: TimeInterval) {
        // Keep an earlier check that is already on its way.
        if let timer, timer.isValid, timer.fireDate.timeIntervalSinceNow <= delay { return }
        timer?.invalidate()
        let next = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.timer = nil
                self?.check()
            }
        }
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }
}
