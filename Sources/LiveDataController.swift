import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct FeedPagination: Equatable {
    var nextCursor: String?
    var isLoadingMore = false

    var canLoadMore: Bool {
        nextCursor != nil
    }
}

/// A skeet opens with the first screenful of replies. "Load more" fetches
/// the next batch on demand.
private let detailReplyBatchSize = 10

/// Matches DETAIL_ANCESTOR_LIMIT in bridge.py. The thread view walks the
/// same maximum number of parent links.
let detailAncestorLimit = 1000

private enum ScheduledMediaError: LocalizedError {
    case missingMedia

    var errorDescription: String? {
        "Some media for this scheduled Skeet is no longer available."
    }
}

/// The bridge returns non-`Sendable` Foundation containers (`[String: Any]`).
/// The box is read in one detached task, so crossing the actor boundary is safe.
private final class BridgeResultBox: @unchecked Sendable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }
}

@MainActor
final class LiveDataController: ObservableObject {
    enum Status: Equatable {
        case disconnected
        case starting
        case connected
        case error(String)
    }

    @Published private(set) var status: Status = .disconnected
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingBookmarks = false
    @Published private(set) var isLoadingNotifications = false
    @Published private(set) var isLoadingLists = false
    @Published private(set) var isLoadingMessages = false
    @Published private(set) var isLoadingSearch = false
    @Published private(set) var loadingSavedSearchIDs: Set<UUID> = []
    @Published private(set) var isLoadingTrends = false
    @Published private(set) var trends: [ExploreTrend] = []
    @Published private(set) var trendsError: String? = nil
    @Published private(set) var isLoadingConversation = false
    /// Canonical URIs of skeets whose detail is loading in the foreground.
    /// Per skeet, so a slow load of one post never shows a spinner on another.
    @Published private(set) var loadingDetailIDs: Set<String> = []
    /// Blocked thread nodes for each opened detail. The IDs come straight from
    /// Bluesky, so a saved copy cannot move the label to another skeet.
    @Published private(set) var blockedSkeetIDsByDetail: [String: Set<String>] = [:]
    /// Full parent chain returned by the thread endpoint, keyed by the opened
    /// skeet. SkeetDetailView builds its ancestor rows from this so every
    /// parent keeps its own reply_to_id link up to the root.
    @Published private(set) var detailAncestorsByID: [String: [Skeet]] = [:]
    @Published private(set) var lastError: String?
    @Published private(set) var isBootstrapping = true
    /// Launch restore failed for a transient reason and kept the saved
    /// session. The sign-in window offers to reconnect.
    @Published private(set) var canRetrySavedSession = false
    @Published private(set) var isAuthenticated = false
    @Published private(set) var authMode: AuthMode = .appPassword
    @Published private(set) var isLoggingIn = false
    @Published private(set) var loginMessage: String?
    @Published private(set) var loginError: String?
    @Published private(set) var pagination: [String: FeedPagination] = [:]
    @Published private(set) var profileConnectionsUsers: [String: [Account]] = [:]
    @Published private(set) var profileConnectionEntries: [String: [ProfileConnectionEntry]] = [:]
    @Published private(set) var profileConnectionInfo: [String: ProfileConnectionResultInfo] = [:]
    @Published private(set) var profileConnectionErrors: [String: String] = [:]
    @Published private(set) var isRefreshingUnfollowers = false
    @Published private(set) var unfollowerError: String?
    @Published private(set) var unfollowerRecords: [SkeetArchiveStore.ArchivedRelationship] = []
    @Published private(set) var followerSnapshotInfo: SkeetArchiveStore.FollowerSnapshotInfo = .empty
    @Published private(set) var accountDetails: [String: AccountDetails] = [:]
    @Published private(set) var accountDetailsErrors: [String: String] = [:]
    /// Viewer-scoped snapshots from the local archive so the profile header
    /// paints instantly, then refreshes quietly.
    @Published private(set) var profileHeaderExtras: [String: ProfileHeaderExtras] = [:]
    @Published private(set) var pendingHomeCount = 0
    @Published private(set) var pendingFollowingCount = 0

    private let bridge = PythonBridge()
    private let store: AppStore
    private let systemNotifications: SystemNotificationController?
    private weak var model: AppModel?
    private weak var windows: WindowCoordinator?
    private var allModels: () -> [AppModel] = { [] }
    private var connected = false
    private var currentOAuthDID: String?
    private var hasBootstrapped = false
    private var hasLoadedNotifications = false
    private var backgroundTask: Task<Void, Never>?
    private var lastBackgroundRefresh = Date()
    private let backgroundInterval: TimeInterval = 60
    @Published private(set) var requestsInFlight: Set<String> = []
    private var isSkeetingScheduledSkeet = false
    private var searchToken = 0
    private var activeSearchQuery = ""
    private var savedSearchTokens: [UUID: Int] = [:]
    @Published private(set) var activeSearchTab: ExploreSearchTab = .latest
    private var trendsLoaded = false
    private var pendingHomeSkeets: [Skeet] = []
    private var pendingFollowingSkeets: [Skeet] = []
    private var lastRefreshByFeed: [String: Date] = [:]
    private let refreshFreshness: TimeInterval = 20
    private var accountListStates: [AccountListSource: AccountListState] = [:]
    private var isRecoveringBridge = false
    /// Set while a signed-in user signs in to a different account, so a
    /// failed attempt can end the old session cleanly.
    private var isSwitchingAccount = false
    private var bridgeRestartDates: [Date] = []

    init(
        store: AppStore,
        systemNotifications: SystemNotificationController? = nil,
        model: AppModel? = nil
    ) {
        self.store = store
        self.systemNotifications = systemNotifications
        self.model = model
    }

    /// The focused window's model. Background refreshes and toasts use it.
    /// Views pass their own model for foreground work.
    func setActiveModel(_ model: AppModel?) {
        self.model = model
    }

    /// All open main-window models. Edits and deletes update every window
    /// that might show the skeet.
    func setModelProvider(_ provider: @escaping () -> [AppModel]) {
        allModels = provider
    }

    /// Coordinator for auxiliary windows opened from bridge actions.
    func setWindowCoordinator(_ coordinator: WindowCoordinator) {
        windows = coordinator
    }

    var isConnected: Bool {
        connected
    }

    var currentSearchQuery: String {
        activeSearchQuery
    }

    var currentSearchFeedKey: String {
        "search-\(activeSearchTab.rawValue)"
    }

    /// Validate a saved session on launch. Browser sign-in sessions live in
    /// the bridge's OAuth store; app-password sessions live in the Keychain.
    /// With neither, show the sign-in screen.
    func bootstrap() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        defer { isBootstrapping = false }

        status = .starting
        lastError = nil

        if let oauthInfo = Self.oauthAccountInfo() {
            do {
                try await startBridge()
                let result = try await bridge.request(
                    method: "oauth_restore",
                    params: ["did": oauthInfo.did, "handle": oauthInfo.handle],
                    timeout: 90
                )
                try finishOAuthLogin(
                    result: result,
                    fallbackHandle: oauthInfo.handle,
                    fallbackService: oauthInfo.service
                )
                return
            } catch {
                bridge.stop()
                connected = false
                isAuthenticated = false
                status = .disconnected
                lastError = error.localizedDescription
                if (error as? BridgeError)?.isAuthInvalid == true {
                    Self.clearOAuthAccount()
                    loginMessage = "Couldn't restore your browser sign-in. Sign in again."
                } else {
                    // Offline or the service is down. Keep the sign-in so a
                    // reconnect or the next launch can restore it.
                    canRetrySavedSession = true
                    loginMessage = "Couldn't reach your ATProto service. Your sign-in is saved; reconnect when you're online."
                }
            }
            return
        }

        guard let session = Self.loadStoredCookies(), !session.isEmpty else {
            status = .disconnected
            return
        }

