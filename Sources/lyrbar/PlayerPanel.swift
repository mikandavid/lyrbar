import AppKit

/// Borderless panel for the player. Unlike `NSPopover` it has a fixed size and
/// no arrow, so it neither resizes between songs nor chases the menu bar item
/// while that is being resized.
final class PlayerPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    init(contentViewController: NSViewController) {
        super.init(contentRect: NSRect(origin: .zero, size: PlayerTheme.panelSize),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        self.contentViewController = contentViewController
        setContentSize(PlayerTheme.panelSize)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        allowsToolTipsWhenApplicationIsInactive = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        title = "Lyrbar"
    }
}

/// Shows the panel under the menu bar item and closes it when the user turns to
/// something else.
@MainActor
final class PlayerPanelPresenter {
    private let panel: PlayerPanel
    private weak var button: NSStatusBarButton?
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private(set) var isShown = false
    var onVisibilityChange: ((Bool) -> Void)?
    /// During setup the user goes back and forth between the browser and the
    /// panel, which then only closes from the menu bar item or with Escape.
    var staysOpen: () -> Bool = { false }

    init(contentViewController: NSViewController) {
        panel = PlayerPanel(contentViewController: contentViewController)
        panel.onCancel = { [weak self] in self?.close() }
    }

    /// Centers the panel below the item but keeps it on the item's screen.
    static func origin(for size: NSSize, below item: NSRect, in screen: NSRect) -> NSPoint {
        let inset: CGFloat = 8
        let x = min(max(item.midX - size.width / 2, screen.minX + inset),
                    screen.maxX - size.width - inset)
        return NSPoint(x: x.rounded(), y: item.minY - 6 - size.height)
    }

    func show(below button: NSStatusBarButton) {
        guard let window = button.window else { return }
        self.button = button
        let item = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = window.screen ?? NSScreen.main
        let origin = Self.origin(for: panel.frame.size, below: item,
                                 in: screen?.visibleFrame ?? item)
        let reduce = PlayerTheme.reduceMotion
        isShown = true
        panel.alphaValue = 0
        panel.setFrameOrigin(NSPoint(x: origin.x, y: origin.y + (reduce ? 0 : 8)))
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = PlayerTheme.easeOut
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(origin)
        }
        installMonitors()
        onVisibilityChange?(true)
    }

    func close() {
        guard isShown else { return }
        isShown = false
        removeMonitors()
        onVisibilityChange?(false)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShown else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    private func installMonitors() {
        removeMonitors()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            MainActor.assumeIsolated {
                // The item toggles the panel itself on mouse up. Closing here as
                // well would make that same click open it again.
                guard let self, !self.staysOpen(), !self.isOverItem(NSEvent.mouseLocation) else { return }
                self.close()
            }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            MainActor.assumeIsolated {
                if let self, !self.staysOpen(), let window = event.window,
                   !self.belongsToPlayer(window) { self.close() }
            }
            return event
        }) { monitors.append(local) }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let isSelf = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier
                MainActor.assumeIsolated {
                    if let self, !isSelf, !self.staysOpen() { self.close() }
                }
            })
        }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers = []
    }

    private func isOverItem(_ point: NSPoint) -> Bool {
        button?.window?.frame.insetBy(dx: -2, dy: -2).contains(point) == true
    }

    /// The panel, anything it presents (the match picker), or the item.
    private func belongsToPlayer(_ window: NSWindow) -> Bool {
        var candidate: NSWindow? = window
        while let current = candidate {
            if current === panel || current === button?.window { return true }
            candidate = current.parent
        }
        return window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
    }
}
