import AppKit
import SwiftUI

/// Owns one independent main window and its navigation model. All windows
/// share the account and caches but keep their own panel, detail, and scroll.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private static let frameDefaultsKey = "Sunset.mainWindowFrame"
    /// Finger travel (in raw trackpad points) needed before releasing refreshes.
    private static let pullRefreshThreshold: CGFloat = 60
    /// Pulling back this far from the furthest point disarms a ready pull.
    private static let pullRefreshUndoDistance: CGFloat = 6
    /// Largest indicator offset; the pull is rubber-banded toward this.
    private static let pullRefreshMaximum: CGFloat = 72
    /// Movement needed before a gesture commits to a direction.
    private static let pullRefreshDirectionSlop: CGFloat = 3

    let window: NSWindow
    let model: AppModel

    private let onFocus: (MainWindowController) -> Void
    private let onClose: (MainWindowController) -> Void
    private let onRefresh: @MainActor () async -> Void
    private let restoredSavedFrame: Bool

    private var scrollMonitor: Any?
    private var swipeDistanceX: CGFloat = 0
    private var swipeDistanceY: CGFloat = 0
    private var isTrackingSwipe = false
    private var didTriggerSwipe = false
    private var swipeBeganOverHorizontalScrollView = false
    private var swipeBeganInSidebar = false

    private enum PullGesture {
        /// No trackpad gesture is being considered.
        case idle
        /// Began at the top; waiting to see which way the fingers move.
        case armed
        /// Fingers are pulling content down past the top.
        case pulling
        /// This gesture is an ordinary scroll; ignore it until it ends.
        case ignored
    }

    private var pullGesture: PullGesture = .idle
    /// The scroll views under the pointer, innermost first. All must be at
    /// the top for a pull to count, so a nested view can't fake one.
    private var pullScrollViews: [NSScrollView] = []
    private var pullDirectionX: CGFloat = 0
    private var pullDirectionY: CGFloat = 0
    private var pullDistance: CGFloat = 0
    /// Furthest the current pull has reached, so a small reversal can undo it.
    private var pullPeakDistance: CGFloat = 0

    init(
        model: AppModel,
        rootView: AnyView,
        onFocus: @escaping (MainWindowController) -> Void,
        onClose: @escaping (MainWindowController) -> Void,
        onRefresh: @escaping @MainActor () async -> Void
    ) {
        self.model = model
        self.onFocus = onFocus
        self.onClose = onClose
        self.onRefresh = onRefresh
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
        installScrollMonitor()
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
        removeScrollMonitor()
        onClose(self)
    }

    func windowDidResize(_ notification: Notification) {
        Self.saveFrame(window.frame)
    }

    func windowDidMove(_ notification: Notification) {
        Self.saveFrame(window.frame)
    }

    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
            [weak self] event in
            guard let self else { return event }
            if self.handleHistorySwipe(event) == nil {
                // A history swipe owns this gesture now.
                self.resetPullToRefresh()
                return nil
            }
            return self.handlePullToRefresh(event)
        }
    }

    private func removeScrollMonitor() {
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        resetHistorySwipe()
        resetPullToRefresh()
    }

    /// A two-finger swipe moves through navigation history. Right goes back,
    /// left goes forward. Views that scroll horizontally keep their own gesture.
    private func handleHistorySwipe(_ event: NSEvent) -> NSEvent? {
        guard event.window === window else { return event }
        guard window.isKeyWindow || window.isMainWindow else { return event }
        guard event.hasPreciseScrollingDeltas else { return event }

        let phase = event.phase
        let momentum = event.momentumPhase

        if phase.contains(.began)
            || phase.contains(.mayBegin)
            || momentum.contains(.began) {
            beginHistorySwipe(event)
        }

        guard isTrackingSwipe else { return event }

        if phase.contains(.cancelled) || momentum.contains(.cancelled) {
            resetHistorySwipe()
            return event
        }

        if didTriggerSwipe {
            if isSwipeFinished(phase: phase, momentum: momentum) {
                resetHistorySwipe()
            }
            return nil
        }

        guard (model.hasDetail || model.canGoForward),
              !swipeBeganOverHorizontalScrollView,
              !swipeBeganInSidebar else {
            resetHistorySwipe()
            return event
        }

        guard event.modifierFlags.intersection(
            [.command, .option, .control, .shift]
        ).isEmpty else {
            resetHistorySwipe()
            return event
        }

        swipeDistanceX += event.scrollingDeltaX
        swipeDistanceY += event.scrollingDeltaY

        let horizontal = abs(swipeDistanceX)
        let vertical = abs(swipeDistanceY)
        guard horizontal >= 80, horizontal > vertical * 1.5 else {
            if isSwipeFinished(phase: phase, momentum: momentum) {
                resetHistorySwipe()
            }
            return event
        }

        if swipeDistanceX > 0 {
            guard model.hasDetail else {
                resetHistorySwipe()
                return event
            }
            didTriggerSwipe = true
            model.goBack()
        } else {
            guard model.canGoForward else {
                resetHistorySwipe()
                return event
            }
            didTriggerSwipe = true
            model.goForward()
        }
        return nil
    }

    private func beginHistorySwipe(_ event: NSEvent) {
        swipeDistanceX = 0
        swipeDistanceY = 0
        didTriggerSwipe = false
        isTrackingSwipe = true
        swipeBeganOverHorizontalScrollView = isInsideHorizontalScrollView(event)
        let point = window.contentView?.convert(event.locationInWindow, from: nil)
        swipeBeganInSidebar = point.map(isPointInSidebar) ?? false
    }

    private func resetHistorySwipe() {
        isTrackingSwipe = false
        didTriggerSwipe = false
        swipeDistanceX = 0
        swipeDistanceY = 0
        swipeBeganOverHorizontalScrollView = false
        swipeBeganInSidebar = false
    }

    private func isSwipeFinished(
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

    /// Pull-to-refresh, Apple trackpad only.
    ///
    /// It follows the fingers, not the scroll view's offset. A gesture
    /// qualifies only if it begins while the content is at the top and its
    /// first real movement is a downward pull. Any other first movement makes
    /// it a normal scroll for its whole length. Release past the threshold
    /// refreshes. Events are never consumed, so the native rubber band still
    /// gives visual feedback.
    ///
    /// Mice are excluded in two ways. A classic wheel has no precise deltas.
    /// Smooth-scrolling mouse drivers send precise deltas but no gesture phase.
    private func handlePullToRefresh(_ event: NSEvent) -> NSEvent? {
        guard event.window === window else { return event }
        guard window.isKeyWindow || window.isMainWindow else { return event }
        guard event.hasPreciseScrollingDeltas else { return event }

        let phase = event.phase
        // Momentum (coasting after lift-off) and phase-less events are never
        // a pull; the decision was already made when the fingers lifted.
        guard event.momentumPhase.isEmpty, !phase.isEmpty else { return event }

        if phase.contains(.began) {
            beginPullGesture(event)
        }

        if phase.contains(.cancelled) {
            resetPullToRefresh()
            return event
        }

        if phase.contains(.ended) {
            finishPullToRefresh()
            return event
        }

        if phase.contains(.began) || phase.contains(.changed) {
            trackPullGesture(event)
        }
        return event
    }

    private func beginPullGesture(_ event: NSEvent) {
        resetPullToRefresh()
        guard !model.isPullRefreshing,
              event.modifierFlags.intersection(
                  [.command, .option, .control, .shift]
              ).isEmpty else {
            pullGesture = .ignored
            return
        }
        let scrollViews = pullRefreshTargets(for: event)
        guard !scrollViews.isEmpty, scrollViews.allSatisfy(isAtTop) else {
            pullGesture = .ignored
            return
        }
        pullScrollViews = scrollViews
        pullGesture = .armed
    }

    private func trackPullGesture(_ event: NSEvent) {
        // Positive deltaY moves content toward its top, whatever the natural
        // scrolling setting.
        let deltaX = event.scrollingDeltaX
        let deltaY = event.scrollingDeltaY

        switch pullGesture {
        case .idle, .ignored:
            return

        case .armed:
            pullDirectionX += deltaX
            pullDirectionY += deltaY
            let horizontal = abs(pullDirectionX)
            let vertical = abs(pullDirectionY)
            guard max(horizontal, vertical) >= Self.pullRefreshDirectionSlop else {
                return
            }
            // Sideways (history swipe) or downward scroll: not a pull.
            guard pullDirectionY > 0, vertical > horizontal,
                  pullScrollViews.allSatisfy(isAtTop) else {
                pullGesture = .ignored
                return
            }
            pullGesture = .pulling
            pullDistance = pullDirectionY
            pullPeakDistance = pullDistance
            publishPullProgress()

        case .pulling:
            pullDistance += deltaY
            guard pullDistance > 0 else {
                // Pushed back past where it started: now a normal scroll.
                model.cancelPullToRefresh()
                pullGesture = .ignored
                pullDistance = 0
                return
            }
            pullPeakDistance = max(pullPeakDistance, pullDistance)
            publishPullProgress()
        }
    }

    private func publishPullProgress() {
        // Ready only while still pulling: a small move back toward the
        // content undoes it right away, and pulling forward again re-arms it.
        let reversal = pullPeakDistance - pullDistance
        let ready = pullDistance >= Self.pullRefreshThreshold
            && reversal < Self.pullRefreshUndoDistance
        // Rubber-band the indicator so it slows as it nears the maximum.
        let maximum = Self.pullRefreshMaximum
        let progress = maximum * (1 - 1 / (pullDistance * 0.55 / maximum + 1))
        model.updatePullToRefresh(progress: progress, ready: ready)
    }

    private func finishPullToRefresh() {
        let shouldRefresh = pullGesture == .pulling
            && model.isPullToRefreshReady
            && !model.isPullRefreshing
        clearPullGesture()
        if shouldRefresh {
            triggerPullToRefresh()
        } else if !model.isPullRefreshing {
            model.cancelPullToRefresh()
        }
    }

    private func resetPullToRefresh() {
        clearPullGesture()
        // Never hide the indicator while a refresh is actually running.
        if !model.isPullRefreshing {
            model.cancelPullToRefresh()
        }
    }

    private func clearPullGesture() {
        pullGesture = .idle
        pullScrollViews = []
        pullDirectionX = 0
        pullDirectionY = 0
        pullDistance = 0
        pullPeakDistance = 0
    }

    /// Every scroll view under the pointer, innermost first. Views that
    /// scroll only sideways are skipped because they hand vertical scrolling
    /// to their parent. The sidebar is excluded.
    private func pullRefreshTargets(for event: NSEvent) -> [NSScrollView] {
        guard let contentView = window.contentView else { return [] }
        let point = contentView.convert(event.locationInWindow, from: nil)
        if isPointInSidebar(point) { return [] }

        var result: [NSScrollView] = []
        var view = contentView.hitTest(point)
        while let current = view {
            if let scrollView = current as? NSScrollView,
               !scrollsOnlyHorizontally(scrollView) {
                result.append(scrollView)
            }
            view = current.superview
        }
        return result
    }

    private func scrollsOnlyHorizontally(_ scrollView: NSScrollView) -> Bool {
        guard let documentView = scrollView.documentView else { return false }
        let clip = scrollView.contentView.bounds
        let size = documentView.bounds.size
        return size.width > clip.width + 1 && size.height <= clip.height + 1
    }

    private func isPointInSidebar(_ point: NSPoint) -> Bool {
        let showsSidebar = UserDefaults.standard.object(
            forKey: DefaultsKey.showSidebar
        ) as? Bool ?? true
        guard showsSidebar else { return false }
        return point.x < model.sidebarLayout.sidebarWidth
    }

    /// True when the content is at (or rubber-banded past) its top edge.
    ///
    /// `contentInsets` is deliberately ignored. Scroll views that sit under
    /// the transparent titlebar, such as the profile, report a titlebar inset
    /// that SwiftUI never applies because the root ignores the safe area. The
    /// old overscroll math read that unused inset as a permanent ~28pt pull.
    private func isAtTop(_ scrollView: NSScrollView) -> Bool {
        guard let documentView = scrollView.documentView else { return true }
        let clip = scrollView.contentView.bounds
        let documentHeight = documentView.bounds.height
        let distanceFromTop: CGFloat
        if documentView.isFlipped {
            distanceFromTop = clip.origin.y
        } else {
            distanceFromTop = (documentHeight - clip.height) - clip.origin.y
        }
        return distanceFromTop <= 2
    }

    private func triggerPullToRefresh() {
        guard model.beginPullToRefresh() else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.onRefresh()
            self.model.requestShowNewSkeets()
            self.model.pullToRefresh.reset()
            // Clear again after the end-of-gesture UI settles.
            Task { @MainActor [weak self] in
                self?.model.pullToRefresh.reset()
            }
        }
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
