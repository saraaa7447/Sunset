import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MessagesView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var windows: WindowCoordinator
    @State private var isWaitingForNavigation = false
    @State private var visibleConversationID: String?
    @State private var restoredConversationID: String?
    @State private var scrollSaveTask: Task<Void, Never>?

    private var scrollContextKey: String {
        "\(store.currentAccount.id)|conversations"
    }

    private var isActiveDestination: Bool {
        guard model.selectedSkeet == nil,
              model.selectedProfile == nil,
              model.selectedListName == nil else {
            return false
        }
        return model.selectedPanel == .messages
    }

    private func refreshIfBecameActive() {
        guard isActiveDestination, !store.conversations.isEmpty else { return }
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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Spacer()

                if live.isLoadingMessages || isWaitingForNavigation {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                }

                Button {
                    Task { await live.markAllDMsRead() }
                } label: {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(
                            store.unreadMessageCount > 0 && live.isConnected
                                ? Theme.accent
                                : Theme.textSecondary
                        )
                        .frame(width: 30, height: 30)
                        .background(
                            Circle().fill(Theme.textPrimary.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .help("Mark all direct messages as read")
                .disabled(store.unreadMessageCount == 0 || !live.isConnected)

                Button {
                    windows.openDirectMessage()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.accent)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Theme.accent.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .help("New direct message")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            ScrollView {
                LazyVStack(spacing: 0) {
                    PullToRefreshHeader(
                        progress: model.pullToRefreshProgress,
                        isReady: model.isPullToRefreshReady,
                        isRefreshing: model.isPullRefreshing
                    )

                    if store.conversations.isEmpty {
                        emptyState
                    } else {
                        ForEach(store.conversations) { conversation in
                            ConversationRow(conversation: conversation)
                                .id(conversation.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    store.markConversationRead(conversation.id)
                                    windows.openConversation(conversation)
                                }

                            Rectangle()
                                .fill(Theme.chromeSeparator)
                                .frame(height: 1)
                                .padding(.leading, 64)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.bottom, 24)
            }
            .scrollPosition(id: $visibleConversationID, anchor: .top)
            .onChange(of: visibleConversationID) { _, newValue in
                scheduleScrollSave(newValue)
            }
            .onChange(of: store.conversations.count) { _, _ in
                restoreScrollIfPossible()
            }
            .onChange(of: restoredConversationID) { _, _ in
                restoreScrollIfPossible()
            }
            .onDisappear {
                scrollSaveTask?.cancel()
                saveScrollPosition(visibleConversationID)
            }
        }
        .background(Theme.contentBackground)
        .task(id: scrollContextKey) {
            loadScrollPosition()
            if store.conversations.isEmpty {
                isWaitingForNavigation = true
                defer { isWaitingForNavigation = false }
                guard let token = await model.navigationGate.waitForSettled() else {
                    return
                }
                guard model.navigationGate.isCurrent(token),
                      store.conversations.isEmpty else {
                    return
                }
                await live.loadConversations()
            } else if live.shouldRefresh(feed: "conversations") {
                guard let token = await model.navigationGate.waitForSettled() else {
                    return
                }
                guard model.navigationGate.isCurrent(token) else { return }
                await live.refreshActiveContentIfNeeded(model: model)
            }
        }
        .onChange(of: model.selectedPanel) { _, _ in
            refreshIfBecameActive()
        }
    }

    private func loadScrollPosition() {
        scrollSaveTask?.cancel()
        restoredConversationID = nil
        visibleConversationID = nil
        guard let saved = ScrollPositionStore.lastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: "conversations"
        ) else {
            return
        }
        restoredConversationID = saved
        restoreScrollIfPossible()
    }

    private func restoreScrollIfPossible() {
        guard visibleConversationID == nil,
              let restoredConversationID,
              store.conversations.contains(where: { $0.id == restoredConversationID }) else {
            return
        }
        visibleConversationID = restoredConversationID
        self.restoredConversationID = nil
    }

    private func scheduleScrollSave(_ conversationID: String?) {
        guard let conversationID else { return }
        scrollSaveTask?.cancel()
        scrollSaveTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 900_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            ScrollPositionStore.setLastVisible(
                accountID: store.currentAccount.id,
                scope: model.scrollScope,
                feed: "conversations",
                itemID: conversationID
            )
        }
    }

    private func saveScrollPosition(_ conversationID: String?) {
        guard let conversationID else { return }
        ScrollPositionStore.setLastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: "conversations",
            itemID: conversationID
        )
    }

    private var emptyState: some View {
        Group {
            if live.isLoadingMessages || isWaitingForNavigation {
                FeedLoadingState(title: "Loading messages…")
            } else {
                FeedEmptyState(
                    symbol: "envelope",
                    title: "No messages yet",
                    message: "Start a conversation from the compose menu."
                )
            }
        }
    }
}

