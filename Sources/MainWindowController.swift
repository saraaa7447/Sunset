import AppKit
import SwiftUI

/// Owns one independent main window and its navigation model. All windows
/// share the account and caches but keep their own panel, detail, and scroll.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private static let frameDefaultsKey = "Sunset.mainWindowFrame"

    let window: NSWindow
    let model: AppModel

    private let onFocus: (MainWindowController) -> Void
    private let onClose: (MainWindowController) -> Void
    private let restoredSavedFrame: Bool

    init(
        model: AppModel,
        rootView: AnyView,
        onFocus: @escaping (MainWindowController) -> Void,
        onClose: @escaping (MainWindowController) -> Void
    ) {
        self.model = model
        self.onFocus = onFocus
        self.onClose = onClose
        self.window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820),
            styleMask: [
                .titled,
                .closable,
                .miniaturizable,
                .resizable,
                .fullSizeContentView
            ],
            backing: .buffered,
            defer: false
        )

        if let saved = Self.loadSavedFrame() {
            window.setFrame(saved, display: false)
            restoredSavedFrame = true
        } else {
            restoredSavedFrame = false
        }

        super.init()

        window.title = "Sunset"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = false
        window.backgroundColor = .clear
        // Leave background drags to the sidebar divider. The window still
        // moves from its title bar.
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 900, height: 600)
        window.contentView = NSHostingView(rootView: rootView)
        window.delegate = self
        model.window = window
        positionTrafficLights()
    }

    func show(relativeTo previous: NSWindow? = nil) {
        if let previous,
           previous !== window,
           previous.isVisible {
            let frame = previous.frame
            window.setFrameOrigin(
                NSPoint(x: frame.minX + 26, y: frame.minY - 26)
            )
        } else if !restoredSavedFrame {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        positionTrafficLights()
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        positionTrafficLights()
        onFocus(self)
    }

    func windowWillClose(_ notification: Notification) {
        Self.saveFrame(window.frame)
        onClose(self)
    }

    func windowDidResize(_ notification: Notification) {
        positionTrafficLights()
        Self.saveFrame(window.frame)
    }

    private func positionTrafficLights() {
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let startX: CGFloat = 18
        let spacing: CGFloat = 20
        for (index, type) in buttons.enumerated() {
            guard let button = window.standardWindowButton(type) else { continue }
            var frame = button.frame
            frame.origin.x = startX + CGFloat(index) * spacing
            frame.origin.y = 2
            button.setFrameOrigin(frame.origin)
        }
    }

    func windowDidMove(_ notification: Notification) {
        Self.saveFrame(window.frame)
    }

    private static func saveFrame(_ frame: NSRect) {
        guard frame.width >= 900, frame.height >= 600 else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: frameDefaultsKey)
    }

    private static func loadSavedFrame() -> NSRect? {
        guard let string = UserDefaults.standard.string(forKey: frameDefaultsKey) else {
            return nil
        }
        var frame = NSRectFromString(string)
        guard frame.width >= 900, frame.height >= 600 else { return nil }

        let screens = NSScreen.screens
        guard !screens.isEmpty else { return frame }
        let visibleUnion = screens.map(\.visibleFrame).reduce(NSRect.null) { $0.union($1) }
        if !frame.intersects(visibleUnion.insetBy(dx: 80, dy: 80)) {
            if let main = NSScreen.main?.visibleFrame {
                frame.origin.x = main.midX - frame.width / 2
                frame.origin.y = main.midY - frame.height / 2
            }
        }
        return frame
    }
}
