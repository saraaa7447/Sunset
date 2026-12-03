import SwiftUI

/// Detail view for a notification that groups one actor's action on several
/// posts. Rows show the affected posts, newest first.
struct NotificationGroupView: View {
    let item: NotificationItem

    @EnvironmentObject private var store: AppStore

    private var skeets: [Skeet] { item.groupedSkeets }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                header
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)

                ForEach(skeets) { skeet in
                    SkeetRowView(
                        skeet: store.skeet(withID: skeet.statusID.isEmpty ? skeet.id : skeet.statusID)
                            ?? skeet,
                        showsReplyContext: false
                    )
                    Rectangle()
                        .fill(Theme.chromeSeparator)
                        .frame(height: 1)
                        .padding(.leading, 64)
                }
            }
        }
        .frame(minWidth: 460, minHeight: 360)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarView(account: item.actor, size: 36, enablePeek: true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(item.actor.name.isEmpty ? "@\(item.actor.handle)" : item.actor.name)
                        .font(Theme.inter(13, weight: .bold))
                        .foregroundColor(Theme.textPrimary)
                    if !item.actor.name.isEmpty {
                        Text("@\(item.actor.handle)")
                            .font(Theme.inter(12))
                            .foregroundColor(Theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Text(item.displayText)
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
