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

// Non-observing references for rows. Rows only call methods on these
// objects, but `@EnvironmentObject` subscribes to every published property,
// so each bridge request, toast, or loading flag re-rendered every visible
// row. These plain environment values carry the same objects without a
// subscription. Every host injects them next to `.environmentObject(...)`.
private struct UnobservedLiveKey: EnvironmentKey {
    static let defaultValue: LiveDataController? = nil
}

private struct UnobservedModelKey: EnvironmentKey {
    static let defaultValue: AppModel? = nil
}

private struct UnobservedWindowsKey: EnvironmentKey {
    static let defaultValue: WindowCoordinator? = nil
}

extension EnvironmentValues {
    var unobservedLive: LiveDataController? {
        get { self[UnobservedLiveKey.self] }
        set { self[UnobservedLiveKey.self] = newValue }
    }

    var unobservedModel: AppModel? {
        get { self[UnobservedModelKey.self] }
        set { self[UnobservedModelKey.self] = newValue }
    }

    var unobservedWindows: WindowCoordinator? {
        get { self[UnobservedWindowsKey.self] }
        set { self[UnobservedWindowsKey.self] = newValue }
    }
}

extension Optional {
    /// Unwraps an injected environment reference. A missing one is a wiring
    /// bug in the hosting window, so fail loudly instead of silently ignoring
    /// taps.
    func injected(_ name: String) -> Wrapped {
        guard let value = self else {
            preconditionFailure("\(name) was not injected into this window's environment")
        }
        return value
    }
}

// Explicit: without @EnvironmentObject members the view is no longer
// inferred to be main-actor isolated.
@MainActor
struct SkeetRowView: View {
    let skeet: Skeet
    /// Replies with an embedded parent render as a connected thread.
    var showsReplyContext: Bool = true
    var showsActions: Bool = true
    var allowsManagement: Bool = true

    // Not @EnvironmentObject: the row only calls methods on the model, and a
    // subscription would re-render every row on any app-state change. The
    // row re-renders when its `skeet` value changes.
    @Environment(\.unobservedModel) private var modelRef
    @Environment(\.blockedSkeetIDs) private var blockedSkeetIDs
    @State private var isHovered = false
    @State private var showTranslation = false
    @State private var contentWidth: CGFloat = 0

    private var model: AppModel { modelRef.injected("AppModel") }

