import AppKit
import SwiftUI

struct BlockedSkeetIDsKey: EnvironmentKey {
    static let defaultValue: Set<String> = []
}

extension EnvironmentValues {
    var blockedSkeetIDs: Set<String> {
        get { self[BlockedSkeetIDsKey.self] }
        set { self[BlockedSkeetIDsKey.self] = newValue }
    }
}

struct SkeetRowView: View {
    let skeet: Skeet
    /// Replies with an embedded parent render as a connected thread.
    var showsReplyContext: Bool = true
    var showsActions: Bool = true
    var allowsManagement: Bool = true

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var windows: WindowCoordinator
    @EnvironmentObject private var live: LiveDataController
    @Environment(\.blockedSkeetIDs) private var blockedSkeetIDs
    @State private var isHovered = false
    @State private var showTranslation = false
    @State private var contentWidth: CGFloat = 0
    @AppStorage(DefaultsKey.moderationMode) private var moderationMode = "server"

    @ViewBuilder
    var body: some View {
        if showsReplyContext, let parent = skeet.replyContext {
            ReplyThreadRow(parent: parent, reply: skeet)
        } else {
            normalRow
        }
    }

    private var skeetReference: String {
        skeet.statusID.isEmpty ? skeet.id : skeet.statusID
    }

    private var currentAuthor: Account {
        store.profileAccount(for: skeet.author.handle) ?? skeet.author
    }

    private var authorIsLocallyMuted: Bool {
        MuteFilterStore.shared.isMuted(currentAuthor)
    }

    private var authorIsServerMuted: Bool {
        ServerModerationStore.shared.isMuted(currentAuthor)
    }

    private var authorMutedInSelectedMode: Bool {
        moderationMode == "server" ? authorIsServerMuted : authorIsLocallyMuted
    }

    private func openSkeetActivity() {
        windows.openSkeetActivity(skeetID: skeetReference)
    }

    private func toggleAccountMute() {
        if moderationMode == "server" {
            Task {
                await live.setServerMute(
                    currentAuthor,
                    muted: !authorIsServerMuted,
                    model: model
                )
            }
            return
        }

        if authorIsLocallyMuted {
            if let filter = MuteFilterStore.shared.filters.first(where: {
                $0.kind == .account &&
                $0.value.caseInsensitiveCompare(currentAuthor.handle) == .orderedSame
            }) {
                MuteFilterStore.shared.remove(filter)
                model.showToast("Unmuted @\(currentAuthor.handle)")
            }
        } else {
            MuteFilterStore.shared.add(kind: .account, value: currentAuthor.handle)
            model.showToast("Muted @\(currentAuthor.handle)")
        }
    }

