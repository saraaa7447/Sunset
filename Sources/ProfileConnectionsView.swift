import AppKit
import SwiftUI

/// Followers, Following, and public list or block connections for a Bluesky
/// profile. The selection's tab drives the window title and prefetch.
struct ProfileConnectionsView: View {
    let selection: ProfileConnectionsSelection

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @State private var localBlockedBy: [SkeetArchiveStore.ArchivedRelationship] = []

    private var currentAccount: Account {
        store.profileAccount(for: selection.account.handle) ?? selection.account
    }

    private var selectedTab: ProfileConnectionsTab {
        let raw = model.selectedProfileConnections?.tab ?? selection.tab
        let visible = ProfileConnectionsTab.visibleTabs(isOwnAccount: isOwnAccount)
        return visible.contains(raw) ? raw : (visible.first ?? .following)
    }

    private var feed: String {
        LiveDataController.profileConnectionsFeed(
            accountID: selection.account.id,
            tab: selectedTab
        )
    }

    private var users: [Account] {
        live.usersForConnections(
            accountID: selection.account.id,
            tab: selectedTab
        )
    }

    private var entries: [ProfileConnectionEntry] {
        live.entriesForConnections(
            accountID: selection.account.id,
            tab: selectedTab
        )
    }

    private var info: ProfileConnectionResultInfo? {
        live.infoForConnections(accountID: selection.account.id, tab: selectedTab)
    }

    private var feedError: String? {
        live.errorForConnections(accountID: selection.account.id, tab: selectedTab)
    }

    private var isLoading: Bool {
        live.isLoadingConnections(
            accountID: selection.account.id,
            tab: selectedTab
        )
    }

    private var hasItems: Bool {
        if selectedTab == .unfollowers { return !live.unfollowerRecords.isEmpty }
        return selectedTab.isAccountList ? !users.isEmpty : !entries.isEmpty
    }

    private var isOwnAccount: Bool {
        currentAccount.id == store.currentAccount.id && currentAccount.id.hasPrefix("did:")
    }

    /// Local block observations only apply to the signed-in account's own
    /// Blocked by tab. Every other selection shows the public view.
    private var showsLocalBlockedBy: Bool {
        selectedTab == .blockedBy
            && !localBlockedBy.isEmpty
            && selection.account.id == store.currentAccount.id
            && selection.account.id.hasPrefix("did:")
    }

    var body: some View {
        VStack(spacing: 0) {
            BackButtonRow { model.goBack() }

            tabSwitcher

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            content
        }
        .background(Theme.contentBackground)
        .task(id: "\(selection.account.id)|\(selectedTab.rawValue)") {
            // Unfollowers only applies to the signed-in account. Fall back to
            // Followers for someone else's profile.
            if selectedTab == .unfollowers && !isOwnAccount {
                switchTab(to: .followers)
                return
            }
            if hasItems {
                if live.shouldRefresh(feed: feed) {
                    await loadSelectedTab()
                }
            } else {
                await loadSelectedTab()
            }
        }
        .task(id: "\(selectedTab.rawValue)-\(selection.account.id)") {
            let ownerID = selection.account.id
            guard selectedTab == .blockedBy,
                  ownerID == store.currentAccount.id,
                  ownerID.hasPrefix("did:") else {
                localBlockedBy = []
                return
            }
            let records = await SkeetArchiveStore.shared.relationships(
                ownerID: ownerID,
                type: "blocked_by"
            )
            guard selectedTab == .blockedBy,
                  selection.account.id == ownerID,
                  ownerID == store.currentAccount.id else { return }
            localBlockedBy = records
        }
    }