private struct ConversationRow: View {
    let conversation: Conversation
    @EnvironmentObject private var model: AppModel
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarView(account: conversation.participant, size: 44)
                .contextMenu {
                    Button("View Profile") {
                        model.openProfile(conversation.participant)
                    }
                    Divider()
                    ShinigamiEyesMarkMenuItems(
                        handle: conversation.participant.handle,
                        displayName: conversation.participantDisplayName
                    )
                }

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
                    .foregroundColor(conversation.unreadCount > 0 ? Theme.textPrimary : Theme.textSecondary)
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
        .rowHoverBackground(isHovered)
        .onHover { isHovered = $0 }
    }
}

struct ConversationView: View {
    let conversation: Conversation

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @State private var text = ""
    @State private var attachment: ComposeAttachment?
    @State private var isPreparingMedia = false
    @State private var isSending = false
    @State private var skeetingStatus: String?
    @State private var error: String?
    @State private var isDropTargeted = false

    private var current: Conversation {
        store.conversation(with: conversation.id) ?? conversation
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    model.openProfile(current.participant)
                } label: {
                    HStack(spacing: 10) {
                        AvatarView(account: current.participant, size: 34)
                            .contextMenu {
                                Button("View Profile") {
                                    model.openProfile(current.participant)
                                }
                                Divider()
                                ShinigamiEyesMarkMenuItems(
                                    handle: current.participant.handle,
                                    displayName: current.participantDisplayName
                                )
                            }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(current.participantDisplayName)
                                .font(Theme.inter(14, weight: .bold))
                                .shinigamiEyesNameColor(for: current.participant.handle)
                                .shinigamiEyesMarkContextMenu(for: current.participant)
                            Text("@\(current.participant.handle)")
                                .font(Theme.inter(12))
                                .foregroundColor(Theme.textSecondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("View @\(current.participant.handle)")

                Spacer()

                if live.isLoadingConversation {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 8) {
                        let feed = LiveDataController.conversationFeed(current.id)
                        if live.canLoadMore(feed: feed) {
                            Button {
                                Task { await live.loadOlderMessages(current) }
                            } label: {
                                HStack(spacing: 6) {
                                    if live.isLoadingMore(feed: feed) {
                                        ProgressView()
                                            .controlSize(.small)
                                            .scaleEffect(0.65)
                                    }
                                    Text(live.isLoadingMore(feed: feed)
                                         ? "Loading earlier messages…"
                                         : "Load earlier messages")
                                        .font(Theme.inter(12, weight: .semibold))
                                        .foregroundColor(Theme.accent)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                            .disabled(live.isLoadingMore(feed: feed))
                        }

                        ForEach(current.messages) { message in
                            MessageBubble(
                                message: message,
                                onReact: { emoji in
                                    Task {
                                        _ = await live.toggleDMReaction(
                                            message,
                                            in: current,
                                            emoji: emoji
                                        )
                                    }
                                },
                                onDelete: message.isFromMe ? {
                                    Task {
                                        if await live.deleteDirectMessage(
                                            message,
                                            in: current
                                        ) {
                                            error = nil
                                        } else {
                                            error = live.lastError
                                        }
                                    }
                                } : nil
                            )
                            .id(message.id)
                        }
                    }
                    .padding(16)
                }
                .onAppear {
                    scrollToBottom(proxy)
                }
                .onChange(of: current.messages.last?.id) { _, _ in
                    scrollToBottom(proxy)
                }
            }

            if let error {
                Text(error)
                    .font(Theme.inter(12))
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
            }

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            HStack(spacing: 8) {
                TextField("Start a message", text: $text)
                    .textFieldStyle(.plain)
                    .font(Theme.inter(14))
                    .onSubmit(send)

                if let skeetingStatus {
                    Text(skeetingStatus)
                        .font(Theme.inter(11))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                }

                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(canSend ? Theme.accent : Theme.textSecondary.opacity(0.35))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("Send")
            }
            .padding(12)
        }
        .background(Theme.contentBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Theme.accent, lineWidth: 2)
                .padding(4)
                .opacity(isDropTargeted ? 1 : 0)
                .allowsHitTesting(false)
        )
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { _ in
            false
        }
        .task {
            guard let token = await model.navigationGate.waitForSettled() else {
                return
            }
            guard model.navigationGate.isCurrent(token) else { return }
            error = await live.loadConversation(current)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { break }
                let loadError = await live.loadConversation(current, showLoading: false)
                if let loadError {
                    error = loadError
                } else if error != nil, !isSending {
                    error = nil
                }
            }
        }
    }

    private var canSend: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (!trimmed.isEmpty || attachment != nil)
            && !isSending
            && !isPreparingMedia
    }

    private func addAttachment(from url: URL) {
        guard attachment == nil, !isSending, !isPreparingMedia else { return }
        let filename = url.lastPathComponent
        let ext = (filename as NSString).pathExtension
        let mimeType = UTType(filenameExtension: ext)?.preferredMIMEType ?? ""
        let kind = ComposeMedia.kind(forMimeType: mimeType, filename: filename)

        if kind == .video {
            isPreparingMedia = true
            skeetingStatus = "Preparing video…"
            Task { @MainActor in
                do {
                    let loaded = try await ComposeMedia.loadVideo(from: url)
                    attachment = ComposeAttachment(
                        data: loaded.data,
                        mimeType: loaded.mimeType,
                        filename: loaded.filename,
                        kind: .video,
                        image: loaded.thumbnailData.flatMap(NSImage.init(data:)),
                        duration: loaded.duration
                    )
                    skeetingStatus = nil
                } catch {
                    self.error = error.localizedDescription
                    skeetingStatus = nil
                }
                isPreparingMedia = false
            }
            return
        }

        do {
            let data = try Data(contentsOf: url)
            if kind == .gif, data.count > ComposeMedia.maxGIFBytes {
                throw ComposeMediaError.gifTooLarge
            }
            let resolvedMime = mimeType.isEmpty
                ? (ComposeMedia.mimeType(for: data) ?? "image/jpeg")
                : mimeType
            attachment = ComposeAttachment(
                data: data,
                mimeType: resolvedMime,
                filename: filename,
                kind: kind,
                image: NSImage(data: data)
            )
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        guard attachment == nil, !isSending, !isPreparingMedia else { return }
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(
                    forTypeIdentifier: UTType.fileURL.identifier,
                    options: nil
                ) { item, _ in
                    guard let url = ComposeMedia.fileURL(from: item),
                          url.isFileURL else {
                        return
                    }
                    Task { @MainActor in
                        addAttachment(from: url)
                    }
                }
                return
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                let filename = provider.suggestedName ?? "Dropped image"
                provider.loadDataRepresentation(
                    forTypeIdentifier: UTType.image.identifier
                ) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        addDroppedImage(
                            data: data,
                            mimeType: ComposeMedia.mimeType(for: data) ?? "image/jpeg",
                            filename: filename
                        )
                    }
                }
                return
            }
        }
    }

    private func addDroppedImage(
        data: Data,
        mimeType: String,
        filename: String
    ) {
        guard attachment == nil, !isSending, !isPreparingMedia else { return }
        let kind = ComposeMedia.kind(forMimeType: mimeType, filename: filename)
        if kind == .gif, data.count > ComposeMedia.maxGIFBytes {
            error = ComposeMediaError.gifTooLarge.localizedDescription
            return
        }
        attachment = ComposeAttachment(
            data: data,
            mimeType: mimeType,
            filename: filename,
            kind: kind,
            image: NSImage(data: data)
        )
        error = nil
    }

    private func send() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!trimmed.isEmpty || attachment != nil),
              !isSending,
              !isPreparingMedia else {
            return
        }
        isSending = true
        error = nil
        let sendingAttachment = attachment
        if sendingAttachment?.kind == .video {
            skeetingStatus = "Uploading video…"
        } else if sendingAttachment?.kind == .gif {
            skeetingStatus = "Uploading GIF…"
        } else if sendingAttachment != nil {
            skeetingStatus = "Uploading photo…"
        } else {
            skeetingStatus = "Sending…"
        }

        Task { @MainActor in
            do {
                var mediaPayload: [String: Any]?
                if let sendingAttachment {
                    let source = UploadSource(
                        data: sendingAttachment.data,
                        mimeType: sendingAttachment.mimeType
                    )
                    let kind = sendingAttachment.kind
                    let filename = sendingAttachment.filename
                    mediaPayload = await Task.detached(priority: .userInitiated) {
                        ComposeMedia.uploadPayload(
                            source: ComposeMedia.prepare(source),
                            kind: kind,
                            filename: filename,
                            altText: "",
                            isSensitive: false
                        )
                    }.value
                }

                try await live.sendDirectMessage(
                    handle: current.participant.handle,
                    text: trimmed,
                    media: mediaPayload
                )
                text = ""
                attachment = nil
            } catch {
                self.error = error.localizedDescription
            }
            isSending = false
            skeetingStatus = nil
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard let id = current.messages.last?.id else { return }
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.15)) {
                proxy.scrollTo(id, anchor: .bottom)
            }
        }
    }
}

