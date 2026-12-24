import AppKit
import SwiftUI

enum Appearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    static let userDefaultsKey = "Sunset.appearance"

    static var saved: Appearance {
        let raw = UserDefaults.standard.string(forKey: userDefaultsKey)
        return Appearance(rawValue: raw ?? "") ?? .system
    }
}

/// Describes where navigation is going so data can load during the transition.
/// The destination then shows cached or fresh data instead of starting a request.
enum NavigationTarget {
    case panel(Panel)
    case skeet(Skeet)
    case profile(Account, ProfileTab)
    case list(String)
    case search(String)
    case profileConnections(Account, ProfileConnectionsTab)
}

private struct NavigationSnapshot {
    let selectedPanel: Panel
    let selectedSkeet: Skeet?
    let selectedProfile: Account?
    let selectedListName: String?
    let selectedProfileConnections: ProfileConnectionsSelection?
    let selectedAboutAccount: Account?
    let selectedProfileTab: ProfileTab
}

enum DetailTransition {
    case push
    case pop
    case fade

    var transition: AnyTransition {
        switch self {
        case .push:
            return .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            )
        case .pop:
            return .asymmetric(
                insertion: .move(edge: .leading).combined(with: .opacity),
                removal: .move(edge: .trailing).combined(with: .opacity)
            )
        case .fade:
            return .opacity
        }
    }
}

/// Sidebar drag state lives in its own object so a drag doesn't invalidate
/// every view watching AppModel.
final class SidebarLayoutState: ObservableObject {
    @Published var sidebarWidth: CGFloat = Theme.sidebarDefaultWidth
    @Published var isCompact = false
    @Published var isDraggingDivider = false
    @Published var dragStartWidth: CGFloat = Theme.sidebarDefaultWidth

    /// Where a drag switches between the icon rail and the full sidebar:
    /// halfway between the two widths, the same point both ways.
    private static var switchPoint: CGFloat {
        (Theme.sidebarCompactWidth + Theme.sidebarMinExpandedWidth) / 2
    }

    /// Distance the pointer must pass the switch point by, so a pointer
    /// resting on it doesn't flicker between the two.
    private static let switchSlack: CGFloat = 4

    /// Follows the pointer for the whole drag. `proposed` is where the pointer
    /// puts the divider. Past the switch point the sidebar becomes the icon
    /// rail, and back over it the full sidebar, without letting go. The full
    /// sidebar follows the pointer between its minimum and maximum widths.
    func setSidebarWidth(_ proposed: CGFloat, maxWidth: CGFloat) {
        let maximum = max(Theme.sidebarCompactWidth, maxWidth)
        let minimumExpanded = min(
            max(Theme.sidebarMinExpandedWidth, Theme.sidebarCompactWidth),
            maximum
        )

        let compact = isCompact
            ? proposed < Self.switchPoint + Self.switchSlack
            : proposed < Self.switchPoint - Self.switchSlack
        let width = compact
            ? Theme.sidebarCompactWidth
            : min(max(proposed, minimumExpanded), maximum)

        if compact != isCompact {
            withAnimation(.easeOut(duration: 0.14)) {
                isCompact = compact
                sidebarWidth = width
            }
        } else if width != sidebarWidth {
            sidebarWidth = width
        }
    }

    /// The width already matches the pointer, so releasing only keeps it in
    /// range.
    func snapSidebarWidth(maxWidth: CGFloat) {
        clampSidebarWidth(maxWidth: maxWidth)
    }

