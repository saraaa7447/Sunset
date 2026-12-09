import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DirectMessageController: ObservableObject {
    private let store: AppStore
    private let model: AppModel
    private let live: LiveDataController
    private let onClose: () -> Void
    private let onSent: (() -> Void)?

    @Published var recipient = ""
    @Published var text = ""
    @Published var attachment: ComposeAttachment?
    @Published var isPreparingMedia = false
    @Published var isSending = false
    @Published var skeetingStatus: String?
    @Published var error: String?
    @Published var editorFocused = false

    init(
        store: AppStore,
        model: AppModel,
        live: LiveDataController,
        prefilledText: String = "",
        onClose: @escaping () -> Void,
        onSent: (() -> Void)? = nil
    ) {
        self.store = store
        self.model = model
        self.live = live
        self.text = prefilledText
        self.onClose = onClose
        self.onSent = onSent
    }

    var currentAccount: Account {
        store.currentAccount
    }

    var recentRecipients: [Account] {
        store.recentDMRecipients
    }

    var selectedRecentRecipient: Account? {
        let normalized = normalizedRecipient
        guard !normalized.isEmpty else { return nil }
        return recentRecipients.first {
            $0.handle.lowercased() == normalized
        }
    }

    var normalizedRecipient: String {
        recipient
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
    }

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var canSend: Bool {
        !normalizedRecipient.isEmpty
            && (!trimmedText.isEmpty || attachment != nil)
            && !isSending
            && !isPreparingMedia
    }

    func selectRecipient(_ account: Account) {
        recipient = account.handle
        error = nil
    }

    func addAttachment(from url: URL) {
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

    func removeAttachment() {
        attachment = nil
        skeetingStatus = nil
    }

    func handleDrop(_ providers: [NSItemProvider]) {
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
                        self.addAttachment(from: url)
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
                        self.addDroppedImage(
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

    func send() {
        guard canSend else { return }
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
                    handle: normalizedRecipient,
                    text: trimmedText,
                    media: mediaPayload
                )
                model.showToast("Message sent")
                if let onSent {
                    onSent()
                } else {
                    onClose()
                }
            } catch {
                self.error = error.localizedDescription
                isSending = false
                skeetingStatus = nil
            }
        }
    }
}

struct DirectMessageView: View {
    @ObservedObject var controller: DirectMessageController
    @EnvironmentObject private var live: LiveDataController

    @FocusState private var editorFocused: Bool
    @State private var isDropTargeted = false
    @State private var commandReturnMonitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    AvatarView(account: controller.currentAccount, size: 44)

                    VStack(alignment: .leading, spacing: 7) {
                        RecipientField(controller: controller)

                        if let account = controller.selectedRecentRecipient {
                            HStack(spacing: 6) {
                                AvatarView(account: account, size: 18)
                                    .contextMenu {
                                        ShinigamiEyesMarkMenuItems(handle: account.handle, displayName: account.name)
                                    }
                                Text(account.name)
                                    .font(Theme.inter(12, weight: .semibold))
                                    .shinigamiEyesNameColor(for: account.handle)
                                    .shinigamiEyesMarkContextMenu(for: account)
                                    .lineLimit(1)
                                Text("@\(account.handle)")
                                    .font(Theme.inter(12))
                                    .foregroundColor(Theme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $controller.text)
                        .font(Theme.inter(17))
                        .foregroundColor(Theme.textPrimary)
                        .scrollContentBackground(.hidden)
                        .background(Color.clear)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .focused($editorFocused)

                    if controller.text.isEmpty {
                        Text("Write a message")
                            .font(Theme.inter(17))
                            .foregroundColor(Theme.textSecondary)
                            .padding(.leading, 5)
                            .padding(.top, 1)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                if let error = controller.error {
                    Text(error)
                        .font(Theme.inter(12))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            HStack(spacing: 12) {
                if let status = controller.skeetingStatus {
                    Text(status)
                        .font(Theme.inter(12))
                        .foregroundColor(Theme.textSecondary)
                } else if controller.isSending {
                    Text("Sending…")
                        .font(Theme.inter(12))
                        .foregroundColor(Theme.textSecondary)
                }

                Spacer(minLength: 0)

                Text("\(controller.text.count)")
                    .font(Theme.inter(12, weight: .semibold))
                    .foregroundColor(Theme.textSecondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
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
        .onAppear {
            editorFocused = true
            controller.editorFocused = true
            commandReturnMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let isReturn = event.keyCode == 36 || event.keyCode == 76
                guard controller.editorFocused,
                      flags.contains(.command),
                      isReturn else {
                    return event
                }
                controller.send()
                return nil
            }
            if controller.recentRecipients.isEmpty {
                Task { await live.loadConversations() }
            }
        }
        .onDisappear {
            if let monitor = commandReturnMonitor {
                NSEvent.removeMonitor(monitor)
                commandReturnMonitor = nil
            }
        }
        .onChange(of: editorFocused) { _, newValue in
            controller.editorFocused = newValue
        }
    }
}

private struct RecipientField: View {
    @ObservedObject var controller: DirectMessageController

    var body: some View {
        HStack(spacing: 6) {
            Text("To")
                .font(Theme.inter(13, weight: .semibold))
                .foregroundColor(Theme.textSecondary)

            TextField("Type a handle", text: $controller.recipient)
                .textFieldStyle(.plain)
                .font(Theme.inter(13))
                .foregroundColor(Theme.textPrimary)

            Menu {
                if controller.recentRecipients.isEmpty {
                    Text("No recent conversations")
                } else {
                    ForEach(controller.recentRecipients) { account in
                        Button("@\(account.handle) — \(account.name)") {
                            controller.selectRecipient(account)
                        }
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Recent conversations")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.textPrimary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Theme.chromeSeparator, lineWidth: 1)
        )
    }
}

struct DirectMessageTitlebarButton: View {
    @ObservedObject var controller: DirectMessageController

    var body: some View {
        Button {
            controller.send()
        } label: {
            if controller.isSending {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 72, height: 28)
            } else {
                Text("Send")
                    .font(Theme.inter(13, weight: .bold))
                    .foregroundColor(Theme.accentForeground)
                    .padding(.horizontal, 18)
                    .frame(height: 28)
                    .background(
                        Capsule()
                            .fill(controller.canSend ? Theme.accent : Theme.accent.opacity(0.4))
                    )
            }
        }
        .buttonStyle(.plain)
        .disabled(!controller.canSend)
        .frame(width: 92, height: 32)
    }
}

struct DirectMessageTitlebarActions: View {
    @ObservedObject var controller: DirectMessageController

    var body: some View {
        HStack(spacing: 10) {
            DirectMessageTitlebarButton(controller: controller)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