    @ViewBuilder
    var body: some View {
        if showsReplyContext, let parent = skeet.replyContext {
            ReplyThreadRow(parent: parent, reply: skeet)
        } else {
            normalRow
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


                    if !skeet.media.isEmpty {
                        MediaCarouselView(
                            media: skeet.media,
                            skeet: skeet,
                            availableWidth: contentWidth
                        )
                    }

                    if let quoted = skeet.quotedSkeet {
                        QuotedSkeetView(quoted: quoted) {
                            let store = AppStore.shared
                            model.openQuotedSkeet(
                                quoted,
                                cached: quoted.statusID.flatMap { store.skeet(withID: $0) },
                                account: store.profileAccount(for: quoted.authorHandle)
                            )
                        }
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
                SkeetRowContextMenu(
                    skeet: skeet,
                    allowsManagement: allowsManagement,
                    showTranslation: $showTranslation
                )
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

/// Mute and block actions shared by the row context menu and the More menu,
/// so the two menus can't drift apart.
@MainActor
struct AuthorModerationActions {
    let author: Account
    let moderationMode: String
    let live: LiveDataController
    let model: AppModel

    var isLocallyMuted: Bool {
        MuteFilterStore.shared.isMuted(author)
    }

    var isServerMuted: Bool {
        ServerModerationStore.shared.isMuted(author)
    }

    var isMutedInSelectedMode: Bool {
        moderationMode == "server" ? isServerMuted : isLocallyMuted
    }

    var isBlocked: Bool {
        ServerModerationStore.shared.isBlocked(author)
    }

    func toggleMute() {
        if moderationMode == "server" {
            let muted = !isServerMuted
            Task { await live.setServerMute(author, muted: muted, model: model) }
            return
        }

        if isLocallyMuted {
            if let filter = MuteFilterStore.shared.filters.first(where: {
                $0.kind == .account &&
                $0.value.caseInsensitiveCompare(author.handle) == .orderedSame
            }) {
                MuteFilterStore.shared.remove(filter)
                model.showToast("Unmuted @\(author.handle)")
            }
        } else {
            MuteFilterStore.shared.add(kind: .account, value: author.handle)
            model.showToast("Muted @\(author.handle)")
        }
    }

    func toggleBlock() {
        if isBlocked {
            Task { await live.unblockUser(author, model: model) }
        } else {
            Task { await live.blockUser(author, model: model) }
        }
    }
}

/// Right-click menu for a row. It is the only part of the row that observes
/// the store (follow and delete state), so a store change rebuilds these
/// menu items instead of the whole row.
private struct SkeetRowContextMenu: View {
    let skeet: Skeet
    let allowsManagement: Bool
    @Binding var showTranslation: Bool

    @EnvironmentObject private var store: AppStore
    @Environment(\.unobservedModel) private var modelRef
    @Environment(\.unobservedLive) private var liveRef
    @Environment(\.unobservedWindows) private var windowsRef
    @AppStorage(DefaultsKey.moderationMode) private var moderationMode = "server"

    private var model: AppModel { modelRef.injected("AppModel") }
    private var live: LiveDataController { liveRef.injected("LiveDataController") }
    private var windows: WindowCoordinator { windowsRef.injected("WindowCoordinator") }

    var body: some View {
        Button(showTranslation ? "Hide Translation" : "Translate Skeet") {
            showTranslation.toggle()
        }
        .disabled(skeet.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        Button("Skeet activity") {
            windows.openSkeetActivity(
                skeetID: skeet.statusID.isEmpty ? skeet.id : skeet.statusID
            )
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
            let moderation = AuthorModerationActions(
                author: currentAuthor,
                moderationMode: moderationMode,
                live: live,
                model: model
            )

            Button(currentAuthor.isFollowing ? "Unfollow @\(skeet.author.handle)" : "Follow @\(skeet.author.handle)") {
                Task { await live.toggleFollow(currentAuthor, model: model) }
            }

            Button("Add/remove from Lists") {
                windows.openAddToList(account: currentAuthor)
            }

            Button(moderation.isMutedInSelectedMode ? "Unmute @\(skeet.author.handle)" : "Mute @\(skeet.author.handle)") {
                moderation.toggleMute()
            }

            Button(
                moderation.isBlocked
                    ? "Unblock @\(skeet.author.handle)"
                    : "Block @\(skeet.author.handle)",
                role: moderation.isBlocked ? nil : .destructive
            ) {
                moderation.toggleBlock()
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

@MainActor
struct SkeetActionRow: View {
    let skeet: Skeet

    // Nothing here is read while rendering; buttons only call methods. Plain
    // references keep the row from re-rendering on unrelated state changes.
    @Environment(\.unobservedModel) private var modelRef
    @Environment(\.unobservedLive) private var liveRef
    @Environment(\.unobservedWindows) private var windowsRef

    private var model: AppModel { modelRef.injected("AppModel") }
    private var live: LiveDataController { liveRef.injected("LiveDataController") }
    private var windows: WindowCoordinator { windowsRef.injected("WindowCoordinator") }
    private var store: AppStore { .shared }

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
                store.toggleBookmark(skeet)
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

@MainActor
private struct SkeetShareMenu: View {
    let skeet: Skeet

    @Environment(\.unobservedModel) private var modelRef
    @Environment(\.unobservedWindows) private var windowsRef

    private var model: AppModel { modelRef.injected("AppModel") }
    private var windows: WindowCoordinator { windowsRef.injected("WindowCoordinator") }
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
                        domain: model.skeetLinkDomain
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

    // The menu's items depend on the store (follow, own-post state), so it
    // keeps observing it. Model, live, and windows are only called.
    @EnvironmentObject private var store: AppStore
    @Environment(\.unobservedModel) private var modelRef
    @Environment(\.unobservedLive) private var liveRef
    @Environment(\.unobservedWindows) private var windowsRef

    private var model: AppModel { modelRef.injected("AppModel") }
    private var live: LiveDataController { liveRef.injected("LiveDataController") }
    private var windows: WindowCoordinator { windowsRef.injected("WindowCoordinator") }
    @AppStorage(DefaultsKey.moderationMode) private var moderationMode = "server"

    private var skeetReference: String {
        skeet.statusID.isEmpty ? skeet.id : skeet.statusID
    }

    private var moderation: AuthorModerationActions {
        AuthorModerationActions(
            author: store.profileAccount(for: skeet.author.handle) ?? skeet.author,
            moderationMode: moderationMode,
            live: live,
            model: model
        )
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
                // Mute from the top so every reply in the conversation hides,
                // not only replies to this post.
                let root = skeet.replyRootID ?? skeet.replyToID ?? skeetReference
                if MuteFilterStore.shared.add(kind: .thread, value: root) {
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
                    moderation.toggleMute()
                } label: {
                    Label(
                        moderation.isMutedInSelectedMode
                            ? "Unmute @\(skeet.author.handle)"
                            : "Mute @\(skeet.author.handle)",
                        systemImage: "person.crop.circle.badge.minus"
                    )
                }

                Button {
                    moderation.toggleBlock()
                } label: {
                    Label(
                        moderation.isBlocked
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
