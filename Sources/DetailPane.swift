import SwiftUI

/// A concrete screen `DetailPane` can render. Values are captured when
/// navigation happens, so the outgoing screen keeps rendering as it did.
private enum DetailDestination {
    case skeet(Skeet)
    case profile(Account)
    case list(String)
    case panel(Panel)
    case profileConnections(ProfileConnectionsSelection)
    case accountAbout(Account)
}

struct DetailPane: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var sidebarLayout: SidebarLayoutState
    @ObservedObject private var savedSearches = SavedSearchStore.shared
    @AppStorage(DefaultsKey.showSidebar) private var showSidebar = true

    /// Layers kept alive behind the current screen. The timeline stays in the
    /// hierarchy so Back reveals the same scroll offset and images, no rebuild.
    @State private var persistentPanel: Panel?
    @State private var persistentContext: DetailDestination?

    /// Only the active panel and the one before it stay in the hierarchy. Hidden
    /// panels keep observing store changes, so two panels limit that cost.
    @State private var visitedPanels: [Panel] = []

    private let maximumRetainedPanels = 2

    /// The screen currently on top. It lags the model during a push, so the
    /// outgoing screen slides away, a placeholder slides in, then the real screen fades in.
    @State private var renderedDestination: DetailDestination?
    @State private var renderedKey: String?

    /// The screen waiting behind the transition skeleton.
    @State private var pendingDestination: DetailDestination?
    @State private var pendingKey: String?

    @State private var isTransitioning = false
    @State private var transitionTask: Task<Void, Never>?
    @State private var displayedTitleOverride: String?
    @State private var titleResetTask: Task<Void, Never>?
    @State private var titleTransitionID = UUID()

    private var currentContext: DetailDestination? {
        if let profile = model.selectedProfile {
            return .profile(profile)
        }
        if let list = model.selectedListName {
            return .list(list)
        }
        return nil
    }

    private var currentDestination: DetailDestination {
        if let account = model.selectedAboutAccount {
            return .accountAbout(account)
        }
        if let connections = model.selectedProfileConnections {
            return .profileConnections(connections)
        }
        if let skeet = model.selectedSkeet {
            return .skeet(skeet)
        }
        if let context = currentContext {
            return context
        }
        return .panel(model.selectedPanel)
    }

    private var currentKey: String {
        key(for: currentDestination)
    }

    private var persistentContextKey: String? {
        persistentContext.map { key(for: $0) }
    }

    private func key(for destination: DetailDestination) -> String {
        switch destination {
        case .skeet(let skeet):
            return "Skeet-\(skeet.id)"
        case .profile(let account):
            return "profile-\(account.id)"
        case .list(let name):
            return "list-\(name)"
        case .panel(let panel):
            return "panel-\(panel.rawValue)"
        case .profileConnections(let selection):
            return "connections-\(selection.account.id)"
        case .accountAbout(let account):
            return "about-\(account.id)"
        }
    }

    /// True when the destination is already alive under the current screen.
    /// Those transitions reveal the existing view at once, keeping scroll and media.
    private func isPersistent(_ destination: DetailDestination) -> Bool {
        switch destination {
        case .panel(let panel):
            return visitedPanels.contains(panel)
        case .profile, .list:
            return persistentContextKey == key(for: destination)
        case .skeet, .profileConnections, .accountAbout:
            return false
        }
    }

    private func rememberPanel(_ panel: Panel) {
        guard panel != .more else { return }
        if let index = visitedPanels.firstIndex(of: panel) {
            visitedPanels.remove(at: index)
        }
        visitedPanels.append(panel)

        // Keep the incoming panel and the active panel, then evict the rest
        // so inactive pages stop observing store updates.
        var protected: Set<Panel> = [panel]
        if let persistentPanel { protected.insert(persistentPanel) }
        while visitedPanels.count > maximumRetainedPanels,
              let stale = visitedPanels.first(where: { !protected.contains($0) }) {
            visitedPanels.removeAll { $0 == stale }
        }
        if visitedPanels.count > maximumRetainedPanels {
            visitedPanels.removeFirst(visitedPanels.count - maximumRetainedPanels)
        }
    }

    /// The outgoing screen slides away, then the incoming screen fades in so the
    /// skeleton-to-content swap is not a second navigation.
    private var contentTransition: AnyTransition {
        .asymmetric(
            insertion: .opacity,
            removal: model.detailTransition.transition
        )
    }

    private var placeholderTransition: AnyTransition {
        .asymmetric(
            insertion: model.detailTransition.transition,
            removal: .opacity
        )
    }

    private var contextTransition: AnyTransition {
        .asymmetric(
            insertion: .opacity,
            removal: model.detailTransition.transition
        )
    }

    private var isPanelInteractive: Bool {
        guard !isTransitioning, persistentContext == nil else { return false }
        if case .panel = renderedDestination { return true }
        return false
    }

    private var isContextInteractive: Bool {
        guard !isTransitioning, persistentContext != nil else { return false }
        if case .skeet = renderedDestination { return false }
        return true
    }

    /// Keep the title on the outgoing screen until the incoming content is ready.
    private var displayedTitle: String {
        if let displayedTitleOverride {
            return displayedTitleOverride
        }
        if isTransitioning, let renderedDestination {
            return title(for: renderedDestination)
        }
        return model.windowTitle
    }

    private var isShowingHomeRoot: Bool {
        model.selectedPanel == .home
            && model.selectedSkeet == nil
            && model.selectedProfile == nil
            && model.selectedListName == nil
            && model.selectedProfileConnections == nil
            && model.selectedAboutAccount == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(visitedPanels, id: \.self) { panel in
                    panelContent(panel)
                        .id("persistent-panel-\(panel.rawValue)")
                        .opacity(persistentPanel == panel ? 1 : 0)
                        .allowsHitTesting(
                            isPanelInteractive && persistentPanel == panel
                        )
                        .accessibilityHidden(persistentPanel != panel)
                        .transition(.opacity)
                        .zIndex(persistentPanel == panel ? 0 : -1)
                }

                if let persistentContext {
                    contextContent(persistentContext)
                        .id("persistent-context-\(key(for: persistentContext))")
                        .allowsHitTesting(isContextInteractive)
                        .transition(contextTransition)
                        .zIndex(1)
                }

                if let renderedDestination, !isTransitioning {
                    destinationContent(renderedDestination)
                        .id(renderedKey)
                        .transition(contentTransition)
                        .zIndex(2)
                }

                if isTransitioning, let pendingDestination {
                    DetailTransitionPlaceholder(destination: pendingDestination)
                        .id(pendingKey ?? "placeholder")
                        .transition(placeholderTransition)
                        .zIndex(3)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .padding(.top, Theme.titleBarHeight)
        .background(Theme.contentBackground)
        .toolbar {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .navigation) {
                    if showSidebar {
                        Color.clear
                            .frame(width: max(0, sidebarLayout.sidebarWidth - 44), height: 1)
                            .allowsHitTesting(false)
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .navigation) {
                    if showSidebar {
                        Color.clear
                            .frame(width: max(0, sidebarLayout.sidebarWidth - 44), height: 1)
                            .allowsHitTesting(false)
                    }
                }
            }
            #else
            ToolbarItem(placement: .navigation) {
                if showSidebar {
                    Color.clear
                        .frame(width: max(0, sidebarLayout.sidebarWidth - 44), height: 1)
                        .allowsHitTesting(false)
                }
            }
            #endif

            if model.selectedSkeet != nil {
                ToolbarItem(placement: .navigation) {
                    Button {
                        model.goBack()
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .help("Go Back")
                }
            }

            ToolbarItem(placement: .automatic) {
                Spacer()
            }

            ToolbarItem(placement: .automatic) {
                if isShowingHomeRoot {
                    HomeFeedTabStrip(
                        selection: $model.homeTimelineTab,
                        savedSearches: savedSearches.searches,
                        onRemoveSavedSearch: { search in
                            if case .savedSearch(let id) = model.homeTimelineTab, id == search.id {
                                model.homeTimelineTab = .forYou
                            }
                            savedSearches.remove(search)
                        }
                    )
                }
            }

            ToolbarItem(placement: .automatic) {
                Spacer()
            }

            ToolbarItem(placement: .primaryAction) {
                if isShowingHomeRoot {
                    TimelineFilterMenu(inToolbar: true)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                HStack(spacing: 10) {
                    Text(toast.text)
                        .font(Theme.inter(13, weight: .semibold))
                        .foregroundColor(Theme.accentForeground)
                        .lineLimit(2)

                    if let actionTitle = toast.actionTitle, let action = toast.action {
                        Button(actionTitle) {
                            action()
                            withAnimation(.easeOut(duration: 0.2)) {
                                model.toast = nil
                            }
                        }
                        .buttonStyle(.plain)
                        .font(Theme.inter(13, weight: .bold))
                        .foregroundColor(Theme.accentForeground)
                        .underline()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 34)
                .background(
                    Capsule()
                        .fill(Theme.accent)
                        .shadow(
                            color: .black.opacity(0.18),
                            radius: 12,
                            y: 4
                        )
                )
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.toast)
        .onAppear {
            if renderedDestination == nil {
                rememberPanel(model.selectedPanel)
                persistentPanel = model.selectedPanel
                persistentContext = currentContext
                renderedDestination = currentDestination
                renderedKey = currentKey
            } else if isTransitioning {
                // Recover if the pane disappeared mid-transition.
                finishPendingTransition()
            }
        }
        .onChange(of: currentKey) { _, newKey in
            guard newKey != renderedKey else { return }
            beginTransition(to: currentDestination, key: newKey)
        }
        .onDisappear {
            transitionTask?.cancel()
            titleResetTask?.cancel()
            displayedTitleOverride = nil
            finishPendingTransition()
        }
    }

    private func beginTransition(
        to destination: DetailDestination,
        key newKey: String
    ) {
        transitionTask?.cancel()
        titleResetTask?.cancel()
        titleResetTask = nil
        displayedTitleOverride = nil

        let destinationIsAlive = isPersistent(destination)
        if case .panel(let panel) = destination {
            rememberPanel(panel)
        }

        // The destination is already alive under the current screen. Reveal it
        // without a placeholder so timeline, images, and scroll stay as they were.
        if destinationIsAlive {
            keepOutgoingTitle()
            withAnimation(.easeInOut(duration: 0.22)) {
                if case .panel(let panel) = destination {
                    persistentPanel = panel
                    persistentContext = nil
                }
                renderedDestination = destination
                renderedKey = newKey
                pendingDestination = nil
                pendingKey = nil
                isTransitioning = false
            }
            return
        }

        // The outgoing screen still renders from `renderedDestination`, so it
        // slides out as last seen. The incoming screen is built after the slide.
        withAnimation(.easeInOut(duration: 0.22)) {
            pendingDestination = destination
            pendingKey = newKey
            isTransitioning = true
        }

        transitionTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(230))
            } catch {
                return
            }
            guard pendingKey == newKey else { return }
            withAnimation(.easeOut(duration: 0.14)) {
                finishPendingTransition()
            }
        }
    }

    private func keepOutgoingTitle() {
        guard let renderedDestination else { return }
        let outgoing = title(for: renderedDestination)
        displayedTitleOverride = outgoing
        titleTransitionID = UUID()
        let token = titleTransitionID
        titleResetTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 230_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, titleTransitionID == token else { return }
            displayedTitleOverride = nil
        }
    }

    private func finishPendingTransition() {
        guard let pendingDestination, let pendingKey else { return }
        switch pendingDestination {
        case .panel(let panel):
            rememberPanel(panel)
            persistentPanel = panel
            persistentContext = nil
            renderedDestination = .panel(panel)
        case .profile, .list:
            persistentContext = pendingDestination
            renderedDestination = pendingDestination
        case .skeet, .profileConnections, .accountAbout:
            // These screens sit in place of a profile or list. Drop the hidden
            // context so it stops rendering behind the incoming page.
            persistentContext = nil
            renderedDestination = pendingDestination
        }
        renderedKey = pendingKey
        self.pendingDestination = nil
        self.pendingKey = nil
        isTransitioning = false
    }

    private func title(for destination: DetailDestination) -> String {
        switch destination {
        case .skeet:
            return "Skeet"
        case .profile(let account):
            return "@\(account.handle)"
        case .list(let name):
            return name
        case .panel(let panel):
            return panel.title
        case .profileConnections(let selection):
            return selection.tab.title
        case .accountAbout(let account):
            return "About @\(account.handle)"
        }
    }

    @ViewBuilder
    private func destinationContent(_ destination: DetailDestination) -> some View {
        switch destination {
        case .skeet(let skeet):
            SkeetDetailView(skeet: skeet)
        case .accountAbout(let account):
            AboutAccountView(account: account)
        case .profileConnections(let selection):
            ProfileConnectionsView(selection: selection)
        case .profile(let account):
            if persistentContextKey == key(for: destination) {
                EmptyView()
            } else {
                ProfileView(account: account, showsBackButton: true)
            }
        case .list(let listName):
            if persistentContextKey == key(for: destination) {
                EmptyView()
            } else {
                listContent(listName)
            }
        case .panel:
            EmptyView()
        }
    }

    @ViewBuilder
    private func contextContent(_ destination: DetailDestination) -> some View {
        switch destination {
        case .profile(let account):
            ProfileView(account: account, showsBackButton: true)
        case .list(let listName):
            listContent(listName)
        case .skeet, .panel, .profileConnections, .accountAbout:
            EmptyView()
        }
    }

    private func listContent(_ listName: String) -> some View {
        VStack(spacing: 0) {
            BackButtonRow { model.goBack() }
            TimelineView(source: .list(listName))
        }
    }

    @ViewBuilder
    private func panelContent(_ panel: Panel) -> some View {
        switch panel {
        case .home:
            TimelineView(source: .home)
        case .explore:
            ExploreView()
        case .notifications:
            NotificationsView()
        case .messages:
            MessagesView()
        case .bookmarks:
            SavedView()
        case .lists:
            ListsView()
        case .profile:
            ProfileView(account: store.currentAccount, showsBackButton: false)
        case .more:
            EmptyView()
        }
    }
}

