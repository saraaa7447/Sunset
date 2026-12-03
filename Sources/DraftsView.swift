import SwiftUI

struct DraftsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case drafts
        case scheduled

        var id: String { rawValue }

        var title: String {
            switch self {
            case .drafts: return "Drafts"
            case .scheduled: return "Scheduled"
            }
        }
    }

    @ObservedObject var drafts: DraftStore
    @ObservedObject var scheduled: ScheduledSkeetStore

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var windows: WindowCoordinator
    @State private var selectedTab: Tab

    init(
        drafts: DraftStore,
        scheduled: ScheduledSkeetStore,
        initialTab: Tab = .drafts
    ) {
        self.drafts = drafts
        self.scheduled = scheduled
        _selectedTab = State(initialValue: initialTab)
    }

    private var visibleDrafts: [SkeetDraft] {
        drafts.drafts(for: store.currentAccount.handle)
    }

    private var visibleSkeets: [ScheduledSkeet] {
        scheduled.scheduled(for: store.currentAccount.handle)
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            if selectedTab == .drafts {
                draftsContent
            } else {
                scheduledContent
            }
        }
        .background(Theme.contentBackground)
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            Spacer()
            ForEach(Tab.allCases) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 0) {
                        Text(tab.title)
                            .font(Theme.inter(14, weight: selectedTab == tab ? .semibold : .regular))
                            .foregroundColor(selectedTab == tab ? Theme.textPrimary : Theme.textSecondary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        Rectangle()
                            .fill(selectedTab == tab ? Theme.accent : Color.clear)
                            .frame(height: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.leading, 80)
        .padding(.trailing, 80)
    }

    @ViewBuilder
    private var draftsContent: some View {
        if visibleDrafts.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "doc.text")
                    .font(.system(size: 28, weight: .light))
                    .foregroundColor(Theme.textSecondary)
                Text("No drafts")
                    .font(Theme.inter(17, weight: .bold))
                    .foregroundColor(Theme.textPrimary)
                Text("Saved skeets will appear here.")
                    .font(Theme.inter(13))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleDrafts) { draft in
                        DraftRow(draft: draft) {
                            windows.openDraft(draft)
                        } onDelete: {
                            drafts.delete(draft)
                        }

                        Rectangle()
                            .fill(Theme.chromeSeparator)
                            .frame(height: 1)
                            .padding(.leading, 20)
                    }
                }
                .padding(.bottom, 20)
            }
        }
    }

    @ViewBuilder
    private var scheduledContent: some View {
        if visibleSkeets.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "calendar.badge.clock")
                    .font(.system(size: 28, weight: .light))
                    .foregroundColor(Theme.textSecondary)
                Text("No scheduled skeets")
                    .font(Theme.inter(17, weight: .bold))
                    .foregroundColor(Theme.textPrimary)
                Text("Skeets scheduled from the composer will appear here.")
                    .font(Theme.inter(13))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleSkeets) { skeet in
                        ScheduledSkeetRow(skeet: skeet) {
                            scheduled.delete(skeet)
                        }

                        Rectangle()
                            .fill(Theme.chromeSeparator)
                            .frame(height: 1)
                            .padding(.leading, 20)
                    }
                }
                .padding(.bottom, 20)
            }
        }
    }
}

private struct DraftRow: View {
    let draft: SkeetDraft
    let onOpen: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    private var hasContext: Bool {
        draft.replyToHandle != nil || draft.quoteAuthorHandle != nil
    }