    private func toggleAccountBlock() {
        if ServerModerationStore.shared.isBlocked(currentAuthor) {
            Task { await live.unblockUser(currentAuthor, model: model) }
        } else {
            Task { await live.blockUser(currentAuthor, model: model) }
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Text(skeet.author.name)
                .font(Theme.inter(15, weight: .bold))
                .shinigamiEyesNameColor(for: skeet.author.handle)
                .shinigamiEyesMarkContextMenu(for: skeet.author)
                .lineLimit(1)

            if skeet.author.isVerified {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.accent)
            }

            Text("@\(skeet.author.handle)")
                .font(Theme.inter(14))
                .foregroundColor(Theme.textSecondary)
                .lineLimit(1)

            if skeet.author.handle != "blocked" {
                Text("· \(shortRelativeTime(from: skeet.date))")
                    .font(Theme.inter(14))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize()
            }

            if skeet.deletedAt != nil {
                Text("Deleted")
                    .font(Theme.inter(11, weight: .semibold))
                    .foregroundColor(.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.red.opacity(0.12))
                    .clipShape(Capsule())
            }

            if blockedSkeetIDs.contains(skeet.id) {
                Text("Blocked")
                    .font(Theme.inter(11, weight: .semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.12))
                    .clipShape(Capsule())
            }

            Spacer(minLength: 0)

            if allowsManagement {
                SkeetMoreMenu(
                    skeet: skeet,
                    showTranslation: $showTranslation
                )
            }
        }
    }

    private var normalRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                model.openProfile(skeet.author)
            } label: {
                AvatarView(account: skeet.author, size: 46)
            }
            .buttonStyle(.plain)
            .help("View @\(skeet.author.handle)")

            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 6) {
                    header

                    SkeetBodyText(
                        text: skeet.displayText,
                        font: Theme.inter(15),
                        color: Theme.textPrimary,
                        lineSpacing: 2,
                        linkFacets: skeet.linkFacets
                    )

                    if showTranslation && !skeet.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        SkeetTranslationView(
                            skeetID: skeet.statusID,
                            text: skeet.displayText,
                            sourceLanguageCode: skeet.languageCode,
                            fontSize: 15,
                            lineSpacing: 2,
                            onHide: { showTranslation = false }
                        )
                    }

                    if skeet.poll != nil {
                        SkeetPollView(skeet: skeet)
                    }

                    if !skeet.media.isEmpty {
                        MediaCarouselView(
                            media: skeet.media,
                            skeet: skeet,
                            availableWidth: contentWidth
                        )
                    }

                    if let quoted = skeet.quotedSkeet {
                        QuotedSkeetView(quoted: quoted) {
                            model.openQuotedSkeet(
                                quoted,
                                cached: quoted.statusID.flatMap { store.skeet(withID: $0) },
                                account: store.profileAccount(for: quoted.authorHandle)
                            )
                        }
                    }

                    if let note = skeet.communityNote {
                        CommunityNoteView(note: note)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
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
            .contextMenu {
                Button(showTranslation ? "Hide Translation" : "Translate Skeet") {
                    showTranslation.toggle()
                }
                .disabled(skeet.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("Skeet activity") {
                    openSkeetActivity()
                }

                if allowsManagement && store.canDelete(skeet) {
                    Divider()
                    Button("Delete Skeet", role: .destructive) {
                        SkeetManagement.confirmDelete(
                            skeet,
                            live: live,
                            model: model
                        )
                    }
                }

                if allowsManagement && skeet.author.id != store.currentAccount.id {
                    Divider()

                    let currentAuthor = store.profileAccount(for: skeet.author.handle) ?? skeet.author
                    let isMuted = authorMutedInSelectedMode

                    Button(currentAuthor.isFollowing ? "Unfollow @\(skeet.author.handle)" : "Follow @\(skeet.author.handle)") {
                        Task { await live.toggleFollow(currentAuthor, model: model) }
                    }

                    Button("Add/remove from Lists") {
                        windows.openAddToList(account: currentAuthor)
                    }

                    Button(isMuted ? "Unmute @\(skeet.author.handle)" : "Mute @\(skeet.author.handle)") {
                        toggleAccountMute()
                    }

                    Button(
                        ServerModerationStore.shared.isBlocked(currentAuthor)
                            ? "Unblock @\(skeet.author.handle)"
                            : "Block @\(skeet.author.handle)",
                        role: ServerModerationStore.shared.isBlocked(currentAuthor)
                            ? nil : .destructive
                    ) {
                        toggleAccountBlock()
                    }

                    let hashtags = MuteFilterStore.hashtags(in: skeet.displayText)
                    if !hashtags.isEmpty {
                        Menu("Mute Hashtag") {
                            ForEach(hashtags, id: \.self) { hashtag in
                                Button("#\(hashtag)") {
                                    MuteFilterStore.shared.add(
                                        kind: .hashtag,
                                        value: hashtag
                                    )
                                    model.showToast("Muted #\(hashtag)")
                                }
                            }
                        }
                    }

                    if let domain = MuteFilterStore.firstDomain(
                        in: skeet.displayText,
                        linkURL: skeet.linkURL
                    ) {
                        Button("Mute \(domain)") {
                            MuteFilterStore.shared.add(
                                kind: .domain,
                                value: domain
                            )
                            model.showToast("Muted \(domain)")
                        }
                    }
                }
            }

            if showsActions, skeet.author.handle != "blocked" {
                SkeetActionRow(skeet: skeet)
                    .padding(.top, 2)
                    .contentShape(Rectangle())
                    .onTapGesture { }
            }
            }

        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .rowHoverBackground(isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            model.openSkeet(skeet)
        }
        .onHover { isHovered = $0 }

    }
}

private struct ReplyParentHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Renders a reply with its parent as a small thread. The parent looks like a
/// normal skeet row and a connector runs from its avatar to the reply avatar.
private struct ReplyThreadRow: View {
    let parent: QuotedSkeet
    let reply: Skeet