    func clampSidebarWidth(maxWidth: CGFloat) {
        let maximum = max(Theme.sidebarCompactWidth, maxWidth)
        let minimumExpanded = min(
            max(Theme.sidebarMinExpandedWidth, Theme.sidebarCompactWidth),
            maximum
        )
        if sidebarWidth <= Theme.sidebarCompactWidth {
            sidebarWidth = Theme.sidebarCompactWidth
            isCompact = true
        } else {
            sidebarWidth = min(max(sidebarWidth, minimumExpanded), maximum)
            isCompact = false
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    weak var window: NSWindow?

    let navigationGate = NavigationLoadGate()
    let persistsNavigation: Bool
    let scrollScope: String

    @Published var selectedPanel: Panel {
        didSet {
            if persistsNavigation {
                NavigationStateStore.save(panel: selectedPanel)
            }
            updateWindowTitle()
        }
    }
    @Published var homeTimelineTab: HomeTimelineTab {
        didSet {
            if persistsNavigation {
                NavigationStateStore.save(homeTimelineTab: homeTimelineTab)
            }
            if oldValue != homeTimelineTab {
                navigationGate.beginNavigation()
                startPrefetch(.panel(.home))
            }
        }
    }

    var homeFeed: HomeFeed {
        get { homeTimelineTab.defaultFeed ?? .forYou }
        set { homeTimelineTab = newValue == .following ? .following : .forYou }
    }
    @Published var selectedSkeet: Skeet? {
        didSet { updateWindowTitle() }
    }
    @Published var selectedProfile: Account? {
        didSet { updateWindowTitle() }
    }
    @Published var selectedListName: String? {
        didSet { updateWindowTitle() }
    }
    @Published var selectedProfileConnections: ProfileConnectionsSelection? {
        didSet { updateWindowTitle() }
    }
    @Published var selectedAboutAccount: Account? {
        didSet { updateWindowTitle() }
    }
    @Published var selectedProfileTab: ProfileTab {
        didSet {
            if persistsNavigation {
                NavigationStateStore.save(profileTab: selectedProfileTab)
            }
            if oldValue != selectedProfileTab {
                navigationGate.beginNavigation()
                if let profile = selectedProfile {
                    startPrefetch(.profile(profile, selectedProfileTab))
                }
            }
        }
    }
    @Published var notificationFilter: NotificationFilter {
        didSet {
            if persistsNavigation {
                NavigationStateStore.save(notificationFilter: notificationFilter)
            }
            if oldValue != notificationFilter {
                navigationGate.beginNavigation()
                startPrefetch(.panel(.notifications))
            }
        }
    }
    @Published var exploreQuery: String {
        didSet {
            if persistsNavigation {
                NavigationStateStore.save(exploreQuery: exploreQuery)
            }
            if oldValue != exploreQuery {
                navigationGate.beginNavigation()
            }
        }
    }

    @Published var detailTransition: DetailTransition = .fade

    let sidebarLayout = SidebarLayoutState()

    /// Set by the app delegate. Settings is a real window, so the model asks
    /// the window coordinator to open it.
    var openSettingsAction: (() -> Void)?

    /// Set by the app delegate. Navigation starts this right away so the bridge
    /// request runs alongside the transition.
    var prefetchAction: (@MainActor (NavigationTarget) async -> Void)?
    private var prefetchTask: Task<Void, Never>?

    @Published var appearance: Appearance = Appearance.saved {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: Appearance.userDefaultsKey)
            applyAppearance()
        }
    }

    @Published var themeColor: ThemeColor = ThemeColorStore.shared.selected {
        didSet { ThemeColorStore.shared.selected = themeColor }
    }

    @Published var skeetLinkDomain: String = SkeetLinkSettings.normalizedDomain(
        UserDefaults.standard.string(
            forKey: SkeetLinkSettings.userDefaultsKey
        ) ?? SkeetLinkSettings.defaultDomain
    ) {
        didSet {
            UserDefaults.standard.set(
                skeetLinkDomain,
                forKey: SkeetLinkSettings.userDefaultsKey
            )
        }
    }

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let actionTitle: String?
        let action: (() -> Void)?

        init(text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
            self.text = text
            self.actionTitle = actionTitle
            self.action = action
        }

