import SwiftUI

struct NotificationsView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var windows: WindowCoordinator
    @State private var isWaitingForNavigation = false

    private var notifications: [NotificationItem] {
        store.notifications(for: model.notificationFilter)
    }

    private var feed: String {
        LiveDataController.notificationFeed(model.notificationFilter)
    }

    private var isActiveDestination: Bool {
        guard model.selectedSkeet == nil,
              model.selectedProfile == nil,
              model.selectedListName == nil else {
            return false
        }
        return model.selectedPanel == .notifications
    }

    private func refreshIfBecameActive() {
        guard isActiveDestination else { return }
        markReadIfActive()
        guard !notifications.isEmpty else { return }
        Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return
            }
            guard isActiveDestination else { return }
            await live.refreshActiveContentIfNeeded(model: model)
        }
    }

    private func markReadIfActive() {
        guard isActiveDestination, store.unreadNotificationCount > 0 else { return }
        store.markAllNotificationsRead()
        Task { await live.markNotificationsRead() }
    }

    var body: some View {
        let notifications = store.notifications(for: model.notificationFilter)
        VStack(spacing: 0) {
            filterBar
            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {

                    if notifications.isEmpty {
                        emptyState
                    } else {
                        ForEach(notifications) { item in
                            let subject = subjectSkeet(for: item)
                            NotificationRow(item: item, subjectSkeet: subject) {
                                if item.isActionGroup {
                                    windows.openNotificationGroup(item)
                                } else if let subject {
                                    model.openSkeet(subject)
                                } else {
                                    model.openProfile(item.actor)
                                }
                            }
                            .id(item.id)

                            Divider()
                                .padding(.leading, 68)
                        }

                        if live.canLoadMore(feed: feed) {
                            LoadMoreRow(isLoading: live.isLoadingMore(feed: feed)) {
                                await live.loadMoreNotifications(filter: model.notificationFilter)
                            }
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.bottom, 24)
            }
            .id(model.notificationFilter)
            .onChange(of: notifications.count) { _, _ in
                markReadIfActive()
            }
        }
        .background(Theme.contentBackground)
        .task(id: model.notificationFilter) {
            if notifications.isEmpty {
                isWaitingForNavigation = true
                defer { isWaitingForNavigation = false }
                guard let token = await model.navigationGate.waitForSettled() else { return }
                guard model.navigationGate.isCurrent(token), notifications.isEmpty else { return }
                await live.loadNotifications(filter: model.notificationFilter)
                markReadIfActive()
            } else if live.shouldRefresh(feed: feed) {
                guard let token = await model.navigationGate.waitForSettled() else { return }
                guard model.navigationGate.isCurrent(token) else { return }
                await live.refreshActiveContentIfNeeded(model: model)
                markReadIfActive()
            } else {
                markReadIfActive()
            }
        }
        .task(id: isActiveDestination) {
            guard isActiveDestination else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    return
                }
                guard !Task.isCancelled, isActiveDestination else { return }
                await live.refreshActiveContentIfNeeded(model: model)
                markReadIfActive()
            }
        }
        .onChange(of: model.selectedSkeet?.id) { _, _ in refreshIfBecameActive() }
        .onChange(of: model.selectedProfile?.handle) { _, _ in refreshIfBecameActive() }
        .onChange(of: model.selectedListName) { _, _ in refreshIfBecameActive() }
        .onChange(of: model.selectedPanel) { _, _ in refreshIfBecameActive() }
        .onAppear { markReadIfActive() }
    }

    private var filterBar: some View {
        HStack(spacing: 0) {
            ForEach(NotificationFilter.allCases) { filter in
                let selected = model.notificationFilter == filter
                Button {
                    model.notificationFilter = filter
                } label: {
                    VStack(spacing: 0) {
                        Text(filter.title)
                            .font(Theme.inter(13, weight: selected ? .semibold : .regular))
                            .foregroundColor(selected ? Theme.textPrimary : Theme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)

                        Rectangle()
                            .fill(selected ? Theme.accent : .clear)
                            .frame(height: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .background(Theme.contentBackground)
    }

    /// The row's own copy is kept current by refreshes and by like/reskeet
    /// changes, so the store is only searched for cache rows without one.
    /// A store miss scans every cached feed, which was slow once per row.
    private func subjectSkeet(for item: NotificationItem) -> Skeet? {
        if let skeet = item.skeet { return skeet }
        guard let id = item.skeetID else { return nil }
        return store.skeet(withID: id)
    }

    private var emptyState: some View {
        Group {
            if live.isLoadingNotifications || isWaitingForNavigation {
                FeedLoadingState(title: "Loading notifications", topPadding: 96)
            } else {
                FeedEmptyState(
                    symbol: "bell",
                    title: model.notificationFilter == .all
                        ? "No notifications yet"
                        : "No \(model.notificationFilter.title.lowercased()) notifications",
                    message: "Likes, replies and follows from Bluesky will appear here.",
                    symbolSize: 30,
                    symbolWeight: .light,
                    symbolOpacity: 0.7,
                    titleFont: Theme.inter(16, weight: .semibold),
                    messageFont: Theme.inter(12),
                    spacing: 10,
                    topPadding: 96
                )
            }
        }
    }
}

private struct NotificationRow: View {
    let item: NotificationItem
    let subjectSkeet: Skeet?
    let action: () -> Void
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var shinigamiEyes = ShinigamiEyesStore.shared
    @State private var isHovered = false

    private var displayActors: [Account] {
        let actors = item.actors.isEmpty ? [item.actor] : item.actors
        var seen: Set<String> = []
        let unique = actors.filter { account in
            let key = account.id.isEmpty ? account.handle.lowercased() : account.id
            guard !key.isEmpty else { return true }
            return seen.insert(key).inserted
        }
        return Array(unique.prefix(10))
    }

    private var hasMultipleActors: Bool { displayActors.count > 1 }

    private var actorAvatarRow: some View {
        HStack(spacing: 6) {
            ForEach(Array(displayActors.enumerated()), id: \.offset) { _, actor in
                actorAvatarButton(actor, size: 28)
            }
        }
    }

    private func actorAvatarButton(_ account: Account, size: CGFloat) -> some View {
        Button {
            model.openProfile(account)
        } label: {
            AvatarView(account: account, size: size)
        }
        .buttonStyle(.plain)
        .help("@\(account.handle)")
        .contextMenu {
            ShinigamiEyesMarkMenuItems(handle: account.handle, displayName: account.name)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle()
                        .fill(item.type.color.opacity(0.12))
                        .frame(width: 32, height: 32)
                    Image(systemName: item.type.icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(item.type.color)
                }
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 6) {
                    if hasMultipleActors {
                        actorAvatarRow
                    }

                    HStack(alignment: .top, spacing: 10) {
                        if !hasMultipleActors, let actor = displayActors.first {
                            actorAvatarButton(actor, size: 34)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            notificationDisplayText
                                .font(Theme.inter(14))
                                .foregroundColor(Theme.textPrimary)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .contextMenu {
                                    if let actor = displayActors.first {
                                        ShinigamiEyesMarkMenuItems(handle: actor.handle, displayName: actor.name)
                                    }
                                }

                            Text(shortRelativeTime(from: item.date))
                                .font(Theme.inter(12))
                                .foregroundColor(Theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if !item.isRead {
                            Circle()
                                .fill(Theme.accent)
                                .frame(width: 7, height: 7)
                                .padding(.top, 6)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
            .onTapGesture(perform: action)

            if !item.hidesSkeetContent, let bodyText = displayedBodyText {
                HStack(alignment: .top, spacing: 10) {
                    Color.clear.frame(width: 44)

                    VStack(alignment: .leading, spacing: 4) {
                        SkeetBodyText(
                            text: bodyText,
                            font: Theme.inter(13),
                            color: Theme.textPrimary,
                            lineSpacing: 2,
                            lineLimit: 3,
                            linkFacets: displayedBodyLinkFacets
                        )

                        if let quoted = displayedContext {
                            let contextLabel = item.type == .reply && item.replyContext != nil
                                ? "Replying to"
                                : "Quoting"
                            let prefix = "\(contextLabel) @\(quoted.authorHandle): "
                            let offset = prefix.utf8.count
                            SkeetBodyText(
                                text: prefix + quoted.displayText,
                                font: Theme.inter(12),
                                color: Theme.textSecondary,
                                lineSpacing: 2,
                                lineLimit: 2,
                                linkFacets: quoted.linkFacets.map {
                                    SkeetLinkFacet(
                                        start: $0.start + offset,
                                        end: $0.end + offset,
                                        url: $0.url
                                    )
                                }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let media = thumbnailMedia {
                        NotificationThumbnail(
                            media: media,
                            isSensitive: (subjectSkeet?.isSensitive ?? false) || media.isSensitive
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, actionSkeet == nil ? 12 : 4)
                .contentShape(Rectangle())
                .onTapGesture(perform: action)
            }

            if let skeet = actionSkeet {
                HStack(spacing: 10) {
                    Color.clear.frame(width: 44, height: 1)
                    SkeetActionRow(skeet: skeet)
                        .frame(maxWidth: 420, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        .background(item.isRead ? Color.clear : Theme.accent.opacity(0.04))
        .rowHoverBackground(isHovered, opacity: 0.02)
        .onHover { isHovered = $0 }
    }

    /// Replies, mentions and quotes are posts by someone else that can be
    /// answered, liked or reskeeted straight from the list.
    private var actionSkeet: Skeet? {
        guard [.reply, .mention, .quote].contains(item.type),
              !item.hidesSkeetContent,
              let skeet = subjectSkeet,
              skeet.author.handle != "blocked",
              !skeet.isBlocked,
              // Mention rows also cover verification notices, which have no post.
              skeet.id.hasPrefix("at://") else {
            return nil
        }
        return skeet
    }

    @ViewBuilder
    private var notificationDisplayText: some View {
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

    private var displayedBodyText: String? {
        if item.type == .reply, let replyText = item.replyText,
           !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return replyText
        }
        return subjectSkeet?.displayText
    }

    private var displayedBodyLinkFacets: [SkeetLinkFacet] {
        if item.type == .reply, let replyText = item.replyText,
           !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return []
        }
        return subjectSkeet?.linkFacets ?? []
    }

    private var displayedContext: QuotedSkeet? {
        if item.type == .reply {
            return item.replyContext ?? subjectSkeet?.quotedSkeet
        }
        return subjectSkeet?.quotedSkeet
    }

    private var thumbnailMedia: Media? {
        guard !item.hidesSkeetContent else { return nil }
        if item.type == .reply {
            return item.replyContext?.media.first ?? subjectSkeet?.media.first
        }
        return subjectSkeet?.media.first ?? subjectSkeet?.quotedSkeet?.media.first
    }
}

private struct NotificationThumbnail: View {
    let media: Media
    let isSensitive: Bool
    @State private var isRevealed = false

    private var needsWarning: Bool { isSensitive || media.isSensitive }

    var body: some View {
        ZStack {
            if let url = media.url, !needsWarning || isRevealed {
                CachedAsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                    default:
                        placeholder
                    }
                }
            } else {
                placeholder
            }

            if needsWarning && !isRevealed {
                Image(systemName: "eye.slash.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .contentShape(Rectangle())
                    .onTapGesture { isRevealed = true }
            } else if media.isPlayable {
                Image(systemName: "play.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white)
                    .shadow(radius: 2)
            }
        }
        .frame(width: 44, height: 44)
        .background(media.color.opacity(0.22))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onChange(of: media) { isRevealed = false }
    }

    private var placeholder: some View {
        ZStack {
            media.color.opacity(0.5)
            Image(systemName: media.symbolName)
                .font(.system(size: 18, weight: .regular))
                .foregroundColor(.white.opacity(0.9))
        }
    }
}