    @EnvironmentObject private var store: AppStore
    @State private var parentHeight: CGFloat = 0

    private var parentSkeet: Skeet? {
        guard let id = parent.statusID, !id.isEmpty else {
            return parent.placeholderSkeet(account: nil)
        }
        return store.skeet(withID: id)
            ?? parent.placeholderSkeet(
                account: store.profileAccount(for: parent.authorHandle)
            )
    }

    private var replyWithoutContext: Skeet {
        var copy = reply
        copy.replyContext = nil
        return copy
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                if let parentSkeet {
                    SkeetRowView(
                        skeet: parentSkeet,
                        showsReplyContext: false
                    )
                    .background(
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: ReplyParentHeightPreferenceKey.self,
                                value: geometry.size.height
                            )
                        }
                    )
                }

                SkeetRowView(
                    skeet: replyWithoutContext,
                    showsReplyContext: false
                )
            }

            // Rows pad by 16 and use a 46pt avatar, so this sits in the avatar
            // gutter from the parent's avatar bottom to the reply avatar top.
            if parentHeight > 46 {
                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(width: 2, height: parentHeight - 46)
                    .offset(x: 38, y: 58)
                    .allowsHitTesting(false)
            }
        }
        .onPreferenceChange(ReplyParentHeightPreferenceKey.self) { height in
            parentHeight = height
        }
    }
}

struct SkeetActionRow: View {
    let skeet: Skeet

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var windows: WindowCoordinator

