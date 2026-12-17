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
