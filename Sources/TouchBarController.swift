import AppKit
import Combine
import SwiftUI

extension NSTouchBarItem.Identifier {
    static let sunsetNewSkeet = NSTouchBarItem.Identifier("app.sunset.touchbar.newSkeet")
    static let sunsetSendSkeet = NSTouchBarItem.Identifier("app.sunset.touchbar.sendSkeet")
    static let sunsetSaveDraft = NSTouchBarItem.Identifier("app.sunset.touchbar.saveDraft")
    static let sunsetReply = NSTouchBarItem.Identifier("app.sunset.touchbar.reply")
    static let sunsetReskeet = NSTouchBarItem.Identifier("app.sunset.touchbar.reskeet")
    static let sunsetQuote = NSTouchBarItem.Identifier("app.sunset.touchbar.quote")
    static let sunsetLike = NSTouchBarItem.Identifier("app.sunset.touchbar.like")
    static let sunsetFollow = NSTouchBarItem.Identifier("app.sunset.touchbar.follow")
    static let sunsetProfileFollow = NSTouchBarItem.Identifier("app.sunset.touchbar.profileFollow")
    static let sunsetMessage = NSTouchBarItem.Identifier("app.sunset.touchbar.message")
    static let sunsetMute = NSTouchBarItem.Identifier("app.sunset.touchbar.mute")
    static let sunsetBlock = NSTouchBarItem.Identifier("app.sunset.touchbar.block")
    static let sunsetAccountDetails = NSTouchBarItem.Identifier("app.sunset.touchbar.accountDetails")
}

/// The app-wide Touch Bar. It is set on `NSApp`, the end of the responder
/// chain, so it shows whenever nothing with focus supplies its own bar. Views
/// that do (such as the composer's text view) include `.otherItemsProxy`, so
/// these items stay visible next to theirs.
///
/// The items follow the key window:
/// - logged out: nothing
/// - anywhere but a composer: New Skeet
/// - a composer: Skeet (send), Save as Draft
/// - a main window on a skeet's detail page: Reply, Reskeet, Quote, Like,
///   Follow (the author)
/// - a main window on an account page: Follow, Message, Mute, Block,
///   View Details (only View Details on your own)
@MainActor
final class TouchBarController: NSObject, NSTouchBarDelegate {
    private enum Context: Equatable {
        case loggedOut
        case general
        case composer
        case skeetDetail
        case profile
    }

    private let store: AppStore
    private let live: LiveDataController
    private let windows: WindowCoordinator
    /// The model of the main window that is key, if a main window is key.
    private let keyMainModel: () -> AppModel?

    /// Lets the composer's text view, which builds its own bar, add the
    /// app's composer buttons to it.
    private(set) static weak var shared: TouchBarController?

    let touchBar = NSTouchBar()
    /// Items living in composer text views' own bars. A Touch Bar item can
    /// belong to only one bar, so these are separate from `buttons`.
    private let composerItems = NSHashTable<NSButtonTouchBarItem>.weakObjects()
    private var context: Context = .general
    private var buttons: [NSTouchBarItem.Identifier: NSButtonTouchBarItem] = [:]

    private var windowObservers: [NSObjectProtocol] = []
    private var storeObserver: AnyCancellable?
    private var authObserver: AnyCancellable?
    /// Follows the key window's model or composer; replaced on key changes.
    private var contextObserver: AnyCancellable?
    private var isRefreshScheduled = false

    init(
        store: AppStore,
        live: LiveDataController,
        windows: WindowCoordinator,
        keyMainModel: @escaping () -> AppModel?
    ) {
        self.store = store
        self.live = live
        self.windows = windows
        self.keyMainModel = keyMainModel
        super.init()
        touchBar.delegate = self
        touchBar.defaultItemIdentifiers = []
    }

