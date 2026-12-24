import SwiftUI

@MainActor
final class PullToRefreshState: ObservableObject {
    @Published private(set) var progress: CGFloat = 0
    @Published private(set) var isRefreshing = false
    @Published private(set) var isReady = false

    func update(progress: CGFloat, ready: Bool) {
        let clamped = min(max(progress, 0), 92)
        if abs(self.progress - clamped) >= 0.5 {
            self.progress = clamped
        }
        guard isReady != ready else { return }
        isReady = ready
    }

    func cancel() {
        guard progress != 0 || isReady else { return }
        isReady = false
        withAnimation(.easeOut(duration: 0.18)) {
            progress = 0
        }
    }

    func begin() -> Bool {
        guard !isRefreshing else { return false }
        isRefreshing = true
        isReady = false
        withAnimation(.easeOut(duration: 0.18)) {
            progress = 56
        }
        return true
    }

    /// Hard reset after a refresh (or a cancelled/stale gesture) so no pull
    /// indicator can be left visible.
    func reset() {
        isRefreshing = false
        isReady = false
        progress = 0
    }
}

/// A real row at the top of a scroll view. It grows with a downward pull so
/// the cue lives in the content instead of floating over it.
struct PullToRefreshHeader: View {
    let progress: CGFloat
    let isReady: Bool
    let isRefreshing: Bool

    var body: some View {
        ZStack {
            Theme.contentBackground

            if isRefreshing {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.8)
                    Text("Refreshing…")
                }
                .font(Theme.inter(13, weight: .medium))
                .foregroundColor(Theme.textSecondary)
            } else if isReady {
                Text("Release to refresh")
                    .font(Theme.inter(13, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: max(0, progress))
        .clipped()
    }
}

enum PullToRefreshScroll {
    static let identifier = "sunset.pullToRefresh"
}

/// Observes pull state and pending-skeet availability in isolation so scroll
/// content doesn't re-render. One indicator serves both actions: it shows pull
/// feedback while pulling, otherwise a tappable "Show new skeets" badge.
struct PullToRefreshOverlay: View {
    @ObservedObject var state: PullToRefreshState
    let pendingNewSkeets: Int
    let canUndoRefresh: Bool
    let onShowNewSkeets: () -> Void
    let onUndoRefresh: () -> Void

    var body: some View {
        TopStatusIndicator(
            progress: state.progress,
            isReady: state.isReady,
            isRefreshing: state.isRefreshing,
            pendingNewSkeets: pendingNewSkeets,
            canUndoRefresh: canUndoRefresh,
            onShowNewSkeets: onShowNewSkeets,
            onUndoRefresh: onUndoRefresh
        )
    }
}

/// A single top chip that changes between its two looks. When posts are
/// pending it is the accent "Show new skeets" button. Starting a pull turns
/// that same capsule into the pull indicator: the fill fades to material, the
/// arrow rotates and the label changes. Releasing or cancelling turns it back.
/// Where no posts are pending, the pull chip fades in on its own. Right after
/// new skeets are shown, the chip becomes "Undo refresh" for a few seconds.
private struct TopStatusIndicator: View {
    let progress: CGFloat
    let isReady: Bool
    let isRefreshing: Bool
    let pendingNewSkeets: Int
    let canUndoRefresh: Bool
    let onShowNewSkeets: () -> Void
    let onUndoRefresh: () -> Void

    private enum Mode: Equatable {
        case hidden, newSkeets, pull, undo
    }

    private var mode: Mode {
        if isRefreshing || progress > 0 { return .pull }
        if canUndoRefresh { return .undo }
        if pendingNewSkeets > 0 { return .newSkeets }
        return .hidden
    }

    private var isPull: Bool { mode == .pull }

    /// The arrow points up for "Show new skeets", down while pulling, then
    /// back up once releasing will refresh.
    private var arrowRotation: Double {
        switch mode {
        case .newSkeets, .hidden: return 180
        case .pull: return isReady ? 180 : 0
        case .undo: return 0
        }
    }

    private var iconName: String {
        mode == .undo ? "arrow.uturn.down" : "arrow.down"
    }

    private var label: String {
        if isRefreshing { return "Refreshing…" }
        switch mode {
        case .pull: return isReady ? "Release to refresh" : "Pull to refresh"
        case .undo: return "Undo refresh"
        case .newSkeets, .hidden: return "Show new skeets"
        }
    }

    private var isTappable: Bool {
        mode == .newSkeets || mode == .undo
    }

    /// With pending posts the chip is already on screen, so it stays opaque.
    /// Otherwise it fades in as the pull grows.
    private var opacity: Double {
        guard isPull, !isRefreshing, pendingNewSkeets == 0 else { return 1 }
        return min(1, Double(progress / 20))
    }

    var body: some View {
        Group {
            if mode != .hidden {
                Button {
                    switch mode {
                    case .newSkeets: onShowNewSkeets()
                    case .undo: onUndoRefresh()
                    case .pull, .hidden: break
                    }
                } label: {
                    chip
                }
                .buttonStyle(.plain)
                .allowsHitTesting(isTappable)
                // Same slot for both looks; the pull look travels with the pull.
                .padding(
                    .top,
                    topStatusIndicatorInset + (isPull ? min(52, progress * 0.75) : 0)
                )
                .opacity(opacity)
                .transition(.opacity)
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: mode)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isReady)
        .animation(.easeOut(duration: 0.2), value: isRefreshing)
    }

    private var chip: some View {
        HStack(spacing: 6) {
            if isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .frame(width: 12, height: 12)
            } else {
                Image(systemName: iconName)
                    .font(.system(size: 11, weight: .bold))
                    .contentTransition(.symbolEffect(.replace))
                    .rotationEffect(.degrees(arrowRotation))
            }
            Text(label)
                .font(Theme.inter(13, weight: isPull ? .medium : .semibold))
                .contentTransition(.interpolate)
                .lineLimit(1)
        }
        .foregroundColor(isPull ? Theme.textSecondary : Theme.accentForeground)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background {
            ZStack {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(Theme.accent).opacity(isPull ? 0 : 1)
            }
        }
        .shadow(color: .black.opacity(isPull ? 0.08 : 0.16), radius: isPull ? 8 : 6, y: isPull ? 3 : 2)
        .fixedSize()
    }
}

/// Just below the home tab header, shared by both looks so the single chip
/// stays in one place and only its text and color change.
private let topStatusIndicatorInset: CGFloat = 52
