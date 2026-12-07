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

    private var swipeBackMonitor: Any?
    private var swipeBackDistanceX: CGFloat = 0
    private var swipeBackDistanceY: CGFloat = 0
    private var isTrackingSwipeBack = false
    private var didTriggerSwipeBack = false
    private var swipeBeganOverHorizontalScrollView = false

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
        window.titleVisibility = .visible
        // Leave background drags to the sidebar divider. The window still
        // moves from its title bar.
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 900, height: 600)
        window.contentView = NSHostingView(rootView: rootView)
        window.delegate = self
        model.window = window
        installSwipeBackMonitor()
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
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        onFocus(self)
    }

    func windowWillClose(_ notification: Notification) {
        Self.saveFrame(window.frame)
        removeSwipeBackMonitor()
        onClose(self)
    }

    func windowDidResize(_ notification: Notification) {
        Self.saveFrame(window.frame)
    }

    func windowDidMove(_ notification: Notification) {
        Self.saveFrame(window.frame)
    }

    private func installSwipeBackMonitor() {
        guard swipeBackMonitor == nil else { return }
        swipeBackMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
            [weak self] event in
            guard let self else { return event }
            return self.handleSwipeBack(event)
        }
    }

    private func removeSwipeBackMonitor() {
        if let swipeBackMonitor {
            NSEvent.removeMonitor(swipeBackMonitor)
            self.swipeBackMonitor = nil
        }
        resetSwipeBack()
    }

    /// A two-finger swipe to the right returns from the current detail page.
    /// Views that scroll horizontally keep their own gesture.
    private func handleSwipeBack(_ event: NSEvent) -> NSEvent? {
        guard event.window === window else { return event }
        guard window.isKeyWindow || window.isMainWindow else { return event }
        guard event.hasPreciseScrollingDeltas else { return event }

        let phase = event.phase
        let momentum = event.momentumPhase

        if phase.contains(.began)
            || phase.contains(.mayBegin)
            || momentum.contains(.began) {
            beginSwipeBack(event)
        }

        guard isTrackingSwipeBack else { return event }

        if phase.contains(.cancelled) || momentum.contains(.cancelled) {
            resetSwipeBack()
            return event
        }

        if didTriggerSwipeBack {
            if isSwipeBackFinished(phase: phase, momentum: momentum) {
                resetSwipeBack()
            }
            return nil
        }

        guard model.hasDetail, !swipeBeganOverHorizontalScrollView else {
            resetSwipeBack()
            return event
        }

        guard event.modifierFlags.intersection(
            [.command, .option, .control, .shift]
        ).isEmpty else {
            resetSwipeBack()
            return event
        }

        swipeBackDistanceX += event.scrollingDeltaX
        swipeBackDistanceY += event.scrollingDeltaY

        // A leftward or mostly vertical gesture stays with the content.
        guard swipeBackDistanceX > 0 else {
            if swipeBackDistanceX < -12 {
                resetSwipeBack()
            }
            return event
        }

        let horizontal = abs(swipeBackDistanceX)
        let vertical = abs(swipeBackDistanceY)
        guard horizontal >= 80, horizontal > vertical * 1.5 else {
            if isSwipeBackFinished(phase: phase, momentum: momentum) {
                resetSwipeBack()
            }
            return event
        }

        didTriggerSwipeBack = true
        model.goBack()
        return nil
    }

    private func beginSwipeBack(_ event: NSEvent) {
        swipeBackDistanceX = 0
        swipeBackDistanceY = 0
        didTriggerSwipeBack = false
        isTrackingSwipeBack = true
        swipeBeganOverHorizontalScrollView = isInsideHorizontalScrollView(event)
    }

    private func resetSwipeBack() {
        isTrackingSwipeBack = false
        didTriggerSwipeBack = false
        swipeBackDistanceX = 0
        swipeBackDistanceY = 0
        swipeBeganOverHorizontalScrollView = false
    }

    private func isSwipeBackFinished(
        phase: NSEvent.Phase,
        momentum: NSEvent.Phase
    ) -> Bool {
        if phase.contains(.ended) || phase.contains(.cancelled) {
            return true
        }
        if momentum.contains(.ended) || momentum.contains(.cancelled) {
            return true
        }
        return phase.isEmpty && momentum.isEmpty
    }

    private func isInsideHorizontalScrollView(_ event: NSEvent) -> Bool {
        guard let contentView = window.contentView else { return false }
        let point = contentView.convert(event.locationInWindow, from: nil)
        var view = contentView.hitTest(point)
        while let current = view {
            if let scrollView = current as? NSScrollView {
                let contentWidth = scrollView.documentView?.bounds.width ?? 0
                let visibleWidth = scrollView.contentView.bounds.width
                if contentWidth > visibleWidth + 1 {
                    return true
                }
            }
            view = current.superview
        }
        return false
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