    private var tabSwitcher: some View {
        HStack(spacing: 0) {
            ForEach(ProfileConnectionsTab.visibleTabs(isOwnAccount: isOwnAccount)) { tab in
                Button {
                    switchTab(to: tab)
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
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)

                        Rectangle()
                            .fill(selectedTab == tab ? Theme.accent : .clear)
                            .frame(height: 3)
                            .clipShape(Capsule())
                            .padding(.horizontal, 24)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 2)
        .background(alignment: .bottom) {
            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private var content: some View {
        if selectedTab == .unfollowers {
            unfollowersContent
        } else if selectedTab.isAccountList {
            accountContent
        } else if showsLocalBlockedBy {
            blockedByWithLocalContent
        } else {
            publicContent
        }
    }

    @ViewBuilder
    private var unfollowersContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                sourceBanner

                unfollowerActions

                if live.unfollowerRecords.isEmpty {
                    emptyView(
                        icon: selectedTab.emptyIcon,
                        title: selectedTab.emptyTitle,
                        message: live.unfollowerError ?? selectedTab.sourceNote
                    )
                } else {
                    ForEach(live.unfollowerRecords, id: \.targetID) { record in
                        unfollowerRow(record)
                        Rectangle()
                            .fill(Theme.chromeSeparator)
                            .frame(height: 1)
                            .padding(.leading, 72)
                    }
                }
            }
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder
    private var unfollowerActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    Task {
                        let accounts = live.usersForConnections(
                            accountID: currentAccount.id,
                            tab: .followers
                        )
                        await live.refreshUnfollowers(
                            account: currentAccount,
                            knownAccounts: accounts
                        )
                    }
                } label: {
                    if live.isRefreshingUnfollowers {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(live.followerSnapshotInfo.hasBaseline
                             ? "Refresh Snapshot"
                             : "Create Baseline")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(live.isRefreshingUnfollowers || !live.isConnected)
            }

            if let error = live.unfollowerError, !error.isEmpty {
                Text(error)
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let updated = live.followerSnapshotInfo.lastUpdatedAt {
                Text(snapshotLabel(updated))
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)

        Rectangle()
            .fill(Theme.chromeSeparator)
            .frame(height: 1)
    }

    private func unfollowerRow(_ record: SkeetArchiveStore.ArchivedRelationship) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if let account = record.target {
                AvatarView(account: account, size: 40, enablePeek: false)
            } else {
                Image(systemName: "person.badge.minus")
                    .font(.system(size: 20))
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: 40, height: 40)
                    .background(Theme.chromeSeparator.opacity(0.35))
                    .clipShape(Circle())
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(record.target?.name ?? "Unknown account")
                    .font(Theme.inter(14, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                Text(record.target?.handle.isEmpty == false ? "@\(record.target!.handle)" : record.targetID)
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
                if let label = unfollowerDateLabel(record) {
                    Text(label)
                        .font(Theme.inter(11))
                        .foregroundColor(Theme.textSecondary)
                }
                Text("Recorded on this Mac")
                    .font(Theme.inter(10))
                    .foregroundColor(Theme.textSecondary.opacity(0.8))
            }

            Spacer(minLength: 4)

            Button {
                SkeetArchiveStore.shared.clearUnfollower(
                    ownerID: currentAccount.id,
                    targetID: record.targetID
                )
                Task { await live.reloadUnfollowers(ownerID: currentAccount.id) }
            } label: {
                Image(systemName: "xmark.circle")
                    .foregroundColor(Theme.textSecondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss local observation")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            guard let account = record.target else { return }
            model.openProfile(account)
        }
        .contextMenu {
            if let account = record.target {
                Button("View Profile") { model.openProfile(account) }
            }
            Button("Copy DID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.targetID, forType: .string)
            }
        }
    }

    @ViewBuilder
    private var accountContent: some View {
        if users.isEmpty && isLoading {
            loadingView(selectedTab.loadingText)
        } else if users.isEmpty {
            emptyView(
                icon: selectedTab.emptyIcon,
                title: selectedTab.emptyTitle,
                message: feedError
            )
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(users) { user in
                        AccountRow(account: user)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                model.openProfile(user)
                            }

                        Rectangle()
                            .fill(Theme.chromeSeparator)
                            .frame(height: 1)
                            .padding(.leading, 72)
                    }

                    if live.canLoadMore(feed: feed) {
                        LoadMoreRow(isLoading: live.isLoadingMore(feed: feed)) {
                            await live.loadMoreProfileConnections(
                                account: currentAccount,
                                tab: selectedTab
                            )
                        }
                    }
                }
                .padding(.bottom, 24)
            }
        }
    }

