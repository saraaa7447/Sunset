import AppKit
import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var sidebarLayout: SidebarLayoutState
    @EnvironmentObject private var windows: WindowCoordinator

    private var isCompact: Bool {
        sidebarLayout.isCompact
    }

    var body: some View {
        VStack(spacing: 0) {
            SidebarHeader(isCompact: isCompact)
                .frame(height: isCompact ? 72 : 88)
                .padding(.top, Theme.titleBarHeight)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 2) {
                    ForEach(Panel.allCases) { panel in
                        SidebarRow(
                            panel: panel,
                            isCompact: isCompact,
                            isSelected: panel != .more && model.selectedPanel == panel,
                            badge: badge(for: panel)
                        ) {
                            if panel == .more {
                                windows.openSettings()
                            } else {
                                model.selectPanel(panel)
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 4)
            }
            .frame(maxHeight: .infinity)

            ComposeButton(isCompact: isCompact)
                .padding(.horizontal, isCompact ? 14 : 16)
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SidebarVisualEffect())
    }

    private func badge(for panel: Panel) -> Int {
        switch panel {
        case .notifications:
            return store.unreadNotificationCount
        case .messages:
            return store.unreadMessageCount
        default:
            return 0
        }
    }

}

private struct SidebarHeader: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var windows: WindowCoordinator
    @EnvironmentObject private var live: LiveDataController
    let isCompact: Bool
    @State private var showAccountSwitcher = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                showAccountSwitcher.toggle()
            } label: {
                HStack(spacing: 10) {
                    AvatarView(account: store.currentAccount, size: 48)

                    if !isCompact {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.currentAccount.name)
                                .font(Theme.inter(15, weight: .bold))
                                .shinigamiEyesNameColor(for: store.currentAccount.handle)
                                .lineLimit(1)
                            Text("@\(store.currentAccount.handle)")
                                .font(Theme.inter(13))
                                .foregroundColor(Theme.textSecondary)
                                .lineLimit(1)
                        }

                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(Theme.textSecondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Switch account")
            .popover(isPresented: $showAccountSwitcher, arrowEdge: .bottom) {
                AccountSwitcherView(onClose: { showAccountSwitcher = false })
                    .environmentObject(store)
                    .environmentObject(model)
                    .environment(\.unobservedModel, model)
                    .environmentObject(live)
                    .environment(\.unobservedLive, live)
                    .environmentObject(windows)
                    .environment(\.unobservedWindows, windows)
            }

        }
        .padding(.horizontal, isCompact ? 14 : 16)
        .frame(maxWidth: .infinity, alignment: isCompact ? .center : .leading)
    }
}

private struct SidebarRow: View {
    let panel: Panel
    let isCompact: Bool
    let isSelected: Bool
    let badge: Int
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(backgroundColor)

                HStack(spacing: 12) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: panel.icon)
                            .font(.system(size: 18, weight: isSelected ? .semibold : .regular))
                            .frame(width: 26, height: 26)

                        if isCompact && badge > 0 {
                            Text(badge > 99 ? "99+" : "\(badge)")
                                .font(Theme.inter(10, weight: .bold))
                                .foregroundColor(Theme.accentForeground)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 16, minHeight: 16)
                                .background(Capsule().fill(Theme.accent))
                                .offset(x: 10, y: -6)
                        }
                    }

                    if !isCompact {
                        Text(panel.title)
                            .font(Theme.inter(15, weight: .medium))
                            .lineLimit(1)

                        Spacer(minLength: 0)

                        if badge > 0 {
                            Text("\(badge)")
                                .font(Theme.inter(11, weight: .bold))
                                .foregroundColor(Theme.accentForeground)
                                .padding(.horizontal, 6)
                                .frame(height: 18)
                                .background(Capsule().fill(Theme.accent))
                        }
                    }
                }
                .foregroundColor(isSelected ? Theme.accent : Theme.textPrimary)
                .padding(.horizontal, isCompact ? 0 : 10)
                .frame(maxWidth: .infinity, alignment: isCompact ? .center : .leading)
            }
            .frame(height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(panel.title)
    }

    private var backgroundColor: Color {
        if isSelected {
            return Theme.accent.opacity(0.14)
        }
        if isHovered {
            return Theme.textPrimary.opacity(0.05)
        }
        return .clear
    }
}

private struct ComposeButton: View {
    @EnvironmentObject private var windows: WindowCoordinator
    let isCompact: Bool
    @State private var isHovered = false

    var body: some View {
        Button {
            windows.openCompose()
        } label: {
            if isCompact {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(Theme.accentForeground)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(Theme.accent))
            } else {
                Text("Skeet")
                    .font(Theme.inter(14, weight: .bold))
                    .foregroundColor(Theme.accentForeground)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(Capsule().fill(Theme.accent))
            }
        }
        .buttonStyle(.plain)
        .opacity(isHovered ? 0.88 : 1)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("New Skeet") {
                windows.openCompose()
            }
            Button("New Direct Message") {
                windows.openDirectMessage()
            }
            Divider()
            Button("Drafts") {
                windows.openDrafts(initialTab: .drafts)
            }
            Button("Scheduled Skeets") {
                windows.openScheduledSkeets()
            }
        }
        .help("New Skeet")
    }
}

private struct SidebarVisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
