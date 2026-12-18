import AppKit
import SwiftUI

struct ProfileView: View {
    let account: Account
    var showsBackButton: Bool = false

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var windows: WindowCoordinator
    @ObservedObject private var shinigamiEyes = ShinigamiEyesStore.shared
    @State private var isLoadingTab = false
    @State private var visibleSkeetTracker = VisibleSkeetTracker()
    @State private var pendingRestoreID: String?
    @State private var activeScrollFeed: String?
    @State private var scrollSaveTask: Task<Void, Never>?
    @State private var showBioTranslation = false
    @State private var bannerIsHovered = false
    @State private var bannerIsExpanded = false
    @State private var bannerWidth: CGFloat = 0
    @ObservedObject private var notesStore = AccountNotesStore.shared
    @State private var isEditingNote = false
    @State private var draftNote = ""
    @State private var followedByYou: [Account] = []

    private var current: Account {
        store.profileAccount(for: account.handle) ?? account
    }

    private var detailsKey: String {
        current.handle
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private var joinedHeaderText: String {
        let details = live.accountDetails[detailsKey]
        let date = formattedJoinedDate(details?.joinedAt ?? details?.createdAt)
        return date.isEmpty ? "Details" : "Joined \(date)"
    }

    private var websiteURL: URL? {
        let raw = current.website?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }
        let candidate = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private func profileLinkIcon(_ link: ProfileLink) -> some View {
        Group {
            if let iconURL = link.iconURL {
                CachedAsyncImage(url: iconURL) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(systemName: "link")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.accent)
                    }
                }
            } else {
                Image(systemName: "link")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.accent)
            }
        }
        .frame(width: 14, height: 14)
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }

    private func websiteDisplayText(_ url: URL) -> String {
        guard let host = url.host else { return url.absoluteString }
        var text = host.lowercased().hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let path = url.path
        if !path.isEmpty, path != "/" {
            text += path
        }
        return text.count > 48 ? String(text.prefix(47)) + "…" : text
    }

    private var availableTabs: [ProfileTab] {
        var tabs: [ProfileTab] = [.skeets, .replies, .reskeets, .media]
        // Other people's likes are private, so only the signed-in account can
        // see its own Likes tab.
        if current.id == store.currentAccount.id {
            tabs.append(.likes)
        }
        return tabs
    }

    private var selectedTab: ProfileTab {
        availableTabs.contains(model.selectedProfileTab)
            ? model.selectedProfileTab
            : .skeets
    }

    private var skeets: [Skeet] {
        store.skeets(for: current, tab: selectedTab)
    }

    private var filtersAreActive: Bool {
        TimelineFilterStore.shared.isActive || MuteFilterStore.shared.hasActiveFilters
    }

    /// Profile screens stay alive behind skeet details so Back can reuse the
    /// header and scroll position. This flags the visible profile so it can refresh quietly.
    private var isActiveProfile: Bool {
        guard model.selectedSkeet == nil else { return false }
        if let selected = model.selectedProfile {
            return selected.id == current.id
        }
        return model.selectedPanel == .profile
            && model.selectedListName == nil
            && current.id == store.currentAccount.id
    }

    /// The signed-in account's root profile with no detail on top. Its saved
    /// scroll position is cleared on entry so a stale save isn't restored again.
    private var isOwnRootProfile: Bool {
        !showsBackButton
            && model.selectedPanel == .profile
            && model.selectedProfile == nil
            && model.selectedListName == nil
            && model.selectedSkeet == nil
            && current.id == store.currentAccount.id
    }

    private func refreshIfBecameActive() {
        guard isActiveProfile else { return }
        Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return
            }
            guard isActiveProfile else { return }
            await live.refreshActiveContentIfNeeded(model: model)
        }
    }

    private var scrollContextKey: String {
        "\(store.currentAccount.id)|\(profileFeed)"
    }

    private var profileFeed: String {
        LiveDataController.profileFeed(handle: current.handle, tab: selectedTab)
    }

    private var profileTopID: String { "profile-top" }

    private var emptyTitle: String {
        if filtersAreActive {
            return "No Skeets match your filters"
        }
        switch selectedTab {
        case .skeets: return "No Skeets yet"
        case .reskeets: return "No Reskeets yet"
        case .replies: return "No replies yet"
        case .media: return "No media yet"
        case .likes: return "No likes yet"
        }
    }

    private var emptyMessage: String {
        if filtersAreActive {
            return "Adjust timeline filters or mute rules in Settings."
        }
        switch selectedTab {
        case .skeets:
            return "When @\(current.handle) Skeets, it will show up here."
        case .reskeets:
            return "Reskeets from @\(current.handle) will show up here."
        case .replies:
            return "Replies from @\(current.handle) will show up here."
        case .media:
            return "Photos and videos from @\(current.handle) will show up here."
        case .likes:
            return "Skeets you like will show up here."
        }
    }

    var body: some View {
        let skeetList = skeets

        return VStack(spacing: 0) {
            if showsBackButton {
                BackButtonRow { model.goBack() }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {

                        Color.clear
                            .frame(height: 1)
                            .id(profileTopID)

                        banner
                    profileDetails
                    profileTabs
                    Rectangle()
                        .fill(Theme.chromeSeparator)
                        .frame(height: 1)

                    if skeetList.isEmpty {
                        VStack(spacing: 8) {
                            if isLoadingTab || live.isLoadingProfile(
                                handle: current.handle,
                                tab: selectedTab
                            ) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Loading \(selectedTab.title.lowercased())…")
                                    .font(Theme.inter(13))
                                    .foregroundColor(Theme.textSecondary)
                            } else {
                                Text(emptyTitle)
                                    .font(Theme.inter(16, weight: .bold))
                                    .foregroundColor(Theme.textPrimary)
                                Text(emptyMessage)
                                    .font(Theme.inter(13))
                                    .foregroundColor(Theme.textSecondary)
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 32)
                        .padding(.top, 60)
                    } else {
                        ForEach(Array(skeetList.enumerated()), id: \.element.id) { index, skeet in
                            VStack(spacing: 0) {
                                SkeetRowView(skeet: skeet)
                                    .id(skeet.id)
                                if index < skeetList.count - 1 {
                                    Rectangle()
                                        .fill(Theme.chromeSeparator)
                                        .frame(height: 1)
                                        .padding(.leading, 72)
                                }
                            }
                            .background(
                                GeometryReader { geometry in
                                    let minY = geometry.frame(
                                        in: .named("profileScroll")
                                    ).minY
                                    Color.clear.preference(
                                        key: VisibleSkeetPreferenceKey.self,
                                        value: (minY > -300 && minY < 300)
                                            ? [skeet.id: minY]
                                            : [:]
                                    )
                                }
                            )
                        }

                        if live.canLoadMore(feed: profileFeed) {
                            LoadMoreRow(isLoading: live.isLoadingMore(feed: profileFeed)) {
                                await live.loadMoreProfile(
                                    account: current,
                                    tab: selectedTab
                                )
                            }
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .coordinateSpace(name: "profileScroll")
            .onPreferenceChange(VisibleSkeetPreferenceKey.self) { positions in
                updateVisibleSkeet(from: positions)
            }
            .onChange(of: skeetList.count) { _, _ in
                restoreScrollIfPossible(using: proxy)
            }
            .onChange(of: pendingRestoreID) { _, _ in
                restoreScrollIfPossible(using: proxy)
            }
            .onAppear {
                restoreScrollIfPossible(using: proxy)
            }
            .onDisappear {
                scrollSaveTask?.cancel()
                saveScrollPosition(visibleSkeetTracker.id)
            }
            .onChange(of: model.selectedPanel) { _, newPanel in
                guard newPanel == .profile,
                      !showsBackButton,
                      model.selectedProfile == nil,
                      model.selectedListName == nil,
                      model.selectedSkeet == nil,
                      current.id == store.currentAccount.id else { return }
                scrollSaveTask?.cancel()
                pendingRestoreID = nil
                visibleSkeetTracker.id = nil
                ScrollPositionStore.clear(
                    accountID: store.currentAccount.id,
                    feed: profileFeed,
                    scope: model.scrollScope
                )
                DispatchQueue.main.async {
                    proxy.scrollTo(profileTopID, anchor: .top)
                }
            }
            }
        }
        .background(Theme.contentBackground)
        .onAppear(perform: normalizeSelectedTab)
        .onChange(of: current.id) { _, _ in
            showBioTranslation = false
            bannerIsExpanded = false
            bannerIsHovered = false
            isEditingNote = false
            draftNote = ""
            normalizeSelectedTab()
        }
        .onChange(of: model.selectedProfileTab) { oldTab, newTab in
            if let visibleSkeetID = visibleSkeetTracker.id {
                ScrollPositionStore.setLastVisible(
                    accountID: store.currentAccount.id,
                    scope: model.scrollScope,
                    feed: LiveDataController.profileFeed(
                        handle: current.handle,
                        tab: oldTab
                    ),
                    itemID: visibleSkeetID
                )
            }
            pendingRestoreID = nil
            visibleSkeetTracker.id = nil
            activeScrollFeed = LiveDataController.profileFeed(
                handle: current.handle,
                tab: newTab
            )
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
        .task(id: scrollContextKey) {
            loadScrollPosition()
        }
        // Follow state matters more than the joined date and header extras, so
        // fetch it right away instead of waiting on the gated profile request.
        .task(id: current.handle.lowercased()) {
            await live.loadFollowState(handle: current.handle)
        }
        .task(id: detailsKey) {
            await live.loadAccountDetails(current)
        }
        // Social proof is a small extra. It must never delay follow state or
        // the feed, and it's pointless on your own profile.
        .task(id: "followers-you-know-\(current.handle.lowercased())") {
            let isOwn = current.id == store.currentAccount.id
                || current.handle.lowercased() == store.currentAccount.handle.lowercased()
            guard !isOwn else {
                followedByYou = []
                return
            }
            // Show the local snapshot first, then refresh quietly so the row
            // appears right away on a cold open.
            if let cached = await live.cachedFollowersYouKnow(for: current),
               !Task.isCancelled {
                followedByYou = cached
            }
            // Some cached accounts from search or DMs may not have a DID yet.
            // The bridge takes a handle then, so still do the fetch.
            let users = await live.fetchFollowersYouKnow(
                userID: current.id.hasPrefix("did:") ? current.id : "",
                handle: current.handle,
                count: 20
            )
            if !Task.isCancelled { followedByYou = users }
        }
        .task(id: "\(current.id)-\(selectedTab.rawValue)") {
            let feed = LiveDataController.profileFeed(
                handle: current.handle,
                tab: selectedTab
            )
            if skeets.isEmpty {
                guard store.needsProfileLoad(
                    handle: current.handle,
                    tab: selectedTab
                ) else {
                    return
                }
                // A navigation prefetch may already be loading this tab.
                // `isLoadingProfile` drives the spinner then.
                if live.isLoadingProfile(handle: current.handle, tab: selectedTab) {
                    return
                }
                isLoadingTab = true
                defer { isLoadingTab = false }
                guard let token = await model.navigationGate.waitForSettled() else {
                    return
                }
                guard model.navigationGate.isCurrent(token),
                      store.needsProfileLoad(
                        handle: current.handle,
                        tab: selectedTab
                      ),
                      !live.isLoadingProfile(
                        handle: current.handle,
                        tab: selectedTab
                      ) else {
                    return
                }
                await live.loadProfile(handle: current.handle, tab: selectedTab)
            } else if live.shouldRefresh(feed: feed) {
                guard let token = await model.navigationGate.waitForSettled() else {
                    return
                }
                guard model.navigationGate.isCurrent(token) else { return }
                await live.refreshActiveContentIfNeeded(model: model)
            }
        }
    }

    private var profileTabs: some View {
        ZStack {
            HStack(spacing: 0) {
                ForEach(availableTabs) { tab in
                    Button {
                        model.selectedProfileTab = tab
                    } label: {
                        VStack(spacing: 0) {
                            Text(tab.title)
                                .font(Theme.inter(
                                    14,
                                    weight: selectedTab == tab ? .semibold : .regular
                                ))
                                .foregroundColor(
                                    selectedTab == tab
                                        ? Theme.textPrimary
                                        : Theme.textSecondary
                                )
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)

                            Rectangle()
                                .fill(selectedTab == tab ? Theme.accent : .clear)
                                .frame(height: 2)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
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

    private func loadScrollPosition() {
        scrollSaveTask?.cancel()
        pendingRestoreID = nil
        visibleSkeetTracker.id = nil
        activeScrollFeed = profileFeed
        guard !isOwnRootProfile else {
            ScrollPositionStore.clear(
                accountID: store.currentAccount.id,
                feed: profileFeed,
                scope: model.scrollScope
            )
            visibleSkeetTracker.id = profileTopID
            return
        }
        guard let saved = ScrollPositionStore.lastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: profileFeed
        ) else {
            return
        }
        pendingRestoreID = saved
    }

    private func restoreScrollIfPossible(using proxy: ScrollViewProxy) {
        guard !isOwnRootProfile,
              visibleSkeetTracker.id == nil,
              let pendingRestoreID,
              skeets.contains(where: { $0.id == pendingRestoreID }) else {
            return
        }
        visibleSkeetTracker.id = pendingRestoreID
        self.pendingRestoreID = nil
        DispatchQueue.main.async {
            proxy.scrollTo(pendingRestoreID, anchor: .top)
        }
    }

    private func updateVisibleSkeet(from positions: [String: CGFloat]) {
        guard !positions.isEmpty else { return }
        let ordered = positions.sorted { $0.value < $1.value }
        let candidate = ordered.last(where: { $0.value <= 0 }) ?? ordered.first
        guard let candidate, candidate.key != visibleSkeetTracker.id else { return }
        visibleSkeetTracker.id = candidate.key
        scheduleScrollSave(candidate.key)
    }

    private func scheduleScrollSave(_ skeetID: String?) {
        guard let skeetID, skeetID != profileTopID,
              let feed = activeScrollFeed, feed == profileFeed else {
            return
        }
        scrollSaveTask?.cancel()
        scrollSaveTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 900_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, activeScrollFeed == feed else { return }
            ScrollPositionStore.setLastVisible(
                accountID: store.currentAccount.id,
                scope: model.scrollScope,
                feed: feed,
                itemID: skeetID
            )
        }
    }

    private func saveScrollPosition(_ skeetID: String?) {
        guard let skeetID, skeetID != profileTopID,
              let feed = activeScrollFeed else { return }
        ScrollPositionStore.setLastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: feed,
            itemID: skeetID
        )
    }

    private func normalizeSelectedTab() {
        if !availableTabs.contains(model.selectedProfileTab) {
            model.selectedProfileTab = .skeets
        }
    }

    private var bannerHeight: CGFloat {
        bannerIsExpanded && bannerWidth > 0 ? bannerWidth / 3 : 112
    }

    private var bannerGradient: some View {
        LinearGradient(
            colors: [
                current.avatarColor.opacity(0.92),
                current.avatarColor.opacity(0.48)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var banner: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let url = current.bannerURL {
                    CachedAsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .scaledToFill()
                        default:
                            bannerGradient
                        }
                    }
                } else {
                    bannerGradient
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: bannerHeight)
            .clipped()
            .contentShape(Rectangle())
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: ContainerWidthPreferenceKey.self,
                        value: geometry.size.width
                    )
                }
            )
            .onPreferenceChange(ContainerWidthPreferenceKey.self) { width in
                if width > 0 {
                    bannerWidth = width
                }
            }
            .onTapGesture {
                if let url = current.bannerURL {
                    windows.openProfileImage(account: current, url: url)
                }
            }
            .overlay(alignment: .topTrailing) {
                if bannerIsHovered, current.bannerURL != nil {
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            bannerIsExpanded.toggle()
                        }
                    } label: {
                        Image(
                            systemName: bannerIsExpanded
                                ? "arrow.down.right.and.arrow.up.left"
                                : "arrow.up.left.and.arrow.down.right"
                        )
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.black.opacity(0.55))
                        .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(bannerIsExpanded ? "Collapse banner" : "Expand banner")
                    .padding(10)
                    .transition(.opacity)
                }
            }
            .onHover { hovered in
                withAnimation(.easeInOut(duration: 0.12)) {
                    bannerIsHovered = hovered
                }
            }

            Group {
                let isOwnProfile = current.id == store.currentAccount.id
                if let avatarURL = current.avatarURL {
                    Button {
                        windows.openProfileImage(account: current, url: avatarURL)
                    } label: {
                        AvatarView(account: current, size: 84, enablePeek: false)
                            .overlay(
                                Circle()
                                    .stroke(Theme.contentBackground, lineWidth: 4)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("View profile picture")
                    .shinigamiEyesMarkContextMenu(for: current, enabled: !isOwnProfile)
                } else {
                    AvatarView(account: current, size: 84, enablePeek: false)
                        .overlay(
                            Circle()
                                .stroke(Theme.contentBackground, lineWidth: 4)
                        )
                        .shinigamiEyesMarkContextMenu(for: current, enabled: !isOwnProfile)
                }
            }
            .padding(.leading, 20)
            .offset(y: 42)
        }
        .padding(.bottom, 42)
    }

    private var noteEditorPopover: some View {
        let handle = current.handle
        return VStack(alignment: .leading, spacing: 10) {
            Text("Private Note")
                .font(Theme.inter(14, weight: .bold))
                .foregroundColor(Theme.textPrimary)

            TextEditor(text: $draftNote)
                .font(Theme.inter(13))
                .foregroundColor(Theme.textPrimary)
                .scrollContentBackground(.hidden)
                .frame(width: 260, height: 100)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Theme.textPrimary.opacity(0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Theme.chromeSeparator, lineWidth: 1)
                )

            Text("Only visible to you on this device.")
                .font(Theme.inter(11))
                .foregroundColor(Theme.textSecondary)

            HStack {
                if notesStore.hasNote(for: handle) {
                    Button("Remove", role: .destructive) {
                        notesStore.setNote("", for: handle)
                        isEditingNote = false
                        model.showToast("Private note removed")
                    }
                    .buttonStyle(.plain)
                    .font(Theme.inter(12, weight: .semibold))
                    .foregroundColor(.red)
                }

                Spacer()

                Button("Cancel") {
                    isEditingNote = false
                }
                .buttonStyle(.plain)
                .font(Theme.inter(12, weight: .semibold))
                .foregroundColor(Theme.textSecondary)

                Button("Save") {
                    notesStore.setNote(draftNote, for: handle)
                    isEditingNote = false
                    model.showToast(
                        notesStore.hasNote(for: handle) ? "Note saved" : "Note removed"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 292)
    }

    private var profileDetails: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 4) {
                    let profileURL = ShinigamiEyesStore.blueskyProfileURLString(forHandle: current.handle)
                    let profileLabel = profileURL.flatMap { shinigamiEyes.label(forBlueskyProfileURL: $0) }
                        ?? shinigamiEyes.label(forHandle: current.handle)
                    let isOwnProfile = current.id == store.currentAccount.id
                    let privateNote = notesStore.note(for: current.handle)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    Text(current.name)
                        .font(Theme.inter(22, weight: .bold))
                        .foregroundColor(profileLabel?.color ?? Theme.textPrimary)
                        .shinigamiEyesMarkContextMenu(for: current, enabled: !isOwnProfile)
                        .lineLimit(1)
                    if let pronouns = current.pronouns, !pronouns.isEmpty {
                        Text(pronouns)
                            .font(Theme.inter(14))
                            .foregroundColor(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    if !privateNote.isEmpty {
                        Button {
                            draftNote = notesStore.note(for: current.handle)
                            isEditingNote = true
                        } label: {
                            Image(systemName: "note.text")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(Theme.textSecondary)
                                .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)
                        .help(privateNote)
                    }
                    if current.isVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 15))
                            .foregroundColor(Theme.accent)
                    }
                }

                Spacer(minLength: 8)

                if current.id != store.currentAccount.id {
                    ProfileActionsMenu(
                        account: current,
                        hasPrivateNote: notesStore.hasNote(for: current.handle),
                        onEditPrivateNote: {
                            draftNote = notesStore.note(for: current.handle)
                            isEditingNote = true
                        }
                    )

                    Button {
                        windows.openChat(with: current)
                    } label: {
                        Image(systemName: "envelope")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Theme.textPrimary)
                            .frame(width: 32, height: 32)
                            .background(Theme.textPrimary.opacity(0.08))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Message @\(current.handle)")
                }
                FollowButton(account: current)
            }
            .popover(isPresented: $isEditingNote, arrowEdge: .bottom) {
                noteEditorPopover
            }

            HStack(alignment: .center, spacing: 8) {
                Text("@\(current.handle)")
                    .font(Theme.inter(14))
                    .foregroundColor(Theme.textSecondary)
                    .frame(height: 18, alignment: .center)
                    .offset(y: -1.5)
                if current.followsYou {
                    FollowsYouBadge(isMutual: current.isFollowing)
                        .fixedSize()
                        .frame(height: 18, alignment: .center)
                }
            }

            if !current.bio.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    SkeetBodyText(
                        text: current.bio,
                        font: Theme.inter(14),
                        color: Theme.textPrimary,
                        lineSpacing: 2
                    )
                    .contextMenu {
                        Button(showBioTranslation ? "Hide Translation" : "Translate Bio") {
                            showBioTranslation.toggle()
                        }
                    }

                    if showBioTranslation {
                        SkeetTranslationView(
                            skeetID: "bio:\(current.id)",
                            text: current.bio,
                            sourceLanguageCode: nil,
                            fontSize: 14,
                            lineSpacing: 2,
                            allowsSelection: true,
                            onHide: { showBioTranslation = false }
                        )
                    }
                }
                .padding(.top, 6)
            }

            if !current.profileLinks.isEmpty {
                WrappingHStack(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(current.profileLinks) { link in
                        Button {
                            NSWorkspace.shared.open(link.url)
                        } label: {
                            HStack(spacing: 6) {
                                profileLinkIcon(link)
                                Text(link.title)
                                    .font(Theme.inter(13))
                                    .foregroundColor(Theme.textPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Theme.textPrimary.opacity(0.06))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(link.url.absoluteString)
                    }
                }
                .padding(.top, 8)
            } else if let url = websiteURL {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "link")
                            .font(.system(size: 11, weight: .semibold))
                        Text(websiteDisplayText(url))
                            .font(Theme.inter(13))
                            .lineLimit(1)
                    }
                    .foregroundColor(Theme.accent)
                }
                .buttonStyle(.plain)
                .help(url.absoluteString)
                .padding(.top, 8)
            }

            HStack(spacing: 16) {
                Button {
                    model.openProfileConnections(current, tab: .following)
                } label: {
                    HStack(spacing: 4) {
                        Text(formatCount(current.following))
                            .font(Theme.inter(13, weight: .bold))
                            .foregroundColor(Theme.textPrimary)
                        Text("Following")
                            .font(Theme.inter(13))
                            .foregroundColor(Theme.textSecondary)
                    }
                }
                .buttonStyle(.plain)

                Button {
                    model.openProfileConnections(current, tab: .followers)
                } label: {
                    HStack(spacing: 4) {
                        Text(formatCount(current.followers))
                            .font(Theme.inter(13, weight: .bold))
                            .foregroundColor(Theme.textPrimary)
                        Text("Followers")
                            .font(Theme.inter(13))
                            .foregroundColor(Theme.textSecondary)
                    }
                }
                .buttonStyle(.plain)

                Button {
                    model.openAboutAccount(current)
                } label: {
                    HStack(spacing: 4) {
                        Text(joinedHeaderText)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .font(Theme.inter(12, weight: .semibold))
                    .foregroundColor(Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("About this account")
            }
            .padding(.top, 8)

            if !followedByYou.isEmpty {
                Button {
                    model.openProfileConnections(current, tab: .followersYouKnow)
                } label: {
                    HStack(spacing: 6) {
                        HStack(spacing: -5) {
                            ForEach(Array(followedByYou.prefix(3).enumerated()), id: \.element.id) { index, acct in
                                AvatarView(account: acct, size: 16, enablePeek: false)
                                    .overlay(Circle().stroke(Theme.contentBackground, lineWidth: 1))
                                    .zIndex(Double(followedByYou.count - index))
                            }
                        }
                        Text(followersYouKnowSummary(followedByYou))
                            .font(Theme.inter(12))
                            .foregroundColor(Theme.textSecondary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
    }
}