    var body: some View {
        HStack(spacing: 0) {
            SkeetActionButton(
                symbol: "bubble.left",
                count: skeet.replyCount,
                color: Theme.textSecondary,
                isEnabled: !skeet.replyDisabled,
                help: skeet.replyDisabled ? "You can’t reply to this skeet" : nil
            ) {
                windows.openCompose(replyTo: skeet)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SkeetActionButton(
                symbol: "arrow.2.squarepath",
                count: skeet.reskeetCount,
                color: skeet.isReskeeted ? Theme.reskeetColor : Theme.textSecondary
            ) {
                store.toggleReskeet(skeet)
                if live.isConnected {
                    Task { await live.toggleReskeet(skeet, model: model) }
                }
            }
            .contextMenu {
                Button(skeet.isReskeeted ? "Undo Reskeet" : "Reskeet") {
                    store.toggleReskeet(skeet)
                    if live.isConnected {
                        Task { await live.toggleReskeet(skeet, model: model) }
                    }
                }
                Button("Quote Skeet") {
                    windows.openCompose(quote: skeet)
                }
                Button("View Quotes") {
                    Task { await live.showSkeetUsers(skeet, kind: .quotes) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SkeetActionButton(
                symbol: skeet.isLiked ? "heart.fill" : "heart",
                count: skeet.likeCount,
                color: skeet.isLiked ? Theme.likeColor : Theme.textSecondary
            ) {
                let liked = !skeet.isLiked
                store.setLike(
                    skeetID: skeet.id,
                    isLiked: liked,
                    likeCount: max(
                        0,
                        skeet.likeCount + (liked ? 1 : -1)
                    )
                )
                if live.isConnected {
                    Task {
                        await live.setLike(skeet, liked: liked, model: model)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SkeetActionButton(
                symbol: skeet.isBookmarked ? "bookmark.fill" : "bookmark",
                count: skeet.bookmarkCount,
                color: skeet.isBookmarked ? Theme.bookmarkColor : Theme.textSecondary
            ) {
                let resolved = store.skeet(withID: skeet.id)
                DebugLog.write("bookmark tap id=\(skeet.id) statusID=\(skeet.statusID) canonical=\(AppStore.canonicalSkeetID(skeet.id)) isBookmarked=\(skeet.isBookmarked) resolvedMatch=\(resolved?.id ?? "nil") resolvedBookmarked=\(resolved?.isBookmarked.description ?? "nil")")
                store.toggleBookmark(skeet)
                let after = store.skeet(withID: skeet.id)
                DebugLog.write("bookmark after mutate resolved=\(after?.id ?? "nil") bookmarked=\(after?.isBookmarked.description ?? "nil")")
                if live.isConnected {
                    Task { await live.toggleBookmark(skeet, model: model) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SkeetShareMenu(skeet: skeet)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@MainActor
enum SkeetManagement {
    static func confirmDelete(
        _ skeet: Skeet,
        live: LiveDataController,
        model: AppModel
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete Skeet?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor in
            _ = await live.deleteSkeet(skeet)
        }
    }
}

private struct SkeetShareMenu: View {
    let skeet: Skeet

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var windows: WindowCoordinator
    @ObservedObject private var savedFolders = SavedFolderStore.shared
    @State private var isHovered = false

    var body: some View {
        Menu {
            if !savedFolders.folders.isEmpty {
                Menu("Add to Saved Folder") {
                    ForEach(savedFolders.folders) { folder in
                        Button(folder.name) {
                            savedFolders.addSkeet(skeet.id, to: folder.id)
                            model.showToast("Added to \(folder.name)")
                        }
                    }
                }
                Divider()
            }

            Button {
                SkeetShare.copyLink(
                    for: skeet,
                    domain: model.skeetLinkDomain
                )
                model.showToast("Link copied")
            } label: {
                Label("Copy Link", systemImage: "link")
            }

            Button {
                windows.openDirectMessage(
                    prefilledText: SkeetLinkSettings.link(
                        for: skeet,
                        domain: SkeetLinkSettings.defaultDomain
                    )
                )
            } label: {
                Label("Send to DM", systemImage: "paperplane")
            }

            Button {
                Task { @MainActor in
                    await SkeetShare.copyScreenshot(for: skeet, model: model)
                }
            } label: {
                Label("Copy Skeet as Screenshot", systemImage: "photo")
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 17, weight: .regular))
                .foregroundColor(Theme.textSecondary)
                .padding(.vertical, 4)
                .padding(.horizontal, 2)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .opacity(isHovered ? 0.72 : 1)
        .onHover { isHovered = $0 }
        .help("Share")
        .accessibilityLabel("Share")
    }
}

struct SkeetMoreMenu: View {
    let skeet: Skeet
    @Binding var showTranslation: Bool

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var windows: WindowCoordinator
    @EnvironmentObject private var live: LiveDataController
    @AppStorage(DefaultsKey.moderationMode) private var moderationMode = "server"

    private var skeetReference: String {
        skeet.statusID.isEmpty ? skeet.id : skeet.statusID
    }

    private var currentAuthor: Account {
        store.profileAccount(for: skeet.author.handle) ?? skeet.author
    }

    private var authorIsLocallyMuted: Bool {
        MuteFilterStore.shared.isMuted(currentAuthor)
    }

    private var authorIsServerMuted: Bool {
        ServerModerationStore.shared.isMuted(currentAuthor)
    }

    private var authorMutedInSelectedMode: Bool {
        moderationMode == "server" ? authorIsServerMuted : authorIsLocallyMuted
    }

    var body: some View {
        Menu {
            Button {
                windows.openSkeetActivity(skeetID: skeetReference)
            } label: {
                Label("Skeet activity", systemImage: "chart.bar")
            }

            Divider()

            Button {
                showTranslation.toggle()
            } label: {
                Label(
                    showTranslation ? "Hide Translation" : "Translate",
                    systemImage: "character.bubble"
                )
            }
            .disabled(skeet.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(skeet.displayText, forType: .string)
                model.showToast("Post text copied")
            } label: {
                Label("Copy post text", systemImage: "doc.on.doc")
            }
            .disabled(skeet.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button {
                if MuteFilterStore.shared.add(kind: .thread, value: skeetReference) {
                    model.showToast("Thread muted")
                }
            } label: {
                Label("Mute thread", systemImage: "bell.slash")
            }

            Button {
                model.openSettingsAction?()
            } label: {
                Label("Mute words & tags", systemImage: "text.badge.xmark")
            }

            Button {
                hidePostForMe()
            } label: {
                Label("Hide post for me", systemImage: "eye.slash")
            }

            if skeet.author.id != store.currentAccount.id {
                Divider()

                Button {
                    toggleAccountMute()
                } label: {
                    Label(
                        authorMutedInSelectedMode
                            ? "Unmute @\(skeet.author.handle)"
                            : "Mute @\(skeet.author.handle)",
                        systemImage: "person.crop.circle.badge.minus"
                    )
                }

                Button {
                    toggleAccountBlock()
                } label: {
                    Label(
                        ServerModerationStore.shared.isBlocked(currentAuthor)
                            ? "Unblock @\(skeet.author.handle)"
                            : "Block @\(skeet.author.handle)",
                        systemImage: "hand.raised"
                    )
                }

                Button {
                    reportPostOnBluesky()
                } label: {
                    Label("Report post on Bluesky", systemImage: "flag")
                }
            }

            if store.canDelete(skeet) {
                Divider()

                Button {
                    Task {
                        guard !skeetReference.isEmpty else {
                            model.showToast("Can’t pin this Skeet yet")
                            return
                        }
                        await live.setPinnedPost(uri: skeetReference, model: model)
                    }
                } label: {
                    Label("Pin to your profile", systemImage: "pin")
                }

                Button {
                    Task { await live.setPinnedPost(uri: nil, model: model) }
                } label: {
                    Label("Unpin from your profile", systemImage: "pin.slash")
                }

                Button("Delete Skeet", role: .destructive) {
                    SkeetManagement.confirmDelete(
                        skeet,
                        live: live,
                        model: model
                    )
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }

    private func hidePostForMe() {
        if MuteFilterStore.shared.add(kind: .hiddenPost, value: skeetReference) {
            model.showToast("Post hidden for you")
        }
    }

    private func toggleAccountMute() {
        if moderationMode == "server" {
            Task {
                await live.setServerMute(
                    currentAuthor,
                    muted: !authorIsServerMuted,
                    model: model
                )
            }
            return
        }

        if authorIsLocallyMuted {
            if let filter = MuteFilterStore.shared.filters.first(where: {
                $0.kind == .account &&
                $0.value.caseInsensitiveCompare(currentAuthor.handle) == .orderedSame
            }) {
                MuteFilterStore.shared.remove(filter)
                model.showToast("Unmuted @\(currentAuthor.handle)")
            }
        } else {
            MuteFilterStore.shared.add(kind: .account, value: currentAuthor.handle)
            model.showToast("Muted @\(currentAuthor.handle)")
        }
    }

    private func toggleAccountBlock() {
        if ServerModerationStore.shared.isBlocked(currentAuthor) {
            Task { await live.unblockUser(currentAuthor, model: model) }
        } else {
            Task { await live.blockUser(currentAuthor, model: model) }
        }
    }

    private func reportPostOnBluesky() {
        let actor = skeet.author.handle.isEmpty ? skeet.author.id : skeet.author.handle
        let rkey = skeetReference.split(separator: "/").last.map(String.init) ?? skeetReference
        guard let encodedActor = actor.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let encodedRkey = rkey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://bsky.app/profile/\(encodedActor)/post/\(encodedRkey)") else {
            model.showToast("Couldn’t open Bluesky")
            return
        }
        NSWorkspace.shared.open(url)
    }
}

struct SkeetActionButton: View {
    let symbol: String
    let count: Int?
    let color: Color
    var isEnabled: Bool = true
    var help: String? = nil
    let action: () -> Void

    @State private var isHovered = false

    private var resolvedHelp: String {
        help ?? accessibilityLabel
    }

    private var accessibilityLabel: String {
        let name: String
        switch symbol {
        case "bubble.left":
            name = "Reply"
        case "arrow.2.squarepath":
            name = "Reskeet"
        case "heart", "heart.fill":
            name = "Like"
        case "bookmark", "bookmark.fill":
            name = "Save"
        case "square.and.arrow.up":
            name = "Share"
        default:
            name = symbol
        }
        let label = count.map { "\(name), \($0)" } ?? name
        return isEnabled ? label : "\(label), unavailable"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .regular))
                    .frame(width: 18, height: 18)
                if count != nil {
                    ZStack(alignment: .leading) {
                        Text("000")
                            .font(Theme.inter(12, weight: .medium))
                            .opacity(0)
                        if let count, count > 0 {
                            Text(formatCount(count))
                                .font(Theme.inter(12, weight: .medium))
                        }
                    }
                    .frame(minWidth: 18, alignment: .leading)
                }
            }
            .foregroundColor(isEnabled ? color : Theme.textSecondary.opacity(0.35))
            .padding(.vertical, 4)
            .padding(.horizontal, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(resolvedHelp)
        .accessibilityLabel(accessibilityLabel)
        .opacity(isEnabled && isHovered ? 0.72 : 1)
        .onHover { isHovered = $0 }
    }
}
