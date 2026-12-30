import AppKit
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    private let store = AppStore.shared
    private let primaryModel = AppModel()
    private var primaryWindow: MainWindowController?
    private var mainWindows: [MainWindowController] = []
    private var activeWindow: MainWindowController?
    private var pageKeyMonitor: Any?
    private lazy var touchBarController = TouchBarController(
        store: store,
        live: live,
        windows: windows,
        keyMainModel: { [weak self] in
            self?.mainWindows.first { $0.window.isKeyWindow }?.model
        }
    )

    private var activeModel: AppModel {
        activeWindow?.model ?? primaryModel
    }

    private lazy var systemNotifications = SystemNotificationController(
        store: store,
        model: primaryModel
    )
    private lazy var live = LiveDataController(
        store: store,
        systemNotifications: systemNotifications,
        model: primaryModel
    )
    private lazy var windows = WindowCoordinator(
        store: store,
        model: primaryModel,
        live: live,
        systemNotifications: systemNotifications
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        ImageCache.configureURLCache()
        FontLoader.registerFonts()
        buildMenu()
        NSApp.touchBar = touchBarController.touchBar
        touchBarController.start()
        installPageKeyMonitor()
        systemNotifications.configure()
        systemNotifications.setWindowCoordinator(windows)
        live.setModelProvider { [weak self] in
            self?.mainWindows.map(\.model) ?? []
        }

        let primary = createMainWindow(model: primaryModel)
        primaryWindow = primary
        activate(primary)

        Task { @MainActor in
            await live.bootstrap()
            if live.isAuthenticated {
                windows.restoreSessionState(
                    SessionStateStore.shared.load(),
                    primaryModel: primaryModel
                )
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { @MainActor in
            await self.live.refreshNotificationsInBackground()
            await self.live.refreshMessagesInBackground()
        }
    }

    private func createMainWindow(model: AppModel) -> MainWindowController {
        model.openSettingsAction = { [weak self] in
            self?.windows.openSettings()
        }
        model.prefetchAction = { [weak self, weak model] target in
            guard let self, let model else { return }
            await self.live.prefetch(target, model: model)
        }

        let root = AppRootView()
            .environmentObject(store)
            .environmentObject(model)
            .environment(\.unobservedModel, model)
            .environmentObject(model.sidebarLayout)
            .environmentObject(live)
            .environment(\.unobservedLive, live)
            .environmentObject(systemNotifications)
            .environmentObject(windows)
            .environment(\.unobservedWindows, windows)

        let controller = MainWindowController(
            model: model,
            rootView: AnyView(root),
            onFocus: { [weak self] controller in
                self?.activate(controller)
            },
            onClose: { [weak self] controller in
                self?.mainWindowClosed(controller)
            },
            onRefresh: { [weak self, weak model] in
                guard let self, let model else { return }
                await self.live.refreshCurrentScreen(model: model)
            }
        )

        let previous = activeWindow?.window
        mainWindows.append(controller)
        controller.show(relativeTo: previous)
        activate(controller)
        return controller
    }

    private func activate(_ controller: MainWindowController) {
        activeWindow = controller
        let model = controller.model
        model.refreshSharedSettings()
        live.setActiveModel(model)
        windows.setActiveModel(model)
        systemNotifications.setActiveModel(model)
    }

    private func mainWindowClosed(_ controller: MainWindowController) {
        if !controller.model.persistsNavigation {
            ScrollPositionStore.clearScope(
                accountID: store.currentAccount.id,
                scope: controller.model.scrollScope
            )
        }
        mainWindows.removeAll { $0 === controller }
        if primaryWindow === controller {
            primaryWindow = nil
        }
        guard activeWindow === controller else { return }

        activeWindow = nil
        if let next = mainWindows.first {
            activate(next)
        } else {
            live.setActiveModel(primaryModel)
            windows.setActiveModel(primaryModel)
            systemNotifications.setActiveModel(primaryModel)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep the bridge alive after the last window closes so notifications
        // and scheduled skeets keep running.
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if !flag {
            if let primary = primaryWindow {
                primary.window.makeKeyAndOrderFront(nil)
                activate(primary)
            } else if let existing = mainWindows.first {
                existing.window.makeKeyAndOrderFront(nil)
                activate(existing)
            } else {
                let primary = createMainWindow(model: primaryModel)
                primaryWindow = primary
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        Task { @MainActor in
            await self.live.refreshNotificationsInBackground()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let pageKeyMonitor {
            NSEvent.removeMonitor(pageKeyMonitor)
            self.pageKeyMonitor = nil
        }
        windows.saveSessionStateForTermination(primaryModel: primaryModel)
        windows.closeAll()
        live.shutdown()
        store.flushCache(wait: true)
        SkeetArchiveStore.shared.flushSync()
    }

    private enum PageKey {
        static let up: UInt16 = 0x74
        static let down: UInt16 = 0x79
        static let home: UInt16 = 0x73
        static let end: UInt16 = 0x77
        static let arrowUp: UInt16 = 126
        static let arrowDown: UInt16 = 125
        static let arrowLeft: UInt16 = 123
        static let arrowRight: UInt16 = 124
    }

    private func installPageKeyMonitor() {
        pageKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self, self.handlePageKey(event) else { return event }
            return nil
        }
    }

    /// Page keys and plain arrows scroll the timeline in the key window, even
    /// SwiftUI views that never become first responder. Text editors keep their own keys.
    @discardableResult
    private func handlePageKey(_ event: NSEvent) -> Bool {
        let functionHeld = event.modifierFlags.contains(.function)
        let isPageUp = event.keyCode == PageKey.up
            || (event.keyCode == PageKey.arrowUp && functionHeld)
        let isPageDown = event.keyCode == PageKey.down
            || (event.keyCode == PageKey.arrowDown && functionHeld)
        let isHome = event.keyCode == PageKey.home
            || (event.keyCode == PageKey.arrowLeft && functionHeld)
        let isEnd = event.keyCode == PageKey.end
            || (event.keyCode == PageKey.arrowRight && functionHeld)
        let isArrowUp = event.keyCode == PageKey.arrowUp && !functionHeld
        let isArrowDown = event.keyCode == PageKey.arrowDown && !functionHeld
        guard isPageUp || isPageDown || isHome || isEnd || isArrowUp || isArrowDown else {
            return false
        }
        guard event.modifierFlags.intersection(
            [.command, .option, .control, .shift]
        ).isEmpty else {
            return false
        }
        guard let window = event.window ?? NSApp.keyWindow else { return false }

        let responder = window.firstResponder
        if responder is NSTextInputClient || responder is NSTextView
            || responder is NSTextField {
            return false
        }

        guard let scrollView = scrollViewForPaging(in: window) else {
            return false
        }
        if isPageUp {
            scrollByPage(of: scrollView, direction: -1)
        } else if isPageDown {
            scrollByPage(of: scrollView, direction: 1)
        } else if isHome {
            scrollToTop(of: scrollView)
        } else if isEnd {
            scrollToBottom(of: scrollView)
        } else if isArrowUp {
            scrollByDelta(of: scrollView, delta: -60)
        } else {
            scrollByDelta(of: scrollView, delta: 60)
        }
        return true
    }

    private func scrollByPage(of scrollView: NSScrollView, direction: CGFloat) {
        let clip = scrollView.contentView
        let page = max(clip.bounds.height - 40, 120)
        scrollByDelta(of: scrollView, delta: direction * page)
    }

    private func scrollByDelta(of scrollView: NSScrollView, delta: CGFloat) {
        guard let doc = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let maxY = max(0, doc.bounds.height - clip.bounds.height)
        let currentY = clip.bounds.origin.y
        let targetY: CGFloat
        if doc.isFlipped {
            targetY = min(max(0, currentY + delta), maxY)
        } else {
            targetY = min(max(0, currentY - delta), maxY)
        }
        guard abs(targetY - currentY) > 0.5 else { return }
        let point = NSPoint(x: clip.bounds.origin.x, y: targetY)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            clip.animator().setBoundsOrigin(point)
        }
        scrollView.reflectScrolledClipView(clip)
    }

    private func scrollToTop(of scrollView: NSScrollView) {
        guard let doc = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let topY = doc.isFlipped ? 0 : max(0, doc.bounds.height - clip.bounds.height)
        let point = NSPoint(x: clip.bounds.origin.x, y: topY)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            clip.animator().setBoundsOrigin(point)
        }
        scrollView.reflectScrolledClipView(clip)
    }

    private func scrollToBottom(of scrollView: NSScrollView) {
        guard let doc = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let bottomY = doc.isFlipped
            ? max(0, doc.bounds.height - clip.bounds.height)
            : 0
        let point = NSPoint(x: clip.bounds.origin.x, y: bottomY)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            clip.animator().setBoundsOrigin(point)
        }
        scrollView.reflectScrolledClipView(clip)
    }

    /// Prefer the scroll view under the current responder, then the one under
    /// the pointer, so hidden timelines don't get the key press.
    private func scrollViewForPaging(in window: NSWindow) -> NSScrollView? {
        if let responder = window.firstResponder as? NSView,
           let scrollView = enclosingScrollView(for: responder) {
            return scrollView
        }

        let location = window.mouseLocationOutsideOfEventStream
        if let hit = window.contentView?.hitTest(location),
           let scrollView = enclosingScrollView(for: hit) {
            return scrollView
        }

        return largestScrollView(in: window.contentView)
    }

    private func enclosingScrollView(for view: NSView) -> NSScrollView? {
        var candidate: NSView? = view
        var fallback: NSScrollView?
        while let current = candidate {
            if let scrollView = current as? NSScrollView {
                let canScrollVertically = (scrollView.documentView?.bounds.height ?? 0) > scrollView.contentView.bounds.height + 1
                if canScrollVertically {
                    return scrollView
                }
                if fallback == nil { fallback = scrollView }
            }
            candidate = current.superview
        }
        return fallback
    }

    private func largestScrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }

        var best: NSScrollView?
        var bestArea: CGFloat = 0
        var bestScrollable: NSScrollView?
        var bestScrollableArea: CGFloat = 0
        var pending: [NSView] = [view]

        while let candidate = pending.popLast() {
            if let scrollView = candidate as? NSScrollView,
               scrollView.frame.width > 0, scrollView.frame.height > 0,
               !scrollView.isHidden, scrollView.alphaValue > 0.01 {
                let area = scrollView.frame.width * scrollView.frame.height
                let canScroll = (scrollView.documentView?.bounds.height ?? 0) > scrollView.contentView.bounds.height + 1
                if canScroll, area > bestScrollableArea {
                    bestScrollable = scrollView
                    bestScrollableArea = area
                }
                if area > bestArea {
                    best = scrollView
                    bestArea = area
                }
            }
            pending.append(contentsOf: candidate.subviews)
        }
        return bestScrollable ?? best
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        appMenu.addItem(
            withTitle: "About Sunset",
            action: #selector(showAbout(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Settings…",
            action: #selector(openSettings(_:)),
            keyEquivalent: ","
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Hide Sunset",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthers = appMenu.addItem(
            withTitle: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: "Show All",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit Sunset",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )

        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        fileMenuItem.submenu = fileMenu
        fileMenu.addItem(
            withTitle: "New Skeet",
            action: #selector(newSkeet(_:)),
            keyEquivalent: "n"
        )
        fileMenu.addItem(
            withTitle: "New Direct Message",
            action: #selector(newDirectMessage(_:)),
            keyEquivalent: "n"
        ).keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(
            withTitle: "New Window",
            action: #selector(newWindow(_:)),
            keyEquivalent: "t"
        )
        let sendSkeet = fileMenu.addItem(
            withTitle: "Send Skeet",
            action: #selector(sendSkeet(_:)),
            keyEquivalent: "\r"
        )
        sendSkeet.keyEquivalentModifierMask = [.command]
        fileMenu.addItem(
            withTitle: "Drafts",
            action: #selector(openDrafts(_:)),
            keyEquivalent: ""
        )
        fileMenu.addItem(
            withTitle: "Scheduled Skeets",
            action: #selector(openScheduledSkeets(_:)),
            keyEquivalent: ""
        )
        fileMenu.addItem(
            withTitle: "Reply to Selected Skeet",
            action: #selector(replyToSelected(_:)),
            keyEquivalent: ""
        )
        fileMenu.addItem(
            withTitle: "Quote Selected Skeet",
            action: #selector(quoteSelected(_:)),
            keyEquivalent: ""
        )
        fileMenu.addItem(.separator())
        let refresh = fileMenu.addItem(
            withTitle: "Refresh",
            action: #selector(refreshTimeline(_:)),
            keyEquivalent: "r"
        )
        refresh.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        fileMenu.addItem(
            withTitle: "Close Window",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let search = editMenu.addItem(
            withTitle: "Search",
            action: #selector(showSearch(_:)),
            keyEquivalent: "f"
        )
        search.keyEquivalentModifierMask = [.command]

        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "View")
        viewMenuItem.submenu = viewMenu

        let panelMenu = NSMenu(title: "Panel")
        for (index, panel) in Panel.allCases.enumerated() {
            let item = panelMenu.addItem(
                withTitle: panel.title,
                action: #selector(showPanel(_:)),
                keyEquivalent: "\(index + 1)"
            )
            item.tag = panel.rawValue
        }
        let panelItem = NSMenuItem(title: "Panel", action: nil, keyEquivalent: "")
        panelItem.submenu = panelMenu
        viewMenu.addItem(panelItem)

        let navigateMenu = NSMenu(title: "Navigate")
        navigateMenu.addItem(
            withTitle: "Back",
            action: #selector(goBack(_:)),
            keyEquivalent: "["
        )
        navigateMenu.addItem(
            withTitle: "Forward",
            action: #selector(goForward(_:)),
            keyEquivalent: "]"
        )
        let topItem = navigateMenu.addItem(
            withTitle: "Top",
            action: #selector(scrollToTop(_:)),
            keyEquivalent: ""
        )
        topItem.keyEquivalentModifierMask = [.command]
        let bottomItem = navigateMenu.addItem(
            withTitle: "Bottom",
            action: #selector(scrollToBottom(_:)),
            keyEquivalent: ""
        )
        bottomItem.keyEquivalentModifierMask = [.command]
        let navigateItem = NSMenuItem(title: "Navigate", action: nil, keyEquivalent: "")
        navigateItem.submenu = navigateMenu
        viewMenu.addItem(navigateItem)

        viewMenu.addItem(.separator())
        let showSidebar = viewMenu.addItem(
            withTitle: "Show Sidebar",
            action: #selector(toggleSidebar(_:)),
            keyEquivalent: "s"
        )
        showSidebar.keyEquivalentModifierMask = [.command, .option]
        let darkMode = viewMenu.addItem(
            withTitle: "Dark Mode",
            action: #selector(toggleDarkMode(_:)),
            keyEquivalent: "d"
        )
        darkMode.keyEquivalentModifierMask = [.command, .shift]

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(
            withTitle: "Minimize",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: "Zoom",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        NSApp.windowsMenu = windowMenu

        let helpMenuItem = NSMenuItem()
        mainMenu.addItem(helpMenuItem)
        let helpMenu = NSMenu(title: "Help")
        helpMenuItem.submenu = helpMenu
        helpMenu.addItem(
            withTitle: "Sunset Help",
            action: #selector(openHelp(_:)),
            keyEquivalent: ""
        )

        NSApp.mainMenu = mainMenu
    }

    @objc private func showAbout(_ sender: Any?) {
        windows.openAboutWindow()
    }

    @objc private func openSettings(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        windows.openSettings()
    }

    @objc private func newSkeet(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        windows.openCompose()
    }

    @objc private func sendSkeet(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        windows.sendActiveComposeIfPossible()
    }

    @objc private func newDirectMessage(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        windows.openDirectMessage()
    }

    @objc private func newWindow(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        _ = createMainWindow(model: AppModel(persistsNavigation: false))
    }

    @objc private func openDrafts(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        windows.openDrafts(initialTab: .drafts)
    }

    @objc private func openScheduledSkeets(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        windows.openScheduledSkeets()
    }

    @objc private func replyToSelected(_ sender: Any?) {
        guard live.isAuthenticated, let skeet = activeModel.selectedSkeet else { return }
        windows.openCompose(replyTo: skeet)
    }

    @objc private func quoteSelected(_ sender: Any?) {
        guard live.isAuthenticated, let skeet = activeModel.selectedSkeet else { return }
        windows.openCompose(quote: skeet)
    }

    @objc private func refreshTimeline(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        let model = activeModel
        Task { await live.refreshNow(model: model) }
    }

    @objc private func showSearch(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        activeModel.selectPanel(.explore)
    }

    @objc private func showPanel(_ sender: Any?) {
        guard live.isAuthenticated,
              let item = sender as? NSMenuItem,
              let panel = Panel(rawValue: item.tag) else {
            return
        }
        activeModel.selectPanel(panel)
    }

    @objc private func goBack(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        activeModel.goBack()
    }

    @objc private func goForward(_ sender: Any?) {
        guard live.isAuthenticated else { return }
        activeModel.goForward()
    }

    @objc private func scrollToTop(_ sender: Any?) {
        // SwiftUI handles keyboard scrolling, so this menu command does nothing.
    }

    @objc private func scrollToBottom(_ sender: Any?) {
        // Same as scrollToTop.
    }

    @objc private func toggleSidebar(_ sender: Any?) {
        let current = UserDefaults.standard.object(forKey: DefaultsKey.showSidebar) as? Bool ?? true
        UserDefaults.standard.set(!current, forKey: DefaultsKey.showSidebar)
    }

    @objc private func toggleDarkMode(_ sender: Any?) {
        activeModel.appearance = activeModel.appearance == .dark ? .light : .dark
    }

    @objc private func openHelp(_ sender: Any?) {
        if let url = URL(string: "https://help.bsky.app/") {
            NSWorkspace.shared.open(url)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleSidebar(_:)) {
            let visible = UserDefaults.standard.object(forKey: DefaultsKey.showSidebar) as? Bool ?? true
            menuItem.state = visible ? .on : .off
            return true
        }
        if menuItem.action == #selector(sendSkeet(_:)) {
            return live.isAuthenticated && windows.canSendActiveCompose
        }
        if menuItem.action == #selector(goForward(_:)) {
            return live.isAuthenticated && activeModel.canGoForward
        }
        guard !live.isAuthenticated, let action = menuItem.action else {
            return true
        }

        switch action {
        case #selector(openSettings(_:)),
             #selector(newSkeet(_:)),
             #selector(sendSkeet(_:)),
             #selector(newDirectMessage(_:)),
             #selector(newWindow(_:)),
             #selector(openDrafts(_:)),
             #selector(openScheduledSkeets(_:)),
             #selector(replyToSelected(_:)),
             #selector(quoteSelected(_:)),
             #selector(refreshTimeline(_:)),
             #selector(showSearch(_:)),
             #selector(showPanel(_:)),
             #selector(goBack(_:)),
             #selector(goForward(_:)):
            return false
        default:
            return true
        }
    }
}
