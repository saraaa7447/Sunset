import SwiftUI

struct VisibleSkeetPreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]

    static func reduce(
        value: inout [String: CGFloat],
        nextValue: () -> [String: CGFloat]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

final class VisibleSkeetTracker {
    var id: String?
}

struct TimelineView: View {
    enum Source: Hashable {
        case home
        case bookmarks
        case profile(Account)
        case list(String)
    }

    let source: Source

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @ObservedObject private var savedSearches = SavedSearchStore.shared

    @State private var lastReadID: String?
    @State private var visibleSkeetTracker = VisibleSkeetTracker()
    @State private var restoredScrollID: String?
    @State private var didRestoreReadMarker = false
    @State private var didRestoreScrollPosition = false
    @State private var restoreRequest = 0
    @State private var readMarkerSaveTask: Task<Void, Never>?
    @State private var readMarkerRestoreTask: Task<Void, Never>?
    @State private var homeFeedLoadTask: Task<Void, Never>?
    @State private var isWaitingForNavigation = false

    private var selectedSavedSearch: SavedSearch? {
        guard case .savedSearch(let id) = model.homeTimelineTab else { return nil }
        return savedSearches.searches.first(where: { $0.id == id })
    }

    private var skeets: [Skeet] {
        switch source {
        case .home:
            switch model.homeTimelineTab {
            case .forYou:
                return store.homeTimeline()
            case .following:
                return store.followingTimeline()
            case .savedSearch(let id):
                return store.savedSearchTimeline(id)
            }
        case .bookmarks:
            return store.bookmarks()
        case .profile(let account):
            return store.skeets(by: account)
        case .list(let name):
            return store.skeetsForList(name)
        }
    }

    private var isLoadingContent: Bool {
        if isWaitingForNavigation {
            return true
        }
        switch source {
        case .bookmarks:
            return live.isLoadingBookmarks
        case .home:
            if case .savedSearch(let id) = model.homeTimelineTab {
                return live.isLoadingSavedSearch(id)
            }
            return live.isLoading
        case .profile, .list:
            return live.isLoading
        }
    }

    private var feedKey: String? {
        switch source {
        case .home:
            switch model.homeTimelineTab {
            case .forYou:
                return "home"
            case .following:
                return "following"
            case .savedSearch(let id):
                return "saved-search-\(id.uuidString)"
            }
        case .bookmarks:
            return "bookmarks"
        case .profile(let account):
            return "profile-\(account.handle.lowercased())"
        case .list(let name):
            guard let list = store.lists.first(where: { $0.name == name }) else {
                return nil
            }
            return "list-\(list.id)"
        }
    }

    private var markerContextKey: String {
        "\(store.currentAccount.id)|\(feedKey ?? "none")"
    }

    /// The timeline stays alive behind skeet details and profile pages. This
    /// flags the visible one so it can refresh quietly when Back reveals it.
    private var isActiveDestination: Bool {
        guard model.selectedSkeet == nil else { return false }
        switch source {
        case .home:
            return model.selectedPanel == .home
                && model.selectedProfile == nil
                && model.selectedListName == nil
        case .bookmarks:
            return model.selectedPanel == .bookmarks
                && model.selectedProfile == nil
                && model.selectedListName == nil
        case .profile(let account):
            if let selected = model.selectedProfile {
                return selected.id == account.id
            }
            return model.selectedPanel == .profile
                && model.selectedListName == nil
                && account.id == store.currentAccount.id
        case .list(let name):
            return model.selectedListName == name
        }
    }

    private func refreshIfBecameActive() {
        guard isActiveDestination else { return }
        Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return
            }
            guard isActiveDestination else { return }
            if case .home = source,
               case .savedSearch(let id) = model.homeTimelineTab,
               let search = selectedSavedSearch {
                await live.loadSavedSearchTimeline(id: id, query: search.query, showLoading: false)
            } else {
                await live.refreshActiveContentIfNeeded(model: model)
            }
        }
    }

    private func showPendingSkeets(using proxy: ScrollViewProxy) {
        let tab = model.homeTimelineTab
        guard let feed = tab.defaultFeed else { return }
        readMarkerRestoreTask?.cancel()
        didRestoreScrollPosition = true
        didRestoreReadMarker = true

        // Where the reader was before the jump to the top.
        let previousID = visibleSkeetTracker.id ?? skeets.first?.id

        let appliedFirstID = live.applyPendingHomeSkeets(
            following: feed == .following
        )
        let firstID = appliedFirstID ?? skeets.first?.id
        if let firstID {
            visibleSkeetTracker.id = firstID
            saveReadMarker(firstID)
        }

        if let previousID, previousID != firstID {
            // The "Last read" divider now marks where the new posts end, so
            // "Undo refresh" returns to it.
            if appliedFirstID != nil {
                lastReadID = previousID
            }
            model.offerUndoRefresh(tab: tab, skeetID: previousID)
        }

        let topID = "timeline-top-\(feedKey ?? "none")"
        Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 80_000_000)
            } catch {
                return
            }
            guard model.homeTimelineTab == tab else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(topID, anchor: .top)
            }
            // Fallback when the top sentinel scroll is ignored.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard model.homeTimelineTab == tab, let firstID else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(scrollAnchorID(for: firstID), anchor: .top)
            }
        }
    }

    /// Scrolls back to where the reader was before new skeets were shown.
    private func undoRefresh(
        to request: AppModel.UndoRefreshOffer,
        using proxy: ScrollViewProxy
    ) {
        guard case .home = source, isActiveDestination,
              model.homeTimelineTab == request.tab,
              skeets.contains(where: { $0.id == request.skeetID }) else { return }
        readMarkerRestoreTask?.cancel()
        let anchor = scrollAnchorID(for: request.skeetID)
        withAnimation(.easeInOut(duration: 0.35)) {
            proxy.scrollTo(anchor, anchor: .top)
        }
        // Lazy rows above the target may resize once rendered; settle again.
        readMarkerRestoreTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 400_000_000)
            } catch {
                return
            }
            guard model.homeTimelineTab == request.tab else { return }
            proxy.scrollTo(anchor, anchor: .top)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // `skeets` builds a filter cache key on every access, so
                        // read it once per body pass instead of once per row.
                        let visibleSkeets = skeets
                        let lastSkeetID = visibleSkeets.last?.id

                        Color.clear
                            .frame(height: 1)
                            .id("timeline-top-\(feedKey ?? "none")")

                        if visibleSkeets.isEmpty {
                            if isLoadingContent {
                                loadingState
                            } else {
                                emptyState
                            }
                        } else {
                            ForEach(visibleSkeets) { skeet in
                                VStack(spacing: 0) {
                                    if didRestoreReadMarker,
                                       let lastReadID,
                                       skeet.id == lastReadID {
                                        ReadMarkerRow()
                                    }

                                    // Scroll to the skeet itself, not the row
                                    // wrapper, so the Last read divider stays just above the viewport.
                                    Color.clear
                                        .frame(height: 0)
                                        .id(scrollAnchorID(for: skeet.id))

                                    SkeetRowView(skeet: skeet)

                                    if skeet.id != lastSkeetID {
                                        Rectangle()
                                            .fill(Theme.chromeSeparator)
                                            .frame(height: 1)
                                            .padding(.leading, 72)
                                    }
                                }
                                .background(
                                    GeometryReader { geometry in
                                        let minY = geometry.frame(
                                            in: .named("timelineScroll")
                                        ).minY
                                        // Only report rows near the top edge to cut per-frame preference churn.
                                        return Color.clear.preference(
                                            key: VisibleSkeetPreferenceKey.self,
                                            value: (minY > -300 && minY < 300)
                                                ? [skeet.id: minY]
                                                : [:]
                                        )
                                    }
                                )
                            }

                            if let feedKey, live.canLoadMore(feed: feedKey) {
                                LoadMoreRow(
                                    isLoading: live.isLoadingMore(feed: feedKey)
                                ) {
                                    await loadMore()
                                }
                            }
                        }
                    }
                    .padding(.bottom, 24)
                }
                .coordinateSpace(name: "timelineScroll")
                .onPreferenceChange(VisibleSkeetPreferenceKey.self) { positions in
                    updateVisibleSkeet(from: positions)
                }
                .background(Theme.contentBackground)
                .onAppear {
                    attemptPositionRestore(using: proxy)
                }
                .onChange(of: skeets.count) {
                    attemptPositionRestore(using: proxy)
                }
                .onChange(of: lastReadID) {
                    attemptPositionRestore(using: proxy)
                }
                .onChange(of: restoredScrollID) {
                    attemptPositionRestore(using: proxy)
                }
                .onChange(of: restoreRequest) {
                    attemptPositionRestore(using: proxy)
                }
                .onChange(of: model.showNewSkeetsRequestID) { _, _ in
                    guard case .home = source, isActiveDestination else { return }
                    showPendingSkeets(using: proxy)
                }
                .onChange(of: model.undoRefreshRequest) { _, request in
                    guard let request else { return }
                    undoRefresh(to: request, using: proxy)
                }
                .onDisappear {
                    readMarkerSaveTask?.cancel()
                    readMarkerRestoreTask?.cancel()
                    saveReadMarker(visibleSkeetTracker.id ?? skeets.first?.id)
                }
            }
        }
        .background(Theme.contentBackground)
        .task(id: sourceKey) {
            isWaitingForNavigation = true
            defer { isWaitingForNavigation = false }
            guard let token = await model.navigationGate.waitForSettled() else {
                return
            }
            guard model.navigationGate.isCurrent(token) else { return }
            await loadIfNeeded()
        }
        .task(id: markerContextKey) {
            loadReadMarker()
        }
        .onChange(of: model.homeTimelineTab) { _, newTab in
            guard case .home = source else { return }
            homeFeedLoadTask?.cancel()
            homeFeedLoadTask = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: 200_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      model.homeTimelineTab == newTab,
                      live.isConnected else {
                    return
                }
                switch newTab {
                case .following:
                    if store.followingTimeline().isEmpty {
                        await live.loadFollowingTimeline(showLoading: true)
                    } else {
                        await live.refreshActiveContentIfNeeded(model: model)
                    }
                case .forYou:
                    if store.homeTimeline().isEmpty {
                        await live.loadHomeTimeline(showLoading: true)
                    } else {
                        await live.refreshActiveContentIfNeeded(model: model)
                    }
                case .savedSearch(let id):
                    guard let search = savedSearches.searches.first(where: { $0.id == id }) else {
                        model.homeTimelineTab = .forYou
                        return
                    }
                    if store.savedSearchTimeline(id).isEmpty {
                        await live.loadSavedSearchTimeline(id: id, query: search.query)
                    }
                }
            }
        }
        .onChange(of: savedSearches.searches) { _, searches in
            guard case .home = source,
                  case .savedSearch(let id) = model.homeTimelineTab,
                  !searches.contains(where: { $0.id == id }) else { return }
            live.clearSavedSearchState(id)
            model.homeTimelineTab = .forYou
        }
        .onChange(of: model.selectedSkeet?.id) { _, _ in
            refreshIfBecameActive()
        }
        .onChange(of: model.selectedProfile?.id) { _, _ in
            refreshIfBecameActive()
        }
        .onChange(of: model.selectedListName) { _, _ in
            refreshIfBecameActive()
        }
        .onChange(of: model.selectedPanel) { _, _ in
            refreshIfBecameActive()
        }
        .onDisappear {
            homeFeedLoadTask?.cancel()
        }
    }

    private func loadReadMarker() {
        readMarkerSaveTask?.cancel()
        readMarkerRestoreTask?.cancel()
        didRestoreReadMarker = false
        didRestoreScrollPosition = false
        restoredScrollID = nil
        restoreRequest += 1
        if visibleSkeetTracker.id != nil {
            visibleSkeetTracker.id = nil
        }
        guard let feedKey else {
            lastReadID = nil
            didRestoreReadMarker = true
            didRestoreScrollPosition = true
            return
        }
        lastReadID = ReadMarkerStore.lastRead(
            accountID: store.currentAccount.id,
            feed: feedKey
        )
        restoredScrollID = ScrollPositionStore.lastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: feedKey
        )
        if lastReadID == nil {
            didRestoreReadMarker = true
        }
    }

    private func attemptPositionRestore(using proxy: ScrollViewProxy) {
        if !didRestoreScrollPosition, let restoredScrollID {
            if skeets.contains(where: { $0.id == restoredScrollID }) {
                didRestoreScrollPosition = true
                didRestoreReadMarker = true
                scrollTo(restoredScrollID, using: proxy)
                return
            }
            if !skeets.isEmpty {
                // The saved skeet is gone from the cached page. Fall back to
                // the read marker instead of blocking restore.
                didRestoreScrollPosition = true
            }
        }

        guard !didRestoreReadMarker,
              let lastReadID,
              skeets.contains(where: { $0.id == lastReadID }) else {
            if !skeets.isEmpty, lastReadID == nil {
                didRestoreReadMarker = true
            }
            return
        }
        didRestoreReadMarker = true
        scrollTo(lastReadID, using: proxy)
    }

    private func scrollTo(_ skeetID: String, using proxy: ScrollViewProxy) {
        readMarkerRestoreTask?.cancel()
        readMarkerRestoreTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 80_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            proxy.scrollTo(scrollAnchorID(for: skeetID), anchor: .top)
        }
    }

    private func scrollAnchorID(for skeetID: String) -> String {
        "timeline-scroll-\(skeetID)"
    }

    private func updateVisibleSkeet(from positions: [String: CGFloat]) {
        guard !positions.isEmpty else { return }
        let ordered = positions.sorted { $0.value < $1.value }
        // Prefer the last row that starts at or above the top edge. That is the
        // row at the top of the timeline.
        let candidate = ordered.last(where: { $0.value <= 0 }) ?? ordered.first
        guard let candidate, candidate.key != visibleSkeetTracker.id else { return }
        visibleSkeetTracker.id = candidate.key
        scheduleReadMarkerSave(candidate.key)
    }

    private func scheduleReadMarkerSave(_ skeetID: String?) {
        guard let skeetID else { return }
        readMarkerSaveTask?.cancel()
        readMarkerSaveTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_200_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            saveReadMarker(skeetID)
        }
    }

    private func saveReadMarker(_ skeetID: String?) {
        guard let skeetID, let feedKey else { return }
        ReadMarkerStore.setLastRead(
            accountID: store.currentAccount.id,
            feed: feedKey,
            skeetID: skeetID
        )
        ScrollPositionStore.setLastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: feedKey,
            itemID: skeetID
        )
    }

    private var sourceKey: String {
        switch source {
        case .home:
            return "home"
        case .bookmarks:
            return "bookmarks"
        case .profile(let account):
            return "profile-\(account.id)"
        case .list(let name):
            return "list-\(name)"
        }
    }

    private func loadIfNeeded() async {
        guard live.isConnected else { return }
        switch source {
        case .bookmarks:
            if store.bookmarks().isEmpty {
                await live.loadBookmarks()
            } else {
                await live.refreshActiveContentIfNeeded(model: model)
            }
        case .list(let name):
            guard let list = store.lists.first(where: { $0.name == name }) else { return }
            if store.skeetsForList(name).isEmpty {
                await live.loadListSkeets(list: list)
            } else {
                await live.refreshActiveContentIfNeeded(model: model)
            }
        case .home:
            switch model.homeTimelineTab {
            case .following:
                guard !live.isLoading else { return }
                if store.followingTimeline().isEmpty {
                    await live.loadFollowingTimeline()
                } else {
                    await live.refreshActiveContentIfNeeded(model: model)
                }
            case .forYou:
                guard !live.isLoading else { return }
                if store.homeTimeline().isEmpty {
                    await live.loadHomeTimeline()
                } else {
                    await live.refreshActiveContentIfNeeded(model: model)
                }
            case .savedSearch(let id):
                guard let search = selectedSavedSearch else { return }
                if store.savedSearchTimeline(id).isEmpty {
                    await live.loadSavedSearchTimeline(id: id, query: search.query)
                } else {
                    await live.loadSavedSearchTimeline(id: id, query: search.query, showLoading: false)
                }
            }
        case .profile:
            break
        }
    }

    private func loadMore() async {
        guard live.isConnected else { return }
        switch source {
        case .home:
            switch model.homeTimelineTab {
            case .forYou:
                await live.loadMoreHomeTimeline()
            case .following:
                await live.loadMoreFollowingTimeline()
            case .savedSearch(let id):
                guard let search = selectedSavedSearch else { return }
                await live.loadMoreSavedSearchTimeline(id: id, query: search.query)
            }
        case .bookmarks:
            await live.loadMoreBookmarks()
        case .profile(let account):
            await live.loadMoreProfile(account: account)
        case .list(let name):
            guard let list = store.lists.first(where: { $0.name == name }) else { return }
            await live.loadMoreListSkeets(list: list)
        }
    }

    @ViewBuilder
    private var header: some View {
        switch source {
        case .home:
            HomeFeedHeader(
                selection: $model.homeTimelineTab,
                savedSearches: savedSearches.searches,
                onRemoveSavedSearch: { search in
                    if case .savedSearch(let id) = model.homeTimelineTab, id == search.id {
                        model.homeTimelineTab = .forYou
                    }
                    live.clearSavedSearchState(search.id)
                    savedSearches.remove(search)
                }
            )

        case .bookmarks:
            TimelineHeader(
                title: "Saved",
                subtitle: skeets.isEmpty ? "Saved skeets will appear here" : "\(skeets.count) saved skeets"
            )

        case .profile(let account):
            TimelineHeader(
                title: account.name,
                subtitle: "@\(account.handle)"
            )

        case .list(let name):
            TimelineHeader(
                title: name,
                subtitle: store.lists.first(where: { $0.name == name })?.description ?? ""
            )
        }
    }

    private var loadingState: some View {
        FeedLoadingState(title: "Loading timeline…")
    }

    private var emptyState: some View {
        FeedEmptyState(
            symbol: emptySymbol,
            title: emptyTitle,
            message: emptySubtitle
        )
    }

    private var emptySymbol: String {
        switch source {
        case .bookmarks: return "bookmark"
        case .list: return "list.bullet"
        default: return "text.bubble"
        }
    }

    private var filtersAreActive: Bool {
        TimelineFilterStore.shared.isActive || MuteFilterStore.shared.hasActiveFilters
    }

    private var emptyTitle: String {
        if filtersAreActive {
            return "No Skeets match your filters"
        }
        switch source {
        case .bookmarks: return "No bookmarks yet"
        case .list: return "This list is quiet"
        default: return "Nothing here yet"
        }
    }

    private var emptySubtitle: String {
        if filtersAreActive {
            return "Adjust timeline filters or mute rules in Settings."
        }
        switch source {
        case .bookmarks: return "Save a skeet and it will show up here."
        case .list: return "Skeets from list members will appear here."
        default: return "Follow a few accounts to see new Skeets."
        }
    }
}

private struct ReadMarkerRow: View {
    var body: some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(Theme.accent.opacity(0.35))
                .frame(height: 1)

            Text("Last read")
                .font(Theme.inter(11, weight: .bold))
                .foregroundColor(Theme.accent)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
                .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityLabel("Last read position")
    }
}
