import AppKit
import SwiftUI

/// Owns one independent main window and its navigation model. All windows
/// share the account and caches but keep their own panel, detail, and scroll.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private static let frameDefaultsKey = "Sunset.mainWindowFrame"
    private static let pullRefreshThreshold: CGFloat = 18
    private static let pullRefreshMaximum: CGFloat = 72
    private static let pullRefreshIdentifier = NSUserInterfaceItemIdentifier(
        PullToRefreshScroll.identifier
    )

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

    private weak var pullRefreshScrollView: NSScrollView?
    private var pullRefreshDistanceX: CGFloat = 0
    private var pullRefreshDistanceY: CGFloat = 0
    private var isTrackingPullToRefresh = false
    private var isPullingToRefresh = false
    private var pullRefreshBoundsObserver: NSObjectProtocol?
    private var pullRefreshObservedClipView: NSClipView?
    private var pullRefreshOriginalElasticity: NSScrollView.Elasticity?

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

    /// Safe pull-to-refresh: never consumes scroll events and never changes
    /// scroll elasticity. It observes real top-edge overscroll from the scroll
    /// view bounds (so it catches the transient trackpad rubber-band) and only
    /// arms while a precise-delta gesture is active.
    private func handlePullToRefresh(_ event: NSEvent) -> NSEvent? {
        guard event.window === window else { return event }
        guard window.isKeyWindow || window.isMainWindow else { return event }
        guard event.hasPreciseScrollingDeltas else { return event }

        let phase = event.phase
        let momentum = event.momentumPhase

        if phase.contains(.cancelled) || momentum.contains(.cancelled) {
            if isPullingToRefresh || model.pullToRefreshProgress > 0 {
                resetPullToRefresh()
            }
            return event
        }

        if !momentum.isEmpty {
            // Momentum is not a user pull; ignore it (end was handled already).
            if !isTrackingPullToRefresh && model.pullToRefreshProgress > 0 {
                resetPullToRefresh()
            }
            return event
        }

        guard !model.isPullRefreshing else { return event }

        if phase.contains(.ended) {
            if isTrackingPullToRefresh {
                updatePullRefreshFromOverscroll()
            }
            if isPullingToRefresh || model.isPullToRefreshReady {
                finishPullToRefresh()
            } else {
                resetPullToRefresh()
            }
            return event
        }

        // Arm tracking when a gesture begins at the top, or keep tracking if
        // already armed for this scroll view.
        if !isTrackingPullToRefresh {
            if phase.contains(.began) || phase.contains(.mayBegin) || phase.isEmpty {
                guard let scrollView = pullRefreshTarget(for: event) else {
                    return event
                }
                beginPullToRefreshTracking(scrollView)
            } else {
                return event
            }
        } else if pullRefreshScrollView == nil {
            resetPullToRefresh()
            return event
        }

        // If the user scrolled away from the top, cancel the pull.
        if let scrollView = pullRefreshScrollView,
           !isAtTop(scrollView),
           !isPullingToRefresh {
            resetPullToRefresh()
        }

        return event
    }

    private func beginPullToRefreshTracking(_ scrollView: NSScrollView) {
        guard !model.isPullRefreshing else { return }
        if pullRefreshScrollView === scrollView, pullRefreshBoundsObserver != nil {
            return
        }
        clearPullTracking()
        pullRefreshScrollView = scrollView
        // Allow elastic overscroll only for this qualified trackpad pull at top.
        // Restore on clear to avoid changing normal mouse scrolling behavior.
        pullRefreshOriginalElasticity = scrollView.verticalScrollElasticity
        scrollView.verticalScrollElasticity = .automatic
        isTrackingPullToRefresh = true
        isPullingToRefresh = false
        installPullRefreshBoundsObserver(for: scrollView)
        updatePullRefreshFromOverscroll()
    }

    private func installPullRefreshBoundsObserver(for scrollView: NSScrollView) {
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        pullRefreshObservedClipView = clipView
        pullRefreshBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updatePullRefreshFromOverscroll()
            }
        }
    }

    private func updatePullRefreshFromOverscroll() {
        guard isTrackingPullToRefresh, !model.isPullRefreshing else { return }
        guard let scrollView = pullRefreshScrollView else { return }
        let overscroll = overscrollAmount(for: scrollView)

        guard overscroll > 1, isAtTop(scrollView) else {
            // Don't cancel mid-gesture: the elastic bounce can cross back through
            // zero before the gesture end event is handled. The event handler
            // decides when the gesture is over.
            return
        }

        isPullingToRefresh = true
        let progress = min(overscroll, Self.pullRefreshMaximum)
        let ready = model.isPullToRefreshReady || overscroll >= Self.pullRefreshThreshold
        model.updatePullToRefresh(progress: progress, ready: ready)
    }

    private func resetPullToRefresh() {
        clearPullTracking()
        model.cancelPullToRefresh()
    }

    private func finishPullToRefresh() {
        let shouldRefresh = isPullingToRefresh
            && model.isPullToRefreshReady
        clearPullTracking()
        if shouldRefresh {
            triggerPullToRefresh()
        } else {
            model.cancelPullToRefresh()
        }
    }

    private func clearPullTracking() {
        if let observer = pullRefreshBoundsObserver {
            NotificationCenter.default.removeObserver(observer)
            pullRefreshBoundsObserver = nil
        }
        pullRefreshObservedClipView = nil
        if let scrollView = pullRefreshScrollView,
           let original = pullRefreshOriginalElasticity {
            // Only restore when not overscrolled to avoid a snap.
            if overscrollAmount(for: scrollView) <= 0.5 {
                scrollView.verticalScrollElasticity = original
                pullRefreshOriginalElasticity = nil
            } else {
                // Defer restore until the bounce settles.
                let restoreView = scrollView
                let restoreValue = original
                pullRefreshOriginalElasticity = nil
                DispatchQueue.main.async { [weak restoreView] in
                    guard let restoreView else { return }
                    restoreView.verticalScrollElasticity = restoreValue
                }
            }
        } else {
            pullRefreshOriginalElasticity = nil
        }
        isTrackingPullToRefresh = false
        isPullingToRefresh = false
        pullRefreshDistanceX = 0
        pullRefreshDistanceY = 0
        pullRefreshScrollView = nil
    }

    private func pullRefreshTarget(for event: NSEvent) -> NSScrollView? {
        guard let contentView = window.contentView else { return nil }
        let point = contentView.convert(event.locationInWindow, from: nil)
        if isPointInSidebar(point) { return nil }

        var view = contentView.hitTest(point)
        while let current = view {
            if let scrollView = current as? NSScrollView {
                let contentWidth = scrollView.documentView?.bounds.width ?? 0
                let visibleWidth = scrollView.contentView.bounds.width
                if contentWidth > visibleWidth + 1 {
                    return nil
                }
                return isAtTop(scrollView) ? scrollView : nil
            }
            view = current.superview
        }
        return nil
    }

    private func isPointInSidebar(_ point: NSPoint) -> Bool {
        let showsSidebar = UserDefaults.standard.object(
            forKey: DefaultsKey.showSidebar
        ) as? Bool ?? true
        guard showsSidebar else { return false }
        return point.x < model.sidebarLayout.sidebarWidth
    }

    private func isAtTop(_ scrollView: NSScrollView) -> Bool {
        guard let documentView = scrollView.documentView else { return true }
        let documentHeight = documentView.bounds.height
        let visibleHeight = scrollView.contentView.bounds.height
        guard documentHeight > visibleHeight + 1 else { return true }

        if overscrollAmount(for: scrollView) > 0 { return true }

        if let scroller = scrollView.verticalScroller, scroller.isEnabled {
            return scroller.floatValue <= 0.01
        }

        let origin = scrollView.contentView.bounds.origin.y
        let inset = max(0, scrollView.contentInsets.top)
        if documentView.isFlipped {
            return origin <= inset + 2
        }
        let maximumOrigin = documentHeight - visibleHeight
        return origin >= maximumOrigin - inset - 2
    }

    private func overscrollAmount(for scrollView: NSScrollView) -> CGFloat {
        guard let documentView = scrollView.documentView else { return 0 }
        let clip = scrollView.contentView
        let originY = clip.bounds.origin.y
        let topInset = max(0, scrollView.contentInsets.top)
        if documentView.isFlipped {
            return max(0, topInset - originY)
        }
        let maxY = max(0, documentView.bounds.height - clip.bounds.height)
        return max(0, originY - maxY - topInset)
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
