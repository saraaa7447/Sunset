import AppKit
import AVFoundation
import AVKit
import SwiftUI

/// Owns one AVPlayer and loops GIF-style media. Inline video starts muted like
/// the timeline and the full-screen viewer keeps normal audio.
final class MediaPlayerModel: ObservableObject {
    let player: AVPlayer

    @Published private(set) var isPlaying = false
    @Published private(set) var didFail = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isMuted: Bool
    @Published var volume: Float = 1
    @Published var isScrubbing = false

    private let loops: Bool
    private var endObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var durationObservation: NSKeyValueObservation?
    private var timeObserver: Any?

    init(url: URL, loops: Bool, muted: Bool) {
        self.loops = loops
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        player.isMuted = muted
        self.isMuted = muted
        self.volume = player.volume
        player.actionAtItemEnd = .pause

        // Never decode video while Sunset is in the background. This covers
        // inline players and the media viewer.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.pause()
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.loops {
                    self.player.seek(to: .zero)
                    self.player.play()
                    self.isPlaying = true
                    self.currentTime = 0
                } else {
                    self.isPlaying = false
                    if self.duration > 0 {
                        self.currentTime = self.duration
                    }
                }
            }
        }

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            DispatchQueue.main.async {
                self?.didFail = true
                self?.isPlaying = false
            }
        }

        durationObservation = item.observe(\.duration, options: [.new, .initial]) { [weak self] item, _ in
            let seconds = item.duration.seconds
            guard seconds.isFinite, seconds > 0 else { return }
            DispatchQueue.main.async {
                self?.duration = seconds
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self] time in
            guard let self, !self.isScrubbing else { return }
            let seconds = time.seconds
            if seconds.isFinite {
                self.currentTime = max(0, seconds)
            }
            if let itemDuration = self.player.currentItem?.duration.seconds,
               itemDuration.isFinite, itemDuration > 0 {
                self.duration = itemDuration
            }
        }
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
        statusObservation?.invalidate()
        durationObservation?.invalidate()
    }

    func play() {
        if duration > 0, currentTime >= duration - 0.1 {
            player.seek(to: .zero)
            currentTime = 0
        }
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func toggle() {
        isPlaying ? pause() : play()
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, duration > 0 ? duration : seconds))
        currentTime = clamped
        let time = CMTime(seconds: clamped, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        player.isMuted = muted
        if !muted && volume == 0 {
            volume = 1
            player.volume = 1
        }
    }

    func toggleMuted() {
        setMuted(!isMuted)
    }

    func setVolume(_ value: Float) {
        let clamped = max(0, min(1, value))
        volume = clamped
        player.volume = clamped
        if clamped == 0 {
            isMuted = true
            player.isMuted = true
        } else if isMuted {
            isMuted = false
            player.isMuted = false
        }
    }
}

/// Keeps at most one inline video decoding at a time, since too many
/// autoplaying GIFs and videos would saturate a core.
@MainActor
final class InlinePlaybackCoordinator {
    static let shared = InlinePlaybackCoordinator()
    private weak var active: MediaPlayerModel?

    private init() {}

    func activate(_ model: MediaPlayerModel) {
        guard active !== model else { return }
        active?.pause()
        active = model
    }

    func deactivate(_ model: MediaPlayerModel) {
        if active === model {
            active = nil
        }
    }

    func pauseAll() {
        active?.pause()
    }
}

private final class PlayerContainerView: NSView {
    let playerLayer = AVPlayerLayer()

    init(videoGravity: AVLayerVideoGravity) {
        super.init(frame: .zero)
        wantsLayer = true
        playerLayer.videoGravity = videoGravity
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer = playerLayer
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }

    /// Display only. Letting the layer view take the mouse hid it from
    /// SwiftUI, so hovering a playing video never showed its controls and
    /// clicks on the picture did nothing.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer
    var videoGravity: AVLayerVideoGravity = .resizeAspectFill

    func makeNSView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView(videoGravity: videoGravity)
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: PlayerContainerView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
        if view.playerLayer.videoGravity.rawValue != videoGravity.rawValue {
            view.playerLayer.videoGravity = videoGravity
        }
    }
}

