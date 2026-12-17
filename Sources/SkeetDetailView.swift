import SwiftUI

private struct ThreadedSkeet: Identifiable {
    let skeet: Skeet
    let connectsToPrevious: Bool
    let connectsToNext: Bool

    var id: String { skeet.id }
}

struct SkeetDetailView: View {
    let skeet: Skeet

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @State private var showTranslation = false
    @State private var isWaitingForReplies = false
    @State private var contentWidth: CGFloat = 0

    private var current: Skeet {
        store.skeet(withID: skeet.id) ?? skeet
    }

    private var replies: [Skeet] {
        store.replies(to: current)
    }

    private var replyFeed: String {
        "replies-\(current.id)"
    }

    private func retryReplies() {
        guard !isWaitingForReplies, !live.isLoadingSkeetDetail else { return }
        isWaitingForReplies = true
        Task {
            await live.loadSkeetDetail(current)
            isWaitingForReplies = false
        }
    }

    private var blockedSkeetIDs: Set<String> {
        live.blockedSkeetIDsByDetail[skeet.id] ?? []
    }

    /// Ancestors of the current skeet, oldest first, so the direct parent sits
    /// right above the skeet.
    private var ancestorChain: [Skeet] {
        let currentID = AppStore.canonicalSkeetID(current.id)

        // The thread endpoint returns the full parent chain. Walk it from the
        // current post so every parent keeps its own reply_to_id link; store
        // copies are only used for live action state (bookmark/like counts).
        if let fetched = live.detailAncestorsByID[currentID], !fetched.isEmpty {
            var chain: [Skeet] = []
            var seen: Set<String> = [currentID]
            var cursor: Skeet = current
            for _ in 0..<detailAncestorLimit {
                guard let rawParentID = cursor.replyToID, !rawParentID.isEmpty else { break }
                let parentID = AppStore.canonicalSkeetID(rawParentID)
                guard !seen.contains(parentID),
                      let fetchedAncestor = fetched.first(where: {
                          AppStore.canonicalSkeetID($0.id) == parentID
                              || AppStore.canonicalSkeetID($0.statusID) == parentID
                      }) else { break }

                var display = fetchedAncestor
                if let cached = store.skeet(withID: parentID), cached.author.handle != "blocked" {
                    display.isBookmarked = cached.isBookmarked
                    display.bookmarkCount = cached.bookmarkCount
                    display.isLiked = cached.isLiked
                    display.likeCount = cached.likeCount
                    display.isReskeeted = cached.isReskeeted
                    display.reskeetCount = cached.reskeetCount
                    display.replyCount = cached.replyCount
                    display.deletedAt = cached.deletedAt
                    display.deletedReason = cached.deletedReason
                }
                chain.append(display)
                seen.insert(parentID)
                cursor = display
            }
            DebugLog.write("ancestorChain fetched count=\(chain.count) ids=\(chain.map { $0.id })")
            return chain.reversed()
        }

        var chain: [Skeet] = []
        var seen: Set<String> = [currentID]
        var cursor: Skeet = current
        DebugLog.write("ancestorChain start current.id=\(current.id) statusID=\(current.statusID) replyToID=\(current.replyToID ?? "nil") replyContext=\(current.replyContext?.statusID ?? "nil")")

        for step in 0..<detailAncestorLimit {
            if let rawParentID = cursor.replyToID, !rawParentID.isEmpty {
                let parentID = AppStore.canonicalSkeetID(rawParentID)
                if !seen.contains(parentID) {
                    if let parent = store.skeet(withID: parentID) {
                        DebugLog.write("ancestorChain step=\(step) found parent by replyToID id=\(parent.id) replyToID=\(parent.replyToID ?? "nil") ctx=\(parent.replyContext?.statusID ?? "nil")")
                        chain.append(parent)
                        seen.insert(parentID)
                        cursor = parent
                        continue
                    }

                    if let context = cursor.replyContext,
                       context.statusID.map(AppStore.canonicalSkeetID) == parentID,
                       let placeholder = context.placeholderSkeet(
                           account: store.profileAccount(for: context.authorHandle)
                       ) {
                        DebugLog.write("ancestorChain step=\(step) placeholder from replyToID/context match parentID=\(parentID)")
                        chain.append(placeholder)
                    } else {
                        DebugLog.write("ancestorChain step=\(step) MISS replyToID parentID=\(parentID) cursor=\(cursor.id) cursorCtx=\(cursor.replyContext?.statusID ?? "nil")")
                    }
                    break
                }
            }

            if let context = cursor.replyContext,
               let rawID = context.statusID,
               !rawID.isEmpty {
                let id = AppStore.canonicalSkeetID(rawID)
                if !seen.contains(id) {
                    if let parent = store.skeet(withID: id) {
                        DebugLog.write("ancestorChain step=\(step) found parent by context id=\(parent.id) replyToID=\(parent.replyToID ?? "nil") ctx=\(parent.replyContext?.statusID ?? "nil")")
                        chain.append(parent)
                        seen.insert(id)
                        cursor = parent
                        continue
                    }

                    if let placeholder = context.placeholderSkeet(
                        account: store.profileAccount(for: context.authorHandle)
                    ) {
                        DebugLog.write("ancestorChain step=\(step) placeholder from context id=\(id)")
                        chain.append(placeholder)
                    } else {
                        DebugLog.write("ancestorChain step=\(step) MISS context id=\(id)")
                    }
                    break
                }
            }

            DebugLog.write("ancestorChain step=\(step) no parent cursor=\(cursor.id)")
            break
        }

        DebugLog.write("ancestorChain result count=\(chain.count) ids=\(chain.map { $0.id })")
        return chain.reversed()
    }

