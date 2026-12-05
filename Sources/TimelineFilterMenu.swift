import SwiftUI

struct TimelineFilterMenu: View {
    var inToolbar: Bool = false

    @ObservedObject private var filters = TimelineFilterStore.shared
    @State private var isHovered = false

    var body: some View {
        if inToolbar {
            Menu {
                menuItems
            } label: {
                Label(
                    "Timeline filters",
                    systemImage: filters.isActive
                        ? "line.3.horizontal.decrease.circle.fill"
                        : "line.3.horizontal.decrease.circle"
                )
            }
            .menuIndicator(.hidden)
            .help("Timeline filters")
        } else {
            Menu {
                menuItems
            } label: {
                Image(systemName: filters.isActive
                      ? "line.3.horizontal.decrease.circle.fill"
                      : "line.3.horizontal.decrease.circle")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(filters.isActive ? Theme.accent : Theme.textSecondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(isHovered ? 0.72 : 1)
            .onHover { isHovered = $0 }
            .help("Timeline filters")
            .accessibilityLabel("Timeline filters")
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        Toggle("Hide Reskeets", isOn: $filters.hideReskeets)
        Toggle("Hide replies", isOn: $filters.hideReplies)
        Toggle("Media only", isOn: $filters.mediaOnly)
        Toggle("Verified only", isOn: $filters.verifiedOnly)

        Divider()

        Button("Reset Filters") {
            filters.reset()
        }
        .disabled(!filters.isActive)
    }
}