private func formatPlaybackTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%d:%02d", minutes, secs)
}

struct VideoControlsOverlay: View {
    @ObservedObject var model: MediaPlayerModel
    var compact: Bool = false
    var showsBackground: Bool = true

    var body: some View {
        VStack(spacing: compact ? 4 : 6) {
            if model.duration > 0 {
                Slider(
                    value: Binding(
                        get: { min(model.currentTime, model.duration) },
                        set: { newValue in
                            model.isScrubbing = true
                            model.currentTime = newValue
                        }
                    ),
                    in: 0...max(model.duration, 0.1),
                    onEditingChanged: { editing in
                        model.isScrubbing = editing
                        if !editing {
                            model.seek(to: model.currentTime)
                        }
                    }
                )
                .controlSize(.mini)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white.opacity(0.8))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: compact ? 8 : 10) {
                Button(action: model.toggle) {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: compact ? 12 : 13, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: compact ? 22 : 26, height: compact ? 22 : 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.isPlaying ? "Pause" : "Play")

                if model.duration > 0 {
                    Text("\(formatPlaybackTime(model.currentTime)) / \(formatPlaybackTime(model.duration))")
                        .font(Theme.inter(compact ? 10 : 11, weight: .medium).monospacedDigit())
                        .foregroundColor(.white.opacity(0.9))
                        .fixedSize()
                } else {
                    Text(formatPlaybackTime(model.currentTime))
                        .font(Theme.inter(compact ? 10 : 11, weight: .medium).monospacedDigit())
                        .foregroundColor(.white.opacity(0.9))
                        .fixedSize()
                }

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    Button(action: model.toggleMuted) {
                        Image(systemName: volumeSymbol)
                            .font(.system(size: compact ? 11 : 12, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: compact ? 20 : 22, height: compact ? 20 : 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(model.isMuted ? "Unmute" : "Mute")

                    Slider(
                        value: Binding(
                            get: { model.isMuted ? 0 : Double(model.volume) },
                            set: { model.setVolume(Float($0)) }
                        ),
                        in: 0...1
                    )
                    .frame(width: compact ? 60 : 80)
                    .controlSize(.mini)
                    .help("Volume")
                }
            }
        }
        .padding(.horizontal, compact ? 8 : 10)
        .padding(.vertical, compact ? 6 : 8)
        .background {
            if showsBackground {
                RoundedRectangle(cornerRadius: compact ? 8 : 10, style: .continuous)
                    .fill(.black.opacity(0.55))
            }
        }
    }

    private var volumeSymbol: String {
        if model.isMuted || model.volume == 0 {
            return "speaker.slash.fill"
        }
        if model.volume < 0.34 {
            return "speaker.wave.1.fill"
        }
        if model.volume < 0.67 {
            return "speaker.wave.2.fill"
        }
        return "speaker.wave.3.fill"
    }
}

struct InlineVideoView: View {
    let media: Media
    let width: CGFloat?
    let height: CGFloat
    let onOpen: (() -> Void)?

    @State private var model: MediaPlayerModel?
    @State private var isHovered = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            thumbnail

            if let model {
                InlineVideoSurface(
                    model: model,
                    isHovered: isHovered,
                    videoGravity: width == nil ? .resizeAspectFill : .resizeAspect,
                    isGIF: media.kind == .gif
                )
            } else if media.kind == .gif {
                // The whole box starts a GIF, as it pauses and resumes it.
                playGlyph
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: startPlayback)
                    .help("Play GIF")
            } else {
                Button(action: startPlayback) {
                    playGlyph
                }
                .buttonStyle(.plain)
                .help("Play video")
            }

