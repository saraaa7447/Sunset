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

    func end() {
        isRefreshing = false
        isReady = false
        progress = 0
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
    let onShowNewSkeets: () -> Void

    var body: some View {
        TopStatusIndicator(
            progress: state.progress,
            isReady: state.isReady,
            isRefreshing: state.isRefreshing,
            pendingNewSkeets: pendingNewSkeets,
            onShowNewSkeets: onShowNewSkeets
        )
    }
}

/// A single top badge. While a pull is in progress it reflects that state;
/// when idle it becomes the normal "Show new skeets" badge if posts are pending.
private struct TopStatusIndicator: View {
    let progress: CGFloat
    let isReady: Bool
    let isRefreshing: Bool
    let pendingNewSkeets: Int
    let onShowNewSkeets: () -> Void

    private var isPulling: Bool { isRefreshing || progress > 0 }

    var body: some View {
        Group {
            if isPulling {
                PullToRefreshIndicator(
                    progress: progress,
                    isReady: isReady,
                    isRefreshing: isRefreshing
                )
            } else if pendingNewSkeets > 0 {
                Button {
                    onShowNewSkeets()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 11, weight: .bold))
                        Text("Show new skeets")
                            .font(Theme.inter(13, weight: .semibold))
                    }
                    .foregroundColor(Theme.accentForeground)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Theme.accent))
                    .shadow(color: .black.opacity(0.16), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .padding(.top, topStatusIndicatorInset)
            }
        }
        .animation(.easeOut(duration: 0.15), value: isPulling)
    }
}

/// Just below the home tab header, shared by both badge modes so the single
/// indicator stays in one place and only its text/color changes.
private let topStatusIndicatorInset: CGFloat = 52

/// Non-layout-shifting pull-to-refresh indicator shown as an overlay.
struct PullToRefreshIndicator: View {
    let progress: CGFloat
    let isReady: Bool
    let isRefreshing: Bool

    private var visible: Bool {
        isRefreshing || progress > 0
    }

    var body: some View {
        Group {
            if visible {
                HStack(spacing: 7) {
                    if isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.8)
                        Text("Refreshing…")
                    } else {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                            .rotationEffect(.degrees(isReady ? 180 : 0))
                        Text(isReady ? "Release to refresh" : "Pull to refresh")
                    }
                }
                .font(Theme.inter(12, weight: .medium))
                .foregroundColor(Theme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
                // Same slot as the "Show new skeets" badge; travels with the pull.
                .padding(.top, topStatusIndicatorInset + min(52, progress * 0.75))
                .opacity(isRefreshing ? 1 : min(1, Double(progress / 20)))
            }
        }
        .animation(.easeOut(duration: 0.15), value: isReady)
        .animation(.easeOut(duration: 0.2), value: isRefreshing)
        .animation(.easeOut(duration: 0.12), value: visible)
    }
}