    private var publicContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                publicContentRows
            }
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder
    private var publicContentRows: some View {
        if entries.isEmpty && isLoading {
            loadingView(selectedTab.loadingText)
        } else if entries.isEmpty {
            emptyView(
                icon: selectedTab.emptyIcon,
                title: selectedTab.emptyTitle,
                message: feedError ?? info?.errorMessage ?? selectedTab.sourceNote,
                forceRetry: true
            )
        } else {
            sourceBanner

            ForEach(entries) { entry in
                publicRow(entry)

                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)
                    .padding(.leading, 72)
            }

            if live.canLoadMore(feed: feed) {
                LoadMoreRow(isLoading: live.isLoadingMore(feed: feed)) {
                    await live.loadMoreProfileConnections(
                        account: currentAccount,
                        tab: selectedTab
                    )
                }
            }
        }
    }

    /// Signed-in account only. Local observations come first, then the public
    /// index below with its own heading.
    private var blockedByWithLocalContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                localBlockedBySection

                SectionHeading(title: "Public index")
                publicContentRows
            }
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder
    private var localBlockedBySection: some View {
        SectionHeading(title: "Recorded on this Mac")
        Text("Private observations from account details. Never shared.")
            .font(Theme.inter(11))
            .foregroundColor(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.bottom, 10)

        ForEach(localBlockedBy, id: \.targetID) { relationship in
            if let account = relationship.target {
                AccountRow(account: account)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        model.openProfile(account)
                    }
            } else {
                Text(relationship.targetID)
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)
                .padding(.leading, 72)
        }

        Rectangle()
            .fill(Theme.chromeSeparator)
            .frame(height: 1)
    }

    @ViewBuilder
    private var sourceBanner: some View {
        if let info,
           info.partial || (!info.available && !(info.errorMessage ?? "").isEmpty) {
            VStack(alignment: .leading, spacing: 4) {
                if info.available {
                    Text("Some records may be missing.")
                        .font(Theme.inter(12, weight: .semibold))
                        .foregroundColor(Theme.textPrimary)
                }
                Text(info.errorMessage ?? selectedTab.sourceNote)
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(Theme.chromeSeparator.opacity(0.25))

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)
        } else if !selectedTab.sourceNote.isEmpty {
            Text(selectedTab.sourceNote)
                .font(Theme.inter(11))
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)
        }
    }

    private func loadingView(_ text: String) -> some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(Theme.inter(13))
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 40)
    }

    private func emptyView(
        icon: String,
        title: String,
        message: String?,
        forceRetry: Bool = false
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 28))
                .foregroundColor(Theme.textSecondary.opacity(0.6))
            Text(title)
                .font(Theme.inter(15, weight: .semibold))
                .foregroundColor(Theme.textPrimary)
            if let message, !message.isEmpty {
                Text(message)
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            Button("Try again") {
                Task { await loadSelectedTab(force: forceRetry) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 48)
    }

    private func publicRow(_ entry: ProfileConnectionEntry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if let account = entry.account {
                    AvatarView(account: account, size: 40)
                } else {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 22))
                        .foregroundColor(Theme.textSecondary)
                        .frame(width: 40, height: 40)
                        .background(Theme.chromeSeparator.opacity(0.35))
                        .clipShape(Circle())
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.title)
                        .font(Theme.inter(14, weight: .semibold))
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(2)
                    typeBadge(for: entry)
                }

                Text(metadataText(for: entry))
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(2)

                if !entry.listDescription.isEmpty {
                    Text(entry.listDescription)
                        .font(Theme.inter(11))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(2)
                }
                if entry.kind != .list, let dateLabel = recordDateLabel(entry) {
                    Text(dateLabel)
                        .font(Theme.inter(11))
                        .foregroundColor(Theme.textSecondary)
                }
                if !entry.status.isEmpty {
                    Text(entry.status.replacingOccurrences(of: "_", with: " ").capitalized)
                        .font(Theme.inter(11, weight: .semibold))
                        .foregroundColor(Theme.textSecondary)
                }
            }

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            guard let account = entry.account else { return }
            model.openProfile(account)
        }
        .contextMenu {
            if let link = entry.listLink {
                Button("Copy List Link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link.absoluteString, forType: .string)
                }
            }
            if let account = entry.account {
                Button("View Profile") {
                    model.openProfile(account)
                }
            }
        }
    }

    @ViewBuilder
    private func typeBadge(for entry: ProfileConnectionEntry) -> some View {
        if entry.kind == .list {
            Text(entry.listTypeLabel)
                .font(Theme.inter(10, weight: .semibold))
                .foregroundColor(entry.isModerationList ? Color.red : Theme.accentForeground)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(entry.isModerationList ? Color.red.opacity(0.16) : Theme.accent)
                )
                .fixedSize()
        }
    }

    private func metadataText(for entry: ProfileConnectionEntry) -> String {
        guard entry.kind == .list else { return entry.subtitle }
        var parts: [String] = []
        if !entry.listOwnerHandle.isEmpty {
            parts.append(entry.listOwnerHandle)
        }
        if let date = recordDateLabel(entry) {
            parts.append(date)
        }
        return parts.joined(separator: " · ")
    }

    private func recordDateLabel(_ entry: ProfileConnectionEntry) -> String? {
        guard let date = entry.date else {
            return entry.recordTime.isEmpty ? nil : entry.recordTime
        }
        return AppFormatters.joinedDate.string(from: date)
    }

    private func snapshotLabel(_ date: Date) -> String {
        "Snapshot \(AppFormatters.compactDateTime.string(from: date)) · \(live.followerSnapshotInfo.entryCount) DIDs · \(live.followerSnapshotInfo.pageCount) pages"
    }

    private func unfollowerDateLabel(_ record: SkeetArchiveStore.ArchivedRelationship) -> String? {
        guard let removed = record.removedAt else { return nil }
        return "Not in snapshot since \(AppFormatters.joinedDate.string(from: removed))"
    }

    private func loadSelectedTab(force: Bool = false) async {
        if selectedTab == .unfollowers {
            await live.reloadUnfollowers(ownerID: currentAccount.id)
            return
        }
        await live.loadProfileConnections(account: currentAccount, tab: selectedTab, force: force)
    }

    private func switchTab(to tab: ProfileConnectionsTab) {
        guard tab != selectedTab else { return }
        if var selection = model.selectedProfileConnections {
            selection.tab = tab
            selection.account = currentAccount
            model.selectedProfileConnections = selection
        }

        let targetFeed = LiveDataController.profileConnectionsFeed(
            accountID: currentAccount.id,
            tab: tab
        )
        let targetHasItems: Bool
        if tab == .unfollowers {
            targetHasItems = !live.unfollowerRecords.isEmpty
        } else {
            targetHasItems = tab.isAccountList
                ? !live.usersForConnections(accountID: currentAccount.id, tab: tab).isEmpty
                : !live.entriesForConnections(accountID: currentAccount.id, tab: tab).isEmpty
        }
        if !targetHasItems || live.pagination[targetFeed] == nil {
            Task {
                if tab == .unfollowers {
                    await live.reloadUnfollowers(ownerID: currentAccount.id)
                } else {
                    await live.loadProfileConnections(account: currentAccount, tab: tab)
                }
            }
        }
    }
}
