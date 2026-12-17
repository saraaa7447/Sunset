import AppKit
import SwiftUI
import VisionKit

@MainActor
final class ImageViewerModel: ObservableObject {
    @Published var selectedIndex: Int
    @Published var transitionEdge: Edge = .trailing
    let mediaCount: Int

    init(initialIndex: Int, mediaCount: Int) {
        self.mediaCount = max(0, mediaCount)
        let upper = max(0, self.mediaCount - 1)
        self.selectedIndex = min(max(0, initialIndex), upper)
    }

    func showPrevious() {
        guard mediaCount > 0 else { return }
        transitionEdge = .leading
        selectedIndex = selectedIndex > 0 ? selectedIndex - 1 : mediaCount - 1
    }

    func showNext() {
        guard mediaCount > 0 else { return }
        transitionEdge = .trailing
        selectedIndex = selectedIndex < mediaCount - 1 ? selectedIndex + 1 : 0
    }
}

private enum ZoomCommandAction: Equatable {
    case zoomIn
    case zoomOut
    case reset
}

private struct ZoomCommand: Equatable {
    let action: ZoomCommandAction
    let id: UUID

    init(_ action: ZoomCommandAction) {
        self.action = action
        self.id = UUID()
    }
}

struct ImageViewerView: View {
    let skeet: Skeet
    @ObservedObject var model: ImageViewerModel
    private let onSelect: ((Int) -> Void)?
    private let showsPostActions: Bool

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var windows: WindowCoordinator

    @State private var isHovering = false
    @State private var isSensitiveRevealed = false
    @State private var isZoomed = false
    @State private var zoomCommand: ZoomCommand?

    init(
        skeet: Skeet,
        model: ImageViewerModel,
        showsPostActions: Bool = true,
        onSelect: ((Int) -> Void)? = nil
    ) {
        self.skeet = skeet
        self.model = model
        self.showsPostActions = showsPostActions
        self.onSelect = onSelect
    }

    private var currentSkeet: Skeet {
        store.skeet(withID: skeet.id) ?? skeet
    }

    private var media: [Media] {
        currentSkeet.media
    }

    private var currentMedia: Media? {
        guard !media.isEmpty else { return nil }
        return media[min(max(0, model.selectedIndex), media.count - 1)]
    }

    private var currentSourceURL: URL? {
        currentMedia?.playbackURL ?? currentMedia?.url
    }

    private var requiresSensitiveWarning: Bool {
        currentSkeet.isSensitive || currentMedia?.isSensitive == true
    }