        static func == (lhs: Toast, rhs: Toast) -> Bool {
            lhs.id == rhs.id
        }
    }

    @Published var toast: Toast?
    let pullToRefresh = PullToRefreshState()
    var pullToRefreshProgress: CGFloat { pullToRefresh.progress }
    var isPullRefreshing: Bool { pullToRefresh.isRefreshing }
    var isPullToRefreshReady: Bool { pullToRefresh.isReady }
    @Published private(set) var showNewSkeetsRequestID: UUID?

    /// Briefly offered after new skeets are shown, so the reader can jump
    /// back to where they were.
    struct UndoRefreshOffer: Equatable {
        let id = UUID()
        let tab: HomeTimelineTab
        let skeetID: String
    }

    static let undoRefreshDuration: Duration = .seconds(5)
    @Published private(set) var undoRefreshOffer: UndoRefreshOffer?
    /// Set when the reader taps "Undo refresh"; the timeline scrolls to it.
    @Published private(set) var undoRefreshRequest: UndoRefreshOffer?
    private var undoRefreshExpiry: Task<Void, Never>?
    @Published private(set) var canGoForward = false
    private var forwardNavigation: [NavigationSnapshot] = []

    init(persistsNavigation: Bool = true) {
        self.persistsNavigation = persistsNavigation
        self.scrollScope = persistsNavigation
            ? "main"
            : "window-\(UUID().uuidString)"

        if persistsNavigation {
            // Treat a saved More panel as Home instead of restoring an empty
            // detail pane.
            let savedPanel = NavigationStateStore.panel
            selectedPanel = savedPanel == .more ? .home : savedPanel ?? .home
            homeTimelineTab = NavigationStateStore.homeTimelineTab
            selectedProfileTab = NavigationStateStore.profileTab ?? .skeets
            notificationFilter = NavigationStateStore.notificationFilter ?? .all
            exploreQuery = NavigationStateStore.exploreQuery
        } else {
            selectedPanel = .home
            homeTimelineTab = .forYou
            selectedProfileTab = .skeets
            notificationFilter = .all
            exploreQuery = ""
        }

        applyAppearance()
    }

    var hasDetail: Bool {
        selectedSkeet != nil
            || selectedProfile != nil
            || selectedListName != nil
            || selectedProfileConnections != nil
            || selectedAboutAccount != nil
    }

    /// The screen Back returns to. A skeet opened from a profile or list keeps
    /// that context so the cached timeline can be reused.
    private var backTarget: NavigationTarget {
        if selectedProfileConnections != nil {
            if let profile = selectedProfile {
                return .profile(profile, selectedProfileTab)
            }
            if selectedPanel == .profile {
                return .panel(.profile)
            }
            return .panel(selectedPanel)
        }
        if selectedSkeet != nil {
            if let list = selectedListName {
                return .list(list)
            }
            if let profile = selectedProfile {
                return .profile(profile, selectedProfileTab)
            }
        }
        return .panel(selectedPanel)
    }

    private var navigationSnapshot: NavigationSnapshot {
        NavigationSnapshot(
            selectedPanel: selectedPanel,
            selectedSkeet: selectedSkeet,
            selectedProfile: selectedProfile,
            selectedListName: selectedListName,
            selectedProfileConnections: selectedProfileConnections,
            selectedAboutAccount: selectedAboutAccount,
            selectedProfileTab: selectedProfileTab
        )
    }

    /// Closes pages that belong to the previous account (a post, profile,
    /// list, or connections page) and forgets its history, and invalidates
    /// loads started for it.
    func resetForAccountChange() {
        navigationGate.beginNavigation()
        selectedAboutAccount = nil
        selectedProfileConnections = nil
        selectedSkeet = nil
        selectedProfile = nil
        selectedListName = nil
        clearForwardNavigation()
        updateWindowTitle()
    }

    private func clearForwardNavigation() {
        guard !forwardNavigation.isEmpty else { return }
        forwardNavigation.removeAll()
        canGoForward = false
    }

    private func prefetchTarget(for snapshot: NavigationSnapshot) -> NavigationTarget {
        if let account = snapshot.selectedAboutAccount {
            return .profile(account, snapshot.selectedProfileTab)
        }
        if let selection = snapshot.selectedProfileConnections {
            return .profileConnections(selection.account, selection.tab)
        }
        if let skeet = snapshot.selectedSkeet {
            return .skeet(skeet)
        }
        if let profile = snapshot.selectedProfile {
            return .profile(profile, snapshot.selectedProfileTab)
        }
        if let list = snapshot.selectedListName {
            return .list(list)
        }
        return .panel(snapshot.selectedPanel)
    }

    private func restore(_ snapshot: NavigationSnapshot) {
        selectedPanel = snapshot.selectedPanel
        selectedProfileTab = snapshot.selectedProfileTab
        selectedSkeet = snapshot.selectedSkeet
        selectedProfile = snapshot.selectedProfile
        selectedListName = snapshot.selectedListName
        selectedProfileConnections = snapshot.selectedProfileConnections
        selectedAboutAccount = snapshot.selectedAboutAccount
        updateWindowTitle()
    }

    func updatePullToRefresh(progress: CGFloat, ready: Bool) {
        pullToRefresh.update(progress: progress, ready: ready)
    }

    func cancelPullToRefresh() {
        pullToRefresh.cancel()
    }

    func beginPullToRefresh() -> Bool {
        pullToRefresh.begin()
    }

    func requestShowNewSkeets() {
        showNewSkeetsRequestID = UUID()
    }

    func offerUndoRefresh(tab: HomeTimelineTab, skeetID: String) {
        let offer = UndoRefreshOffer(tab: tab, skeetID: skeetID)
        undoRefreshOffer = offer
        undoRefreshExpiry?.cancel()
        undoRefreshExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.undoRefreshDuration)
            guard !Task.isCancelled, self?.undoRefreshOffer == offer else { return }
            self?.dismissUndoRefresh()
        }
    }

    func undoRefresh() {
        guard let offer = undoRefreshOffer else { return }
        undoRefreshRequest = offer
        dismissUndoRefresh()
    }

    func dismissUndoRefresh() {
        undoRefreshExpiry?.cancel()
        undoRefreshExpiry = nil
        undoRefreshOffer = nil
    }

    /// Settings like the copied-link domain are app-wide. Windows read the
    /// latest values when they become key so links copy the same way.
    func refreshSharedSettings() {
        let domain = SkeetLinkSettings.normalizedDomain(
            UserDefaults.standard.string(
                forKey: SkeetLinkSettings.userDefaultsKey
            ) ?? SkeetLinkSettings.defaultDomain
        )
        if skeetLinkDomain != domain {
            skeetLinkDomain = domain
        }

        if appearance != Appearance.saved {
            appearance = Appearance.saved
        }

        let theme = ThemeColorStore.shared.selected
        if themeColor != theme {
            themeColor = theme
        }
    }

    func selectPanel(_ panel: Panel) {
        if panel == .more {
            openSettingsAction?()
            return
        }
        // Clicking the active tab should not reset the feed or start another load.
        // It should still close a detail view, and Profile should return to its Skeets tab.
        let resetsProfileTab = panel == .profile && selectedProfileTab != .skeets
        guard panel != selectedPanel || hasDetail || resetsProfileTab else { return }
        clearForwardNavigation()
        navigationGate.beginNavigation()
        startPrefetch(.panel(panel))
        commitNavigation(.fade) {
            self.selectedPanel = panel
            self.selectedSkeet = nil
            self.selectedProfile = nil
            self.selectedListName = nil
            self.selectedProfileConnections = nil
            self.selectedAboutAccount = nil
            self.selectedProfileTab = .skeets
            self.updateWindowTitle()
        }
    }

    /// Cancels the last prefetch before starting a new one. Quick sidebar
    /// clicks then only fetch the screen the user stopped on.
    private func startPrefetch(_ target: NavigationTarget) {
        prefetchTask?.cancel()
        guard let action = prefetchAction else { return }
        prefetchTask = Task { @MainActor in
            await action(target)
        }
    }

    /// SwiftUI picks a pushed screen's transition from its last render. Publish
    /// the direction and let it commit before changing the destination.
    private func commitNavigation(
        _ transition: DetailTransition,
        _ update: @escaping @MainActor () -> Void
    ) {
        detailTransition = transition
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1))
            update()
        }
    }

    func openSkeet(_ skeet: Skeet) {
        clearForwardNavigation()
        navigationGate.beginNavigation()
        startPrefetch(.skeet(skeet))
        commitNavigation(.push) {
            self.selectedSkeet = skeet
            self.selectedProfileConnections = nil
            self.selectedAboutAccount = nil
            // Keep the profile or list that held this skeet so Back returns
            // there instead of rebuilding the panel.
            self.updateWindowTitle()
        }
    }

    func openQuotedSkeet(_ quoted: QuotedSkeet, cached: Skeet?, account: Account? = nil) {
        if let cached {
            openSkeet(cached)
        } else if let placeholder = quoted.placeholderSkeet(account: account) {
            openSkeet(placeholder)
        }
    }

    func openProfile(handle: String) {
        let normalized = handle.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }

        if let existing = AppStore.shared.profileAccount(for: normalized)
            ?? AppStore.shared.accounts.first(where: {
                $0.handle.caseInsensitiveCompare(normalized) == .orderedSame
            }) {
            openProfile(existing)
            return
        }

        openProfile(
            Account(
                id: normalized.lowercased(),
                name: normalized,
                handle: normalized
            )
        )
    }

    func openProfile(_ account: Account) {
        clearForwardNavigation()
        navigationGate.beginNavigation()
        startPrefetch(.profile(account, .skeets))
        commitNavigation(.push) {
            self.selectedProfile = account
            self.selectedSkeet = nil
            self.selectedListName = nil
            self.selectedProfileConnections = nil
            self.selectedAboutAccount = nil
            self.selectedProfileTab = .skeets
            self.updateWindowTitle()
        }
    }

    func openProfileConnections(_ account: Account, tab: ProfileConnectionsTab) {
        clearForwardNavigation()
        navigationGate.beginNavigation()
        startPrefetch(.profileConnections(account, tab))
        commitNavigation(.push) {
            self.selectedProfileConnections = ProfileConnectionsSelection(
                account: account,
                tab: tab
            )
            self.selectedSkeet = nil
            self.selectedAboutAccount = nil
            self.updateWindowTitle()
        }
    }

    func openAboutAccount(_ account: Account) {
        clearForwardNavigation()
        navigationGate.beginNavigation()
        commitNavigation(.push) {
            self.selectedAboutAccount = account
            self.selectedSkeet = nil
            self.selectedProfile = nil
            self.selectedListName = nil
            self.selectedProfileConnections = nil
            self.updateWindowTitle()
        }
    }

    func openList(_ list: SunsetList) {
        clearForwardNavigation()
        navigationGate.beginNavigation()
        startPrefetch(.list(list.name))
        commitNavigation(.push) {
            self.selectedListName = list.name
            self.selectedSkeet = nil
            self.selectedProfile = nil
            self.selectedProfileConnections = nil
            self.selectedAboutAccount = nil
            self.updateWindowTitle()
        }
    }

    func openSearch(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        clearForwardNavigation()
        navigationGate.beginNavigation()
        startPrefetch(.search(trimmed))
        commitNavigation(.fade) {
            self.selectedPanel = .explore
            self.selectedSkeet = nil
            self.selectedProfile = nil
            self.selectedListName = nil
            self.selectedProfileConnections = nil
            self.selectedAboutAccount = nil
            self.selectedProfileTab = .skeets
            self.exploreQuery = trimmed
            self.updateWindowTitle()
        }
    }

    func skeetWasDeleted(id: String) {
        guard selectedSkeet?.id == id else { return }
        clearForwardNavigation()
        navigationGate.beginNavigation()
        startPrefetch(backTarget)
        commitNavigation(.pop) {
            guard self.selectedSkeet?.id == id else { return }
            self.selectedSkeet = nil
            self.updateWindowTitle()
        }
    }

    func skeetWasUpdated(oldID: String, skeet: Skeet) {
        guard selectedSkeet?.id == oldID else { return }
        selectedSkeet = skeet
        updateWindowTitle()
    }

    func goBack() {
        guard hasDetail else { return }
        forwardNavigation.append(navigationSnapshot)
        canGoForward = true
        navigationGate.beginNavigation()
        startPrefetch(backTarget)
        commitNavigation(.pop) {
            guard self.hasDetail else { return }
            if self.selectedAboutAccount != nil {
                self.selectedAboutAccount = nil
            } else if self.selectedProfileConnections != nil {
                self.selectedProfileConnections = nil
            } else if self.selectedSkeet != nil {
                self.selectedSkeet = nil
            } else if self.selectedProfile != nil {
                self.selectedProfile = nil
            } else if self.selectedListName != nil {
                self.selectedListName = nil
            }
            self.updateWindowTitle()
        }
    }

    func goForward() {
        guard let snapshot = forwardNavigation.popLast() else { return }
        canGoForward = !forwardNavigation.isEmpty
        navigationGate.beginNavigation()
        startPrefetch(prefetchTarget(for: snapshot))
        commitNavigation(.push) {
            self.restore(snapshot)
        }
    }

    var windowTitle: String {
        if let account = selectedAboutAccount {
            return "About @\(account.handle)"
        }
        if let selection = selectedProfileConnections {
            return selection.tab.title
        }
        if selectedSkeet != nil {
            return "Skeet"
        }
        if let profile = selectedProfile {
            return profile.name
        }
        if let list = selectedListName {
            return list
        }
        return selectedPanel.title
    }

    func updateWindowTitle() {
        window?.title = windowTitle
    }

    func applyAppearance() {
        switch appearance {
        case .system:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func showToast(_ text: String, duration: TimeInterval = 2) {
        showToast(Toast(text: text), duration: duration)
    }

    func showToast(_ toast: Toast, duration: TimeInterval = 2) {
        self.toast = toast
        let toastID = toast.id
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(max(duration, 0.5) * 1_000_000_000)
            )
            if self.toast?.id == toastID {
                withAnimation(.easeOut(duration: 0.2)) {
                    self.toast = nil
                }
            }
        }
    }
}
