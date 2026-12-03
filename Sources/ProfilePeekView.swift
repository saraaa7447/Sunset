import AppKit
import SwiftUI

/// One local monitor serves every peekable avatar. A monitor per avatar would
/// leak as rows are recycled.
@MainActor
final class ProfilePeekMonitor {
    static let shared = ProfilePeekMonitor()

    private final class WeakTarget {
        weak var view: PeekTargetNSView?
        init(_ view: PeekTargetNSView) { self.view = view }
    }

    private var targets: [WeakTarget] = []
    private var eventMonitor: Any?
    private var didFireStageTwo = false

    func register(_ view: PeekTargetNSView) {
        targets.removeAll { $0.view == nil || $0.view === view }
        targets.append(WeakTarget(view))
        installIfNeeded()
    }

    func unregister(_ view: PeekTargetNSView) {
        targets.removeAll { $0.view == nil || $0.view === view }
    }

    private func installIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.pressure, .keyDown]) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .keyDown:
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard flags.contains([.command, .control]),
                      event.charactersIgnoringModifiers?.lowercased() == "d",
                      let target = self.hoveredTarget() else { return event }
                self.didFireStageTwo = false
                DispatchQueue.main.async { target.onActivate?() }
                return nil
            case .pressure:
                self.handlePressure(event)
                return event
            default:
                return event
            }
        }
    }

    private func hoveredTarget() -> PeekTargetNSView? {
        targets.compactMap(\.view).first { isMouseInside($0) }
    }

    private func isMouseInside(_ view: PeekTargetNSView) -> Bool {
        guard let window = view.window else { return false }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return view.bounds.contains(point)
    }

    private func handlePressure(_ event: NSEvent) {
        guard let target = hoveredTarget() else {
            if event.stage == 0 { didFireStageTwo = false }
            return
        }
        if event.stage >= 2 {
            if !didFireStageTwo {
                didFireStageTwo = true
                target.onActivate?()
            }
        } else if event.stage == 0 {
            didFireStageTwo = false
        }
    }
}

final class PeekTargetNSView: NSView {
    var onActivate: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryDeepClick)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Let SwiftUI clicks and context menus underneath work. The shared local
    // monitor handles force-click and the keyboard shortcut.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func quickLook(with event: NSEvent) { onActivate?() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        Task { @MainActor in
            if window == nil { ProfilePeekMonitor.shared.unregister(self) }
        }
    }
}

struct ForceClickDetector: NSViewRepresentable {
    var onForceClick: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PeekTargetNSView {
        let view = PeekTargetNSView()
        context.coordinator.configure(view, onForceClick: onForceClick)
        return view
    }

    func updateNSView(_ nsView: PeekTargetNSView, context: Context) {
        context.coordinator.configure(nsView, onForceClick: onForceClick)
    }

    static func dismantleNSView(_ nsView: PeekTargetNSView, coordinator: Coordinator) {
        Task { @MainActor in ProfilePeekMonitor.shared.unregister(nsView) }
    }

    final class Coordinator {
        var onForceClick: () -> Void = {}
        private weak var registeredView: PeekTargetNSView?

        func configure(_ view: PeekTargetNSView, onForceClick: @escaping () -> Void) {
            self.onForceClick = onForceClick
            view.onActivate = { [weak self] in self?.onForceClick() }
            guard registeredView !== view else { return }
            if let old = registeredView {
                Task { @MainActor in ProfilePeekMonitor.shared.unregister(old) }
            }
            registeredView = view
            Task { @MainActor in ProfilePeekMonitor.shared.register(view) }
        }
    }
}

/// Shared by the profile header and the peek popover so wording cannot drift.
func followersYouKnowSummary(_ accounts: [Account]) -> String {
    guard let first = accounts.first?.name else { return "" }
    if accounts.count == 1 { return "Followed by \(first)" }
    if accounts.count == 2 { return "Followed by \(first) and \(accounts[1].name)" }
    return "Followed by \(first) and \(max(accounts.count - 1, 1)) others you follow"
}

struct ProfilePeekPopover: View {
    let account: Account

    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel

    @State private var followedBy: [Account] = []
    @State private var headerAccount: Account?

    private var current: Account {
        headerAccount ?? store.profileAccount(for: account.handle) ?? account
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                profileBanner
                    .frame(height: 72)
                    .clipped()
                AvatarView(account: current, size: 44, enablePeek: false)
                    .overlay(Circle().stroke(Theme.contentBackground, lineWidth: 2))
                    .offset(x: 12, y: 22)
            }
            .padding(.bottom, 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(current.name)
                        .font(Theme.inter(14, weight: .bold))
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(1)
                    if current.isVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.accent)
                    }
                }

                HStack(spacing: 6) {
                    Text("@\(current.handle)")
                        .font(Theme.inter(12))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)

                    if current.followsYou {
                        FollowsYouBadge(isMutual: current.isFollowing)
                    }
                }

                if !current.bio.isEmpty {
                    Text(current.bio.decodedHTMLEntities)
                        .font(Theme.inter(12))
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 12) {
                    stat(value: current.following, label: "Following")
                    stat(value: current.followers, label: "Followers")
                }
                .padding(.top, 2)

                if !followedBy.isEmpty {
                    followedByRow
                }
            }
            .padding(.top, 8)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .frame(width: 300)
        .background(Theme.contentBackground)
        .task(id: account.handle.lowercased()) {
            let fetched = await live.loadProfileHeader(handle: account.handle)
            guard !Task.isCancelled else { return }
            if let fetched { headerAccount = fetched }

            let resolved = current
            let isOwn = resolved.id == store.currentAccount.id
                || resolved.handle.lowercased() == store.currentAccount.handle.lowercased()
            if isOwn {
                followedBy = []
                return
            }
            if let cached = await live.cachedFollowersYouKnow(for: resolved),
               !Task.isCancelled {
                followedBy = cached
            }
            let users = await live.fetchFollowersYouKnow(
                userID: resolved.id,
                handle: resolved.handle,
                count: 20
            )
            if !Task.isCancelled { followedBy = users }
        }
    }

    private func stat(value: Int, label: String) -> some View {
        HStack(spacing: 3) {
            Text(formatCount(value))
                .font(Theme.inter(12, weight: .bold))
                .foregroundColor(Theme.textPrimary)
            Text(label)
                .font(Theme.inter(12))
                .foregroundColor(Theme.textSecondary)
        }
    }

    private var profileBanner: some View {
        Group {
            if let url = current.bannerURL {
                CachedAsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        bannerPlaceholder
                    }
                }
            } else {
                bannerPlaceholder
            }
        }
    }

    private var bannerPlaceholder: some View {
        LinearGradient(
            colors: [Theme.accent.opacity(0.6), Theme.accent.opacity(0.25)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var followedByRow: some View {
        let shown = Array(followedBy.prefix(3))
        return Button {
            model.openProfileConnections(current, tab: .followersYouKnow)
        } label: {
            HStack(spacing: 6) {
                HStack(spacing: -5) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, acct in
                        AvatarView(account: acct, size: 16, enablePeek: false)
                            .overlay(Circle().stroke(Theme.contentBackground, lineWidth: 1))
                            .zIndex(Double(shown.count - index))
                    }
                }
                Text(followersYouKnowSummary(followedBy))
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
    }
}
