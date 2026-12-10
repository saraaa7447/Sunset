import AppKit
import SwiftUI

private final class ComposeHostingView<Content: View>: NSHostingView<Content> {
    var onPaste: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "v",
           let onPaste,
           onPaste() {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Owns the auxiliary AppKit windows. Compose, reply, quote, and the image
/// viewer are real windows, so they can be moved and kept open on their own.
@MainActor
final class WindowCoordinator: NSObject, ObservableObject, NSWindowDelegate {
    private static let imageViewerFrameKey = "Sunset.imageViewerFrame"

    private let store: AppStore
    private var model: AppModel
    private let live: LiveDataController
    private let systemNotifications: SystemNotificationController

    @MainActor
    private final class ComposeSession {
        let id: UUID
        let window: NSWindow
        let controller: ComposeController
        let toolbarDelegate: ComposeToolbarDelegate
        let model: AppModel
        var isForceClosing = false
        var isConfirmingClose = false
        var altTextEditorWindow: NSWindow?

        init(
            id: UUID,
            window: NSWindow,
            controller: ComposeController,
            toolbarDelegate: ComposeToolbarDelegate,
            model: AppModel
        ) {
            self.id = id
            self.window = window
            self.controller = controller
            self.toolbarDelegate = toolbarDelegate
            self.model = model
        }
    }

    private var composeSessions: [UUID: ComposeSession] = [:]
    private var composeCascadePoint: NSPoint?
    private var directMessageWindow: NSWindow?
    private var directMessageController: DirectMessageController?
    private var directMessageToolbarDelegate: DirectMessageToolbarDelegate?
    private struct ImageViewerSession {
        let window: NSWindow
        let model: ImageViewerModel
        let skeet: Skeet
        var mediaIndex: Int
    }

    private var imageViewerSessions: [ObjectIdentifier: ImageViewerSession] = [:]
    private var imageEscapeMonitor: Any?
    private var draftsWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var muteFiltersWindow: NSWindow?
    private var aboutWindow: NSWindow?
    private var loginWindow: NSWindow?
    private var conversationWindows: [String: NSWindow] = [:]
    private var accountListWindows: [AccountListSource: NSWindow] = [:]
    private var skeetActivityWindows: [String: NSWindow] = [:]
    private var notificationGroupWindows: [String: NSWindow] = [:]

    private enum ListManagementWindow: Hashable {
        case userLists(String)
        case addToList(String)
    }

    private var listManagementWindows: [ListManagementWindow: NSWindow] = [:]
    private var altTextViewerWindow: NSWindow?

    init(
        store: AppStore,
        model: AppModel,
        live: LiveDataController,
        systemNotifications: SystemNotificationController
    ) {
        self.store = store
        self.model = model
        self.live = live
        self.systemNotifications = systemNotifications
        super.init()
        live.setWindowCoordinator(self)
    }

    /// New skeet, reply, quote, and DM windows belong to the main window focused
    /// when the command ran.
    func setActiveModel(_ model: AppModel) {
        self.model = model
    }

    func captureSessionState(primaryModel: AppModel? = nil) -> AppSessionState {
        let accountHandle = store.currentAccount.handle
        let composeStates = composeSessions.values.map { session in
            let controller = session.controller
            let attachments = controller.attachments.map { attachment in
                DraftMediaStore.externalize(
                    DraftAttachment(
                        id: attachment.id,
                        data: attachment.data,
                        mimeType: attachment.mimeType,
                        filename: attachment.filename,
                        altText: attachment.altText.isEmpty ? nil : attachment.altText,
                        isSensitive: attachment.isSensitive ? true : nil,
                        kind: attachment.kind,
                        durationSeconds: attachment.duration
                    )
                )
            }
            return ComposeSessionState(
                id: session.id,
                accountHandle: accountHandle,
                windowFrame: session.window.frame,
                text: controller.text,
                attachments: attachments,
                poll: controller.poll,
                replyToSkeet: controller.replyTo,
                replyToID: controller.replyToID,
                replyToHandle: controller.replyToHandle,
                replyDisplay: controller.replyDisplay,
                quoteSkeet: controller.quote,
                quoteURL: controller.quoteURL,
                quoteDisplay: controller.quoteDisplay,
                editingSkeet: controller.editingSkeet,
                draftID: controller.draftID,
                draftCreatedAt: controller.sessionDraftCreatedAt
            )
        }

        let imageViewers = imageViewerSessions.values.map { session in
            let currentSkeet = store.skeet(withID: session.skeet.id) ?? session.skeet
            return ImageViewerSessionState(
                accountHandle: accountHandle,
                windowFrame: session.window.frame,
                skeet: currentSkeet,
                mediaIndex: session.model.selectedIndex
            )
        }

        var navigationState: NavigationSessionState?
        if let primaryModel, primaryModel.persistsNavigation {
            navigationState = NavigationSessionState(
                accountHandle: accountHandle,
                selectedPanel: primaryModel.selectedPanel,
                homeFeed: primaryModel.homeFeed,
                selectedProfileTab: primaryModel.selectedProfileTab,
                notificationFilter: primaryModel.notificationFilter,
                exploreQuery: primaryModel.exploreQuery,
                selectedSkeet: primaryModel.selectedSkeet.flatMap {
                    store.skeet(withID: $0.id) ?? $0
                },
                selectedProfile: primaryModel.selectedProfile.flatMap {
                    store.profileAccount(for: $0.handle) ?? $0
                },
                selectedListName: primaryModel.selectedListName,
                selectedProfileConnections: primaryModel.selectedProfileConnections.map {
                    var selection = $0
                    selection.account = store.profileAccount(for: $0.account.handle) ?? $0.account
                    return selection
                },
                selectedAboutAccount: primaryModel.selectedAboutAccount.flatMap {
                    store.profileAccount(for: $0.handle) ?? $0
                }
            )
        }

        return AppSessionState(
            savedAt: Date(),
            composeSessions: composeStates,
            imageViewers: imageViewers,
            primaryNavigation: navigationState
        )
    }

    func restoreSessionState(
        _ state: AppSessionState,
        accountHandle: String? = nil,
        primaryModel: AppModel? = nil
    ) {
        let handle = (accountHandle ?? store.currentAccount.handle).normalizedBlueskyHandle

        if let navigation = state.primaryNavigation,
           navigation.accountHandle.normalizedBlueskyHandle == handle,
           let primaryModel,
           primaryModel.persistsNavigation {
            restorePrimaryNavigation(navigation, model: primaryModel)
        }

        for composeState in state.composeSessions {
            guard composeState.accountHandle.normalizedBlueskyHandle == handle else { continue }
            restoreComposeSession(composeState)
        }

        for imageState in state.imageViewers where imageState.accountHandle.normalizedBlueskyHandle == handle {
            restoreImageViewer(imageState)
        }
    }

    private func restorePrimaryNavigation(_ state: NavigationSessionState, model: AppModel) {
        model.detailTransition = .fade
        model.selectedPanel = state.selectedPanel
        model.homeFeed = state.homeFeed
        model.selectedProfileTab = state.selectedProfileTab
        model.notificationFilter = state.notificationFilter
        model.exploreQuery = state.exploreQuery

        model.selectedProfile = state.selectedProfile.flatMap {
            store.profileAccount(for: $0.handle) ?? $0
        }
        model.selectedListName = state.selectedListName
        model.selectedProfileConnections = state.selectedProfileConnections.map {
            var selection = $0
            selection.account = store.profileAccount(for: $0.account.handle) ?? $0.account
            return selection
        }
        model.selectedAboutAccount = state.selectedAboutAccount.flatMap {
            store.profileAccount(for: $0.handle) ?? $0
        }
        model.selectedSkeet = state.selectedSkeet.flatMap {
            store.skeet(withID: $0.id) ?? $0
        }

        model.updateWindowTitle()
    }

    private func restoreComposeSession(_ state: ComposeSessionState) {
        guard composeSessions[state.id] == nil else { return }

        let title: String
        if state.editingSkeet != nil {
            title = "Edit Skeet"
        } else if state.replyToSkeet != nil || state.replyToHandle != nil || state.replyToID != nil {
            title = "Reply"
        } else if state.quoteSkeet != nil || state.quoteURL != nil {
            title = "Quote Skeet"
        } else {
            title = "New Skeet"
        }

        let sessionModel = model
        let controller = ComposeController(
            store: store,
            model: sessionModel,
            live: live,
            sessionState: state,
            onClose: { [weak self] in
                self?.forceCloseCompose(sessionID: state.id)
            },
            onSent: { [weak self] in
                self?.sendComposeAway(sessionID: state.id)
            }
        )

        let view = ThemeRefresh {
            ComposeView(controller: controller)
                .environmentObject(store)
                .environmentObject(sessionModel)
                .environmentObject(live)
                .environmentObject(self)
        }

        let hosting = ComposeHostingView(rootView: view)
        hosting.onPaste = { [weak controller] in
            guard let controller, !controller.isEditing else { return false }
            return controller.handleGeneralPasteboard()
        }
        let window = NSWindow(
            contentRect: state.windowFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.contentBackgroundNSColor
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.contentView = hosting

        let toolbarDelegate = ComposeToolbarDelegate(
            controller: controller, model: sessionModel, windows: self
        )
        let toolbar = NSToolbar(identifier: "Sunset.ComposeToolbar")
        toolbar.delegate = toolbarDelegate
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        window.minSize = NSSize(width: 520, height: 360)
        window.delegate = self
        if state.windowFrame.width > 0, state.windowFrame.height > 0 {
            window.setFrame(state.windowFrame, display: false)
        } else {
            window.center()
        }
        composeCascadePoint = NSPoint(x: window.frame.minX, y: window.frame.maxY)

        let session = ComposeSession(
            id: state.id,
            window: window,
            controller: controller,
            toolbarDelegate: toolbarDelegate,
            model: sessionModel
        )
        composeSessions[state.id] = session

        window.makeKeyAndOrderFront(nil)
    }

    private func restoreImageViewer(_ state: ImageViewerSessionState) {
        presentImageViewer(
            skeet: state.skeet,
            mediaIndex: state.mediaIndex,
            frame: state.windowFrame
        )
    }

    private func composeSession(for window: NSWindow) -> ComposeSession? {
        composeSessions.values.first { $0.window === window }
    }

    private func composeSession(for controller: ComposeController) -> ComposeSession? {
        composeSessions.values.first { $0.controller === controller }
    }

    private var activeComposeSession: ComposeSession? {
        guard let key = NSApp.keyWindow else { return nil }
        return composeSession(for: key)
    }

    func openCompose(
        replyTo: Skeet? = nil,
        quote: Skeet? = nil,
        draft: SkeetDraft? = nil,
        editing: Skeet? = nil
    ) {
        presentCompose(
            replyTo: replyTo,
            quote: quote,
            draft: draft,
            editing: editing
        )
    }

    var canSendActiveCompose: Bool {
        guard let session = activeComposeSession else { return false }
        return session.controller.canSkeet
    }

    /// Command-Return posts the focused composer. A shared guard keeps the text
    /// view and File menu from posting a background composer.
    @discardableResult
    func sendActiveComposeIfPossible() -> Bool {
        guard let session = activeComposeSession, session.controller.canSkeet else {
            return false
        }
        session.controller.skeet()
        return true
    }

    func openDraft(_ draft: SkeetDraft) {
        closeDrafts()
        openCompose(draft: draft)
    }

    private func presentCompose(
        replyTo: Skeet?,
        quote: Skeet?,
        draft: SkeetDraft?,
        editing: Skeet? = nil
    ) {
        let title: String
        if editing != nil {
            title = "Edit Skeet"
        } else if replyTo != nil {
            title = "Reply"
        } else if quote != nil {
            title = "Quote Skeet"
        } else {
            title = "New Skeet"
        }

        let sessionID = UUID()
        let sessionModel = model

        let controller = ComposeController(
            store: store,
            model: sessionModel,
            live: live,
            replyTo: replyTo,
            quote: quote,
            draft: draft,
            editing: editing,
            onClose: { [weak self] in
                self?.forceCloseCompose(sessionID: sessionID)
            },
            onSent: { [weak self] in
                self?.sendComposeAway(sessionID: sessionID)
            }
        )

        let view = ThemeRefresh {
            ComposeView(controller: controller)
                .environmentObject(store)
                .environmentObject(sessionModel)
                .environmentObject(live)
                .environmentObject(self)
        }

        let hosting = ComposeHostingView(rootView: view)
        hosting.onPaste = { [weak controller] in
            guard let controller, !controller.isEditing else { return false }
            return controller.handleGeneralPasteboard()
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.contentBackgroundNSColor
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.contentView = hosting

        let toolbarDelegate = ComposeToolbarDelegate(
            controller: controller, model: sessionModel, windows: self
        )
        let toolbar = NSToolbar(identifier: "Sunset.ComposeToolbar")
        toolbar.delegate = toolbarDelegate
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        window.minSize = NSSize(width: 520, height: 360)
        window.delegate = self
        if let cascade = composeCascadePoint {
            composeCascadePoint = window.cascadeTopLeft(from: cascade)
        } else {
            window.center()
            composeCascadePoint = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        }

        let session = ComposeSession(
            id: sessionID,
            window: window,
            controller: controller,
            toolbarDelegate: toolbarDelegate,
            model: sessionModel
        )
        composeSessions[sessionID] = session

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closeComposeChildWindows(for session: ComposeSession) {
        if let window = session.altTextEditorWindow {
            session.altTextEditorWindow = nil
            window.delegate = nil
            window.close()
        }
    }

    private func sendComposeAway(sessionID: UUID) {
        guard let session = composeSessions[sessionID] else { return }
        ComposeSwoosh.animateAndClose(window: session.window) { [weak self] in
            self?.forceCloseCompose(sessionID: sessionID)
        }
    }

    private func forceCloseCompose(sessionID: UUID) {
        guard let session = composeSessions[sessionID] else { return }
        closeComposeChildWindows(for: session)
        session.isForceClosing = true
        composeSessions.removeValue(forKey: sessionID)
        if composeSessions.isEmpty {
            composeCascadePoint = nil
        }
        session.window.delegate = nil
        session.window.close()
    }

    private func confirmCloseCompose(
        sessionID: UUID,
        onProceed: @escaping () -> Void
    ) {
        guard let session = composeSessions[sessionID] else {
            onProceed()
            return
        }
        let controller = session.controller
        guard controller.hasUnsavedContent else {
            forceCloseCompose(sessionID: sessionID)
            onProceed()
            return
        }
        guard !session.isConfirmingClose else { return }
        session.isConfirmingClose = true

        let isExistingDraft = controller.draftID != nil
        let alert = NSAlert()
        if controller.isEditing {
            alert.messageText = "Discard changes?"
            alert.informativeText = "Your edits will not be saved."
            alert.addButton(withTitle: "Discard Changes")
            alert.addButton(withTitle: "Cancel")
        } else {
            alert.messageText = isExistingDraft
                ? "Save changes to this draft?"
                : "Save this skeet as a draft?"
            alert.informativeText = isExistingDraft
                ? "Your changes will be kept in Drafts."
                : "You can reopen it from Drafts."
            alert.addButton(withTitle: isExistingDraft ? "Save" : "Save Draft")
            alert.addButton(withTitle: isExistingDraft ? "Discard Changes" : "Discard")
            alert.addButton(withTitle: "Cancel")
        }
        session.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        alert.beginSheetModal(for: session.window) { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                session.isConfirmingClose = false
                if controller.isEditing {
                    if response == .alertFirstButtonReturn {
                        self.forceCloseCompose(sessionID: sessionID)
                        onProceed()
                    }
                    return
                }
                switch response {
                case .alertFirstButtonReturn:
                    controller.saveDraft()
                    self.forceCloseCompose(sessionID: sessionID)
                    onProceed()
                case .alertSecondButtonReturn:
                    self.forceCloseCompose(sessionID: sessionID)
                    onProceed()
                default:
                    break
                }
            }
        }
    }

    func openDirectMessage(prefilledText: String = "") {
        closeDirectMessage()

        let controller = DirectMessageController(
            store: store,
            model: model,
            live: live,
            prefilledText: prefilledText,
            onClose: { [weak self] in
                self?.closeDirectMessage()
            },
            onSent: { [weak self] in
                self?.sendDirectMessageAway()
            }
        )
        directMessageController = controller

        let view = ThemeRefresh {
            DirectMessageView(controller: controller)
                .environmentObject(store)
                .environmentObject(model)
                .environmentObject(live)
        }

        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "New Message"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.contentBackgroundNSColor
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.contentView = hosting

        let toolbarDelegate = DirectMessageToolbarDelegate(controller: controller)
        let toolbar = NSToolbar(identifier: "Sunset.DirectMessageToolbar")
        toolbar.delegate = toolbarDelegate
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        directMessageToolbarDelegate = toolbarDelegate

        window.minSize = NSSize(width: 520, height: 360)
        window.delegate = self
        window.center()
        directMessageWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func sendDirectMessageAway() {
        guard let window = directMessageWindow else { return }
        ComposeSwoosh.animateAndClose(window: window) { [weak self] in
            self?.closeDirectMessage()
        }
    }

    func closeDirectMessage() {
        guard let window = directMessageWindow else { return }
        directMessageWindow = nil
        directMessageController = nil
        window.delegate = nil
        window.close()
        directMessageToolbarDelegate = nil
    }

    func openDrafts(initialTab: DraftsView.Tab = .drafts) {
        if draftsWindow != nil {
            // Recreate so the requested tab is shown.
            closeDrafts()
        }

        let view = ThemeRefresh {
            DraftsView(
                drafts: DraftStore.shared,
                scheduled: ScheduledSkeetStore.shared,
                initialTab: initialTab
            )
                .environmentObject(store)
                .environmentObject(model)
                .environmentObject(self)
        }

        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Drafts & Scheduled"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.contentBackgroundNSColor
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.minSize = NSSize(width: 480, height: 360)
        window.delegate = self
        window.center()
        draftsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeDrafts() {
        guard let window = draftsWindow else { return }
        draftsWindow = nil
        window.delegate = nil
        window.close()
    }

    func openScheduledSkeets() {
        openDrafts(initialTab: .scheduled)
    }

    func closeScheduledSkeets() {
        closeDrafts()
    }

    func openSettings() {
        if let window = settingsWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let tabController = SettingsTabViewController()
        tabController.tabStyle = .toolbar
        tabController.tabViewItems = SettingsPane.allCases.map { pane in
            let hostingController = pane.makeHostingController(
                store: store,
                model: model,
                live: live,
                systemNotifications: systemNotifications,
                onOpenMuteFilters: { [weak self] in self?.openMuteFilters() }
            )
            let item = NSTabViewItem(viewController: hostingController)
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.icon, accessibilityDescription: pane.title)
            item.identifier = pane.rawValue
            return item
        }
        tabController.selectInitialPane()

        let selectedIndex = tabController.selectedTabViewItemIndex
        let initialPane = SettingsPane(
            rawValue: tabController.tabViewItems[selectedIndex].identifier as? String ?? ""
        ) ?? .archive

        let window = NSWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SettingsPane.width,
                height: initialPane.contentHeight
            ),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = initialPane.title
        window.titleVisibility = .visible
        window.backgroundColor = .windowBackgroundColor
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentViewController = tabController
        window.toolbarStyle = .preference
        window.delegate = self
        tabController.sizeWindowToFit(animated: false)
        window.center()
        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeSettings() {
        guard let window = settingsWindow else { return }
        settingsWindow = nil
        window.delegate = nil
        window.close()
    }

    func openMuteFilters() {
        if let window = muteFiltersWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = ThemeRefresh {
            MuteFiltersView()
                .environmentObject(model)
        }

        let window = makeAuxiliaryWindow(
            title: "Mute Filters",
            size: NSSize(width: 480, height: 540),
            minSize: NSSize(width: 420, height: 420),
            showsTitleInTitlebar: true
        )
        window.contentView = NSHostingView(rootView: view)
        muteFiltersWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeMuteFilters() {
        guard let window = muteFiltersWindow else { return }
        muteFiltersWindow = nil
        window.delegate = nil
        window.close()
    }

    func openLoginWindow() {
        if let window = loginWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = ThemeRefresh {
            LoginView()
                .environmentObject(store)
                .environmentObject(model)
                .environmentObject(live)
                .environmentObject(systemNotifications)
                .environmentObject(self)
        }

        let savedAccountCount = SavedAccountsStore.shared.accounts.count
        let savedAccountsHeight = savedAccountCount == 0
            ? 0
            : 70 + CGFloat(savedAccountCount - 1) * 56
        let preferredHeight = min(740, 490 + savedAccountsHeight)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: preferredHeight),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Sign In"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.contentBackgroundNSColor
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 400, height: 400)
        window.maxSize = NSSize(width: 400, height: 760)
        window.setContentSize(NSSize(width: 400, height: preferredHeight))
        window.contentView = NSHostingView(rootView: view)
        window.delegate = self
        window.center()
        loginWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeLoginWindow() {
        guard let window = loginWindow else { return }
        loginWindow = nil
        window.delegate = nil
        window.close()
    }

    func openAboutWindow() {
        if let window = aboutWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = ThemeRefresh {
            AboutWindowView()
        }

        let window = makeAuxiliaryWindow(
            title: "About Sunset",
            size: NSSize(width: 340, height: 360),
            minSize: NSSize(width: 340, height: 360),
            showsTitleInTitlebar: false
        )
        window.styleMask.remove(.resizable)
        window.minSize = NSSize(width: 340, height: 360)
        window.maxSize = NSSize(width: 340, height: 360)
        window.setContentSize(NSSize(width: 340, height: 360))
        window.contentView = NSHostingView(rootView: view)
        aboutWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeAboutWindow() {
        guard let window = aboutWindow else { return }
        aboutWindow = nil
        window.delegate = nil
        window.close()
    }

    func openConversation(_ conversation: Conversation) {
        if let existing = conversationWindows[conversation.id] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = ThemeRefresh {
            ConversationView(conversation: conversation)
            .environmentObject(store)
            .environmentObject(model)
            .environmentObject(live)
            .environmentObject(self)
        }

        let window = makeAuxiliaryWindow(
            title: conversation.participantDisplayName,
            size: NSSize(width: 520, height: 560),
            minSize: NSSize(width: 440, height: 420)
        )
        window.contentView = NSHostingView(rootView: view)
        conversationWindows[conversation.id] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeConversation(conversationID: String) {
        guard let window = conversationWindows.removeValue(forKey: conversationID) else { return }
        window.delegate = nil
        window.close()
    }

    func openChat(with account: Account) {
        let handle = account.handle.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        if let conversation = store.conversations.first(where: {
            $0.participant.handle.caseInsensitiveCompare(handle) == .orderedSame
                || $0.participant.id == account.id
        }) {
            openConversation(conversation)
            return
        }

        let placeholder = Conversation(
            id: "local-\(account.id)-\(store.currentAccount.id)",
            participant: account,
            messages: [],
            unreadCount: 0
        )
        openConversation(placeholder)
    }

    func openAccountList(
        title: String,
        source: AccountListSource,
        state: AccountListState,
        onRemove: ((Account) -> Void)?
    ) {
        if let existing = accountListWindows[source] {
            existing.title = title
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = ThemeRefresh {
            AccountListView(
                title: title,
                state: state,
                onRemove: onRemove,
                onLoadMore: { [weak self, weak state] in
                    guard let self, let state else { return }
                    await self.live.loadMoreAccounts(for: state.source)
                }
            )
            .environmentObject(store)
            .environmentObject(model)
            .environmentObject(live)
            .environmentObject(self)
        }

        let window = makeAuxiliaryWindow(
            title: title,
            size: NSSize(width: 520, height: 560),
            minSize: NSSize(width: 420, height: 360),
            showsTitleInTitlebar: true
        )
        window.contentView = NSHostingView(rootView: view)
        accountListWindows[source] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeAllAccountLists() {
        for window in accountListWindows.values {
            window.delegate = nil
            window.close()
        }
        for source in accountListWindows.keys {
            live.releaseAccountListState(source)
        }
        accountListWindows.removeAll()
        closeAllSkeetActivityWindows()
        closeAllNotificationGroupWindows()
    }

    func openSkeetActivity(skeetID: String) {
        guard !skeetID.isEmpty else { return }
        if let existing = skeetActivityWindows[skeetID] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = ThemeRefresh {
            SkeetActivityView(skeetID: skeetID, live: live)
                .environmentObject(store)
                .environmentObject(model)
                .environmentObject(live)
                .environmentObject(self)
        }

        let window = makeAuxiliaryWindow(
            title: "Skeet activity",
            size: NSSize(width: 460, height: 560),
            minSize: NSSize(width: 380, height: 360)
        )
        window.contentView = NSHostingView(rootView: view)
        skeetActivityWindows[skeetID] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closeAllSkeetActivityWindows() {
        for window in skeetActivityWindows.values {
            window.delegate = nil
            window.close()
        }
        skeetActivityWindows.removeAll()
    }

    func openNotificationGroup(_ item: NotificationItem) {
        guard item.isActionGroup else { return }
        if let existing = notificationGroupWindows[item.id] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = ThemeRefresh {
            NotificationGroupView(item: item)
                .environmentObject(store)
                .environmentObject(model)
                .environmentObject(live)
                .environmentObject(self)
        }

        let window = makeAuxiliaryWindow(
            title: "Notification",
            size: NSSize(width: 520, height: 620),
            minSize: NSSize(width: 420, height: 360)
        )
        window.contentView = NSHostingView(rootView: view)
        notificationGroupWindows[item.id] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closeAllNotificationGroupWindows() {
        for window in notificationGroupWindows.values {
            window.delegate = nil
            window.close()
        }
        notificationGroupWindows.removeAll()
    }

    func openUserLists(account: Account) {
        let key = ListManagementWindow.userLists(account.id)
        let title = "Lists · @\(account.handle.lowercased())"
        if let existing = listManagementWindows[key] {
            existing.title = title
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = ThemeRefresh {
            UserListsView(account: account)
                .environmentObject(store)
                .environmentObject(model)
                .environmentObject(live)
                .environmentObject(self)
        }
        let window = makeAuxiliaryWindow(
            title: title,
            size: NSSize(width: 460, height: 560),
            minSize: NSSize(width: 380, height: 360)
        )
        window.contentView = NSHostingView(rootView: view)
        listManagementWindows[key] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openAddToList(account: Account) {
        let key = ListManagementWindow.addToList(account.id)
        let title = "Add/remove from Lists"
        if let existing = listManagementWindows[key] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = ThemeRefresh {
            AddToListView(account: account)
                .environmentObject(store)
                .environmentObject(model)
                .environmentObject(live)
                .environmentObject(self)
        }
        let window = makeAuxiliaryWindow(
            title: title,
            size: NSSize(width: 460, height: 560),
            minSize: NSSize(width: 380, height: 360)
        )
        window.contentView = NSHostingView(rootView: view)
        listManagementWindows[key] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeAllListManagementWindows() {
        for window in listManagementWindows.values {
            window.delegate = nil
            window.close()
        }
        listManagementWindows.removeAll()
    }

    func openAltTextEditor(controller: ComposeController, attachmentID: UUID) {
        guard let session = composeSession(for: controller) else { return }
        closeAltTextEditor(for: session.id)

        let view = ThemeRefresh {
            AttachmentDetailsEditor(
                controller: controller,
                attachmentID: attachmentID
            )
        }

        let window = makeAuxiliaryWindow(
            title: "Media Description",
            size: NSSize(width: 390, height: 390),
            minSize: NSSize(width: 350, height: 350),
            showsTitleInTitlebar: true
        )
        window.contentView = NSHostingView(rootView: view)
        session.altTextEditorWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeAltTextEditor(for sessionID: UUID) {
        guard let session = composeSessions[sessionID],
              let window = session.altTextEditorWindow else { return }
        session.altTextEditorWindow = nil
        window.delegate = nil
        window.close()
    }

    private func closeAltTextEditor(forChild window: NSWindow) {
        guard let session = composeSessions.values.first(where: {
            $0.altTextEditorWindow === window
        }) else { return }
        closeAltTextEditor(for: session.id)
    }

    func openAltTextViewer(_ altText: String) {
        closeAltTextViewer()

        let view = ThemeRefresh {
            AltTextView(altText: altText)
        }

        let window = makeAuxiliaryWindow(
            title: "Alt Text",
            size: NSSize(width: 360, height: 240),
            minSize: NSSize(width: 300, height: 160)
        )
        window.contentView = NSHostingView(rootView: view)
        altTextViewerWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeAltTextViewer() {
        guard let window = altTextViewerWindow else { return }
        altTextViewerWindow = nil
        window.delegate = nil
        window.close()
    }

    private func makeAuxiliaryWindow(
        title: String,
        size: NSSize,
        minSize: NSSize,
        showsTitleInTitlebar: Bool = false
    ) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.titleVisibility = showsTitleInTitlebar ? .visible : .hidden
        window.titlebarAppearsTransparent = !showsTitleInTitlebar
        window.backgroundColor = Theme.contentBackgroundNSColor
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.minSize = minSize
        window.delegate = self
        window.center()
        return window
    }

    func openImage(skeet: Skeet, mediaIndex: Int = 0) {
        presentImageViewer(skeet: skeet, mediaIndex: mediaIndex, frame: nil)
    }

    func openProfileImage(account: Account, url: URL) {
        let media = Media(
            mediaID: "profile-\(account.id)-\(url.absoluteString.hashValue)",
            kind: .photo,
            symbolName: "person.crop.circle",
            hex: account.avatarHex,
            url: url
        )
        let skeet = Skeet(
            id: "profile-image-\(account.id)-\(abs(url.absoluteString.hashValue))",
            author: account,
            text: "",
            date: Date(),
            media: [media]
        )
        presentImageViewer(skeet: skeet, mediaIndex: 0, frame: nil)
    }

    private func presentImageViewer(skeet: Skeet, mediaIndex: Int, frame: CGRect?) {
        InlinePlaybackCoordinator.shared.pauseAll()

        let viewerModel = ImageViewerModel(
            initialIndex: mediaIndex,
            mediaCount: skeet.media.count
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let windowID = ObjectIdentifier(window)
        let view = ThemeRefresh {
            ImageViewerView(
                skeet: skeet,
                model: viewerModel,
                onSelect: { [weak self] index in
                    self?.imageViewerSessions[windowID]?.mediaIndex = index
                }
            )
            .environmentObject(store)
            .environmentObject(model)
            .environmentObject(live)
            .environmentObject(self)
            .handleSkeetProfileLinks(model: model)
        }

        let hosting = NSHostingView(rootView: view)
        window.title = "Media"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // The top edge drags the window, but clicking the image should not move it.
        window.isMovableByWindowBackground = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.minSize = NSSize(width: 360, height: 260)
        window.delegate = self

        let resolvedFrame: CGRect?
        if let frame, frame.width > 0, frame.height > 0 {
            resolvedFrame = frame
        } else {
            resolvedFrame = Self.loadImageViewerFrame()
        }
        if let resolvedFrame = resolvedFrame {
            window.setFrame(resolvedFrame, display: false)
        } else {
            window.center()
        }

        imageViewerSessions[windowID] = ImageViewerSession(
            window: window,
            model: viewerModel,
            skeet: skeet,
            mediaIndex: mediaIndex
        )
        installImageEscapeMonitorIfNeeded()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func installImageEscapeMonitorIfNeeded() {
        guard imageEscapeMonitor == nil else { return }
        imageEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard let session = self.imageViewerSessions.values.first(where: {
                $0.window.isKeyWindow
            }) else {
                return event
            }
            switch event.keyCode {
            case 53: // escape
                self.closeImageViewerWindow(session.window)
                return nil
            case 123: // left arrow
                session.model.showPrevious()
                return nil
            case 124: // right arrow
                session.model.showNext()
                return nil
            default:
                return event
            }
        }
    }

    private func closeImageViewerWindow(_ window: NSWindow) {
        let windowID = ObjectIdentifier(window)
        guard imageViewerSessions[windowID] != nil else { return }
        Self.saveImageViewerFrame(window.frame)
        imageViewerSessions.removeValue(forKey: windowID)
        if imageViewerSessions.isEmpty, let monitor = imageEscapeMonitor {
            NSEvent.removeMonitor(monitor)
            imageEscapeMonitor = nil
        }
        window.delegate = nil
        window.close()
    }

    func closeKeyImageViewer() {
        let session = imageViewerSessions.values.first { $0.window.isKeyWindow }
            ?? imageViewerSessions.values.first
        guard let session else { return }
        closeImageViewerWindow(session.window)
    }

    func closeAllImageViewers() {
        for window in imageViewerSessions.values.map(\.window) {
            closeImageViewerWindow(window)
        }
    }

    private static func saveImageViewerFrame(_ frame: CGRect) {
        guard frame.width >= 360, frame.height >= 260 else { return }
        let defaults = UserDefaults.standard
        defaults.set(frame.origin.x, forKey: imageViewerFrameKey + ".x")
        defaults.set(frame.origin.y, forKey: imageViewerFrameKey + ".y")
        defaults.set(frame.width, forKey: imageViewerFrameKey + ".width")
        defaults.set(frame.height, forKey: imageViewerFrameKey + ".height")
    }

    private static func loadImageViewerFrame() -> CGRect? {
        let defaults = UserDefaults.standard
        guard let x = defaults.object(forKey: imageViewerFrameKey + ".x") as? Double,
              let y = defaults.object(forKey: imageViewerFrameKey + ".y") as? Double,
              let width = defaults.object(forKey: imageViewerFrameKey + ".width") as? Double,
              let height = defaults.object(forKey: imageViewerFrameKey + ".height") as? Double,
              width >= 360, height >= 260 else {
            return nil
        }
        let frame = CGRect(x: x, y: y, width: width, height: height)
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return frame }
        let visibleUnion = screens.map(\.visibleFrame).reduce(CGRect.null) { $0.union($1) }
        guard frame.intersects(visibleUnion.insetBy(dx: 80, dy: 80)) else { return nil }
        return frame
    }

    private func forceCloseAllComposers() {
        for sessionID in Array(composeSessions.keys) {
            forceCloseCompose(sessionID: sessionID)
        }
        composeCascadePoint = nil
    }

    func saveSessionStateForTermination(primaryModel: AppModel? = nil) {
        let state = captureSessionState(primaryModel: primaryModel)
        SessionStateStore.shared.flush(state)
    }

    func closeAll() {
        forceCloseAllComposers()
        closeLoginWindow()
        closeDirectMessage()
        closeAllImageViewers()
        closeDrafts()
        closeScheduledSkeets()
        closeSettings()
        closeMuteFilters()
        closeAboutWindow()
        closeAllAccountLists()
        closeAllListManagementWindows()
        for conversationID in Array(conversationWindows.keys) {
            closeConversation(conversationID: conversationID)
        }
        closeAltTextViewer()
    }

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        MainActor.assumeIsolated {
            guard let session = composeSession(for: sender) else { return true }
            if session.isForceClosing {
                return true
            }
            guard session.controller.hasUnsavedContent,
                  !session.controller.isSkeeting else {
                return true
            }
            confirmCloseCompose(sessionID: session.id, onProceed: {})
            return false
        }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }

            if let session = self.composeSession(for: window) {
                self.closeComposeChildWindows(for: session)
                self.composeSessions.removeValue(forKey: session.id)
                if self.composeSessions.isEmpty {
                    self.composeCascadePoint = nil
                }
                return
            }

            if self.composeSessions.values.contains(where: {
                $0.altTextEditorWindow === window
            }) {
                if let session = self.composeSessions.values.first(where: {
                    $0.altTextEditorWindow === window
                }) {
                    session.altTextEditorWindow = nil
                }
                return
            }

            if self.directMessageWindow === window {
                self.directMessageWindow = nil
                self.directMessageController = nil
                self.directMessageToolbarDelegate = nil
            }
            let imageWindowID = ObjectIdentifier(window)
            if self.imageViewerSessions[imageWindowID] != nil {
                Self.saveImageViewerFrame(window.frame)
                self.imageViewerSessions.removeValue(forKey: imageWindowID)
                if self.imageViewerSessions.isEmpty, let monitor = self.imageEscapeMonitor {
                    NSEvent.removeMonitor(monitor)
                    self.imageEscapeMonitor = nil
                }
            }
            if self.draftsWindow === window {
                self.draftsWindow = nil
            }
            if self.settingsWindow === window {
                self.settingsWindow = nil
            }
            if self.muteFiltersWindow === window {
                self.muteFiltersWindow = nil
            }
            if self.aboutWindow === window {
                self.aboutWindow = nil
            }
            if let conversationID = self.conversationWindows.first(where: {
                $0.value === window
            })?.key {
                self.conversationWindows.removeValue(forKey: conversationID)
            }
            if let source = self.accountListWindows.first(where: { $0.value === window })?.key {
                self.accountListWindows.removeValue(forKey: source)
                self.live.releaseAccountListState(source)
            }
            if let skeetID = self.skeetActivityWindows.first(where: { $0.value === window })?.key {
                self.skeetActivityWindows.removeValue(forKey: skeetID)
            }
            if let groupID = self.notificationGroupWindows.first(where: { $0.value === window })?.key {
                self.notificationGroupWindows.removeValue(forKey: groupID)
            }
            if let key = self.listManagementWindows.first(where: { $0.value === window })?.key {
                self.listManagementWindows.removeValue(forKey: key)
            }
            if self.loginWindow === window {
                self.loginWindow = nil
            }
            if self.altTextViewerWindow === window {
                self.altTextViewerWindow = nil
            }
        }
    }
}

@MainActor
private final class ComposeToolbarDelegate: NSObject, NSToolbarDelegate {
    private let controller: ComposeController
    private let model: AppModel
    private let windows: WindowCoordinator

    init(controller: ComposeController, model: AppModel, windows: WindowCoordinator) {
        self.controller = controller
        self.model = model
        self.windows = windows
        super.init()
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .composeActions]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .composeActions]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard itemIdentifier == .composeActions else { return nil }

        let actions = ThemeRefresh {
            ComposeTitlebarActions(controller: controller)
                .environmentObject(model)
                .environmentObject(windows)
        }
        let hosting = NSHostingView(rootView: actions)
        hosting.frame = NSRect(x: 0, y: 0, width: 220, height: 28)
        hosting.setContentHuggingPriority(.required, for: .horizontal)
        hosting.setContentCompressionResistancePriority(.required, for: .horizontal)

        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.view = hosting
        item.label = "Compose Actions"
        item.paletteLabel = "Compose Actions"
        item.isBordered = false
        return item
    }
}

@MainActor
private final class DirectMessageToolbarDelegate: NSObject, NSToolbarDelegate {
    private let controller: DirectMessageController

    init(controller: DirectMessageController) {
        self.controller = controller
        super.init()
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .directMessageActions]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .directMessageActions]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard itemIdentifier == .directMessageActions else { return nil }

        let actions = ThemeRefresh {
            DirectMessageTitlebarActions(controller: controller)
        }
        let hosting = NSHostingView(rootView: actions)
        hosting.frame = NSRect(x: 0, y: 0, width: 160, height: 28)
        hosting.setContentHuggingPriority(.required, for: .horizontal)
        hosting.setContentCompressionResistancePriority(.required, for: .horizontal)

        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.view = hosting
        item.label = "Direct Message Actions"
        item.paletteLabel = "Direct Message Actions"
        item.isBordered = false
        return item
    }
}

private extension NSToolbarItem.Identifier {
    static let composeActions = NSToolbarItem.Identifier("Sunset.composeActions")
    static let directMessageActions = NSToolbarItem.Identifier("Sunset.directMessageActions")
}