    private var canZoomImage: Bool {
        guard let media = currentMedia else { return false }
        return !media.isPlayable && !(requiresSensitiveWarning && !isSensitiveRevealed)
    }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if let media = currentMedia {
                if requiresSensitiveWarning && !isSensitiveRevealed {
                    SensitiveMediaCover(height: 420) {
                        isSensitiveRevealed = true
                    }
                    .frame(maxWidth: 560)
                    .padding(32)
                    .transition(.opacity)
                } else {
                    mediaContent(media)
                        .id(media.id)
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: model.transitionEdge),
                                removal: .move(edge: model.transitionEdge == .trailing ? .leading : .trailing)
                            )
                        )
                }
            } else {
                emptyState
            }

            ViewerHoverControls(
                skeet: currentSkeet,
                media: media,
                currentMedia: currentMedia,
                selectedIndex: model.selectedIndex,
                canZoom: canZoomImage,
                isZoomed: isZoomed,
                showsPostActions: showsPostActions,
                onZoomIn: { zoomCommand = ZoomCommand(.zoomIn) },
                onZoomOut: { zoomCommand = ZoomCommand(.zoomOut) },
                onResetZoom: { zoomCommand = ZoomCommand(.reset) },
                onSave: { if let media = currentMedia { MediaDownload.save(media) } },
                onOpenOriginal: { if let url = currentSourceURL { NSWorkspace.shared.open(url) } },
                onPrevious: { model.showPrevious() },
                onNext: { model.showNext() }
            )
            .opacity(isHovering ? 1 : 0)
            .allowsHitTesting(isHovering)

        }
        .ignoresSafeArea()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .background(
            HoverTrackingView { hovering in
                guard isHovering != hovering else { return }
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovering = hovering
                }
            }
        )
        .background(
            ImageViewerSwipeMonitor(
                isEnabled: media.count > 1
                    && !(requiresSensitiveWarning && !isSensitiveRevealed)
                    && !isZoomed,
                onPrevious: { model.showPrevious() },
                onNext: { model.showNext() }
            )
            .frame(width: 0, height: 0)
        )
        .contentShape(Rectangle())
        .contextMenu {
            if let media = currentMedia,
               media.url != nil || media.playbackURL != nil {
                Button(MediaDownload.menuTitle(for: media)) {
                    MediaDownload.save(media)
                }
            }

            if canCopyCurrentPhoto {
                Button("Copy Photo") {
                    copyCurrentPhoto()
                }
            }

        }
        .animation(.easeOut(duration: 0.18), value: isHovering)
        .animation(.easeInOut(duration: 0.25), value: model.selectedIndex)
        .focusable()
        .focusEffectDisabled()
        .onExitCommand {
            windows.closeKeyImageViewer()
        }
        .onMoveCommand { direction in
            switch direction {
            case .left:
                model.showPrevious()
            case .right:
                model.showNext()
            default:
                break
            }
        }
        .onChange(of: model.selectedIndex) {
            isSensitiveRevealed = false
            isZoomed = false
            onSelect?(model.selectedIndex)
        }
        .onChange(of: currentSkeet.id) {
            isSensitiveRevealed = false
            isZoomed = false
        }
        .onChange(of: currentMedia?.id) {
            isZoomed = false
        }
        .onAppear {
            onSelect?(model.selectedIndex)
        }
    }

    private var canCopyCurrentPhoto: Bool {
        guard let media = currentMedia else { return false }
        guard !media.isPlayable else { return false }
        guard !(requiresSensitiveWarning && !isSensitiveRevealed) else { return false }
        return media.url != nil
    }

    private func copyCurrentPhoto() {
        guard let url = currentMedia?.url else { return }
        if let image = ImageCache.image(for: url) {
            writeImageToPasteboard(image)
            return
        }

        Task { @MainActor in
            guard let loaded = await ImageLoader.shared.image(for: url) else { return }
            writeImageToPasteboard(loaded.image)
        }
    }

    private func writeImageToPasteboard(_ image: NSImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }

    @ViewBuilder
    private func mediaContent(_ media: Media) -> some View {
        if media.isPlayable, media.playbackURL != nil {
            ViewerVideoView(media: media)
        } else {
            imageContent(media)
        }
    }

    @ViewBuilder
    private func imageContent(_ media: Media) -> some View {
        if let url = media.url {
            ZoomablePhotoView(
                media: media,
                url: url,
                isZoomed: $isZoomed,
                command: $zoomCommand,
                isEnabled: canZoomImage,
                customMenuItems: { analysis in
                    var items: [NSMenuItem] = []
                    if media.url != nil || media.playbackURL != nil {
                        items.append(
                            MenuActionTarget.item(
                                title: MediaDownload.menuTitle(for: media),
                                systemImage: "square.and.arrow.down"
                            ) {
                                MediaDownload.save(media)
                            }
                        )
                    }
                    if canCopyCurrentPhoto {
                        items.append(
                            MenuActionTarget.item(title: "Copy Photo", systemImage: "doc.on.doc") {
                                copyCurrentPhoto()
                            }
                        )
                    }
                    if let transcript = analysis?.transcript, !transcript.isEmpty {
                        if !items.isEmpty { items.append(.separator()) }
                        items.append(
                            MenuActionTarget.item(title: "Copy Recognized Text", systemImage: "text.viewfinder") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(transcript, forType: .string)
                            }
                        )
                    }
                    return items
                }
            )
        } else {
            placeholder(for: media)
        }
    }

    private func placeholder(for media: Media) -> some View {
        ZStack {
            LinearGradient(
                colors: [media.color, media.color.opacity(0.55)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Image(systemName: media.symbolName)
                .font(.system(size: 96, weight: .regular))
                .foregroundColor(.white.opacity(0.92))

            if let caption = media.caption, !caption.isEmpty {
                VStack {
                    Spacer()
                    Text(caption)
                        .font(Theme.inter(18, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            LinearGradient(
                                colors: [.black.opacity(0.55), .clear],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        )
                }
            }
        }
        .aspectRatio(16.0 / 10.0, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo")
                .font(.system(size: 54, weight: .regular))
                .foregroundColor(.white.opacity(0.6))
            Text("Media unavailable")
                .font(Theme.inter(15, weight: .semibold))
                .foregroundColor(.white.opacity(0.8))
        }
    }
}

private struct ViewerHoverControls: View {
    let skeet: Skeet
    let media: [Media]
    let currentMedia: Media?
    let selectedIndex: Int
    let canZoom: Bool
    let isZoomed: Bool
    let showsPostActions: Bool
    let onZoomIn: () -> Void
    let onZoomOut: () -> Void
    let onResetZoom: () -> Void
    let onSave: () -> Void
    let onOpenOriginal: () -> Void
    let onPrevious: () -> Void
    let onNext: () -> Void

    private var currentSourceURL: URL? {
        currentMedia?.playbackURL ?? currentMedia?.url
    }

    var body: some View {
        ZStack {
            topControls
            navigationControls
            if !(currentMedia?.isPlayable == true) {
                VStack {
                    Spacer()
                    statusBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
    }

    private var topControls: some View {
        VStack {
            HStack(spacing: 8) {
                Spacer()

                if media.count > 1 {
                    Text("\(selectedIndex + 1) / \(media.count)")
                        .font(Theme.inter(11, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .frame(height: 30)
                        .background(Capsule().fill(.black.opacity(0.55)))
                }

                if canZoom {
                    controlButton("arrow.up.left.and.down.right.magnifyingglass", help: "Reset zoom", action: onResetZoom)
                        .opacity(isZoomed ? 1 : 0)
                        .disabled(!isZoomed)
                        .allowsHitTesting(isZoomed)
                    controlButton("minus.magnifyingglass", help: "Zoom out", action: onZoomOut)
                    controlButton("plus.magnifyingglass", help: "Zoom in", action: onZoomIn)
                }

                if currentMedia != nil, (currentMedia?.url != nil || currentMedia?.playbackURL != nil) {
                    controlButton("arrow.down.to.line", help: "Save media", action: onSave)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)

            Spacer()
        }
    }

    private var navigationControls: some View {
        HStack {
            if selectedIndex > 0 {
                controlButton("chevron.left", help: "Previous media", action: onPrevious)
            }

            Spacer()

            if selectedIndex < media.count - 1 {
                controlButton("chevron.right", help: "Next media", action: onNext)
            }
        }
        .padding(.horizontal, 18)
    }

    private func controlButton(
        _ symbol: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 32, height: 32)
                .background(Circle().fill(.black.opacity(0.55)))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                AvatarView(account: skeet.author, size: 36)
                    .contextMenu {
                        ShinigamiEyesMarkMenuItems(handle: skeet.author.handle, displayName: skeet.author.name)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(skeet.author.name)
                            .font(Theme.inter(14, weight: .bold))
                            .foregroundColor(.white)
                            .shinigamiEyesNameColor(for: skeet.author.handle, fallback: .white)
                            .shinigamiEyesMarkContextMenu(for: skeet.author)
                            .lineLimit(1)

                        if skeet.author.isVerified {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 12))
                                .foregroundColor(Theme.accent)
                        }

                        Text("@\(skeet.author.handle)")
                            .font(Theme.inter(13))
                            .foregroundColor(.white.opacity(0.65))
                            .lineLimit(1)

                        Text("· \(shortRelativeTime(from: skeet.date))")
                            .font(Theme.inter(12))
                            .foregroundColor(.white.opacity(0.5))
                            .fixedSize()
                    }

                    SkeetBodyText(
                        text: skeet.displayText,
                        font: Theme.inter(13),
                        color: .white.opacity(0.88),
                        lineSpacing: 2,
                        lineLimit: 2,
                        linkFacets: skeet.linkFacets
                    )

                    if let altText = currentMedia?.altText, !altText.isEmpty {
                        Text("Alt text: \(altText)")
                            .font(Theme.inter(12))
                            .foregroundColor(.white.opacity(0.66))
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }

                Spacer(minLength: 0)

                if let url = currentSourceURL {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.right.square")
                            Text("Open Original")
                        }
                        .font(Theme.inter(12, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(
                            Capsule().fill(Color.white.opacity(0.12))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if showsPostActions {
                SkeetActionRow(skeet: skeet)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.94), .black.opacity(0.72)],
                startPoint: .bottom,
                endPoint: .top
            )
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.1))
                .frame(height: 1)
        }
    }
}

@MainActor
private final class LiveTextImageModel: ObservableObject {
    @Published var nsImage: NSImage?
    @Published var analysis: ImageAnalysis?
    @Published var failed = false
    private var analysisTask: Task<Void, Never>?
    private var analyzedURL: URL?

    func load(url: URL) {
        if analyzedURL == url, (nsImage != nil || failed) { return }
        analyzedURL = url
        analysisTask?.cancel()
        analysis = nil
        failed = false

        if let cached = ImageCache.image(for: url) {
            nsImage = cached
            analyze(image: cached, url: url)
            return
        }

        nsImage = nil
        analysisTask = Task {
            let loaded = await ImageLoader.shared.image(for: url)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.analyzedURL == url else { return }
                if let image = loaded?.image {
                    self.nsImage = image
                    self.analyze(image: image, url: url)
                } else {
                    self.failed = true
                }
            }
        }
    }

    private func analyze(image: NSImage, url: URL) {
        guard ImageAnalyzer.isSupported else { return }
        analysisTask?.cancel()
        let sendableImage = SendableImage(image: image)
        analysisTask = Task {
            let analyzer = ImageAnalyzer()
            let configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode])
            do {
                let result = try await analyzer.analyze(
                    sendableImage.image,
                    orientation: .up,
                    configuration: configuration
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.analyzedURL == url else { return }
                    self.analysis = result
                }
            } catch {
                // Ignore failures, some images cannot be analyzed.
            }
        }
    }

    func cancel() {
        analysisTask?.cancel()
        analysisTask = nil
    }
}

private final class MenuActionTarget: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func run() {
        handler()
    }

    static func item(
        title: String,
        systemImage: String? = nil,
        action: @escaping () -> Void
    ) -> NSMenuItem {
        let target = MenuActionTarget(action)
        let item = NSMenuItem(title: title, action: #selector(run), keyEquivalent: "")
        item.target = target
        item.representedObject = target
        if let systemImage, let image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) {
            item.image = image
        }
        return item
    }
}