    private var threadedReplies: [ThreadedSkeet] {
        let all = replies
        guard !all.isEmpty else { return [] }

        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        var childrenByParent: [String: [Skeet]] = [:]
        var roots: [Skeet] = []

        for reply in all {
            if let parentID = reply.replyToID, byID[parentID] != nil {
                childrenByParent[parentID, default: []].append(reply)
            } else {
                roots.append(reply)
            }
        }

        for key in childrenByParent.keys {
            childrenByParent[key]?.sort { $0.date < $1.date }
        }
        roots.sort { $0.date < $1.date }

        var ordered: [Skeet] = []
        ordered.reserveCapacity(all.count)
        var visited: Set<String> = []

        func appendThread(_ skeet: Skeet) {
            guard visited.insert(skeet.id).inserted else { return }
            ordered.append(skeet)
            for child in childrenByParent[skeet.id] ?? [] {
                appendThread(child)
            }
        }

        for root in roots {
            appendThread(root)
        }
        for reply in all where !visited.contains(reply.id) {
            appendThread(reply)
        }

        return ordered.enumerated().map { index, reply in
            let previousIsParent = index > 0 && reply.replyToID == ordered[index - 1].id
            let nextIsChild = index + 1 < ordered.count
                && ordered[index + 1].replyToID == reply.id
            return ThreadedSkeet(
                skeet: reply,
                connectsToPrevious: previousIsParent,
                connectsToNext: nextIsChild
            )
        }
    }

    var body: some View {
        let replyList = threadedReplies
        let loadedReplyCount = replies.count
        // The action row gets its count from Bluesky. When a reply request is
        // still running (or a cached thread was trimmed) showing the loaded
        // list's zero makes a healthy thread look empty.
        let replyCount = max(loadedReplyCount, current.replyCount)

        return VStack(spacing: 0) {
            BackButtonRow { model.goBack() }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {

                    let ancestors = ancestorChain
                    if !ancestors.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(ancestors.enumerated()), id: \.element.id) { index, ancestor in
                                DetailThreadRow(
                                    skeet: ancestor,
                                    showsReplyContext: false,
                                    showsActions: true,
                                    connectsToPrevious: index > 0,
                                    connectsToNext: true
                                )

                                Rectangle()
                                    .fill(Theme.chromeSeparator)
                                    .frame(height: 1)
                                    .padding(.leading, 72)
                            }
                        }
                    }

