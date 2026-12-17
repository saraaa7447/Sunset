import SwiftUI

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
                .padding(.top, 10)
                .opacity(isRefreshing ? 1 : min(1, Double(progress / 24)))
            }
        }
        .animation(.easeOut(duration: 0.15), value: isReady)
        .animation(.easeOut(duration: 0.2), value: isRefreshing)
        .animation(.easeOut(duration: 0.12), value: visible)
    }
}