    @ViewBuilder
    private var contextLine: some View {
        Group {
            if let handle = draft.replyToHandle {
                Text(contextText(prefix: "Replying to", handle: handle, body: draft.replyToText))
            } else if let handle = draft.quoteAuthorHandle {
                Text(contextText(prefix: "Quoting", handle: handle, body: draft.quoteText))
            }
        }
        .font(Theme.inter(12))
        .foregroundColor(Theme.textSecondary)
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func contextText(prefix: String, handle: String, body: String?) -> String {
        guard let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "\(prefix) @\(handle)"
        }
        return "\(prefix) @\(handle): \(body)"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Button(action: onOpen) {
                HStack(alignment: .center, spacing: 12) {
                    Image(
                        systemName: draft.attachments.isEmpty
                            ? "text.alignleft"
                            : draft.attachments.mediaIconName
                    )
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(Theme.textSecondary)
                        .frame(width: 32, height: 32)

                    VStack(alignment: .leading, spacing: 2) {
                        if hasContext {
                            contextLine
                        }

                        Text(draft.preview)
                            .font(Theme.inter(15))
                            .foregroundColor(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        HStack(spacing: 8) {
                            Text(draft.updatedAt.formatted(date: .abbreviated, time: .shortened))
                            if let media = draft.attachments.mediaSummary {
                                Text("·")
                                Text(media)
                            }
                            if draft.poll != nil {
                                Text("·")
                                Text("Poll")
                            }
                        }
                        .font(Theme.inter(12))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                    }
                    .frame(minHeight: 52, alignment: hasContext ? .top : .center)
                }
                .padding(.vertical, 10)
                .padding(.leading, 20)
                .padding(.trailing, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete draft")
            .padding(.trailing, 12)
        }
        .rowHoverBackground(isHovered)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Open Draft", action: onOpen)
            Button("Delete Draft", role: .destructive, action: onDelete)
        }
    }
}

private struct ScheduledSkeetRow: View {
    let skeet: ScheduledSkeet
    let onDelete: () -> Void

    @State private var isHovered = false
    @State private var now = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var hasContext: Bool {
        skeet.replyToHandle != nil || skeet.quoteAuthorHandle != nil
    }

    @ViewBuilder
    private var contextLine: some View {
        Group {
            if let handle = skeet.replyToHandle {
                Text(contextText(prefix: "Replying to", handle: handle, body: skeet.replyToText))
            } else if let handle = skeet.quoteAuthorHandle {
                Text(contextText(prefix: "Quoting", handle: handle, body: skeet.quoteText))
            }
        }
        .font(Theme.inter(12))
        .foregroundColor(Theme.textSecondary)
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func contextText(prefix: String, handle: String, body: String?) -> String {
        guard let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "\(prefix) @\(handle)"
        }
        return "\(prefix) @\(handle): \(body)"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: iconName)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: 2) {
                    if hasContext {
                        contextLine
                    }

                    Text(skeet.preview)
                        .font(Theme.inter(15))
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    let remaining = skeet.scheduledAt.timeIntervalSince(now)
                    HStack(spacing: 8) {
                        Text(skeet.scheduledAt.formatted(date: .abbreviated, time: .shortened))
                            .font(Theme.inter(12, weight: .semibold))
                            .foregroundColor(Theme.accent)
                        Text("·")
                            .foregroundColor(Theme.textSecondary)
                        Text(remaining > 0 ? "Sending in \(countdownString(remaining))" : "Sending soon…")
                            .font(Theme.inter(12, weight: .medium))
                            .foregroundColor(remaining > 0 ? Theme.textSecondary : Theme.accent)
                        if let media = skeet.attachments.mediaSummary {
                            Text("·")
                                .foregroundColor(Theme.textSecondary)
                            Text(media)
                                .font(Theme.inter(12))
                                .foregroundColor(Theme.textSecondary)
                        }
                    }
                    .lineLimit(1)

                    if let error = skeet.lastError, !error.isEmpty {
                        Text(error)
                            .font(Theme.inter(11))
                            .foregroundColor(.red)
                            .lineLimit(2)
                    }
                }
                .frame(minHeight: 52, alignment: hasContext ? .top : .center)
            }
            .padding(.vertical, 10)
            .padding(.leading, 20)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete scheduled skeet")
            .padding(.trailing, 12)
        }
        .rowHoverBackground(isHovered)
        .onHover { isHovered = $0 }
        .onReceive(timer) { now = $0 }
        .contextMenu {
            Button("Delete scheduled skeet", role: .destructive, action: onDelete)
        }
    }

    private var iconName: String {
        skeet.attachments.isEmpty
            ? "calendar.badge.clock"
            : skeet.attachments.mediaIconName
    }

    private func countdownString(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        let seconds = total % 60
        if days > 0 { return "\(days)d \(hours)h \(minutes)m" }
        if hours > 0 { return "\(hours)h \(minutes)m \(seconds)s" }
        if minutes > 0 { return "\(minutes)m \(seconds)s" }
        return "\(seconds)s"
    }
}