/// Shown while the navigation slide runs. Each destination gets a lightweight
/// layout from data already at hand, while the full view stays out until the slide ends.
private struct DetailTransitionPlaceholder: View {
    let destination: DetailDestination?

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel

    @ViewBuilder
    var body: some View {
        switch destination {
        case .skeet(let skeet):
            SkeetDetailPlaceholder(skeet: skeet)
        case .profile(let account):
            ProfilePlaceholder(account: account, showsBackButton: true)
        case .list(let name):
            let list = store.lists.first(where: { $0.name == name })
            let skeets = store.skeetsForList(name)
            ListPlaceholder(
                name: name,
                subtitle: list?.description ?? "",
                skeets: list.map {
                    startingAtSavedPosition(
                        feed: "list-\($0.id)",
                        skeets: skeets
                    )
                } ?? skeets
            )
        case .panel(let panel):
            panelPlaceholder(panel)
        case .profileConnections(let selection):
            ProfileConnectionsPlaceholder(selection: selection)
        case .accountAbout(let account):
            AboutAccountPlaceholder(account: account)
        case .none:
            GenericTimelinePlaceholder()
        }
    }

    @ViewBuilder
    private func panelPlaceholder(_ panel: Panel) -> some View {
        switch panel {
        case .home:
            let tab = model.homeTimelineTab
            let (feed, skeets): (String, [Skeet]) = {
                switch tab {
                case .forYou:
                    return ("home", store.homeTimeline())
                case .following:
                    return ("following", store.followingTimeline())
                case .savedSearch(let id):
                    return ("saved-search-\(id.uuidString)", store.savedSearchTimeline(id))
                }
            }()
            TimelinePrefillPlaceholder(
                skeets: startingAtSavedPosition(feed: feed, skeets: skeets),
                header: .home(tab)
            )
        case .bookmarks:
            let bookmarks = store.bookmarks()
            TimelinePrefillPlaceholder(
                skeets: startingAtSavedPosition(
                    feed: "bookmarks",
                    skeets: bookmarks
                ),
                header: .bookmarks(count: bookmarks.count)
            )
        case .profile:
            ProfilePlaceholder(
                account: store.currentAccount,
                showsBackButton: false
            )
        case .lists:
            GenericListPlaceholder()
        case .notifications:
            NotificationsPrefillPlaceholder(
                items: store.notifications(for: model.notificationFilter),
                selectedFilterIndex: NotificationFilter.allCases.firstIndex(
                    of: model.notificationFilter
                ) ?? 0
            )
        case .messages:
            ConversationsPrefillPlaceholder(
                conversations: store.conversations
            )
        case .explore, .more:
            GenericTimelinePlaceholder()
        }
    }

