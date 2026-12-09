import AppKit
import SwiftUI

/// A real row at the top of a scroll view. It grows with a downward pull so
/// the cue lives in the content instead of floating over it. The scroll view
/// itself has its elasticity turned off by the configurator below.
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
        .background(PullToRefreshScrollConfigurator())
    }
}

/// Marks the enclosing scroll view as a pull-to-refresh surface and stops the
/// native rubberband so the header can occupy the revealed space instead.
struct PullToRefreshScrollConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        ConfiguratorView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ConfiguratorView)?.apply()
    }

    private final class ConfiguratorView: NSView {
        private weak var configuredScrollView: NSScrollView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                clear()
            } else {
                apply()
            }
        }

        override func layout() {
            super.layout()
            apply()
        }

        func apply() {
            guard let scrollView = enclosingScrollView else { return }
            configuredScrollView = scrollView
            scrollView.identifier = NSUserInterfaceItemIdentifier(
                PullToRefreshScroll.identifier
            )
            if scrollView.verticalScrollElasticity != .none {
                scrollView.verticalScrollElasticity = .none
            }
        }

        private func clear() {
            guard let scrollView = configuredScrollView,
                  scrollView.identifier == NSUserInterfaceItemIdentifier(
                      PullToRefreshScroll.identifier
                  ) else {
                return
            }
            scrollView.identifier = nil
        }
    }
}

enum PullToRefreshScroll {
    static let identifier = "sunset.pullToRefresh"
}