private final class OverlayMenuDelegate: NSObject, NSMenuDelegate {
    var provider: ((ImageAnalysis?) -> [NSMenuItem])?
    var analysis: ImageAnalysis?

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for item in provider?(analysis) ?? [] {
            menu.addItem(item)
        }
    }
}

private struct LiveTextImageView: NSViewRepresentable {
    let image: NSImage
    let analysis: ImageAnalysis?
    let isInteractive: Bool
    let customMenuItems: (ImageAnalysis?) -> [NSMenuItem]

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true

        let imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let overlay = ImageAnalysisOverlayView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.preferredInteractionTypes = .automatic
        overlay.trackingImageView = imageView

        let menu = NSMenu()
        let menuDelegate = OverlayMenuDelegate()
        menuDelegate.provider = customMenuItems
        menuDelegate.analysis = analysis
        menu.delegate = menuDelegate
        overlay.menu = menu

        container.addSubview(imageView)
        container.addSubview(overlay)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: container.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: imageView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
        ])

        context.coordinator.imageView = imageView
        context.coordinator.overlay = overlay
        context.coordinator.menuDelegate = menuDelegate
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let imageView = context.coordinator.imageView,
              let overlay = context.coordinator.overlay else { return }
        if imageView.image != image {
            imageView.image = image
        }
        if (overlay.analysis as AnyObject?) !== (analysis as AnyObject?) {
            overlay.analysis = analysis
        }
        context.coordinator.menuDelegate?.provider = customMenuItems
        context.coordinator.menuDelegate?.analysis = analysis
        let wantsInteraction = isInteractive && analysis != nil
        let desired: ImageAnalysisOverlayView.InteractionTypes = wantsInteraction ? .automatic : []
        if overlay.preferredInteractionTypes != desired {
            overlay.preferredInteractionTypes = desired
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        weak var imageView: NSImageView?
        weak var overlay: ImageAnalysisOverlayView?
        var menuDelegate: OverlayMenuDelegate?
    }
}