        do {
            try await startBridge()
            let sessionResult = try await bridge.request(
                method: "set_cookies",
                params: ["cookies": session]
            )
            let result = try await bridge.request(method: "user")
            let account = try LiveMapper.account(fromResult: result)
            var service = Self.normalizedService(
                (sessionResult as? [String: Any])?["service"] as? String
            )
            if service == nil {
                service = SavedAccountsStore.shared.account(for: account.handle)?.service
            }
            finishLogin(account: account, cookies: session, service: service, authMode: .appPassword)
        } catch {
            bridge.stop()
            connected = false
            isAuthenticated = false
            status = .disconnected
            lastError = error.localizedDescription
            if (error as? BridgeError)?.isAuthInvalid == true {
                Self.clearStoredCookies()
                loginMessage = "Your saved ATProto session expired."
            } else {
                // Offline or the service is down. Keep the session so a
                // reconnect or the next launch can restore it.
                canRetrySavedSession = true
                loginMessage = "Couldn't reach your ATProto service. Your session is saved; reconnect when you're online."
            }
        }
    }

    /// Run the launch restore again after a transient failure (for example,
    /// the Mac was offline at launch). The saved session was kept for this.
    func retrySavedSession() async {
        guard canRetrySavedSession, !isAuthenticated, !isLoggingIn else { return }
        canRetrySavedSession = false
        hasBootstrapped = false
        isBootstrapping = true
        loginMessage = nil
        await bootstrap()
    }

    /// Keep stored service values as a PDS origin, e.g. https://example.com.
    private static func normalizedService(_ raw: String?) -> String? {
        var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), let host = url.host, !host.isEmpty else {
            return nil
        }
        var origin = "\(url.scheme ?? "https")://\(host)"
        if let port = url.port { origin += ":\(port)" }
        return origin
    }

    /// Sign in with an ATProto handle and app password, save the session, and
    /// load the home timeline. A service can target a non-Bluesky PDS directly;
    /// if omitted, the bridge discovers it from the handle's DID document.
    func login(handle: String, appPassword: String, service: String? = nil) async {
        let normalizedHandle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "@", with: "")
        let password = appPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedService = Self.normalizedService(service)

        guard !normalizedHandle.isEmpty, !password.isEmpty else {
            loginError = "Enter both your ATProto handle and app password."
            return
        }
        guard !isLoggingIn else { return }

        isLoggingIn = true
        beginAccountSwitchIfNeeded()
        loginError = nil
        loginMessage = nil
        lastError = nil
        status = .starting

        do {
            try await startBridge()
            let result = try await bridge.request(
                method: "login_with_token",
                params: [
                    "handle": normalizedHandle,
                    "password": password,
                    "service": requestedService ?? ""
                ],
                timeout: 120
            )
            let account = try LiveMapper.account(fromResult: result)
            let responseCookies = (result as? [String: Any])?["cookies"]
            let session = LiveMapper.cookies(from: responseCookies)
                ?? ["session": ""]
            let service = Self.normalizedService(
                (result as? [String: Any])?["service"] as? String
            ) ?? requestedService

            let didSavePassword = SavedAccountsStore.shared.save(
                handle: account.handle,
                name: account.name,
                did: account.id,
                avatarURL: account.avatarURL,
                appPassword: password,
                service: service
            )

            finishLogin(account: account, cookies: session, service: service)

            if !didSavePassword {
                let message = "Signed in, but macOS Keychain couldn’t save this app password. You may need to enter it again next time."
                loginMessage = message
                model?.showToast(message)
            }
        } catch {
            failLogin(error)
        }

        isLoggingIn = false
    }

    /// Browser sign-in: the PDS hosts the password page and redirects back to
    /// a loopback port. Sunset never sees the account password.
    func loginWithOAuth(handle: String, service: String? = nil, savedAccount: SavedAccount? = nil) async {
        let normalizedHandle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "@", with: "")
        guard !normalizedHandle.isEmpty else {
            loginError = "Enter your ATProto handle."
            return
        }
        guard !isLoggingIn else { return }

        let requestedService = Self.normalizedService(service)
        isLoggingIn = true
        beginAccountSwitchIfNeeded()
        loginError = nil
        loginMessage = nil
        lastError = nil
        status = .starting

        do {
            try await startBridge()

            // A remembered browser account can be restored silently. If the
            // tokens are gone, fall through to a fresh authorization.
            if let savedAccount, savedAccount.authMode == .oauth, let did = savedAccount.did {
                do {
                    let result = try await bridge.request(
                        method: "oauth_restore",
                        params: ["did": did, "handle": normalizedHandle],
                        timeout: 90
                    )
                    try finishOAuthLogin(
                        result: result,
                        fallbackHandle: normalizedHandle,
                        fallbackService: requestedService ?? savedAccount.service
                    )
                    isLoggingIn = false
                    return
                } catch {
                    loginMessage = "Your browser session expired. Opening the sign-in page again…"
                }
            }

            let result = try await bridge.request(
                method: "oauth_login",
                params: [
                    "handle": normalizedHandle,
                    "service": requestedService ?? ""
                ],
                timeout: 420
            )
            try finishOAuthLogin(
                result: result,
                fallbackHandle: normalizedHandle,
                fallbackService: requestedService
            )
        } catch {
            failLogin(error)
        }

        isLoggingIn = false
    }

    /// Store the OAuth result and finish sign-in without a session string.
    private func finishOAuthLogin(
        result: Any,
        fallbackHandle: String,
        fallbackService: String?
    ) throws {
        let account = try LiveMapper.account(fromResult: result)
        let payload = result as? [String: Any]
        let did = (payload?["did"] as? String) ?? account.id
        let handle = (payload?["handle"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (account.handle.isEmpty ? fallbackHandle : account.handle)
        let service = Self.normalizedService(payload?["service"] as? String)
            ?? fallbackService

        currentOAuthDID = did
        authMode = .oauth
        Self.clearStoredCookies()
        SavedAccountsStore.shared.save(
            handle: handle,
            name: account.name,
            did: did,
            avatarURL: account.avatarURL,
            appPassword: "",
            service: service,
            authMode: .oauth
        )

        finishLogin(account: account, cookies: [:], service: service, authMode: .oauth)
    }

    /// Relogin using a remembered account: restore its browser session or
    /// reuse its saved app password.
    func login(savedAccount: SavedAccount) async {
        if savedAccount.authMode == .oauth {
            await loginWithOAuth(
                handle: savedAccount.handle,
                service: savedAccount.service,
                savedAccount: savedAccount
            )
            return
        }
        guard let password = SavedAccountsStore.shared.appPassword(for: savedAccount.handle),
              !password.isEmpty else {
            loginError = "No saved app password for @\(savedAccount.handle)."
            return
        }
        await login(
            handle: savedAccount.handle,
            appPassword: password,
            service: savedAccount.service
        )
    }

    /// Clears a failed login attempt so the user can try again.
    func prepareLoginRetry() {
        guard !isLoggingIn else { return }
        loginError = nil
        loginMessage = nil
        lastError = nil
        if case .error = status {
            status = .disconnected
        }
    }

    /// Signing in while already signed in replaces the session. Stop the old
    /// one first: the minute loop would otherwise keep sending requests to a
    /// helper with no session, and the old helper's in-flight replies could
    /// land after the new account's data.
    private func beginAccountSwitchIfNeeded() {
        guard isAuthenticated else { return }
        isSwitchingAccount = true
        stopBackgroundTasks()
        connected = false
        // Fails the old session's pending requests now, before state is reset.
        bridge.stop()
        resetViewerState()
        for context in allModels() {
            context.resetForAccountChange()
        }
    }

    private func failLogin(_ error: Error) {
        bridge.stop()
        connected = false
        isAuthenticated = false
        status = .error(error.localizedDescription)
        lastError = error.localizedDescription
        loginError = error.localizedDescription
        if isSwitchingAccount {
            // The old session is already gone. End it fully instead of
            // leaving its timelines on screen behind the sign-in window.
            isSwitchingAccount = false
            resetViewerState()
            store.endSession()
        }
    }

    /// Drops state that belongs to the signed-in viewer: relationships,
    /// list membership, mutes and blocks, staged posts, and freshness marks.
    /// A new session must not inherit "follows you", mute, or block state, or
    /// posts staged for the previous account's Home.
    private func resetViewerState() {
        stopBackgroundTasks()
        requestsInFlight.removeAll()
        resetPagination()
        clearPendingHomeSkeets()
        lastRefreshByFeed.removeAll()
        hasLoadedNotifications = false
        searchToken += 1
        isLoadingSearch = false
        loadingSavedSearchIDs.removeAll()
        savedSearchTokens.removeAll()
        accountListStates.removeAll()
        profileConnectionsUsers.removeAll()
        profileConnectionEntries.removeAll()
        profileConnectionInfo.removeAll()
        profileConnectionErrors.removeAll()
        accountDetails.removeAll()
        accountDetailsErrors.removeAll()
        profileHeaderExtras.removeAll()
        blockedSkeetIDsByDetail.removeAll()
        detailAncestorsByID.removeAll()
        unfollowerRecords = []
        unfollowerError = nil
        followerSnapshotInfo = .empty
        ServerModerationStore.shared.clear()
        windows?.closeAllAccountLists()
        windows?.closeAllListManagementWindows()
    }

    private func finishLogin(
        account: Account,
        cookies: [String: String],
        service: String?,
        authMode: AuthMode = .appPassword
    ) {
        if authMode == .oauth {
            // Tokens live in the bridge's OAuth store; no session string here.
            Self.clearStoredCookies()
        } else {
            // The bridge may have refreshed the session, so use its latest on-disk copy.
            var latestCookies = cookies
            if let latest = Self.loadStoredCookies(),
               let session = latest["session"],
               !session.isEmpty {
                latestCookies["session"] = session
            }
            Self.saveCookies(latestCookies)
        }

        SavedAccountsStore.shared.touch(
            handle: account.handle,
            name: account.name,
            did: account.id,
            avatarURL: account.avatarURL,
            service: service,
            authMode: authMode
        )
        self.authMode = authMode
        if authMode == .appPassword {
            // The launch restore marker is single-account. Switching from a
            // browser account to an app-password account must not make the
            // next launch restore the old browser session instead.
            currentOAuthDID = nil
            Self.clearOAuthAccount()
        }
        // Second sweep: drops anything the old session wrote while the
        // switch was in progress (for example, its failed requests' errors).
        resetViewerState()
        isSwitchingAccount = false
        canRetrySavedSession = false
        connected = true
        status = .connected
        lastError = nil
        loginError = nil
        loginMessage = nil
        // Fill the store before flipping the auth flag so RootView never renders
        // an empty account list. The visible tab refreshes once the UI settles.
        store.setAuthenticatedAccount(account)
        isAuthenticated = true
        hasLoadedNotifications = false
        startBackgroundTasks()
        Task { @MainActor [weak self] in
            await self?.checkNotificationsOnLaunch()
            await self?.loadServerModeration()
        }
    }

    func logout() async {
        if authMode == .oauth {
            let params: [String: Any] = currentOAuthDID.map { ["did": $0] } ?? [:]
            _ = try? await bridge.request(method: "oauth_clear", params: params, timeout: 30)
            Self.clearOAuthAccount()
        }
        bridge.stop()
        resetViewerState()
        for context in allModels() {
            context.resetForAccountChange()
        }
        authMode = .appPassword
        currentOAuthDID = nil
        isSwitchingAccount = false
        connected = false
        isAuthenticated = false
        status = .disconnected
        lastError = nil
        loginMessage = nil
        loginError = nil
        Self.clearStoredCookies()
        store.resetForLogout()
    }

    /// Stop the helper without clearing the saved session. Used at quit.
    func shutdown() {
        stopBackgroundTasks()
        bridge.stop()
        connected = false
    }

    /// One loop runs every minute for scheduled skeets, notifications, and the
    /// open screen. Other tabs keep their cache until opened again.
    private func startBackgroundTasks() {
        stopBackgroundTasks()
        lastBackgroundRefresh = Date()
        backgroundTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.skeetDueScheduledSkeets()

                let elapsed = Date().timeIntervalSince(self.lastBackgroundRefresh)
                if elapsed >= self.backgroundInterval {
                    self.lastBackgroundRefresh = Date()
                    await self.refreshNotificationsInBackground()
                    await self.refreshMessagesInBackground()
                    await self.refreshInBackground()
                }

                let nanoseconds = UInt64(self.backgroundInterval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
        }
    }

    private func stopBackgroundTasks() {
        backgroundTask?.cancel()
        backgroundTask = nil
    }

    /// Refresh only the open screen. Cached tabs stay untouched until active,
    /// so rapid tab switching does not queue work for screens left behind.
    private func refreshInBackground(model: AppModel? = nil) async {
        guard connected,
              let context = model ?? self.model else {
            return
        }
        guard context.navigationGate.hasBeenStable(for: 0.75) else {
            return
        }
        await refreshActiveContent(stageNewSkeets: true, model: context)
    }

    /// Refresh in the background without loading indicators.
    func refreshNow(model: AppModel? = nil) async {
        guard connected else { return }
        lastBackgroundRefresh = Date()
        await refreshNotificationsInBackground(force: true)
        await refreshInBackground(model: model)
    }

    /// Refreshes only the screen the window is showing. Pull-to-refresh uses
    /// this so other cached panels and feeds stay untouched.
    func refreshCurrentScreen(model: AppModel? = nil) async {
        guard connected,
              let context = model ?? self.model else {
            return
        }
        lastBackgroundRefresh = Date()
        await refreshActiveContent(stageNewSkeets: true, model: context)
    }

    func refreshSelectedHomeFeed(
        model: AppModel? = nil,
        stageNewSkeets: Bool = true
    ) async {
        guard let context = model ?? self.model else { return }
        switch context.homeTimelineTab {
        case .following:
            await loadFollowingTimeline(
                showLoading: false,
                stageNewSkeets: stageNewSkeets
            )
        case .forYou:
            await loadHomeTimeline(
                showLoading: false,
                stageNewSkeets: stageNewSkeets
            )
        case .savedSearch(let id):
            guard let search = SavedSearchStore.shared.searches.first(where: { $0.id == id }) else {
                return
            }
            await loadSavedSearchTimeline(id: id, query: search.query, showLoading: false)
        }
    }

    private func refreshActiveContent(
        stageNewSkeets: Bool,
        model: AppModel? = nil
    ) async {
        guard let context = model ?? self.model else { return }

        if let skeet = context.selectedSkeet {
            await loadSkeetDetail(skeet, showLoading: false)
            return
        }

        if let selection = context.selectedProfileConnections {
            await loadProfileConnections(
                account: selection.account,
                tab: selection.tab
            )
            return
        }

        if let profile = context.selectedProfile {
            await loadProfile(
                handle: profile.handle,
                tab: context.selectedProfileTab
            )
            return
        }

        if let listName = context.selectedListName,
           let list = store.lists.first(where: { $0.name == listName }) {
            await loadListSkeets(list: list)
            return
        }

        switch context.selectedPanel {
        case .home:
            switch context.homeTimelineTab {
            case .forYou, .following:
                await refreshSelectedHomeFeed(
                    model: context,
                    stageNewSkeets: stageNewSkeets
                )
            case .savedSearch(let id):
                guard let search = SavedSearchStore.shared.searches.first(where: { $0.id == id }) else {
                    return
                }
                await loadSavedSearchTimeline(id: id, query: search.query, showLoading: false)
            }
        case .bookmarks:
            await loadBookmarks(showLoading: false)
        case .lists:
            await loadLists(showLoading: false)
        case .profile:
            await loadProfile(
                handle: store.currentAccount.handle,
                tab: context.selectedProfileTab
            )
        case .notifications:
            await loadNotifications(
                filter: context.notificationFilter,
                showLoading: false
            )
        case .messages:
            await loadConversations(showLoading: false)
        case .explore:
            let query = context.exploreQuery.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if !query.isEmpty {
                await search(query: query, tab: activeSearchTab, showLoading: false)
            } else {
                await refreshTrends()
            }
        case .more:
            break
        }
    }

    /// Show cached content immediately and quietly refresh if the feed is stale.
    func refreshActiveContentIfNeeded(model: AppModel? = nil) async {
        guard connected,
              let context = model ?? self.model,
              let feed = activeFeedKey(model: context),
              shouldRefresh(feed: feed) else {
            return
        }
        await refreshActiveContent(stageNewSkeets: true, model: context)
    }

    /// Start a navigation request while the transition animates. `beginRequest`
    /// deduplicates requests already in flight and keeps fresh cached feeds.
    func prefetch(_ target: NavigationTarget, model: AppModel) async {
        guard connected else { return }
        guard let token = await model.navigationGate.waitForSettled() else {
            return
        }
        guard model.navigationGate.isCurrent(token) else { return }

        switch target {
        case .panel(let panel):
            await prefetchPanel(panel, model: model)
        case .skeet(let skeet):
            guard needsSkeetDetail(skeet) else { return }
            await loadSkeetDetail(skeet)
        case .profile(let account, let tab):
            guard store.needsProfileLoad(handle: account.handle, tab: tab) else {
                return
            }
            await loadProfile(handle: account.handle, tab: tab)
        case .list(let name):
            guard let list = store.lists.first(where: { $0.name == name }) else {
                if store.lists.isEmpty {
                    await loadLists()
                }
                return
            }
            guard store.skeetsForList(name).isEmpty else { return }
            await loadListSkeets(list: list)
        case .search(let query):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if activeSearchQuery != trimmed || !hasSearchResults(for: activeSearchTab) {
                await search(query: trimmed, tab: activeSearchTab)
            }
        case .profileConnections(let account, let tab):
            let feed = Self.profileConnectionsFeed(accountID: account.id, tab: tab)
            if usersForConnections(accountID: account.id, tab: tab).isEmpty
                || pagination[feed] == nil {
                await loadProfileConnections(account: account, tab: tab)
            }
        }
    }

    private func prefetchPanel(_ panel: Panel, model: AppModel) async {
        switch panel {
        case .home:
            switch model.homeTimelineTab {
            case .following:
                if store.followingTimeline().isEmpty {
                    await loadFollowingTimeline()
                }
            case .forYou:
                if store.homeTimeline().isEmpty {
                    await loadHomeTimeline()
                }
            case .savedSearch(let id):
                if store.savedSearchTimeline(id).isEmpty,
                   let search = SavedSearchStore.shared.searches.first(where: { $0.id == id }) {
                    await loadSavedSearchTimeline(id: id, query: search.query)
                }
            }
        case .bookmarks:
            if store.bookmarks().isEmpty {
                await loadBookmarks()
            }
        case .notifications:
            if store.notifications(for: model.notificationFilter).isEmpty {
                await loadNotifications(filter: model.notificationFilter)
            }
        case .messages:
            if store.conversations.isEmpty {
                await loadConversations()
            }
        case .lists:
            if store.lists.isEmpty {
                await loadLists()
            }
        case .profile:
            let tab = model.selectedProfileTab
            let handle = store.currentAccount.handle
            if store.needsProfileLoad(handle: handle, tab: tab) {
                await loadProfile(handle: handle, tab: tab)
            }
        case .explore:
            let query = model.exploreQuery.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if !query.isEmpty,
               activeSearchQuery != query || !hasSearchResults(for: activeSearchTab) {
                await search(query: query, tab: activeSearchTab)
            }
        case .more:
            break
        }
    }

    func shouldRefresh(feed: String, maxAge: TimeInterval? = nil) -> Bool {
        guard let last = lastRefreshByFeed[feed] else { return true }
        return Date().timeIntervalSince(last) > (maxAge ?? refreshFreshness)
    }

    func activeFeedKey(model: AppModel? = nil) -> String? {
        guard let context = model ?? self.model else { return nil }
        if let skeet = context.selectedSkeet {
            return "replies-\(skeet.id)"
        }
        if let selection = context.selectedProfileConnections {
            return Self.profileConnectionsFeed(
                accountID: selection.account.id,
                tab: selection.tab
            )
        }
        if let profile = context.selectedProfile {
            return Self.profileFeed(
                handle: profile.handle,
                tab: context.selectedProfileTab
            )
        }
        if let listName = context.selectedListName,
           let list = store.lists.first(where: { $0.name == listName }) {
            return "list-\(list.id)"
        }

        switch context.selectedPanel {
        case .home:
            switch context.homeTimelineTab {
            case .forYou:
                return "home"
            case .following:
                return "following"
            case .savedSearch(let id):
                return "saved-search-\(id.uuidString)"
            }
        case .bookmarks:
            return "bookmarks"
        case .notifications:
            return Self.notificationFeed(context.notificationFilter)
        case .messages:
            return "conversations"
        case .lists:
            return "lists"
        case .profile:
            return Self.profileFeed(
                handle: store.currentAccount.handle,
                tab: context.selectedProfileTab
            )
        case .explore:
            return context.exploreQuery.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty ? nil : currentSearchFeedKey
        case .more:
            return nil
        }
    }

    private func markRefreshed(_ feed: String) {
        lastRefreshByFeed[feed] = Date()
        pruneEphemeralCaches()
    }

    /// Per-skeet and per-account lookups are kept, but stale detail feeds are dropped.
    private func pruneEphemeralCaches() {
        let maximumFeedEntries = 120
        let maximumAccountEntries = 80
        let inUse = cacheKeysInUse()
        let refreshed = lastRefreshByFeed

        // Evict the least recently refreshed entries first. Dictionary order
        // is arbitrary, so evicting "the first n keys" could drop the open
        // feed's cursor and hide its "Load more" row.
        func recency(_ key: String) -> Date {
            refreshed[key] ?? refreshed["profile-\(key.lowercased())"] ?? .distantPast
        }
        func prune<Value>(_ dictionary: inout [String: Value], limit: Int) {
            guard dictionary.count > limit else { return }
            let evictable = dictionary.keys
                .filter { !inUse.contains($0.lowercased()) }
                .sorted { recency($0) < recency($1) }
            for key in evictable.prefix(dictionary.count - limit) {
                dictionary.removeValue(forKey: key)
            }
        }

        prune(&pagination, limit: maximumFeedEntries)
        prune(&lastRefreshByFeed, limit: maximumFeedEntries)
        prune(&accountDetails, limit: maximumAccountEntries)
        prune(&accountDetailsErrors, limit: maximumAccountEntries)
        prune(&profileHeaderExtras, limit: maximumAccountEntries)
        prune(&profileConnectionsUsers, limit: maximumAccountEntries)
        prune(&profileConnectionEntries, limit: maximumAccountEntries)
        prune(&profileConnectionInfo, limit: maximumAccountEntries)
        prune(&profileConnectionErrors, limit: maximumAccountEntries)
    }

    /// Lowercased cache keys that must survive pruning: top-level feeds,
    /// what each window shows, and anything a request is still filling.
    private func cacheKeysInUse() -> Set<String> {
        var keys: Set<String> = ["home", "following", "bookmarks", "conversations", "lists"]
        for filter in NotificationFilter.allCases {
            keys.insert(Self.notificationFeed(filter).lowercased())
        }
        for key in requestsInFlight {
            keys.insert(key.lowercased())
            if key.hasPrefix("more-") {
                keys.insert(String(key.dropFirst(5)).lowercased())
            }
        }
        for (feed, page) in pagination where page.isLoadingMore {
            keys.insert(feed.lowercased())
        }
        for context in allModels() {
            if let feed = activeFeedKey(model: context) {
                keys.insert(feed.lowercased())
            }
            let shown = [
                context.selectedProfile,
                context.selectedAboutAccount,
                context.selectedProfileConnections?.account
            ].compactMap { $0 }
            for account in shown {
                keys.insert(account.handle.lowercased())
                for tab in ProfileTab.allCases {
                    keys.insert(Self.profileFeed(handle: account.handle, tab: tab))
                }
            }
        }
        return keys
    }

    func pendingCount(following: Bool) -> Int {
        following ? pendingFollowingCount : pendingHomeCount
    }

    /// Move staged Home skeets into the timeline. The view scrolls to the returned ID.
    @discardableResult
    func applyPendingHomeSkeets(following: Bool) -> String? {
        let skeets = following ? pendingFollowingSkeets : pendingHomeSkeets
        clearPendingHomeSkeets(following: following)
        guard !skeets.isEmpty else { return nil }

        prependToHomeFeed(skeets, following: following)
        markRefreshed(following ? "following" : "home")
        let visible = following ? store.followingTimeline() : store.homeTimeline()
        return visible.first?.id
    }

    /// Prepends posts to Home or Following. When the feed cap drops older
    /// posts off the bottom, the saved cursor would continue after them and
    /// leave a gap, so loading more ends at the new bottom instead.
    private func prependToHomeFeed(_ skeets: [Skeet], following: Bool) {
        let result = following
            ? store.mergeFollowingSkeets(skeets)
            : store.mergeHomeSkeets(skeets)
        let feed = following ? "following" : "home"
        if result.trimmedOlder, var page = pagination[feed] {
            page.nextCursor = nil
            pagination[feed] = page
        }
    }

    private func stageHomeSkeets(_ skeets: [Skeet], following: Bool) {
        let existing = following ? store.followingSkeets : store.homeSkeets
        guard !existing.isEmpty else {
            prependToHomeFeed(skeets, following: following)
            clearPendingHomeSkeets(following: following)
            return
        }

        let existingIDs = Set(existing.map(\.id))
        store.updateExistingHomeSkeets(skeets, following: following)
        var pending = following ? pendingFollowingSkeets : pendingHomeSkeets
        var pendingIDs = Set(pending.map(\.id))
        var fresh: [Skeet] = []
        for skeet in skeets
            where !existingIDs.contains(skeet.id)
                && pendingIDs.insert(skeet.id).inserted {
            fresh.append(skeet)
        }
        guard !fresh.isEmpty else { return }

        pending = fresh + pending
        if pending.count > 200 {
            pending = Array(pending.prefix(200))
        }
        // A staged reply makes its parent visible inline, so the pair should
        // count as one pending post.
        let currentVisible = following
            ? store.followingTimeline()
            : store.homeTimeline()
        let currentIDs = Set(currentVisible.map { SkeetID.uri($0.id) })
        let raw = following ? store.followingSkeets : store.homeSkeets
        let prospective = store.visibleSkeets(pending + raw)
        let count = prospective.filter {
            !currentIDs.contains(SkeetID.uri($0.id))
        }.count
        if following {
            pendingFollowingSkeets = pending
            pendingFollowingCount = count
        } else {
            pendingHomeSkeets = pending
            pendingHomeCount = count
        }
    }

    private func clearPendingHomeSkeets(following: Bool? = nil) {
        if following == nil || following == true {
            pendingFollowingSkeets = []
            pendingFollowingCount = 0
        }
        if following == nil || following == false {
            pendingHomeSkeets = []
            pendingHomeCount = 0
        }
    }

    private func beginRequest(_ key: String) -> Bool {
        guard !requestsInFlight.contains(key) else { return false }
        requestsInFlight.insert(key)
        return true
    }

    private func endRequest(_ key: String) {
        requestsInFlight.remove(key)
    }

    func canLoadMore(feed: String) -> Bool {
        pagination[feed]?.canLoadMore ?? false
    }

    func isLoadingMore(feed: String) -> Bool {
        pagination[feed]?.isLoadingMore ?? false
    }

    func isLoadingProfile(handle: String, tab: ProfileTab) -> Bool {
        requestsInFlight.contains(Self.profileFeed(handle: handle, tab: tab))
    }

    func isLoadingConnections(accountID: String, tab: ProfileConnectionsTab) -> Bool {
        requestsInFlight.contains(Self.profileConnectionsFeed(accountID: accountID, tab: tab))
    }

    /// A refresh keeps the existing cursor so loaded pages are not thrown away.
    private func initializePagination(feed: String, cursor: String?) {
        if var page = pagination[feed] {
            page.isLoadingMore = false
            // A feed that had ended (or was cut at the cap) resumes from the
            // refresh's cursor. A live cursor is kept so loaded pages stay.
            if page.nextCursor == nil {
                page.nextCursor = cursor
            }
            pagination[feed] = page
        } else {
            pagination[feed] = FeedPagination(nextCursor: cursor)
        }
    }

    /// Cursor to keep after a "load more" page. The feed ends when the server
    /// sends no cursor, or when a page added nothing and the cursor did not
    /// move (a server stuck on one page). A page of only duplicates with a
    /// moving cursor keeps paging: ending there hid the rest of the feed.
    private static func continuationCursor(requested: String?, next: String?, added: Int) -> String? {
        guard let next, !next.isEmpty else { return nil }
        if added == 0, next == requested { return nil }
        return next
    }

    private func beginLoadingMore(feed: String) -> Bool {
        guard var page = pagination[feed], page.nextCursor != nil,
              !page.isLoadingMore else {
            return false
        }
        page.isLoadingMore = true
        pagination[feed] = page
        return true
    }

    private func finishLoadingMore(feed: String, cursor: String?) {
        guard var page = pagination[feed] else { return }
        page.isLoadingMore = false
        page.nextCursor = cursor
        pagination[feed] = page
    }

    private func resetPagination() {
        pagination.removeAll()
        activeSearchQuery = ""
        activeSearchTab = .latest
        trends = []
        trendsLoaded = false
        trendsError = nil
        isLoadingTrends = false
        lastRefreshByFeed.removeAll()
        clearPendingHomeSkeets()
    }

    private func skeetDueScheduledSkeets() async {
        guard connected, !isSkeetingScheduledSkeet else { return }

        let due = ScheduledSkeetStore.shared.due(
            for: store.currentAccount.handle
        )
        guard !due.isEmpty else { return }

        isSkeetingScheduledSkeet = true
        defer { isSkeetingScheduledSkeet = false }

        for scheduled in due {
            guard connected else { break }
            do {
                guard let media = await preparedMedia(for: scheduled.attachments) else {
                    throw ScheduledMediaError.missingMedia
                }
                let postedSkeet = try await createSkeet(
                    text: scheduled.text,
                    replyTo: scheduled.replyToID,
                    quoteURL: scheduled.quoteURL,
                    media: media
                )
                ScheduledSkeetStore.shared.delete(scheduled)
                systemNotifications?.notifyScheduledSkeetSent(
                    preview: scheduled.preview,
                    skeetID: postedSkeet?.id
                )
                if let postedSkeet, let model {
                    model.showToast(
                        AppModel.Toast(
                            text: "Skeet published successfully",
                            actionTitle: "View",
                            action: { [weak model] in
                                model?.openSkeet(postedSkeet)
                            }
                        ),
                        duration: 4
                    )
                } else {
                    model?.showToast("Scheduled Skeet posted")
                }
            } catch {
                ScheduledSkeetStore.shared.markAttempt(
                    scheduled.id,
                    error: error.localizedDescription
                )
            }
        }
    }

    private func preparedMedia(
        for attachments: [DraftAttachment]
    ) async -> [[String: Any]]? {
        guard !attachments.isEmpty else { return [] }
        var items: [(
            source: UploadSource,
            kind: ComposeAttachmentKind,
            filename: String,
            altText: String,
            isSensitive: Bool
        )] = []

        for attachment in attachments {
            guard let data = attachment.resolvedData() else {
                return nil
            }
            items.append((
                source: UploadSource(data: data, mimeType: attachment.mimeType),
                kind: attachment.resolvedKind,
                filename: attachment.filename,
                altText: attachment.altText ?? "",
                isSensitive: attachment.isSensitive == true
            ))
        }

        let uploadItems = items
        return await Task.detached(priority: .userInitiated) {
            uploadItems.map { item in
                let prepared = ComposeMedia.prepare(item.source)
                return ComposeMedia.uploadPayload(
                    source: prepared,
                    kind: item.kind,
                    filename: item.filename,
                    altText: item.altText,
                    isSensitive: item.isSensitive
                )
            }
        }.value
    }

    struct VideoUploadProgress: Sendable, Equatable {
        let stage: String
        let progress: Int?
        let sentBytes: Int?
        let totalBytes: Int?
        let state: String?
    }

    @Published private(set) var videoUploadProgress: VideoUploadProgress?

    private func startBridge() async throws {
        guard let pythonPath = Self.pythonPath() else {
            throw BridgeError.missingPython
        }
        guard let scriptPath = Self.bridgeScriptPath() else {
            throw BridgeError.missingScript
        }

        let bridge = self.bridge
        bridge.onEvent = { name, payload in
            Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                if name == "oauth_url", let url = payload["url"] as? String,
                   let authorizationURL = URL(string: url) {
                    NSWorkspace.shared.open(authorizationURL)
                    return
                }
                if name == "video_upload_progress" {
                    self.videoUploadProgress = VideoUploadProgress(
                        stage: payload["stage"] as? String ?? "",
                        progress: payload["progress"] as? Int,
                        sentBytes: payload["sent_bytes"] as? Int,
                        totalBytes: payload["total_bytes"] as? Int,
                        state: payload["state"] as? String
                    )
                }
            }
        }
        bridge.onUnexpectedExit = { exitStatus in
            Task { @MainActor [weak self] in
                await self?.recoverFromBridgeExit(exitStatus: exitStatus)
            }
        }
        try await Task.detached(priority: .userInitiated) {
            try bridge.start(pythonPath: pythonPath, scriptPath: scriptPath)
        }.value
        _ = try await bridge.request(method: "ping")
    }

    /// The helper died while signed in (a crash, or killed by the system).
    /// Restart it and reattach the saved session so the app keeps working
    /// instead of failing every request until relaunch.
    private func recoverFromBridgeExit(exitStatus: Int32) async {
        guard connected, !isRecoveringBridge else { return }
        NSLog("Sunset bridge exited unexpectedly (status %d)", exitStatus)

        // Cap restarts so a helper that crashes on startup doesn't loop.
        let now = Date()
        bridgeRestartDates.removeAll { now.timeIntervalSince($0) > 300 }
        guard bridgeRestartDates.count < 3 else {
            stopBackgroundTasks()
            connected = false
            let message = "The Python bridge keeps stopping. Quit and reopen Sunset."
            lastError = message
            status = .error(message)
            return
        }
        bridgeRestartDates.append(now)

        isRecoveringBridge = true
        defer { isRecoveringBridge = false }
        // Requests that were waiting on the dead helper have already failed.
        requestsInFlight.removeAll()

        do {
            try await startBridge()
            if authMode == .oauth, let did = currentOAuthDID {
                _ = try await bridge.request(
                    method: "oauth_restore",
                    params: ["did": did, "handle": store.currentAccount.handle],
                    timeout: 90
                )
            } else if let session = Self.loadStoredCookies(), !session.isEmpty {
                _ = try await bridge.request(
                    method: "set_cookies",
                    params: ["cookies": session]
                )
            } else {
                throw BridgeError.notRunning
            }
            lastError = nil
            if case .error = status {
                status = .connected
            }
        } catch {
            let message = "Lost connection to the Python bridge: \(error.localizedDescription)"
            lastError = message
            status = .error(message)
        }
    }

    /// Decode bridge JSON into Swift models away from the main actor. The
    /// dictionary-to-model pass does not stall the window on large responses.
    nonisolated private static func mapOffMain<T: Sendable>(
        _ result: Any,
        _ transform: @escaping @Sendable (Any) throws -> T
    ) async throws -> T {
        let box = BridgeResultBox(result)
        return try await Task.detached(priority: .userInitiated) {
            try transform(box.value)
        }.value
    }

    /// Walks a cursor-paged bridge method for archive and CSV export. Each
    /// mapped page goes to `onPage`. Stops on an empty page, a missing or
    /// repeated cursor, or after `maxPages` requests.
    /// - Returns: True when it stopped at the page cap with pages left.
    private func forEachPage<Item: Sendable>(
        method: String,
        params: [String: Any],
        maxPages: Int,
        timeout: TimeInterval,
        map: @escaping @Sendable (Any) throws -> [Item],
        onPage: ([Item]) -> Void
    ) async throws -> Bool {
        var cursor: String?
        for _ in 0..<maxPages {
            try Task.checkCancellation()
            var pageParams = params
            if let cursor { pageParams["cursor"] = cursor }
            let result = try await bridge.request(method: method, params: pageParams, timeout: timeout)
            try Task.checkCancellation()
            let page = try await Self.mapOffMain(result, map)
            onPage(page)
            let next = LiveMapper.nextCursor(from: result)
            if page.isEmpty || next == nil || next == cursor { return false }
            cursor = next
        }
        return true
    }

    nonisolated private static func mapSkeets(_ result: Any) async throws -> [Skeet] {
        try await mapOffMain(result) { try LiveMapper.skeets(from: $0) }
    }

    nonisolated private static func mapReplies(_ result: Any) async throws -> [Skeet] {
        try await mapOffMain(result) {
            try LiveMapper.replies(from: $0, limit: detailReplyBatchSize)
        }
    }

    nonisolated private static func mapDetail(
        _ result: Any
    ) async throws -> (skeet: Skeet?, replies: [Skeet], ancestors: [Skeet]) {
        try await mapOffMain(result) { value in
            (
                LiveMapper.detailSkeet(from: value),
                try LiveMapper.replies(from: value, limit: detailReplyBatchSize),
                LiveMapper.detailAncestors(from: value)
            )
        }
    }

    func loadHomeTimeline(
        showLoading: Bool = true,
        stageNewSkeets: Bool = false
    ) async {
        await loadTimeline(
            method: "home_timeline",
            following: false,
            showLoading: showLoading,
            stageNewSkeets: stageNewSkeets
        )
    }

    func loadFollowingTimeline(
        showLoading: Bool = true,
        stageNewSkeets: Bool = false
    ) async {
        await loadTimeline(
            method: "following_timeline",
            following: true,
            showLoading: showLoading,
            stageNewSkeets: stageNewSkeets
        )
    }

    func loadMoreHomeTimeline() async {
        await loadMoreTimeline(
            method: "home_timeline",
            feed: "home",
            following: false
        )
    }

    func loadMoreFollowingTimeline() async {
        await loadMoreTimeline(
            method: "following_timeline",
            feed: "following",
            following: true
        )
    }

    private func loadTimeline(
        method: String,
        following: Bool,
        showLoading: Bool,
        stageNewSkeets: Bool
    ) async {
        let feed = following ? "following" : "home"
        let requestKey = following ? "following-timeline" : "home-timeline"
        guard connected, beginRequest(requestKey) else { return }
        if showLoading {
            isLoading = true
        }
        defer {
            if showLoading {
                isLoading = false
            }
            endRequest(requestKey)
        }

        do {
            let result = try await bridge.request(
                method: method,
                params: ["count": 40]
            )
            try Task.checkCancellation()
            let skeets = try await Self.mapSkeets(result)
            if stageNewSkeets {
                stageHomeSkeets(skeets, following: following)
            } else {
                prependToHomeFeed(skeets, following: following)
                clearPendingHomeSkeets(following: following)
            }
            initializePagination(
                feed: feed,
                cursor: LiveMapper.nextCursor(from: result)
            )
            markRefreshed(feed)
            lastError = nil
            if case .error = status {
                status = .connected
            }
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
            if showLoading {
                status = .error(error.localizedDescription)
            }
        }
    }

    private func loadMoreTimeline(
        method: String,
        feed: String,
        following: Bool
    ) async {
        guard connected,
              let cursor = pagination[feed]?.nextCursor,
              beginRequest("more-\(feed)"),
              beginLoadingMore(feed: feed) else {
            return
        }
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: method,
                params: ["count": 40, "cursor": cursor]
            )
            try Task.checkCancellation()
            let skeets = try await Self.mapSkeets(result)
            let added = following
                ? store.appendFollowingSkeets(skeets)
                : store.appendHomeSkeets(skeets)
            finishLoadingMore(
                feed: feed,
                cursor: Self.continuationCursor(
                    requested: cursor,
                    next: LiveMapper.nextCursor(from: result),
                    added: added
                )
            )
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    nonisolated static func profileFeed(handle: String, tab: ProfileTab) -> String {
        let normalized = (handle.hasPrefix("@") ? String(handle.dropFirst()) : handle)
            .lowercased()
        return tab == .skeets
            ? "profile-\(normalized)"
            : "profile-\(normalized)-\(tab.rawValue)"
    }

    /// Fast path for the profile header. The full `profile` call also waits on
    /// website, relationship, and feed data.
    func loadFollowState(handle: String) async {
        let normalized = handle.hasPrefix("@")
            ? String(handle.dropFirst())
            : handle
        guard connected, !normalized.isEmpty else { return }
        let requestKey = "follow-state-\(normalized.lowercased())"
        guard beginRequest(requestKey) else { return }
        defer { endRequest(requestKey) }

        do {
            let result = try await bridge.request(
                method: "profile_user",
                params: ["handle": normalized]
            )
            try Task.checkCancellation()
            guard let dictionary = result as? [String: Any],
                  let userDictionary = dictionary["user"] as? [String: Any] else {
                return
            }
            let account = LiveMapper.account(fromUser: userDictionary)
            // Use the full header merge so fields like pronouns refresh.
            store.applyProfileHeader(account)
        } catch {
            // Best effort. Errors come from the full profile load.
        }
    }

    /// Fast header-only fetch for peek cards. Uses the same Bluesky
    /// `get_profile` response as `loadFollowState` and never touches the feed cache.
    @discardableResult
    func loadProfileHeader(handle: String) async -> Account? {
        let normalized = handle.hasPrefix("@")
            ? String(handle.dropFirst())
            : handle
        guard connected, !normalized.isEmpty else { return nil }
        let requestKey = "profile-header-\(normalized.lowercased())"
        guard beginRequest(requestKey) else { return nil }
        defer { endRequest(requestKey) }

        do {
            let result = try await bridge.request(
                method: "profile_user",
                params: ["handle": normalized]
            )
            let account = try await Self.mapOffMain(result) { value -> Account? in
                guard let dictionary = value as? [String: Any],
                      let userDictionary = dictionary["user"] as? [String: Any] else {
                    return nil
                }
                return LiveMapper.account(fromUser: userDictionary)
            }
            guard let account, !Task.isCancelled else { return nil }
            store.applyProfileHeader(account)
            return account
        } catch {
            // Best effort. Peek falls back to the cached header.
            return nil
        }
    }

    func loadProfile(handle: String, tab: ProfileTab = .skeets) async {
        guard connected else { return }

        let normalized = handle.hasPrefix("@")
            ? String(handle.dropFirst())
            : handle
        guard !normalized.isEmpty else { return }

        let feed = Self.profileFeed(handle: normalized, tab: tab)
        guard beginRequest(feed) else { return }
        defer { endRequest(feed) }
        let hadPagination = pagination[feed] != nil

        do {
            let result = try await bridge.request(
                method: "profile",
                params: [
                    "handle": normalized,
                    "count": 40,
                    "skeet_type": tab.bridgeType
                ]
            )
            try Task.checkCancellation()
            guard let dictionary = result as? [String: Any],
                  let userDictionary = dictionary["user"] as? [String: Any] else {
                throw BridgeError.invalidResponse("Expected a profile user from the bridge.")
            }

            let account = LiveMapper.account(fromUser: userDictionary)
            let skeets = (try? await Self.mapSkeets(dictionary)) ?? []
            store.mergeProfile(account: account, skeets: skeets, tab: tab)
            if !hadPagination {
                initializePagination(
                    feed: feed,
                    cursor: LiveMapper.nextCursor(from: result)
                )
            }
            markRefreshed(feed)
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    func loadMoreProfile(account: Account, tab: ProfileTab = .skeets) async {
        let feed = Self.profileFeed(handle: account.handle, tab: tab)
        guard connected,
              let cursor = pagination[feed]?.nextCursor,
              beginRequest("more-\(feed)"),
              beginLoadingMore(feed: feed) else {
            return
        }
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: "profile",
                params: [
                    "handle": account.handle,
                    "user_id": account.id,
                    "count": 40,
                    "cursor": cursor,
                    "skeet_type": tab.bridgeType
                ]
            )
            try Task.checkCancellation()
            let skeets = try await Self.mapSkeets(result)
            let added = store.appendProfileSkeets(
                handle: account.handle,
                skeets: skeets,
                tab: tab
            )
            finishLoadingMore(
                feed: feed,
                cursor: Self.continuationCursor(
                    requested: cursor,
                    next: LiveMapper.nextCursor(from: result),
                    added: added
                )
            )
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    nonisolated static func profileConnectionsFeed(
        accountID: String,
        tab: ProfileConnectionsTab
    ) -> String {
        "connections-\(tab.rawValue)-\(accountID.lowercased())"
    }

    func usersForConnections(accountID: String, tab: ProfileConnectionsTab) -> [Account] {
        profileConnectionsUsers[Self.profileConnectionsFeed(accountID: accountID, tab: tab)] ?? []
    }

    func entriesForConnections(accountID: String, tab: ProfileConnectionsTab) -> [ProfileConnectionEntry] {
        profileConnectionEntries[Self.profileConnectionsFeed(accountID: accountID, tab: tab)] ?? []
    }

    func infoForConnections(accountID: String, tab: ProfileConnectionsTab) -> ProfileConnectionResultInfo? {
        profileConnectionInfo[Self.profileConnectionsFeed(accountID: accountID, tab: tab)]
    }

    func errorForConnections(accountID: String, tab: ProfileConnectionsTab) -> String? {
        profileConnectionErrors[Self.profileConnectionsFeed(accountID: accountID, tab: tab)]
    }

    func loadProfileConnections(
        account: Account,
        tab: ProfileConnectionsTab,
        force: Bool = false
    ) async {
        guard connected else { return }
        let feed = Self.profileConnectionsFeed(accountID: account.id, tab: tab)
        guard beginRequest(feed) else { return }
        defer { endRequest(feed) }
        let hadPagination = pagination[feed] != nil
        if tab == .followersYouKnow,
           profileConnectionsUsers[feed] == nil,
           let cached = await cachedFollowersYouKnow(for: account) {
            profileConnectionsUsers[feed] = cached
        }

        do {
            let result = try await bridge.request(
                method: "profile_connections",
                params: [
                    "handle": account.handle,
                    "tab": tab.rawValue,
                    "count": tab.isAccountList ? 40 : 50,
                    "force": force,
                    "following_only": tab == .followersYouKnow
                ]
            )
            try Task.checkCancellation()
            if tab.isAccountList {
                let users = try await Self.mapOffMain(result) {
                    try LiveMapper.users(from: $0)
                }
                profileConnectionsUsers[feed] = users
                store.applyRemoteFollowStates(users)
                if tab == .followersYouKnow {
                    let key = profileExtrasKey(account.handle)
                    SkeetArchiveStore.shared.saveProfileHeaderExtras(
                        viewerID: store.currentAccount.id,
                        accountID: account.id,
                        handle: account.handle,
                        followersYouKnow: users
                    )
                    storeCachedProfileHeaderExtras(key: key, followersYouKnow: users)
                }
                profileConnectionErrors[feed] = nil
            } else {
                let entries = try await Self.mapOffMain(result) {
                    try LiveMapper.connectionEntries(from: $0)
                }
                let info = try await Self.mapOffMain(result) {
                    LiveMapper.connectionInfo(from: $0)
                }
                profileConnectionEntries[feed] = entries
                profileConnectionInfo[feed] = info
                profileConnectionErrors[feed] = info.available ? nil : info.errorMessage
            }
            let cursor = LiveMapper.nextCursor(from: result)
            if !hadPagination {
                initializePagination(feed: feed, cursor: cursor)
            } else {
                pagination[feed]?.nextCursor = cursor
            }
            markRefreshed(feed)
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            let message = error.localizedDescription
            profileConnectionErrors[feed] = message
            lastError = message
        }
    }

    func loadMoreProfileConnections(
        account: Account,
        tab: ProfileConnectionsTab
    ) async {
        let feed = Self.profileConnectionsFeed(accountID: account.id, tab: tab)
        guard connected,
              let cursor = pagination[feed]?.nextCursor,
              beginRequest("more-\(feed)"),
              beginLoadingMore(feed: feed) else {
            return
        }
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: "profile_connections",
                params: [
                    "handle": account.handle,
                    "tab": tab.rawValue,
                    "count": tab.isAccountList ? 40 : 50,
                    "cursor": cursor,
                    "following_only": tab == .followersYouKnow
                ]
            )
            try Task.checkCancellation()

            var added = 0
            if tab.isAccountList {
                let users = try await Self.mapOffMain(result) {
                    try LiveMapper.users(from: $0)
                }
                var existing = profileConnectionsUsers[feed] ?? []
                let existingIDs = Set(existing.map(\.id))
                for user in users where !existingIDs.contains(user.id) {
                    existing.append(user)
                    added += 1
                }
                profileConnectionsUsers[feed] = existing
                store.applyRemoteFollowStates(users)
            } else {
                let entries = try await Self.mapOffMain(result) {
                    try LiveMapper.connectionEntries(from: $0)
                }
                var existing = profileConnectionEntries[feed] ?? []
                let existingIDs = Set(existing.map(\.id))
                for entry in entries where !existingIDs.contains(entry.id) {
                    existing.append(entry)
                    added += 1
                }
                profileConnectionEntries[feed] = existing
                let info = try await Self.mapOffMain(result) {
                    LiveMapper.connectionInfo(from: $0)
                }
                profileConnectionInfo[feed] = info
                profileConnectionErrors[feed] = info.available ? nil : info.errorMessage
            }
            finishLoadingMore(
                feed: feed,
                cursor: Self.continuationCursor(
                    requested: cursor,
                    next: LiveMapper.nextCursor(from: result),
                    added: added
                )
            )
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            let message = error.localizedDescription
            profileConnectionErrors[feed] = message
            lastError = message
        }
    }

    /// Small social-proof fetch for profile headers and peek. Uses the same
    /// filtered bridge path as the Followers you know tab.
    private func profileExtrasKey(_ handle: String) -> String {
        handle
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// Load the viewer-scoped header snapshot from memory or the local archive.
    /// This is only a display cache, and a quiet refresh runs after it paints.
    func cachedProfileHeaderExtras(for account: Account) async -> ProfileHeaderExtras? {
        let key = profileExtrasKey(account.handle)
        guard !key.isEmpty else { return nil }
        if let cached = profileHeaderExtras[key] { return cached }
        let extras = await SkeetArchiveStore.shared.profileHeaderExtras(
            viewerID: store.currentAccount.id,
            accountID: account.id,
            handle: account.handle
        )
        guard !Task.isCancelled else { return nil }
        if let extras { profileHeaderExtras[key] = extras }
        return extras
    }

    func cachedFollowersYouKnow(for account: Account) async -> [Account]? {
        await cachedProfileHeaderExtras(for: account)?.followersYouKnow
    }

    private func storeCachedProfileHeaderExtras(
        key: String,
        details: AccountDetails? = nil,
        followersYouKnow: [Account]? = nil
    ) {
        var cached = profileHeaderExtras[key] ?? ProfileHeaderExtras()
        if let details {
            cached.details = details
            cached.detailsRefreshedAt = Date()
        }
        if let followersYouKnow {
            cached.followersYouKnow = followersYouKnow
            cached.followersYouKnowRefreshedAt = Date()
        }
        profileHeaderExtras[key] = cached
        pruneEphemeralCaches()
    }

    func fetchFollowersYouKnow(
        userID: String,
        handle: String,
        count: Int = 20
    ) async -> [Account] {
        guard connected else { return [] }
        let did = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        let actor = handle
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !did.isEmpty || !actor.isEmpty else { return [] }

        do {
            var params: [String: Any] = [
                "tab": ProfileConnectionsTab.followersYouKnow.rawValue,
                "following_only": true,
                "count": count
            ]
            if did.hasPrefix("did:") {
                params["handle"] = did
            } else {
                params["handle"] = actor
            }
            let result = try await bridge.request(
                method: "profile_connections",
                params: params
            )
            let users = try await Self.mapOffMain(result) {
                try LiveMapper.users(from: $0)
            }
            SkeetArchiveStore.shared.upsert(accounts: users)
            let cacheID = did.hasPrefix("did:") ? did : actor
            let key = profileExtrasKey(actor.isEmpty ? cacheID : actor)
            SkeetArchiveStore.shared.saveProfileHeaderExtras(
                viewerID: store.currentAccount.id,
                accountID: cacheID,
                handle: actor,
                followersYouKnow: users
            )
            storeCachedProfileHeaderExtras(key: key, followersYouKnow: users)
            return users
        } catch {
            return []
        }
    }

    private func isOwnAccount(_ account: Account) -> Bool {
        let id = account.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentID = store.currentAccount.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty, !currentID.isEmpty {
            return id == currentID && currentID.hasPrefix("did:")
        }
        return account.handle.lowercased() == store.currentAccount.handle.lowercased()
    }

    /// Read local unfollower observations and snapshot metadata.
    func reloadUnfollowers(ownerID: String) async {
        let owner = ownerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard owner.hasPrefix("did:") else { return }
        let records = await SkeetArchiveStore.shared.unfollowerRelationships(ownerID: owner)
        let info = await SkeetArchiveStore.shared.followerSnapshotInfo(ownerID: owner)
        guard !Task.isCancelled else { return }
        unfollowerRecords = records
        followerSnapshotInfo = info
    }

    /// Create or refresh an own-account follower snapshot. A partial fetch is
    /// stored but never produces unfollower results.
    func refreshUnfollowers(
        account: Account,
        knownAccounts: [Account] = []
    ) async {
        guard connected, isOwnAccount(account), account.id.hasPrefix("did:") else { return }
        let feed = "unfollowers-\(account.id)"
        guard !isRefreshingUnfollowers, beginRequest(feed) else { return }
        isRefreshingUnfollowers = true
        unfollowerError = nil
        defer {
            isRefreshingUnfollowers = false
            endRequest(feed)
        }

        do {
            let result = try await bridge.request(
                method: "follower_ids",
                params: [
                    "actor": account.id,
                    "max_ids": 2_000,
                    "max_pages": 20,
                    "deadline_ms": 7_000
                ],
                timeout: 12
            )
            try Task.checkCancellation()
            guard let dictionary = result as? [String: Any],
                  let ids = dictionary["ids"] as? [String] else {
                throw BridgeError.invalidResponse("Expected follower DIDs from the bridge.")
            }
            let complete = (dictionary["complete"] as? Bool) ?? false
            let pages = (dictionary["page_count"] as? NSNumber)?.intValue ?? 0

            _ = await SkeetArchiveStore.shared.applyFollowerSnapshot(
                ownerID: account.id,
                handle: account.handle,
                followerDIDs: ids,
                knownAccounts: knownAccounts,
                pageCount: pages,
                complete: complete
            )
            try Task.checkCancellation()
            await reloadUnfollowers(ownerID: account.id)
            unfollowerError = complete
                ? nil
                : "Reached the local page/time cap. Snapshot saved; no unfollower check performed."
        } catch {
            guard !(error is CancellationError) else { return }
            unfollowerError = error.localizedDescription
        }
    }

    /// Best-effort bounded archive of one profile's skeets and, for the
    /// signed-in account, its follower and following graph. Local only.
    func archiveAccountData(account: Account) async {
        let handle = account.handle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .lowercased()
        guard connected, !handle.isEmpty else {
            model?.showToast("Not connected")
            return
        }
        let feed = "archive-\(handle)"
        guard beginRequest(feed) else { return }
        defer { endRequest(feed) }

        var skeetCount = 0
        var connectionCount = 0
        var partial = false

        do {
            let moreSkeets = try await forEachPage(
                method: "profile_skeets",
                params: ["handle": handle, "skeet_type": "skeets", "count": 100],
                maxPages: 20,
                timeout: 40,
                map: { try LiveMapper.skeets(from: $0) }
            ) { page in
                guard !page.isEmpty else { return }
                SkeetArchiveStore.shared.upsert(skeets: page, viewerID: store.currentAccount.id)
                skeetCount += page.count
            }
            if moreSkeets { partial = true }

            if isOwnAccount(account), account.id.hasPrefix("did:") {
                for tab in ["followers", "following"] {
                    let moreUsers = try await forEachPage(
                        method: "profile_connections",
                        params: ["handle": account.id, "tab": tab, "count": 100],
                        maxPages: 10,
                        timeout: 40,
                        map: { try LiveMapper.users(from: $0) }
                    ) { users in
                        for user in users {
                            SkeetArchiveStore.shared.upsert(account: user)
                            SkeetArchiveStore.shared.recordRelationship(
                                ownerID: account.id,
                                targetID: user.id,
                                type: tab == "followers" ? "follower" : "following",
                                source: "archive",
                                target: user
                            )
                            connectionCount += 1
                        }
                    }
                    if moreUsers { partial = true }
                }
            }

            try Task.checkCancellation()
            let suffix = partial ? " (page cap reached)" : ""
            model?.showToast(
                "Archived @\(handle): \(skeetCount) Skeets, \(connectionCount) connection records\(suffix)"
            )
        } catch {
            guard !(error is CancellationError) else { return }
            model?.showToast("Archive failed: \(error.localizedDescription)")
        }
    }

    /// Export a profile's skeets as a local CSV. Paging is bounded and nothing is uploaded.
    func exportProfileSkeetsCSV(account: Account) async {
        let handle = account.handle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .lowercased()
        guard connected, !handle.isEmpty else {
            model?.showToast("Not connected")
            return
        }
        let feed = "export-skeets-\(handle)"
        guard beginRequest(feed) else { return }
        defer { endRequest(feed) }

        do {
            var skeets: [Skeet] = []
            _ = try await forEachPage(
                method: "profile_skeets",
                params: ["handle": handle, "skeet_type": "skeets", "count": 100],
                maxPages: 20,
                timeout: 60,
                map: { try LiveMapper.skeets(from: $0) }
            ) { skeets.append(contentsOf: $0) }

            try Task.checkCancellation()
            guard !skeets.isEmpty else {
                model?.showToast("No Skeets found for @\(handle)")
                return
            }

            let data = Data(Self.archivedSkeetsCSV(skeets).utf8)
            let panel = NSSavePanel()
            panel.title = "Export Skeets"
            panel.allowedContentTypes = [UTType.commaSeparatedText]
            panel.nameFieldStringValue = "\(handle)-skeets.csv"
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }

            try data.write(to: url)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
            model?.showToast("Exported \(skeets.count) Skeets to CSV")
        } catch {
            guard !(error is CancellationError) else { return }
            model?.showToast("Could not export Skeets: \(error.localizedDescription)")
        }
    }

    /// Export a profile's followers or following as a local CSV. Paging is
    /// bounded and the result stays on this Mac.
    func exportConnectionsCSV(
        account: Account,
        tab: ProfileConnectionsTab
    ) async {
        guard tab == .followers || tab == .following else { return }
        let handle = account.handle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .lowercased()
        guard connected, !handle.isEmpty else {
            model?.showToast("Not connected")
            return
        }
        let label = tab == .followers ? "followers" : "following"
        let feed = "export-\(label)-\(handle)"
        guard beginRequest(feed) else { return }
        defer { endRequest(feed) }

        do {
            var accounts: [Account] = []
            _ = try await forEachPage(
                method: "profile_connections",
                params: ["handle": handle, "tab": label, "count": 100],
                maxPages: 20,
                timeout: 60,
                map: { try LiveMapper.users(from: $0) }
            ) { accounts.append(contentsOf: $0) }

            try Task.checkCancellation()
            guard !accounts.isEmpty else {
                model?.showToast("No \(label) found for @\(handle)")
                return
            }

            let data = Data(Self.profileConnectionsCSV(accounts: accounts, label: label).utf8)
            let panel = NSSavePanel()
            panel.title = "Export \(label.capitalized)"
            panel.allowedContentTypes = [UTType.commaSeparatedText]
            panel.nameFieldStringValue = "\(handle)-\(label).csv"
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }

            try data.write(to: url)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
            model?.showToast("Exported \(accounts.count) \(label) to CSV")
        } catch {
            guard !(error is CancellationError) else { return }
            model?.showToast("Could not export \(label): \(error.localizedDescription)")
        }
    }

    private static func profileConnectionsCSV(
        accounts: [Account],
        label: String
    ) -> String {
        var lines = [
            "did,handle,name,bio,followers_count,following_count,is_following,is_followed_by,website"
        ]
        for account in accounts {
            let fields = [
                account.id,
                account.handle,
                account.name,
                account.bio,
                String(account.followers),
                String(account.following),
                String(account.isFollowing),
                String(account.isFollowedBy ?? false),
                account.website ?? ""
            ]
            lines.append(fields.map { csvField($0) }.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func loadBookmarks(showLoading: Bool = true) async {
        guard connected, beginRequest("bookmarks") else { return }
        if showLoading {
            isLoadingBookmarks = true
        }
        defer {
            if showLoading {
                isLoadingBookmarks = false
            }
            endRequest("bookmarks")
        }
        let hadPagination = pagination["bookmarks"] != nil

        do {
            let result = try await bridge.request(
                method: "bookmarks",
                params: ["count": 40]
            )
            try Task.checkCancellation()
            let skeets = try await Self.mapSkeets(result)
            store.mergeBookmarks(skeets)
            if !hadPagination {
                initializePagination(
                    feed: "bookmarks",
                    cursor: LiveMapper.nextCursor(from: result)
                )
            }
            markRefreshed("bookmarks")
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    func loadMoreBookmarks() async {
        let feed = "bookmarks"
        guard connected,
              let cursor = pagination[feed]?.nextCursor,
              beginRequest("more-\(feed)"),
              beginLoadingMore(feed: feed) else {
            return
        }
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: "bookmarks",
                params: ["count": 40, "cursor": cursor]
            )
            try Task.checkCancellation()
            let skeets = try await Self.mapSkeets(result)
            let added = store.appendBookmarks(skeets)
            finishLoadingMore(
                feed: feed,
                cursor: Self.continuationCursor(
                    requested: cursor,
                    next: LiveMapper.nextCursor(from: result),
                    added: added
                )
            )
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    nonisolated static func notificationFeed(_ filter: NotificationFilter) -> String {
        "notifications-\(filter.rawValue)"
    }

    func loadNotifications(
        filter: NotificationFilter = .all,
        showLoading: Bool = true,
        treatAsInitial: Bool? = nil
    ) async {
        let feed = Self.notificationFeed(filter)
        guard connected, beginRequest(feed) else { return }
        if showLoading {
            isLoadingNotifications = true
        }
        defer {
            if showLoading {
                isLoadingNotifications = false
            }
            endRequest(feed)
        }
        let hadPagination = pagination[feed] != nil

        do {
            let result = try await bridge.request(
                method: "notifications",
                params: ["count": 40, "type": filter.bridgeType]
            )
            try Task.checkCancellation()
            let items = try await Self.mapOffMain(result) { try LiveMapper.notifications(from: $0) }
            store.mergeNotifications(items, filter: filter)
            await refreshServerUnreadCounts()
            if filter == .all {
                let isInitialLoad = treatAsInitial ?? !hasLoadedNotifications
                hasLoadedNotifications = true
                systemNotifications?.process(items, isInitial: isInitialLoad)
            }
            if !hadPagination {
                initializePagination(
                    feed: feed,
                    cursor: LiveMapper.nextCursor(from: result)
                )
            }
            markRefreshed(feed)
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    /// Check the All stream as soon as a session is ready. Cached notifications
    /// paint first, then this merges new activity and posts banners.
    func checkNotificationsOnLaunch() async {
        guard connected else { return }
        let isFirstEverLaunch = systemNotifications?.hasSeenNotificationHistory == false
        await loadNotifications(
            filter: .all,
            showLoading: false,
            treatAsInitial: isFirstEverLaunch
        )
    }

    /// Notifications are polled even when another panel is open so badges stay
    /// current. The active All feed refreshes itself.
    func refreshNotificationsInBackground(force: Bool = false) async {
        guard connected else { return }
        let feed = Self.notificationFeed(.all)
        if !force, !shouldRefresh(feed: feed, maxAge: backgroundInterval) {
            return
        }
        if let context = model,
           context.selectedSkeet == nil,
           context.selectedPanel == .notifications,
           context.notificationFilter == .all {
            return
        }
        await loadNotifications(filter: .all, showLoading: false)
    }

    /// Poll direct message conversations in the background so unread badges stay current.
    func refreshMessagesInBackground(force: Bool = false) async {
        guard connected else { return }
        let feed = "conversations"
        if !force, !shouldRefresh(feed: feed, maxAge: backgroundInterval) {
            return
        }
        if let context = model,
           context.selectedSkeet == nil,
           context.selectedPanel == .messages {
            return
        }
        await loadConversations(showLoading: false)
    }

    func loadMoreNotifications(filter: NotificationFilter = .all) async {
        let feed = Self.notificationFeed(filter)
        guard connected,
              let cursor = pagination[feed]?.nextCursor,
              beginRequest("more-\(feed)"),
              beginLoadingMore(feed: feed) else {
            return
        }
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: "notifications",
                params: [
                    "count": 40,
                    "cursor": cursor,
                    "type": filter.bridgeType
                ]
            )
            try Task.checkCancellation()
            let items = try await Self.mapOffMain(result) { try LiveMapper.notifications(from: $0) }
            let added = store.appendNotifications(items, filter: filter)
            finishLoadingMore(
                feed: feed,
                cursor: Self.continuationCursor(
                    requested: cursor,
                    next: LiveMapper.nextCursor(from: result),
                    added: added
                )
            )
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    func loadLists(showLoading: Bool = true) async {
        guard connected, beginRequest("lists") else { return }
        if showLoading {
            isLoadingLists = true
        }
        defer {
            if showLoading {
                isLoadingLists = false
            }
            endRequest("lists")
        }

        do {
            let result = try await bridge.request(
                method: "lists",
                params: ["count": 100]
            )
            try Task.checkCancellation()
            let lists = try await Self.mapOffMain(result) { try LiveMapper.lists(from: $0) }
            store.setLists(lists)
            markRefreshed("lists")
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    func createList(
        name: String,
        description: String = "",
        purpose: String = "curatelist",
        model: AppModel? = nil
    ) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard connected, !trimmed.isEmpty else { return }
        let toastModel = model ?? self.model
        do {
            let result = try await bridge.request(
                method: "list_create",
                params: [
                    "name": trimmed,
                    "description": description,
                    "purpose": purpose.lowercased()
                ]
            )
            try Task.checkCancellation()
            if let dictionary = result as? [String: Any],
               let listDictionary = dictionary["list"] as? [String: Any],
               let list = try? LiveMapper.lists(from: ["lists": [listDictionary]]).first {
                store.setLists([list] + store.lists.filter { $0.id != list.id })
            } else {
                await loadLists(showLoading: false)
            }
            lastError = nil
            toastModel?.showToast("List created")
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
            toastModel?.showToast("Couldn’t create list: \(error.localizedDescription)")
        }
    }

    func deleteList(_ list: SunsetList, model: AppModel? = nil) async {
        guard connected else { return }
        let toastModel = model ?? self.model
        do {
            _ = try await bridge.request(
                method: "list_delete",
                params: ["list_id": list.id]
            )
            try Task.checkCancellation()
            store.removeList(id: list.id)
            pagination.removeValue(forKey: "list-\(list.id)")
            if let toastModel, toastModel.selectedListName == list.name {
                toastModel.selectedListName = nil
            }
            lastError = nil
            toastModel?.showToast("List deleted")
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
            toastModel?.showToast("Couldn’t delete list: \(error.localizedDescription)")
        }
    }

    func fetchUserLists(did: String, handle: String?) async -> [SunsetList] {
        guard connected else { return [] }
        do {
            let result = try await bridge.request(
                method: "user_lists",
                params: [
                    "did": did,
                    "handle": (handle ?? "").lowercased(),
                    "count": 100
                ]
            )
            try Task.checkCancellation()
            return try await Self.mapOffMain(result) { try LiveMapper.lists(from: $0) }
        } catch {
            guard !(error is CancellationError) else { return [] }
            lastError = error.localizedDescription
            return []
        }
    }

    func loadEditableLists(for account: Account, model: AppModel? = nil) async -> [SunsetList] {
        guard connected else { return [] }
        let toastModel = model ?? self.model
        do {
            let result = try await bridge.request(
                method: "list_management_lists",
                params: [
                    "did": account.id,
                    "handle": account.handle.lowercased(),
                    "count": 100
                ]
            )
            try Task.checkCancellation()
            let lists = try await Self.mapOffMain(result) { try LiveMapper.lists(from: $0) }
            lastError = nil
            return lists
        } catch {
            guard !(error is CancellationError) else { return [] }
            lastError = error.localizedDescription
            toastModel?.showToast("Couldn’t load lists: \(error.localizedDescription)")
            return []
        }
    }

    func addAccount(_ account: Account, to list: SunsetList, model: AppModel? = nil) async {
        await changeListMembership(
            method: "list_add_member",
            account: account,
            list: list,
            success: "Added to \(list.name)",
            failure: "Couldn’t add to list:",
            model: model
        )
    }

    func removeAccount(_ account: Account, from list: SunsetList, model: AppModel? = nil) async {
        await changeListMembership(
            method: "list_remove_member",
            account: account,
            list: list,
            success: "Removed from \(list.name)",
            failure: "Couldn’t remove from list:",
            model: model
        )
    }

    private func changeListMembership(
        method: String,
        account: Account,
        list: SunsetList,
        success: String,
        failure: String,
        model: AppModel?
    ) async {
        guard connected else { return }
        let toastModel = model ?? self.model
        do {
            _ = try await bridge.request(
                method: method,
                params: [
                    "list_id": list.id,
                    "did": account.id,
                    "user_id": account.id,
                    "handle": account.handle.lowercased()
                ]
            )
            try Task.checkCancellation()
            lastError = nil
            toastModel?.showToast(success)
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
            toastModel?.showToast("\(failure) \(error.localizedDescription)")
        }
    }

    func loadListSkeets(list: SunsetList) async {
        guard connected else { return }
        let requestKey = "list-\(list.id)"
        guard beginRequest(requestKey) else { return }
        defer { endRequest(requestKey) }
        let hadPagination = pagination[requestKey] != nil

        do {
            let result = try await bridge.request(
                method: "list_skeets",
                params: ["list_id": list.id, "count": 40]
            )
            try Task.checkCancellation()
            let skeets = try await Self.mapSkeets(result)
            store.mergeListSkeets(listID: list.id, skeets: skeets)
            if !hadPagination {
                initializePagination(
                    feed: requestKey,
                    cursor: LiveMapper.nextCursor(from: result)
                )
            }
            markRefreshed(requestKey)
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    func loadMoreListSkeets(list: SunsetList) async {
        let feed = "list-\(list.id)"
        guard connected,
              let cursor = pagination[feed]?.nextCursor,
              beginRequest("more-\(feed)"),
              beginLoadingMore(feed: feed) else {
            return
        }
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: "list_skeets",
                params: ["list_id": list.id, "count": 40, "cursor": cursor]
            )
            try Task.checkCancellation()
            let skeets = try await Self.mapSkeets(result)
            let added = store.appendListSkeets(listID: list.id, skeets: skeets)
            finishLoadingMore(
                feed: feed,
                cursor: Self.continuationCursor(
                    requested: cursor,
                    next: LiveMapper.nextCursor(from: result),
                    added: added
                )
            )
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    func search(query: String, tab: ExploreSearchTab = .latest, showLoading: Bool = true) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard connected, !trimmed.isEmpty else { return }

        let tabChanged = activeSearchTab != tab
        let isRefreshingSameQuery = activeSearchQuery == trimmed
            && !tabChanged
            && hasSearchResults(for: tab)

        searchToken += 1
        let token = searchToken
        activeSearchQuery = trimmed
        let feed = "search-\(tab.rawValue)"
        if tabChanged {
            store.clearSearchResults()
            removeSearchPagination()
        } else if !isRefreshingSameQuery {
            pagination.removeValue(forKey: feed)
        }
        activeSearchTab = tab
        if showLoading {
            isLoadingSearch = true
        }
        defer {
            if token == searchToken, showLoading {
                isLoadingSearch = false
            }
        }

        do {
            let result = try await bridge.request(
                method: "search",
                params: ["query": trimmed, "tab": tab.rawValue, "count": 30]
            )
            try Task.checkCancellation()
            guard token == searchToken else { return }
            let results = try await Self.mapOffMain(result) { try LiveMapper.searchResults(from: $0) }
            // People results are accounts only. Leave the skeet cache alone so
            // switching back reloads the matching results.
            let skeets = tab.usesAccounts ? [] : results.skeets
            if isRefreshingSameQuery {
                store.mergeSearchResults(
                    accounts: results.accounts,
                    skeets: skeets
                )
                if pagination[feed] == nil {
                    initializePagination(
                        feed: feed,
                        cursor: LiveMapper.nextCursor(from: result)
                    )
                }
            } else {
                store.setSearchResults(
                    accounts: results.accounts,
                    skeets: skeets
                )
                initializePagination(
                    feed: feed,
                    cursor: LiveMapper.nextCursor(from: result)
                )
            }
            markRefreshed(feed)
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            guard token == searchToken else { return }
            lastError = error.localizedDescription
        }
    }

    func selectSearchTab(_ tab: ExploreSearchTab) async {
        guard tab != activeSearchTab else { return }
        let query = activeSearchQuery
        if query.isEmpty {
            activeSearchTab = tab
            store.clearSearchResults()
            removeSearchPagination()
        } else {
            await search(query: query, tab: tab)
        }
    }

    private func hasSearchResults(for tab: ExploreSearchTab) -> Bool {
        tab.usesAccounts ? !store.searchAccounts.isEmpty : !store.searchSkeets.isEmpty
    }

    /// Tabbed searches keep one pagination key per tab. A query or tab change
    /// drops them all so a stale cursor cannot leak.
    private func removeSearchPagination() {
        let keys = pagination.keys.filter { $0.hasPrefix("search-") }
        for key in keys {
            pagination.removeValue(forKey: key)
        }
    }

    func loadMoreSearch() async {
        let feed = currentSearchFeedKey
        let query = activeSearchQuery
        let tab = activeSearchTab
        let token = searchToken
        guard connected, !query.isEmpty,
              let cursor = pagination[feed]?.nextCursor,
              beginRequest("more-\(feed)"),
              beginLoadingMore(feed: feed) else {
            return
        }
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: "search",
                params: ["query": query, "tab": tab.rawValue, "count": 30, "cursor": cursor]
            )
            try Task.checkCancellation()
            guard token == searchToken else { return }
            let results = try await Self.mapOffMain(result) { try LiveMapper.searchResults(from: $0) }
            let added = tab.usesAccounts
                ? store.appendSearchAccounts(results.accounts)
                : store.appendSearchSkeets(results.skeets)
            let nextCursor = LiveMapper.nextCursor(from: result)
            // Media filters search_posts pages locally, so a page can have
            // zero matches; it keeps paging while the cursor moves.
            let pageCursor = Self.continuationCursor(requested: cursor, next: nextCursor, added: added)
            finishLoadingMore(feed: feed, cursor: pageCursor)
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            guard token == searchToken else { return }
            lastError = error.localizedDescription
        }
    }

    func isLoadingSavedSearch(_ id: UUID) -> Bool {
        loadingSavedSearchIDs.contains(id)
    }

    func loadSavedSearchTimeline(
        id: UUID,
        query: String,
        showLoading: Bool = true
    ) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard connected, !trimmed.isEmpty else { return }

        let feed = "saved-search-\(id.uuidString)"
        let hasExisting = !(store.savedSearchSkeetsByID[id]?.isEmpty ?? true)
        guard beginRequest(feed) else { return }
        savedSearchTokens[id, default: 0] += 1
        let token = savedSearchTokens[id] ?? 0
        if showLoading, !hasExisting {
            loadingSavedSearchIDs.insert(id)
        }
        defer {
            endRequest(feed)
            if savedSearchTokens[id] == token {
                loadingSavedSearchIDs.remove(id)
            }
        }

        do {
            let result = try await bridge.request(
                method: "search",
                params: ["query": trimmed, "tab": "latest", "count": 30]
            )
            try Task.checkCancellation()
            guard savedSearchTokens[id] == token else { return }
            let results = try await Self.mapOffMain(result) {
                try LiveMapper.searchResults(from: $0)
            }
            store.setSavedSearchSkeets(results.skeets, for: id)
            pagination[feed] = FeedPagination(
                nextCursor: LiveMapper.nextCursor(from: result)
            )
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            guard savedSearchTokens[id] == token else { return }
            lastError = error.localizedDescription
        }
    }

    func loadMoreSavedSearchTimeline(id: UUID, query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard connected, !trimmed.isEmpty else { return }
        let feed = "saved-search-\(id.uuidString)"
        guard let page = pagination[feed], page.nextCursor != nil,
              !page.isLoadingMore,
              let cursor = page.nextCursor else { return }
        guard beginRequest("more-\(feed)") else { return }
        guard beginLoadingMore(feed: feed) else {
            endRequest("more-\(feed)")
            return
        }
        let token = savedSearchTokens[id] ?? 0
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: "search",
                params: ["query": trimmed, "tab": "latest", "count": 30, "cursor": cursor]
            )
            try Task.checkCancellation()
            guard savedSearchTokens[id] == token else { return }
            let results = try await Self.mapOffMain(result) {
                try LiveMapper.searchResults(from: $0)
            }
            let added = store.appendSavedSearchSkeets(results.skeets, for: id)
            let nextCursor = LiveMapper.nextCursor(from: result)
            let pageCursor = Self.continuationCursor(requested: cursor, next: nextCursor, added: added)
            finishLoadingMore(feed: feed, cursor: pageCursor)
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            guard savedSearchTokens[id] == token else { return }
            lastError = error.localizedDescription
        }
    }

    func clearSavedSearchState(_ id: UUID) {
        savedSearchTokens[id, default: 0] += 1
        loadingSavedSearchIDs.remove(id)
        pagination.removeValue(forKey: "saved-search-\(id.uuidString)")
        store.clearSavedSearchSkeets(id)
    }

    func clearSearch() {
        searchToken += 1
        isLoadingSearch = false
        activeSearchQuery = ""
        removeSearchPagination()
        store.clearSearchResults()
    }

    func refreshTrends() async {
        guard connected else { return }
        trendsLoaded = false
        await loadTrendsIfNeeded()
    }

    /// Trending topics load once per session. A failed attempt can retry the
    /// next time Explore appears.
    func loadTrendsIfNeeded() async {
        guard connected, !trendsLoaded, !isLoadingTrends,
              beginRequest("trends") else { return }
        isLoadingTrends = true
        defer {
            isLoadingTrends = false
            endRequest("trends")
        }

        do {
            let result = try await bridge.request(method: "trends", params: [:])
            try Task.checkCancellation()
            let mapped = try await Self.mapOffMain(result) { try LiveMapper.trends(from: $0) }
            trends = mapped
            trendsLoaded = true
            trendsError = nil
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            let message = error.localizedDescription
            trendsError = message
            lastError = message
        }
    }

    /// Export one author's local archive as a spreadsheet-safe CSV. Paging is
    /// bounded so a corrupt archive cannot freeze the main actor.
    func exportArchivedSkeetsCSV(authorHandle: String) async {
        var handle = authorHandle.trimmingCharacters(in: .whitespacesAndNewlines)
        if handle.hasPrefix("@") {
            handle = String(handle.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        handle = handle.lowercased()
        guard !handle.isEmpty else { return }

        do {
            let pageSize = 500
            let cap = 10_000
            var skeets: [Skeet] = []
            var offset = 0
            while skeets.count < cap {
                try Task.checkCancellation()
                let page = await SkeetArchiveStore.shared.archivedSkeets(
                    authorHandle: handle,
                    limit: pageSize,
                    offset: offset
                )
                skeets.append(contentsOf: page)
                offset += page.count
                if page.count < pageSize { break }
            }
            guard !skeets.isEmpty else {
                model?.showToast("No archived Skeets for @\(handle)")
                return
            }

            let data = Data(Self.archivedSkeetsCSV(skeets).utf8)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [UTType.commaSeparatedText]
            panel.nameFieldStringValue = "\(handle)-skeets.csv"
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }

            try data.write(to: url)
            do {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: url.path
                )
            } catch {
                NSLog("Couldn’t restrict permissions on exported CSV: \(error.localizedDescription)")
            }
            model?.showToast("Exported \(skeets.count) Skeets to CSV")
        } catch {
            guard !(error is CancellationError) else { return }
            model?.showToast(error.localizedDescription)
        }
    }

    private static func archivedSkeetsCSV(_ skeets: [Skeet]) -> String {
        let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var lines = [
            "uri,cid,author_handle,created_at,text,permalink,like_count,reskeet_count,reply_count,deleted_at"
        ]
        for skeet in skeets {
            let cid = SkeetID.cid(skeet.statusID)
            let rkey = skeet.id.split(separator: "/").last.map(String.init) ?? ""
            let permalink = "https://bsky.app/profile/\(skeet.author.handle)/post/\(rkey)"
            let fields = [
                skeet.id,
                cid,
                skeet.author.handle,
                iso.format(skeet.date),
                skeet.text,
                permalink,
                String(skeet.likeCount),
                String(skeet.reskeetCount),
                String(skeet.replyCount),
                skeet.deletedAt.map { iso.format($0) } ?? ""
            ]
            lines.append(fields.map { Self.csvField($0) }.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Neutralize spreadsheet formulas before CSV quoting.
    private static func csvField(_ value: String) -> String {
        var field = value
        if let first = field.first, "=+-@".contains(first) {
            field = "'" + field
        }
        if field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\r" || $0 == "\n" }) {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }

    /// Detail screens open often. Reuse a recent detail response instead of
    /// asking Bluesky again.
    func needsSkeetDetail(_ skeet: Skeet, maxAge: TimeInterval = 60) -> Bool {
        let resolvedID = store.skeet(withID: skeet.id)?.id ?? skeet.id
        let feeds = Set(["replies-\(skeet.id)", "replies-\(resolvedID)"])
        let last = feeds.compactMap { lastRefreshByFeed[$0] }.max()
        guard let last else { return true }

        // `AppStore` trims reply threads separately from the freshness
        // markers. A recent marker must not hide the fact that the reply list
        // was evicted, because that leaves the detail screen at "0 replies".
        // An empty cached thread for a post with replies is also suspicious:
        // the thread endpoint can occasionally return no rows, and caching
        // that empty result should not hide the conversation for a minute.
        guard store.hasReplyThread(for: skeet),
              skeet.replyCount == 0 || store.replyThreadCount(for: skeet) > 0 else {
            return true
        }
        // Reopening a thread should reconcile the first page when the number
        // of first-level replies no longer matches what Bluesky reports.
        if skeet.replyCount != store.replyThreadDirectCount(for: skeet) {
            return true
        }
        // A reply opened from a feed can have a fresh reply list but no cached
        // parents. Fetching the detail again restores the upward thread chain.
        if !hasCachedAncestorChain(for: skeet) {
            return true
        }
        return Date().timeIntervalSince(last) > maxAge
    }

    /// True when the store already has the full available parent chain. Detail
    /// payloads include ancestors, while feed rows only include a parent ID.
    private func hasCachedAncestorChain(for skeet: Skeet) -> Bool {
        var seen: Set<String> = [SkeetID.uri(skeet.id)]
        var cursor = skeet

        for _ in 0..<detailAncestorLimit {
            guard let rawParentID = cursor.replyToID ?? cursor.replyContext?.statusID,
                  !rawParentID.isEmpty else {
                return true
            }
            let parentID = SkeetID.uri(rawParentID)
            guard !seen.contains(parentID),
                  let parent = store.skeet(withID: parentID) else {
                return false
            }
            seen.insert(parentID)
            cursor = parent
        }
        return true
    }

    /// Fills a blocked placeholder from the archive or the current store. The
    /// returned copy keeps the blocked marker so the label stays visible.
    private func savedCopy(
        of skeet: Skeet,
        archived: SkeetArchiveStore.ArchivedSkeet? = nil
    ) async -> Skeet? {
        var saved = archived
        if saved == nil {
            saved = await SkeetArchiveStore.shared.archivedSkeet(id: skeet.id, viewerID: store.currentAccount.id)
        }
        if saved == nil, !skeet.statusID.isEmpty, skeet.statusID != skeet.id {
            saved = await SkeetArchiveStore.shared.archivedSkeet(id: skeet.statusID, viewerID: store.currentAccount.id)
        }
        if let saved {
            var copy = saved.skeet
            copy.deletedAt = saved.deletedAt
            copy.deletedReason = saved.deletedReason
            return copy
        }
        if let cached = store.skeet(withID: skeet.id),
           cached.author.handle != "blocked" {
            return cached
        }
        return nil
    }

    /// Walks saved parents above a blocked skeet. The thread endpoint stops at
    /// a block, so the local archive is the only way to keep the chain longer.
    private func archivedAncestors(
        above skeet: Skeet,
        excluding: Set<String>
    ) async -> [Skeet] {
        var chain: [Skeet] = []
        var seen = excluding
        seen.insert(skeet.id)
        var parentID = skeet.replyToID
        while let id = parentID,
              !id.isEmpty,
              !seen.contains(id),
              chain.count < detailAncestorLimit {
            guard let saved = await SkeetArchiveStore.shared.archivedSkeet(id: id, viewerID: store.currentAccount.id) else {
                break
            }
            var parent = saved.skeet
            parent.deletedAt = saved.deletedAt
            parent.deletedReason = saved.deletedReason
            chain.append(parent)
            seen.insert(parent.id)
            seen.insert(id)
            parentID = parent.replyToID
        }
        return chain
    }

    /// The archive answers on a serial queue, behind any queued writes. Wait
    /// briefly for it: the saved copy is only a placeholder until the network
    /// replies, so a busy archive must not hold the request back.
    private func archivedCopy(of skeet: Skeet) async -> SkeetArchiveStore.ArchivedSkeet? {
        let id = skeet.id
        let statusID = skeet.statusID
        let viewerID = store.currentAccount.id
        return await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            Task.detached(priority: .userInitiated) {
                var archived = await SkeetArchiveStore.shared.archivedSkeet(id: id, viewerID: viewerID)
                if archived == nil, !statusID.isEmpty {
                    archived = await SkeetArchiveStore.shared.archivedSkeet(id: statusID, viewerID: viewerID)
                }
                once.resume(archived)
            }
            Task.detached {
                try? await Task.sleep(for: .seconds(2))
                once.resume(nil)
            }
        }
    }

    func isLoadingDetail(for skeet: Skeet) -> Bool {
        loadingDetailIDs.contains(SkeetID.uri(skeet.id))
    }

    func loadSkeetDetail(_ skeet: Skeet, showLoading: Bool = true) async {
        let oldFeed = "replies-\(skeet.id)"
        let hadLoadedReplies = store.hasReplyThread(for: skeet)
        // Keyed by the canonical URI: a placeholder (`uri|cid`) and the full
        // post are the same request.
        let canonicalID = SkeetID.uri(skeet.id)
        let requestKey = "detail-\(canonicalID)"
        guard connected, beginRequest(requestKey) else { return }
        if showLoading {
            loadingDetailIDs.insert(canonicalID)
        }
        defer {
            if showLoading {
                loadingDetailIDs.remove(canonicalID)
            }
            endRequest(requestKey)
        }

        // Show the archived copy (including any deletion marker) immediately.
        // A tombstone does not stop the request, since replies can still exist.
        let archived = await archivedCopy(of: skeet)
        // A full post passed in (not a `uri|cid` placeholder or a blocked
        // stub) is at least as fresh as the archive, so keep its counts and
        // only take a deletion marker from the archive.
        let hasFullCopy = skeet.id != skeet.statusID
            && !skeet.isBlocked
            && skeet.author.handle != "blocked"
        if let archived, !(hasFullCopy && archived.deletedAt == nil) {
            var cached = hasFullCopy ? skeet : archived.skeet
            cached.deletedAt = archived.deletedAt
            cached.deletedReason = archived.deletedReason
            store.setDetailSkeet(cached)
            store.replaceSkeet(id: skeet.id, with: cached)
            for context in allModels() {
                context.skeetWasUpdated(oldID: skeet.id, skeet: cached)
            }
        }

        do {
            let result = try await bridge.request(
                method: "skeet_detail",
                params: ["skeet_id": skeet.statusID]
            )
            try Task.checkCancellation()
            let mapped = try await Self.mapDetail(result)
            var blockedIDs = Set(
                mapped.ancestors.filter { $0.isBlocked }.map(\.id)
            )
            if let detail = mapped.skeet, detail.isBlocked {
                blockedIDs.insert(detail.id)
            }
            // The thread request can resolve a status alias or a placeholder
            // to the canonical AT URI. Cache the fetched page before any UI
            // state changes: updating @Published state can invalidate the
            // detail view's task, and the replies must already be stored.
            let resolvedID = store.skeet(withID: skeet.id)?.id
                ?? mapped.skeet?.id
                ?? skeet.id
            let feed = "replies-\(resolvedID)"
            if resolvedID != skeet.id {
                store.moveReplyThread(from: skeet.id, to: resolvedID)
                if let page = pagination.removeValue(forKey: oldFeed) {
                    pagination[feed] = page
                }
                blockedSkeetIDsByDetail[resolvedID] = blockedIDs
            }
            if hadLoadedReplies {
                store.mergeReplies(skeetID: resolvedID, replies: mapped.replies)
            } else {
                store.setReplies(skeetID: resolvedID, replies: mapped.replies)
            }
            blockedSkeetIDsByDetail[skeet.id] = blockedIDs
            // Publish the full parent chain before any further state changes so
            // SkeetDetailView can render every ancestor, not just one level.
            detailAncestorsByID[SkeetID.uri(skeet.id)] = mapped.ancestors
            detailAncestorsByID[SkeetID.uri(mapped.skeet?.id ?? skeet.id)] = mapped.ancestors
            let ancestorIDs = Set(mapped.ancestors.map(\.id))
            var persistedDetail: Skeet?
            var persistedAncestors: [Skeet] = []

            // Store the main post first so the detail view gets replyToID/replyContext
            // even if ancestor storage fails.
            if let detail = mapped.skeet {
                if detail.isBlocked {
                    let display = await savedCopy(of: detail, archived: archived) ?? detail
                    let hasSavedCopy = display.author.handle != "blocked"
                    store.setDetailSkeet(display, archive: hasSavedCopy)
                    store.replaceSkeet(id: skeet.id, with: display, archive: hasSavedCopy)
                    for context in allModels() {
                        context.skeetWasUpdated(oldID: skeet.id, skeet: display)
                    }
                    if hasSavedCopy {
                        persistedDetail = display
                    }
                    let restored = await archivedAncestors(
                        above: display,
                        excluding: ancestorIDs
                    )
                    for parent in restored {
                        store.setDetailSkeet(parent)
                    }
                    persistedAncestors.append(contentsOf: restored)
                } else {
                    store.setDetailSkeet(detail)
                    store.replaceSkeet(id: skeet.id, with: detail)
                    store.refreshNotificationSkeets(with: detail)
                    for context in allModels() {
                        context.skeetWasUpdated(oldID: skeet.id, skeet: detail)
                    }
                    persistedDetail = detail
                }
            }

            var restoredIDs = Set<String>()
            for ancestor in mapped.ancestors {
                if ancestor.isBlocked {
                    if let display = await savedCopy(of: ancestor) {
                        store.setDetailSkeet(display)
                        persistedAncestors.append(display)
                        restoredIDs.insert(display.id)
                        let restored = await archivedAncestors(
                            above: display,
                            excluding: ancestorIDs.union(restoredIDs)
                        )
                        for parent in restored {
                            store.setDetailSkeet(parent)
                            restoredIDs.insert(parent.id)
                        }
                        persistedAncestors.append(contentsOf: restored)
                    } else {
                        store.setDetailSkeet(ancestor, archive: false)
                    }
                } else {
                    store.setDetailSkeet(ancestor)
                    persistedAncestors.append(ancestor)
                    restoredIDs.insert(ancestor.id)
                }
            }
            // Refresh action state for every reply in the thread, including
            // rows on pages that were not reloaded.
            let replyStates = LiveMapper.replyStates(from: result)
            if !replyStates.isEmpty {
                store.updateReplyActionStates(skeetID: resolvedID, states: replyStates)
            }
            // Keep a saved copy of replies that vanished from the server and
            // give it the same "Deleted" badge the timeline uses. Skip this
            // when the endpoint returned a capped thread, since absence from a
            // partial list does not prove a reply was deleted.
            if hadLoadedReplies, let liveReplyIDs = LiveMapper.replyIDs(from: result) {
                let missing = store.replyThreadIDs(skeetID: resolvedID)
                    .subtracting(liveReplyIDs)
                if !missing.isEmpty {
                    let reason = "Deleted from Bluesky"
                    let marked = store.markRepliesDeleted(
                        skeetID: resolvedID,
                        missingIDs: missing,
                        reason: reason
                    )
                    for id in marked {
                        SkeetArchiveStore.shared.markDeleted(
                            skeetID: id,
                            reason: reason
                        )
                    }
                }
            }

            var fetched = persistedAncestors
            if let persistedDetail {
                fetched.insert(persistedDetail, at: 0)
            }
            fetched.append(contentsOf: mapped.replies)
            if !fetched.isEmpty {
                SkeetArchiveStore.shared.upsert(skeets: fetched, viewerID: store.currentAccount.id)
            }
            SkeetArchiveStore.shared.clearDeleted(skeetID: skeet.id)
            if let detail = mapped.skeet, detail.id != skeet.id {
                SkeetArchiveStore.shared.clearDeleted(skeetID: detail.id)
            }

            if !hadLoadedReplies || pagination[feed] == nil {
                pagination[feed] = FeedPagination(
                    nextCursor: LiveMapper.nextCursor(from: result)
                )
            }
            markRefreshed(feed)
            if feed != oldFeed {
                markRefreshed(oldFeed)
            }
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            guard let code = (error as? BridgeError)?.errorCode,
                  code == "skeet_unavailable" || code == "not_found" else {
                lastError = error.localizedDescription
                return
            }
            let deletedAt = Date()
            let reason = "Deleted from Bluesky"
            let live = store.skeet(withID: skeet.id)
            var current = archived?.skeet ?? live ?? skeet
            // The archive keeps no viewer state, so take it from the copy on
            // screen: a deleted skeet you liked still shows as liked.
            if let live {
                current.isLiked = live.isLiked
                current.isReskeeted = live.isReskeeted
                current.isBookmarked = live.isBookmarked
            }
            current.deletedAt = deletedAt
            current.deletedReason = reason
            // The store's marker updates an existing row. Seed it first so a
            // skeet that never appeared in a timeline still gets a tombstone.
            SkeetArchiveStore.shared.upsert(skeet: current, viewerID: store.currentAccount.id)
            SkeetArchiveStore.shared.markDeleted(
                skeetID: skeet.id,
                reason: reason,
                at: deletedAt
            )
            store.setDetailSkeet(current)
            store.replaceSkeet(id: skeet.id, with: current)
            for context in allModels() {
                context.skeetWasUpdated(oldID: skeet.id, skeet: current)
            }
            lastError = nil
        }
    }

    func loadMoreReplies(for skeet: Skeet) async {
        let resolvedID = store.skeet(withID: skeet.id)?.id ?? skeet.id
        let feed = "replies-\(resolvedID)"
        guard connected,
              let cursor = pagination[feed]?.nextCursor,
              beginRequest("more-\(feed)"),
              beginLoadingMore(feed: feed) else {
            return
        }
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: "skeet_detail",
                params: ["skeet_id": skeet.statusID, "cursor": cursor]
            )
            try Task.checkCancellation()
            let replies = try await Self.mapReplies(result)
            let added = store.appendReplies(skeetID: resolvedID, replies: replies)
            let replyStates = LiveMapper.replyStates(from: result)
            if !replyStates.isEmpty {
                store.updateReplyActionStates(skeetID: resolvedID, states: replyStates)
            }
            finishLoadingMore(
                feed: feed,
                cursor: Self.continuationCursor(
                    requested: cursor,
                    next: LiveMapper.nextCursor(from: result),
                    added: added
                )
            )
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    func loadConversations(showLoading: Bool = true) async {
        guard connected, beginRequest("conversations") else { return }
        if showLoading {
            isLoadingMessages = true
        }
        defer {
            if showLoading {
                isLoadingMessages = false
            }
            endRequest("conversations")
        }

        do {
            let isInitialDM = !(systemNotifications?.hasSeenDMHistory ?? true)
            let result = try await bridge.request(method: "dm_conversations")
            try Task.checkCancellation()
            let results = try await Self.mapOffMain(result) { try LiveMapper.conversations(from: $0) }
            store.setConversations(results.conversations)
            store.setRecentDMRecipients(results.recipients)
            await refreshServerUnreadCounts()
            markRefreshed("conversations")
            systemNotifications?.processConversations(results.conversations, isInitial: isInitialDM)
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    nonisolated static func conversationFeed(_ conversationID: String) -> String {
        "dm-\(conversationID)"
    }

    @discardableResult
    func loadConversation(
        _ conversation: Conversation,
        showLoading: Bool = true
    ) async -> String? {
        guard connected else { return "Not connected" }
        let feed = Self.conversationFeed(conversation.id)
        guard beginRequest(feed) else { return nil }
        if showLoading { isLoadingConversation = true }
        defer {
            if showLoading { isLoadingConversation = false }
            endRequest(feed)
        }

        do {
            // A placeholder conversation has no Bluesky conversation ID, so let
            // the bridge resolve it from the member DID.
            let isPlaceholder = conversation.id.hasPrefix("local-")
            let result = try await bridge.request(
                method: "dm_history",
                params: [
                    "user_id": conversation.participant.id,
                    "conversation_id": isPlaceholder ? "" : conversation.id
                ]
            )
            try Task.checkCancellation()
            let messages = try await Self.mapOffMain(result) { try LiveMapper.messages(from: $0) }
            store.ensureConversation(conversation)
            store.setMessages(conversationID: conversation.id, messages: messages)
            await markConversationRead(conversation)
            initializePagination(
                feed: feed,
                cursor: LiveMapper.nextCursor(from: result)
            )
            markRefreshed(feed)
            lastError = nil
            return nil
        } catch {
            guard !(error is CancellationError) else { return nil }
            lastError = error.localizedDescription
            return error.localizedDescription
        }
    }

    func loadOlderMessages(_ conversation: Conversation) async {
        let feed = Self.conversationFeed(conversation.id)
        guard connected,
              let cursor = pagination[feed]?.nextCursor,
              beginRequest("more-\(feed)"),
              beginLoadingMore(feed: feed) else {
            return
        }
        defer { endRequest("more-\(feed)") }

        do {
            let result = try await bridge.request(
                method: "dm_history",
                params: [
                    "user_id": conversation.participant.id,
                    "conversation_id": conversation.id,
                    "cursor": cursor
                ]
            )
            try Task.checkCancellation()
            let messages = try await Self.mapOffMain(result) { try LiveMapper.messages(from: $0) }
            let added = store.prependMessages(
                conversationID: conversation.id,
                messages: messages
            )
            finishLoadingMore(
                feed: feed,
                cursor: Self.continuationCursor(
                    requested: cursor,
                    next: LiveMapper.nextCursor(from: result),
                    added: added
                )
            )
            lastError = nil
        } catch {
            finishLoadingMore(feed: feed, cursor: cursor)
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
        }
    }

    @discardableResult
    func sendDirectMessage(
        handle: String,
        text: String,
        media: [String: Any]? = nil
    ) async throws -> Account? {
        guard connected else {
            throw BridgeError.notRunning
        }
        let normalized = handle.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        guard !normalized.isEmpty else {
            throw BridgeError.invalidResponse("Enter a handle to message.")
        }

        let temporaryURL = media.flatMap(temporaryMediaURL(from:))
        defer {
            if let temporaryURL {
                try? FileManager.default.removeItem(at: temporaryURL)
            }
        }

        var params: [String: Any] = ["handle": normalized, "text": text]
        if let media {
            params["media"] = media
        }

        let result = try await bridge.request(
            method: "send_dm",
            params: params,
            timeout: 300
        )
        let account = try LiveMapper.account(fromResult: result)
        if let message = LiveMapper.sentMessage(from: result) {
            store.recordSentDM(account: account, message: message)
        }
        return account
    }

    func deleteDirectMessage(
        _ message: Message,
        in conversation: Conversation
    ) async -> Bool {
        guard connected else { return false }
        do {
            _ = try await bridge.request(
                method: "delete_dm",
                params: [
                    "message_id": message.id,
                    "conversation_id": conversation.id
                ]
            )
            store.removeMessage(
                conversationID: conversation.id,
                messageID: message.id
            )
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func toggleDMReaction(
        _ message: Message,
        in conversation: Conversation,
        emoji: String
    ) async -> Bool {
        guard connected else { return false }
        let isRemoving = message.reactions.contains {
            $0.emoji == emoji && $0.isMine
        }
        do {
            _ = try await bridge.request(
                method: "dm_reaction",
                params: [
                    "action": isRemoving ? "remove" : "add",
                    "message_id": message.id,
                    "conversation_id": conversation.id,
                    "user_id": conversation.participant.id,
                    "emoji": emoji
                ]
            )
            if isRemoving {
                store.removeMessageReaction(
                    conversationID: conversation.id,
                    messageID: message.id,
                    emoji: emoji
                )
            } else {
                store.addMessageReaction(
                    conversationID: conversation.id,
                    messageID: message.id,
                    emoji: emoji
                )
            }
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private func temporaryMediaURL(from item: [String: Any]) -> URL? {
        guard item["temporary"] as? Bool == true,
              let path = item["path"] as? String else {
            return nil
        }
        let url = URL(fileURLWithPath: path)
        guard url.path.hasPrefix(FileManager.default.temporaryDirectory.path) else {
            return nil
        }
        return url
    }

    func toggleFollow(_ account: Account, model: AppModel? = nil) async {
        guard connected else { return }
        let requestKey = "follow-\(account.handle.lowercased())"
        guard beginRequest(requestKey) else { return }
        defer { endRequest(requestKey) }

        let current = store.profileAccount(for: account.handle) ?? account
        let shouldFollow = !current.isFollowing

        applyFollowState(account: current, isFollowing: shouldFollow)

        do {
            _ = try await bridge.request(
                method: shouldFollow ? "follow" : "unfollow",
                params: ["user_id": current.id]
            )
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            applyFollowState(account: current, isFollowing: !shouldFollow)
            (model ?? self.model)?.showToast(
                shouldFollow ? "Error following account" : "Error unfollowing account"
            )
        }
    }

    /// Apply a follow result everywhere it is shown, including cached
    /// connection-list rows.
    private func applyFollowState(account: Account, isFollowing: Bool) {
        store.setFollowing(account: account, isFollowing: isFollowing)
        let key = account.handle.lowercased()
        for (feed, users) in profileConnectionsUsers {
            var changed = false
            var updated = users
            for index in updated.indices
            where updated[index].handle.lowercased() == key || updated[index].id == account.id {
                if updated[index].isFollowing != isFollowing {
                    updated[index].isFollowing = isFollowing
                    changed = true
                }
            }
            if changed { profileConnectionsUsers[feed] = updated }
        }
    }

    /// Block an account through the bridge and report the result with a toast.
    func blockUser(_ account: Account, model: AppModel) async {
        guard connected else { return }
        do {
            _ = try await bridge.request(
                method: "block",
                params: ["did": account.id]
            )
            try Task.checkCancellation()
            ServerModerationStore.shared.addBlocked(account)
            lastError = nil
            model.showToast("Blocked @\(account.handle)")
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
            model.showToast(error.localizedDescription)
        }
    }

    /// Bluesky owns the unread count. Local notification rows can be pruned or
    /// merged, so refresh both counts from the server.
    func refreshServerUnreadCounts() async {
        guard connected else { return }
        do {
            // Independent bridge calls, run concurrently to keep badge refresh quick.
            async let notificationResult = bridge.request(
                method: "notification_unread_count",
                params: [:]
            )
            async let messageResult = bridge.request(
                method: "dm_unread_counts",
                params: [:]
            )
            let (notificationResponse, messageResponse) = try await (
                notificationResult,
                messageResult
            )
            let notificationCount = LiveMapper.int(
                (notificationResponse as? [String: Any])?["count"]
            )
            let messageCount = LiveMapper.int((messageResponse as? [String: Any])?["count"])
            store.applyServerUnreadCounts(
                notifications: notificationCount,
                messages: messageCount
            )
        } catch {
            // A stale count is better than interrupting a timeline refresh.
        }
    }

    /// Tell Bluesky where the notification stream has been read up to.
    func markNotificationsRead() async {
        guard connected else { return }
        do {
            _ = try await bridge.request(method: "mark_notifications_read", params: [:])
        } catch {
            // Local read state is already applied. The next refresh retries.
        }
    }

    func markConversationRead(_ conversation: Conversation) async {
        guard connected else { return }
        do {
            _ = try await bridge.request(
                method: "mark_dm_read",
                params: ["conversation_id": conversation.id]
            )
            store.markConversationRead(id: conversation.id)
        } catch {
            // Leave the local unread badge until the server accepts the receipt.
        }
    }

    func markAllDMsRead() async {
        guard connected else { return }
        do {
            let result = try await bridge.request(
                method: "mark_all_dm_read",
                params: [:]
            )
            let updated = LiveMapper.int((result as? [String: Any])?["updated_count"])
            store.markAllConversationsRead()
            model?.showToast(
                updated > 0
                    ? "Marked \(updated) conversations as read"
                    : "All direct messages are read"
            )
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
            model?.showToast(error.localizedDescription)
        }
    }

    private static func accountListRequest(
        _ source: AccountListSource,
        cursor: String?
    ) -> (method: String, params: [String: Any]) {
        var params: [String: Any] = ["count": AccountListSource.pageSize]

        switch source {
        case .skeetLikes(let reference):
            params["skeet_id"] = reference
        case .skeetReskeets(let reference):
            params["skeet_id"] = reference
        case .skeetQuotes(let reference):
            params["skeet_id"] = reference
        case .muted, .blocked:
            break
        case .listMembers(let listID):
            params["list_id"] = listID
        }

        if let cursor {
            params["cursor"] = cursor
        }
        return (source.bridgeMethod, params)
    }

    private static func accountListRequestKey(_ source: AccountListSource) -> String {
        switch source {
        case .skeetLikes(let reference): return "account-list-likes-\(reference)"
        case .skeetReskeets(let reference): return "account-list-reskeets-\(reference)"
        case .skeetQuotes(let reference): return "account-list-quotes-\(reference)"
        case .muted: return "account-list-muted"
        case .blocked: return "account-list-blocked"
        case .listMembers(let listID): return "account-list-members-\(listID)"
        }
    }

    /// Stable observable state for one account list, shared with auxiliary
    /// windows that receive bridge updates.
    func accountListState(for source: AccountListSource) -> AccountListState {
        if let existing = accountListStates[source] { return existing }
        let state = AccountListState(source: source)
        accountListStates[source] = state
        return state
    }

    func releaseAccountListState(_ source: AccountListSource) {
        accountListStates.removeValue(forKey: source)
    }

    func loadAccountList(_ source: AccountListSource) async -> AccountListState? {
        let state = accountListState(for: source)
        if !state.accounts.isEmpty || state.isLoadingInitial { return state }
        guard connected else { return nil }

        let key = Self.accountListRequestKey(source)
        guard beginRequest(key) else { return nil }

        state.startLoadingInitial()
        defer {
            state.finishLoadingInitial()
            endRequest(key)
        }

        let request = Self.accountListRequest(source, cursor: nil)
        do {
            let result = try await bridge.request(method: request.method, params: request.params)
            try Task.checkCancellation()
            let users = try await Self.mapOffMain(result) {
                try LiveMapper.users(from: $0)
            }
            state.set(users: users, cursor: LiveMapper.nextCursor(from: result))
            lastError = nil
            return state
        } catch {
            guard !(error is CancellationError) else {
                accountListStates[source] = nil
                return nil
            }
            lastError = error.localizedDescription
            state.fail(error.localizedDescription)
            return state
        }
    }

    func loadMoreAccounts(for source: AccountListSource) async {
        guard connected,
              let state = accountListStates[source],
              state.canLoadMore,
              !state.isLoadingMore,
              let cursor = state.cursor else {
            return
        }

        state.startLoadingMore()
        defer { state.finishLoadingMore() }

        let request = Self.accountListRequest(source, cursor: cursor)
        do {
            let result = try await bridge.request(method: request.method, params: request.params)
            try Task.checkCancellation()
            let users = try await Self.mapOffMain(result) {
                try LiveMapper.users(from: $0)
            }
            state.append(users: users, cursor: LiveMapper.nextCursor(from: result))
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            state.fail(error.localizedDescription)
            lastError = error.localizedDescription
        }
    }

    func loadAccountDetails(_ account: Account, force: Bool = false) async {
        let key = account.handle
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !key.isEmpty else { return }
        if !force {
            // Paint the archived snapshot first, then refresh from the bridge.
            if let cached = await cachedProfileHeaderExtras(for: account) {
                if accountDetails[key] == nil, let details = cached.details {
                    accountDetails[key] = details
                }
                if let refreshed = cached.detailsRefreshedAt,
                   Date().timeIntervalSince(refreshed) < 120 {
                    return
                }
            }
        }
        guard connected, beginRequest("account-details-\(key)") else { return }
        defer { endRequest("account-details-\(key)") }

        do {
            let result = try await bridge.request(
                method: "account_details",
                params: ["handle": key, "force": force]
            )
            try Task.checkCancellation()
            let details = try await Self.mapOffMain(result) {
                try LiveMapper.accountDetails(from: $0)
            }
            accountDetails[key] = details
            pruneEphemeralCaches()
            SkeetArchiveStore.shared.saveProfileHeaderExtras(
                viewerID: store.currentAccount.id,
                accountID: account.id,
                handle: key,
                details: details
            )
            storeCachedProfileHeaderExtras(key: key, details: details)
            // Local observation only. Bluesky's viewer block state is the
            // source of truth.
            let viewerID = store.currentAccount.id
            if viewerID.hasPrefix("did:"), account.id.hasPrefix("did:") {
                if details.accountBlocksViewer {
                    SkeetArchiveStore.shared.recordRelationship(
                        ownerID: viewerID,
                        targetID: account.id,
                        type: "blocked_by",
                        source: "account_details",
                        target: account
                    )
                } else {
                    SkeetArchiveStore.shared.removeRelationship(
                        ownerID: viewerID,
                        targetID: account.id,
                        type: "blocked_by"
                    )
                }
            }
            accountDetailsErrors[key] = nil
            lastError = nil
        } catch {
            guard !(error is CancellationError) else { return }
            let message = error.localizedDescription
            accountDetailsErrors[key] = message
            lastError = message
        }
    }

    func loadServerModeration() async {
        guard connected else { return }
        do {
            let mutedResult = try await bridge.request(
                method: "muted_users",
                params: ["count": AccountListSource.pageSize]
            )
            let muted = try await Self.mapOffMain(mutedResult) {
                try LiveMapper.users(from: $0)
            }
            let blockedResult = try await bridge.request(
                method: "blocked_users",
                params: ["count": AccountListSource.pageSize]
            )
            let blocked = try await Self.mapOffMain(blockedResult) {
                try LiveMapper.users(from: $0)
            }
            let moderation = ServerModerationStore.shared
            moderation.replaceMuted(
                muted,
                hasMore: LiveMapper.nextCursor(from: mutedResult) != nil
            )
            moderation.replaceBlocked(
                blocked,
                hasMore: LiveMapper.nextCursor(from: blockedResult) != nil
            )
        } catch {
            // Moderation lists are auxiliary. Keep any state already loaded.
        }
    }

    func setServerMute(_ account: Account, muted: Bool, model: AppModel) async {
        guard connected else { return }
        do {
            _ = try await bridge.request(
                method: muted ? "mute_user" : "unmute_user",
                params: ["did": account.id]
            )
            try Task.checkCancellation()
            let moderation = ServerModerationStore.shared
            if muted {
                moderation.addMuted(account)
            } else {
                moderation.removeMuted(account)
            }
            accountListStates[.muted]?.remove(account)
            lastError = nil
            model.showToast(
                muted ? "Muted @\(account.handle) on Bluesky" : "Unmuted @\(account.handle) on Bluesky"
            )
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
            model.showToast(error.localizedDescription)
        }
    }

    func unblockUser(_ account: Account, model: AppModel) async {
        guard connected else { return }
        do {
            _ = try await bridge.request(
                method: "unblock_user",
                params: ["did": account.id]
            )
            try Task.checkCancellation()
            ServerModerationStore.shared.removeBlocked(account)
            accountListStates[.blocked]?.remove(account)
            lastError = nil
            model.showToast("Unblocked @\(account.handle) on Bluesky")
        } catch {
            guard !(error is CancellationError) else { return }
            lastError = error.localizedDescription
            model.showToast(error.localizedDescription)
        }
    }

    func showServerMutedAccounts() async {
        guard let state = await loadAccountList(.muted) else { return }
        windows?.openAccountList(
            title: "Muted Accounts",
            source: .muted,
            state: state,
            onRemove: { [weak self] account in
                guard let self, let model = self.model else { return }
                Task { await self.setServerMute(account, muted: false, model: model) }
            }
        )
    }

    func showServerBlockedAccounts() async {
        guard let state = await loadAccountList(.blocked) else { return }
        windows?.openAccountList(
            title: "Blocked Accounts",
            source: .blocked,
            state: state,
            onRemove: { [weak self] account in
                guard let self, let model = self.model else { return }
                Task { await self.unblockUser(account, model: model) }
            }
        )
    }

    func showListMembers(_ list: SunsetList) async {
        let source = AccountListSource.listMembers(list.id)
        guard let state = await loadAccountList(source) else { return }
        windows?.openAccountList(
            title: "Members · \(list.name)",
            source: source,
            state: state,
            onRemove: nil
        )
    }

    @discardableResult
    func createSkeet(
        text: String,
        replyTo: String? = nil,
        quoteURL: String? = nil,
        media: [[String: Any]] = []
    ) async throws -> Skeet? {
        videoUploadProgress = nil
        defer { videoUploadProgress = nil }
        let temporaryMediaURLs = media.compactMap { item -> URL? in
            guard item["temporary"] as? Bool == true,
                  let path = item["path"] as? String else {
                return nil
            }
            let url = URL(fileURLWithPath: path)
            guard url.path.hasPrefix(FileManager.default.temporaryDirectory.path) else {
                return nil
            }
            return url
        }
        defer {
            for url in temporaryMediaURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }

        guard connected else {
            throw BridgeError.notRunning
        }

        var params: [String: Any] = ["text": text]
        if let replyTo, !replyTo.isEmpty {
            params["reply_to"] = replyTo
        }
        if let quoteURL, !quoteURL.isEmpty {
            params["attachment_url"] = quoteURL
        }
        if !media.isEmpty {
            params["media"] = media
        }

        let result = try await bridge.request(
            method: "create_skeet",
            params: params,
            timeout: 900
        )
        let created = LiveMapper.createdSkeet(from: result)
        if let skeet = created {
            // Stage the skeet behind "Show new skeets" instead of inserting at index 0.
            // A direct prepend shifts every row and makes the timeline jump.
            stageHomeSkeets([skeet], following: false)
            stageHomeSkeets([skeet], following: true)
            // Show a reply in its parent's thread right away. Bluesky can take
            // a moment to index it, and the parent's count must match.
            if let replyTo, !replyTo.isEmpty {
                store.addLocalReply(skeet, to: skeet.replyToID ?? SkeetID.uri(replyTo))
            }
        }

        // Refreshing Home here would clear staged Home skeets while the user is
        // on another tab. The active screen refreshes on its normal schedule.
        return created
    }

    @discardableResult
    func deleteSkeet(_ skeet: Skeet) async -> Bool {
        guard connected else { return false }
        do {
            _ = try await bridge.request(
                method: "delete_skeet",
                params: ["skeet_id": skeet.statusID]
            )
            SkeetArchiveStore.shared.upsert(skeet: skeet)
            SkeetArchiveStore.shared.markDeleted(
                skeetID: skeet.id,
                reason: "Deleted from Bluesky"
            )
            store.removeSkeet(id: skeet.id)
            for context in allModels() {
                context.skeetWasDeleted(id: skeet.id)
            }
            model?.showToast("Skeet deleted")
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            model?.showToast(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func setPinnedPost(uri: String?, model: AppModel? = nil) async -> Bool {
        guard connected else { return false }
        do {
            let result = try await bridge.request(
                method: "set_pinned_post",
                params: ["uri": uri ?? ""],
                timeout: 30
            )
            let dictionary = result as? [String: Any] ?? [:]
            let pinned = (dictionary["pinned"] as? Bool) ?? (uri != nil)
            model?.showToast(pinned ? "Skeet pinned to your profile" : "Pinned Skeet removed")
            lastError = nil
            return true
        } catch {
            guard !(error is CancellationError) else { return false }
            lastError = error.localizedDescription
            model?.showToast(error.localizedDescription)
            return false
        }
    }

    /// The like button updates the store first, so the heart fills right away.
    /// On failure, roll back only if the skeet is still optimistic.
    func setLike(_ skeet: Skeet, liked: Bool, model: AppModel? = nil) async {
        guard connected else { return }
        let method = liked ? "like" : "unlike"
        do {
            _ = try await bridge.request(
                method: method,
                params: ["skeet_id": skeet.statusID]
            )
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            if let current = store.skeet(withID: skeet.id) {
                guard current.isLiked == liked else { return }
            }
            store.setLike(
                skeetID: skeet.id,
                isLiked: skeet.isLiked,
                likeCount: skeet.likeCount
            )
            (model ?? self.model)?.showToast(
                liked ? "Error liking Skeet" : "Error unliking Skeet"
            )
        }
    }

    func toggleLike(_ skeet: Skeet, model: AppModel? = nil) async {
        await setLike(skeet, liked: !skeet.isLiked, model: model)
    }

    /// The reskeet button updates the store first. On failure, roll back only
    /// if the skeet is still optimistic.
    func toggleReskeet(_ skeet: Skeet, model: AppModel? = nil) async {
        guard connected else { return }
        let reskeeted = !skeet.isReskeeted
        let method = reskeeted ? "reskeet" : "unreskeet"
        do {
            _ = try await bridge.request(
                method: method,
                params: ["skeet_id": skeet.statusID]
            )
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            if let current = store.skeet(withID: skeet.id) {
                guard current.isReskeeted == reskeeted else { return }
            }
            store.setReskeet(
                skeetID: skeet.id,
                isReskeeted: skeet.isReskeeted,
                reskeetCount: skeet.reskeetCount
            )
            (model ?? self.model)?.showToast(
                reskeeted ? "Error reskeeting" : "Error undoing reskeet"
            )
        }
    }

    /// The bookmark button updates the store first. On failure, roll back only
    /// if the skeet is still optimistic.
    func toggleBookmark(_ skeet: Skeet, model: AppModel? = nil) async {
        guard connected else { return }
        let bookmarked = !skeet.isBookmarked
        let method = bookmarked ? "bookmark" : "unbookmark"
        do {
            _ = try await bridge.request(
                method: method,
                params: ["skeet_id": skeet.statusID]
            )
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            if let current = store.skeet(withID: skeet.id) {
                guard current.isBookmarked == bookmarked else { return }
            }
            store.setBookmark(
                skeetID: skeet.id,
                isBookmarked: skeet.isBookmarked,
                bookmarkCount: skeet.bookmarkCount
            )
            (model ?? self.model)?.showToast(
                bookmarked ? "Error bookmarking Skeet" : "Error removing bookmark"
            )
        }
    }

    nonisolated static func pythonPath() -> String? {
        let fileManager = FileManager.default

        if let override = ProcessInfo.processInfo.environment["SUNSET_PYTHON"],
           !override.isEmpty,
           fileManager.isExecutableFile(atPath: override) {
            return override
        }

        if let resourceURL = Bundle.main.resourceURL {
            let bundled = resourceURL.appendingPathComponent("python/bin/python3").path
            if fileManager.isExecutableFile(atPath: bundled) {
                return bundled
            }
        }

        // Development fallback: Sunset/python/venv next to the build folder.
        let repoRoot = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let venv = repoRoot.appendingPathComponent("python/venv/bin/python3").path
        if fileManager.isExecutableFile(atPath: venv) {
            return venv
        }

        if fileManager.isExecutableFile(atPath: "/usr/bin/python3") {
            return "/usr/bin/python3"
        }

        return nil
    }

    nonisolated static func bridgeScriptPath() -> String? {
        if let url = Bundle.main.url(forResource: "bridge", withExtension: "py") {
            return url.path
        }
        let repoRoot = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fallback = repoRoot.appendingPathComponent("Resources/bridge.py").path
        if FileManager.default.fileExists(atPath: fallback) {
            return fallback
        }
        return nil
    }

    nonisolated private static var supportDirectory: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        return support.appendingPathComponent("Sunset", isDirectory: true)
    }

    nonisolated static var cookiesURL: URL {
        supportDirectory.appendingPathComponent("session.json")
    }

    nonisolated static var oauthAccountURL: URL {
        supportDirectory.appendingPathComponent("oauth-account.json")
    }

    /// The bridge writes this after a successful browser sign-in so the app
    /// can restore the OAuth session on launch. The DID is not a secret.
    nonisolated static func oauthAccountInfo() -> (did: String, handle: String, service: String)? {
        guard let data = try? Data(contentsOf: oauthAccountURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let did = object["did"] as? String, did.hasPrefix("did:") else {
            return nil
        }
        return (
            did,
            object["handle"] as? String ?? "",
            object["service"] as? String ?? ""
        )
    }

    nonisolated static func clearOAuthAccount() {
        try? FileManager.default.removeItem(at: oauthAccountURL)
    }

    nonisolated static func loadStoredCookies() -> [String: String]? {
        if let cookies = SessionKeychain.load(), !cookies.isEmpty {
            // Keychain has the session, so remove the plaintext session file.
            removeLegacySessionFile()
            return cookies
        }

        // Load a saved session from session.json when the Keychain is empty.
        guard let data = try? Data(contentsOf: cookiesURL),
              let cookies = try? normalizeCookies(data: data),
              !cookies.isEmpty else {
            return nil
        }
        if SessionKeychain.save(cookies) {
            removeLegacySessionFile()
            NSLog("Sunset: migrated the saved session to the macOS Keychain.")
        } else {
            // Keep session.json when the Keychain save fails so the user is not
            // signed out.
            NSLog("Sunset: couldn’t migrate the saved session to the macOS Keychain.")
        }
        return cookies
    }

    nonisolated static func saveCookies(_ cookies: [String: String]) {
        _ = SessionKeychain.save(cookies)
        // Remove session.json after saving to the Keychain.
        removeLegacySessionFile()
    }

    nonisolated static func clearStoredCookies() {
        SessionKeychain.clear()
        removeLegacySessionFile()
    }

    private nonisolated static func removeLegacySessionFile() {
        try? FileManager.default.removeItem(at: cookiesURL)
    }

    nonisolated static func normalizeCookies(data: Data) throws -> [String: String] {
        let object = try JSONSerialization.jsonObject(with: data)

        if let dictionary = object as? [String: String] {
            return dictionary
        }

        if let array = object as? [[String: Any]] {
            var result: [String: String] = [:]
            for item in array {
                if let name = item["name"] as? String,
                   let value = item["value"] as? String {
                    result[name] = value
                }
            }
            return result
        }

        if let dictionary = object as? [String: Any] {
            var result: [String: String] = [:]
            for (key, value) in dictionary {
                if let string = value as? String {
                    result[key] = string
                }
            }
            return result
        }

        throw BridgeError.invalidResponse("session.json must be a dictionary containing a Bluesky session string.")
    }
}

enum LiveMapper {
    static func skeets(from result: Any) throws -> [Skeet] {
        guard let dictionary = result as? [String: Any],
              let rawSkeets = dictionary["skeets"] as? [[String: Any]] else {
            throw BridgeError.invalidResponse("Expected a Skeets array from the bridge.")
        }
        return rawSkeets.compactMap { skeet(from: $0) }
    }

    static func replies(from result: Any, limit: Int? = nil) throws -> [Skeet] {
        guard let dictionary = result as? [String: Any] else {
            throw BridgeError.invalidResponse("Expected Skeet detail from the bridge.")
        }
        let rawReplies = dictionary["replies"] as? [[String: Any]] ?? []
        let selected = limit.map { Array(rawReplies.prefix($0)) } ?? rawReplies
        return selected.compactMap { skeet(from: $0) }
    }

    /// Canonical IDs of every reply the thread endpoint returned. Nil when the
    /// response was capped, because absence from a partial list does not prove
    /// that a cached reply was deleted.
    static func replyIDs(from result: Any) -> Set<String>? {
        guard let dictionary = result as? [String: Any] else { return nil }
        if bool(dictionary["replies_truncated"]) { return nil }
        guard let raw = dictionary["reply_ids"] as? [String] else { return nil }
        return Set(raw.map(SkeetID.uri))
    }

    /// Fresh action state for every reply the thread endpoint returned,
    /// keyed by canonical reply ID.
    static func replyStates(from result: Any) -> [String: ReplyActionState] {
        guard let dictionary = result as? [String: Any],
              let rawStates = dictionary["reply_states"] as? [[String: Any]] else {
            return [:]
        }
        var states: [String: ReplyActionState] = [:]
        for item in rawStates {
            guard let id = string(item["id"]) else { continue }
            states[SkeetID.uri(id)] = ReplyActionState(
                replyCount: int(item["reply_count"]),
                replyDisabled: bool(item["reply_disabled"]),
                reskeetCount: int(item["reskeet_count"]),
                likeCount: int(item["like_count"]),
                bookmarkCount: int(item["bookmark_count"]),
                isLiked: bool(item["is_liked"]),
                isReskeeted: bool(item["is_reskeeted"]),
                isBookmarked: bool(item["is_bookmarked"])
            )
        }
        return states
    }

    static func detailSkeet(from result: Any) -> Skeet? {
        guard let dictionary = result as? [String: Any],
              let rawSkeet = dictionary["skeet"] as? [String: Any] else {
            return nil
        }
        return skeet(from: rawSkeet)
    }

    /// Ancestors from the thread endpoint, oldest first. Storing them as detail
    /// skeets lets SkeetDetailView rebuild the parent chain without another request.
    static func detailAncestors(from result: Any, limit: Int = detailAncestorLimit) -> [Skeet] {
        guard let dictionary = result as? [String: Any],
              let rawSkeets = dictionary["ancestors"] as? [[String: Any]] else {
            return []
        }
        return rawSkeets.prefix(limit).compactMap { skeet(from: $0) }
    }

    static func nextCursor(from result: Any) -> String? {
        guard let dictionary = result as? [String: Any],
              let cursor = string(dictionary["next_cursor"]) else {
            return nil
        }
        let trimmed = cursor.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func account(fromResult result: Any) throws -> Account {
        guard let dictionary = result as? [String: Any],
              let userDictionary = dictionary["user"] as? [String: Any] else {
            throw BridgeError.invalidResponse("Expected a user object from the bridge.")
        }
        return account(fromUser: userDictionary)
    }

    static func connectionEntries(from result: Any) throws -> [ProfileConnectionEntry] {
        guard let dictionary = result as? [String: Any] else {
            throw BridgeError.invalidResponse("Expected connection results from the bridge.")
        }
        let rawItems = dictionary["items"] as? [[String: Any]] ?? []
        return rawItems.compactMap { item in
            let rawKind = string(item["kind"]) ?? "account"
            let kind: ProfileConnectionEntryKind = rawKind == "list" ? .list : .account
            let did = string(item["did"]) ?? ""
            let listURI = string(item["list_uri"]) ?? ""
            let id = string(item["id"]) ?? (kind == .list ? listURI : did)
            guard !id.isEmpty else { return nil }
            let avatar = string(item["avatar_url"]) ?? string(item["profile_image_url"])
            return ProfileConnectionEntry(
                id: id,
                kind: kind,
                did: did,
                handle: string(item["handle"]) ?? "",
                displayName: string(item["display_name"]) ?? "",
                avatarURL: avatar.flatMap { URL(string: $0) },
                listURI: listURI,
                listName: string(item["list_name"]) ?? "",
                listPurpose: string(item["list_purpose"]) ?? "",
                listOwnerHandle: string(item["list_owner_handle"]) ?? "",
                listDescription: string(item["list_description"]) ?? "",
                recordTime: string(item["record_time"]) ?? "",
                status: string(item["status"]) ?? "",
                source: string(item["source"]) ?? ""
            )
        }
    }

    static func connectionInfo(from result: Any) -> ProfileConnectionResultInfo {
        guard let dictionary = result as? [String: Any] else {
            return ProfileConnectionResultInfo()
        }
        let errorMessage = string(dictionary["error"])
        return ProfileConnectionResultInfo(
            source: string(dictionary["source"]) ?? "",
            available: bool(dictionary["available"]),
            partial: bool(dictionary["partial"]),
            errorMessage: (errorMessage?.isEmpty == true) ? nil : errorMessage,
            total: dictionary["total"] as? Int
        )
    }

    private static func historyEntries(from value: Any?) -> [AccountHistoryEntry] {
        guard let items = value as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let entry = string(item["value"]), !entry.isEmpty else { return nil }
            return AccountHistoryEntry(value: entry, at: string(item["at"]) ?? "")
        }
    }

    static func accountDetails(from result: Any) throws -> AccountDetails {
        guard let dictionary = result as? [String: Any] else {
            throw BridgeError.invalidResponse("Expected account details from the bridge.")
        }
        let userDictionary = dictionary["user"] as? [String: Any] ?? [:]
        let did = string(dictionary["did"]) ?? string(userDictionary["id"]) ?? ""

        let labels: [AccountLabel] = (dictionary["labels"] as? [[String: Any]] ?? []).map { item in
            AccountLabel(
                value: string(item["value"]) ?? "",
                source: string(item["source"]) ?? "",
                uri: string(item["uri"]) ?? "",
                createdAt: string(item["created_at"]) ?? ""
            )
        }

        func listSummaries(_ key: String) -> [AccountListSummary] {
            (dictionary[key] as? [[String: Any]] ?? []).map { item in
                AccountListSummary(
                    id: string(item["id"]) ?? "",
                    name: string(item["name"]) ?? "Unnamed list",
                    purpose: string(item["purpose"]) ?? "",
                    description: string(item["description"]) ?? "",
                    ownerHandle: string(item["owner_handle"]) ?? "",
                    isMember: bool(item["is_member"])
                )
            }
        }

        let blockedAccounts = (dictionary["blocked_accounts"] as? [[String: Any]] ?? [])
            .map { account(fromUser: $0) }

        let createdAt = string(dictionary["created_at"]) ?? ""
        let joinedAt = string(dictionary["joined_at"]) ?? ""

        return AccountDetails(
            did: did,
            handle: string(dictionary["handle"]) ?? string(userDictionary["handle"]) ?? "",
            createdAt: createdAt,
            joinedAt: joinedAt.isEmpty ? createdAt : joinedAt,
            lastActiveAt: string(dictionary["last_active_at"]) ?? "",
            handleHistory: historyEntries(from: dictionary["handle_history"]),
            pdsHistory: historyEntries(from: dictionary["pds_history"]),
            currentPDS: string(dictionary["current_pds"]) ?? "",
            historyAvailable: bool(dictionary["history_available"]),
            historySource: string(dictionary["history_source"]) ?? "",
            historyError: string(dictionary["history_error"]) ?? "",
            isSelf: bool(dictionary["is_self"]),
            labels: labels,
            listsWithMembership: listSummaries("lists_with_membership"),
            ownedLists: listSummaries("owned_lists"),
            blockedAccounts: blockedAccounts,
            accountBlocksViewer: bool(dictionary["account_blocks_viewer"]),
            viewerBlocksAccount: bool(dictionary["viewer_blocks_account"]),
            blockedByViewer: bool(dictionary["blocked_by_viewer"]),
            viewerBlocksAccountViaList: listSummaries("viewer_blocks_account_via_list"),
            accountBlocksViewerViaList: listSummaries("account_blocks_viewer_via_list")
        )
    }

    static func profileLinks(from value: Any?) -> [ProfileLink] {
        guard let items = value as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard var raw = string(item["url"])?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ), !raw.isEmpty else { return nil }
            if !raw.contains("://") { raw = "https://" + raw }
            guard let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty else { return nil }
            let title = nonEmptyString(item["title"]) ?? host
            let id = nonEmptyString(item["uri"]) ?? url.absoluteString
            return ProfileLink(
                id: id,
                title: title,
                url: url,
                iconURL: normalizedAvatarURL(string(item["icon"]))
            )
        }
    }

    static func account(fromUser dictionary: [String: Any]) -> Account {
        let handle = string(dictionary["handle"]) ?? "unknown"
        let name = string(dictionary["name"]) ?? "Unknown"
        let id = string(dictionary["id"]) ?? handle
        let avatarURL = normalizedAvatarURL(string(dictionary["profile_image_url"]))
        let bannerURL = normalizedAvatarURL(string(dictionary["banner_url"]))

        return Account(
            id: id,
            name: name,
            handle: handle,
            initials: Account.initials(for: name),
            avatarHex: stableHex(for: handle),
            isVerified: bool(dictionary["is_verified"]),
            bio: string(dictionary["bio"]) ?? "",
            following: int(dictionary["following"]),
            followers: int(dictionary["followers"]),
            isFollowing: bool(dictionary["is_following"]),
            isFollowedBy: bool(dictionary["is_followed_by"]),
            avatarURL: avatarURL,
            bannerURL: bannerURL,
            website: nonEmptyString(dictionary["website"]),
            pronouns: nonEmptyString(dictionary["pronouns"]),
            profileLinks: profileLinks(from: dictionary["profile_links"])
        )
    }

    static func users(from result: Any) throws -> [Account] {
        guard let dictionary = result as? [String: Any],
              let rawUsers = dictionary["users"] as? [[String: Any]] else {
            throw BridgeError.invalidResponse("Expected a users array from the bridge.")
        }
        return rawUsers.map(account(fromUser:))
    }

    static func createdSkeet(from result: Any) -> Skeet? {
        guard let dictionary = result as? [String: Any],
              let skeetDictionary = dictionary["skeet"] as? [String: Any] else {
            return nil
        }
        return skeet(from: skeetDictionary)
    }

    static func notifications(from result: Any) throws -> [NotificationItem] {
        guard let dictionary = result as? [String: Any],
              let rawItems = dictionary["notifications"] as? [[String: Any]] else {
            throw BridgeError.invalidResponse("Expected a notifications array from the bridge.")
        }

        return rawItems.compactMap { item in
            guard let id = string(item["id"]), !id.isEmpty else { return nil }
            let actorDictionary = item["from_user"] as? [String: Any]
            let actorDictionaries = item["from_users"] as? [[String: Any]] ?? []
            let actors = actorDictionaries.map(account(fromUser:))
            let sourceIDs = item["source_ids"] as? [String] ?? []
            let skeetDictionary = item["skeet"] as? [String: Any]
            let actor = actorDictionary.map(account(fromUser:))
                ?? (skeetDictionary?["author"] as? [String: Any]).map(account(fromUser:))
                ?? Account(
                    name: "Bluesky",
                    handle: "bluesky",
                    initials: "B",
                    avatarHex: 0x0085FF
                )

            let milliseconds = int(item["timestamp_ms"])
            let date = milliseconds > 0
                ? Date(timeIntervalSince1970: Double(milliseconds) / 1000)
                : Date()
            let subjectSkeet = skeetDictionary.flatMap { skeet(from: $0) }
            let replyText = string(item["reply_text"])
            let replyContext = quotedSkeet(from: item["reply_context"])
            let groupedSkeets = (item["grouped_skeets"] as? [[String: Any]] ?? [])
                .compactMap { skeet(from: $0) }
            let skeetID = subjectSkeet?.statusID
                ?? subjectSkeet?.id
                ?? skeetDictionary.flatMap { string($0["id"]) }

            return NotificationItem(
                id: id,
                type: NotificationType.from(string(item["type"]) ?? ""),
                actor: actor,
                actors: actors.isEmpty ? nil : actors,
                sourceIDs: sourceIDs.isEmpty ? nil : sourceIDs,
                text: string(item["message"]) ?? "",
                date: date,
                isRead: bool(item["is_read"]),
                skeetID: skeetID,
                skeet: subjectSkeet,
                replyText: replyText,
                replyContext: replyContext,
                groupedSkeets: groupedSkeets
            )
        }
    }

    static func lists(from result: Any) throws -> [SunsetList] {
        guard let dictionary = result as? [String: Any],
              let rawLists = dictionary["lists"] as? [[String: Any]] else {
            throw BridgeError.invalidResponse("Expected a lists array from the bridge.")
        }

        return rawLists.compactMap { item in
            guard let id = string(item["id"]), !id.isEmpty,
                  let name = string(item["name"]), !name.isEmpty else {
                return nil
            }
            return SunsetList(
                id: id,
                name: name,
                description: string(item["description"]) ?? "",
                memberCount: int(item["member_count"]),
                icon: "list.bullet",
                purpose: string(item["purpose"]) ?? "",
                isOwner: bool(item["is_owner"]),
                isMember: bool(item["is_member"])
            )
        }
    }

    static func searchResults(from result: Any) throws -> (accounts: [Account], skeets: [Skeet]) {
        guard let dictionary = result as? [String: Any] else {
            throw BridgeError.invalidResponse("Expected search results from the bridge.")
        }
        let rawUsers = dictionary["users"] as? [[String: Any]] ?? []
        let rawSkeets = dictionary["skeets"] as? [[String: Any]] ?? []
        return (
            rawUsers.map(account(fromUser:)),
            rawSkeets.compactMap(skeet(from:))
        )
    }

    static func trends(from result: Any) throws -> [ExploreTrend] {
        guard let dictionary = result as? [String: Any] else {
            throw BridgeError.invalidResponse("Expected trends from the bridge.")
        }
        let rawTrends = dictionary["trends"] as? [[String: Any]] ?? []
        return rawTrends.compactMap { item in
            let name = nonEmptyString(item["name"]) ?? ""
            guard !name.isEmpty else { return nil }
            let rawTopic = nonEmptyString(item["topic"]) ?? ""
            let link = nonEmptyString(item["link"])
            let description = nonEmptyString(item["description"])
            return ExploreTrend(
                id: rawTopic.isEmpty ? (link ?? name) : rawTopic,
                name: name,
                topic: rawTopic.isEmpty ? name : rawTopic,
                link: link,
                description: description,
                postsCount: int(item["posts_count"])
            )
        }
    }

    static func conversations(from result: Any) throws -> (
        conversations: [Conversation],
        recipients: [Account]
    ) {
        guard let dictionary = result as? [String: Any],
              let rawConversations = dictionary["conversations"] as? [[String: Any]] else {
            throw BridgeError.invalidResponse("Expected conversations from the bridge.")
        }

        let conversations = rawConversations.compactMap { item -> Conversation? in
            guard let id = string(item["id"]), !id.isEmpty,
                  let participantDictionary = item["participant"] as? [String: Any] else {
                return nil
            }
            let participant = account(fromUser: participantDictionary)
            let messages = (item["messages"] as? [[String: Any]] ?? [])
                .compactMap(message(from:))
            return Conversation(
                id: id,
                participant: participant,
                messages: messages,
                unreadCount: int(item["unread_count"])
            )
        }

        let recipients = (dictionary["recipients"] as? [[String: Any]] ?? [])
            .map(account(fromUser:))

        return (conversations, recipients)
    }

    static func messages(from result: Any) throws -> [Message] {
        guard let dictionary = result as? [String: Any],
              let rawMessages = dictionary["messages"] as? [[String: Any]] else {
            throw BridgeError.invalidResponse("Expected messages from the bridge.")
        }
        return rawMessages.compactMap(message(from:))
    }

    static func sentMessage(from result: Any) -> Message? {
        guard let dictionary = result as? [String: Any],
              let messageDictionary = dictionary["message"] as? [String: Any] else {
            return nil
        }
        return message(from: messageDictionary)
    }

    static func message(from dictionary: [String: Any]) -> Message? {
        let text = string(dictionary["text"]) ?? ""
        let media = (dictionary["media"] as? [String: Any]).flatMap(media(from:))
        guard !text.isEmpty || media != nil else { return nil }
        let id = string(dictionary["id"]) ?? UUID().uuidString
        let milliseconds = int(dictionary["timestamp_ms"])
        let parsedDate: Date
        if milliseconds > 0 {
            parsedDate = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        } else {
            parsedDate = date(from: string(dictionary["time"]))
        }
        let reactions = (dictionary["reactions"] as? [[String: Any]] ?? [])
            .compactMap { item -> MessageReaction? in
                guard let emoji = string(item["emoji"]), !emoji.isEmpty else {
                    return nil
                }
                return MessageReaction(
                    emoji: emoji,
                    senderID: string(item["sender_id"]),
                    isMine: bool(item["is_mine"])
                )
            }
        return Message(
            id: id,
            text: text,
            isFromMe: bool(dictionary["is_from_me"]),
            date: parsedDate,
            media: media,
            reactions: reactions
        )
    }

    static func cookies(from value: Any?) -> [String: String]? {
        guard let dictionary = value as? [String: Any] else { return nil }
        var result: [String: String] = [:]
        for (key, value) in dictionary {
            if let string = value as? String {
                result[key] = string
            } else if let number = value as? NSNumber {
                result[key] = number.stringValue
            }
        }
        return result.isEmpty ? nil : result
    }

    static func linkFacets(from value: Any?) -> [SkeetLinkFacet] {
        guard let rawFacets = value as? [[String: Any]] else { return [] }
        return rawFacets.compactMap { item in
            let start = int(item["start"])
            let end = int(item["end"])
            guard start >= 0,
                  end > start,
                  let rawURL = string(item["url"]),
                  let url = URL(string: rawURL) else {
                return nil
            }
            return SkeetLinkFacet(start: start, end: end, url: url)
        }
    }

    static func quotedSkeet(from value: Any?) -> QuotedSkeet? {
        guard let dictionary = value as? [String: Any] else { return nil }
        let quotedMedia: [Media] = {
            guard let rawMedia = dictionary["media"] as? [[String: Any]] else {
                return []
            }
            return rawMedia.prefix(4).compactMap(media(from:))
        }()
        return QuotedSkeet(
            authorName: string(dictionary["author"]) ?? "Unknown",
            authorHandle: string(dictionary["handle"])
                ?? string(dictionary["username"])
                ?? "unknown",
            authorAvatarURL: normalizedAvatarURL(
                string(dictionary["author_avatar_url"])
            ),
            authorIsVerified: bool(dictionary["author_is_verified"]),
            createdAt: {
                guard let raw = string(dictionary["created_at"]),
                      !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return date(from: raw)
            }(),
            text: string(dictionary["text"]) ?? "",
            media: quotedMedia,
            isSensitive: bool(dictionary["is_sensitive"]),
            statusID: string(dictionary["id"]),
            linkFacets: linkFacets(from: dictionary["link_facets"]),
            linkCard: linkCard(from: dictionary["link_card"])
        )
    }

    static func linkCard(from value: Any?) -> LinkCard? {
        guard let dictionary = value as? [String: Any],
              let raw = nonEmptyString(dictionary["uri"]),
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return LinkCard(
            url: url,
            title: nonEmptyString(dictionary["title"]) ?? "",
            description: nonEmptyString(dictionary["description"]) ?? "",
            thumbnailURL: nonEmptyString(dictionary["thumbnail_url"])
                .flatMap(URL.init(string:))
        )
    }

    static func skeet(from dictionary: [String: Any]) -> Skeet? {
        guard let id = string(dictionary["id"]), !id.isEmpty else {
            return nil
        }

        let authorDictionary = dictionary["author"] as? [String: Any] ?? [:]
        let author = account(fromUser: authorDictionary)

        let media: [Media] = (dictionary["media"] as? [[String: Any]])?
            .prefix(20)
            .compactMap(media(from:)) ?? []

        let quoted = quotedSkeet(from: dictionary["quoted_skeet"])
        let replyContext = quotedSkeet(from: dictionary["reply_context"])

        return Skeet(
            id: id,
            statusID: string(dictionary["status_id"]) ?? id,
            author: author,
            text: string(dictionary["text"]) ?? "",
            date: date(from: string(dictionary["created_at"])),
            replyCount: int(dictionary["reply_count"]),
            replyDisabled: bool(dictionary["reply_disabled"]),
            reskeetCount: int(dictionary["reskeet_count"]),
            likeCount: int(dictionary["like_count"]),
            bookmarkCount: int(dictionary["bookmark_count"]),
            isLiked: bool(dictionary["is_liked"]),
            isReskeeted: bool(dictionary["is_reskeeted"]),
            isBookmarked: bool(dictionary["is_bookmarked"]),
            isReskeet: bool(dictionary["is_reskeet"]),
            media: media,
            quotedSkeet: quoted,
            replyContext: replyContext,
            languageCode: string(dictionary["lang"]),
            linkFacets: linkFacets(from: dictionary["link_facets"]),
            replyToID: string(dictionary["reply_to_id"]),
            replyRootID: string(dictionary["reply_root_id"]),
            replyToHandle: string(dictionary["reply_to_handle"]),
            linkCard: linkCard(from: dictionary["link_card"]),
            isSensitive: bool(dictionary["is_sensitive"]),
            isBlocked: bool(dictionary["is_blocked"])
        )
    }

    static func media(from dictionary: [String: Any]) -> Media? {
        let rawThumbnail = string(dictionary["thumbnail_url"])
        let rawPlayback = string(dictionary["playback_url"])
        let thumbnail = rawThumbnail.flatMap(URL.init(string:))
        let playback = rawPlayback.flatMap(URL.init(string:))
        guard thumbnail != nil || playback != nil else { return nil }

        let kind = MediaKind(
            rawValue: string(dictionary["kind"]) ?? ""
        ) ?? .photo
        let altText = string(dictionary["alt_text"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return Media(
            mediaID: string(dictionary["id"]),
            kind: kind,
            symbolName: kind == .photo ? "photo" : "play.rectangle",
            hex: 0x0085FF,
            url: thumbnail,
            playbackURL: playback,
            altText: (altText?.isEmpty == false) ? altText : nil,
            isSensitive: bool(dictionary["is_sensitive"]),
            width: int(dictionary["width"]),
            height: int(dictionary["height"]),
            durationMilliseconds: int(dictionary["duration_ms"])
        )
    }

    static func normalizedAvatarURL(_ raw: String?) -> URL? {
        guard var value = raw, !value.isEmpty else { return nil }
        value = value.replacingOccurrences(of: "http://", with: "https://")
        return URL(string: value)
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    /// The bridge sends empty strings for absent optional fields. Treat them as nil.
    static func nonEmptyString(_ value: Any?) -> String? {
        guard let raw = string(value), !raw.isEmpty else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func int(_ value: Any?) -> Int {
        switch value {
        case let int as Int:
            return int
        case let number as NSNumber:
            return number.intValue
        case let string as String:
            return Int(string) ?? 0
        default:
            return 0
        }
    }

    static func bool(_ value: Any?) -> Bool {
        switch value {
        case let bool as Bool:
            return bool
        case let number as NSNumber:
            return number.boolValue
        case let string as String:
            return string == "true" || string == "1"
        default:
            return false
        }
    }

    /// ISO-8601 strategies are safe to share across threads and avoid a
    /// formatter per skeet.
    private static let isoFractional = Date.ISO8601FormatStyle(
        includingFractionalSeconds: true
    )
    private static let isoPlain = Date.ISO8601FormatStyle()

    static func optionalDate(from string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }

        if let date = try? Date(string, strategy: isoFractional) {
            return date
        }

        return try? Date(string, strategy: isoPlain)
    }

    static func date(from string: String?) -> Date {
        guard let string, !string.isEmpty else {
            return Date()
        }

        if let date = optionalDate(from: string) {
            return date
        }

        let legacyFormatter = DateFormatter()
        legacyFormatter.locale = Locale(identifier: "en_US_POSIX")
        legacyFormatter.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
        if let date = legacyFormatter.date(from: string) {
            return date
        }

        return Date()
    }
}

/// Resumes a continuation with the first value offered and ignores the rest,
/// for racing a slow call against a timeout. Synchronous lock/unlock only;
/// closure-based locking inside async code hangs Swift 5.10 debug builds.
final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