    /// Start the prefill at the same skeet the real timeline restores to, so the
    /// cached content does not flash the top of the feed first.
    private func startingAtSavedPosition(
        feed: String,
        skeets: [Skeet]
    ) -> [Skeet] {
        guard let saved = ScrollPositionStore.lastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: feed
        ), let index = skeets.firstIndex(where: { $0.id == saved }) else {
            return skeets
        }
        return Array(skeets[index...])
    }
}

private struct AboutAccountPlaceholder: View {
    let account: Account

    var body: some View {
        VStack(spacing: 0) {
            BackButtonRow { }
                .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 16) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading account details…")
                    .font(Theme.inter(13))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 40)
        }
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }
}

/// Prefills the skeet detail with what the timeline already knows. The real
/// detail view fetches replies and richer detail in the background after the transition.
private struct SkeetDetailPlaceholder: View {
    let skeet: Skeet

    @EnvironmentObject private var store: AppStore

    var body: some View {
        VStack(spacing: 0) {
            BackButtonRow { }
                .allowsHitTesting(false)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    skeetHeader
                        .padding(.horizontal, 20)
                        .padding(.top, 4)

                    Rectangle()
                        .fill(Theme.chromeSeparator)
                        .frame(height: 1)
                        .padding(.top, 14)

                    HStack {
                        Text("Replies")
                            .font(Theme.inter(17, weight: .bold))
                            .foregroundColor(Theme.textPrimary)
                        Spacer()
                        Text("Loading…")
                            .font(Theme.inter(13, weight: .medium))
                            .foregroundColor(Theme.textSecondary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .padding(.bottom, 4)

                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        Text("Loading replies…")
                            .font(Theme.inter(13))
                            .foregroundColor(Theme.textSecondary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }

    private var skeetHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                AvatarView(account: skeet.author, size: 52)
                    .contextMenu {
                        ShinigamiEyesMarkMenuItems(handle: skeet.author.handle, displayName: skeet.author.name)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(skeet.author.name)
                            .font(Theme.inter(16, weight: .bold))
                            .shinigamiEyesNameColor(for: skeet.author.handle)
                            .shinigamiEyesMarkContextMenu(for: skeet.author)
                        if skeet.author.isVerified {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 13))
                                .foregroundColor(Theme.accent)
                        }
                    }
                    Text("@\(skeet.author.handle)")
                        .font(Theme.inter(14))
                        .foregroundColor(Theme.textSecondary)
                }

                Spacer(minLength: 8)

                if skeet.author.id != store.currentAccount.id {
                    FollowButton(account: skeet.author)
                }
            }

