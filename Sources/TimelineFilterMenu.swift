import SwiftUI

struct TimelineFilterMenu: View {
    @ObservedObject private var filters = TimelineFilterStore.shared
    @State private var isHovered = false

    var body: some View {
        Menu {
            Toggle("Hide Reskeets", isOn: $filters.hideReskeets)
            Toggle("Hide replies", isOn: $filters.hideReplies)
            Toggle("Media only", isOn: $filters.mediaOnly)
            Toggle("Verified only", isOn: $filters.verifiedOnly)

            Divider()

            Button("Reset Filters") {
                filters.reset()
            }
            .disabled(!filters.isActive)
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
