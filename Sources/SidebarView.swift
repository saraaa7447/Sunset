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
                .frame(height: isCompact ? 62 : 70)
                .padding(.top, Theme.titleBarHeight)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 3) {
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
                .padding(.horizontal, 10)
                .padding(.top, 2)
            }
            .frame(maxHeight: .infinity)

            ComposeButton(isCompact: isCompact)
                .padding(.horizontal, isCompact ? 12 : 12)
                .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                SidebarVisualEffect()
                Theme.sidebarDarkOverlay
            }
        )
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
                    AvatarView(account: store.currentAccount, size: 38)

                    if !isCompact {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(store.currentAccount.name)
                                .font(Theme.inter(14, weight: .semibold))
                                .shinigamiEyesNameColor(for: store.currentAccount.handle)
                                .lineLimit(1)
                            Text("@\(store.currentAccount.handle)")
                                .font(Theme.inter(12))
                                .foregroundColor(Theme.textSecondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Theme.textSecondary)
                    }
                }
                .padding(.horizontal, isCompact ? 0 : 6)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Switch account")
            .popover(isPresented: $showAccountSwitcher, arrowEdge: .bottom) {
                AccountSwitcherView(onClose: { showAccountSwitcher = false })
                    .environmentObject(store)
                    .environmentObject(model)
                    .environmentObject(live)
                    .environmentObject(windows)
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
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(backgroundColor)

                HStack(spacing: 10) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: panel.icon)
                            .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? Theme.accent : Theme.textSecondary)
                            .frame(width: 22, height: 22)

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
                            .font(Theme.inter(14, weight: isSelected ? .semibold : .medium))
                            .foregroundColor(isSelected ? Theme.textPrimary : Theme.textPrimary.opacity(0.86))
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
                .padding(.horizontal, isCompact ? 0 : 10)
                .frame(maxWidth: .infinity, alignment: isCompact ? .center : .leading)
            }
            .frame(height: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(panel.title)
    }

    private var backgroundColor: Color {
        if isSelected {
            return Theme.textPrimary.opacity(0.11)
        }
        if isHovered {
            return Theme.textPrimary.opacity(0.06)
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
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Theme.accentForeground)
                    .frame(width: 40, height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Theme.accent)
                    )
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 13, weight: .semibold))
                    Text("New Skeet")
                        .font(Theme.inter(13, weight: .semibold))
                }
                .foregroundColor(Theme.accentForeground)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Theme.accent)
                )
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