@MainActor
private final class ZoomState: ObservableObject {
    @Published var scale: CGFloat = 1
    @Published var offset: CGSize = .zero
    var lastScale: CGFloat = 1
    var lastOffset: CGSize = .zero

    var isZoomed: Bool { scale > 1.01 }

    func reset(animated: Bool) {
        let updates = {
            self.scale = 1
            self.offset = .zero
            self.lastScale = 1
            self.lastOffset = .zero
        }
        if animated {
            withAnimation(.easeInOut(duration: 0.2)) {
                updates()
            }
        } else {
            updates()
        }
    }
}

private final class EnabledBox {
    var isEnabled: Bool = false
}

private struct ZoomablePhotoView: View {
    let media: Media
    let url: URL
    @Binding var isZoomed: Bool
    @Binding var command: ZoomCommand?
    let isEnabled: Bool
    let customMenuItems: (ImageAnalysis?) -> [NSMenuItem]

    @StateObject private var state = ZoomState()
    @StateObject private var liveText = LiveTextImageModel()
    @State private var scrollMonitor: Any?
    @State private var smartZoomMonitor: Any?
    @State private var hostWindow: NSWindow?
    @State private var enabledBox = EnabledBox()

    var body: some View {
        let _ = { enabledBox.isEnabled = isEnabled }()
        return Group {
            if let nsImage = liveText.nsImage {
                LiveTextImageView(
                    image: nsImage,
                    analysis: liveText.analysis,
                    isInteractive: !state.isZoomed,
                    customMenuItems: customMenuItems
                )
                .aspectRatio(
                    nsImage.size.width / max(nsImage.size.height, 1),
                    contentMode: .fit
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scaleEffect(state.scale)
                .offset(state.offset)
                .gesture(imageMagnificationGesture)
                .simultaneousGesture(imagePanGesture)
                .onTapGesture(count: 2) {
                    toggleZoom()
                }
                .background(
                    WindowAccessor { window in
                        if hostWindow !== window {
                            hostWindow = window
                        }
                    }
                    .frame(width: 0, height: 0)
                )
            } else if liveText.failed {
                placeholder(for: media)
            } else {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            liveText.load(url: url)
        }
        .onAppear {
            enabledBox.isEnabled = isEnabled
            installEventMonitorsIfNeeded()
        }
        .onChange(of: state.scale) { _, _ in
            syncZoomed()
        }
        .onChange(of: command) { _, newValue in
            guard let newValue else { return }
            apply(command: newValue.action)
            command = nil
        }
        .onChange(of: isEnabled) { _, enabled in
            enabledBox.isEnabled = enabled
            if !enabled {
                state.reset(animated: false)
                syncZoomed()
            }
        }
        .onChange(of: hostWindow) { _, _ in
            installEventMonitorsIfNeeded()
        }
        .onDisappear {
            liveText.cancel()
            removeEventMonitors()
        }
    }

    private var imageMagnificationGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                let delta = value / state.lastScale
                state.lastScale = value
                let next = min(max(1, state.scale * delta), 8)
                state.scale = next
                if next <= 1 {
                    state.offset = .zero
                    state.lastOffset = .zero
                }
                syncZoomed()
            }
            .onEnded { _ in
                state.lastScale = 1
                if state.scale <= 1.01 {
                    state.reset(animated: true)
                } else {
                    state.lastOffset = state.offset
                }
                syncZoomed()
            }
    }