            // Marks a GIF until it plays; once playing it shows nothing.
            if media.kind == .gif, model == nil {
                Text("GIF")
                    .font(Theme.inter(9, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .frame(height: 19)
                    .background(Capsule().fill(.black.opacity(0.62)))
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        // An AppKit tracking area reports the pointer over the video layer
        // too, which SwiftUI's onHover did not.
        .background(
            HoverTrackingView { hovering in
                if isHovered != hovering { isHovered = hovering }
            }
        )
        .overlay(alignment: .topTrailing) {
            if let onOpen {
                Button(action: onOpen) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(.black.opacity(0.55)))
                }
                .buttonStyle(.plain)
                .padding(8)
                .opacity(isHovered ? 1 : 0)
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .help("Open video")
            }
        }
        .onDisappear {
            stopAndRelease()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                stopAndRelease()
            }
        }
        .onChange(of: media.id) {
            stopAndRelease()
        }
    }

    private var thumbnail: some View {
        Group {
            if let thumbnail = media.url {
                CachedAsyncImage(url: thumbnail) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .aspectRatio(contentMode: width == nil ? .fill : .fit)
                    } else {
                        Color.black
                    }
                }
            } else {
                Color.black
            }
        }
    }

    private var playGlyph: some View {
        Image(systemName: "play.fill")
            .font(.system(size: 22, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: 56, height: 56)
            .background(Circle().fill(.black.opacity(0.58)))
    }

    @MainActor
    private func startPlayback() {
        guard let url = media.playbackURL else { return }
        let model = MediaPlayerModel(
            url: url,
            loops: media.kind == .gif,
            muted: true
        )
        self.model = model
        InlinePlaybackCoordinator.shared.activate(model)
        model.play()
    }

    @MainActor
    private func stopAndRelease() {
        guard let model else { return }
        model.pause()
        InlinePlaybackCoordinator.shared.deactivate(model)
        self.model = nil
    }
}

/// The playing state of an inline video. It observes the player, so the
/// controls follow play, pause and the end of the video, not just hover.
private struct InlineVideoSurface: View {
    @ObservedObject var model: MediaPlayerModel
    let isHovered: Bool
    let videoGravity: AVLayerVideoGravity
    /// GIFs show no controls or play button: clicking pauses and resumes.
    let isGIF: Bool

    private var showsControls: Bool {
        !isGIF && (isHovered || !model.isPlaying || model.isScrubbing)
    }

    var body: some View {
        ZStack {
            PlayerLayerView(player: model.player, videoGravity: videoGravity)
                .contentShape(Rectangle())
                // Clicking the picture plays and pauses, like the media viewer.
                .onTapGesture {
                    guard !model.didFail else { return }
                    model.toggle()
                }

            if model.didFail {
                VStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 24, weight: .light))
                    Text("Video unavailable")
                        .font(Theme.inter(12, weight: .semibold))
                }
                .foregroundColor(.white.opacity(0.8))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.55))
            } else if !isGIF, !model.isPlaying, !isHovered {
                Button(action: model.play) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(.black.opacity(0.58)))
                }
                .buttonStyle(.plain)
                .help("Play video")
            }
        }
        .overlay(alignment: .bottom) {
            if showsControls, !model.didFail {
                VideoControlsOverlay(model: model, compact: true)
                    .padding(8)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: showsControls)
    }
}

struct ViewerVideoView: View {
    let media: Media

    @StateObject private var model: MediaPlayerModel

    init(media: Media) {
        self.media = media
        _model = StateObject(
            wrappedValue: MediaPlayerModel(
                url: media.playbackURL!,
                loops: media.kind == .gif,
                muted: false
            )
        )
    }

    var body: some View {
        ZStack {
            Color.black

            if !model.didFail {
                PlayerLayerView(player: model.player, videoGravity: .resizeAspect)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if model.didFail {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 34, weight: .light))
                    Text("Video unavailable")
                        .font(Theme.inter(14, weight: .semibold))
                }
                .foregroundColor(.white.opacity(0.8))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            // GIFs play without controls; clicking pauses and resumes.
            if !model.didFail, media.kind != .gif {
                VStack(spacing: 0) {
                    VideoControlsOverlay(model: model)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 18)
                        .padding(.top, 10)
                }
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.35), .black.opacity(0.7)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                )
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !model.didFail else { return }
            model.toggle()
        }
        .onAppear {
            model.play()
        }
        .onDisappear {
            model.pause()
        }
    }
}
