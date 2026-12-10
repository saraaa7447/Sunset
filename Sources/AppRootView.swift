import AppKit
import SwiftUI

/// Switches between the sign-in gate and the main UI. AppDelegate creates the
/// window once so sign-in changes do not tear it down.
struct AppRootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var windows: WindowCoordinator

    var body: some View {
        ZStack {
            if !live.isAuthenticated {
                Theme.contentBackground
                    .ignoresSafeArea()
            }

            if live.isBootstrapping {
                StartupView()
            } else if live.isAuthenticated {
                RootView()
            } else {
                LoggedOutView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .handleSkeetProfileLinks(model: model)
        .onAppear {
            syncAuthState(
                isAuthenticated: live.isAuthenticated,
                isBootstrapping: live.isBootstrapping
            )
            if !live.isBootstrapping && !live.isAuthenticated {
                windows.openLoginWindow()
            }
        }
        .onChange(of: live.isBootstrapping) { _, isBootstrapping in
            if !isBootstrapping && !live.isAuthenticated {
                windows.openLoginWindow()
            }
        }
        .onChange(of: live.isAuthenticated) { _, isAuthenticated in
            syncAuthState(isAuthenticated: isAuthenticated, isBootstrapping: live.isBootstrapping)
            if isAuthenticated {
                windows.closeLoginWindow()
            } else if !live.isBootstrapping {
                windows.openLoginWindow()
            }
        }
    }

    private func syncAuthState(isAuthenticated: Bool, isBootstrapping: Bool) {
        if isAuthenticated {
            // The detail pane draws the page title inside the content area.
            model.window?.titleVisibility = .hidden
            model.updateWindowTitle()
        } else {
            model.window?.titleVisibility = .visible
            model.window?.title = "Sunset"
        }
    }
}

private struct LoggedOutView: View {
    @EnvironmentObject private var windows: WindowCoordinator

    var body: some View {
        VStack(spacing: 18) {
            if let image = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
                .flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 90, height: 90)
                    .accessibilityHidden(true)
            }

            VStack(spacing: 6) {
                Text("Welcome to Sunset")
                    .font(Theme.inter(24, weight: .bold))
                    .foregroundColor(Theme.textPrimary)

                Text("Sign in to see your timeline.")
                    .font(Theme.inter(14))
                    .foregroundColor(Theme.textSecondary)
            }

            Button("Sign In…") {
                windows.openLoginWindow()
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct StartupView: View {
    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)

            Text("Connecting…")
                .font(Theme.inter(14, weight: .medium))
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