    /// Starts following key-window and state changes.
    func start() {
        Self.shared = self
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowObservers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.observeKeyWindow()
                        self?.scheduleRefresh()
                    }
                }
            )
        }
        // Likes, reskeets and follows land in the store; mutes and blocks
        // in the moderation stores.
        storeObserver = Publishers.Merge3(
            store.objectWillChange,
            MuteFilterStore.shared.objectWillChange,
            ServerModerationStore.shared.objectWillChange
        )
        .sink { [weak self] _ in
            self?.scheduleRefresh()
        }
        // Logging in or out shows or hides every button.
        authObserver = live.$isAuthenticated
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.scheduleRefresh()
            }
        observeKeyWindow()
        refresh()
    }

    // MARK: - Context

    private func observeKeyWindow() {
        if let composer = windows.activeComposeController {
            // Text and attachments decide whether Skeet is enabled.
            contextObserver = composer.objectWillChange.sink { [weak self] _ in
                self?.scheduleRefresh()
            }
        } else if let model = keyMainModel() {
            // Navigation decides whether a skeet's detail page is showing.
            contextObserver = model.objectWillChange.sink { [weak self] _ in
                self?.scheduleRefresh()
            }
        } else {
            contextObserver = nil
        }
    }

    /// `objectWillChange` fires before the change; read state on the next pass
    /// and coalesce bursts (timeline updates touch the store often).
    private func scheduleRefresh() {
        guard !isRefreshScheduled else { return }
        isRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.isRefreshScheduled = false
                self?.refresh()
            }
        }
    }

    private var currentContext: Context {
        guard live.isAuthenticated else { return .loggedOut }
        if windows.activeComposeController != nil { return .composer }
        if detailSkeet != nil { return .skeetDetail }
        if profileAccount != nil { return .profile }
        return .general
    }

    /// The skeet on the key main window's detail page, with fresh state.
    /// Screens stack in the model; the About page and follower lists cover it.
    private var detailSkeet: Skeet? {
        guard let model = keyMainModel(),
              model.selectedAboutAccount == nil,
              model.selectedProfileConnections == nil,
              let selected = model.selectedSkeet else { return nil }
        return store.skeet(withID: selected.id) ?? selected
    }

    /// The account whose page the key main window shows, with fresh state:
    /// an opened profile, or your own Profile panel.
    private var profileAccount: Account? {
        guard let model = keyMainModel(),
              model.selectedAboutAccount == nil,
              model.selectedProfileConnections == nil,
              model.selectedSkeet == nil else { return nil }
        if let profile = model.selectedProfile {
            return store.profileAccount(for: profile.handle) ?? profile
        }
        guard model.selectedListName == nil, model.selectedPanel == .profile else {
            return nil
        }
        return store.currentAccount
    }

    private func isOwnAccount(_ account: Account) -> Bool {
        account.id == store.currentAccount.id
            || account.handle.lowercased() == store.currentAccount.handle.lowercased()
    }

    /// Mute and block follow the app's moderation setting, like the
    /// profile's ••• menu.
    private func moderation(for account: Account, model: AppModel) -> AuthorModerationActions {
        AuthorModerationActions(
            author: account,
            moderationMode: UserDefaults.standard.string(forKey: DefaultsKey.moderationMode)
                ?? "server",
            live: live,
            model: model
        )
    }

    private func detailAuthor(of skeet: Skeet) -> Account {
        store.profileAccount(for: skeet.author.handle) ?? skeet.author
    }

    private func isOwnSkeet(_ skeet: Skeet) -> Bool {
        isOwnAccount(skeet.author)
    }

    private func identifiers(for context: Context) -> [NSTouchBarItem.Identifier] {
        switch context {
        case .loggedOut:
            return []
        case .general:
            return [.sunsetNewSkeet]
        case .composer:
            return [.sunsetSendSkeet, .fixedSpaceSmall, .sunsetSaveDraft]
        case .skeetDetail:
            var items: [NSTouchBarItem.Identifier] = [
                .sunsetNewSkeet, .fixedSpaceLarge,
                .sunsetReply, .sunsetReskeet, .sunsetQuote, .sunsetLike,
            ]
            if let skeet = detailSkeet, !isOwnSkeet(skeet) {
                items.append(.sunsetFollow)
            }
            return items
        case .profile:
            guard let account = profileAccount, !isOwnAccount(account) else {
                return [.sunsetNewSkeet, .fixedSpaceLarge, .sunsetAccountDetails]
            }
            return [
                .sunsetNewSkeet, .fixedSpaceLarge,
                .sunsetProfileFollow, .sunsetMessage, .sunsetMute, .sunsetBlock,
                .sunsetAccountDetails,
            ]
        }
    }

    private func refresh() {
        let newContext = currentContext
        let newIdentifiers = identifiers(for: newContext)
        context = newContext
        if touchBar.defaultItemIdentifiers != newIdentifiers {
            touchBar.defaultItemIdentifiers = newIdentifiers
        }
        updateButtons()
    }

    /// Updates titles, symbols, colors and enabled state in place, so a like
    /// or follow doesn't rebuild the bar.
    private func updateButtons() {
        let canSend = windows.canSendActiveCompose
        if let send = buttons[.sunsetSendSkeet] {
            send.isEnabled = canSend
        }
        let canSaveDraft = windows.canSaveActiveComposeDraft
        if let saveDraft = buttons[.sunsetSaveDraft] {
            saveDraft.isEnabled = canSaveDraft
        }
        for item in composerItems.allObjects {
            switch item.identifier {
            case .sunsetSendSkeet: item.isEnabled = canSend
            case .sunsetSaveDraft: item.isEnabled = canSaveDraft
            default: break
            }
        }

        if context == .profile, let account = profileAccount, let model = keyMainModel() {
            updateProfileButtons(for: account, model: model)
            return
        }

        guard context == .skeetDetail, let skeet = detailSkeet else { return }

        if let reply = buttons[.sunsetReply] {
            reply.isEnabled = !skeet.replyDisabled
        }
        if let reskeet = buttons[.sunsetReskeet] {
            reskeet.title = skeet.isReskeeted ? "Reskeeted" : "Reskeet"
            reskeet.bezelColor = skeet.isReskeeted ? NSColor(Theme.reskeetColor) : nil
        }
        if let like = buttons[.sunsetLike] {
            like.title = skeet.isLiked ? "Liked" : "Like"
            like.image = symbol(skeet.isLiked ? "heart.fill" : "heart", label: "Like")
            like.bezelColor = skeet.isLiked ? NSColor(Theme.likeColor) : nil
        }
        if let follow = buttons[.sunsetFollow] {
            styleFollow(follow, isFollowing: detailAuthor(of: skeet).isFollowing)
        }
    }

    private func updateProfileButtons(for account: Account, model: AppModel) {
        if let follow = buttons[.sunsetProfileFollow] {
            // On an account page the button says what it will do.
            styleFollow(follow, isFollowing: account.isFollowing, followingTitle: "Unfollow")
        }
        let moderation = moderation(for: account, model: model)
        if let mute = buttons[.sunsetMute] {
            let muted = moderation.isMutedInSelectedMode
            mute.title = muted ? "Unmute" : "Mute"
            mute.image = symbol(muted ? "speaker.wave.2" : "speaker.slash", label: mute.title)
        }
        if let block = buttons[.sunsetBlock] {
            let blocked = moderation.isBlocked
            block.title = blocked ? "Unblock" : "Block"
            block.image = symbol(blocked ? "hand.raised.slash" : "hand.raised", label: block.title)
        }
    }

    private func styleFollow(
        _ item: NSButtonTouchBarItem,
        isFollowing: Bool,
        followingTitle: String = "Following"
    ) {
        item.title = isFollowing ? followingTitle : "Follow"
        let followingSymbol = followingTitle == "Unfollow"
            ? "person.crop.circle.badge.minus"
            : "person.crop.circle.badge.checkmark"
        item.image = symbol(
            isFollowing ? followingSymbol : "person.crop.circle.badge.plus",
            label: item.title
        )
        item.bezelColor = isFollowing ? nil : NSColor(Theme.accent)
    }

    // MARK: - NSTouchBarDelegate

    func touchBar(
        _ touchBar: NSTouchBar,
        makeItemForIdentifier identifier: NSTouchBarItem.Identifier
    ) -> NSTouchBarItem? {
        guard let item = makeButton(identifier) else { return nil }
        buttons[identifier] = item
        // The new item may be for a skeet that is already liked, etc.
        scheduleRefresh()
        return item
    }

    // MARK: - Composer

    /// Identifiers the composer's text view adds after its own text items.
    static let composerIdentifiers: [NSTouchBarItem.Identifier] = [
        .fixedSpaceSmall, .sunsetSendSkeet, .sunsetSaveDraft,
    ]

    /// A fresh item for a composer text view's bar.
    func makeComposerItem(_ identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        guard identifier != .fixedSpaceSmall,
              Self.composerIdentifiers.contains(identifier),
              let item = makeButton(identifier) else { return nil }
        composerItems.add(item)
        scheduleRefresh()
        return item
    }

    private func makeButton(_ identifier: NSTouchBarItem.Identifier) -> NSButtonTouchBarItem? {
        let item: NSButtonTouchBarItem
        switch identifier {
        case .sunsetNewSkeet:
            item = button(identifier, "New Skeet", "square.and.pencil", #selector(newSkeet))
            item.bezelColor = NSColor(Theme.accent)
        case .sunsetSendSkeet:
            item = button(identifier, "Skeet", "paperplane.fill", #selector(sendSkeet))
            item.bezelColor = NSColor(Theme.accent)
            // Keep Send visible when the text view's own items crowd the bar.
            item.visibilityPriority = .high
        case .sunsetSaveDraft:
            item = button(identifier, "Save as Draft", "tray.and.arrow.down", #selector(saveDraft))
        case .sunsetReply:
            item = button(identifier, "Reply", "bubble.left", #selector(reply))
        case .sunsetReskeet:
            item = button(identifier, "Reskeet", "arrow.2.squarepath", #selector(toggleReskeet))
        case .sunsetQuote:
            item = button(identifier, "Quote", "quote.bubble", #selector(quote))
        case .sunsetLike:
            item = button(identifier, "Like", "heart", #selector(toggleLike))
        case .sunsetFollow:
            item = button(identifier, "Follow", "person.crop.circle.badge.plus", #selector(toggleFollow))
            // First to drop if the bar runs out of room.
            item.visibilityPriority = .low
        case .sunsetProfileFollow:
            item = button(identifier, "Follow", "person.crop.circle.badge.plus", #selector(toggleProfileFollow))
        case .sunsetMessage:
            item = button(identifier, "Message", "envelope", #selector(message))
        case .sunsetMute:
            item = button(identifier, "Mute", "speaker.slash", #selector(toggleMute))
        case .sunsetBlock:
            item = button(identifier, "Block", "hand.raised", #selector(toggleBlock))
        case .sunsetAccountDetails:
            item = button(identifier, "View Details", "info.circle", #selector(viewAccountDetails))
        default:
            return nil
        }
        return item
    }

    private func button(
        _ identifier: NSTouchBarItem.Identifier,
        _ title: String,
        _ symbolName: String,
        _ action: Selector
    ) -> NSButtonTouchBarItem {
        let item = NSButtonTouchBarItem(
            identifier: identifier,
            title: title,
            image: symbol(symbolName, label: title),
            target: self,
            action: action
        )
        item.customizationLabel = title
        return item
    }

    private func symbol(_ name: String, label: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage()
    }

    // MARK: - Actions

    @objc private func newSkeet() {
        guard live.isAuthenticated else { return }
        windows.openCompose()
    }

    @objc private func sendSkeet() {
        guard live.isAuthenticated else { return }
        windows.sendActiveComposeIfPossible()
    }

    @objc private func saveDraft() {
        windows.saveActiveComposeAsDraft()
    }

    @objc private func reply() {
        guard let skeet = detailSkeet else { return }
        windows.openCompose(replyTo: skeet)
    }

    @objc private func quote() {
        guard let skeet = detailSkeet else { return }
        windows.openCompose(quote: skeet)
    }

    /// Same as the Reskeet button in a skeet's action row.
    @objc private func toggleReskeet() {
        guard let skeet = detailSkeet, let model = keyMainModel() else { return }
        store.toggleReskeet(skeet)
        if live.isConnected {
            Task { await live.toggleReskeet(skeet, model: model) }
        }
    }

    /// Same as the Like button in a skeet's action row.
    @objc private func toggleLike() {
        guard let skeet = detailSkeet, let model = keyMainModel() else { return }
        let liked = !skeet.isLiked
        store.setLike(
            skeetID: skeet.id,
            isLiked: liked,
            likeCount: max(0, skeet.likeCount + (liked ? 1 : -1))
        )
        if live.isConnected {
            Task { await live.setLike(skeet, liked: liked, model: model) }
        }
    }

    @objc private func toggleFollow() {
        guard let skeet = detailSkeet, !isOwnSkeet(skeet), let model = keyMainModel() else {
            return
        }
        let author = detailAuthor(of: skeet)
        Task { await live.toggleFollow(author, model: model) }
    }

    // MARK: - Account page actions

    @objc private func toggleProfileFollow() {
        guard let account = profileAccount, !isOwnAccount(account),
              let model = keyMainModel() else { return }
        Task { await live.toggleFollow(account, model: model) }
    }

    @objc private func message() {
        guard let account = profileAccount, !isOwnAccount(account) else { return }
        windows.openChat(with: account)
    }

    @objc private func toggleMute() {
        guard let account = profileAccount, !isOwnAccount(account),
              let model = keyMainModel() else { return }
        moderation(for: account, model: model).toggleMute()
    }

    /// Unblocking is immediate. Blocking asks first, since a Touch Bar
    /// button is easy to brush by accident.
    @objc private func toggleBlock() {
        guard let account = profileAccount, !isOwnAccount(account),
              let model = keyMainModel() else { return }
        let actions = moderation(for: account, model: model)
        guard !actions.isBlocked else {
            actions.toggleBlock()
            return
        }

        let alert = NSAlert()
        alert.messageText = "Block @\(account.handle)?"
        alert.informativeText = "They won’t be able to see your skeets or interact with you, and you won’t see theirs."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Block")
        alert.addButton(withTitle: "Cancel")
        let confirm: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            // The page may have changed while the alert was up.
            guard self.profileAccount?.handle == account.handle else { return }
            self.moderation(for: account, model: model).toggleBlock()
        }
        if let window = NSApp.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: confirm)
        } else {
            confirm(alert.runModal())
        }
    }

    @objc private func viewAccountDetails() {
        guard let account = profileAccount, let model = keyMainModel() else { return }
        model.openAboutAccount(account)
    }
}
