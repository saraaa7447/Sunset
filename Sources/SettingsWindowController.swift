import AppKit
import SwiftUI

/// One pane in the settings window. The order here is the toolbar order.
enum SettingsPane: String, CaseIterable, Identifiable {
    case archive
    case timeline
    case notifications
    case moderation
    case appearance
    case extras
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .archive: return "Archive"
        case .timeline: return "Timeline"
        case .notifications: return "Notifications"
        case .moderation: return "Moderation"
        case .appearance: return "Appearance"
        case .extras: return "Extras"
        case .about: return "About"
        }
    }

    var icon: String {
        switch self {
        case .archive: return "archivebox"
        case .timeline: return "rectangle.stack"
        case .notifications: return "bell"
        case .moderation: return "hand.raised"
        case .appearance: return "paintbrush"
        case .extras: return "sparkles"
        case .about: return "info.circle"
        }
    }

    /// Preferred window height for this pane. Content scrolls when the screen is shorter.
    var contentHeight: CGFloat {
        switch self {
        case .archive: return 620
        case .timeline: return 380
        case .notifications: return 360
        case .moderation: return 470
        case .appearance: return 360
        case .extras: return 540
        case .about: return 440
        }
    }

    static let width: CGFloat = 620

    @MainActor
    func makeHostingController(
        store: AppStore,
        model: AppModel,
        live: LiveDataController,
        systemNotifications: SystemNotificationController,
        onOpenMuteFilters: @escaping () -> Void
    ) -> NSHostingController<AnyView> {
        let pane: AnyView
        switch self {
        case .archive:
            pane = AnyView(ArchiveSettingsPane())
        case .timeline:
            pane = AnyView(TimelineSettingsPane())
        case .notifications:
            pane = AnyView(NotificationsSettingsPane())
        case .moderation:
            pane = AnyView(ModerationSettingsPane(onOpenMuteFilters: onOpenMuteFilters))
        case .appearance:
            pane = AnyView(AppearanceSettingsPane())
        case .extras:
            pane = AnyView(ExtrasSettingsPane())
        case .about:
            pane = AnyView(AboutSettingsPane())
        }

        let root = pane
            .environmentObject(store)
            .environmentObject(model)
            .environment(\.unobservedModel, model)
            .environmentObject(live)
            .environment(\.unobservedLive, live)
            .environmentObject(systemNotifications)

        let controller = NSHostingController(rootView: AnyView(root))
        controller.sizingOptions = []
        controller.preferredContentSize = NSSize(width: Self.width, height: contentHeight)
        return controller
    }
}

/// Native preferences window body. A toolbar of panes swaps the content view
/// and resizes the window.
final class SettingsTabViewController: NSTabViewController {
    private static let lastPaneKey = "Sunset.settingsPane"

    override func viewDidLoad() {
        super.viewDidLoad()
        tabStyle = .toolbar
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        configureToolbarLabels()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        configureToolbarLabels()
        sizeWindowToFit(animated: false)
    }

    override var selectedTabViewItemIndex: Int {
        didSet {
            updateTitle()
        }
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        updateTitle()
        sizeWindowToFit(animated: true)
    }

    func selectInitialPane() {
        let saved = UserDefaults.standard.string(forKey: Self.lastPaneKey)
        if let saved,
           let index = tabViewItems.firstIndex(where: { ($0.identifier as? String) == saved }) {
            selectedTabViewItemIndex = index
        } else {
            selectedTabViewItemIndex = 0
        }
        updateTitle()
    }

    private func configureToolbarLabels() {
        guard let toolbar = view.window?.toolbar else { return }
        toolbar.displayMode = .iconAndLabel
    }

    func sizeWindowToFit(animated: Bool) {
        guard let window = view.window,
              let item = tabView.selectedTabViewItem,
              let pane = SettingsPane(rawValue: item.identifier as? String ?? "")
        else { return }

        let visibleHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        let height = min(pane.contentHeight, max(260, visibleHeight - 120))
        let size = NSSize(width: SettingsPane.width, height: height)
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin.x = window.frame.origin.x
        frame.origin.y = window.frame.maxY - frame.height
        let animates = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(frame, display: true, animate: animates)
    }

    private func updateTitle() {
        guard isViewLoaded, tabViewItems.indices.contains(selectedTabViewItemIndex) else { return }
        let item = tabViewItems[selectedTabViewItemIndex]
        title = item.label
        UserDefaults.standard.set(item.identifier as? String, forKey: Self.lastPaneKey)
    }
}