private struct MessageBubble: View {
    let message: Message
    let onReact: (String) -> Void
    let onDelete: (() -> Void)?

    private let quickReactions = ["❤️", "😂", "👍", "🔥", "🙏"]

    var body: some View {
        HStack {
            if message.isFromMe {
                Spacer(minLength: 40)
            }

            VStack(alignment: message.isFromMe ? .trailing : .leading, spacing: 4) {
                if let media = message.media {
                    MediaCardView(media: media, height: 170)
                        .frame(width: 230, height: 170)
                        .clipShape(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                }

                if !message.text.isEmpty {
                    Text(message.text)
                        .font(Theme.inter(14))
                        .foregroundColor(message.isFromMe ? .white : Theme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(message.isFromMe
                                      ? Theme.accent
                                      : Theme.textPrimary.opacity(0.07))
                        )
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !message.reactionSummaries.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(
                            Array(message.reactionSummaries.enumerated()),
                            id: \.offset
                        ) { _, reaction in
                            Button {
                                onReact(reaction.emoji)
                            } label: {
                                HStack(spacing: 2) {
                                    Text(reaction.emoji)
                                        .font(.system(size: 12))
                                    if reaction.count > 1 {
                                        Text("\(reaction.count)")
                                            .font(Theme.inter(10, weight: .semibold))
                                            .foregroundColor(Theme.textSecondary)
                                    }
                                }
                                .padding(.horizontal, 5)
                                .frame(height: 20)
                                .background(
                                    Capsule().fill(
                                        reaction.isMine
                                            ? Theme.accent.opacity(0.18)
                                            : Theme.textPrimary.opacity(0.07)
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .contextMenu {
                Menu("React") {
                    ForEach(quickReactions, id: \.self) { emoji in
                        Button(emoji) {
                            onReact(emoji)
                        }
                    }
                }

                if let mine = message.reactions.first(where: \.isMine) {
                    Button("Remove \(mine.emoji)") {
                        onReact(mine.emoji)
                    }
                }

                if let onDelete {
                    Divider()
                    Button("Delete Message", role: .destructive, action: onDelete)
                }
            }

            if !message.isFromMe {
                Spacer(minLength: 40)
            }
        }
    }
}
