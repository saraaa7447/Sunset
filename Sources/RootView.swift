import AppKit
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var sidebarLayout: SidebarLayoutState
    @ObservedObject private var themeColors = ThemeColorStore.shared
    @AppStorage(DefaultsKey.showSidebar) private var showSidebar = true

    var body: some View {
        GeometryReader { geometry in
            let maximumSidebar = max(
                Theme.sidebarCompactWidth,
                min(Theme.sidebarMaxWidth, geometry.size.width - Theme.minimumDetailWidth)
            )

            HStack(spacing: 0) {
                if showSidebar {
                    SidebarView()
                        .frame(width: sidebarLayout.sidebarWidth)
                }

                ZStack(alignment: .leading) {
                    DetailPane()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .id(themeColors.selected)
            .background(Theme.contentBackground)
            .overlay(alignment: .leading) {
                if showSidebar {
                    DividerHandle(maxWidth: maximumSidebar)
                        .offset(x: sidebarLayout.sidebarWidth - 8)
                }
            }
            .onAppear {
                sidebarLayout.clampSidebarWidth(maxWidth: maximumSidebar)
            }
            .onChange(of: geometry.size.width) { _, newWidth in
                let maxWidth = max(
                    Theme.sidebarCompactWidth,
                    min(Theme.sidebarMaxWidth, newWidth - Theme.minimumDetailWidth)
                )
                sidebarLayout.clampSidebarWidth(maxWidth: maxWidth)
            }
        }
        .ignoresSafeArea()
    }
}

private struct DividerHandle: View {
    let maxWidth: CGFloat
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var sidebarLayout: SidebarLayoutState
    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(width: 1)

            Color.clear
                .frame(width: 16)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .padding(.top, Theme.titleBarHeight)
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            if !sidebarLayout.isDraggingDivider {
                                sidebarLayout.isDraggingDivider = true
                                sidebarLayout.dragStartWidth = sidebarLayout.sidebarWidth
                            }
                            sidebarLayout.setSidebarWidth(
                                sidebarLayout.dragStartWidth + value.translation.width,
                                maxWidth: maxWidth
                            )
                        }
                        .onEnded { _ in
                            sidebarLayout.isDraggingDivider = false
                            sidebarLayout.snapSidebarWidth(maxWidth: maxWidth)
                        }
                )
                .onHover { hovering in
                    isHovering = hovering
                    if hovering {
                        NSCursor.resizeLeftRight.push()
                    } else {
                        NSCursor.pop()
                    }
                }
        }
        .frame(width: 16)
        .background(isHovering ? Theme.accent.opacity(0.08) : Color.clear)
        .help("Drag to resize the sidebar")
    }
}