    private var imagePanGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard state.scale > 1.01 else { return }
                state.offset = CGSize(
                    width: state.lastOffset.width + value.translation.width,
                    height: state.lastOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                if state.scale <= 1.01 {
                    state.reset(animated: true)
                } else {
                    state.lastOffset = state.offset
                }
                syncZoomed()
            }
    }

    private func toggleZoom() {
        guard isEnabled else { return }
        if state.scale > 1.01 {
            state.reset(animated: true)
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                state.scale = 2
                state.offset = .zero
                state.lastScale = 1
                state.lastOffset = .zero
            }
        }
        syncZoomed()
    }

    private func apply(command: ZoomCommandAction) {
        guard isEnabled else { return }
        switch command {
        case .zoomIn:
            let next = min(state.scale * 1.25, 8)
            withAnimation(.easeInOut(duration: 0.15)) {
                state.scale = next
                if next <= 1.01 {
                    state.offset = .zero
                    state.lastOffset = .zero
                } else {
                    state.lastOffset = state.offset
                }
                state.lastScale = 1
            }
        case .zoomOut:
            let next = max(state.scale / 1.25, 1)
            if next <= 1.01 {
                state.reset(animated: true)
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    state.scale = next
                    state.lastOffset = state.offset
                    state.lastScale = 1
                }
            }
        case .reset:
            state.reset(animated: true)
        }
        syncZoomed()
    }

    private func syncZoomed() {
        let zoomed = state.isZoomed
        if isZoomed != zoomed {
            isZoomed = zoomed
        }
    }

    private func installEventMonitorsIfNeeded() {
        guard let window = hostWindow else { return }

        if scrollMonitor == nil {
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
                [weak window, weak state, weak enabledBox] event in
                guard let window, let state, let enabledBox else { return event }
                guard enabledBox.isEnabled else { return event }
                guard let eventWindow = event.window, eventWindow === window else {
                    return event
                }
                guard eventWindow.isKeyWindow || eventWindow.isMainWindow else {
                    return event
                }
                guard event.modifierFlags.intersection(
                    [.command, .option, .control, .shift]
                ).isEmpty else {
                    return event
                }

                let precise = event.hasPreciseScrollingDeltas
                let deltaX = precise
                    ? event.scrollingDeltaX
                    : event.scrollingDeltaX * 10
                let deltaY = precise
                    ? event.scrollingDeltaY
                    : event.scrollingDeltaY * 10

                // Mouse wheel: zoom. Trackpad: pan when zoomed, vertical scroll
                // zooms when not zoomed.
                if !precise {
                    guard abs(deltaY) > 0.01 else { return event }
                    let factor = exp(deltaY * 0.012)
                    let next = min(max(1, state.scale * factor), 8)
                    if next <= 1.01 {
                        state.reset(animated: false)
                    } else {
                        state.scale = next
                        state.lastOffset = state.offset
                        state.lastScale = 1
                    }
                    return nil
                }

                if state.isZoomed {
                    guard abs(deltaX) > 0.01 || abs(deltaY) > 0.01 else {
                        return event
                    }
                    state.offset = CGSize(
                        width: state.offset.width + deltaX,
                        height: state.offset.height + deltaY
                    )
                    state.lastOffset = state.offset
                    state.lastScale = 1
                    return nil
                }

                // Horizontal swipes belong to the viewer, while a mostly
                // vertical scroll still zooms.
                guard abs(deltaY) > abs(deltaX) * 1.2,
                      abs(deltaY) > 0.01 else {
                    return event
                }

                let factor = exp(deltaY * 0.01)
                let next = min(max(1, state.scale * factor), 8)
                if next <= 1.01 {
                    state.reset(animated: false)
                } else {
                    state.scale = next
                    state.lastOffset = state.offset
                    state.lastScale = 1
                }
                return nil
            }
        }

        if smartZoomMonitor == nil {
            smartZoomMonitor = NSEvent.addLocalMonitorForEvents(
                matching: .smartMagnify
            ) { [weak window, weak state, weak enabledBox] event in
                guard let window, let state, let enabledBox else { return event }
                guard enabledBox.isEnabled else { return event }
                guard let eventWindow = event.window, eventWindow === window else {
                    return event
                }
                guard eventWindow.isKeyWindow || eventWindow.isMainWindow else {
                    return event
                }

                if state.isZoomed {
                    state.reset(animated: true)
                    return nil
                }

                guard let contentView = window.contentView else { return event }
                let location = contentView.convert(
                    event.locationInWindow,
                    from: nil
                )
                let center = NSPoint(
                    x: contentView.bounds.midX,
                    y: contentView.bounds.midY
                )
                let maxX = max(1, contentView.bounds.width / 2)
                let maxY = max(1, contentView.bounds.height / 2)
                let x = min(max(location.x - center.x, -maxX), maxX)
                let y = min(max(center.y - location.y, -maxY), maxY)
                let target = CGSize(width: -x, height: -y)

                withAnimation(.easeInOut(duration: 0.2)) {
                    state.scale = 2
                    state.offset = target
                    state.lastScale = 1
                    state.lastOffset = target
                }
                return nil
            }
        }
    }

    private func removeEventMonitors() {
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMonitor = nil
        }
        if let monitor = smartZoomMonitor {
            NSEvent.removeMonitor(monitor)
            smartZoomMonitor = nil
        }
    }

    private func placeholder(for media: Media) -> some View {
        ZStack {
            LinearGradient(
                colors: [media.color, media.color.opacity(0.55)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Image(systemName: media.symbolName)
                .font(.system(size: 96, weight: .regular))
                .foregroundColor(.white.opacity(0.92))

            if let caption = media.caption, !caption.isEmpty {
                VStack {
                    Spacer()
                    Text(caption)
                        .font(Theme.inter(18, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            LinearGradient(
                                colors: [.black.opacity(0.55), .clear],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        )
                }
            }
        }
        .aspectRatio(16.0 / 10.0, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ImageViewerSwipeMonitor: NSViewRepresentable {
    var isEnabled: Bool
    var onPrevious: () -> Void
    var onNext: () -> Void

    func makeNSView(context: Context) -> SwipeMonitorView {
        let view = SwipeMonitorView()
        view.isEnabled = isEnabled
        view.onPrevious = onPrevious
        view.onNext = onNext
        return view
    }

    func updateNSView(_ nsView: SwipeMonitorView, context: Context) {
        nsView.isEnabled = isEnabled
        nsView.onPrevious = onPrevious
        nsView.onNext = onNext
    }
}

private final class SwipeMonitorView: NSView {
    var isEnabled = false
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?

    private var monitor: Any?
    private var distanceX: CGFloat = 0
    private var distanceY: CGFloat = 0
    private var isTracking = false
    private var didTrigger = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeMonitor()
        } else {
            installMonitorIfNeeded()
        }
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
            [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        reset()
    }

    /// A horizontal two-finger swipe moves between media while the photo is
    /// not zoomed. Zoomed photos use the same scroll for panning instead.
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard isEnabled else {
            reset()
            return event
        }
        guard let window, event.window === window else { return event }
        guard window.isKeyWindow || window.isMainWindow else { return event }
        guard event.hasPreciseScrollingDeltas else { return event }

        let phase = event.phase
        let momentum = event.momentumPhase

        if phase.contains(.began)
            || phase.contains(.mayBegin)
            || momentum.contains(.began) {
            begin()
        }

        guard isTracking else { return event }

        if phase.contains(.cancelled) || momentum.contains(.cancelled) {
            reset()
            return event
        }

        if didTrigger {
            if isFinished(phase: phase, momentum: momentum) {
                reset()
            }
            return nil
        }

        guard event.modifierFlags.intersection(
            [.command, .option, .control, .shift]
        ).isEmpty else {
            reset()
            return event
        }

        distanceX += event.scrollingDeltaX
        distanceY += event.scrollingDeltaY

        let horizontal = abs(distanceX)
        let vertical = abs(distanceY)
        guard horizontal >= 60, horizontal > vertical * 1.5 else {
            if isFinished(phase: phase, momentum: momentum) {
                reset()
            }
            return event
        }

        didTrigger = true
        if distanceX > 0 {
            onPrevious?()
        } else {
            onNext?()
        }
        return nil
    }

    private func begin() {
        distanceX = 0
        distanceY = 0
        didTrigger = false
        isTracking = true
    }

    private func reset() {
        distanceX = 0
        distanceY = 0
        isTracking = false
        didTrigger = false
    }

    private func isFinished(
        phase: NSEvent.Phase,
        momentum: NSEvent.Phase
    ) -> Bool {
        if phase.contains(.ended) || phase.contains(.cancelled) {
            return true
        }
        if momentum.contains(.ended) || momentum.contains(.cancelled) {
            return true
        }
        return phase.isEmpty && momentum.isEmpty
    }
}

private struct WindowAccessor: NSViewRepresentable {
    var onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            onResolve(view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            onResolve(nsView?.window)
        }
    }
}