                    mainSkeet
                        .background(
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: ContainerWidthPreferenceKey.self,
                                    value: geometry.size.width
                                )
                            }
                        )
                        .onPreferenceChange(ContainerWidthPreferenceKey.self) { width in
                            guard width > 0, abs(width - contentWidth) > 0.5 else { return }
                            contentWidth = width
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, ancestors.isEmpty ? 4 : 12)

                    let isLoadingReplies = live.isLoadingSkeetDetail || isWaitingForReplies
                    let showRepliesSection = !replyList.isEmpty
                        || (loadedReplyCount == 0 && current.replyCount > 0)

                    if showRepliesSection {
                        Rectangle()
                            .fill(Theme.chromeSeparator)
                            .frame(height: 1)
                            .padding(.top, 14)

                        Text("Replies")
                            .font(Theme.inter(17, weight: .bold))
                            .foregroundColor(Theme.textPrimary)
                            .padding(.horizontal, 20)
                            .padding(.top, 14)
                            .padding(.bottom, 4)

                        if replyList.isEmpty {
                            if isLoadingReplies {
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
                            } else if loadedReplyCount == 0, current.replyCount > 0 {
                                HStack(spacing: 10) {
                                    Text("Replies couldn’t be loaded.")
                                        .font(Theme.inter(13))
                                        .foregroundColor(Theme.textSecondary)
                                    Button("Try Again") {
                                        retryReplies()
                                    }
                                    .buttonStyle(.plain)
                                    .font(Theme.inter(13, weight: .semibold))
                                    .foregroundColor(Theme.accent)
                                }
                                .padding(.horizontal, 20)
                                .padding(.vertical, 16)
                            }
                        } else {
                        // Replies arrive in batches of ten. Build them lazily so
                        // a long conversation does not create every row at once.
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(replyList.enumerated()), id: \.element.id) { index, item in
                                DetailThreadRow(
                                    skeet: item.skeet,
                                    showsReplyContext: false,
                                    showsActions: true,
                                    connectsToPrevious: item.connectsToPrevious,
                                    connectsToNext: item.connectsToNext
                                )

                                if index < replyList.count - 1 {
                                    Rectangle()
                                        .fill(Theme.chromeSeparator)
                                        .frame(height: 1)
                                        .padding(.leading, 72)
                                }
                            }
                        }
                    }

                        if live.canLoadMore(feed: replyFeed) {
                            LoadMoreRow(
                                isLoading: live.isLoadingMore(feed: replyFeed)
                            ) {
                                await live.loadMoreReplies(for: current)
                            }
                        }
                    }
                }
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Theme.contentBackground)
        .environment(\.blockedSkeetIDs, blockedSkeetIDs)
        .task(id: skeet.id) {
            guard live.needsSkeetDetail(current) else { return }
            isWaitingForReplies = true
            defer { isWaitingForReplies = false }
            guard let token = await model.navigationGate.waitForSettled() else {
                return
            }
            let target = current
            guard model.navigationGate.isCurrent(token),
                  live.needsSkeetDetail(target) else {
                return
            }
            await live.loadSkeetDetail(target)
        }
        .onDisappear {
            isWaitingForReplies = false
        }
        .onChange(of: current.id) { _, _ in
            showTranslation = false
        }
    }

    private var mainSkeet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Button {
                    model.openProfile(current.author)
                } label: {
                    AvatarView(account: current.author, size: 52)
                }
                .buttonStyle(.plain)
                .help("View @\(current.author.handle)")
                .contextMenu {
                    ShinigamiEyesMarkMenuItems(handle: current.author.handle, displayName: current.author.name)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(current.author.name)
                            .font(Theme.inter(16, weight: .bold))
                            .shinigamiEyesNameColor(for: current.author.handle)
                            .shinigamiEyesMarkContextMenu(for: current.author)
                        if current.author.isVerified {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 13))
                                .foregroundColor(Theme.accent)
                        }
                    }
                    Text("@\(current.author.handle)")
                        .font(Theme.inter(14))
                        .foregroundColor(Theme.textSecondary)
                }

                Spacer(minLength: 8)

                if current.author.handle != "blocked",
                   current.author.id != store.currentAccount.id {
                    FollowButton(account: current.author)
                }

                SkeetMoreMenu(
                    skeet: current,
                    showTranslation: $showTranslation
                )
            }

            SkeetBodyText(
                text: current.displayText,
                font: Theme.inter(20),
                color: Theme.textPrimary,
                lineSpacing: 5,
                linkFacets: current.linkFacets
            )
            .textSelection(.enabled)

            if showTranslation,
               !current.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                SkeetTranslationView(
                    skeetID: current.statusID,
                    text: current.displayText,
                    sourceLanguageCode: current.languageCode,
                    fontSize: 19,
                    lineSpacing: 5,
                    allowsSelection: true,
                    onHide: { showTranslation = false }
                )
            }

            if ancestorChain.isEmpty, let parent = current.replyContext {
                ReplyContextView(quoted: parent) {
                    model.openQuotedSkeet(
                        parent,
                        cached: parent.statusID.flatMap { store.skeet(withID: $0) },
                        account: store.profileAccount(for: parent.authorHandle)
                    )
                }
            }

            if current.poll != nil {
                SkeetPollView(skeet: current)
            }

            if !current.media.isEmpty {
                MediaCarouselView(
                    media: current.media,
                    skeet: current,
                    availableWidth: contentWidth,
                    minHeight: 300,
                    maxHeight: 760,
                    heightRatio: 0.52
                )
            }

            if let quoted = current.quotedSkeet {
                QuotedSkeetView(quoted: quoted) {
                    model.openQuotedSkeet(
                        quoted,
                        cached: quoted.statusID.flatMap { store.skeet(withID: $0) },
                        account: store.profileAccount(for: quoted.authorHandle)
                    )
                }
            }

            if let note = current.communityNote {
                CommunityNoteView(note: note)
            }

            HStack(spacing: 8) {
                if !showTranslation,
                   !current.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        showTranslation = true
                    } label: {
                        Label("Translate", systemImage: "character.bubble")
                    }
                    .buttonStyle(.plain)
                    .font(Theme.inter(13, weight: .semibold))
                    .foregroundColor(Theme.accent)
                }

                Spacer(minLength: 12)

                if current.author.handle != "blocked" {
                    Text(fullRelativeDate(from: current.date))
                        .fixedSize()
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                }
            }

            if blockedSkeetIDs.contains(current.id) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "hand.raised.slash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Skeet blocked")
                            .font(Theme.inter(13, weight: .semibold))
                            .foregroundColor(.orange)
                        Text(
                            current.author.handle == "blocked"
                                ? "Sunset doesn’t have a saved copy of this skeet."
                                : "Showing the last saved copy from your local archive."
                        )
                        .font(Theme.inter(12))
                        .foregroundColor(Theme.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.orange.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if current.deletedAt != nil {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Deleted from Bluesky")
                            .font(Theme.inter(13, weight: .semibold))
                            .foregroundColor(.red)
                        Text("Showing last saved copy from your local archive.")
                            .font(Theme.inter(12))
                            .foregroundColor(Theme.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.red.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if current.author.handle != "blocked" {
                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)

                SkeetActionRow(skeet: current)
                    .padding(.vertical, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DetailThreadRow: View {
    let skeet: Skeet
    var showsReplyContext: Bool = true
    var showsActions: Bool = true
    var connectsToPrevious: Bool = false
    var connectsToNext: Bool = false

    var body: some View {
        SkeetRowView(
            skeet: skeet,
            showsReplyContext: showsReplyContext,
            showsActions: showsActions
        )
        .overlay(alignment: .topLeading) {
            if connectsToPrevious || connectsToNext {
                GeometryReader { geometry in
                    let avatarTop: CGFloat = 12
                    let avatarBottom: CGFloat = 12 + 46
                    let lineX: CGFloat = 38
                    let lineWidth: CGFloat = 2
                    let height = geometry.size.height

                    ZStack(alignment: .topLeading) {
                        if connectsToPrevious {
                            Rectangle()
                                .fill(Theme.chromeSeparator)
                                .frame(width: lineWidth, height: max(0, avatarTop))
                                .offset(x: lineX, y: 0)
                        }

                        if connectsToNext {
                            Rectangle()
                                .fill(Theme.chromeSeparator)
                                .frame(
                                    width: lineWidth,
                                    height: max(0, height - avatarBottom)
                                )
                                .offset(x: lineX, y: avatarBottom)
                        }
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }
}