            SkeetBodyText(
                text: skeet.displayText,
                font: Theme.inter(20),
                color: Theme.textPrimary,
                lineSpacing: 5,
                linkFacets: skeet.linkFacets
            )

            HStack(spacing: 4) {
                Text("\(formatCount(skeet.reskeetCount)) Reskeets")
                Text("·")
                Text("\(formatCount(skeet.likeCount)) Likes")

                Spacer(minLength: 12)

                Text(fullRelativeDate(from: skeet.date))
                    .fixedSize()
            }
            .font(Theme.inter(13))
            .foregroundColor(Theme.textSecondary)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            actionRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actionRow: some View {
        HStack(spacing: 0) {
            actionItem(symbol: "bubble.left", count: skeet.replyCount)
            actionItem(symbol: "arrow.2.squarepath", count: skeet.reskeetCount)
            actionItem(symbol: "heart", count: skeet.likeCount)
            actionItem(symbol: "bookmark", count: nil)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private func actionItem(symbol: String, count: Int?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 15))
            if let count, count > 0 {
                Text(formatCount(count))
                    .font(Theme.inter(12))
            }
        }
        .foregroundColor(Theme.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Prefills a profile with the cached account header while its skeets load.
private struct ProfilePlaceholder: View {
    let account: Account
    let showsBackButton: Bool

    @EnvironmentObject private var store: AppStore

    private var availableTabs: [ProfileTab] {
        var tabs: [ProfileTab] = [.skeets, .reskeets, .replies, .media]
        if account.id == store.currentAccount.id {
            tabs.append(.likes)
        }
        return tabs
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsBackButton {
                BackButtonRow { }
                    .allowsHitTesting(false)
            }

            ScrollView {
                VStack(spacing: 0) {
                    banner
                    profileDetails
                    profileTabs

                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        Text("Loading Skeets…")
                            .font(Theme.inter(13))
                            .foregroundColor(Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                }
            }
        }
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }

    private var banner: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let url = account.bannerURL {
                    CachedAsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .scaledToFill()
                        default:
                            LinearGradient(
                                colors: [
                                    account.avatarColor.opacity(0.92),
                                    account.avatarColor.opacity(0.48)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        }
                    }
                } else {
                    LinearGradient(
                        colors: [
                            account.avatarColor.opacity(0.92),
                            account.avatarColor.opacity(0.48)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .frame(height: 112)
            .frame(maxWidth: .infinity)
            .clipped()

            AvatarView(account: account, size: 84)
                .overlay(
                    Circle()
                        .stroke(Theme.contentBackground, lineWidth: 4)
                )
                .padding(.leading, 20)
                .offset(y: 42)
        }
        .padding(.bottom, 42)
    }

    private var profileDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom) {
                Spacer()
                FollowButton(account: account)
                    .padding(.bottom, 2)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(account.name)
                        .font(Theme.inter(22, weight: .bold))
                        .shinigamiEyesNameColor(for: account.handle)
                        .shinigamiEyesMarkContextMenu(for: account)
                    if account.isVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 15))
                            .foregroundColor(Theme.accent)
                    }
                }

                HStack(spacing: 8) {
                    Text("@\(account.handle)")
                        .font(Theme.inter(14))
                        .foregroundColor(Theme.textSecondary)
                    if account.followsYou {
                        FollowsYouBadge(isMutual: account.isFollowing)
                    }
                }
            }

            if !account.bio.isEmpty {
                Text(account.bio)
                    .font(Theme.inter(14))
                    .foregroundColor(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 16) {
                HStack(spacing: 4) {
                    Text(formatCount(account.following))
                        .font(Theme.inter(13, weight: .bold))
                        .foregroundColor(Theme.textPrimary)
                    Text("Following")
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                }

                HStack(spacing: 4) {
                    Text(formatCount(account.followers))
                        .font(Theme.inter(13, weight: .bold))
                        .foregroundColor(Theme.textPrimary)
                    Text("Followers")
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
    }

    private var profileTabs: some View {
        ZStack {
            HStack(spacing: 0) {
                ForEach(availableTabs, id: \.self) { tab in
                    VStack(spacing: 0) {
                        Text(tab.title)
                            .font(Theme.inter(14, weight: .semibold))
                            .foregroundColor(
                                tab == .skeets
                                    ? Theme.textPrimary
                                    : Theme.textSecondary
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)

                        Rectangle()
                            .fill(tab == .skeets ? Theme.accent : .clear)
                            .frame(height: 2)
                    }
                }
            }
            .frame(maxWidth: 420)

            HStack {
                Spacer(minLength: 0)
                TimelineFilterMenu()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .background(alignment: .bottom) {
            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)
        }
    }
}

/// Lightweight skeleton shown while a connections screen slides in. It mirrors
/// the tab bar and loading copy of the real view without starting requests.
private struct ProfileConnectionsPlaceholder: View {
    let selection: ProfileConnectionsSelection

    var body: some View {
        VStack(spacing: 0) {
            BackButtonRow { }
                .allowsHitTesting(false)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(ProfileConnectionsTab.allCases) { tab in
                        VStack(spacing: 0) {
                            Text(tab.title)
                                .font(Theme.inter(
                                    14,
                                    weight: selection.tab == tab ? .semibold : .regular
                                ))
                                .foregroundColor(
                                    selection.tab == tab ? Theme.textPrimary : Theme.textSecondary
                                )
                                .frame(minWidth: 96, maxWidth: .infinity)
                                .frame(height: 38)

                            Rectangle()
                                .fill(selection.tab == tab ? Theme.accent : .clear)
                                .frame(height: 2)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .background(alignment: .bottom) {
                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)
            }

            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(selection.tab.loadingText)
                    .font(Theme.inter(13))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 40)
        }
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }
}

private struct ListPlaceholder: View {
    let name: String
    let subtitle: String
    let skeets: [Skeet]

    var body: some View {
        VStack(spacing: 0) {
            BackButtonRow { }
                .allowsHitTesting(false)

            TimelinePrefillPlaceholder(
                skeets: skeets,
                header: .list(name: name, subtitle: subtitle)
            )
        }
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }
}

private enum PrefillHeader {
    case none
    case home(HomeTimelineTab)
    case bookmarks(count: Int)
    case list(name: String, subtitle: String)
}

/// Shows the first few cached skeets so an already-loaded tab does not flash a
/// generic skeleton. The real timeline adds media, action rows, and quoted cards.
private struct TimelinePrefillPlaceholder: View {
    let skeets: [Skeet]
    var header: PrefillHeader = .none
    @ObservedObject private var savedSearches = SavedSearchStore.shared

    private var visibleSkeets: [Skeet] {
        Array(skeets.prefix(7))
    }

    var body: some View {
        VStack(spacing: 0) {
            headerView

            if visibleSkeets.isEmpty {
                GenericTimelineRows()
            } else {
                ForEach(Array(visibleSkeets.enumerated()), id: \.element.id) { index, skeet in
                    HStack(alignment: .top, spacing: 12) {
                        AvatarView(account: skeet.author, size: 40)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(skeet.author.name)
                                    .font(Theme.inter(14, weight: .bold))
                                    .shinigamiEyesNameColor(for: skeet.author.handle)
                                    .shinigamiEyesMarkContextMenu(for: skeet.author)
                                    .lineLimit(1)
                                if skeet.author.isVerified {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.system(size: 11))
                                        .foregroundColor(Theme.accent)
                                }
                                Text("@\(skeet.author.handle)")
                                    .font(Theme.inter(13))
                                    .foregroundColor(Theme.textSecondary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }

                            Text(skeet.displayText)
                                .font(Theme.inter(14))
                                .foregroundColor(Theme.textPrimary)
                                .lineLimit(4)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if index < visibleSkeets.count - 1 {
                        Rectangle()
                            .fill(Theme.chromeSeparator)
                            .frame(height: 1)
                            .padding(.leading, 68)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var headerView: some View {
        switch header {
        case .none:
            EmptyView()
        case .home(let tab):
            HomeFeedHeader(
                selection: .constant(tab),
                savedSearches: savedSearches.searches
            )
        case .bookmarks(let count):
            TimelineHeader(
                title: "Saved",
                subtitle: count == 0
                    ? "Saved skeets will appear here"
                    : "\(count) saved skeets"
            )
        case .list(let name, let subtitle):
            TimelineHeader(
                title: name,
                subtitle: subtitle.isEmpty ? nil : subtitle
            )
        }
    }
}

private struct NotificationsPrefillPlaceholder: View {
    let items: [NotificationItem]
    let selectedFilterIndex: Int

    @ObservedObject private var shinigamiEyes = ShinigamiEyesStore.shared

    private var visibleItems: [NotificationItem] {
        Array(items.prefix(7))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                Text("Notifications")
                    .font(Theme.inter(22, weight: .bold))
                    .foregroundColor(Theme.textPrimary)

                Spacer()

                Text("Mark all read")
                    .font(Theme.inter(13, weight: .semibold))
                    .foregroundColor(Theme.textSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)

            PillSegmentedControl(
                items: NotificationFilter.allCases.map(\.title),
                selection: .constant(selectedFilterIndex)
            )
            .frame(maxWidth: 360)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            if visibleItems.isEmpty {
                GenericTimelineRows()
            } else {
                ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                    HStack(alignment: .top, spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(item.type.color.opacity(0.14))
                                .frame(width: 34, height: 34)
                            Image(systemName: item.type.icon)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(item.type.color)
                        }

                        AvatarView(account: item.actor, size: 36)
                            .contextMenu {
                                ShinigamiEyesMarkMenuItems(handle: item.actor.handle, displayName: item.actor.name)
                            }

                        VStack(alignment: .leading, spacing: 3) {
                            notificationDisplayText(for: item)
                                .font(Theme.inter(14))
                                .foregroundColor(Theme.textPrimary)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .shinigamiEyesMarkContextMenu(
                                    handle: item.actor.handle,
                                    displayName: item.actor.name
                                )

                            Text(shortRelativeTime(from: item.date))
                                .font(Theme.inter(12))
                                .foregroundColor(Theme.textSecondary)
                        }

                        Spacer(minLength: 0)

                        if !item.isRead {
                            Circle()
                                .fill(Theme.accent)
                                .frame(width: 7, height: 7)
                                .padding(.top, 6)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(item.isRead ? Color.clear : Theme.accent.opacity(0.05))

                    if index < visibleItems.count - 1 {
                        Rectangle()
                            .fill(Theme.chromeSeparator)
                            .frame(height: 1)
                            .padding(.leading, 64)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func notificationDisplayText(for item: NotificationItem) -> some View {
        let actorName = item.actor.name
        let text = item.displayText
        if !actorName.isEmpty,
           text.hasPrefix(actorName),
           let label = shinigamiEyes.label(forHandle: item.actor.handle) {
            let remainder = String(text.dropFirst(actorName.count))
            (Text(actorName).foregroundColor(label.color) + Text(remainder))
        } else {
            Text(text)
        }
    }
}

private struct ConversationsPrefillPlaceholder: View {
    let conversations: [Conversation]

    private var visibleConversations: [Conversation] {
        Array(conversations.prefix(7))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Chat")
                    .font(Theme.inter(22, weight: .bold))
                    .foregroundColor(Theme.textPrimary)

                Spacer()

                Image(systemName: "square.and.pencil")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.accent)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Theme.accent.opacity(0.1)))
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            if visibleConversations.isEmpty {
                GenericTimelineRows()
            } else {
                ForEach(Array(visibleConversations.enumerated()), id: \.element.id) { index, conversation in
                    HStack(alignment: .top, spacing: 10) {
                        AvatarView(account: conversation.participant, size: 44)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(conversation.participantDisplayName)
                                    .font(Theme.inter(14, weight: .bold))
                                    .shinigamiEyesNameColor(for: conversation.participant.handle)
                                    .shinigamiEyesMarkContextMenu(for: conversation.participant)
                                if conversation.participant.isVerified {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.system(size: 12))
                                        .foregroundColor(Theme.accent)
                                }
                                Spacer(minLength: 0)
                                if conversation.lastMessage != nil {
                                    Text(shortRelativeTime(from: conversation.lastDate))
                                        .font(Theme.inter(12))
                                        .foregroundColor(Theme.textSecondary)
                                }
                            }

                            Text(conversation.lastMessage?.previewText ?? "No messages yet")
                                .font(Theme.inter(13))
                                .foregroundColor(
                                    conversation.unreadCount > 0
                                        ? Theme.textPrimary
                                        : Theme.textSecondary
                                )
                                .lineLimit(2)

                            if conversation.unreadCount > 0 {
                                Text("\(conversation.unreadCount) new")
                                    .font(Theme.inter(11, weight: .bold))
                                    .foregroundColor(Theme.accentForeground)
                                    .padding(.horizontal, 6)
                                    .frame(height: 18)
                                    .background(Capsule().fill(Theme.accent))
                                    .padding(.top, 2)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    if index < visibleConversations.count - 1 {
                        Rectangle()
                            .fill(Theme.chromeSeparator)
                            .frame(height: 1)
                            .padding(.leading, 64)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }
}

private struct GenericListPlaceholder: View {
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lists")
                        .font(Theme.inter(22, weight: .bold))
                        .foregroundColor(Theme.textPrimary)
                    Text("Curated timelines from your Bluesky account")
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Theme.chromeSeparator)
                        .frame(width: 44, height: 44)

                    VStack(alignment: .leading, spacing: 7) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Theme.chromeSeparator)
                            .frame(width: 150, height: 11)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Theme.chromeSeparator)
                            .frame(width: 90, height: 9)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)
                    .padding(.leading, 72)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }
}

private struct GenericTimelinePlaceholder: View {
    var body: some View {
        VStack(spacing: 0) {
            GenericTimelineRows()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.contentBackground)
        .allowsHitTesting(false)
    }
}

private struct GenericTimelineRows: View {
    var body: some View {
        ForEach(0..<6, id: \.self) { index in
            HStack(alignment: .top, spacing: 12) {
                Circle()
                    .fill(Theme.chromeSeparator)
                    .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Theme.chromeSeparator)
                        .frame(width: 110, height: 10)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Theme.chromeSeparator)
                        .frame(height: 10)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Theme.chromeSeparator)
                        .frame(width: 190, height: 10)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if index < 5 {
                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)
                    .padding(.leading, 68)
            }
        }
    }
}

/// The native title is hidden after sign-in so this can center over the detail
/// column instead of the whole window.
private struct DetailTitleBar: View {
    let title: String

    var body: some View {
        ZStack {
            Theme.contentBackground

            Text(title)
                .font(Theme.inter(13, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
                .lineLimit(1)
                .padding(.horizontal, 90)
                .allowsHitTesting(false)
        }
        .frame(height: Theme.titleBarHeight)
        .frame(maxWidth: .infinity)
    }
}
