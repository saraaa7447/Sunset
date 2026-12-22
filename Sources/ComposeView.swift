import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComposeAttachment: Identifiable {
    let id: UUID
    let data: Data
    let mimeType: String
    let filename: String
    let kind: ComposeAttachmentKind
    var image: NSImage?
    var duration: TimeInterval?
    var altText: String
    var isSensitive: Bool

    init(
        id: UUID = UUID(),
        data: Data,
        mimeType: String,
        filename: String,
        kind: ComposeAttachmentKind,
        image: NSImage?,
        duration: TimeInterval? = nil,
        altText: String = "",
        isSensitive: Bool = false
    ) {
        self.id = id
        self.data = data
        self.mimeType = mimeType
        self.filename = filename
        self.kind = kind
        self.image = image
        self.duration = duration
        self.altText = altText
        self.isSensitive = isSensitive
    }

    var durationLabel: String? {
        guard kind == .video, let duration, duration > 0 else { return nil }
        let totalSeconds = max(1, Int(duration.rounded()))
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

@MainActor
final class ComposeController: ObservableObject {
    let replyTo: Skeet?
    let quote: Skeet?
    let draftID: UUID?
    let editingSkeet: Skeet?

    private let draftReplyToID: String?
    private let draftReplyToHandle: String?
    private let draftReplyDisplay: QuotedSkeet?
    private let draftQuoteURL: String?
    private let draftQuoteDisplay: QuotedSkeet?
    private let draftCreatedAt: Date?
    private let store: AppStore
    private let model: AppModel
    private let live: LiveDataController
    private let onClose: () -> Void
    private let onSent: (() -> Void)?

    @Published var text = ""
    @Published var attachments: [ComposeAttachment] = []
    @Published var poll: SkeetPoll?
    @Published var isSkeeting = false
    @Published var isPreparingMedia = false
    @Published var skeetingStatus: String?
    @Published var error: String?
    @Published var notice: String?
    @Published var pendingScheduledAt: Date?

    init(
        store: AppStore,
        model: AppModel,
        live: LiveDataController,
        replyTo: Skeet?,
        quote: Skeet?,
        draft: SkeetDraft? = nil,
        editing: Skeet? = nil,
        onClose: @escaping () -> Void,
        onSent: (() -> Void)? = nil
    ) {
        self.store = store
        self.model = model
        self.live = live
        self.replyTo = replyTo
        self.quote = quote
        self.editingSkeet = editing
        self.draftID = draft?.id
        self.draftReplyToID = draft?.replyToID
        self.draftReplyToHandle = draft?.replyToHandle
        self.draftReplyDisplay = draft.flatMap { draft in
            guard let handle = draft.replyToHandle else { return nil }
            let name = draft.replyToAuthorName ?? "@\(handle)"
            return QuotedSkeet(
                authorName: name,
                authorHandle: handle,
                authorAvatarURL: draft.replyToAuthorAvatarURL,
                authorIsVerified: draft.replyToAuthorIsVerified ?? false,
                createdAt: draft.replyToCreatedAt,
                text: draft.replyToText ?? "",
                media: [],
                statusID: draft.replyToStatusID ?? draft.replyToID
            )
        }
        self.draftQuoteURL = draft?.quoteURL
        self.draftCreatedAt = draft?.createdAt
        self.draftQuoteDisplay = draft.flatMap { draft in
            guard let name = draft.quoteAuthorName,
                  let handle = draft.quoteAuthorHandle else {
                return nil
            }
            return QuotedSkeet(
                authorName: name,
                authorHandle: handle,
                authorAvatarURL: draft.quoteAuthorAvatarURL,
                authorIsVerified: draft.quoteAuthorIsVerified ?? false,
                createdAt: draft.quoteCreatedAt,
                text: draft.quoteText ?? "",
                media: draft.quoteMedia ?? [],
                statusID: draft.quoteStatusID
            )
        }
        self.onClose = onClose
        self.onSent = onSent

        if let editing {
            text = editing.displayText
        } else if let draft {
            text = draft.text
            poll = draft.poll
            var missingMedia = false
            attachments = draft.attachments.compactMap { attachment in
                guard let data = attachment.resolvedData() else {
                    missingMedia = true
                    return nil
                }
                let kind = attachment.resolvedKind
                let image = kind == .video ? nil : NSImage(data: data)
                guard kind == .video || image != nil else {
                    missingMedia = true
                    return nil
                }
                return ComposeAttachment(
                    id: attachment.id,
                    data: data,
                    mimeType: attachment.mimeType,
                    filename: attachment.filename,
                    kind: kind,
                    image: image,
                    duration: attachment.durationSeconds,
                    altText: attachment.altText ?? "",
                    isSensitive: attachment.isSensitive == true
                )
            }
            loadDraftVideoThumbnails()
            if missingMedia {
                showNotice("Some media in this draft is no longer available.")
            }
        }
    }

    init(
        store: AppStore,
        model: AppModel,
        live: LiveDataController,
        sessionState: ComposeSessionState,
        onClose: @escaping () -> Void,
        onSent: (() -> Void)? = nil
    ) {
        self.store = store
        self.model = model
        self.live = live
        self.replyTo = sessionState.replyToSkeet
        self.quote = sessionState.quoteSkeet
        self.editingSkeet = sessionState.editingSkeet
        self.draftID = sessionState.draftID
        self.draftReplyToID = sessionState.replyToID
        self.draftReplyToHandle = sessionState.replyToHandle
        self.draftReplyDisplay = sessionState.replyDisplay
        self.draftQuoteURL = sessionState.quoteURL
        self.draftQuoteDisplay = sessionState.quoteDisplay
        self.draftCreatedAt = sessionState.draftCreatedAt
        self.onClose = onClose
        self.onSent = onSent
        self.text = sessionState.text
        self.poll = sessionState.poll

        var missingMedia = false
        self.attachments = sessionState.attachments.compactMap { attachment in
            guard let data = attachment.resolvedData() else {
                missingMedia = true
                return nil
            }
            let kind = attachment.resolvedKind
            let image = kind == .video ? nil : NSImage(data: data)
            guard kind == .video || image != nil else {
                missingMedia = true
                return nil
            }
            return ComposeAttachment(
                id: attachment.id,
                data: data,
                mimeType: attachment.mimeType,
                filename: attachment.filename,
                kind: kind,
                image: image,
                duration: attachment.durationSeconds,
                altText: attachment.altText ?? "",
                isSensitive: attachment.isSensitive == true
            )
        }
        loadDraftVideoThumbnails()
        if missingMedia {
            showNotice("Some media in this composer window is no longer available.")
        }
    }

    var sessionDraftCreatedAt: Date? {
        draftCreatedAt
    }

    var isEditing: Bool {
        editingSkeet != nil
    }

    var replyToID: String? {
        replyTo?.statusID ?? draftReplyToID
    }

    var replyToHandle: String? {
        replyTo?.author.handle ?? draftReplyToHandle
    }

    var quoteURL: String? {
        quote.map {
            SkeetLinkSettings.link(for: $0, domain: model.skeetLinkDomain)
        } ?? draftQuoteURL
    }

    var replyDisplay: QuotedSkeet? {
        replyTo.map {
            QuotedSkeet(
                authorName: $0.author.name,
                authorHandle: $0.author.handle,
                authorAvatarURL: $0.author.avatarURL,
                authorIsVerified: $0.author.isVerified,
                createdAt: $0.date,
                text: $0.displayText,
                media: [],
                isSensitive: $0.isSensitive,
                statusID: $0.statusID,
                linkFacets: $0.linkFacets
            )
        } ?? draftReplyDisplay
    }

    var quoteDisplay: QuotedSkeet? {
        quote.map {
            QuotedSkeet(
                authorName: $0.author.name,
                authorHandle: $0.author.handle,
                authorAvatarURL: $0.author.avatarURL,
                authorIsVerified: $0.author.isVerified,
                createdAt: $0.date,
                text: $0.displayText,
                media: $0.media,
                isSensitive: $0.isSensitive,
                statusID: $0.statusID,
                linkFacets: $0.linkFacets
            )
        } ?? draftQuoteDisplay
    }

    var hasUnsavedContent: Bool {
        if let editingSkeet {
            return trimmed != editingSkeet.displayText
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return hasContent
    }

    var currentAccount: Account {
        store.currentAccount
    }

    func searchMentionUsers(query: String) async -> [Account] {
        // Reuses Explore's People search flow, including its bridge call,
        // mapping, and store writes. Avoids a second code path.
        await live.search(query: query, tab: .people, showLoading: false)
        return Array(store.searchAccounts.prefix(8))
    }

    var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var remaining: Int {
        300 - text.count
    }

    var hasContent: Bool {
        if let editingSkeet {
            return !trimmed.isEmpty
                || !editingSkeet.media.isEmpty
                || editingSkeet.poll != nil
        }
        return !trimmed.isEmpty || !attachments.isEmpty || poll != nil
    }

    var normalizedPoll: SkeetPoll? {
        guard let poll else { return nil }
        let choices = poll.normalizedChoices
        guard !choices.isEmpty else { return nil }
        return SkeetPoll(
            choices: choices,
            durationMinutes: poll.durationMinutes
        )
    }

    var pollError: String? {
        guard let poll else { return nil }
        if !attachments.isEmpty {
            return "Polls can't be combined with media."
        }

        let choices = poll.normalizedChoices
        if choices.count < 2 {
            return "Polls need at least 2 choices."
        }
        if choices.count > 4 {
            return "Polls can have at most 4 choices."
        }
        if poll.choices.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            return "Fill in every poll choice."
        }
        if choices.contains(where: { $0.count > 25 }) {
            return "Poll choices must be 25 characters or fewer."
        }
        if poll.durationMinutes < 5 || poll.durationMinutes > 10_080 {
            return "Choose a poll duration between 5 minutes and 7 days."
        }
        return nil
    }

    var canSkeet: Bool {
        hasContent
            && remaining >= 0
            && pollError == nil
            && !isSkeeting
            && !isPreparingMedia
            && (!isEditing || hasUnsavedContent)
    }

    var canSchedule: Bool {
        !isEditing
            && hasContent
            && remaining >= 0
            && pollError == nil
            && !isSkeeting
            && !isPreparingMedia
    }

    private var successMessage: String {
        if isEditing {
            return "Skeet updated"
        }
        if replyToID != nil {
            return "Reply posted"
        }
        if quoteURL != nil {
            return "Quote posted"
        }
        return "Skeet posted"
    }

    @discardableResult
    func insertMention(at location: Int) -> Int {
        let ns = text as NSString
        let clamped = min(max(0, location), ns.length)
        let insertion: String

        if clamped == 0 {
            insertion = "@"
        } else {
            let previous = ns.substring(with: NSRange(location: clamped - 1, length: 1))
            let needsSpace = !previous.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            insertion = needsSpace ? " @" : "@"
        }

        text = ns.replacingCharacters(
            in: NSRange(location: clamped, length: 0),
            with: insertion
        )
        return clamped + (insertion as NSString).length
    }

    func pickImage() {
        guard !isEditing, !isPreparingMedia else { return }
        guard poll == nil else {
            showNotice("Polls can't be combined with media.")
            return
        }
        guard !attachments.contains(where: { $0.kind.isPlayable }) else {
            showNotice("Videos and GIFs can't be combined with photos.")
            return
        }

        let remainingSlots = max(0, 4 - attachments.count)
        guard remainingSlots > 0 else {
            showNotice("You can attach up to 4 images.")
            return
        }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Choose"
        panel.message = "Choose images to attach"

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        addImages(from: panel.urls)
    }

    func pickVideo() {
        guard !isEditing, !isPreparingMedia else { return }
        guard poll == nil else {
            showNotice("Polls can't be combined with media.")
            return
        }
        guard attachments.isEmpty else {
            showNotice("Remove the attached media before adding a video.")
            return
        }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Choose"
        panel.message = "Choose an MP4 or MOV video"

        guard panel.runModal() == .OK, let url = panel.urls.first else { return }
        addVideo(from: url)
    }

    func addImage(from url: URL) {
        Task { @MainActor in
            await addImageFile(url)
        }
    }

    func addImages(from urls: [URL]) {
        Task { @MainActor in
            for url in urls {
                await addImageFile(url)
            }
        }
    }

    private func addImageFile(_ url: URL) async {
        guard url.isFileURL else { return }
        let filename = url.lastPathComponent
        let mimeType = ComposeMedia.mimeType(forFileAt: url) ?? "image/jpeg"
        let kind = ComposeMedia.kind(forMimeType: mimeType, filename: filename)

        if kind == .video {
            addVideo(from: url)
            return
        }

        guard !isEditing, !isPreparingMedia else { return }
        guard poll == nil else {
            showNotice("Polls can't be combined with media.")
            return
        }

        if kind == .gif {
            guard attachments.isEmpty else {
                showNotice("GIFs can't be combined with other media.")
                return
            }
            let data = await Task.detached(priority: .userInitiated) { () -> Data? in
                guard let data = try? Data(contentsOf: url),
                      data.count <= ComposeMedia.maxGIFBytes else { return nil }
                return data
            }.value
            guard let data, let image = NSImage(data: data) else {
                showNotice("GIFs must be 15 MB or smaller and readable.")
                return
            }
            guard !isEditing, !isPreparingMedia, poll == nil,
                  attachments.isEmpty else { return }
            attachments.append(
                ComposeAttachment(
                    data: data,
                    mimeType: "image/gif",
                    filename: filename,
                    kind: .gif,
                    image: image
                )
            )
            return
        }

        guard !attachments.contains(where: { $0.kind.isPlayable }) else {
            showNotice("Videos and GIFs can't be combined with photos.")
            return
        }
        guard attachments.count < 4 else {
            showNotice("Only 4 images can be attached to a Skeet.")
            return
        }

        let prepared = await Task.detached(priority: .userInitiated) { () -> (Data, String)? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            let source = ComposeMedia.prepare(
                UploadSource(
                    data: data,
                    mimeType: ComposeMedia.normalizedMimeType(mimeType, filename: filename)
                )
            )
            return (source.data, source.mimeType)
        }.value

        guard let (data, preparedMime) = prepared, let image = NSImage(data: data) else {
            showNotice("Couldn't read \(filename).")
            return
        }
        guard !isEditing, !isPreparingMedia, poll == nil,
              !attachments.contains(where: { $0.kind.isPlayable }),
              attachments.count < 4 else {
            return
        }

        attachments.append(
            ComposeAttachment(
                data: data,
                mimeType: preparedMime,
                filename: filename,
                kind: .image,
                image: image
            )
        )
    }

    func addVideo(from url: URL) {
        guard !isEditing, !isPreparingMedia else { return }
        guard poll == nil else {
            showNotice("Polls can't be combined with media.")
            return
        }
        guard attachments.isEmpty else {
            showNotice("Remove the attached media before adding a video.")
            return
        }

        isPreparingMedia = true
        showNotice("Preparing video…")
        Task { @MainActor in
            defer { isPreparingMedia = false }
            do {
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try await ComposeMedia.loadVideo(from: url)
                }.value

                guard !isEditing, poll == nil, attachments.isEmpty else {
                    return
                }
                let image = loaded.thumbnailData.flatMap(NSImage.init(data:))
                attachments.append(
                    ComposeAttachment(
                        data: loaded.data,
                        mimeType: loaded.mimeType,
                        filename: loaded.filename,
                        kind: .video,
                        image: image,
                        duration: loaded.duration
                    )
                )
                notice = nil
            } catch {
                showNotice(error.localizedDescription)
            }
        }
    }

    @discardableResult
    func addImage(data: Data, mimeType: String, filename: String) -> Bool {
        guard !isEditing else { return false }
        guard !isPreparingMedia else {
            showNotice("Wait for the video to finish preparing.")
            return false
        }
        guard poll == nil else {
            showNotice("Polls can't be combined with media.")
            return false
        }

        let kind = ComposeMedia.kind(forMimeType: mimeType, filename: filename)
        guard kind != .video else {
            showNotice("Use the video button to attach a video.")
            return false
        }

        if kind == .gif {
            guard attachments.isEmpty else {
                showNotice("GIFs can't be combined with other media.")
                return false
            }
            guard data.count <= ComposeMedia.maxGIFBytes else {
                showNotice("GIFs must be 15 MB or smaller.")
                return false
            }
            Task { @MainActor in
                guard let image = NSImage(data: data) else {
                    self.showNotice("Couldn't read \(filename).")
                    return
                }
                guard !self.isEditing, !self.isPreparingMedia, self.poll == nil,
                      self.attachments.isEmpty else { return }
                self.attachments.append(
                    ComposeAttachment(
                        data: data,
                        mimeType: "image/gif",
                        filename: filename,
                        kind: .gif,
                        image: image
                    )
                )
            }
            return true
        }

        guard !attachments.contains(where: { $0.kind.isPlayable }) else {
            showNotice("Videos and GIFs can't be combined with photos.")
            return false
        }
        guard attachments.count < 4 else {
            showNotice("Only 4 images can be attached to a Skeet.")
            return false
        }

        let normalizedMime = ComposeMedia.normalizedMimeType(mimeType, filename: filename)
        Task { @MainActor in
            let prepared = await Task.detached(priority: .userInitiated) { () -> (Data, String) in
                let source = ComposeMedia.prepare(
                    UploadSource(data: data, mimeType: normalizedMime)
                )
                return (source.data, source.mimeType)
            }.value
            let (preparedData, preparedMime) = prepared
            guard let image = NSImage(data: preparedData) else {
                self.showNotice("Couldn't read \(filename).")
                return
            }
            guard !self.isEditing, !self.isPreparingMedia, self.poll == nil,
                  !self.attachments.contains(where: { $0.kind.isPlayable }),
                  self.attachments.count < 4 else {
                return
            }
            self.attachments.append(
                ComposeAttachment(
                    data: preparedData,
                    mimeType: preparedMime,
                    filename: filename,
                    kind: .image,
                    image: image
                )
            )
        }
        return true
    }

    func handleDrop(_ providers: [NSItemProvider]) {
        for provider in providers {
            if let fileURLType = provider.registeredTypeIdentifiers.first(where: {
                UTType($0) == .fileURL
            }) {
                provider.loadItem(
                    forTypeIdentifier: fileURLType,
                    options: nil
                ) { item, _ in
                    guard let url = ComposeMedia.fileURL(from: item),
                          url.isFileURL else {
                        return
                    }
                    Task { @MainActor in
                        await self.addImageFile(url)
                    }
                }
                continue
            }

            attachImage(from: provider)
        }
    }

    private func attachImage(from provider: NSItemProvider) {
        let imageTypes = provider.registeredTypeIdentifiers.filter {
            UTType($0)?.conforms(to: .image) == true
        }
        guard let imageType = imageTypes.first(where: {
            $0 != UTType.image.identifier
        }) ?? imageTypes.first else {
            return
        }

        let filename = provider.suggestedName ?? "Dropped image"
        provider.loadDataRepresentation(
            forTypeIdentifier: imageType
        ) { data, _ in
            guard let data else { return }
            let mimeType = ComposeMedia.mimeType(for: data)
                ?? UTType(imageType)?.preferredMIMEType
                ?? "image/jpeg"
            Task { @MainActor in
                _ = self.addImage(
                    data: data,
                    mimeType: mimeType,
                    filename: filename
                )
            }
        }
    }

    func handleGeneralPasteboard() -> Bool {
        let pasteboard = NSPasteboard.general
        let urls = (pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) ?? [])
            .compactMap { $0 as? URL }
            .filter { $0.isFileURL }

        if !urls.isEmpty {
            addImages(from: urls)
            return true
        }

        var added = false
        for item in pasteboard.pasteboardItems ?? [] {
            for type in item.types {
                guard let utType = UTType(type.rawValue),
                      utType.conforms(to: .image),
                      let data = item.data(forType: type) else {
                    continue
                }

                let mimeType = utType.preferredMIMEType
                    ?? ComposeMedia.mimeType(for: data)
                    ?? "image/jpeg"
                let ext = utType.preferredFilenameExtension ?? "png"
                if addImage(
                    data: data,
                    mimeType: mimeType,
                    filename: "Pasted image.\(ext)"
                ) {
                    added = true
                }
                break
            }
        }

        if added {
            return true
        }

        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           addImage(
            data: tiff,
            mimeType: "image/tiff",
            filename: "Pasted image.tiff"
           ) {
            return true
        }

        return false
    }

    private func loadDraftVideoThumbnails() {
        let videos = attachments.filter {
            $0.kind == .video && $0.image == nil
        }
        guard !videos.isEmpty else { return }

        Task { @MainActor in
            for attachment in videos {
                let data = attachment.data
                let filename = attachment.filename
                let thumbnailData = await Task.detached(priority: .userInitiated) {
                    await ComposeMedia.videoThumbnailData(
                        for: data,
                        filename: filename
                    )
                }.value
                guard let thumbnailData,
                      let image = NSImage(data: thumbnailData) else {
                    continue
                }
                guard let index = attachments.firstIndex(where: {
                    $0.id == attachment.id
                }) else {
                    continue
                }
                attachments[index].image = image
            }
        }
    }

    func removeAttachment(_ attachment: ComposeAttachment) {
        attachments.removeAll { $0.id == attachment.id }
    }

    func attachment(withID id: UUID) -> ComposeAttachment? {
        attachments.first { $0.id == id }
    }

    func setAltText(_ value: String, for attachmentID: UUID) {
        guard let index = attachments.firstIndex(where: { $0.id == attachmentID }) else {
            return
        }
        attachments[index].altText = String(value.prefix(1_000))
    }

    func saveDraft() {
        guard hasUnsavedContent else { return }
        let now = Date()
        let draft = SkeetDraft(
            id: draftID ?? UUID(),
            accountHandle: currentAccount.handle,
            text: text,
            attachments: attachments.map {
                DraftAttachment(
                    id: $0.id,
                    data: $0.data,
                    mimeType: $0.mimeType,
                    filename: $0.filename,
                    altText: $0.altText.isEmpty ? nil : $0.altText,
                    isSensitive: $0.isSensitive ? true : nil,
                    kind: $0.kind,
                    durationSeconds: $0.duration
                )
            },
            poll: poll,
            replyToID: replyToID,
            replyToHandle: replyToHandle,
            replyToAuthorName: replyDisplay?.authorName,
            replyToAuthorAvatarURL: replyDisplay?.authorAvatarURL,
            replyToAuthorIsVerified: replyDisplay?.authorIsVerified,
            replyToText: replyDisplay?.text,
            replyToCreatedAt: replyDisplay?.createdAt,
            replyToStatusID: replyDisplay?.statusID,
            quoteURL: quoteURL,
            quoteAuthorName: quoteDisplay?.authorName,
            quoteAuthorHandle: quoteDisplay?.authorHandle,
            quoteAuthorAvatarURL: quoteDisplay?.authorAvatarURL,
            quoteAuthorIsVerified: quoteDisplay?.authorIsVerified,
            quoteCreatedAt: quoteDisplay?.createdAt,
            quoteStatusID: quoteDisplay?.statusID,
            quoteText: quoteDisplay?.text,
            quoteMedia: quoteDisplay?.media,
            createdAt: draftCreatedAt ?? now,
            updatedAt: now
        )
        DraftStore.shared.save(draft)
        model.showToast("Draft saved")
    }

    func showNotice(_ message: String) {
        notice = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if notice == message {
                notice = nil
            }
        }
    }

    func skeet() {
        let body = trimmed
        guard canSkeet else { return }
        error = nil
        isSkeeting = true

        if let editingSkeet {
            skeetingStatus = "Updating…"
            Task { @MainActor in
                do {
                    try await live.editSkeet(editingSkeet, text: body)
                    skeetingStatus = nil
                    if let onSent {
                        onSent()
                    } else {
                        onClose()
                    }
                } catch {
                    self.error = error.localizedDescription
                    skeetingStatus = nil
                    isSkeeting = false
                }
            }
            return
        }

        if let playable = attachments.first(where: { $0.kind.isPlayable }) {
            skeetingStatus = playable.kind == .video
                ? "Uploading video…"
                : "Uploading GIF…"
        } else if !attachments.isEmpty {
            skeetingStatus = "Uploading photos…"
        } else {
            skeetingStatus = "Skeeting…"
        }

        let items = attachments.map {
            (
                source: UploadSource(data: $0.data, mimeType: $0.mimeType),
                kind: $0.kind,
                filename: $0.filename,
                altText: $0.altText,
                isSensitive: $0.isSensitive
            )
        }

        Task { @MainActor in
            do {
                let media = await Task.detached(priority: .userInitiated) {
                    items.map { item in
                        let prepared = ComposeMedia.prepare(item.source)
                        return ComposeMedia.uploadPayload(
                            source: prepared,
                            kind: item.kind,
                            filename: item.filename,
                            altText: item.altText,
                            isSensitive: item.isSensitive
                        )
                    }
                }.value
                let postedSkeet = try await live.createSkeet(
                    text: body,
                    replyTo: replyToID,
                    quoteURL: quoteURL,
                    media: media,
                    poll: normalizedPoll
                )
                if let draftID {
                    DraftStore.shared.delete(draftID)
                }
                skeetingStatus = nil
                if let postedSkeet {
                    let skeetToView = postedSkeet
                    model.showToast(
                        AppModel.Toast(
                            text: successMessage,
                            actionTitle: "View",
                            action: { [weak model] in
                                guard let model else { return }
                                model.openSkeet(skeetToView)
                            }
                        ),
                        duration: 4
                    )
                } else {
                    model.showToast(successMessage)
                }
                if let onSent {
                    onSent()
                } else {
                    onClose()
                }
            } catch {
                self.error = error.localizedDescription
                skeetingStatus = nil
                isSkeeting = false
            }
        }
    }

    @discardableResult
    func schedule(at date: Date) -> Bool {
        guard canSchedule else {
            if let pollError {
                showNotice(pollError)
            }
            return false
        }
        guard date > Date() else {
            showNotice("Choose a time in the future.")
            return false
        }

        let now = Date()
        let scheduled = ScheduledSkeet(
            id: UUID(),
            accountHandle: currentAccount.handle,
            text: text,
            attachments: attachments.map {
                DraftAttachment(
                    id: $0.id,
                    data: $0.data,
                    mimeType: $0.mimeType,
                    filename: $0.filename,
                    altText: $0.altText.isEmpty ? nil : $0.altText,
                    isSensitive: $0.isSensitive ? true : nil,
                    kind: $0.kind,
                    durationSeconds: $0.duration
                )
            },
            poll: normalizedPoll,
            replyToID: replyToID,
            replyToHandle: replyToHandle,
            replyToAuthorName: replyDisplay?.authorName,
            replyToAuthorAvatarURL: replyDisplay?.authorAvatarURL,
            replyToAuthorIsVerified: replyDisplay?.authorIsVerified,
            replyToText: replyDisplay?.text,
            replyToCreatedAt: replyDisplay?.createdAt,
            replyToStatusID: replyDisplay?.statusID,
            quoteURL: quoteURL,
            quoteAuthorName: quoteDisplay?.authorName,
            quoteAuthorHandle: quoteDisplay?.authorHandle,
            quoteAuthorAvatarURL: quoteDisplay?.authorAvatarURL,
            quoteAuthorIsVerified: quoteDisplay?.authorIsVerified,
            quoteCreatedAt: quoteDisplay?.createdAt,
            quoteStatusID: quoteDisplay?.statusID,
            quoteText: quoteDisplay?.text,
            quoteMedia: quoteDisplay?.media,
            createdAt: now,
            scheduledAt: date,
            lastAttemptAt: nil,
            lastError: nil
        )
        ScheduledSkeetStore.shared.save(scheduled)
        if let draftID {
            DraftStore.shared.delete(draftID)
        }
        model.showToast("Skeet scheduled")
        onClose()
        return true
    }
}

