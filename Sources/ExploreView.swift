import SwiftUI

struct ExploreView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @ObservedObject private var savedSearches = SavedSearchStore.shared
    @State private var visibleItemID: String?
    @State private var restoredItemID: String?
    @State private var activeScrollKey: String?
    @State private var scrollSaveTask: Task<Void, Never>?
    @State private var searchDraft: String = ""

    private var query: String {
        model.exploreQuery
    }

    private var results: (accounts: [Account], skeets: [Skeet]) {
        (store.searchAccounts, store.searchTimeline())
    }

    private var hasActiveSearch: Bool {
        !trimmedQuery.isEmpty
    }

    private var peopleOnly: Bool {
        live.activeSearchTab.usesAccounts
    }

    private var isMediaTab: Bool {
        live.activeSearchTab == .media
    }

    private var visibleAccounts: [Account] {
        peopleOnly ? results.accounts : []
    }

    private var visibleSkeets: [Skeet] {
        peopleOnly ? [] : results.skeets
    }

    private var hasVisibleResults: Bool {
        peopleOnly ? !results.accounts.isEmpty : !results.skeets.isEmpty
    }

    private var hasTrendContent: Bool {
        !live.trends.isEmpty || live.isLoadingTrends || live.trendsError != nil
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedDraft: String {
        searchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSaved: Bool {
        savedSearches.contains(trimmedDraft.isEmpty ? trimmedQuery : trimmedDraft)
    }

    private var isActiveDestination: Bool {
        guard model.selectedSkeet == nil,
              model.selectedProfile == nil,
              model.selectedListName == nil else {
            return false
        }
        return model.selectedPanel == .explore
    }

    private func refreshIfBecameActive() {
        guard isActiveDestination,
              !trimmedQuery.isEmpty,
              live.currentSearchQuery == trimmedQuery else {
            return
        }
        Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return
            }
            guard isActiveDestination,
                  live.currentSearchQuery == trimmedQuery else {
                return
            }
            await live.refreshActiveContentIfNeeded(model: model)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            searchField

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            if hasActiveSearch {
                searchTabBar
            }

            ScrollView {
                if trimmedDraft.isEmpty {
                    hint
                } else if live.currentSearchQuery != trimmedDraft && !live.isLoadingSearch {
                    searchPrompt
                } else if live.isLoadingSearch
                            && (live.currentSearchQuery != trimmedDraft
                                || !hasVisibleResults) {
                    loading
                } else if !hasVisibleResults {
                    noResults
                } else {
                    LazyVStack(spacing: 0) {
                        PullToRefreshHeader(
                            progress: model.pullToRefreshProgress,
                            isReady: model.isPullToRefreshReady,
                            isRefreshing: model.isPullRefreshing
                        )

                        if !visibleAccounts.isEmpty {
                            SectionHeading(title: "People")
                            ForEach(visibleAccounts) { account in
                                AccountRow(account: account)
                                    .id(account.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        model.openProfile(account)
                                    }
                                Rectangle()
                                    .fill(Theme.chromeSeparator)
                                    .frame(height: 1)
                                    .padding(.leading, 72)
                            }
                        }

                        if !visibleSkeets.isEmpty {
                            SectionHeading(title: isMediaTab ? "Media" : "Skeets")
                            ForEach(Array(visibleSkeets.enumerated()), id: \.element.id) { index, skeet in
                                SkeetRowView(skeet: skeet)
                                    .id(skeet.id)
                                if index < visibleSkeets.count - 1 {
                                    Rectangle()
                                        .fill(Theme.chromeSeparator)
                                        .frame(height: 1)
                                        .padding(.leading, 72)
                                }
                            }
                        }

                        // Media filters can empty a search page, so keep
                        // LoadMoreRow to advance it.
                        if live.canLoadMore(feed: live.currentSearchFeedKey)
                            && (!visibleSkeets.isEmpty || isMediaTab) {
                            LoadMoreRow(
                                isLoading: live.isLoadingMore(feed: live.currentSearchFeedKey)
                            ) {
                                await live.loadMoreSearch()
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.bottom, 24)
                }
            }
            .scrollPosition(id: $visibleItemID, anchor: .top)
            .onChange(of: visibleItemID) { _, newValue in
                scheduleScrollSave(newValue)
            }
            .onChange(of: results.accounts.count) { _, _ in
                restoreScrollIfPossible()
            }
            .onChange(of: results.skeets.count) { _, _ in
                restoreScrollIfPossible()
            }
            .onChange(of: restoredItemID) { _, _ in
                restoreScrollIfPossible()
            }
            .onDisappear {
                scrollSaveTask?.cancel()
                saveScrollPosition(visibleItemID)
            }
        }
        .background(Theme.contentBackground)
        .onChange(of: trimmedQuery) { oldQuery, newQuery in
            if !oldQuery.isEmpty, let visibleItemID {
                ScrollPositionStore.setLastVisible(
                    accountID: store.currentAccount.id,
                    scope: model.scrollScope,
                    feed: "search-\(oldQuery)",
                    itemID: visibleItemID
                )
            }
            visibleItemID = nil
            restoredItemID = nil
            activeScrollKey = newQuery.isEmpty ? nil : "search-\(newQuery)"
        }
        .task(id: query) {
            let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                resetScrollForEmptyQuery()
                live.clearSearch()
                return
            }
            // Only search on Enter/submit, not while typing.
            loadScrollPosition(query: value)
            if live.currentSearchQuery == value {
                await live.refreshActiveContentIfNeeded(model: model)
            }
        }
        .task(id: trimmedQuery.isEmpty && isActiveDestination) {
            guard trimmedQuery.isEmpty, isActiveDestination else { return }
            await live.loadTrendsIfNeeded()
        }
        .onChange(of: model.selectedSkeet?.id) { _, _ in
            refreshIfBecameActive()
        }
        .onChange(of: model.selectedPanel) { _, _ in
            refreshIfBecameActive()
        }
        .onAppear {
            if searchDraft != model.exploreQuery {
                searchDraft = model.exploreQuery
            }
        }
        .onChange(of: model.exploreQuery) { _, newValue in
            if searchDraft != newValue {
                searchDraft = newValue
            }
        }
    }

    private func loadScrollPosition(query: String) {
        scrollSaveTask?.cancel()
        restoredItemID = nil
        visibleItemID = nil
        activeScrollKey = "search-\(query)"
        guard let saved = ScrollPositionStore.lastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: "search-\(query)"
        ) else {
            return
        }
        restoredItemID = saved
        restoreScrollIfPossible()
    }

    private func resetScrollForEmptyQuery() {
        scrollSaveTask?.cancel()
        activeScrollKey = nil
        restoredItemID = nil
        visibleItemID = nil
    }

    private func restoreScrollIfPossible() {
        guard live.currentSearchQuery == trimmedQuery,
              visibleItemID == nil,
              let restoredItemID,
              results.accounts.contains(where: { $0.id == restoredItemID })
                || results.skeets.contains(where: { $0.id == restoredItemID }) else {
            return
        }
        visibleItemID = restoredItemID
        self.restoredItemID = nil
    }

    private func scheduleScrollSave(_ itemID: String?) {
        guard let itemID,
              let key = activeScrollKey,
              live.currentSearchQuery == trimmedQuery else {
            return
        }
        scrollSaveTask?.cancel()
        scrollSaveTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 900_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, activeScrollKey == key else { return }
            ScrollPositionStore.setLastVisible(
                accountID: store.currentAccount.id,
                scope: model.scrollScope,
                feed: key,
                itemID: itemID
            )
        }
    }

    private func saveScrollPosition(_ itemID: String?) {
        guard let itemID,
              let key = activeScrollKey,
              live.currentSearchQuery == trimmedQuery else {
            return
        }
        ScrollPositionStore.setLastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: key,
            itemID: itemID
        )
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(Theme.textSecondary)

            TextField("Search Bluesky", text: $searchDraft)
                .textFieldStyle(.plain)
                .font(Theme.inter(15))
                .foregroundColor(Theme.textPrimary)
                .onSubmit {
                    model.exploreQuery = searchDraft
                    guard !trimmedDraft.isEmpty else { return }
                    Task { await live.search(query: trimmedDraft, tab: live.activeSearchTab) }
                }

            if !trimmedDraft.isEmpty {
                Button {
                    toggleSavedSearch()
                } label: {
                    Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(isSaved ? Theme.accent : Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help(isSaved ? "Remove saved search" : "Save search")
            }

            if !searchDraft.isEmpty {
                Button {
                    searchDraft = ""
                    model.exploreQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.textPrimary.opacity(0.06))
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var searchTabBar: some View {
        HStack(spacing: 0) {
            ForEach(ExploreSearchTab.allCases) { tab in
                Button {
                    Task { await live.selectSearchTab(tab) }
                } label: {
                    VStack(spacing: 0) {
                        Text(tab.title)
                            .font(Theme.inter(
                                14,
                                weight: live.activeSearchTab == tab ? .semibold : .regular
                            ))
                            .foregroundColor(
                                live.activeSearchTab == tab
                                    ? Theme.textPrimary
                                    : Theme.textSecondary
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)

                        Rectangle()
                            .fill(live.activeSearchTab == tab ? Theme.accent : .clear)
                            .frame(height: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .background(alignment: .bottom) {
            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)
        }
    }

    private var hint: some View {
        VStack(alignment: .leading, spacing: 0) {
            PullToRefreshHeader(
                progress: model.pullToRefreshProgress,
                isReady: model.isPullToRefreshReady,
                isRefreshing: model.isPullRefreshing
            )

            if hasTrendContent {
                trendingSection
            }

            if !store.lists.isEmpty {
                yourListsSection
            }

            if savedSearches.searches.isEmpty {
                if store.lists.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 34, weight: .regular))
                            .foregroundColor(Theme.textSecondary)
                        Text("Search Bluesky")
                            .font(Theme.inter(17, weight: .bold))
                            .foregroundColor(Theme.textPrimary)
                        Text("Find people and Skeets from your Bluesky account.")
                            .font(Theme.inter(13))
                            .foregroundColor(Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 90)
                }
            } else {
                HStack {
                    Text("Saved searches")
                        .font(Theme.inter(16, weight: .bold))
                        .foregroundColor(Theme.textPrimary)

                    Spacer()

                    Text("\(savedSearches.searches.count)")
                        .font(Theme.inter(12, weight: .semibold))
                        .foregroundColor(Theme.textSecondary)
                }
                .padding(.horizontal, 16)
                .padding(.top, store.lists.isEmpty ? 14 : 20)
                .padding(.bottom, 6)

                ForEach(savedSearches.searches) { search in
                    savedSearchRow(search)
                    Rectangle()
                        .fill(Theme.chromeSeparator)
                        .frame(height: 1)
                        .padding(.leading, 16)
                }

                Text("Search for people and Skeets, then use the bookmark button to save a query here.")
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 24)
            }
        }
    }

    private var trendingSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Trending on Bluesky")
                    .font(Theme.inter(16, weight: .bold))
                    .foregroundColor(Theme.textPrimary)

                Spacer()

                Text("Best effort")
                    .font(Theme.inter(12, weight: .semibold))
                    .foregroundColor(Theme.textSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, store.lists.isEmpty ? 14 : 20)
            .padding(.bottom, 6)

            ForEach(live.trends) { trend in
                trendRow(trend)
                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)
                    .padding(.leading, 16)
            }

            if live.isLoadingTrends && live.trends.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            } else if let error = live.trendsError, live.trends.isEmpty {
                Text(error)
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(2)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
        }
    }

    private func trendRow(_ trend: ExploreTrend) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(trend.name)
                .font(Theme.inter(14, weight: .semibold))
                .foregroundColor(Theme.textPrimary)
                .lineLimit(1)

            if let description = trend.description, !description.isEmpty {
                Text(description)
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture {
            model.openSearch(query: trend.topic)
        }
    }

    private var yourListsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Your lists")
                    .font(Theme.inter(16, weight: .bold))
                    .foregroundColor(Theme.textPrimary)

                Spacer()

                Text("\(store.lists.count)")
                    .font(Theme.inter(12, weight: .semibold))
                    .foregroundColor(Theme.textSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 6)

            ForEach(store.lists) { list in
                exploreListRow(list)
                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)
                    .padding(.leading, 16)
            }
        }
        .padding(.bottom, savedSearches.searches.isEmpty ? 24 : 0)
    }

    private func exploreListRow(_ list: SunsetList) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.accent.opacity(0.12))
                    .frame(width: 42, height: 42)
                Image(systemName: list.icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(Theme.accent)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(list.name)
                    .font(Theme.inter(15, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                Text(list.description)
                    .font(Theme.inter(13))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
                Text("\(list.memberCount) members")
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
            }

            Spacer(minLength: 0)

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            model.openList(list)
        }
    }

    private var searchPrompt: some View {
        VStack(spacing: 8) {
            Image(systemName: "return")
                .font(.system(size: 30, weight: .regular))
                .foregroundColor(Theme.textSecondary)
            Text("Press Enter to search")
                .font(Theme.inter(16, weight: .bold))
                .foregroundColor(Theme.textPrimary)
            Text("Search for “\(trimmedDraft)”")
                .font(Theme.inter(13))
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 90)
    }

    private func savedSearchRow(_ search: SavedSearch) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(Theme.textSecondary)
                .frame(width: 22)

            Text(search.query)
                .font(Theme.inter(14, weight: .medium))
                .foregroundColor(Theme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button {
                savedSearches.remove(search)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove saved search")
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .contentShape(Rectangle())
        .onTapGesture {
            model.openSearch(query: search.query)
        }
    }

    private func toggleSavedSearch() {
        let value = trimmedDraft
        guard !value.isEmpty else { return }
        let nowSaved = savedSearches.toggle(value)
        model.showToast(nowSaved ? "Search saved" : "Saved search removed")
    }

    private var loading: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text("Searching Bluesky…")
                .font(Theme.inter(13))
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 90)
    }

    private var noResults: some View {
        VStack(spacing: 8) {
            Image(systemName: "text.magnifyingglass")
                .font(.system(size: 32, weight: .regular))
                .foregroundColor(Theme.textSecondary)
            Text("No results for “\(trimmedDraft)”")
                .font(Theme.inter(16, weight: .bold))
                .foregroundColor(Theme.textPrimary)
            Text("Try a different name, handle, or keyword.")
                .font(Theme.inter(13))
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 90)
    }
}