struct ComposeView: View {
    @ObservedObject var controller: ComposeController
    @EnvironmentObject private var windows: WindowCoordinator
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var live: LiveDataController

    @State private var focusRequest = UUID()
    @State private var isDropTargeted = false
    @State private var cursorLocation: Int = 0
    @State private var mentionSuggestions: [Account] = []
    @State private var mentionQuery: String?
    @State private var mentionTask: Task<Void, Never>?
    @State private var mentionSelectionIndex: Int = 0
    @State private var showSchedulePopover = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                if controller.isEditing {
                    Label("Editing your Skeet", systemImage: "pencil")
                        .font(Theme.inter(12, weight: .semibold))
                        .foregroundColor(Theme.textSecondary)
                }

                if !controller.isEditing,
                   controller.replyDisplay != nil || controller.replyToHandle != nil {
                    composeReplySection
                } else {
                    composerInputRow(connectsToPrevious: false)
                }

                if !controller.isEditing {
                    if !controller.attachments.isEmpty {
                        attachmentStrip
                        if controller.isSkeeting, let progress = live.videoUploadProgress {
                            videoUploadProgressView(progress)
                        }
                    }

                    if let quote = controller.quoteDisplay {
                        QuotedSkeetView(quoted: quote)
                    }
                }

                if let error = controller.error {
                    Text(error)
                        .font(Theme.inter(12))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            composeStatusBar
        }
        .background(Theme.contentBackground)
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Theme.accent, lineWidth: 2)
                .padding(4)
                .opacity(isDropTargeted ? 1 : 0)
                .allowsHitTesting(false)
        }
        .onDrop(
            of: [.fileURL, .image],
            isTargeted: $isDropTargeted
        ) { providers in
            controller.handleDrop(providers)
            return true
        }
        .onAppear {
            focusRequest = UUID()
        }
    }

    @ViewBuilder
    private var composeReplySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Replying to")
                .font(Theme.inter(11, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
                .padding(.leading, 56)

            if let reply = controller.replyDisplay {
                ComposeReplyParentRow(quoted: reply)
                    .padding(.top, 4)
            } else if let handle = controller.replyToHandle, !handle.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    Color.clear
                        .frame(width: 46, height: 1)
                    Text("@\(handle)")
                        .font(Theme.inter(14, weight: .medium))
                        .foregroundColor(Theme.textSecondary)
                }
                .padding(.top, 4)
                .padding(.bottom, 8)
            }

            composerInputRow(connectsToPrevious: controller.replyDisplay != nil)
        }
    }

    private static let scheduleSlotHeight: CGFloat = 14

    @ViewBuilder
    private var scheduleSlot: some View {
        if !controller.isEditing, let scheduledAt = controller.pendingScheduledAt {
            HStack(spacing: 4) {
                Image(systemName: "calendar.badge.clock")
                    .font(.system(size: 10, weight: .semibold))
                Text("Will send on \(scheduledAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(Theme.inter(11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundColor(Theme.accent)
            .frame(height: Self.scheduleSlotHeight, alignment: .leading)
        } else {
            Color.clear
                .frame(height: Self.scheduleSlotHeight)
        }
    }

    @ViewBuilder
    private func composerInputRow(connectsToPrevious: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .top) {
                AvatarView(account: controller.currentAccount, size: 46)
                if connectsToPrevious {
                    Rectangle()
                        .fill(Theme.chromeSeparator)
                        .frame(width: 2, height: 18)
                        .offset(y: -18)
                }
            }
            .frame(width: 46)

            ZStack(alignment: .topLeading) {
                ComposerTextView(
                    text: $controller.text,
                    focusRequest: focusRequest,
                    isDropTargeted: $isDropTargeted,
                    onDropURLs: { urls in
                        controller.addImages(from: urls)
                    },
                    onDropImages: { images in
                        for image in images {
                            _ = controller.addImage(
                                data: image.data,
                                mimeType: image.mimeType,
                                filename: image.filename
                            )
                        }
                    },
                    onCommandReturn: {
                        windows.sendActiveComposeIfPossible()
                    },
                    onCursorChange: { location in
                        cursorLocation = location
                        updateMentionSuggestions()
                    },
                    selectedLocation: cursorLocation,
                    mentionRange: currentMentionQuery()?.range,
                    isMentionMenuVisible: mentionQuery != nil && !mentionSuggestions.isEmpty,
                    onMentionMove: { delta in moveMentionSelection(delta) },
                    onMentionSelect: { selectMentionSuggestion() },
                    onMentionDismiss: { dismissMentionSuggestions() }
                )
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.top, Self.scheduleSlotHeight)

                if controller.text.isEmpty {
                    Text("What's up?")
                        .font(Theme.inter(18))
                        .foregroundColor(Theme.textSecondary)
                        .padding(.leading, 5)
                        .padding(.top, 4 + Self.scheduleSlotHeight)
                        .allowsHitTesting(false)
                }

                scheduleSlot
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .popover(
                isPresented: Binding(
                    get: { mentionQuery != nil && !mentionSuggestions.isEmpty },
                    set: { presented in
                        if !presented {
                            mentionTask?.cancel()
                            mentionSuggestions = []
                            mentionQuery = nil
                            mentionSelectionIndex = 0
                        }
                    }
                ),
                arrowEdge: .bottom
            ) {
                mentionSuggestionsPopover
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func currentMentionQuery() -> (query: String, range: NSRange)? {
        let ns = controller.text as NSString
        let cursor = min(max(0, cursorLocation), ns.length)
        guard cursor > 0 else { return nil }
        // Handles can be domains like sara.website.com and may contain hyphens.
        // Dots and hyphens stay in the query, trailing punctuation is trimmed.
        let mentionChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_.-"))

        var position = cursor
        while position > 0 {
            let atRange = ns.rangeOfComposedCharacterSequence(at: position - 1)
            let character = ns.substring(with: atRange)
            if character == "@" {
                let beforeOK: Bool = {
                    guard atRange.location > 0 else { return true }
                    let beforeRange = ns.rangeOfComposedCharacterSequence(
                        at: atRange.location - 1
                    )
                    let before = ns.substring(with: beforeRange)
                    return before.unicodeScalars.allSatisfy {
                        CharacterSet.whitespacesAndNewlines.contains($0)
                    } || before == "(" || before == ">"
                }()
                guard beforeOK else { return nil }

                var end = cursor
                let queryStart = NSMaxRange(atRange)
                while end < ns.length {
                    let nextRange = ns.rangeOfComposedCharacterSequence(at: end)
                    let next = ns.substring(with: nextRange)
                    guard next.unicodeScalars.allSatisfy({ mentionChars.contains($0) }) else {
                        break
                    }
                    end = NSMaxRange(nextRange)
                }
                var queryEnd = end
                while queryEnd > queryStart {
                    let lastRange = ns.rangeOfComposedCharacterSequence(at: queryEnd - 1)
                    let last = ns.substring(with: lastRange)
                    if last == "." || last == "-" {
                        queryEnd = lastRange.location
                    } else {
                        break
                    }
                }
                guard queryEnd > queryStart else { return nil }
                let query = ns.substring(
                    with: NSRange(location: queryStart, length: queryEnd - queryStart)
                )
                return (query, NSRange(location: atRange.location, length: queryEnd - atRange.location))
            }

            guard character.unicodeScalars.allSatisfy({ mentionChars.contains($0) }) else {
                return nil
            }
            position = atRange.location
        }
        return nil
    }

    private func updateMentionSuggestions() {
        mentionTask?.cancel()
        guard let (query, _) = currentMentionQuery(), !query.isEmpty else {
            mentionQuery = nil
            mentionSuggestions = []
            mentionSelectionIndex = 0
            return
        }
        // A popover or selection event can report the same cursor again. Do
        // not restart a lookup that is in flight or already done.
        if let activeQuery = mentionQuery,
           activeQuery.lowercased() == query.lowercased(),
           mentionTask != nil || !mentionSuggestions.isEmpty {
            return
        }
        mentionQuery = query
        mentionSuggestions = []
        let queryAtRequest = query.lowercased()
        let task = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            let results = await controller.searchMentionUsers(query: query)
            guard !Task.isCancelled else { return }
            if let (current, _) = currentMentionQuery(),
               current.lowercased() == queryAtRequest {
                mentionSuggestions = Array(results.prefix(8))
                mentionSelectionIndex = 0
            }
            mentionTask = nil
        }
        mentionTask = task
    }

    private func insertMention(_ account: Account) {
        guard let (_, range) = currentMentionQuery() else { return }
        let ns = controller.text as NSString
        let replacement = "@\(account.handle) "
        controller.text = ns.replacingCharacters(in: range, with: replacement)
        cursorLocation = range.location + (replacement as NSString).length
        mentionSuggestions = []
        mentionQuery = nil
        mentionTask?.cancel()
        mentionSelectionIndex = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            focusRequest = UUID()
        }
    }

    private func moveMentionSelection(_ delta: Int) {
        guard !mentionSuggestions.isEmpty else { return }
        let count = mentionSuggestions.count
        mentionSelectionIndex = (mentionSelectionIndex + delta + count) % count
    }

    private func selectMentionSuggestion() {
        guard mentionSuggestions.indices.contains(mentionSelectionIndex) else { return }
        insertMention(mentionSuggestions[mentionSelectionIndex])
    }

    private func dismissMentionSuggestions() {
        mentionTask?.cancel()
        mentionSuggestions = []
        mentionQuery = nil
        mentionSelectionIndex = 0
    }

    @ViewBuilder
    private var mentionSuggestionsPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            if mentionSuggestions.isEmpty {
                Text(mentionTask == nil ? "No accounts found" : "Searching…")
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            } else {
                ForEach(Array(mentionSuggestions.enumerated()), id: \.element.id) { index, account in
                    Button {
                        mentionSelectionIndex = index
                        insertMention(account)
                    } label: {
                        HStack(spacing: 10) {
                            AvatarView(account: account, size: 30, enablePeek: false)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(account.name)
                                    .font(Theme.inter(13, weight: .semibold))
                                    .foregroundColor(Theme.textPrimary)
                                    .lineLimit(1)
                                Text("@\(account.handle)")
                                    .font(Theme.inter(12))
                                    .foregroundColor(Theme.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            index == mentionSelectionIndex
                                ? Theme.accent.opacity(0.12)
                                : Color.clear
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if index < mentionSuggestions.count - 1 {
                        Divider().padding(.leading, 52)
                    }
                }
            }
        }
        .frame(width: 280)
        .padding(.vertical, 4)
    }

    private func videoUploadProgressView(_ progress: LiveDataController.VideoUploadProgress) -> some View {
        let label: String = {
            switch progress.stage {
            case "uploading":
                if let sent = progress.sentBytes, let total = progress.totalBytes, total > 0 {
                    let sentMB = Double(sent) / 1_048_576
                    let totalMB = Double(total) / 1_048_576
                    return String(format: "Uploading video… %.0f/%.0f MB", sentMB, totalMB)
                }
                return "Uploading video…"
            case "processing":
                if let p = progress.progress {
                    return "Processing video… \(p)%"
                }
                return "Processing video…"
            default:
                return controller.skeetingStatus ?? "Uploading video…"
            }
        }()

        let fraction: Double? = {
            switch progress.stage {
            case "uploading":
                if let sent = progress.sentBytes, let total = progress.totalBytes, total > 0 {
                    return Double(sent) / Double(total)
                }
                return nil
            case "processing":
                if let p = progress.progress {
                    return Double(p) / 100.0
                }
                return nil
            default:
                return nil
            }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(Theme.inter(11, weight: .medium))
                .foregroundColor(Theme.textSecondary)
            if let fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }
        }
        .padding(.top, 4)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(controller.attachments) { attachment in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if let image = attachment.image {
                                Image(nsImage: image)
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                ZStack {
                                    Theme.textPrimary.opacity(0.06)
                                    Image(
                                        systemName: attachment.kind == .video
                                            ? "film"
                                            : "photo"
                                    )
                                    .font(.system(size: 22, weight: .light))
                                    .foregroundColor(Theme.textSecondary)
                                }
                            }
                        }
                            .frame(width: 78, height: 78)
                            .clipShape(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Theme.chromeSeparator, lineWidth: 1)
                            )
                            .overlay {
                                if attachment.kind == .video {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(.white)
                                        .frame(width: 34, height: 34)
                                        .background(Circle().fill(.black.opacity(0.52)))
                                        .allowsHitTesting(false)
                                }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                if let duration = attachment.durationLabel {
                                    Text(duration)
                                        .font(Theme.inter(8, weight: .bold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 5)
                                        .frame(height: 18)
                                        .background(Capsule().fill(.black.opacity(0.68)))
                                        .padding(4)
                                        .allowsHitTesting(false)
                                } else if attachment.kind == .gif {
                                    Text("GIF")
                                        .font(Theme.inter(8, weight: .bold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 5)
                                        .frame(height: 18)
                                        .background(Capsule().fill(.black.opacity(0.68)))
                                        .padding(4)
                                        .allowsHitTesting(false)
                                }
                            }
                            .overlay(alignment: .bottomLeading) {
                                AltTextPopoverButton(
                                    controller: controller,
                                    attachmentID: attachment.id
                                )
                                .padding(4)
                            }
                            .overlay(alignment: .topLeading) {
                                if attachment.isSensitive {
                                    Image(systemName: "eye.slash.fill")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundColor(.white)
                                        .frame(width: 18, height: 18)
                                        .background(Circle().fill(.black.opacity(0.68)))
                                        .padding(4)
                                        .help("Marked as sensitive")
                                        .allowsHitTesting(false)
                                }
                            }
                            .padding(.top, 8)
                            .padding(.trailing, 8)

                        Button {
                            controller.removeAttachment(attachment)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(.black.opacity(0.65)))
                        }
                        .buttonStyle(.plain)
                        .help("Remove \(attachment.kind.label.lowercased())")
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    private var composeStatusBar: some View {
        HStack(spacing: 12) {
            if !controller.isEditing {
                Button {
                    controller.pickImage()
                } label: {
                    Image(systemName: "photo")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(controller.isPreparingMedia)
                .help("Add photos")

                Button {
                    controller.pickVideo()
                } label: {
                    Image(systemName: "film")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(controller.isPreparingMedia)
                .help("Add a video")
            }

            Button {
                cursorLocation = controller.insertMention(at: cursorLocation)
                updateMentionSuggestions()
                focusRequest = UUID()
            } label: {
                Image(systemName: "at")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Mention someone")

            if !controller.isEditing {
                Button {
                    showSchedulePopover = true
                } label: {
                    Image(systemName: "calendar.badge.clock")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(controller.isPreparingMedia)
                .help("Schedule Skeet")
                .popover(isPresented: $showSchedulePopover, arrowEdge: .bottom) {
                    ScheduleWindowView(
                        controller: controller,
                        onScheduled: { showSchedulePopover = false }
                    )
                }
            }

            if let notice = controller.notice {
                Text(notice)
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            CharacterCountView(
                count: controller.text.count,
                limit: 300
            )
        }
        .foregroundColor(Theme.textSecondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

private struct AltTextPopoverButton: View {
    @ObservedObject var controller: ComposeController
    let attachmentID: UUID
    @State private var showingAltText = false

    private var hasAltText: Bool {
        !(controller.attachment(withID: attachmentID)?.altText
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var body: some View {
        Button {
            showingAltText = true
        } label: {
            HStack(spacing: 3) {
                Image(systemName: hasAltText ? "checkmark" : "text.bubble")
                    .font(.system(size: 8, weight: .bold))
                Text("ALT")
                    .font(Theme.inter(8, weight: .bold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 5)
            .frame(height: 18)
            .background(Capsule().fill(.black.opacity(0.68)))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingAltText, arrowEdge: .bottom) {
            AttachmentDetailsEditor(
                controller: controller,
                attachmentID: attachmentID
            )
        }
        .help(hasAltText ? "Edit alt text" : "Add alt text")
    }
}

struct AttachmentDetailsEditor: View {
    @ObservedObject var controller: ComposeController
    let attachmentID: UUID

    private var altText: Binding<String> {
        Binding(
            get: {
                controller.attachment(withID: attachmentID)?.altText ?? ""
            },
            set: { controller.setAltText($0, for: attachmentID) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Describe the media for people who use screen readers.")
                .font(Theme.inter(11))
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: altText)
                .font(Theme.inter(13))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 130)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Theme.contentBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Theme.chromeSeparator, lineWidth: 1)
                )

            HStack {
                Spacer()
                Text("\(altText.wrappedValue.count)/1000")
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
                    .monospacedDigit()
            }
        }
        .padding(16)
        .frame(width: 340)
        .background(Theme.contentBackground)
    }
}

private struct ComposeReplyParentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ComposeReplyParentRow: View {
    let quoted: QuotedSkeet

    @EnvironmentObject private var store: AppStore
    @State private var rowHeight: CGFloat = 0

    private var author: Account {
        store.profileAccount(for: quoted.authorHandle) ?? quoted.authorAccount
    }

    private var showConnector: Bool {
        rowHeight > 46
    }

    private var thumbnailURL: URL? {
        guard let media = quoted.media.first else { return nil }
        return media.url ?? media.playbackURL
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            HStack(alignment: .top, spacing: 10) {
                AvatarView(account: author, size: 46)

                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text(quoted.authorName)
                                .font(Theme.inter(15, weight: .bold))
                                .foregroundColor(Theme.textPrimary)
                                .lineLimit(1)

                            if quoted.authorIsVerified {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(size: 13))
                                    .foregroundColor(Theme.accent)
                            }

                            Text("@\(quoted.authorHandle)")
                                .font(Theme.inter(14))
                                .foregroundColor(Theme.textSecondary)
                                .lineLimit(1)

                            if let createdAt = quoted.createdAt {
                                Text("· \(shortRelativeTime(from: createdAt))")
                                    .font(Theme.inter(14))
                                    .foregroundColor(Theme.textSecondary)
                                    .fixedSize()
                            }

                            Spacer(minLength: 0)
                        }

                        if !quoted.displayText.isEmpty {
                            let display = quoted.displayText
                            let truncated = display.count > 150
                                ? String(display.prefix(150)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
                                : display
                            SkeetBodyText(
                                text: truncated,
                                font: Theme.inter(15),
                                color: Theme.textPrimary,
                                lineSpacing: 2
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let thumbnailURL {
                        ComposeReplyMediaThumbnail(url: thumbnailURL)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.bottom, 16)
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: ComposeReplyParentHeightKey.self,
                        value: geometry.size.height
                    )
                }
            )
            .onPreferenceChange(ComposeReplyParentHeightKey.self) { height in
                rowHeight = height
            }

            if showConnector {
                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(width: 2, height: max(0, rowHeight - 46 + 26))
                    .offset(x: 22, y: 46)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct ComposeReplyMediaThumbnail: View {
    let url: URL

    var body: some View {
        CachedAsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .scaledToFill()
            case .failure:
                placeholder
            default:
                ZStack {
                    placeholder
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Theme.chromeSeparator, lineWidth: 1)
        )
    }

    private var placeholder: some View {
        Rectangle()
            .fill(Theme.textPrimary.opacity(0.06))
    }
}

struct ScheduleWindowView: View {
    @ObservedObject var controller: ComposeController
    let onScheduled: () -> Void

    @State private var scheduledAt = Date().addingTimeInterval(3_600)

    private var isFuture: Bool {
        scheduledAt > Date()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Schedule Skeet")
                .font(Theme.inter(16, weight: .bold))
                .foregroundColor(Theme.textPrimary)

            Text("Sunset will send this from the local queue while it is running.")
                .font(Theme.inter(12))
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            DatePicker(
                "Date & time",
                selection: $scheduledAt,
                in: Date().addingTimeInterval(60)...,
                displayedComponents: [.date, .hourAndMinute]
            )
            .font(Theme.inter(13))

            HStack {
                if controller.pendingScheduledAt != nil {
                    Button("Remove") {
                        controller.pendingScheduledAt = nil
                        onScheduled()
                    }
                    .buttonStyle(.plain)
                    .font(Theme.inter(13, weight: .semibold))
                    .foregroundColor(.red)
                }
                Spacer()

                Button("Done") {
                    controller.pendingScheduledAt = scheduledAt
                    onScheduled()
                }
                .buttonStyle(.plain)
                .font(Theme.inter(13, weight: .bold))
                .foregroundColor(Theme.accentForeground)
                .padding(.horizontal, 16)
                .frame(height: 30)
                .background(
                    Capsule().fill(
                        isFuture
                            ? Theme.accent
                            : Theme.accent.opacity(0.4)
                    )
                )
                .disabled(!isFuture)
            }
        }
        .padding(18)
        .frame(width: 300)
        .background(Theme.contentBackground)
        .onAppear {
            if let pending = controller.pendingScheduledAt, pending > Date() {
                scheduledAt = pending
            }
        }
    }
}

private struct CharacterCountView: View {
    let count: Int
    let limit: Int

    private var progress: Double {
        guard limit > 0 else { return 0 }
        return min(max(Double(count) / Double(limit), 0), 1)
    }

    private var color: Color {
        count > limit ? .red : Theme.accent
    }

    var body: some View {
        HStack(spacing: 7) {
            ZStack {
                Circle()
                    .stroke(Theme.textPrimary.opacity(0.12), lineWidth: 2)

                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(
                        color,
                        style: StrokeStyle(lineWidth: 2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 16, height: 16)

            Text("\(count)/\(limit)")
                .font(Theme.inter(12, weight: .semibold))
                .foregroundColor(count > limit ? .red : Theme.textSecondary)
                .monospacedDigit()
        }
    }
}

struct ComposeTitlebarButton: View {
    @ObservedObject var controller: ComposeController

    private var isPendingSchedule: Bool {
        controller.pendingScheduledAt != nil && !controller.isEditing
    }

    private var canSubmit: Bool {
        isPendingSchedule ? controller.canSchedule : controller.canSkeet
    }

    private var label: String {
        if controller.isEditing { return "Update" }
        if isPendingSchedule { return "Schedule" }
        return "Skeet"
    }

    var body: some View {
        Button {
            if isPendingSchedule, let date = controller.pendingScheduledAt {
                controller.schedule(at: date)
            } else {
                controller.skeet()
            }
        } label: {
            if controller.isSkeeting || controller.isPreparingMedia {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 72, height: 28)
            } else {
                Text(label)
                    .font(Theme.inter(13, weight: .bold))
                    .foregroundColor(Theme.accentForeground)
                    .padding(.horizontal, 18)
                    .frame(height: 28)
                    .background(
                        Capsule()
                            .fill(canSubmit ? Theme.accent : Theme.accent.opacity(0.4))
                    )
            }
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: 32)
    }
}

struct ComposeTitlebarActions: View {
    @ObservedObject var controller: ComposeController
    @EnvironmentObject private var windows: WindowCoordinator

    var body: some View {
        HStack(spacing: 10) {
            Button {
                windows.openDrafts(initialTab: .drafts)
            } label: {
                Text("Drafts")
                    .font(Theme.inter(13, weight: .semibold))
                    .foregroundColor(Theme.accent)
            }
            .buttonStyle(.plain)
            .help("Drafts")

            ComposeTitlebarButton(controller: controller)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
